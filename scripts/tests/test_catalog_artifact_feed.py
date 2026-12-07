"""SPEC-023 v0.10.x catalog artifact feed + class rate expansion (BYOM v0.2 slice 2a).

Scope. This module covers the GENERATOR half of the SPEC-023 §11 acceptance
matrix — what `scripts/catalog-release.py` produces, refuses to produce, and
verifies. It does NOT claim the acceptance criteria whose subject is a consumer
(the provider CLI, the coordinator, the buyer surface) or the §16 intake
pipeline, and it does not stand in for the tests that own them.

Generator-side criteria asserted here:

* AC-CAT-1  — closed feed schema at every level, and signer-identity EQUALITY
              (a valid signature by a different concurrently trusted key).
* AC-CAT-3  — the published candidate catalog gains no `rate_class`, artifact,
              or intake row key.
* AC-CAT-4  — release binding (`version`, `release_id`, `generated_at`,
              `policy_version`, `candidate_catalog_sha256`).
* AC-CAT-5  — primary-artifact consistency, including the `candidate`-row
              all-`declared` carve-out.
* AC-CAT-6  — generation refuses a `declared` or `blocked` primary artifact under
              a `listed`/`recommendable` row. The provider-side selection half is
              the CLI-consumption slice's.
* AC-CAT-8  — the published rate card keeps the §3.3 schema and projection hash.
* AC-CAT-9  — closed `rate-card-source.json`, class precedence, expansion.
* AC-CAT-10 — byte-identical `rows` on the first class-expanded release, expanded
              with the COMMITTED artifact source's classes, and no orphan
              `recommendable` row.
* AC-CAT-11 — a key with no `verified` artifact may not be `listed`.
* AC-CAT-14 — generated-feed / billing-config parity, mutated on both sides,
              including release-global rounding and per-row global equality.
* AC-CAT-15 — ledger feed sets, artifact-bound activation, downgrade rejection,
              and the unchanged nine-name `components.catalog.files` map.
* AC-CAT-16 — the closed artifact-identity tuple matrix and the GGUF
              `source_ref.digest == "sha256:" + hash` value binding.
* AC-CAT-18 — global `(hash_algorithm, hash)` uniqueness.
* AC-CAT-19 — `artifact_id` grammar, cross-release rebinding (through the public
              `verify` entry point as well as generation), and the concrete
              release-ledger v3 wire shape including `intake_decision_sha256`.

NOT claimed by this module — owned elsewhere, and this slice ships no code for
them: AC-CAT-2, AC-CAT-7, AC-CAT-12, AC-CAT-13, AC-CAT-17, AC-CAT-20, AC-CAT-21.

Two harnesses back the assertions. `ReleaseDirectoryTest` stages a complete
six-feed artifact-bound release directory signed with a throwaway Ed25519 key and runs
`verify-directory` over it. `HermeticReleaseTest` copies the release inputs into
a temporary tree with a throwaway keyring and drives the real `generate` / sign /
`verify` sequence across the pre-activation, activation, and post-activation
states. The only stubs are `verify_tier2_signature`, whose Go-backed signature
path is orthogonal to this slice and is exercised by
`scripts/test-catalog-release.sh`, and `base_release_ledger`, whose git baseline
cannot be resolved from a temporary tree.
"""

from __future__ import annotations

import base64
import contextlib
import copy
import re
import importlib.util
import io
import json
import math
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from decimal import Decimal, ROUND_HALF_UP
from unittest.mock import Mock, patch


ROOT = pathlib.Path(__file__).resolve().parents[2]
CATALOG = ROOT / "phase3-binary" / "catalog" / "autotune"
COORDINATOR_YAML = ROOT / "phase4-coordinator" / "dist" / "coordinator.yaml"


def _load(name: str, relative: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / relative)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


catalog_release = _load("catalog_release", "scripts/catalog-release.py")
buyer_ux = _load("buyer_ux_conformance_for_catalog", "scripts/buyer_ux_conformance.py")


def load_coordinator_yaml_or_synthetic() -> str:
    if COORDINATOR_YAML.exists():
        return COORDINATOR_YAML.read_text()
    card = catalog_release.validate_rate_card((ROOT / "phase3-binary" / "dist" / "static" / "rate-card.json").read_bytes())
    return (
        "rewards:\n"
        "  global_multiplier: 1.0\n"
        "  provider_share: 0.90\n"
        + catalog_release.coordinator_rate_card_yaml(card)
    )


COORDINATOR_YAML_TEXT = load_coordinator_yaml_or_synthetic()
_BUYER_UX_TMP = tempfile.TemporaryDirectory()
BUYER_UX_PASSING = pathlib.Path(_BUYER_UX_TMP.name) / "buyer-ux-conformance.json"


def write_buyer_ux_records(path: pathlib.Path, keys, failing=(), model=None) -> None:
    """SPEC-023 §16.11: a conformance record per key for the key's served
    model (the candidate row's model_id); `failing` checks fail."""
    records = {}
    for key in keys:
        checks = {name: {"status": "fail" if name in failing else "pass", "detail": "fixture"} for name in buyer_ux.ALL_CHECKS}
        served = model or (CANDIDATE_OBJ["rows"].get(key) or {}).get("model_id") or key
        records[key] = {"model": served, "gateway": "https://api.malibu.tech/v1", "checked_at": "2026-10-22T00:00:00Z",
                        "checks": checks, "capabilities": buyer_ux.capabilities_from_checks(checks)}
    path.write_text(json.dumps({"schema_version": buyer_ux.SCHEMA, "records": records}, indent=2, sort_keys=True))


def setUpModule():
    write_buyer_ux_records(BUYER_UX_PASSING, ["qwen3-8b"])
    global _BUYER_UX_SAVED
    _BUYER_UX_SAVED = catalog_release.BUYER_UX_CONFORMANCE_PATH
    catalog_release.BUYER_UX_CONFORMANCE_PATH = BUYER_UX_PASSING


def tearDownModule():
    catalog_release.BUYER_UX_CONFORMANCE_PATH = _BUYER_UX_SAVED
compatibility_set = _load("compatibility_set_manifest", "scripts/compatibility-set-manifest.py")
SCRIPTS = ROOT / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))
import openrouter_pricing_engine  # noqa: E402

CANDIDATE_BYTES = (CATALOG / "autotune-candidates.json").read_bytes()
DEMAND_BYTES = (CATALOG / "demand-rank.json").read_bytes()
RATE_CARD_BYTES = (CATALOG / "rate-card.json").read_bytes()
CB_POLICY_BYTES = (CATALOG / "continuous-batching-policy.json").read_bytes()
RATE_CARD_SOURCE_BYTES = (CATALOG / "rate-card-source.json").read_bytes()
ARTIFACT_SOURCE_BYTES = (CATALOG / "autotune-artifacts-source.json").read_bytes()
CANDIDATE_OBJ = catalog_release.validate_candidate(CANDIDATE_BYTES)
# Recommendable keys priced only through their declared rate class (no explicit
# source row). Every expansion of the committed candidate catalog must carry
# them, or the §3.3.1 rule 7 check fails on them instead of the case under test.
# #2189: MiniMax M3.1-Flash is recommendable at the class-120b-moe class rate.
CLASS_ONLY_RECOMMENDABLE = {"minimaxai/minimax-m3.1-flash": "class-120b-moe"}
NORMALIZE_CASES_PATH = ROOT / "scripts" / "tests" / "fixtures" / "normalize_model_key_cases.json"
ROUNDING_CASES_PATH = ROOT / "scripts" / "tests" / "fixtures" / "rate_global_rounding_cases.json"

# A fixture-only measured size used when a test needs uniform synthetic values.
FIXTURE_SIZE_BYTES = 4_900_000_000
GGUF_HASH = "b" * 64


def canonical(value: dict) -> bytes:
    return catalog_release.canonical_sorted_bytes(value)


def artifact_source() -> dict:
    """The committed operator source with fixture byte counts filled in."""
    source = json.loads(ARTIFACT_SOURCE_BYTES)
    for model in source["models"].values():
        for artifact in model["artifacts"].values():
            artifact["size_bytes"] = FIXTURE_SIZE_BYTES
    return source


def feed_from(source: dict) -> dict:
    """Materialise a published feed object without running the validators."""
    return {
        "candidate_catalog_sha256": catalog_release.sha256(CANDIDATE_BYTES),
        "generated_at": CANDIDATE_OBJ["generated_at"],
        "models": source["models"],
        "policy_version": CANDIDATE_OBJ["policy_version"],
        "release_id": CANDIDATE_OBJ["version"],
        "source": "operator_curated_autotune_artifact_catalog",
        "version": CANDIDATE_OBJ["version"],
    }


def gguf_artifact(hash_hex: str = GGUF_HASH) -> dict:
    return {
        "runtime_format": "gguf",
        "quantization": "Q4_K_M",
        "source_ref": {
            "kind": "ollama_library_tag",
            "library_tag": "qwen3:8b",
            "digest": "sha256:" + hash_hex,
        },
        "hash_algorithm": "macprovider.gguf-file.v1",
        "hash": hash_hex,
        "size_bytes": FIXTURE_SIZE_BYTES,
        "min_ram_gb": 12,
        "allowed_runtime_sources": ["ollama_loopback", "llamacpp_loopback"],
        "verification_status": "declared",
        "verified_at": None,
    }


def huggingface_gguf_artifact(file_path: str = "Test-Model-Q4_K_M.gguf") -> dict:
    artifact = gguf_artifact()
    artifact["source_ref"] = {
        "kind": "huggingface_revision",
        "repo_id": "bartowski/Test-Model-GGUF",
        "revision": "5ab33fa94d1d04e903623ae72c95d1696f09f9e8",
        "file_path": file_path,
    }
    artifact["allowed_runtime_sources"] = ["llamacpp_loopback"]
    return artifact


class ArtifactFeedValidationTest(unittest.TestCase):
    def validate(self, feed: dict, candidate_obj: dict | None = None) -> dict:
        return catalog_release.validate_artifact_feed(
            canonical(feed), CANDIDATE_BYTES, candidate_obj or CANDIDATE_OBJ
        )

    def rejects(self, feed: dict, candidate_obj: dict | None = None) -> str:
        with self.assertRaises(catalog_release.CatalogError) as caught:
            self.validate(feed, candidate_obj)
        return str(caught.exception)

    # --- AC-CAT-1: the schema is CLOSED at every level -------------------------

    def test_seeded_source_materialises_a_valid_feed(self):
        feed = self.validate(feed_from(artifact_source()))
        self.assertEqual(sorted(feed["models"]), sorted(CANDIDATE_OBJ["rows"]))
        for model in feed["models"].values():
            primary = model["artifacts"][model["primary_artifact_id"]]
            self.assertEqual(primary["verification_status"], "verified")
            self.assertEqual(primary["runtime_format"], "mlx_safetensors")

    def test_top_level_schema_is_closed(self):
        base = feed_from(artifact_source())
        unknown = {**base, "extra_field": 1}
        self.assertIn("unknown fields", self.rejects(unknown))
        for field in sorted(base):
            missing = {key: value for key, value in base.items() if key != field}
            self.assertIn("missing fields", self.rejects(missing))
        wrong_type = {**base, "models": []}
        self.assertIn("models", self.rejects(wrong_type))

    def test_model_entry_schema_is_closed(self):
        base = feed_from(artifact_source())
        key = "qwen3-8b"
        unknown = copy.deepcopy(base)
        unknown["models"][key]["artifact_set_version"] = 2
        self.assertIn("unknown fields", self.rejects(unknown))
        missing = copy.deepcopy(base)
        del missing["models"][key]["primary_artifact_id"]
        self.assertIn("missing fields", self.rejects(missing))
        wrong_type = copy.deepcopy(base)
        wrong_type["models"][key]["artifacts"] = []
        self.assertIn("artifacts must be a non-empty object", self.rejects(wrong_type))
        bad_class = copy.deepcopy(base)
        bad_class["models"][key]["rate_class"] = "class-13b"
        self.assertIn("invalid rate_class", self.rejects(bad_class))

    def test_artifact_entry_schema_is_closed(self):
        base = feed_from(artifact_source())
        key, artifact_id = "qwen3-8b", "mlx-4bit"
        unknown = copy.deepcopy(base)
        unknown["models"][key]["artifacts"][artifact_id]["license"] = "apache-2.0"
        self.assertIn("unknown fields", self.rejects(unknown))
        for field in ("runtime_format", "hash", "size_bytes", "verification_status", "verified_at"):
            missing = copy.deepcopy(base)
            del missing["models"][key]["artifacts"][artifact_id][field]
            self.assertIn("missing fields", self.rejects(missing))
        wrong_type = copy.deepcopy(base)
        wrong_type["models"][key]["artifacts"][artifact_id]["size_bytes"] = "4900000000"
        self.assertIn("size_bytes", self.rejects(wrong_type))
        unmeasured = copy.deepcopy(base)
        unmeasured["models"][key]["artifacts"][artifact_id]["size_bytes"] = None
        self.assertIn("must be measured", self.rejects(unmeasured))

    def test_verified_at_must_be_a_bare_full_date(self):
        base = feed_from(artifact_source())
        artifact = base["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]
        artifact["verified_at"] = "2026-09-02T00:00:00Z"
        self.assertIn("full-date", self.rejects(base))
        artifact["verified_at"] = None
        self.assertIn("full-date", self.rejects(base))
        artifact["verified_at"] = "2026-02-30"
        self.assertIn("not a real date", self.rejects(base))

    def test_source_ref_variants_are_closed(self):
        base = feed_from(artifact_source())
        artifact = base["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]
        artifact["source_ref"] = {"kind": "git_branch", "repo_id": "a/b", "revision": "0" * 40}
        self.assertIn("source_ref.kind", self.rejects(base))
        # One variant's fields under the other variant's kind.
        artifact["source_ref"] = {
            "kind": "ollama_library_tag", "library_tag": "qwen3:8b", "digest": "sha256:" + "a" * 64,
        }
        self.assertIn("source_ref.kind", self.rejects(base))
        artifact["source_ref"] = {
            "kind": "huggingface_revision", "repo_id": "mlx-community/Qwen3-8B-4bit",
            "revision": "545dc4251c05440727734bcd94334791f6ab0192", "mirror": "https://example.invalid",
        }
        self.assertIn("unknown fields", self.rejects(base))

    def test_mutable_revision_is_rejected(self):
        base = feed_from(artifact_source())
        base["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["source_ref"]["revision"] = "main"
        self.assertIn("revision", self.rejects(base))

    # --- AC-CAT-4: release binding --------------------------------------------

    def test_release_binding_disagreement_fails_closed(self):
        for field, value in (
            ("version", "published-2026-10-01-v1"),
            ("release_id", "published-2026-10-01-v1"),
            ("generated_at", "2026-09-03T00:00:00Z"),
            ("policy_version", "autotune-policy-v2"),
            ("candidate_catalog_sha256", "c" * 64),
            ("source", "operator_curated_something_else"),
        ):
            with self.subTest(field=field):
                feed = feed_from(artifact_source())
                feed[field] = value
                self.rejects(feed)

    # --- AC-CAT-5 / AC-CAT-6 / AC-CAT-11: primary-artifact consistency ---------

    def test_primary_artifact_must_match_the_candidate_row(self):
        key = "qwen3-8b"
        for field, value in (
            ("hash", "d" * 64),
            ("min_ram_gb", 99),
        ):
            with self.subTest(field=field):
                feed = feed_from(artifact_source())
                feed["models"][key]["artifacts"]["mlx-4bit"][field] = value
                self.assertIn(field, self.rejects(feed))
        feed = feed_from(artifact_source())
        feed["models"][key]["artifacts"]["mlx-4bit"]["source_ref"]["repo_id"] = "mlx-community/Other-8B-4bit"
        self.assertIn("repo_id", self.rejects(feed))
        feed = feed_from(artifact_source())
        feed["models"][key]["artifacts"]["mlx-4bit"]["source_ref"]["revision"] = "0" * 40
        self.assertIn("revision", self.rejects(feed))

    def test_recommendable_row_requires_a_verified_primary_and_a_rate_class(self):
        feed = feed_from(artifact_source())
        artifact = feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]
        artifact["verification_status"] = "declared"
        artifact["verified_at"] = None
        self.assertIn("requires a verified primary artifact", self.rejects(feed))
        feed = feed_from(artifact_source())
        del feed["models"]["qwen3-8b"]["rate_class"]
        self.assertIn("must declare a rate_class", self.rejects(feed))

    def test_listed_row_requires_a_verified_primary_artifact(self):
        candidate = copy.deepcopy(CANDIDATE_OBJ)
        candidate["rows"]["qwen3-8b"]["runtime_status"] = "listed"
        feed = feed_from(artifact_source())
        # A `listed` row needs no rate class, but still needs verified bytes.
        del feed["models"]["qwen3-8b"]["rate_class"]
        self.validate(feed, candidate)
        artifact = feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]
        artifact["verification_status"] = "declared"
        artifact["verified_at"] = None
        self.assertIn("requires a verified primary artifact", self.rejects(feed, candidate))

    def test_candidate_row_may_stay_declared_but_must_still_be_identity_bound(self):
        candidate = copy.deepcopy(CANDIDATE_OBJ)
        candidate["rows"]["qwen3-8b"]["runtime_status"] = "candidate"
        feed = feed_from(artifact_source())
        artifact = feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]
        artifact["verification_status"] = "declared"
        artifact["verified_at"] = None
        del feed["models"]["qwen3-8b"]["rate_class"]
        self.validate(feed, candidate)
        artifact["hash"] = "e" * 64
        self.assertIn("hash", self.rejects(feed, candidate))

    def test_listed_row_without_a_model_entry_fails_closed(self):
        feed = feed_from(artifact_source())
        del feed["models"]["qwen3-8b"]
        self.assertIn("no artifact-feed model entry", self.rejects(feed))

    def test_model_key_absent_from_the_candidate_catalog_fails_closed(self):
        feed = feed_from(artifact_source())
        clone = copy.deepcopy(feed["models"]["qwen3-8b"])
        clone["artifacts"]["mlx-4bit"]["hash"] = "7" * 64
        feed["models"]["not-a-catalog-key"] = clone
        self.assertIn("absent from the candidate catalog", self.rejects(feed))

    # --- AC-CAT-16: closed identity matrix + GGUF digest binding ---------------

    def test_generator_refuses_mlxlm_loopback_below_the_consumer_floor(self):
        # SPEC-023 v0.17.1 rollout gate (#1690 M8 audit R1 ARCH M1).
        models = {"qwen3-8b": {"artifacts": {"mlx-4bit": {
            "runtime_format": "mlx_safetensors",
            "source_ref": {"kind": "huggingface_revision"},
            "allowed_runtime_sources": ["mlx_cache", "mlxlm_loopback"],
        }}}}
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_feed_consumer_floor(models)
        self.assertIn("consumer floor", str(caught.exception))
        catalog_release.require_feed_consumer_floor(models, floor=(0, 17, 0))
        native = {"qwen3-8b": {"artifacts": {"mlx-4bit": {
            "runtime_format": "mlx_safetensors",
            "source_ref": {"kind": "huggingface_revision"},
            "allowed_runtime_sources": ["mlx_cache"],
        }}}}
        catalog_release.require_feed_consumer_floor(native)
        self.assertEqual(catalog_release.ARTIFACT_FEED_CONSUMER_FLOOR, (0, 16, 0))

    def test_generator_refuses_omlx_loopback_below_the_consumer_floor(self):
        # SPEC-023 v0.20.0 rollout gate (#1690 M9): the same rule as mlxlm.
        models = {"qwen3-8b": {"artifacts": {"mlx-4bit": {
            "runtime_format": "mlx_safetensors",
            "source_ref": {"kind": "huggingface_revision"},
            "allowed_runtime_sources": ["mlx_cache", "omlx_loopback"],
        }}}}
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.require_feed_consumer_floor(models, floor=(0, 17, 0))
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.require_feed_consumer_floor(models, floor=(0, 18, 0))
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.require_feed_consumer_floor(models, floor=(0, 19, 0))
        catalog_release.require_feed_consumer_floor(models, floor=(0, 20, 0))

    def test_generator_refuses_huggingface_gguf_below_its_source_kind_floor(self):
        artifact = huggingface_gguf_artifact()
        models = {"qwen3-8b": {"artifacts": {"gguf-q4-k-m": artifact}}}
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_feed_consumer_floor(models, floor=(0, 15, 99))
        self.assertIn("source_ref.kind", str(caught.exception))
        catalog_release.require_feed_consumer_floor(models, floor=(0, 16, 0))

    def test_mlx_artifact_may_allow_omlx_loopback(self):
        # SPEC-023 v0.20.0 / SPEC-010 1.14 R009 (#1690 M9).
        feed = feed_from(artifact_source())
        feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["allowed_runtime_sources"] = ["mlx_cache", "mlxlm_loopback", "omlx_loopback"]
        self.validate(feed)

    def test_mlx_artifact_may_allow_mlxlm_loopback(self):
        # SPEC-023 v0.17.0 / SPEC-010-R009 (#1690 M8).
        feed = feed_from(artifact_source())
        feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["allowed_runtime_sources"] = ["mlx_cache", "mlxlm_loopback"]
        self.validate(feed)

    def test_illegal_identity_tuples_are_rejected(self):
        cases = {
            "mlx with gguf algorithm": ("mlx-4bit", {"hash_algorithm": "macprovider.gguf-file.v1"}),
            "mlx allowing a loopback adapter": ("mlx-4bit", {"allowed_runtime_sources": ["mlx_cache", "ollama_loopback"]}),
        }
        for label, (artifact_id, patch) in cases.items():
            with self.subTest(label):
                feed = feed_from(artifact_source())
                feed["models"]["qwen3-8b"]["artifacts"][artifact_id].update(patch)
                self.rejects(feed)

        gguf_cases = {
            "gguf with snapshot-manifest algorithm": {"hash_algorithm": "macprovider.snapshot-manifest.v1"},
            "gguf allowing mlx_cache": {"allowed_runtime_sources": ["mlx_cache"]},
            "gguf allowing mlxlm_loopback": {"allowed_runtime_sources": ["mlxlm_loopback"]},
            "gguf allowing omlx_loopback": {"allowed_runtime_sources": ["omlx_loopback"]},
            "unknown runtime_format": {"runtime_format": "onnx"},
        }
        for label, patch in gguf_cases.items():
            with self.subTest(label):
                feed = feed_from(artifact_source())
                artifact = gguf_artifact()
                artifact.update(patch)
                feed["models"]["qwen3-8b"]["artifacts"]["gguf-q4-k-m"] = artifact
                self.rejects(feed)

    def test_huggingface_gguf_file_path_contract(self):
        for path in ("Test-Model-Q4_K_M.gguf", "nested/Test-Model-Q4_K_M.gguf"):
            with self.subTest(accept=path):
                feed = feed_from(artifact_source())
                feed["models"]["qwen3-8b"]["artifacts"]["gguf-q4-k-m"] = huggingface_gguf_artifact(path)
                self.validate(feed)

        for path in (
            "/Test-Model-Q4_K_M.gguf",
            "./Test-Model-Q4_K_M.gguf",
            "nested/../Test-Model-Q4_K_M.gguf",
            "Test-Model-Q4_K_M.bin",
            "a" * 251 + ".gguf",
        ):
            with self.subTest(reject=path[:32]):
                feed = feed_from(artifact_source())
                feed["models"]["qwen3-8b"]["artifacts"]["gguf-q4-k-m"] = huggingface_gguf_artifact(path)
                self.assertIn("file_path", self.rejects(feed))

        for forbidden in ("digest", "library_tag"):
            with self.subTest(forbidden=forbidden):
                feed = feed_from(artifact_source())
                artifact = huggingface_gguf_artifact()
                artifact["source_ref"][forbidden] = "sha256:" + GGUF_HASH if forbidden == "digest" else "test:q4"
                feed["models"]["qwen3-8b"]["artifacts"]["gguf-q4-k-m"] = artifact
                self.assertIn("unknown fields", self.rejects(feed))

        feed = feed_from(artifact_source())
        artifact = gguf_artifact()
        artifact["source_ref"]["file_path"] = "Test-Model-Q4_K_M.gguf"
        feed["models"]["qwen3-8b"]["artifacts"]["gguf-q4-k-m"] = artifact
        self.assertIn("unknown fields", self.rejects(feed))

        feed = feed_from(artifact_source())
        feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["source_ref"]["file_path"] = "model.gguf"
        self.assertIn("unknown fields", self.rejects(feed))

    def test_verified_artifact_may_not_allow_openai_compatible_loopback(self):
        feed = feed_from(artifact_source())
        artifact = gguf_artifact()
        artifact["verification_status"] = "verified"
        artifact["verified_at"] = "2026-09-02"
        artifact["allowed_runtime_sources"] = ["ollama_loopback", "openai_compatible_loopback"]
        feed["models"]["qwen3-8b"]["artifacts"]["gguf-q4-k-m"] = artifact
        self.assertIn("openai_compatible_loopback", self.rejects(feed))
        artifact["verification_status"] = "declared"
        artifact["verified_at"] = None
        self.validate(feed)

    def test_gguf_source_digest_must_equal_sha256_plus_hash(self):
        feed = feed_from(artifact_source())
        artifact = gguf_artifact()
        feed["models"]["qwen3-8b"]["artifacts"]["gguf-q4-k-m"] = artifact
        self.validate(feed)
        for bad_digest in (
            "sha256:" + "c" * 64,
            GGUF_HASH,
            "sha256:" + GGUF_HASH.upper(),
        ):
            with self.subTest(bad_digest[:16]):
                artifact["source_ref"]["digest"] = bad_digest
                self.rejects(feed)

    # --- AC-CAT-18: one hash resolves to one pricing identity ------------------

    def test_duplicate_hash_under_two_model_keys_fails_closed(self):
        feed = feed_from(artifact_source())
        shared = copy.deepcopy(feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"])
        shared["verification_status"] = "declared"
        shared["verified_at"] = None
        feed["models"]["qwen3-32b"]["artifacts"]["mlx-8b-clone"] = shared
        self.assertIn("resolve to exactly one pricing identity", self.rejects(feed))

    def test_duplicate_hash_under_one_model_key_fails_closed(self):
        feed = feed_from(artifact_source())
        clone = copy.deepcopy(feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"])
        clone["verification_status"] = "declared"
        clone["verified_at"] = None
        feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit-copy"] = clone
        self.assertIn("resolve to exactly one pricing identity", self.rejects(feed))

    def test_candidate_conflicting_hash_check_still_runs_independently(self):
        # Neither check subsumes the other: the candidate-catalog check rejects two
        # different model_sha256 values under ONE normalized model_id.
        candidate = copy.deepcopy(CANDIDATE_OBJ)
        candidate["rows"]["qwen3-8b-alias"] = copy.deepcopy(candidate["rows"]["qwen3-8b"])
        candidate["rows"]["qwen3-8b-alias"]["model_sha256"] = "f" * 64
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.validate_candidate(catalog_release.canonical_bytes(candidate))
        self.assertIn("conflicting", str(caught.exception))

    # --- AC-CAT-19: artifact_id grammar ---------------------------------------

    def test_artifact_id_grammar(self):
        for bad_id in ("MLX-4bit", "mlx_4bit", "-mlx", "", "a" * 65, "mlx 4bit"):
            with self.subTest(bad_id):
                feed = feed_from(artifact_source())
                model = feed["models"]["qwen3-8b"]
                model["artifacts"][bad_id] = model["artifacts"].pop("mlx-4bit")
                model["primary_artifact_id"] = bad_id
                self.rejects(feed)
        feed = feed_from(artifact_source())
        model = feed["models"]["qwen3-8b"]
        model["artifacts"]["a" * 64] = model["artifacts"].pop("mlx-4bit")
        model["primary_artifact_id"] = "a" * 64
        self.validate(feed)

    def test_primary_artifact_id_must_name_an_mlx_artifact_of_the_model(self):
        feed = feed_from(artifact_source())
        feed["models"]["qwen3-8b"]["primary_artifact_id"] = "not-present"
        self.assertIn("does not name an artifact", self.rejects(feed))
        feed = feed_from(artifact_source())
        model = feed["models"]["qwen3-8b"]
        model["artifacts"]["gguf-q4-k-m"] = gguf_artifact()
        model["primary_artifact_id"] = "gguf-q4-k-m"
        self.assertIn("must name an mlx_safetensors artifact", self.rejects(feed))


class ArtifactSourceTest(unittest.TestCase):
    def test_committed_source_validates_and_seeds_every_catalog_row(self):
        source = catalog_release.validate_artifact_source(ARTIFACT_SOURCE_BYTES, CANDIDATE_OBJ)
        self.assertEqual(sorted(source["models"]), sorted(CANDIDATE_OBJ["rows"]))
        for key, model in source["models"].items():
            primary = model["artifacts"][model["primary_artifact_id"]]
            self.assertEqual(primary["hash"], CANDIDATE_OBJ["rows"][key]["model_sha256"])
            self.assertGreater(primary["size_bytes"], 0)
        gguf = source["models"]["meta-llama/llama-3.2-3b-instruct"]["artifacts"]["gguf-q4-k-m"]
        self.assertEqual(gguf["hash"], "6c1a2b41161032677be168d354123594c0e6e67d2b9227c84f296ad037c728ff")
        self.assertEqual(gguf["source_ref"]["file_path"], "Llama-3.2-3B-Instruct-Q4_K_M.gguf")

    def test_source_schema_is_closed(self):
        base = json.loads(ARTIFACT_SOURCE_BYTES)
        for mutate in (
            lambda value: value.update({"generated_at": "2026-09-02T00:00:00Z"}),
            lambda value: value.update({"schema_version": "macprovider.autotune-artifacts-source.v2"}),
            lambda value: value.pop("models"),
            lambda value: value.update({"source": "operator_curated_something_else"}),
        ):
            with self.subTest(repr(mutate)):
                value = copy.deepcopy(base)
                mutate(value)
                with self.assertRaises(catalog_release.CatalogError):
                    catalog_release.validate_artifact_source(canonical(value), CANDIDATE_OBJ)

    def test_generation_fails_closed_on_an_unmeasured_artifact(self):
        source_obj = json.loads(ARTIFACT_SOURCE_BYTES)
        source_obj["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["size_bytes"] = None
        source = catalog_release.validate_artifact_source(canonical(source_obj), CANDIDATE_OBJ)
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.build_artifact_feed(source, CANDIDATE_BYTES, CANDIDATE_OBJ)
        self.assertIn("size_bytes must be measured", str(caught.exception))

    def test_build_is_deterministic_and_canonical(self):
        source = artifact_source()
        first = catalog_release.build_artifact_feed(source, CANDIDATE_BYTES, CANDIDATE_OBJ)
        second = catalog_release.build_artifact_feed(copy.deepcopy(source), CANDIDATE_BYTES, CANDIDATE_OBJ)
        self.assertEqual(first, second)
        self.assertEqual(first, canonical(json.loads(first)))


class Bonsai2BCandidateStagingTest(unittest.TestCase):
    """A verified artifact must not imply buyer admission or recommendation."""

    KEY = "prism-ml/ternary-bonsai-2-2b-mlx-2bit"

    def test_candidate_identity_and_measured_artifact_remain_bound(self):
        row = CANDIDATE_OBJ["rows"][self.KEY]
        source = catalog_release.validate_artifact_source(ARTIFACT_SOURCE_BYTES, CANDIDATE_OBJ)
        model = source["models"][self.KEY]
        artifact = model["artifacts"][model["primary_artifact_id"]]
        self.assertEqual(row["model_id"], "prism-ml/Ternary-Bonsai-2-2B-mlx-2bit")
        self.assertEqual(row["model_revision"], "1c6cbae21f8c38830ce337972b46fdae7b18eaaa")
        self.assertEqual(row["model_sha256"], "fe25aaa59aeb54f5ce080818b28808286d26283a61200cb1efb377ac7db62262")
        self.assertEqual(row["min_ram_gb"], 3)
        self.assertEqual(artifact["min_ram_gb"], 3)
        self.assertEqual(artifact["size_bytes"], 1213282532)
        self.assertEqual(artifact["allowed_runtime_sources"], ["mlx_cache"])
        self.assertEqual(artifact["runtime_format"], "mlx_safetensors")
        self.assertEqual(artifact["verification_status"], "verified")
        self.assertEqual(model["rate_class"], "class-3b")
        self.assertEqual(row["bench_gate"]["min_sustained_tps"], 44.0326)
        self.assertEqual(row["bench_gate"]["max_4k_ttft_ms"], 12458)
        self.assertIn("12457.35 ms", row["bench_gate"]["provenance"]["notes"])
        self.assertFalse(any("bonsai" in key and "4b" in key for key in CANDIDATE_OBJ["rows"]))

    def test_listing_is_not_recommendation(self):
        # #2154: listed (coldstart_slot, 8 GB tier target), never recommendable
        # in the release that lists it, so the 8 GB preference stays inactive.
        self.assertEqual(CANDIDATE_OBJ["rows"][self.KEY]["runtime_status"], "listed")
        demand = catalog_release.validate_demand(DEMAND_BYTES)["rows"][self.KEY]
        self.assertEqual(demand, {"demand_weight": 0, "min_provider_target": 0,
                                  "rank": None, "recommendable": False})
        current = catalog_release.candidate_admission_tiers(CANDIDATE_OBJ)
        previous = dict(current)
        previous[self.KEY] = catalog_release.CANDIDATE_ADMISSION_TIER["candidate"]
        self.assertEqual(len(catalog_release.intake_transitions(previous, current)), 1)
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.require_intake_decision(CANDIDATE_OBJ, previous, None, activation=False)


class RateCardSourceTest(unittest.TestCase):
    """SPEC-023 §3.3.1 rules 3-9 (AC-CAT-8, AC-CAT-9, AC-CAT-10, AC-CAT-14)."""

    def test_committed_source_reproduces_the_published_rows_byte_for_byte(self):
        """AC-CAT-10: the first class-expanded release publishes a `rows` map
        byte-identical to the preceding release's — expanded with the COMMITTED
        artifact source's `rate_class` declarations, not an empty class map.

        Expanding against `{}` proves only that the explicit rows round-trip; it
        cannot see a key whose declared class has no rates, which is exactly the
        state the seeded source is in for `class-30b-moe` and `class-32b`.
        """
        classes = catalog_release.artifact_rate_classes(json.loads(ARTIFACT_SOURCE_BYTES))
        recommendable = {
            key for key, row in CANDIDATE_OBJ["rows"].items()
            if row["runtime_status"] == "recommendable"
        }
        demand = catalog_release.validate_demand(DEMAND_BYTES)["rows"]
        # #2270: Ripple-65B Preview is listed at its declared class rates.
        # #2231: LFM3 1.7B is listed at its declared class rates.
        # #2154: Ternary-Bonsai-2 2B is listed at class-3b; listing does not
        # admit it for recommendation.
        # #2236: Nemotron 3.5 Lightning 30B-A3B is listed on its own
        # class-30b-moe row at the Nemotron 3 Nano price.
        # #2329: Nemotron 3.5 Bolt 74B-A9B is listed at its declared
        # class-120b-moe class rates.
        listed_priced = {
            "ricursiveai/ripple-65b-preview",
            "liquidai/lfm3-1.7b",
            "prism-ml/ternary-bonsai-2-2b-mlx-2bit",
            "nvidia/nemotron-3.5-lightning-30b-a3b",
            "nvidia/nemotron-3.5-bolt-74b-a9b",
            # #2376: the abliterated MiniMax M3.1-Flash build, class-120b-moe.
            "minimaxai/minimax-m3.1-flash-abliterated",
            # #2465: DaisyRose-27B, class-32b, priced by explicit rows at the
            # qwen3.8-27b rates.
            "radixark/daisyrose-27b",
            # #2466: Sage S2.1 Flash, class-120b-moe, priced by an explicit row
            # at the zai-org/glm-5.3-flash rates.
            "hygaard/sage-s2.1-flash-oq4e-mtp",
        }
        for key in listed_priced:
            self.assertEqual(CANDIDATE_OBJ["rows"][key]["runtime_status"], "listed")
            self.assertIs(demand[key]["recommendable"], False)
            self.assertIsNone(demand[key]["rank"])
        # All recommendable rows remain class-bound; only the priced listed
        # rows extend the priced set. Other listed rows need no rate_class.
        self.assertEqual(set(classes), recommendable | listed_priced)
        # #2189: the uncensored build serves serially, so its demand weight
        # stays at the cold-start floor and it never outranks the base row.
        self.assertLess(demand["zai-org/glm-5.3-flash-uncensored"]["demand_weight"],
                        demand["zai-org/glm-5.3-flash"]["demand_weight"])
        # #2452: the abliterated DeepSeek V4-Flash build is recommendable. It is
        # a derived market row with no demand signal of its own, so the
        # market-pegged release holds it at rank null and
        # min(previous weight 0.15, lowest cohort weight); it never outranks
        # the base row.
        self.assertIn("deepseek/deepseek-v4-flash-abliterated", recommendable)
        self.assertIsNone(demand["deepseek/deepseek-v4-flash-abliterated"]["rank"])
        # The market evidence lives under the most recent market-pegged release
        # in the ledger; later non-market releases (e.g. listing a new model
        # with an explicit rate row) reuse its demand hold ceiling.
        ledger = catalog_release.validate_release_ledger((CATALOG / "release-ledger.json").read_bytes())
        ordered = sorted(ledger["releases"],
                         key=lambda rid: catalog_release.release_order_key(rid, ledger["releases"][rid]))
        pricing_release = next(
            rid for rid in reversed(ordered[:ordered.index(CANDIDATE_OBJ["version"]) + 1])
            if (ROOT / "docs/research/openrouter-snapshots" / rid / "openrouter-demand-rank-proposal.json").is_file()
        )
        market_demand = json.loads((ROOT / "docs/research/openrouter-snapshots"
                                    / pricing_release / "openrouter-demand-rank-proposal.json").read_text())
        self.assertEqual(demand["deepseek/deepseek-v4-flash-abliterated"]["demand_weight"],
                         min(0.15, openrouter_pricing_engine.demand_hold_ceiling(market_demand["rows"])))
        self.assertLessEqual(demand["deepseek/deepseek-v4-flash-abliterated"]["demand_weight"],
                             demand["deepseek/deepseek-v4-flash"]["demand_weight"])
        # #2467: Inkling-2-Mini is recommendable on its own class-30b-moe row
        # at the pre-2026-11-30 gemma-4-26b-a4b-it rates (class-priced, so the
        # OpenRouter reprice of gemma does not move it), demand weight at the
        # cold-start floor.
        self.assertIn("thinkingmachines/inkling-2-mini", recommendable)
        self.assertEqual(classes["thinkingmachines/inkling-2-mini"], "class-30b-moe")
        self.assertEqual(demand["thinkingmachines/inkling-2-mini"]["demand_weight"], 0.15)
        self.assertEqual(json.loads(RATE_CARD_SOURCE_BYTES)["rows"]["thinkingmachines/inkling-2-mini"],
                         {"prompt_rate_per_mtok": 60000, "prompt_cache_hit_rate_per_mtok": 15000, "completion_rate_per_mtok": 240000})
        # #2189: MiniMax M3.1-Flash is recommendable at its class-120b-moe
        # class rate, with its demand weight at the cold-start floor.
        for key, rate_class in CLASS_ONLY_RECOMMENDABLE.items():
            self.assertIn(key, recommendable)
            self.assertEqual(classes[key], rate_class)
            self.assertNotIn(key, json.loads(RATE_CARD_SOURCE_BYTES)["rows"])
        self.assertEqual(demand["minimaxai/minimax-m3.1-flash"]["demand_weight"], 0.15)
        source = catalog_release.validate_rate_card_source(RATE_CARD_SOURCE_BYTES)
        expanded = catalog_release.expand_rate_card(source, classes, CANDIDATE_OBJ)
        self.assertEqual(expanded, RATE_CARD_BYTES)
        published = json.loads(RATE_CARD_BYTES)
        self.assertEqual(json.loads(expanded)["rows"], published["rows"])

    def test_every_committed_key_resolves_a_rate_row_through_its_declared_class(self):
        """AC-CAT-10 / §3.3.1 rules 5+7: each recommendable key resolves to a
        concrete published row, by exact key or by `NormalizeModelKey`, even where
        its declared class carries no rates (`class-32b`)."""
        classes = catalog_release.artifact_rate_classes(json.loads(ARTIFACT_SOURCE_BYTES))
        rows = json.loads(RATE_CARD_BYTES)["rows"]
        unseeded = set(classes.values()) - set(json.loads(RATE_CARD_SOURCE_BYTES)["classes"])
        self.assertEqual(unseeded, {"class-32b"})
        for key in sorted(classes):
            with self.subTest(key):
                normalized = catalog_release.normalize_model_key(key)
                self.assertTrue(
                    (key in rows and key != "default") or (normalized in rows and normalized != "default"),
                    f"{key!r} resolves to no published rate row",
                )

    def test_normalized_explicit_row_is_not_republished_under_the_feed_spelling(self):
        """§3.3.1 rule 5: resolving an explicit row through `NormalizeModelKey`
        publishes NO second row for the un-normalized spelling — adding one would
        change the published bytes."""
        classes = catalog_release.artifact_rate_classes(json.loads(ARTIFACT_SOURCE_BYTES))
        self.assertEqual(classes["nvidia/nemotron-3-nano-30b-a3b"], "class-30b-moe")
        source = catalog_release.validate_rate_card_source(RATE_CARD_SOURCE_BYTES)
        rows = json.loads(catalog_release.expand_rate_card(source, classes, CANDIDATE_OBJ))["rows"]
        self.assertNotIn("nvidia/nemotron-3-nano-30b-a3b", rows)
        self.assertIn("nemotron-3-nano-30b-a3b", rows)

    def test_missing_class_rates_still_fail_when_no_explicit_row_resolves(self):
        """Normalized resolution is not a bypass: a key with neither an explicit
        row nor class rates still fails the release closed."""
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        del source["rows"]["nemotron-3-nano-30b-a3b"]
        source["classes"].pop("class-30b-moe", None)
        source = catalog_release.validate_rate_card_source(canonical(source))
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.expand_rate_card(
                source, {"nvidia/nemotron-3-nano-30b-a3b": "class-30b-moe"}, CANDIDATE_OBJ
            )
        self.assertIn("no rates for that class", str(caught.exception))

    def test_source_rows_must_be_normalized_model_keys(self):
        """§3.3.1 rule 3: `rows` maps NORMALIZED keys. Billing resolves exact
        spelling before `NormalizeModelKey`, so an explicit row under an
        un-normalized spelling would price one model two ways."""
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        source["rows"]["nvidia/nemotron-3-nano-30b-a3b"] = dict(source["rows"]["nemotron-3-nano-30b-a3b"])
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.validate_rate_card_source(canonical(source))
        self.assertIn("normalized model key", str(caught.exception))
        self.assertIn("'nemotron-3-nano-30b-a3b'", str(caught.exception))

    def test_class_expansion_materialises_under_the_normalized_key(self):
        """§3.3.1 rule 4: the published and coordinator rows carry the SAME
        normalized key, so a class-only artifact key whose spelling changes under
        `NormalizeModelKey` publishes its row under the normalized spelling — the
        one every equivalent served identifier resolves to — never the raw one."""
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        del source["rows"]["nemotron-3-nano-30b-a3b"]
        source["classes"]["class-30b-moe"] = {
            "completion_rate_per_mtok": 5, "prompt_cache_hit_rate_per_mtok": 3, "prompt_rate_per_mtok": 4,
        }
        source = catalog_release.validate_rate_card_source(canonical(source))
        expanded = json.loads(catalog_release.expand_rate_card(
            source, {**CLASS_ONLY_RECOMMENDABLE, "nvidia/nemotron-3-nano-30b-a3b": "class-30b-moe"}, CANDIDATE_OBJ
        ))["rows"]
        self.assertNotIn("nvidia/nemotron-3-nano-30b-a3b", expanded)
        self.assertEqual(expanded["nemotron-3-nano-30b-a3b"]["completion_rate_per_mtok"], 5)
        self.assertEqual(
            catalog_release.normalize_model_key("nvidia/nemotron-3-nano-30b-a3b"), "nemotron-3-nano-30b-a3b"
        )

    def test_conflicting_classes_under_one_normalized_key_fail_closed(self):
        """Two artifact keys that are one model after normalization must declare
        one class; otherwise sort order would silently pick the price."""
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        del source["rows"]["qwen3-8b"]
        source = catalog_release.validate_rate_card_source(canonical(source))
        self.assertEqual(catalog_release.normalize_model_key("mlx-community/qwen3-8b-4bit"), "qwen3-8b")
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.expand_rate_card(
                source,
                {**CLASS_ONLY_RECOMMENDABLE, "qwen3-8b": "class-8b", "mlx-community/qwen3-8b-4bit": "class-3b"},
                CANDIDATE_OBJ,
            )
        self.assertIn("both normalize to 'qwen3-8b'", str(caught.exception))
        # The same class under both spellings is one row, published once.
        expanded = json.loads(catalog_release.expand_rate_card(
            source,
            {**CLASS_ONLY_RECOMMENDABLE, "qwen3-8b": "class-8b", "mlx-community/qwen3-8b-4bit": "class-8b"},
            CANDIDATE_OBJ,
        ))["rows"]
        self.assertNotIn("mlx-community/qwen3-8b-4bit", expanded)
        self.assertEqual(
            {field: expanded["qwen3-8b"][field] for field in catalog_release.RATE_CREDIT_FIELDS},
            source["classes"]["class-8b"],
        )

    def test_global_multiplier_ppm_is_bounded_to_the_coordinator_int64_domain(self):
        """The coordinator parses `rewards.global_multiplier` into an int64 ppm;
        a wider source integer is rejected at parse time, before parity."""
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        source["global_multiplier_ppm"] = 2 ** 63
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.validate_rate_card_source(canonical(source))
        self.assertIn("64-bit", str(caught.exception))
        source["global_multiplier_ppm"] = 2 ** 63 - 1
        catalog_release.validate_rate_card_source(canonical(source))

    def test_published_rate_card_rejects_an_unnormalized_row_key(self):
        """The normalized-key invariant lives in the SHARED validator, so
        `verify-directory` enforces it on bytes it did not generate."""
        value = json.loads(RATE_CARD_BYTES)
        value["rows"]["mlx-community/qwen3-8b-4bit"] = dict(value["rows"]["qwen3-8b"])
        value["version"] = ""
        value["version"] = catalog_release.rate_card_projection_hash(value)
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.validate_rate_card(catalog_release.canonical_sorted_bytes(value))
        self.assertIn("must be the SPEC-005 normalized model key ('qwen3-8b')", str(caught.exception))

    def test_published_schema_is_unchanged(self):
        """AC-CAT-8: no `classes` key, no per-row class field, §3.3 projection hash."""
        source = catalog_release.validate_rate_card_source(RATE_CARD_SOURCE_BYTES)
        published = catalog_release.validate_rate_card(
            catalog_release.expand_rate_card(source, CLASS_ONLY_RECOMMENDABLE, CANDIDATE_OBJ)
        )
        self.assertNotIn("classes", published)
        for row in published["rows"].values():
            self.assertNotIn("rate_class", row)
        self.assertEqual(published["version"], catalog_release.rate_card_projection_hash(published))

    def test_class_expansion_fills_a_key_with_no_explicit_row(self):
        """AC-CAT-9: a key with only a `rate_class` publishes a concrete row."""
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        del source["rows"]["qwen3-8b"]
        source = catalog_release.validate_rate_card_source(canonical(source))
        expanded = json.loads(catalog_release.expand_rate_card(
            source, {**CLASS_ONLY_RECOMMENDABLE, "qwen3-8b": "class-8b"}, CANDIDATE_OBJ
        ))
        self.assertEqual(
            {field: expanded["rows"]["qwen3-8b"][field] for field in catalog_release.RATE_CREDIT_FIELDS},
            source["classes"]["class-8b"],
        )

    def test_explicit_row_beats_class_expansion(self):
        """AC-CAT-9 precedence: the explicit row publishes verbatim."""
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        source["classes"]["class-8b"] = {
            "completion_rate_per_mtok": 1, "prompt_cache_hit_rate_per_mtok": 1, "prompt_rate_per_mtok": 1,
        }
        # A sentinel explicit row no class or production row carries, so the
        # assertion cannot pass by coincidence with a class or market rate.
        sentinel = {
            "completion_rate_per_mtok": 777001, "prompt_cache_hit_rate_per_mtok": 77701, "prompt_rate_per_mtok": 777003,
        }
        source["rows"]["qwen3-8b"] = sentinel
        source = catalog_release.validate_rate_card_source(canonical(source))
        expanded = json.loads(catalog_release.expand_rate_card(
            source, {**CLASS_ONLY_RECOMMENDABLE, "qwen3-8b": "class-8b"}, CANDIDATE_OBJ
        ))
        self.assertEqual(
            {field: expanded["rows"]["qwen3-8b"][field] for field in sentinel},
            sentinel,
        )

    def test_missing_class_rates_fail_the_release_closed(self):
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        del source["rows"]["qwen3-8b"]
        source = catalog_release.validate_rate_card_source(canonical(source))
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.expand_rate_card(source, {"qwen3-8b": "class-32b"}, CANDIDATE_OBJ)
        self.assertIn("no rates for that class", str(caught.exception))

    def test_recommendable_row_with_no_resolvable_rate_row_fails_closed(self):
        """AC-CAT-10: no orphan `recommendable` row; `default` does not satisfy it."""
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        del source["rows"]["qwen3-8b"]
        source = catalog_release.validate_rate_card_source(canonical(source))
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.expand_rate_card(source, CLASS_ONLY_RECOMMENDABLE, CANDIDATE_OBJ)
        self.assertIn("resolves to no rate-card row", str(caught.exception))

    def test_normalized_key_satisfies_the_rule_seven_invariant(self):
        # `nvidia/nemotron-3-nano-30b-a3b` has no exact row; it resolves through
        # NormalizeModelKey to `nemotron-3-nano-30b-a3b`.
        self.assertNotIn("nvidia/nemotron-3-nano-30b-a3b", json.loads(RATE_CARD_BYTES)["rows"])
        catalog_release.require_recommendable_rate_rows(
            CANDIDATE_OBJ, catalog_release.validate_rate_card(RATE_CARD_BYTES)
        )

    def test_normalize_model_key_matches_the_go_implementation(self):
        """Pin the Python port against `billing.NormalizeModelKey` through the
        SHARED case table.

        Duplicating expectation literals on each side is not a drift detector: a
        Go change would leave this green. Both sides read
        `scripts/tests/fixtures/normalize_model_key_cases.json`, and the Go half
        is `phase4-coordinator/internal/billing/normalize_model_key_cases_test.go`,
        so a change to either implementation alone turns one of them red.
        """
        table = json.loads(NORMALIZE_CASES_PATH.read_text())
        self.assertEqual(table["schema_version"], "macprovider.normalize-model-key-cases.v1")
        self.assertTrue(table["cases"])
        go_path = ROOT / "phase4-coordinator" / "internal" / "billing" / "normalize_model_key_cases_test.go"
        if go_path.exists():
            self.assertIn("normalize_model_key_cases.json", go_path.read_text())
        for case in table["cases"]:
            with self.subTest(case["input"]):
                self.assertEqual(catalog_release.normalize_model_key(case["input"]), case["expected"])


class ReleaseSnapshotBindingTest(unittest.TestCase):
    def test_feed_schema_a_has_no_snapshot_fields(self):
        demand = json.loads(DEMAND_BYTES)
        rate_card = json.loads(RATE_CARD_BYTES)
        self.assertNotIn('source_snapshot', demand)
        self.assertNotIn('source_snapshot', rate_card)
        catalog_release.validate_demand(canonical(demand))
        catalog_release.validate_rate_card(canonical(rate_card))
        catalog_release.validate_release_inputs(CANDIDATE_OBJ, demand, rate_card)

    def test_published_snapshot_fields_fail_closed(self):
        demand = json.loads(DEMAND_BYTES)
        rate_card = json.loads(RATE_CARD_BYTES)
        for value in (demand, rate_card):
            value["source_snapshot"] = {"content_digest": "sha256:" + "a" * 64}
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.validate_demand(canonical(demand))
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.validate_rate_card(canonical(rate_card))

    def test_published_openrouter_fields_fail_closed(self):
        demand = json.loads(DEMAND_BYTES)
        first_key = next(iter(demand["rows"]))
        demand["rows"][first_key]["or_completion_tokens_30d"] = "0"
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.validate_demand(canonical(demand))

    def test_source_top_level_is_closed(self):
        base = json.loads(RATE_CARD_SOURCE_BYTES)
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.validate_rate_card_source(canonical({**base, "notes": "x"}))
        for field in sorted(base):
            with self.subTest(field):
                value = {key: item for key, item in base.items() if key != field}
                with self.assertRaises(catalog_release.CatalogError):
                    catalog_release.validate_rate_card_source(canonical(value))
        for field, bad in (
            ("schema_version", "macprovider.rate-card-source.v2"),
            ("usd_per_million_credits", "1.0"),
            ("provider_share_bps", 10001),
            ("global_multiplier_ppm", "1000000"),
            ("rows", []),
            ("classes", []),
        ):
            with self.subTest(field):
                with self.assertRaises(catalog_release.CatalogError):
                    catalog_release.validate_rate_card_source(canonical({**base, field: bad}))

    def test_empty_rows_and_classes_are_valid(self):
        base = json.loads(RATE_CARD_SOURCE_BYTES)
        value = catalog_release.validate_rate_card_source(canonical({**base, "rows": {}, "classes": {}}))
        self.assertEqual(value["rows"], {})

    def test_class_may_not_declare_a_share_or_multiplier(self):
        base = json.loads(RATE_CARD_SOURCE_BYTES)
        for field, value in (("provider_share_bps", 9000), ("global_multiplier_ppm", 1000000)):
            with self.subTest(field):
                source = copy.deepcopy(base)
                source["classes"]["class-8b"][field] = value
                with self.assertRaises(catalog_release.CatalogError) as caught:
                    catalog_release.validate_rate_card_source(canonical(source))
                self.assertIn("unknown fields", str(caught.exception))

    def test_row_may_not_carry_a_fourth_field(self):
        base = json.loads(RATE_CARD_SOURCE_BYTES)
        base["rows"]["qwen3-8b"]["rate_class"] = "class-8b"
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.validate_rate_card_source(canonical(base))

    def test_rate_card_source_snapshot_is_rejected(self):
        source = json.loads(RATE_CARD_SOURCE_BYTES)
        source["source_snapshot"] = {"content_digest": "sha256:" + "c" * 64}
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.validate_rate_card_source(canonical(source))

    def test_unknown_class_name_is_rejected(self):
        base = json.loads(RATE_CARD_SOURCE_BYTES)
        base["classes"]["class-13b"] = dict(base["classes"]["class-8b"])
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.validate_rate_card_source(canonical(base))

    def test_the_source_is_never_the_published_feed(self):
        self.assertNotEqual(RATE_CARD_SOURCE_BYTES, RATE_CARD_BYTES)
        for name in ("release.json", "release-ledger.json"):
            self.assertNotIn("rate-card-source.json", (CATALOG / name).read_text())
        self.assertFalse((ROOT / "phase3-binary" / "dist" / "static" / "rate-card-source.json").exists())

    def test_market_peg_bind_is_never_published_or_release_bound(self):
        self.assertFalse((CATALOG / "market-peg-bind.json").exists())
        self.assertFalse((ROOT / "phase3-binary" / "dist" / "static" / "market-peg-bind.json").exists())
        for name in ("release.json", "release-ledger.json"):
            self.assertNotIn("market-peg-bind.json", (CATALOG / name).read_text())


class CoordinatorParityTest(unittest.TestCase):
    """SPEC-023 §3.3.1 rule 9 / AC-CAT-14."""

    def setUp(self):
        self.rate_card = catalog_release.validate_rate_card(RATE_CARD_BYTES)
        self.coordinator = COORDINATOR_YAML_TEXT

    def test_committed_release_is_in_parity(self):
        catalog_release.check_rate_card_parity(self.rate_card, self.coordinator)

    def test_derived_rate_rows_carry_their_base_rates_on_both_sides(self):
        """SPEC-023 §3.3.2 rule 1: every policy `derived_rate_rows` entry bills at
        its base model's rates, in the published rate card and in the coordinator
        fallback rows."""
        policy = json.loads(openrouter_pricing_engine.DEFAULT_POLICY_PATH.read_text())
        derived = openrouter_pricing_engine.derived_rate_row_index(policy)
        self.assertTrue(derived)
        published = self.rate_card["rows"]
        _, _, coordinator_rows = catalog_release.parse_coordinator_rewards(self.coordinator)
        for key, entry in derived.items():
            base_key = openrouter_pricing_engine.rate_row_key(published, entry["base_model_id"])
            self.assertIsNotNone(base_key, entry["base_model_id"])
            self.assertNotEqual(base_key, key)
            self.assertIn(key, published)
            for field in catalog_release.RATE_CREDIT_FIELDS:
                self.assertEqual(published[key][field], published[base_key][field], (key, field))
            self.assertEqual(coordinator_rows[key], coordinator_rows[base_key], key)

    def test_uncensored_rows_are_explicit_and_never_below_their_base(self):
        """#2636: an uncensored build has its own source row, priced at or above
        its censored base, and its policy `operator_rates` match that row."""
        source_rows = json.loads(RATE_CARD_SOURCE_BYTES)["rows"]
        bases = {
            "deepseek/deepseek-v4-flash-abliterated": "deepseek/deepseek-v4-flash",
            "minimaxai/minimax-m3.1-flash-abliterated": "minimaxai/minimax-m3.1-flash",
            "openuncensored/inkling-2-mini-uncensored": "thinkingmachines/inkling-2-mini",
            "qwen/qwen3.8-27b-uncensored": "qwen/qwen3.8-27b",
            "zai-org/glm-5.3-flash-uncensored": "zai-org/glm-5.3-flash",
        }
        uncensored = {key for key in CANDIDATE_OBJ["rows"]
                      if any(word in key for word in ("uncensored", "abliterated", "heretic"))}
        self.assertEqual(uncensored, set(bases))
        for key, base in bases.items():
            row, base_row = catalog_release.normalize_model_key(key), catalog_release.normalize_model_key(base)
            self.assertIn(row, source_rows)
            for field in catalog_release.RATE_CREDIT_FIELDS:
                self.assertGreaterEqual(source_rows[row][field], self.rate_card["rows"][base_row][field], (key, field))
        policy = json.loads(openrouter_pricing_engine.DEFAULT_POLICY_PATH.read_text())
        operator_set = {key: entry["operator_rates"] for key, entry in openrouter_pricing_engine.class_priced_index(policy).items()
                        if "operator_rates" in entry}
        self.assertEqual(operator_set, {key: source_rows[catalog_release.normalize_model_key(key)] for key in operator_set})
        # Venice's censored base (Mistral Small 24B) is not in the catalog.
        uncensored_keys = set(bases) | {"cognitivecomputations/dolphin-mistral-24b-venice-edition"}
        self.assertEqual(set(operator_set), {key for key in uncensored_keys if CANDIDATE_OBJ["rows"][key]["runtime_status"] == "recommendable"})

    def test_changed_credit_value_on_either_side_fails_closed(self):
        published = copy.deepcopy(self.rate_card)
        published["rows"]["qwen3-8b"]["completion_rate_per_mtok"] += 1
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.check_rate_card_parity(published, self.coordinator)
        self.assertIn("disagrees with coordinator", str(caught.exception))

        header = next(line for line in self.coordinator.splitlines() if line.startswith("    qwen3-8b:"))
        prompt = self.rate_card["rows"]["qwen3-8b"]["prompt_rate_per_mtok"]
        mutated = self.coordinator.replace(
            f"{header}\n      prompt_credits_per_mtok: {prompt}",
            f"    qwen3-8b:\n      prompt_credits_per_mtok: {prompt + 1}",
        )
        self.assertNotEqual(mutated, self.coordinator)
        with self.assertRaises(catalog_release.CatalogError):
            catalog_release.check_rate_card_parity(self.rate_card, mutated)

    def test_missing_and_extra_rows_fail_closed(self):
        published = copy.deepcopy(self.rate_card)
        published["rows"]["a-new-key"] = copy.deepcopy(published["rows"]["qwen3-8b"])
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.check_rate_card_parity(published, self.coordinator)
        self.assertIn("missing rows", str(caught.exception))

        published = copy.deepcopy(self.rate_card)
        del published["rows"]["qwen3-8b"]
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.check_rate_card_parity(published, self.coordinator)
        self.assertIn("extra rows", str(caught.exception))

    def test_per_row_share_in_the_coordinator_config_fails_closed(self):
        header = next(line for line in self.coordinator.splitlines() if line.startswith("    qwen3-8b:"))
        mutated = self.coordinator.replace(header, "    qwen3-8b:\n      provider_share_bps: 9000")
        self.assertNotEqual(mutated, self.coordinator)
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.check_rate_card_parity(self.rate_card, mutated)
        self.assertIn("not a credit field", str(caught.exception))

    def test_global_disagreement_fails_closed(self):
        for original, replacement, needle in (
            ("  provider_share: 0.90", "  provider_share: 0.80", "provider_share"),
            ("  global_multiplier: 1.0", "  global_multiplier: 1.5", "global_multiplier"),
        ):
            with self.subTest(needle):
                mutated = self.coordinator.replace(original, replacement)
                self.assertNotEqual(mutated, self.coordinator)
                with self.assertRaises(catalog_release.CatalogError) as caught:
                    catalog_release.check_rate_card_parity(self.rate_card, mutated)
                self.assertIn(needle, str(caught.exception))

    def test_emitted_coordinator_block_reparses_into_parity(self):
        block = catalog_release.coordinator_rate_card_yaml(self.rate_card)
        document = "rewards:\n  global_multiplier: 1.0\n  provider_share: 0.90\n" + block
        catalog_release.check_rate_card_parity(self.rate_card, document)


class LedgerV3Test(unittest.TestCase):
    """SPEC-023 §3.7.8 / AC-CAT-15, AC-CAT-19."""

    def feed_bindings(self):
        source = artifact_source()
        feed = catalog_release.validate_artifact_feed(
            catalog_release.build_artifact_feed(source, CANDIDATE_BYTES, CANDIDATE_OBJ),
            CANDIDATE_BYTES,
            CANDIDATE_OBJ,
        )
        return feed, catalog_release.artifact_bindings(feed)

    def artifact_row(self, bindings, feeds=None):
        return {
            "generated_at": CANDIDATE_OBJ["generated_at"],
            "policy_version": CANDIDATE_OBJ["policy_version"],
            "feeds": feeds or {
                name: {"bytes": 10, "sha256": "a" * 64, "signer_key_id": "k", "version": CANDIDATE_OBJ["version"]}
                for name in catalog_release.ARTIFACT_BOUND_LEDGER_FEEDS
            },
            "artifact_bindings": bindings,
            "intake_decision_sha256": None,
        }

    def ledger(self, rows, schema=None):
        return json.dumps({
            "schema_version": schema or catalog_release.LEDGER_SCHEMA_V3,
            "releases": rows,
            "tombstones": {},
        }).encode()

    def test_bindings_are_complete_ordered_and_unique(self):
        feed, bindings = self.feed_bindings()
        published = {
            (model_key, artifact_id)
            for model_key, model in feed["models"].items()
            for artifact_id in model["artifacts"]
        }
        self.assertEqual({(row["model_key"], row["artifact_id"]) for row in bindings}, published)
        keys = [(row["model_key"].encode(), row["artifact_id"].encode()) for row in bindings]
        self.assertEqual(keys, sorted(keys))

    def test_declared_and_blocked_artifacts_are_recorded_too(self):
        source = artifact_source()
        source["models"]["qwen3-8b"]["artifacts"]["gguf-q4-k-m"] = gguf_artifact()
        feed = catalog_release.validate_artifact_feed(
            catalog_release.build_artifact_feed(source, CANDIDATE_BYTES, CANDIDATE_OBJ),
            CANDIDATE_BYTES,
            CANDIDATE_OBJ,
        )
        bindings = catalog_release.artifact_bindings(feed)
        self.assertIn(("qwen3-8b", "gguf-q4-k-m"), {(row["model_key"], row["artifact_id"]) for row in bindings})

    def test_artifact_bound_row_is_a_closed_five_key_set(self):
        _, bindings = self.feed_bindings()
        catalog_release.validate_release_ledger(self.ledger({CANDIDATE_OBJ["version"]: self.artifact_row(bindings)}))
        for mutate in (
            lambda row: row.update({"unexpected": 1}),
            lambda row: row.pop("artifact_bindings"),
            lambda row: row.pop("intake_decision_sha256"),
            lambda row: row.update({"intake_decision_sha256": "not-a-digest"}),
        ):
            with self.subTest(repr(mutate)):
                row = self.artifact_row(bindings)
                mutate(row)
                with self.assertRaises(catalog_release.CatalogError):
                    catalog_release.validate_release_ledger(self.ledger({CANDIDATE_OBJ["version"]: row}))

    def test_binding_element_shape_is_closed(self):
        _, bindings = self.feed_bindings()
        for mutate in (
            lambda rows: rows[0].update({"size_bytes": 1}),
            lambda rows: rows[0].pop("hash_algorithm"),
            lambda rows: rows[0].update({"hash": "not-hex"}),
            lambda rows: rows[0].update({"hash_algorithm": "macprovider.made-up.v1"}),
            lambda rows: rows[0].update({"artifact_id": "NOT_VALID"}),
            lambda rows: rows[0].update({"model_key": ""}),
            lambda rows: rows.reverse(),
            lambda rows: rows.append(copy.deepcopy(rows[0])),
        ):
            with self.subTest(repr(mutate)):
                rows = copy.deepcopy(bindings)
                mutate(rows)
                with self.assertRaises(catalog_release.CatalogError):
                    catalog_release.validate_release_ledger(
                        self.ledger({CANDIDATE_OBJ["version"]: self.artifact_row(rows)})
                    )

    def test_artifact_bound_row_requires_a_v3_document(self):
        _, bindings = self.feed_bindings()
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.validate_release_ledger(
                self.ledger({CANDIDATE_OBJ["version"]: self.artifact_row(bindings)}, catalog_release.LEDGER_SCHEMA_V2)
            )
        self.assertIn("must be macprovider.autotune-release-ledger.v3", str(caught.exception))

    def test_historical_rows_stay_valid_and_may_not_gain_the_new_keys(self):
        committed = catalog_release.validate_release_ledger((CATALOG / "release-ledger.json").read_bytes())
        # The committed ledger is v4 since the first native-MTP release (v3
        # since the activation release); every pre-activation row in it stays
        # a historical-feed-set row.
        self.assertEqual(committed["schema_version"], catalog_release.LEDGER_SCHEMA_V4)
        rate_card_bound = {
            name: {"bytes": 10, "sha256": "a" * 64, "signer_key_id": "k", "version": CANDIDATE_OBJ["version"]}
            for name in catalog_release.RATE_CARD_BOUND_LEDGER_FEEDS
        }
        for name in ("autotune-candidates.json", "demand-rank.json"):
            rate_card_bound[name]["version"] = "legacy"
        historical = {
            "generated_at": CANDIDATE_OBJ["generated_at"],
            "policy_version": CANDIDATE_OBJ["policy_version"],
            "feeds": rate_card_bound,
        }
        # A historical-feed-set row is accepted inside a v3 document unchanged.
        catalog_release.validate_release_ledger(self.ledger({"legacy": historical}))
        _, bindings = self.feed_bindings()
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.validate_release_ledger(
                self.ledger({"legacy": {**historical, "artifact_bindings": bindings}})
            )
        self.assertIn("unknown fields", str(caught.exception))

    def test_downgrade_after_activation_fails_closed(self):
        _, bindings = self.feed_bindings()
        base = catalog_release.validate_release_ledger(
            self.ledger({CANDIDATE_OBJ["version"]: self.artifact_row(bindings)})
        )
        downgraded = {**base, "schema_version": catalog_release.LEDGER_SCHEMA_V2}
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_ledger_evolution(base, downgraded)
        self.assertIn("may not be downgraded", str(caught.exception))

        reverted = copy.deepcopy(base)
        reverted["releases"]["published-later-v1"] = {
            "generated_at": CANDIDATE_OBJ["generated_at"],
            "policy_version": CANDIDATE_OBJ["policy_version"],
            "feeds": {
                name: {"bytes": 10, "sha256": "a" * 64, "signer_key_id": "k", "version": "published-later-v1"}
                for name in catalog_release.RATE_CARD_BOUND_LEDGER_FEEDS
            },
        }
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_ledger_evolution(base, reverted)
        self.assertIn("reverts to", str(caught.exception))

    def history(self, bindings) -> dict[str, dict]:
        """A recorded EARLIER artifact-bound release (not the one being cut)."""
        return {"published-earlier-v1": self.artifact_row(bindings, feeds={
            name: {
                "bytes": 10, "sha256": "a" * 64, "signer_key_id": "k",
                "version": "published-earlier-v1" if name not in {
                    catalog_release.TIER2_CATALOG_FEED_NAME, catalog_release.RATE_CARD_FEED_NAME
                } else "own-identity",
            }
            for name in catalog_release.ARTIFACT_BOUND_LEDGER_FEEDS
        })}

    def previous_release(self, feed_obj) -> dict:
        return {
            "release_id": "published-earlier-v1",
            "feed_obj": feed_obj,
            "candidate_obj": CANDIDATE_OBJ,
            "record": None,
        }

    def test_artifact_bound_row_must_record_one_signer_across_both_feeds(self):
        """AC-CAT-1 / §3.7.2 in the SHARED ledger validator.

        The row is the durable record of who signed the release, so a document
        that records two different concurrently trusted signers for the artifact
        feed and the candidate catalog is rejected wherever a ledger is read —
        `verify` included — not only where one is generated.
        """
        _, bindings = self.feed_bindings()
        row = self.artifact_row(bindings)
        row["feeds"]["autotune-artifacts.json"]["signer_key_id"] = "rotation-bridge-v2"
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.validate_release_ledger(self.ledger({CANDIDATE_OBJ["version"]: row}))
        self.assertIn("must equal the candidate-catalog signer", str(caught.exception))

    def test_one_delta_may_not_both_activate_and_revert(self):
        """SPEC-023 §3.7.8 / AC-CAT-19 over the COMPLETE current ledger.

        Reading activation off the BASE ledger alone answers "not activated yet"
        for every row in a first-activation delta, so a single hand-assembled
        delta could introduce the activation row AND a chronologically later
        four-feed row and pass. Monotonicity is a property of the resulting
        ledger, not of the rows the base happened to already have.
        """
        _, bindings = self.feed_bindings()
        base = catalog_release.validate_release_ledger(
            self.ledger({"published-2026-09-01-pre-v1": {
                "generated_at": "2026-09-01T00:00:00Z",
                "policy_version": CANDIDATE_OBJ["policy_version"],
                "feeds": {
                    name: {
                        "bytes": 10, "sha256": "a" * 64, "signer_key_id": "k",
                        "version": "published-2026-09-01-pre-v1" if name not in {
                            catalog_release.TIER2_CATALOG_FEED_NAME,
                            catalog_release.RATE_CARD_FEED_NAME,
                        } else "own-identity",
                    }
                    for name in catalog_release.RATE_CARD_BOUND_LEDGER_FEEDS
                },
            }}, schema=catalog_release.LEDGER_SCHEMA_V2)
        )
        activation = self.artifact_row(bindings, feeds={
            name: {
                "bytes": 10, "sha256": "a" * 64, "signer_key_id": "k",
                "version": "published-2026-09-02-activation-v1" if name not in {
                    catalog_release.TIER2_CATALOG_FEED_NAME, catalog_release.RATE_CARD_FEED_NAME
                } else "own-identity",
            }
            for name in catalog_release.ARTIFACT_BOUND_LEDGER_FEEDS
        })
        activation["generated_at"] = "2026-09-02T00:00:00Z"
        later_four_feed = {
            "generated_at": "2026-09-03T00:00:00Z",
            "policy_version": CANDIDATE_OBJ["policy_version"],
            "feeds": {
                name: {
                    "bytes": 10, "sha256": "a" * 64, "signer_key_id": "k",
                    "version": "published-2026-09-03-revert-v1" if name not in {
                        catalog_release.TIER2_CATALOG_FEED_NAME, catalog_release.RATE_CARD_FEED_NAME
                    } else "own-identity",
                }
                for name in catalog_release.RATE_CARD_BOUND_LEDGER_FEEDS
            },
        }
        current = catalog_release.validate_release_ledger(self.ledger({
            **base["releases"],
            "published-2026-09-02-activation-v1": activation,
            "published-2026-09-03-revert-v1": later_four_feed,
        }))
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_ledger_evolution(base, current)
        self.assertIn("published-2026-09-03-revert-v1", str(caught.exception))
        self.assertIn("reverts to", str(caught.exception))

        # The same delta WITHOUT the later four-feed row is the ordinary
        # activation and must still be accepted.
        catalog_release.require_ledger_evolution(
            base,
            catalog_release.validate_release_ledger(self.ledger({
                **base["releases"],
                "published-2026-09-02-activation-v1": activation,
            })),
        )

    def test_cross_release_rebinding_fails_closed(self):
        feed, bindings = self.feed_bindings()
        history = self.history(bindings)
        previous = self.previous_release(feed)

        # Same id, different bytes -> rebinding.
        rebound = copy.deepcopy(feed)
        rebound["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["hash"] = "9" * 64
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_no_artifact_rebinding(rebound, history, previous)
        self.assertIn("is rebound", str(caught.exception))

        # Removal is not an escape hatch: dropping the pair and reintroducing it
        # bound to different bytes fails exactly as an in-place change does.
        absent = copy.deepcopy(feed)
        del absent["models"]["qwen3-8b"]
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_no_artifact_rebinding(
                rebound, history, self.previous_release(absent)
            )
        self.assertIn("is rebound", str(caught.exception))

    def test_new_bytes_under_a_new_artifact_id_are_allowed(self):
        """AC-CAT-19 positive case: republishing a model's weights adds a NEW
        `artifact_id` carrying the NEW bytes while the old id stays bound to its
        old bytes, retired as `blocked`. Merely blocking the existing id is not
        this case — it adds no bytes and so proves nothing about the rule."""
        feed, bindings = self.feed_bindings()
        history = self.history(bindings)
        previous = self.previous_release(feed)

        widened = copy.deepcopy(feed)
        model = widened["models"]["qwen3-8b"]
        replacement = copy.deepcopy(model["artifacts"]["mlx-4bit"])
        replacement["hash"] = "7" * 64
        replacement["source_ref"] = dict(replacement["source_ref"], revision="f" * 40)
        model["artifacts"]["mlx-4bit-r2"] = replacement
        model["artifacts"]["mlx-4bit"]["verification_status"] = "blocked"
        model["artifacts"]["mlx-4bit"]["verified_at"] = None
        model["primary_artifact_id"] = "mlx-4bit-r2"

        catalog_release.require_no_artifact_rebinding(widened, history, previous)
        widened_bindings = catalog_release.artifact_bindings(widened)
        pairs = {(row["model_key"], row["artifact_id"]): row["hash"] for row in widened_bindings}
        self.assertEqual(pairs[("qwen3-8b", "mlx-4bit-r2")], "7" * 64)
        self.assertEqual(
            pairs[("qwen3-8b", "mlx-4bit")],
            json.loads(canonical(feed))["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["hash"],
        )

        # Reintroducing the RETIRED id later, bound to the replacement's bytes,
        # is still a rebinding: a retired id keeps its bytes forever.
        reintroduced = copy.deepcopy(widened)
        reintroduced["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["hash"] = "7" * 64
        del reintroduced["models"]["qwen3-8b"]["artifacts"]["mlx-4bit-r2"]
        reintroduced["models"]["qwen3-8b"]["primary_artifact_id"] = "mlx-4bit"
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_no_artifact_rebinding(reintroduced, history, previous)
        self.assertIn("is rebound", str(caught.exception))

    def test_first_artifact_bound_release_needs_no_previous_release(self):
        feed, _ = self.feed_bindings()
        catalog_release.require_no_artifact_rebinding(feed, {}, None)

    def test_regenerating_the_same_release_excludes_its_own_row(self):
        """The idempotent re-run `resign-autotune-static.sh` performs: this
        release's own ledger row is not prior history, so a second generation
        neither demands a previous release nor rejects its own bindings."""
        feed, bindings = self.feed_bindings()
        ledger = catalog_release.validate_release_ledger(
            self.ledger({CANDIDATE_OBJ["version"]: self.artifact_row(bindings)})
        )
        history = catalog_release.release_history(ledger, CANDIDATE_OBJ["version"])
        self.assertEqual(history, {})
        catalog_release.require_no_artifact_rebinding(feed, history, None)

    def test_previous_release_dir_is_required_once_activated(self):
        feed, bindings = self.feed_bindings()
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_no_artifact_rebinding(feed, self.history(bindings), None)
        self.assertIn("--previous-release-dir is required", str(caught.exception))


class StageActivationTest(unittest.TestCase):
    """SPEC-023 §3.7.8 Stage A (AC-CAT-15)."""

    def test_components_catalog_files_map_is_the_unchanged_nine_name_set(self):
        expected = (
            "release.json",
            "trusted-keys.json",
            "tier2-catalog.json",
            "autotune-candidates.json",
            "autotune-candidates.json.sig",
            "demand-rank.json",
            "demand-rank.json.sig",
            "rate-card.json",
            "rate-card.json.sig",
        )
        self.assertEqual(compatibility_set.CATALOG_FILES, expected)
        self.assertNotIn("autotune-artifacts.json", compatibility_set.CATALOG_FILES)
        self.assertNotIn("continuous-batching-policy.json", compatibility_set.CATALOG_FILES)
        swift = (
            ROOT / "phase3-binary" / "Sources" / "macprovider-cli" / "CompatibilitySetManifest.swift"
        ).read_text()
        self.assertNotIn("autotune-artifacts.json", swift)

    def test_acceptance_candidate_catalog_name_set_is_unchanged(self):
        acceptance = _load("acceptance_candidate_metadata", "scripts/acceptance-candidate-metadata.py")
        self.assertNotIn("autotune-artifacts.json", acceptance.CATALOG_NAMES)
        self.assertEqual(len(acceptance.CATALOG_NAMES), 9)

    def test_release_json_feeds_check_accepts_both_bound_sets(self):
        self.assertEqual(
            compatibility_set.ARTIFACT_BOUND_RELEASE_FEEDS,
            compatibility_set.RATE_CARD_BOUND_RELEASE_FEEDS
            | {"continuous-batching-policy.json", "autotune-artifacts.json"},
        )
        self.assertEqual(
            compatibility_set.LEGACY_ARTIFACT_BOUND_RELEASE_FEEDS,
            compatibility_set.RATE_CARD_BOUND_RELEASE_FEEDS | {"autotune-artifacts.json"},
        )

    def test_candidate_catalog_gains_no_new_row_key(self):
        """AC-CAT-3: the published candidate catalog carries no v0.10 field."""
        allowed = {
            "model_id", "model_revision", "model_sha256", "min_ram_gb", "min_bandwidth_tier",
            "bench_gate", "runtime_status", "notes", "draft_candidates", "workload_profiles",
        }
        for key, row in CANDIDATE_OBJ["rows"].items():
            with self.subTest(key):
                self.assertLessEqual(set(row), allowed)
                self.assertNotIn("rate_class", row)
                self.assertNotIn("artifacts", row)


class ReleaseDirectoryTest(unittest.TestCase):
    """End-to-end: stage a signed five-feed release and verify it (AC-CAT-1)."""

    @classmethod
    def setUpClass(cls):
        cls.openssl = catalog_release.openssl_executable()

    def keypair(self, directory: pathlib.Path, name: str) -> tuple[pathlib.Path, str]:
        key = directory / f"{name}.pem"
        subprocess.run(
            [self.openssl, "genpkey", "-algorithm", "ed25519", "-out", str(key)],
            check=True, capture_output=True,
        )
        der = subprocess.run(
            [self.openssl, "pkey", "-in", str(key), "-pubout", "-outform", "DER"],
            check=True, capture_output=True,
        ).stdout
        return key, base64.b64encode(der[-32:]).decode("ascii")

    def sidecar(self, directory: pathlib.Path, key: pathlib.Path, key_id: str, data: bytes) -> bytes:
        message = directory / "message.bin"
        message.write_bytes(data)
        signature = subprocess.run(
            [self.openssl, "pkeyutl", "-sign", "-rawin", "-inkey", str(key), "-in", str(message)],
            check=True, capture_output=True,
        ).stdout
        message.unlink()
        return json.dumps({
            "key_id": key_id,
            "alg": "ed25519",
            "signature": base64.b64encode(signature).decode("ascii"),
        }).encode()

    def tier2_catalog(self) -> bytes:
        row = CANDIDATE_OBJ["rows"]["qwen3-8b"]
        return json.dumps({
            "catalog_id": "test-artifact-slice",
            "issued_at": "2026-09-02T00:00:00Z",
            "expires_at": "2099-01-01T00:00:00Z",
            "version": 1,
            "models": [{
                "artifact_kind": "mlx_weight_file",
                "hash_scope": "artifact_manifest",
                "model_id": row["model_id"],
                "sha256": row["model_sha256"],
                "source": "test",
            }],
            "signature": {
                "alg": "Ed25519",
                "key_id": "test",
                "sig": base64.urlsafe_b64encode(b"x" * 64).rstrip(b"=").decode("ascii"),
            },
        }, indent=2, sort_keys=True).encode() + b"\n"

    def stage(self, directory: pathlib.Path, *, artifact_key_id: str | None = None) -> None:
        """Write a complete artifact-bound release directory."""
        primary_key, primary_public = self.keypair(directory, "primary")
        bridge_key, bridge_public = self.keypair(directory, "bridge")
        keys = {
            "schema_version": "macprovider.autotune-keys.v1",
            "keys": {
                "test-static-v1": {"public_key_base64": primary_public, "status": "active"},
                "test-static-v2": {"public_key_base64": bridge_public, "status": "bridge"},
            },
        }
        (directory / "trusted-keys.json").write_text(json.dumps(keys, indent=2, sort_keys=True) + "\n")

        artifacts = catalog_release.build_artifact_feed(artifact_source(), CANDIDATE_BYTES, CANDIDATE_OBJ)
        artifact_obj = catalog_release.validate_artifact_feed(artifacts, CANDIDATE_BYTES, CANDIDATE_OBJ)
        cb_policy = catalog_release.default_cb_policy(
            CANDIDATE_BYTES, CANDIDATE_OBJ, signer_key_id="test-static-v1"
        )
        cb_policy_obj = catalog_release.validate_cb_policy(
            cb_policy, CANDIDATE_BYTES, CANDIDATE_OBJ, signer_key_id="test-static-v1"
        )
        tier2 = self.tier2_catalog()
        (directory / "tier2-catalog.json").write_bytes(tier2)

        signed = {
            "autotune-candidates.json": CANDIDATE_BYTES,
            "demand-rank.json": DEMAND_BYTES,
            "rate-card.json": RATE_CARD_BYTES,
            "continuous-batching-policy.json": cb_policy,
            "autotune-artifacts.json": artifacts,
        }
        for name, body in signed.items():
            (directory / name).write_bytes(body)
            key, key_id = primary_key, "test-static-v1"
            if name == "autotune-artifacts.json" and artifact_key_id is not None:
                key, key_id = bridge_key, artifact_key_id
            (directory / f"{name}.sig").write_bytes(self.sidecar(directory, key, key_id, body))

        manifest_bytes = catalog_release.manifest(
            CANDIDATE_BYTES, DEMAND_BYTES, RATE_CARD_BYTES, cb_policy, CANDIDATE_OBJ,
            catalog_release.validate_demand(DEMAND_BYTES),
            catalog_release.validate_rate_card(RATE_CARD_BYTES),
            cb_policy_obj,
            directory,
            tier2=tier2,
            tier2_obj=catalog_release.validate_tier2_catalog(tier2),
            tier2_signer_key_id="tier2-test-key",
            artifacts=artifacts,
            artifact_obj=artifact_obj,
        )
        (directory / "release.json").write_bytes(manifest_bytes)

    def run_verify(self, directory: pathlib.Path) -> None:
        original = catalog_release.verify_tier2_signature
        # The Tier-2 Go signature path is orthogonal to this slice and is covered
        # by scripts/test-catalog-release.sh; stub only that call.
        catalog_release.verify_tier2_signature = lambda *args, **kwargs: "tier2-test-key"
        try:
            catalog_release.verify_directory(directory)
        finally:
            catalog_release.verify_tier2_signature = original

    def test_artifact_bound_release_directory_verifies(self):
        with tempfile.TemporaryDirectory() as raw:
            directory = pathlib.Path(raw)
            self.stage(directory)
            self.run_verify(directory)
            manifest = json.loads((directory / "release.json").read_bytes())
            self.assertEqual(set(manifest["feeds"]), catalog_release.ARTIFACT_BOUND_LEDGER_FEEDS)
            self.assertEqual(
                manifest["feeds"]["autotune-artifacts.json"]["version"], CANDIDATE_OBJ["version"]
            )

    def test_tampered_artifact_feed_bytes_fail_signature_verification(self):
        with tempfile.TemporaryDirectory() as raw:
            directory = pathlib.Path(raw)
            self.stage(directory)
            feed = json.loads((directory / "autotune-artifacts.json").read_bytes())
            feed["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["notes"] = "tampered"
            (directory / "autotune-artifacts.json").write_bytes(canonical(feed))
            with self.assertRaises(catalog_release.CatalogError):
                self.run_verify(directory)

    def test_verify_directory_rejects_a_non_default_row_global(self):
        """AC-CAT-14 through `verify-directory`: a staged release whose
        non-default row carries a different `provider_share_bps` is rejected by
        the shared rate-card validator, BEFORE any signature check — so the
        release directory path enforces the release-global invariant on bytes it
        did not generate, not merely on bytes the generator expanded."""
        with tempfile.TemporaryDirectory() as raw:
            directory = pathlib.Path(raw)
            self.stage(directory)
            rate_card = json.loads((directory / "rate-card.json").read_text())
            rate_card["rows"]["qwen3-8b"]["provider_share_bps"] = 8000
            rate_card["version"] = catalog_release.rate_card_projection_hash(rate_card)
            (directory / "rate-card.json").write_bytes(canonical(rate_card))
            with self.assertRaises(catalog_release.CatalogError) as caught:
                self.run_verify(directory)
            self.assertIn("is not the release-global value", str(caught.exception))

    def test_signer_identity_is_an_equality_not_keyring_membership(self):
        """AC-CAT-1: a VALID signature by a different but concurrently trusted key
        fails closed at generation."""
        with tempfile.TemporaryDirectory() as raw:
            directory = pathlib.Path(raw)
            with self.assertRaises(catalog_release.CatalogError) as caught:
                self.stage(directory, artifact_key_id="test-static-v2")
            self.assertIn("must equal the candidate-catalog signer", str(caught.exception))


class PendingSurfaceListTest(unittest.TestCase):
    """`status`'s pending-surface list is the operator's guard against an
    irreversible activation cut, so it must track the tree: every entry names a
    surface that is still ABSENT. The moment a slice lands one, this fails and
    the entry has to go."""

    PROBES = {
        "CLI release payload": ("phase3-binary/dist/package.sh", "autotune-artifacts.json"),
        "GitHub release assets": (".github/workflows/release.yml", "autotune-artifacts.json"),
        "live release gate": ("scripts/verify-live-coordinator-release-gate.py", "catalog-artifacts"),
        "coordinator serving": ("phase4-coordinator/internal/buyer/server.go", "/v1/catalog-artifacts"),
        "coordinator deploy": ("phase4-coordinator/dist/deploy-pearl-vps.sh", "autotune-artifacts.json"),
    }

    def test_every_pending_surface_is_still_absent_from_the_tree(self):
        for surface, _detail in catalog_release.PENDING_DISTRIBUTION_SURFACES:
            with self.subTest(surface):
                self.assertIn(surface, self.PROBES, f"pending surface {surface!r} has no absence probe")
                relative, marker = self.PROBES[surface]
                path = ROOT / relative
                if not path.exists():
                    continue
                text = path.read_text()
                self.assertNotIn(marker, text, f"{surface}: {relative} already carries {marker!r}; drop it from the pending list")

    def test_deferred_requirements_name_their_owner(self):
        for requirement, detail in catalog_release.DEFERRED_REQUIREMENTS:
            with self.subTest(requirement):
                self.assertIn("SPEC-023-R", detail)


class ArtifactFeedConformanceCorpusTest(unittest.TestCase):
    """The shared §3.7 corpus (`scripts/tests/fixtures/artifact_feed_conformance.json`)
    is read by this generator, the Go coordinator, and the Swift CLI, so the
    three validators cannot drift on the closed schema, the identity matrix,
    release binding, or primary consistency."""

    CORPUS = json.loads((ROOT / "scripts" / "tests" / "fixtures" / "artifact_feed_conformance.json").read_text())

    @staticmethod
    def apply(feed: dict, ops: list[dict]) -> None:
        for op in ops:
            *parents, leaf = op["path"]
            target = feed
            for key in parents:
                target = target[key]
            if op["op"] == "set":
                target[leaf] = copy.deepcopy(op["value"])
            elif op["op"] == "delete":
                del target[leaf]
            else:
                raise AssertionError(op)

    def test_every_corpus_case_matches_the_generator_validator(self):
        self.assertEqual(len(self.CORPUS["cases"]), self.CORPUS["case_count"])
        for case in self.CORPUS["cases"]:
            with self.subTest(case["name"]):
                candidate_source = copy.deepcopy(self.CORPUS["candidate"])
                self.apply(candidate_source, case.get("candidate_ops", []))
                candidate_obj = catalog_release.validate_candidate(catalog_release.canonical_sorted_bytes(candidate_source))
                candidate = catalog_release.canonical_bytes(candidate_obj)
                feed = copy.deepcopy(self.CORPUS["feed"])
                feed["candidate_catalog_sha256"] = catalog_release.sha256(candidate)
                self.apply(feed, case["ops"])
                data = catalog_release.canonical_sorted_bytes(feed)
                if case["expect"] == "accept":
                    catalog_release.validate_artifact_feed(data, candidate, candidate_obj)
                else:
                    with self.assertRaises(catalog_release.CatalogError):
                        catalog_release.validate_artifact_feed(data, candidate, candidate_obj)

    def test_baked_swift_snapshot_carries_the_artifact_feed_only_when_bound(self):
        candidate = CANDIDATE_BYTES
        demand = (CATALOG / "demand-rank.json").read_bytes()
        rate_card = RATE_CARD_BYTES
        unbound = catalog_release.generated_swift(candidate, demand, rate_card, CB_POLICY_BYTES)
        self.assertIn("static let bakedArtifactFeedBase64: String? = nil", unbound)
        self.assertIn("static let bakedArtifactFeedSignerKeyID: String? = nil", unbound)
        # Bytes that no Swift string literal could carry verbatim (a triple
        # quote, a backslash escape, a control character) reach the binary
        # exactly, because the bake is base64 of the signed bytes.
        hostile = b'{"models":{"k":"\\"\\"\\" \\\\u0000 \\t"}}'
        with tempfile.TemporaryDirectory() as no_sidecars:
            with patch.object(catalog_release, "STATIC_DIR", pathlib.Path(no_sidecars)):
                bound = catalog_release.generated_swift(
                    candidate, demand, rate_card, CB_POLICY_BYTES, artifacts=hostile
                )
        match = re.search(r'static let bakedArtifactFeedBase64: String\? = "([A-Za-z0-9+/=]+)"', bound)
        self.assertIsNotNone(match)
        self.assertEqual(base64.b64decode(match.group(1)), hostile)
        self.assertNotIn('"""', bound.split("bakedArtifactFeedBase64")[1])
        # Without a sidecar on disk the generator bakes no signer (the committed
        # snapshot); with one, the sidecar's key_id is baked.
        self.assertIn("static let bakedArtifactFeedSignerKeyID: String? = nil", bound)


class RateGlobalsTest(unittest.TestCase):
    """SPEC-023 §3.3.1 rules 3+9 / AC-CAT-14: the release-global share and
    multiplier, exactly as coordinator billing derives them."""

    def setUp(self):
        self.rate_card = catalog_release.validate_rate_card(RATE_CARD_BYTES)
        self.coordinator = COORDINATOR_YAML_TEXT

    def test_scaled_conversion_rejects_values_outside_the_int64_domain(self):
        """Go's float64→int64 conversion is implementation-defined out of range,
        so an unbounded Python integer is not a parity result there."""
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.scaled_nonnegative_integer(1e16, 1000000, "rewards.global_multiplier")
        self.assertIn("int64", str(caught.exception))
        self.assertEqual(
            catalog_release.scaled_nonnegative_integer(9.0e12, 1000000, "rewards.global_multiplier"),
            9000000000000000000,
        )

    def test_scaled_conversion_matches_go_binary64_rounding(self):
        """Pin the release gate's conversion against `billing.ParseShareBps` /
        `ParseMultiplierPPM` through the SHARED vector table.

        The two implementations must agree on the BINARY64 PRODUCT, not on the
        operator's decimal intent: Go multiplies the parsed float64 by the float64
        scale and rounds half away from zero, so a port that reconstructs the
        value's decimal text and rounds a `Decimal` answers one unit higher
        wherever the product sits just below a half unit that the text lands on.
        A Python-authored expectation table cannot detect that — it only pins
        Python to itself. Both sides read
        `scripts/tests/fixtures/rate_global_rounding_cases.json`, and the Go half
        is `phase4-coordinator/internal/billing/rate_global_rounding_cases_test.go`.
        """
        table = json.loads(ROUNDING_CASES_PATH.read_text())
        self.assertEqual(table["schema_version"], "macprovider.rate-global-rounding-cases.v1")
        self.assertEqual(table["share_scale"], 10000)
        self.assertEqual(table["multiplier_scale"], 1000000)
        go_path = ROOT / "phase4-coordinator" / "internal" / "billing" / "rate_global_rounding_cases_test.go"
        if go_path.exists():
            self.assertIn("rate_global_rounding_cases.json", go_path.read_text())
        divergent = 0
        for case in table["shares"]:
            with self.subTest(share=case["value"]):
                self.assertEqual(
                    catalog_release.scaled_nonnegative_integer(
                        case["value"], table["share_scale"], "share"
                    ),
                    case["expected_bps"],
                )
            divergent += bool(case.get("decimal_divergence"))
        for case in table["multipliers"]:
            with self.subTest(multiplier=case["value"]):
                self.assertEqual(
                    catalog_release.scaled_nonnegative_integer(
                        case["value"], table["multiplier_scale"], "multiplier"
                    ),
                    case["expected_ppm"],
                )
            divergent += bool(case.get("decimal_divergence"))
        # The table is only a parity guard while it still carries vectors that a
        # decimal-semantics port would get wrong.
        self.assertGreaterEqual(divergent, 2)

    def test_a_decimal_semantics_port_would_fail_the_flagged_vectors(self):
        """The `decimal_divergence` flag is a claim about the two roundings, so
        assert it rather than trusting the annotation: for each flagged vector the
        decimal answer must actually differ from the binary64 one."""
        table = json.loads(ROUNDING_CASES_PATH.read_text())
        for scale_key, cases_key, expected_key in (
            ("share_scale", "shares", "expected_bps"),
            ("multiplier_scale", "multipliers", "expected_ppm"),
        ):
            scale = table[scale_key]
            for case in table[cases_key]:
                decimal_answer = int(
                    (Decimal(repr(case["value"])) * scale).quantize(
                        Decimal(1), rounding=ROUND_HALF_UP
                    )
                )
                diverges = decimal_answer != case[expected_key]
                with self.subTest(value=case["value"]):
                    self.assertEqual(diverges, bool(case.get("decimal_divergence")))

    def test_a_floor_half_add_port_would_fail_the_flagged_vectors(self):
        """`math.Round` is NOT `floor(x + 0.5)`.

        The sum is itself a rounded binary64: for a product immediately below a
        half unit, `x + 0.5` can round up onto the next integer and carry the
        value across a boundary it does not actually reach. Go compares the exact
        fractional part instead, and `scaled_nonnegative_integer` must do the
        same. Assert the `floor_half_add_divergence` annotation rather than trust
        it, and require the table to still carry at least one such vector — the
        guard is only a guard while a wrong port would go red on it.
        """
        table = json.loads(ROUNDING_CASES_PATH.read_text())
        flagged = 0
        for scale_key, cases_key, expected_key in (
            ("share_scale", "shares", "expected_bps"),
            ("multiplier_scale", "multipliers", "expected_ppm"),
        ):
            scale = table[scale_key]
            for case in table[cases_key]:
                product = float(case["value"]) * float(scale)
                floor_half_add = int(math.floor(product + 0.5))
                diverges = floor_half_add != case[expected_key]
                with self.subTest(value=case["value"]):
                    self.assertEqual(diverges, bool(case.get("floor_half_add_divergence")))
                    self.assertEqual(
                        catalog_release.scaled_nonnegative_integer(
                            case["value"], scale, "vector"
                        ),
                        case[expected_key],
                    )
                flagged += bool(case.get("floor_half_add_divergence"))
        self.assertGreaterEqual(flagged, 1)

    def test_scaled_conversion_rejects_a_non_finite_or_negative_value(self):
        for raw in (float("nan"), float("inf"), -0.5, "0.9", True):
            with self.subTest(raw=raw):
                with self.assertRaises(catalog_release.CatalogError):
                    catalog_release.scaled_nonnegative_integer(raw, 10000, "share")

    def test_midpoint_share_disagreement_fails_the_parity_gate(self):
        """A signed rate card whose share is the ties-to-even answer for a
        midpoint coordinator value must not pass parity."""
        document = (
            "rewards:\n  global_multiplier: 1.0\n  provider_share: 0.00005\n"
            + catalog_release.coordinator_rate_card_yaml(self.rate_card)
        )
        published = copy.deepcopy(self.rate_card)
        for row in published["rows"].values():
            row["provider_share_bps"] = 0  # what round() would have produced
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.check_rate_card_parity(published, document)
        self.assertIn("provider_share", str(caught.exception))
        for row in published["rows"].values():
            row["provider_share_bps"] = 1
        catalog_release.check_rate_card_parity(published, document)

    def test_a_non_default_row_may_not_carry_a_different_global(self):
        """Rule 3 / architect LOW-1: per-row global equality is enforced by the
        SHARED published-rate-card validator, so every verification path — not
        only expansion — rejects a non-default row that disagrees."""
        for field in ("provider_share_bps", "global_multiplier_ppm"):
            with self.subTest(field):
                mutated = copy.deepcopy(self.rate_card)
                mutated["rows"]["qwen3-8b"][field] += 1
                mutated["version"] = catalog_release.rate_card_projection_hash(mutated)
                with self.assertRaises(catalog_release.CatalogError) as caught:
                    catalog_release.validate_rate_card(canonical(mutated))
                self.assertIn("is not the release-global value", str(caught.exception))

    def test_a_non_default_row_global_fails_the_parity_gate(self):
        mutated = copy.deepcopy(self.rate_card)
        mutated["rows"]["qwen3-8b"]["provider_share_bps"] = 8000
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.check_rate_card_parity(mutated, self.coordinator)
        self.assertIn("qwen3-8b.provider_share_bps", str(caught.exception))


def promotion_manifest_bytes(harness, key: str, release_id: str, as_of: str) -> bytes:
    """A valid SPEC-023 §16.8 promote_recommendable manifest for the hermetic
    harness: digests over the harness's own demand-rank and rate-card-source
    bytes, provenance from its candidate row, no coordinator source."""
    candidate = json.loads((harness.catalog / "autotune-candidates.json").read_bytes())
    row = candidate["rows"][key]
    manifest = {
        "schema_version": "macprovider.intake-decision.v1",
        "release_id": release_id,
        "generated_at": as_of,
        "thresholds": {
            "INTAKE_DEMAND_RANK_MAX": 100, "INTAKE_OFFER_FLOOR": 3, "INTAKE_BUYER_REQUEST_FLOOR": 250,
            "INTAKE_UNKNOWN_KEY_BUCKETS": 64, "INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET": 64,
            "INTAKE_UNKNOWN_KEY_DISTINCT_CAP": 10000, "INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT": 10,
            "INTAKE_K_ANONYMITY_MIN": 3, "INTAKE_FLEET_FIT_MIN_PCT": 25, "INTAKE_COLDSTART_SLOTS": 1,
            "tier_target": "<= 16 GB",
        },
        "decisions": [{
            "model_key": key,
            "action": "promote_recommendable",
            "observation_window_start": None,
            "observation_window_end": None,
            "as_of": as_of,
            "signals": None,
            "admission_clause": None,
            "fit_clause": None,
            "coldstart_slot_used": False,
            "listed_since": "2026-08-01T00:00:00Z",
            "promotion": {
                "rate_class": "class-8b",
                "rate_row_resolved": True,
                "rate_card_source_sha256": catalog_release.sha256((harness.catalog / "rate-card-source.json").read_bytes()),
                "demand_rank_recommendable": True,
                "demand_rank_source_sha256": catalog_release.sha256((harness.catalog / "demand-rank.json").read_bytes()),
                "bench_provenance_source": row["bench_gate"]["provenance"]["source"],
                "operator_admission_reference": "release-notes#" + key,
            },
            "operator_decision": "promoted",
            "operator_role": "catalog-operator",
        }],
    }
    return json.dumps(manifest, indent=2, sort_keys=True).encode() + b"\n"


def market_policy_fixture(model_id: str = "example/new-model") -> dict:
    return {
        "policy_version": "market-unit-v1",
        "demand_top_n": 50,
        "undercut_fraction": "0.20",
        "cache_hit_fraction": "0.25",
        "min_endpoint_request_count_30m": 1,
        "min_distinct_providers": 1,
        "models": [{
            "source_model_id": model_id,
            "canonical_model_id": model_id,
            "serving_path": {"verification_status": "verified", "reference": "https://example.test/mlx"},
            "license": {
                "commercial_permitted": True,
                "source_url": "https://example.test/license",
                "verification_note": "unit test",
            },
            "profile": {"kind": "broad_fleet", "active_params_b": "3", "residency_gb": "10", "projected_tps": "50"},
        }],
    }


def market_rate_card_fixture(model_id: str = "example/new-model", *, published_model_id: str | None = None) -> dict:
    row = {
        "prompt_rate_per_mtok": 80000,
        "prompt_cache_hit_rate_per_mtok": 20000,
        "completion_rate_per_mtok": 160000,
        "provider_share_bps": 9000,
        "global_multiplier_ppm": 1000000,
    }
    default_row = dict(row)
    published_key = published_model_id or model_id
    return {
        "version": "market-unit-v1",
        "policy_version": "market-unit-v1",
        "generated_at": "2026-09-14T00:00:00Z",
        "usd_per_million_credits": 1.0,
        "rows": {"default": default_row, published_key: dict(row)},
    }


def market_replay_inputs(
    directory: pathlib.Path,
    ranking_date: str,
    *,
    model_id: str = "example/new-model",
    published_rate_key: str | None = None,
    target_total_tokens: int = 10_000_000,
    target_endpoint_tokens: tuple[int, ...] = (1_000_000,),
    class_priced: dict | None = None,
    held_model: str | None = None,
    derived_row: tuple[str, str, dict] | None = None,
) -> dict:
    generated_at = datetime.fromisoformat(ranking_date + "T12:00:00+00:00")
    policy = market_policy_fixture(model_id)
    rate_card = market_rate_card_fixture(model_id, published_model_id=published_rate_key)
    current_demand = {"rows": {}}
    if held_model is not None:
        # A mapped recommendable key OpenRouter does not list: held at its
        # current rate and its current demand weight.
        policy["models"].append({**copy.deepcopy(policy["models"][0]), "source_model_id": held_model, "canonical_model_id": held_model})
        rate_card["rows"][held_model] = {**rate_card["rows"]["default"], "completion_rate_per_mtok": 170000}
        current_demand["rows"][held_model] = {"demand_weight": 0.4, "rank": None, "min_provider_target": 1}
    if derived_row is not None:
        derived_id, base_id, published = derived_row
        policy["derived_rate_rows"] = [{"model_id": derived_id, "base_model_id": base_id, "reason": "unit-test variant"}]
        current_demand["rows"][derived_id] = {"demand_weight": 0.4, "rank": 7, "min_provider_target": 1}
        rate_card["rows"][derived_id] = {**rate_card["rows"]["default"], **published}
    if class_priced is not None:
        # SPEC-023 v0.22.25: a recommendable key with no OpenRouter market,
        # priced by its rate class and published under its normalized row.
        policy["class_priced_models"] = [class_priced["entry"]]
        rate_card["rows"][class_priced["entry"]["canonical_model_id"]] = {
            **class_priced["published"], "provider_share_bps": 9000, "global_multiplier_ppm": 1000000,
        }
    rankings = {
        "data": [{
            "date": ranking_date,
            "model_permaslug": model_id,
            "total_tokens": str(target_total_tokens),
        }],
        "meta": {
            "as_of": generated_at.isoformat().replace("+00:00", "Z"),
            "start_date": ranking_date,
            "end_date": ranking_date,
            "version": "v1",
        },
    }
    catalog = {"data": [{"id": model_id, "canonical_slug": model_id, "name": "Example New Model", "pricing": None}]}
    endpoints = {model_id: {"data": {"id": model_id, "endpoints": [
        {
            "provider_name": f"Provider{index}",
            "status": 0,
            "throughput_last_30m": "0.2",
            "uptime_last_30d": "0.80",
            "perf_last_30m_by_workload": {"text_generation": {"request_count": tokens}},
            "pricing": {"prompt": "0.00000010", "completion": "0.00000020"},
        }
        for index, tokens in enumerate(target_endpoint_tokens, start=1)
    ]}}}
    target_model_id = model_id
    for index in range(2, 51):
        unknown_model_id = f"unknown/model-{index}"
        rankings["data"].append({
            "date": ranking_date,
            "model_permaslug": unknown_model_id,
            "total_tokens": str(10000000 - index),
        })
        catalog["data"].append({
            "id": unknown_model_id,
            "canonical_slug": unknown_model_id,
            "name": f"Unknown {index}",
            "pricing": None,
        })
        endpoints[unknown_model_id] = {"data": {"id": unknown_model_id, "endpoints": [{
            "provider_name": "Provider",
            "status": 0,
            "throughput_last_30m": "0.2",
            "uptime_last_30d": "0.80",
            "perf_last_30m_by_workload": {"text_generation": {"request_count": 1_000_000}},
            "pricing": {"prompt": "0.00000010", "completion": "0.00000020"},
        }]}}
    candidate_obj = {"rows": {target_model_id: {"runtime_status": "recommendable"}}}
    min_targets = {target_model_id: 1}
    if class_priced is not None:
        candidate_obj["rows"][class_priced["entry"]["catalog_key"]] = {"runtime_status": "recommendable"}
        min_targets[class_priced["entry"]["catalog_key"]] = 1
    if held_model is not None:
        candidate_obj["rows"][held_model] = {"runtime_status": "recommendable"}
        min_targets[held_model] = 1
    if derived_row is not None:
        candidate_obj["rows"][derived_row[0]] = {"runtime_status": "recommendable"}
    candidate_path = directory / "autotune-candidates.json"
    candidate_path.write_text(json.dumps(candidate_obj), encoding="utf-8")
    snapshot = openrouter_pricing_engine.build_snapshot(rankings, catalog, endpoints, policy, now=generated_at, top_n=50)
    rate_proposal = openrouter_pricing_engine.build_proposal(snapshot, policy, rate_card, now=generated_at)
    demand_proposal = openrouter_pricing_engine.build_demand_proposal(
        snapshot,
        policy,
        min_provider_targets=min_targets,
        recommendable_catalog=candidate_obj,
        now=generated_at,
        current_demand=current_demand,
    )
    paths = {
        "rate_proposal": directory / "openrouter-rate-card-proposal.json",
        "demand_proposal": directory / "openrouter-demand-rank-proposal.json",
        "snapshot": directory / "openrouter-pricing-snapshot.json",
        "policy": directory / "openrouter_pricing_policy.json",
        "bind": directory / "market-peg-bind.json",
        "candidate": candidate_path,
    }
    paths["rate_proposal"].write_bytes(canonical(rate_proposal))
    paths["demand_proposal"].write_bytes(canonical(demand_proposal))
    paths["snapshot"].write_bytes(canonical(snapshot))
    paths["policy"].write_bytes(canonical(policy))
    engine_bytes = (ROOT / "scripts" / "openrouter_pricing_engine.py").read_bytes()
    paths["bind"].write_bytes(canonical({
        "schema_version": catalog_release.MARKET_PEG_BIND_SCHEMA,
        "content_digest": snapshot["content_digest"],
        "policy_digest": "sha256:" + catalog_release.sha256(paths["policy"].read_bytes()),
        "engine_sha256": catalog_release.sha256(engine_bytes),
        "ranking_window_end_date": ranking_date,
    }))
    return {
        "paths": paths,
        "candidate_obj": candidate_obj,
        "demand_obj": demand_proposal,
        "rate_card_obj": rate_card,
        "snapshot": snapshot,
        "policy": policy,
    }


def validate_market_fixture(inputs: dict, *, enforce_wall_clock_freshness: bool = True, previous_release: dict | None = None) -> None:
    paths = inputs["paths"]
    with patch.object(catalog_release, "MARKET_PEG_BIND_PATH", paths["bind"]):
        catalog_release.validate_market_peg(
            paths["rate_proposal"],
            paths["demand_proposal"],
            paths["snapshot"],
            paths["policy"],
            inputs["candidate_obj"],
            inputs["demand_obj"],
            inputs["rate_card_obj"],
            enforce_wall_clock_freshness=enforce_wall_clock_freshness,
            previous_release=previous_release,
        )


class MarketPegReplayTest(unittest.TestCase):
    def test_market_peg_engine_loader_ignores_preloaded_module(self):
        previous = sys.modules.get("openrouter_pricing_engine")
        fake = type("FakeEngine", (), {"liquidity_volume_floor": staticmethod(lambda _tokens: 1)})()
        try:
            sys.modules["openrouter_pricing_engine"] = fake
            loaded, executed_sha256 = catalog_release.load_openrouter_pricing_engine()
            self.assertEqual(pathlib.Path(loaded.__file__).resolve(), ROOT / "scripts" / "openrouter_pricing_engine.py")
            # The real module is loaded, not the preloaded fake: it carries no
            # liquidity_volume_floor (that basis was removed) and has the real API.
            self.assertFalse(hasattr(loaded, "liquidity_volume_floor"))
            self.assertEqual(loaded.SNAPSHOT_SCHEMA_VERSION, openrouter_pricing_engine.SNAPSHOT_SCHEMA_VERSION)
            self.assertEqual(executed_sha256, catalog_release.sha256((ROOT / "scripts" / "openrouter_pricing_engine.py").read_bytes()))
        finally:
            if previous is None:
                sys.modules.pop("openrouter_pricing_engine", None)
            else:
                sys.modules["openrouter_pricing_engine"] = previous

    def test_market_peg_accepts_recomputed_retained_liquidity(self):
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), today)
            validate_market_fixture(inputs)

    def test_market_peg_replay_retains_active_endpoints_by_request_floor(self):
        # OpenRouter removed the 30d token volume, so the model-relative volume
        # floor is gone; the engine now gates on a fixed 30m request_count floor
        # and takes an unweighted median over active endpoints. Both endpoints
        # above the default floor (1) are retained, and the release-side replay
        # delegates to the engine validator.
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(
                pathlib.Path(raw),
                today,
                target_total_tokens=20_000_001,
                target_endpoint_tokens=(500, 1500),
            )
            liquidity = inputs["snapshot"]["rows"][0]["pricing"]["liquidity_filter"]
            self.assertEqual(liquidity["price_median_method"], "unweighted_over_active_endpoints")
            self.assertEqual(liquidity["minimum_request_count_last_30m"], 1)
            self.assertEqual(
                sorted(candidate["request_count_last_30m"] for candidate in liquidity["eligible_endpoint_liquidity"]),
                [500, 1500],
            )
            validate_market_fixture(inputs)

    def test_market_peg_accepts_normalized_published_rate_row(self):
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(
                pathlib.Path(raw),
                today,
                model_id="nvidia/nemotron-3-nano-30b-a3b",
                published_rate_key="nemotron-3-nano-30b-a3b",
            )
            self.assertNotIn("nvidia/nemotron-3-nano-30b-a3b", inputs["rate_card_obj"]["rows"])
            validate_market_fixture(inputs)

    HELD = "example/unlisted-model"

    def test_market_peg_accepts_a_held_key_at_its_exact_current_rate(self):
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), today, held_model=self.HELD)
            proposal = json.loads(inputs["paths"]["rate_proposal"].read_text(encoding="utf-8"))
            held = next(row for row in proposal["held"] if row["model_id"] == self.HELD)
            self.assertEqual(held["proposed_rates"]["completion_rate_per_mtok"], 170000)
            self.assertEqual(inputs["demand_obj"]["rows"][self.HELD]["demand_weight"], 0.4)
            validate_market_fixture(inputs)
            # Against the authenticated previous release the held row and weight must be unchanged.
            previous = {"rate_card_obj": copy.deepcopy(inputs["rate_card_obj"]), "demand_obj": copy.deepcopy(inputs["demand_obj"])}
            validate_market_fixture(inputs, previous_release=previous)
            moved = copy.deepcopy(previous)
            moved["rate_card_obj"]["rows"][self.HELD]["completion_rate_per_mtok"] = 150000
            with self.assertRaisesRegex(catalog_release.CatalogError, rf"rate-card row '{self.HELD}'.completion_rate_per_mtok does not match"):
                validate_market_fixture(inputs, previous_release=moved)
            reweighted = copy.deepcopy(previous)
            reweighted["demand_obj"]["rows"][self.HELD]["demand_weight"] = 0.2
            with self.assertRaisesRegex(catalog_release.CatalogError, r"no demand signal but its demand_weight is not min\(previous release weight, lowest cohort weight\)"):
                validate_market_fixture(inputs, previous_release=reweighted)

    def test_market_peg_holds_unranked_weights_on_the_cohort_scale(self):
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), today, held_model=self.HELD)
            rows = inputs["demand_obj"]["rows"]
            ceiling = openrouter_pricing_engine.demand_hold_ceiling(rows)
            self.assertIsNone(rows[self.HELD]["rank"])
            self.assertLessEqual(rows[self.HELD]["demand_weight"], ceiling)
            # A feed that keeps the stale operator weight above the cohort scale,
            # or a stale operator rank, does not match the replay.
            for field, value in (("demand_weight", 0.99), ("rank", 6)):
                edited = copy.deepcopy(inputs)
                edited["demand_obj"]["rows"][self.HELD][field] = value
                with self.subTest(field=field), self.assertRaisesRegex(catalog_release.CatalogError, rf"demand-rank (row '{self.HELD}'.{field} does not match the proposal|proposal does not equal the engine replay)"):
                    validate_market_fixture(edited)

    def test_demand_feed_ranks_must_be_unique(self):
        demand = json.loads(DEMAND_BYTES)
        ranked = [key for key, row in demand["rows"].items() if row["rank"] is not None]
        demand["rows"][ranked[1]]["rank"] = demand["rows"][ranked[0]]["rank"]
        with self.assertRaisesRegex(catalog_release.CatalogError, "demand-rank: rank .* is shared by"):
            catalog_release.validate_demand(canonical(demand))

    def test_market_peg_rejects_a_hand_edited_held_row(self):
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), today, held_model=self.HELD)
            inputs["rate_card_obj"]["rows"][self.HELD]["completion_rate_per_mtok"] = 175000
            with self.assertRaisesRegex(catalog_release.CatalogError, "rate-card proposal does not equal the engine replay"):
                validate_market_fixture(inputs)

    def test_market_peg_requires_a_derived_row_at_its_base_rates(self):
        base_rates = {"prompt_rate_per_mtok": 80000, "prompt_cache_hit_rate_per_mtok": 20000, "completion_rate_per_mtok": 160000}
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), today, derived_row=("example/new-model-variant", "example/new-model", base_rates))
            validate_market_fixture(inputs)
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(
                pathlib.Path(raw), today,
                derived_row=("example/new-model-variant", "example/new-model", {**base_rates, "completion_rate_per_mtok": 88000}),
            )
            with self.assertRaisesRegex(catalog_release.CatalogError, "rate-card row 'example/new-model-variant'.completion_rate_per_mtok does not match the proposal"):
                validate_market_fixture(inputs)

    CLASS_3B = {"prompt_rate_per_mtok": 13500, "prompt_cache_hit_rate_per_mtok": 3375, "completion_rate_per_mtok": 27000}

    def class_priced_market_inputs(self, directory: pathlib.Path, *, published=None, entry_overrides=None) -> dict:
        entry = {
            "canonical_model_id": "qwen2-vl-2b-instruct",
            "catalog_key": "mlx-community/qwen2-vl-2b-instruct-4bit",
            "rate_class": "class-3b",
            "reason": "unit-test: no OpenRouter market",
        }
        entry.update(entry_overrides or {})
        today = datetime.now(timezone.utc).date().isoformat()
        inputs = market_replay_inputs(
            directory, today,
            class_priced={"entry": entry, "published": dict(published or self.CLASS_3B)},
        )
        source = directory / "rate-card-source.json"
        source.write_bytes(canonical({
            "schema_version": catalog_release.RATE_CARD_SOURCE_SCHEMA,
            "generated_at": "2026-09-14T00:00:00Z",
            "policy_version": "market-unit-v1",
            "usd_per_million_credits": 1.0,
            "provider_share_bps": 9000,
            "global_multiplier_ppm": 1000000,
            "rows": {},
            "classes": {"class-3b": dict(self.CLASS_3B), "class-8b": dict(self.CLASS_3B)},
        }))
        inputs["rate_card_source"] = source
        return inputs

    def validate_class_priced(self, inputs: dict, rate_classes=None) -> None:
        paths = inputs["paths"]
        with patch.object(catalog_release, "MARKET_PEG_BIND_PATH", paths["bind"]), \
                patch.object(catalog_release, "RATE_CARD_SOURCE_PATH", inputs["rate_card_source"]):
            catalog_release.validate_market_peg(
                paths["rate_proposal"], paths["demand_proposal"], paths["snapshot"], paths["policy"],
                inputs["candidate_obj"], inputs["demand_obj"], inputs["rate_card_obj"],
                rate_classes=rate_classes,
            )

    def test_market_peg_accepts_class_priced_key_at_its_class_rates(self):
        with tempfile.TemporaryDirectory() as raw:
            inputs = self.class_priced_market_inputs(pathlib.Path(raw))
            self.assertNotIn("mlx-community/qwen2-vl-2b-instruct-4bit", inputs["demand_obj"]["rows"])
            self.validate_class_priced(inputs, rate_classes={
                "example/new-model": "class-8b",
                "mlx-community/qwen2-vl-2b-instruct-4bit": "class-3b",
            })

    def test_market_peg_rejects_class_priced_row_off_its_class_rates(self):
        with tempfile.TemporaryDirectory() as raw:
            inputs = self.class_priced_market_inputs(
                pathlib.Path(raw), published={**self.CLASS_3B, "completion_rate_per_mtok": 30000},
            )
            with self.assertRaisesRegex(catalog_release.CatalogError, "does not equal 'class-3b' rates"):
                self.validate_class_priced(inputs)

    def test_market_peg_checks_class_priced_row_against_its_operator_rates(self):
        operator_rates = {"prompt_rate_per_mtok": 90000, "prompt_cache_hit_rate_per_mtok": 15000, "completion_rate_per_mtok": 420000}
        with tempfile.TemporaryDirectory() as raw:
            self.validate_class_priced(self.class_priced_market_inputs(
                pathlib.Path(raw), published=operator_rates, entry_overrides={"operator_rates": operator_rates}))
        with tempfile.TemporaryDirectory() as raw:
            # The class rates no longer price a key that carries operator rates.
            inputs = self.class_priced_market_inputs(pathlib.Path(raw), entry_overrides={"operator_rates": operator_rates})
            with self.assertRaisesRegex(catalog_release.CatalogError, "does not equal its operator rates"):
                self.validate_class_priced(inputs)

    def test_market_peg_rejects_class_priced_rate_class_not_matching_artifact_feed(self):
        with tempfile.TemporaryDirectory() as raw:
            inputs = self.class_priced_market_inputs(pathlib.Path(raw), entry_overrides={"rate_class": "class-8b"})
            with self.assertRaisesRegex(catalog_release.CatalogError, "does not match its artifact-feed rate_class"):
                self.validate_class_priced(inputs, rate_classes={"mlx-community/qwen2-vl-2b-instruct-4bit": "class-3b"})

    def test_market_peg_rejects_class_priced_class_without_source_rates(self):
        with tempfile.TemporaryDirectory() as raw:
            inputs = self.class_priced_market_inputs(pathlib.Path(raw), entry_overrides={"rate_class": "class-32b"})
            with self.assertRaisesRegex(catalog_release.CatalogError, "has no rates for it"):
                self.validate_class_priced(inputs)

    def test_market_peg_rejects_tampered_snapshot_median(self):
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), today)
            snapshot = copy.deepcopy(inputs["snapshot"])
            snapshot["rows"][0]["pricing"]["completion_per_mtok"] = "0.2000001"
            snapshot["rows"][0]["pricing"]["completion_per_token"] = "0.0000002000001"
            snapshot["content_digest"] = openrouter_pricing_engine.sha256_prefixed(
                openrouter_pricing_engine.snapshot_digest_payload(snapshot)
            )
            paths = inputs["paths"]
            paths["snapshot"].write_bytes(canonical(snapshot))
            generated_at = datetime.fromisoformat(today + "T12:00:00+00:00")
            with self.assertRaisesRegex(openrouter_pricing_engine.SchemaError, "median price"):
                openrouter_pricing_engine.build_proposal(
                    snapshot, inputs["policy"], inputs["rate_card_obj"], now=generated_at
                )

    def test_market_peg_rejects_retained_free_endpoint_identity(self):
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), today)
            snapshot = copy.deepcopy(inputs["snapshot"])
            candidate = snapshot["rows"][0]["pricing"]["liquidity_filter"]["eligible_endpoint_liquidity"][0]
            candidate["endpoint_model_id"] = "example/new-model:free"
            snapshot["content_digest"] = openrouter_pricing_engine.sha256_prefixed(
                openrouter_pricing_engine.snapshot_digest_payload(snapshot)
            )
            paths = inputs["paths"]
            paths["snapshot"].write_bytes(canonical(snapshot))
            bind = json.loads(paths["bind"].read_text())
            bind["content_digest"] = snapshot["content_digest"]
            paths["bind"].write_bytes(canonical(bind))
            inputs["snapshot"] = snapshot
            # The release replay now delegates to the engine validator, which
            # rejects a :free endpoint identity in the retained liquidity.
            with self.assertRaisesRegex(catalog_release.CatalogError, "endpoint_model_id is invalid"):
                validate_market_fixture(inputs)

    def test_market_peg_rejects_snapshot_stale_at_release_time(self):
        with tempfile.TemporaryDirectory() as raw:
            stale_date = (datetime.now(timezone.utc).date() - timedelta(days=10)).isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), stale_date)
            with self.assertRaisesRegex(catalog_release.CatalogError, "older than 48 hours"):
                validate_market_fixture(inputs)

    def test_market_peg_rejects_snapshot_two_calendar_days_old_at_release_time(self):
        with tempfile.TemporaryDirectory() as raw:
            boundary_date = (datetime.now(timezone.utc).date() - timedelta(days=2)).isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), boundary_date)
            with self.assertRaisesRegex(catalog_release.CatalogError, "older than 48 hours"):
                validate_market_fixture(inputs)

    def test_market_peg_rejects_future_snapshot_window(self):
        with tempfile.TemporaryDirectory() as raw:
            future_date = (datetime.now(timezone.utc).date() + timedelta(days=10)).isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), future_date)
            with self.assertRaisesRegex(catalog_release.CatalogError, "in the future"):
                validate_market_fixture(inputs)

    def test_market_peg_rejects_row_date_outside_declared_window(self):
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date()
            inputs = market_replay_inputs(pathlib.Path(raw), today.isoformat())
            snapshot = copy.deepcopy(inputs["snapshot"])
            metadata = snapshot["source"]["fetch_metadata"]
            metadata["ranking_window_start_date"] = (today - timedelta(days=2)).isoformat()
            metadata["ranking_window_end_date"] = today.isoformat()
            metadata["demand_window_days"] = 3
            snapshot["rows"][0]["demand"]["ranking_date"] = (today - timedelta(days=10)).isoformat()
            snapshot["content_digest"] = openrouter_pricing_engine.sha256_prefixed(
                openrouter_pricing_engine.snapshot_digest_payload(snapshot)
            )
            paths = inputs["paths"]
            paths["snapshot"].write_bytes(canonical(snapshot))
            bind = json.loads(paths["bind"].read_text())
            bind["content_digest"] = snapshot["content_digest"]
            paths["bind"].write_bytes(canonical(bind))
            with self.assertRaisesRegex(catalog_release.CatalogError, "outside the declared ranking window"):
                validate_market_fixture(inputs)

    def test_market_peg_verify_replay_does_not_recheck_wall_clock_staleness(self):
        with tempfile.TemporaryDirectory() as raw:
            stale_date = (datetime.now(timezone.utc).date() - timedelta(days=10)).isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), stale_date)
            validate_market_fixture(inputs, enforce_wall_clock_freshness=False)

    def test_market_peg_rejects_legacy_snapshot_schema(self):
        with tempfile.TemporaryDirectory() as raw:
            today = datetime.now(timezone.utc).date().isoformat()
            inputs = market_replay_inputs(pathlib.Path(raw), today)
            snapshot = copy.deepcopy(inputs["snapshot"])
            snapshot["schema_version"] = openrouter_pricing_engine.LEGACY_SNAPSHOT_SCHEMA_VERSION
            paths = inputs["paths"]
            paths["snapshot"].write_bytes(canonical(snapshot))
            with self.assertRaisesRegex(catalog_release.CatalogError, "current retained-liquidity schema"):
                validate_market_fixture(inputs)

    def test_cli_market_ingest_requires_all_named_inputs(self):
        stream = io.StringIO()
        argv = ["catalog-release.py", "generate", "--market-rate-proposal", "/tmp/rate.json"]
        with patch.object(sys, "argv", argv), contextlib.redirect_stderr(stream):
            self.assertEqual(catalog_release.main(), 1)
        self.assertIn("market ingest requires all four --market-* paths", stream.getvalue())

class IntakeDecisionTest(unittest.TestCase):
    """SPEC-023 §3.7.8: `intake_decision_sha256` is `null` ONLY for a release that
    adds no `listed` row and promotes no row to `recommendable`."""

    DIGEST = "c" * 64

    def candidate_with(self, key: str, status: str) -> dict:
        candidate = copy.deepcopy(CANDIDATE_OBJ)
        if key in candidate["rows"]:
            candidate["rows"][key]["runtime_status"] = status
        else:
            row = copy.deepcopy(candidate["rows"]["qwen3-8b"])
            row["runtime_status"] = status
            candidate["rows"][key] = row
        return candidate

    def tiers(self, overrides: dict[str, str]) -> dict[str, int]:
        tiers = catalog_release.candidate_admission_tiers(CANDIDATE_OBJ)
        for key, status in overrides.items():
            tiers[key] = catalog_release.CANDIDATE_ADMISSION_TIER[status]
        return tiers

    def test_each_add_or_promote_transition_requires_a_digest(self):
        cases = {
            "added as listed": ("brand-new-key", "listed", None),
            "added as recommendable": ("brand-new-key", "recommendable", None),
            "candidate to listed": ("qwen3-8b", "listed", "candidate"),
            "candidate to recommendable": ("qwen3-8b", "recommendable", "candidate"),
            "blocked to listed": ("qwen3-8b", "listed", "blocked"),
            "listed to recommendable": ("qwen3-8b", "recommendable", "listed"),
        }
        for name, (key, status, previous_status) in cases.items():
            with self.subTest(name):
                candidate = self.candidate_with(key, status)
                if previous_status is None:
                    previous = self.tiers({})
                    previous.pop(key, None)
                else:
                    previous = self.tiers({key: previous_status})
                with self.assertRaises(catalog_release.CatalogError) as caught:
                    catalog_release.require_intake_decision(
                        candidate, previous, None, activation=False
                    )
                self.assertIn("intake_decision_sha256 is null", str(caught.exception))
                self.assertIn(key, str(caught.exception))
                # The same release WITH the digest passes.
                catalog_release.require_intake_decision(
                    candidate, previous, self.DIGEST, activation=False
                )

    def test_a_release_with_no_transition_may_carry_null(self):
        catalog_release.require_intake_decision(
            CANDIDATE_OBJ, catalog_release.candidate_admission_tiers(CANDIDATE_OBJ), None, activation=False
        )

    def test_a_demotion_needs_no_intake_decision(self):
        demoted = self.candidate_with("qwen3-8b", "candidate")
        catalog_release.require_intake_decision(
            demoted, catalog_release.candidate_admission_tiers(CANDIDATE_OBJ), None, activation=False
        )

    def test_unavailable_prior_state_fails_closed_after_activation(self):
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_intake_decision(CANDIDATE_OBJ, None, None, activation=False)
        self.assertIn("--previous-release-dir", str(caught.exception))

    def test_unavailable_prior_state_at_activation_requires_a_digest(self):
        with self.assertRaises(catalog_release.CatalogError) as caught:
            catalog_release.require_intake_decision(CANDIDATE_OBJ, None, None, activation=True)
        self.assertIn("may not be null", str(caught.exception))
        catalog_release.require_intake_decision(CANDIDATE_OBJ, None, self.DIGEST, activation=True)

    def test_prior_state_is_proven_from_the_ledger_candidate_digest(self):
        """The activation release's prior admission state comes from the ledger's
        recorded `autotune-candidates.json` digest: re-stamping the current
        catalog with the preceding release's `version`/`generated_at` reproduces
        its exact bytes when, and only when, nothing else changed."""
        previous_id = "published-earlier-v1"
        restamped = dict(CANDIDATE_OBJ)
        restamped["version"] = previous_id
        restamped["generated_at"] = "2026-08-01T00:00:00Z"
        digest = catalog_release.sha256(catalog_release.canonical_bytes(restamped))
        history = {previous_id: {
            "generated_at": "2026-08-01T00:00:00Z",
            "policy_version": CANDIDATE_OBJ["policy_version"],
            "feeds": {"autotune-candidates.json": {
                "bytes": 10, "sha256": digest, "signer_key_id": "k", "version": previous_id,
            }},
        }}
        self.assertEqual(
            catalog_release.previous_candidate_admission(CANDIDATE_OBJ, history, None),
            catalog_release.candidate_admission_tiers(CANDIDATE_OBJ),
        )
        self.assertEqual(
            catalog_release.previous_candidate_statuses(CANDIDATE_OBJ, history, None),
            {key: row["runtime_status"] for key, row in CANDIDATE_OBJ["rows"].items()},
        )
        # A candidate catalog that changed in any other way no longer matches the
        # recorded digest, so prior state is reported unavailable.
        changed = self.candidate_with("qwen3-8b", "listed")
        self.assertIsNone(catalog_release.previous_candidate_admission(changed, history, None))
        self.assertIsNone(catalog_release.previous_candidate_statuses(changed, history, None))


HISTORICAL_CB_POLICY_EXPIRES_AT = "2026-12-25T00:00:00Z"
# Rows a pricing release repriced after activation, at the rates the
# pre-activation release published. The rewind puts them back.
PRE_ACTIVATION_REPRICED_ROWS = {
    # published-2026-11-11-openrouter-reprice-v283 (OpenRouter median - 20%)
    "qwen3.5-27b": {"prompt_rate_per_mtok": 208000, "prompt_cache_hit_rate_per_mtok": 52000, "completion_rate_per_mtok": 1728000},
    "qwen3.5-35b-a3b": {"prompt_rate_per_mtok": 130000, "prompt_cache_hit_rate_per_mtok": 32500, "completion_rate_per_mtok": 1000000},
    "qwen3.6-35b-a3b": {"prompt_rate_per_mtok": 148800, "prompt_cache_hit_rate_per_mtok": 37200, "completion_rate_per_mtok": 800000},
    "qwen3.8-27b": {"prompt_rate_per_mtok": 192000, "prompt_cache_hit_rate_per_mtok": 48000, "completion_rate_per_mtok": 2000000},
    # published-2026-11-30-openrouter-reprice (OpenRouter median - 20%, mapped keys outside the cohort)
    "google-gemma-4-26b-a4b-it": {"prompt_rate_per_mtok": 60000, "prompt_cache_hit_rate_per_mtok": 15000, "completion_rate_per_mtok": 240000},
    "gemma-4-26b-a4b-it": {"prompt_rate_per_mtok": 60000, "prompt_cache_hit_rate_per_mtok": 15000, "completion_rate_per_mtok": 240000},
    "meta-llama/llama-3.1-8b-instruct": {"prompt_rate_per_mtok": 13500, "prompt_cache_hit_rate_per_mtok": 3375, "completion_rate_per_mtok": 27000},
    "openai/gpt-oss-120b": {"prompt_rate_per_mtok": 68000, "prompt_cache_hit_rate_per_mtok": 17000, "completion_rate_per_mtok": 136000},
    "openai/gpt-oss-20b": {"prompt_rate_per_mtok": 50000, "prompt_cache_hit_rate_per_mtok": 12500, "completion_rate_per_mtok": 100000},
    "qwen3-32b": {"prompt_rate_per_mtok": 110000, "prompt_cache_hit_rate_per_mtok": 27500, "completion_rate_per_mtok": 220000},
    "qwen3.6-27b": {"prompt_rate_per_mtok": 240000, "prompt_cache_hit_rate_per_mtok": 60000, "completion_rate_per_mtok": 2160000},
    # The rule 8 `default`.
    "default": {"prompt_rate_per_mtok": 500000, "prompt_cache_hit_rate_per_mtok": 125000, "completion_rate_per_mtok": 1000000},
}
# Demand rows a market-pegged release reweighted after activation (SPEC-023
# §3.3.2 rule 2 binds Score-A demand_weight to the proposal), at the weight and
# rank the pre-activation release published. Rows admitted later are dropped
# by the rewind before this applies.
PRE_ACTIVATION_REWEIGHTED_DEMAND_ROWS = {
    # published-2026-11-30-openrouter-reprice: cohort keys take the proposal
    # weight and rank; held and derived keys drop to rank null at
    # min(previous weight, lowest cohort weight).
    "deepseek/deepseek-v4-flash": {"demand_weight": 0.15, "rank": None},
    "deepseek/deepseek-v4-flash-abliterated": {"demand_weight": 0.15, "rank": None},
    "google-gemma-4-26b-a4b-it": {"demand_weight": 0.55, "rank": 22},
    "meta-llama/llama-3.1-8b-instruct": {"demand_weight": 0.45, "rank": 3},
    "meta-llama/llama-3.2-3b-instruct": {"demand_weight": 0.42, "rank": 4},
    "nvidia/nemotron-3-nano-30b-a3b": {"demand_weight": 0.3, "rank": 68},
    "openai/gpt-oss-120b": {"demand_weight": 0.5, "rank": 27},
    "openai/gpt-oss-20b": {"demand_weight": 0.6, "rank": 2},
    "qwen/qwen3-30b-a3b-instruct-2507": {"demand_weight": 0.42, "rank": 29},
    "qwen/qwen3.5-27b": {"demand_weight": 0.32, "rank": 31},
    "qwen/qwen3.5-35b-a3b": {"demand_weight": 0.3, "rank": 32},
    "qwen/qwen3.6-27b": {"demand_weight": 0.25, "rank": 34},
    "qwen/qwen3.6-35b-a3b": {"demand_weight": 0.45, "rank": 28},
    "qwen/qwen3.8-27b": {"demand_weight": 0.4, "rank": 30},
    "qwen2.5-coder-32b-instruct": {"demand_weight": 0.35, "rank": 6},
    "qwen3-32b": {"demand_weight": 0.4, "rank": 5},
    "qwen3-8b": {"demand_weight": 0.38, "rank": 18},
    "qwen3-coder-30b-a3b-instruct": {"demand_weight": 0.8, "rank": 1},
    "z-ai/glm-4.5-air": {"demand_weight": 0.25, "rank": 33},
    "zai-org/glm-5.3-flash": {"demand_weight": 0.25, "rank": None},
    "zai-org/glm-5.3-flash-uncensored": {"demand_weight": 0.15, "rank": None},
}
# #2688 router-backend Phase A/B rate rows added in v308/v309 without candidate rows.
PRE_ACTIVATION_NON_CANDIDATE_RATE_ROWS = {
    "deepseek/deepseek-v4.1-flash-uncensored",
    "moonshotai/kimi-k3.1-pro-uncensored",
    "qwen-4-35b-a3b-uncensored",
    "zai-org/glm-5.3-uncensored",
    "anthropic/claude-fable-5.2",
    "anthropic/claude-opus-5.5",
    "anthropic/claude-sonnet-5.5",
    "deepseek/deepseek-v4-pro-0813",
    "deepseek/deepseek-v4.1-flash",
    "deepseek/deepseek-v4.1-flash-uncensored-tee",
    "gemini-4-neon",
    "gpt-6.2-astra",
    "moonshotai/kimi-k3",
    "moonshotai/kimi-k3.1-pro",
    "z-ai/glm-5.2",
    "z-ai/glm-5.3",
}


class HermeticRelease:
    """A throwaway copy of the release inputs the real `generate` can mutate.

    The activation defects this guards against only appear when `generate` is run
    for real, twice, across releases — the unit tests around the helpers were all
    green while the documented signing flow could not complete. Everything here
    is a temp directory and a runtime-generated Ed25519 key; the only stubs are
    `verify_tier2_signature` (Go-backed, orthogonal, covered by
    `scripts/test-catalog-release.sh`) and `base_release_ledger`, whose git
    baseline cannot be resolved for a path outside the repository.
    """

    KEY_ID = "test-hermetic-v1"
    # A SECOND concurrently trusted key, as a rotation bridge has. Its presence is
    # what makes "the keyring accepted this signature" and "one operator signed
    # this release" two different statements (SPEC-023 §3.7.2 / AC-CAT-1).
    ALT_KEY_ID = "test-hermetic-v2"
    SIGNED_FEEDS = (
        "autotune-candidates.json",
        "demand-rank.json",
        "rate-card.json",
        "continuous-batching-policy.json",
        "autotune-artifacts.json",
    )
    STAGED_FILES = (
        "release.json", "trusted-keys.json", "tier2-catalog.json",
        "autotune-candidates.json", "demand-rank.json", "rate-card.json",
        "continuous-batching-policy.json", "autotune-artifacts.json",
    )

    def __init__(self, root: pathlib.Path, openssl: str):
        self.root = root
        self.openssl = openssl
        self.catalog = root / "catalog"
        self.static = root / "static"
        self.key = root / "signing.pem"
        self.alt_key = root / "signing-alt.pem"
        shutil.copytree(CATALOG, self.catalog)
        # The rule-9 parity gate reads the coordinator config; a throwaway copy
        # lets a test drift it without touching the reviewed money-path file.
        (root / "coordinator.yaml").write_text(COORDINATOR_YAML_TEXT, encoding="utf-8")
        self.static.mkdir()
        keys = {}
        for key_id, key_path in ((self.KEY_ID, self.key), (self.ALT_KEY_ID, self.alt_key)):
            subprocess.run(
                [openssl, "genpkey", "-algorithm", "ed25519", "-out", str(key_path)],
                check=True, capture_output=True,
            )
            der = subprocess.run(
                [openssl, "pkey", "-in", str(key_path), "-pubout", "-outform", "DER"],
                check=True, capture_output=True,
            ).stdout
            keys[key_id] = {
                "public_key_base64": base64.b64encode(der[-32:]).decode("ascii"),
                "status": "active",
            }
        (self.catalog / "trusted-keys.json").write_text(json.dumps({
            "schema_version": "macprovider.autotune-keys.v1",
            "keys": keys,
        }, indent=2, sort_keys=True) + "\n")
        self.rewind_to_pre_activation()
        self.baseline = (self.catalog / "release-ledger.json").read_bytes()
        self._saved: dict[str, object] = {}

    def rewind_to_pre_activation(self) -> None:
        """Start from the last release BEFORE the committed activation release.

        The harness drives the pre-activation -> activation -> post-activation
        sequence itself, so a repository that has already cut its activation
        release is rewound: the artifact-bound ledger rows are dropped, the
        published artifact feed is removed, and the stamp-derived fields are
        restored to the preceding release. The rewind must reproduce that
        release's ledger-bound feed bytes exactly, or it fails loudly."""
        ledger_path = self.catalog / "release-ledger.json"
        ledger = json.loads(ledger_path.read_text())
        bound = [
            release_id
            for release_id, row in ledger["releases"].items()
            if catalog_release.artifact_bound_row(row)
        ]
        if not bound:
            return
        # Rows the activation release did not bind were admitted after it, by
        # this or any later intake release.
        activation_id = min(
            bound, key=lambda rid: catalog_release.release_order_key(rid, ledger["releases"][rid])
        )
        activation_keys = {
            binding["model_key"] for binding in ledger["releases"][activation_id]["artifact_bindings"]
        }
        for release_id in bound:
            del ledger["releases"][release_id]
        ledger["schema_version"] = catalog_release.LEDGER_SCHEMA_V2
        ledger_path.write_bytes(catalog_release.ledger_bytes(ledger))
        release_id, row = max(
            ledger["releases"].items(),
            key=lambda item: catalog_release.release_order_key(item[0], item[1]),
        )
        generated_at = row["generated_at"]
        (self.catalog / "autotune-artifacts.json").unlink()
        # A native-MTP admission requires the artifact-bound feed set, so the
        # pre-activation state has no admission inputs either.
        for name in (
            "native-mtp-admission.json", "native-mtp-admission-tuple.json", "native-mtp-admission-release.json",
            "native-mtp-variants.json",
        ):
            (self.catalog / name).unlink(missing_ok=True)
        # The historical pre-activation release had no CB admission entries.
        # Rewind both the feed and its authoring source before regenerating it.
        for name in ("continuous-batching-policy.json", "continuous-batching-policy-source.json"):
            path = self.catalog / name
            if path.exists():
                obj = json.loads(path.read_text())
                obj["entries"] = []
                path.write_bytes(catalog_release.canonical_bytes(obj))
        # Rows admitted through the intake lane after activation did not exist
        # in the pre-activation release: drop them, with their artifact-source
        # and tier2-binding entries, and the intake decision that admitted them.
        # The committed intake decision names only the latest release's
        # admissions, so earlier intake releases' rows come from the ledger. A
        # later release that admits nothing carries no intake decision at all.
        intake_path = self.catalog / "intake-decision.json"
        admitted = set(json.loads((self.catalog / "autotune-candidates.json").read_text())["rows"]) - activation_keys
        if intake_path.exists():
            admitted |= {d["model_key"] for d in json.loads(intake_path.read_text())["decisions"]}
            intake_path.unlink()
        if admitted:
            candidates_path = self.catalog / "autotune-candidates.json"
            candidates = json.loads(candidates_path.read_text())
            for key in admitted:
                candidates["rows"].pop(key, None)
            candidates_path.write_bytes(catalog_release.canonical_bytes(candidates))
            source_path = self.catalog / "autotune-artifacts-source.json"
            source = json.loads(source_path.read_text())
            for key in admitted:
                source["models"].pop(key, None)
            source_path.write_text(json.dumps(source, indent=2, sort_keys=True) + "\n")
            binding_path = self.catalog / "tier2-identity-binding.json"
            binding = json.loads(binding_path.read_text())
            admitted_model_ids = {m["model_id"] for m in binding["models"] if m["catalog_key"] in admitted}
            binding["models"] = [m for m in binding["models"] if m["catalog_key"] not in admitted]
            binding_path.write_text(json.dumps(binding, indent=2, sort_keys=True) + "\n")
            # A promotion to recommendable also carried a demand row, a Tier-2
            # catalog entry, a rate row (rate-card source, published rate card,
            # coordinator rewards row) and the acknowledged move onto that row.
            demand_path = self.catalog / "demand-rank.json"
            demand = json.loads(demand_path.read_text())
            for key in admitted:
                demand["rows"].pop(key, None)
            demand_path.write_bytes(catalog_release.canonical_bytes(demand))
            self.strip_tier2_models(admitted_model_ids)
        self.strip_promoted_rate_rows(admitted | PRE_ACTIVATION_NON_CANDIDATE_RATE_ROWS)
        self.restore_pre_activation_rates()
        # #2548 item 4 (v300) lowered openai/gpt-oss-20b min_ram_gb 24 -> 20 and
        # appended a note; restore the 2026-09-25 pre-activation bytes.
        cand_path = self.catalog / "autotune-candidates.json"
        cand_obj = json.loads(cand_path.read_text())
        gptoss = cand_obj["rows"].get("openai/gpt-oss-20b")
        if isinstance(gptoss, dict) and gptoss.get("min_ram_gb") == 20:
            gptoss["min_ram_gb"] = 24
            suffix = " 2026-12-02 (#2548 item 4): min_ram_gb 24->20 so 24 GB Macs pass ram_gb-4 gate."
            if isinstance(gptoss.get("notes"), str) and gptoss["notes"].endswith(suffix):
                gptoss["notes"] = gptoss["notes"][:-len(suffix)]
            cand_path.write_bytes(catalog_release.canonical_bytes(cand_obj))
            art_src_path = self.catalog / "autotune-artifacts-source.json"
            art_src = json.loads(art_src_path.read_text())
            for a in art_src["models"].get("openai/gpt-oss-20b", {}).get("artifacts", {}).values():
                if isinstance(a, dict) and a.get("min_ram_gb") == 20:
                    a["min_ram_gb"] = 24
            art_src_path.write_text(json.dumps(art_src, indent=2, sort_keys=True) + "\n")
        self.bump(release_id, generated_at)

        def restamp(name: str, **fields) -> bytes:
            path = self.catalog / name
            obj = json.loads(path.read_text())
            obj.update(fields)
            path.write_bytes(catalog_release.canonical_bytes(obj))
            return path.read_bytes()

        candidate_sha = catalog_release.sha256((self.catalog / "autotune-candidates.json").read_bytes())
        rewound = {
            "autotune-candidates.json": (self.catalog / "autotune-candidates.json").read_bytes(),
            "demand-rank.json": (self.catalog / "demand-rank.json").read_bytes(),
            "rate-card.json": restamp("rate-card.json", generated_at=generated_at),
            "continuous-batching-policy.json": restamp(
                "continuous-batching-policy.json",
                release_id=release_id,
                generated_at=generated_at,
                candidate_catalog_sha256=candidate_sha,
                # Releases cut before #1947 carried this fixed expires_at; the
                # generator now writes the structural never-expires value.
                expires_at=HISTORICAL_CB_POLICY_EXPIRES_AT,
            ),
        }
        for name, body in rewound.items():
            if catalog_release.sha256(body) != row["feeds"][name]["sha256"]:
                raise AssertionError(f"pre-activation rewind does not reproduce {release_id} {name}")
        binding_path = self.catalog / "tier2-identity-binding.json"
        binding = json.loads(binding_path.read_text())
        binding.update(
            autotune_candidates_sha256=candidate_sha,
            generated_at=generated_at,
            release_id=release_id,
        )
        binding_path.write_text(json.dumps(binding, indent=2, sort_keys=True) + "\n")
        (self.catalog / "release.json").write_text(json.dumps({
            "feeds": row["feeds"],
            "generated_at": generated_at,
            "policy_version": row["policy_version"],
            "release_id": release_id,
            "schema_version": "macprovider.autotune-release.v1",
        }, indent=2, sort_keys=True) + "\n")

    def strip_tier2_models(self, model_ids: set[str]) -> None:
        """Drop Tier-2 entries added by an intake promotion. The envelope
        signature is not re-derived: `verify_tier2_signature` is stubbed here."""
        path = self.catalog / "tier2-catalog.json"
        tier2 = json.loads(path.read_text())
        tier2["models"] = [m for m in tier2["models"] if m["model_id"] not in model_ids]
        path.write_text(json.dumps(tier2, indent=2) + "\n")

    def restore_pre_activation_rates(self) -> None:
        """Put back the rates of rows repriced by a pricing release after
        activation (PRE_ACTIVATION_REPRICED_ROWS) in the rate-card source, the
        published card and the coordinator rewards rows."""
        source_path = self.catalog / "rate-card-source.json"
        source = json.loads(source_path.read_text())
        card_path = self.catalog / "rate-card.json"
        card = json.loads(card_path.read_text())
        yaml_path = self.root / "coordinator.yaml"
        yaml_text = yaml_path.read_text()
        for key, rates in PRE_ACTIVATION_REPRICED_ROWS.items():
            source["rows"][key].update(rates)
            card["rows"][key].update(rates)
            block = re.search(rf"(?m)^    {re.escape(key)}:.*\n((?:      .*\n)+)", yaml_text)
            body = block.group(1)
            for field, value in rates.items():
                credits = field.replace("_rate_per_mtok", "_credits_per_mtok")
                body = re.sub(rf"(?m)^(      {credits}: )\d+", rf"\g<1>{value}", body)
            yaml_text = yaml_text[:block.start(1)] + body + yaml_text[block.end(1):]
        source_path.write_text(json.dumps(source, indent=2, sort_keys=True) + "\n")
        card["version"] = catalog_release.rate_card_projection_hash(card)
        card_path.write_bytes(catalog_release.canonical_bytes(card))
        yaml_path.write_text(yaml_text)
        demand_path = self.catalog / "demand-rank.json"
        demand = json.loads(demand_path.read_text())
        for key, fields in PRE_ACTIVATION_REWEIGHTED_DEMAND_ROWS.items():
            if key in demand["rows"]:
                demand["rows"][key].update(fields)
        demand_path.write_bytes(catalog_release.canonical_bytes(demand))

    def strip_promoted_rate_rows(self, admitted: set[str]) -> None:
        """Drop the rate rows an admission introduced: the rows keyed by the
        admitted model itself, and those found through the acknowledged
        pricing move that let a promoted model resolve onto them."""
        source_path = self.catalog / "rate-card-source.json"
        source = json.loads(source_path.read_text())
        rows = {key for key in admitted if key in source["rows"]}
        card_path = self.catalog / "rate-card.json"
        card = json.loads(card_path.read_text())
        # A staged candidate can introduce a class-expanded rate without an
        # explicit source row. Rewind that materialized row as well.
        rows |= {catalog_release.normalize_model_key(key) for key in admitted
                 if catalog_release.normalize_model_key(key) in card["rows"]}
        acks_path = self.catalog / "acknowledged-pricing-moves.json"
        if acks_path.exists():
            acks = json.loads(acks_path.read_text())
            promoted = {key.lower() for key in admitted}
            moved = {m["to_row"] for m in acks["moves"] if m["model"].lower() in promoted}
            if moved:
                rows |= moved
                acks["moves"] = [m for m in acks["moves"] if m["to_row"] not in moved]
                acks_path.write_text(json.dumps(acks, indent=2) + "\n")
        if not rows:
            return
        for row in rows:
            source["rows"].pop(row, None)
        source_path.write_text(json.dumps(source, indent=2, sort_keys=True) + "\n")
        for row in rows:
            card["rows"].pop(row, None)
        card["version"] = catalog_release.rate_card_projection_hash(card)
        card_path.write_bytes(catalog_release.canonical_bytes(card))
        yaml_path = self.root / "coordinator.yaml"
        kept, skipping = [], False
        for line in yaml_path.read_text().splitlines(keepends=True):
            name = line.strip().split(":", 1)[0]
            if line.startswith("    ") and not line.startswith("     ") and name in rows:
                skipping = True
                continue
            if skipping and line.startswith("      "):
                continue
            skipping = False
            kept.append(line)
        yaml_path.write_text("".join(kept))

    # --- module patching -----------------------------------------------------

    PATHS = {
        "CATALOG_DIR": "catalog",
        "STATIC_DIR": "static",
        "KEYS_PATH": "catalog/trusted-keys.json",
        "MANIFEST_PATH": "catalog/release.json",
        "MANIFEST_SIGNATURE_PATH": "catalog/release.json.sig",
        "LEDGER_PATH": "catalog/release-ledger.json",
        "TIER2_BINDING_PATH": "catalog/tier2-identity-binding.json",
        "TIER2_CATALOG_PATH": "catalog/tier2-catalog.json",
        "ARTIFACT_FEED_PATH": "catalog/autotune-artifacts.json",
        "ARTIFACT_SOURCE_PATH": "catalog/autotune-artifacts-source.json",
        "CB_POLICY_FEED_PATH": "catalog/continuous-batching-policy.json",
        "CB_POLICY_SOURCE_PATH": "catalog/continuous-batching-policy-source.json",
        "NATIVE_MTP_TUPLE_INPUT_PATH": "catalog/native-mtp-admission-tuple.json",
        "NATIVE_MTP_RELEASE_INPUT_PATH": "catalog/native-mtp-admission-release.json",
        "NATIVE_MTP_VARIANTS_PATH": "catalog/native-mtp-variants.json",
        "RATE_CARD_SOURCE_PATH": "catalog/rate-card-source.json",
        "MARKET_PEG_BIND_PATH": "catalog/market-peg-bind.json",
        "INTAKE_DECISION_PATH": "catalog/intake-decision.json",
        "COORDINATOR_YAML_PATH": "coordinator.yaml",
        "SWIFT_GENERATED": "AutotuneCatalog.generated.swift",
        "GO_REJECTED_RELEASES_GENERATED": "rejected_release_ids.generated.go",
    }

    def __enter__(self):
        for name, relative in self.PATHS.items():
            self._saved[name] = getattr(catalog_release, name)
            setattr(catalog_release, name, self.root / relative)
        for name in ("verify_tier2_signature", "base_release_ledger", "keyring", "manifest"):
            self._saved[name] = getattr(catalog_release, name)
        catalog_release.verify_tier2_signature = lambda *args, **kwargs: "tier2-test-key"
        catalog_release.base_release_ledger = lambda: catalog_release.validate_release_ledger(self.baseline)
        # `keyring` and `manifest` bind KEYS_PATH / STATIC_DIR as DEFAULT
        # ARGUMENTS, evaluated at definition time, so rebinding the module
        # globals alone would still read the repository's own release inputs.
        original_keyring = self._saved["keyring"]
        catalog_release.keyring = lambda path=None: original_keyring(
            catalog_release.KEYS_PATH if path is None else path
        )
        original_manifest = self._saved["manifest"]

        def patched_manifest(*args, **kwargs):
            if len(args) < 9 and "sidecar_directory" not in kwargs:
                kwargs["sidecar_directory"] = catalog_release.STATIC_DIR
            return original_manifest(*args, **kwargs)

        catalog_release.manifest = patched_manifest
        return self

    def __exit__(self, *exc):
        for name, value in self._saved.items():
            setattr(catalog_release, name, value)
        return False

    # --- release operations --------------------------------------------------

    def measure_sizes(self) -> None:
        path = self.catalog / "autotune-artifacts-source.json"
        source = json.loads(path.read_text())
        for model in source["models"].values():
            for artifact in model["artifacts"].values():
                artifact["size_bytes"] = FIXTURE_SIZE_BYTES
        path.write_bytes(canonical(source))

    def unmeasure_one_size(self) -> None:
        path = self.catalog / "autotune-artifacts-source.json"
        source = json.loads(path.read_text())
        source["models"]["qwen3-8b"]["artifacts"]["mlx-4bit"]["size_bytes"] = None
        path.write_bytes(canonical(source))

    def bump(self, release_id: str, generated_at: str) -> None:
        for name in ("autotune-candidates.json", "demand-rank.json"):
            path = self.catalog / name
            obj = json.loads(path.read_text())
            obj["version"] = release_id
            obj["generated_at"] = generated_at
            path.write_bytes(catalog_release.canonical_bytes(obj))
        source_path = self.catalog / "rate-card-source.json"
        source = json.loads(source_path.read_text())
        source["generated_at"] = generated_at
        source_path.write_text(json.dumps(source, indent=2, sort_keys=True) + "\n")

    def sign_into(
        self,
        directory: pathlib.Path,
        name: str,
        body: bytes,
        key_id: str | None = None,
    ) -> None:
        """Sign `body` into `<name>.sig`. `key_id` selects the alternate trusted
        key, so a test can produce a sidecar that is genuinely valid under the
        keyring yet signed by a different operator key than its sibling feeds."""
        key_id = key_id or self.KEY_ID
        key_path = self.alt_key if key_id == self.ALT_KEY_ID else self.key
        message = directory / f".{name}.signing"
        message.write_bytes(body)
        signature = subprocess.run(
            [self.openssl, "pkeyutl", "-sign", "-rawin", "-inkey", str(key_path), "-in", str(message)],
            check=True, capture_output=True,
        ).stdout
        message.unlink()
        (directory / f"{name}.sig").write_bytes(json.dumps({
            "key_id": key_id,
            "alg": "ed25519",
            "signature": base64.b64encode(signature).decode("ascii"),
        }).encode())

    def sign(self) -> None:
        for name in self.SIGNED_FEEDS:
            path = self.static / name
            if path.exists():
                self.sign_into(self.static, name, path.read_bytes())

    def cut(self, **kwargs) -> None:
        """The documented flow: generate, sign, regenerate, verify."""
        catalog_release.generate(self.KEY_ID, **kwargs)
        self.sign()
        catalog_release.generate(self.KEY_ID, **kwargs)
        catalog_release.verify()

    def stage(self, destination: pathlib.Path) -> pathlib.Path:
        destination.mkdir(parents=True, exist_ok=True)
        for name in self.STAGED_FILES:
            source = self.catalog / name
            if source.exists():
                shutil.copy2(source, destination / name)
        for name in self.SIGNED_FEEDS:
            sidecar = self.static / f"{name}.sig"
            if sidecar.exists():
                shutil.copy2(sidecar, destination / f"{name}.sig")
        return destination

    def ledger(self) -> dict:
        return json.loads((self.catalog / "release-ledger.json").read_text())

    def manifest(self) -> dict:
        return json.loads((self.catalog / "release.json").read_text())


class HermeticReleaseTest(unittest.TestCase):
    """SPEC-023 §3.7.8 Stage A activation, driven through the real `generate`."""

    @classmethod
    def setUpClass(cls):
        cls.openssl = catalog_release.openssl_executable()

    @contextlib.contextmanager
    def harness(self):
        with tempfile.TemporaryDirectory() as raw:
            with HermeticRelease(pathlib.Path(raw) / "repo", self.openssl) as harness:
                yield harness

    def test_cb_policy_bound_release_is_unaffected_by_the_committed_artifact_source(self):
        """A committed artifact source alone must not implicitly activate its feed:
        `resign` and scheduled freshness renewal call `generate` unconditionally."""
        with self.harness() as harness:
            self.assertTrue((harness.catalog / "autotune-artifacts-source.json").exists())
            harness.bump("published-2026-09-26-renewal-v1", "2026-09-26T00:00:00Z")
            harness.cut()
            self.assertFalse((harness.catalog / "autotune-artifacts.json").exists())
            self.assertEqual(
                set(harness.manifest()["feeds"]), catalog_release.CB_POLICY_BOUND_LEDGER_FEEDS
            )
            self.assertEqual(harness.ledger()["schema_version"], catalog_release.LEDGER_SCHEMA_V2)

    def test_market_peg_bind_requires_named_market_inputs(self):
        """A committed bind claims market provenance, so generation enters the
        replay gate and refuses to proceed without the named replay inputs."""
        with self.harness() as harness:
            (harness.catalog / "market-peg-bind.json").write_bytes(canonical({
                "schema_version": catalog_release.MARKET_PEG_BIND_SCHEMA,
                "content_digest": "sha256:" + "a" * 64,
                "policy_digest": "sha256:" + "b" * 64,
                "engine_sha256": "c" * 64,
                "ranking_window_end_date": "2026-09-20",
            }))
            harness.bump("published-2026-09-26-market-v1", "2026-09-26T00:00:00Z")
            with self.assertRaisesRegex(catalog_release.CatalogError, "market-pegged releases require all four"):
                catalog_release.generate(harness.KEY_ID)

    def test_verify_market_peg_bind_requires_named_market_inputs(self):
        with self.harness() as harness:
            (harness.catalog / "market-peg-bind.json").write_bytes(canonical({
                "schema_version": catalog_release.MARKET_PEG_BIND_SCHEMA,
                "content_digest": "sha256:" + "a" * 64,
                "policy_digest": "sha256:" + "b" * 64,
                "engine_sha256": "c" * 64,
                "ranking_window_end_date": "2026-09-20",
            }))
            original_root = catalog_release.ROOT
            catalog_release.ROOT = harness.root
            try:
                with self.assertRaisesRegex(catalog_release.CatalogError, "named proposal/snapshot/policy inputs are missing") as caught:
                    catalog_release.verify()
                message = str(caught.exception)
                self.assertIn("openrouter-rate-card-proposal.json", message)
                self.assertIn("openrouter-demand-rank-proposal.json", message)
                self.assertIn("openrouter-pricing-snapshot.json", message)
                self.assertIn("openrouter_pricing_policy.json", message)
            finally:
                catalog_release.ROOT = original_root

    def test_non_market_generate_does_not_require_market_provenance_bind(self):
        """Without the bind or --market-pegged flag, non-market authoring stays
        on the normal release gates instead of forcing OpenRouter replay."""
        with self.harness() as harness:
            harness.bump("published-2026-09-26-manual-v1", "2026-09-26T00:00:00Z")
            original = catalog_release.validate_market_peg
            catalog_release.validate_market_peg = Mock(side_effect=catalog_release.CatalogError("unexpected market replay"))
            try:
                catalog_release.generate(harness.KEY_ID)
                catalog_release.validate_market_peg.assert_not_called()
            finally:
                catalog_release.validate_market_peg = original

    def test_generate_enforces_freshness_but_verify_accepts_historical_market_bind(self):
        root_inputs = (
            "openrouter-rate-card-proposal.json",
            "openrouter-demand-rank-proposal.json",
            "openrouter-pricing-snapshot.json",
            "openrouter_pricing_policy.json",
        )
        with self.harness() as harness:
            harness.bump("published-2026-09-26-market-v1", "2026-09-26T00:00:00Z")
            harness.cut()
            (harness.catalog / "market-peg-bind.json").write_bytes(canonical({
                "schema_version": catalog_release.MARKET_PEG_BIND_SCHEMA,
                "content_digest": "sha256:" + "a" * 64,
                "policy_digest": "sha256:" + "b" * 64,
                "engine_sha256": "c" * 64,
                "ranking_window_end_date": "2026-09-20",
            }))
            for name in root_inputs:
                (harness.root / name).write_text("{}\n", encoding="utf-8")

            original_root = catalog_release.ROOT
            original_validate = catalog_release.validate_market_peg
            calls: list[bool] = []

            def historical_freshness_sentinel(*args, **kwargs):
                enforce = kwargs.get("enforce_wall_clock_freshness", True)
                calls.append(enforce)
                if enforce:
                    raise catalog_release.CatalogError("market-peg: snapshot ranking window is older than 48 hours at release time")

            catalog_release.ROOT = harness.root
            catalog_release.validate_market_peg = historical_freshness_sentinel
            try:
                market_paths = tuple(harness.root / name for name in root_inputs)
                with self.assertRaisesRegex(catalog_release.CatalogError, "older than 48 hours"):
                    catalog_release.generate(harness.KEY_ID, market_peg=market_paths)
                catalog_release.verify()
                self.assertEqual(calls, [True, False])
            finally:
                catalog_release.validate_market_peg = original_validate
                catalog_release.ROOT = original_root

    def test_activation_requires_the_explicit_flag(self):
        with self.harness() as harness:
            harness.measure_sizes()
            harness.bump("published-2026-09-26-activation-v1", "2026-09-26T00:00:00Z")
            # A fully measured source still does not activate on its own.
            catalog_release.generate(harness.KEY_ID)
            self.assertFalse((harness.catalog / "autotune-artifacts.json").exists())
            self.assertEqual(
                set(harness.manifest()["feeds"]), catalog_release.CB_POLICY_BOUND_LEDGER_FEEDS
            )

    def test_activation_is_refused_while_a_prerequisite_is_unmet(self):
        with self.harness() as harness:
            harness.unmeasure_one_size()
            harness.bump("published-2026-09-26-activation-v1", "2026-09-26T00:00:00Z")
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.generate(harness.KEY_ID, activate_artifact_feed=True)
            message = str(caught.exception)
            self.assertIn("not activatable yet", message)
            self.assertIn("size_bytes", message)

    def test_activation_requires_a_new_release_id(self):
        with self.harness() as harness:
            harness.measure_sizes()
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.generate(harness.KEY_ID, activate_artifact_feed=True)
            self.assertIn("requires a NEW release_id", str(caught.exception))

    def activate(self, harness) -> str:
        release_id = "published-2026-09-26-activation-v1"
        harness.measure_sizes()
        harness.bump(release_id, "2026-09-26T00:00:00Z")
        harness.cut(activate_artifact_feed=True)
        return release_id

    def market_evidence_dir(self, harness) -> pathlib.Path:
        """An archived market-peg evidence directory; its contents are not read
        because the tests below stub the replay itself."""
        directory = harness.root / "market-evidence"
        directory.mkdir()
        for name in (*catalog_release.MARKET_PEG_INPUT_NAMES, "market-peg-bind.json"):
            (directory / name).write_text("{}\n", encoding="utf-8")
        return directory

    def test_verify_replays_the_market_peg_from_an_evidence_dir_with_the_previous_release(self):
        """SPEC-023 §3.3.2 rule 2: `verify --market-peg-dir` replays the archived
        market peg, and with `--previous-release-dir` hands the authenticated
        previous release to it so held rates are proved against what was live."""
        with self.harness() as harness:
            self.activate(harness)
            previous = harness.stage(harness.root / "previous")
            harness.bump("published-2026-09-26-next-v1", "2026-09-26T00:00:00Z")
            harness.cut(previous_release_dir=previous)
            evidence = self.market_evidence_dir(harness)
            replay = Mock()
            with patch.object(catalog_release, "validate_market_peg", replay):
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    catalog_release.verify(previous_release_dir=previous, market_peg_dir=evidence)
                replay.assert_called_once()
                args, kwargs = replay.call_args
                self.assertEqual(args[:4], tuple(evidence / name for name in catalog_release.MARKET_PEG_INPUT_NAMES))
                self.assertEqual(kwargs["bind_path"], evidence / "market-peg-bind.json")
                self.assertFalse(kwargs["enforce_wall_clock_freshness"])
                self.assertEqual(kwargs["previous_release"]["release_id"], "published-2026-09-26-activation-v1")
                self.assertIn("verified market peg for published-2026-09-26-next-v1", output.getvalue())

                # Without the previous release the replay still runs, and verify
                # says held rows were not checked instead of passing silently.
                replay.reset_mock()
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    catalog_release.verify(market_peg_dir=evidence)
                self.assertIsNone(replay.call_args.kwargs["previous_release"])
                self.assertIn("NOTICE", output.getvalue())
                self.assertIn("held rates and held demand weights were NOT checked", output.getvalue())
            (evidence / "openrouter-pricing-snapshot.json").unlink()
            with self.assertRaisesRegex(catalog_release.CatalogError, "missing openrouter-pricing-snapshot.json"):
                catalog_release.verify(market_peg_dir=evidence)

    def test_market_pegged_generate_after_activation_needs_the_previous_release(self):
        with self.harness() as harness:
            self.activate(harness)
            previous = harness.stage(harness.root / "previous")
            harness.bump("published-2026-09-26-market-v1", "2026-09-26T00:00:00Z")
            evidence = self.market_evidence_dir(harness)
            market_paths = tuple(evidence / name for name in catalog_release.MARKET_PEG_INPUT_NAMES)
            replay = Mock()
            with patch.object(catalog_release, "validate_market_peg", replay):
                with self.assertRaisesRegex(catalog_release.CatalogError, "needs --previous-release-dir so held rows are checked"):
                    catalog_release.generate(harness.KEY_ID, market_peg=market_paths)
                replay.assert_not_called()
                catalog_release.generate(harness.KEY_ID, previous_release_dir=previous, market_peg=market_paths)
                self.assertEqual(replay.call_args.kwargs["previous_release"]["release_id"], "published-2026-09-26-activation-v1")

    def test_activation_bakes_the_published_feed_and_its_signer_into_the_cli_snapshot(self):
        """The compiled-in fallback is the exact signed bytes of the published
        feed together with the sidecar's key_id (the signer `release.json`
        binds), produced by the documented generate → sign → regenerate flow."""
        with self.harness() as harness:
            self.activate(harness)
            generated = pathlib.Path(catalog_release.SWIFT_GENERATED).read_text()
            match = re.search(r'bakedArtifactFeedBase64: String\? = "([A-Za-z0-9+/=]+)"', generated)
            self.assertIsNotNone(match)
            published = (harness.static / "autotune-artifacts.json").read_bytes()
            self.assertEqual(base64.b64decode(match.group(1)), published)
            self.assertIn(f'bakedArtifactFeedSignerKeyID: String? = "{harness.KEY_ID}"', generated)
            self.assertNotIn("bakedArtifactFeedSignerKeyID: String? = nil", generated)

    def test_activation_refuses_a_rate_card_that_differs_from_the_preceding_release(self):
        """§3.3.1 rule 8 as a generation gate: the activation release is the
        first at which class expansion can change a row, and §3.7.8 makes it
        irreversible, so its rate card must project to the ledger's latest
        recorded rate-card version."""
        with self.harness() as harness:
            harness.measure_sizes()
            harness.bump("published-2026-09-26-activation-v1", "2026-09-26T00:00:00Z")
            source_path = harness.catalog / "rate-card-source.json"
            source = json.loads(source_path.read_text())
            source["rows"]["qwen3-8b"]["completion_rate_per_mtok"] += 1
            source_path.write_text(json.dumps(source, indent=2, sort_keys=True) + "\n")
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.generate(harness.KEY_ID, activate_artifact_feed=True)
            self.assertIn("rule 8", str(caught.exception))
            self.assertIn("byte-identical to the preceding release", str(caught.exception))

    def test_verify_re_derives_the_rule_eight_gate_for_the_activation_release(self):
        """Call-site pin: `verify` — the gate CI runs on committed bytes — must
        invoke the rule-8 check for the activation release and must NOT invoke
        it for a four-feed release."""
        calls: list[str] = []
        original = catalog_release.require_rate_card_unchanged_at_activation

        def sentinel(rate_card_obj, history):
            calls.append(rate_card_obj["version"])
            raise catalog_release.CatalogError("rule 8 sentinel")

        with self.harness() as harness:
            harness.bump("published-2026-09-15-pre-activation-v1", "2026-09-15T00:00:00Z")
            harness.cut()  # four-feed release: the gate must not be consulted
            catalog_release.require_rate_card_unchanged_at_activation = sentinel
            try:
                catalog_release.verify()
                self.assertEqual(calls, [])
            finally:
                catalog_release.require_rate_card_unchanged_at_activation = original
            self.activate(harness)
            catalog_release.require_rate_card_unchanged_at_activation = sentinel
            try:
                with self.assertRaises(catalog_release.CatalogError) as caught:
                    catalog_release.verify()
                self.assertIn("rule 8 sentinel", str(caught.exception))
                self.assertEqual(len(calls), 1)
            finally:
                catalog_release.require_rate_card_unchanged_at_activation = original
            catalog_release.verify()

    def test_rewards_parser_tab_rejection_is_scoped_to_the_rewards_block(self):
        """The rule-9 parser's tab rule: a tab above the block is the YAML
        loader's concern; a tab inside the block fails closed; a tab-bearing
        top-level key AFTER the block ends the scan instead of failing it."""
        with self.harness() as harness:
            yaml_path = harness.root / "coordinator.yaml"
            original = yaml_path.read_text()
            above = original.replace("rewards:\n", "tabbed_before:\t\"x\"\nrewards:\n", 1)
            self.assertNotEqual(above, original)
            catalog_release.parse_coordinator_rewards(above)
            after = original.rstrip("\n") + "\ntabbed_after:\t\"x\"\n"
            catalog_release.parse_coordinator_rewards(after)
            inside = original.replace("  provider_share: 0.90", "\tprovider_share: 0.90", 1)
            self.assertNotEqual(inside, original)
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.parse_coordinator_rewards(inside)
            self.assertIn("tabs are not permitted in the rewards block", str(caught.exception))

    def test_emit_from_source_is_wired_through_the_cli(self):
        with self.harness() as harness:
            import sys

            output = harness.root / "cli-rows.yaml"
            argv = sys.argv
            sys.argv = ["catalog-release.py", "emit-coordinator-rate-card", "--from-source", "--output", str(output)]
            try:
                with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(catalog_release.main(), 0)
            finally:
                sys.argv = argv
            self.assertIn("  rate_card:\n", output.read_text())

    def test_generate_and_verify_each_enforce_coordinator_parity(self):
        """The rule-9 gate's CALL SITES, not only its body: removing either call
        must fail a test, because `verify` is the only thing that catches a
        coordinator.yaml rate edit that never re-cut the catalog."""
        with self.harness() as harness:
            release_id = self.activate(harness)
            self.assertTrue(release_id)
            yaml_path = harness.root / "coordinator.yaml"
            original = yaml_path.read_text()
            self.assertIn("provider_share: 0.90", original)
            drifted = original.replace("provider_share: 0.90", "provider_share: 0.12345", 1)
            yaml_path.write_text(drifted)
            with self.assertRaises(catalog_release.CatalogError) as at_verify:
                catalog_release.verify()
            self.assertIn("rate-card parity", str(at_verify.exception))
            with self.assertRaises(catalog_release.CatalogError) as at_generate:
                catalog_release.generate(harness.KEY_ID)
            self.assertIn("rate-card parity", str(at_generate.exception))
            yaml_path.write_text(original)
            catalog_release.verify()

    def test_emit_from_source_projects_authored_classes_post_activation(self):
        """Post-activation the documented emitter path must not deadlock: the
        next cut needs the coordinator rows before it can publish the feed that
        would make source and published classes agree again."""
        with self.harness() as harness:
            self.activate(harness)
            artifact_source_path = harness.catalog / "autotune-artifacts-source.json"
            artifact_source = json.loads(artifact_source_path.read_text())
            artifact_source["models"]["qwen3-8b"]["rate_class"] = "class-3b"
            artifact_source_path.write_bytes(canonical(artifact_source))
            rate_source_path = harness.catalog / "rate-card-source.json"
            rate_source = json.loads(rate_source_path.read_text())
            del rate_source["rows"]["qwen3-8b"]
            class_3b = rate_source["classes"]["class-3b"]
            rate_source_path.write_text(json.dumps(rate_source, indent=2, sort_keys=True) + "\n")

            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.cmd_emit_coordinator_rate_card(harness.root / "rows.yaml")
            self.assertIn("must agree", str(caught.exception))

            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                catalog_release.cmd_emit_coordinator_rate_card(harness.root / "rows.yaml", from_source=True)
            self.assertIn("NOTICE", stderr.getvalue())
            block = (harness.root / "rows.yaml").read_text()
            self.assertIn(f"    qwen3-8b:\n      prompt_credits_per_mtok: {class_3b['prompt_rate_per_mtok']}\n", block)

    def test_activation_then_idempotent_regeneration_then_verify(self):
        """`cut()` IS the runbook sequence: generate, sign, regenerate, verify.
        The second generation must not see this release's own freshly written
        ledger row as prior history."""
        with self.harness() as harness:
            release_id = self.activate(harness)
            feed = (harness.catalog / "autotune-artifacts.json").read_bytes()
            self.assertEqual(
                set(harness.manifest()["feeds"]), catalog_release.ARTIFACT_BOUND_LEDGER_FEEDS
            )
            ledger = harness.ledger()
            self.assertEqual(ledger["schema_version"], catalog_release.LEDGER_SCHEMA_V3)
            row = ledger["releases"][release_id]
            self.assertEqual(
                row["artifact_bindings"],
                catalog_release.artifact_bindings(json.loads(feed)),
            )
            # A third generation is still idempotent, with or without the flag.
            catalog_release.generate(harness.KEY_ID)
            catalog_release.verify()
            self.assertEqual((harness.catalog / "autotune-artifacts.json").read_bytes(), feed)

    def test_post_activation_generate_without_a_previous_release_fails_closed(self):
        with self.harness() as harness:
            self.activate(harness)
            harness.bump("published-2026-09-26-next-v1", "2026-09-26T00:00:00Z")
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.generate(harness.KEY_ID)
            self.assertIn("--previous-release-dir is required", str(caught.exception))

    def test_post_activation_release_with_the_previous_release_directory(self):
        with self.harness() as harness:
            self.activate(harness)
            previous = harness.stage(harness.root / "previous")
            harness.bump("published-2026-09-26-next-v1", "2026-09-26T00:00:00Z")
            harness.cut(previous_release_dir=previous)
            ledger = harness.ledger()
            self.assertEqual(
                set(ledger["releases"]["published-2026-09-26-next-v1"]["feeds"]),
                catalog_release.ARTIFACT_BOUND_LEDGER_FEEDS,
            )

    def test_activate_flag_is_refused_once_an_earlier_release_activated(self):
        with self.harness() as harness:
            self.activate(harness)
            harness.bump("published-2026-09-26-next-v1", "2026-09-26T00:00:00Z")
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.generate(harness.KEY_ID, activate_artifact_feed=True)
            self.assertIn("only to the FIRST artifact-bound release", str(caught.exception))

    def test_a_stale_published_feed_never_activates_implicitly(self):
        with self.harness() as harness:
            harness.measure_sizes()
            harness.bump("published-2026-09-26-stale-v1", "2026-09-26T00:00:00Z")
            (harness.catalog / "autotune-artifacts.json").write_bytes(b"{}")
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.generate(harness.KEY_ID)
            self.assertIn("no release-ledger row binds it", str(caught.exception))

    def test_verify_rejects_a_hand_assembled_cross_release_rebinding(self):
        """AC-CAT-19 through the PUBLIC entry point.

        Generation is not the only way a ledger reaches the release host. A
        release assembled by hand and correctly signed could reuse a
        `(model_key, artifact_id)` under a different identity and still verify,
        because row-level validation only checks uniqueness WITHIN a row. The
        check belongs in the shared ledger validator, so `verify` rejects it.
        """
        with self.harness() as harness:
            release_id = self.activate(harness)
            ledger_path = harness.catalog / "release-ledger.json"
            ledger = json.loads(ledger_path.read_text())
            rebound = copy.deepcopy(ledger["releases"][release_id])
            rebound["artifact_bindings"][0]["hash"] = "4" * 64
            for name, feed in rebound["feeds"].items():
                if name not in {catalog_release.TIER2_CATALOG_FEED_NAME, catalog_release.RATE_CARD_FEED_NAME}:
                    feed["version"] = "published-2026-08-01-hand-assembled-v1"
            ledger["releases"]["published-2026-08-01-hand-assembled-v1"] = rebound
            ledger_path.write_bytes(
                json.dumps(ledger, indent=2, sort_keys=True).encode() + b"\n"
            )
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.verify()
            self.assertIn("recorded with two different bindings", str(caught.exception))

    def test_verify_rejects_an_activation_delta_carrying_a_later_four_feed_release(self):
        """AC-CAT-19 through the PUBLIC entry point, for the FIRST activation.

        `origin/main` has no artifact-bound row, so a single delta introducing both
        the activation row and a chronologically later four-feed row is the one
        state a base-only activation verdict cannot see.
        """
        with self.harness() as harness:
            release_id = self.activate(harness)
            ledger_path = harness.catalog / "release-ledger.json"
            ledger = json.loads(ledger_path.read_text())
            activation = ledger["releases"][release_id]
            reverted_id = "published-2026-09-30-revert-v1"
            reverted = {
                "generated_at": "2026-09-30T00:00:00Z",
                "policy_version": activation["policy_version"],
                "feeds": {
                    name: dict(
                        activation["feeds"][name],
                        version=activation["feeds"][name]["version"]
                        if name in {
                            catalog_release.TIER2_CATALOG_FEED_NAME,
                            catalog_release.RATE_CARD_FEED_NAME,
                        }
                        else reverted_id,
                    )
                    for name in catalog_release.RATE_CARD_BOUND_LEDGER_FEEDS
                },
            }
            ledger["releases"][reverted_id] = reverted
            ledger_path.write_bytes(json.dumps(ledger, indent=2, sort_keys=True).encode() + b"\n")
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.verify()
            self.assertIn(reverted_id, str(caught.exception))
            self.assertIn("reverts to", str(caught.exception))

    def test_a_candidate_change_still_cuts_a_pre_artifact_activation_cb_policy_release(self):
        """Code L1: pre-activation, the committed artifact source is unpublished
        and may lag the candidate catalog. A routine identity update must keep
        producing the CB-policy-bound release instead of being
        blocked by drift against a document nothing is serving yet."""
        with self.harness() as harness:
            path = harness.catalog / "autotune-candidates.json"
            candidate = json.loads(path.read_text())
            candidate["rows"]["qwen3-8b"]["min_ram_gb"] += 1
            path.write_bytes(catalog_release.canonical_bytes(candidate))
            harness.bump("published-2026-09-26-drift-v1", "2026-09-26T00:00:00Z")
            harness.cut()
            row = harness.ledger()["releases"]["published-2026-09-26-drift-v1"]
            self.assertEqual(set(row["feeds"]), catalog_release.CB_POLICY_BOUND_LEDGER_FEEDS)
            # The same drift IS an activation-time prerequisite failure.
            unmet = [
                detail
                for satisfied, detail in catalog_release.artifact_activation_prerequisites(
                    catalog_release.validate_candidate(path.read_bytes()),
                    catalog_release.validate_release_ledger(
                        (harness.catalog / "release-ledger.json").read_bytes()
                    ),
                )
                if not satisfied
            ]
            self.assertTrue(any("min_ram_gb" in detail for detail in unmet), unmet)

    def set_status(self, harness, key: str, status: str) -> None:
        path = harness.catalog / "autotune-candidates.json"
        candidate = json.loads(path.read_text())
        candidate["rows"][key]["runtime_status"] = status
        path.write_bytes(catalog_release.canonical_bytes(candidate))

    def test_intake_decision_is_required_when_a_release_promotes_a_row(self):
        """SPEC-023 §3.7.8: `null` is valid only for a release that adds no
        `listed` row and promotes no row to `recommendable`. Hashing
        `intake-decision.json` "when it happens to exist" is not that rule."""
        with self.harness() as harness:
            self.activate(harness)
            previous = harness.stage(harness.root / "previous")

            # Release N+1 DEMOTES a row to listed: no intake decision is required.
            harness.bump("published-2026-09-26-demote-v1", "2026-09-26T00:00:00Z")
            self.set_status(harness, "qwen3-8b", "listed")
            harness.cut(previous_release_dir=previous)
            self.assertIsNone(
                harness.ledger()["releases"]["published-2026-09-26-demote-v1"]["intake_decision_sha256"]
            )
            demoted = harness.stage(harness.root / "demoted")

            # Release N+2 PROMOTES it back: null now fails the release closed.
            harness.bump("published-2026-09-27-promote-v1", "2026-09-27T00:00:00Z")
            self.set_status(harness, "qwen3-8b", "recommendable")
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.generate(harness.KEY_ID, previous_release_dir=demoted)
            self.assertIn("intake_decision_sha256 is null", str(caught.exception))
            self.assertIn("qwen3-8b", str(caught.exception))

            # A stub manifest is no longer enough: the §16.8 manifest is
            # validated and re-derived (v0.10.4).
            (harness.catalog / "intake-decision.json").write_text('{"decision":"promote qwen3-8b"}\n')
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.generate(harness.KEY_ID, previous_release_dir=demoted)
            self.assertIn("intake-decision: unknown key(s)", str(caught.exception))
            (harness.catalog / "intake-decision.json").write_bytes(
                promotion_manifest_bytes(harness, "qwen3-8b", "published-2026-09-27-promote-v1", "2026-09-27T00:00:00Z")
            )
            harness.cut(previous_release_dir=demoted)
            row = harness.ledger()["releases"]["published-2026-09-27-promote-v1"]
            self.assertEqual(len(row["intake_decision_sha256"]), 64)

    def test_verify_re_derives_the_intake_transition_with_the_previous_release(self):
        """SPEC-023 §3.7.8 through `verify`, not only through `generate`.

        `generate` is the only place the transition rule ran, so a hand-assembled
        artifact-bound release that promotes a row while recording
        `intake_decision_sha256: null` — with no `intake-decision.json` for the
        digest to disagree with — verified clean. The rule needs the previous
        release's candidate admission state, which the ledger carries only the
        DIGEST of, so `verify` takes the same authenticated `--previous-release-dir`
        input `generate` takes, and says so explicitly when it is absent.
        """
        with self.harness() as harness:
            self.activate(harness)
            previous = harness.stage(harness.root / "previous")

            harness.bump("published-2026-09-26-demote-v1", "2026-09-26T00:00:00Z")
            self.set_status(harness, "qwen3-8b", "listed")
            harness.cut(previous_release_dir=previous)
            demoted = harness.stage(harness.root / "demoted")

            promoted_id = "published-2026-09-27-promote-v1"
            harness.bump(promoted_id, "2026-09-27T00:00:00Z")
            self.set_status(harness, "qwen3-8b", "recommendable")
            (harness.catalog / "intake-decision.json").write_bytes(
                promotion_manifest_bytes(harness, "qwen3-8b", promoted_id, "2026-09-27T00:00:00Z")
            )
            harness.cut(previous_release_dir=demoted)
            catalog_release.verify(previous_release_dir=demoted)

            # Hand-assemble the null: drop the intake decision AND the ledger
            # digest together, so every OTHER equality `verify` checks still holds.
            (harness.catalog / "intake-decision.json").unlink()
            ledger_path = harness.catalog / "release-ledger.json"
            ledger = json.loads(ledger_path.read_text())
            ledger["releases"][promoted_id]["intake_decision_sha256"] = None
            ledger_path.write_bytes(json.dumps(ledger, indent=2, sort_keys=True).encode() + b"\n")

            # Without the previous release the verdict is not reconstructible, so
            # `verify` must SAY that rather than pass silently.
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                catalog_release.verify()
            self.assertIn("NOTICE", output.getvalue())
            self.assertIn("intake_decision_sha256", output.getvalue())
            self.assertIn("--previous-release-dir", output.getvalue())

            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.verify(previous_release_dir=demoted)
            self.assertIn("intake_decision_sha256 is null", str(caught.exception))
            self.assertIn("qwen3-8b", str(caught.exception))

    def test_emit_coordinator_rate_card_projects_a_class_only_row_pre_activation(self):
        """The first activation is otherwise circular.

        `rate_class` is authored on the artifact SOURCE and reaches the published
        feed only at the activation cut, while the coordinator fallback row the
        rule-9 parity gate demands has to be in `coordinator.yaml` BEFORE that cut
        succeeds. Reading the classes through the published feed alone therefore
        makes a class-only row unemittable exactly when the operator needs it.
        """
        with self.harness() as harness:
            source_path = harness.catalog / "rate-card-source.json"
            source = json.loads(source_path.read_text())
            explicit = source["rows"].pop("qwen3-8b")
            source_path.write_text(json.dumps(source, indent=2, sort_keys=True) + "\n")
            self.assertNotIn("qwen3-8b", source["rows"])
            self.assertFalse((harness.catalog / "autotune-artifacts.json").exists())

            output_path = harness.root / "rewards-block.yaml"
            catalog_release.cmd_emit_coordinator_rate_card(output_path)
            block = output_path.read_text()
            self.assertIn("    qwen3-8b:\n", block)

            # The emitted block is the one the parity gate accepts, and the class
            # rates it carries are the values that priced the key explicitly.
            candidate_obj = catalog_release.validate_candidate(
                (harness.catalog / "autotune-candidates.json").read_bytes()
            )
            candidate = catalog_release.canonical_bytes(candidate_obj)
            rate_classes = catalog_release.authoring_rate_classes()
            self.assertEqual(rate_classes["qwen3-8b"], "class-8b")
            rate_card = catalog_release.validate_rate_card(
                catalog_release.resolve_rate_card(rate_classes, candidate_obj)
            )
            self.assertEqual(
                {field: rate_card["rows"]["qwen3-8b"][field] for field in explicit},
                explicit,
            )
            catalog_release.check_rate_card_parity(
                rate_card,
                "rewards:\n  global_multiplier: 1.0\n  provider_share: 0.90\n" + block,
            )

    def test_emit_coordinator_rate_card_reads_published_classes_from_the_feed_bytes(self):
        """Post-activation the source and the PUBLISHED feed must agree on
        `rate_class`, and the published side has to come from the committed feed
        bytes: re-deriving it from the source compares the source with itself
        and can never observe the source drifting from what the release binds.
        """
        with self.harness() as harness:
            harness.measure_sizes()
            harness.bump("published-2026-09-26-activation-v1", "2026-09-26T00:00:00Z")
            harness.cut(activate_artifact_feed=True)
            published = catalog_release.published_feed_rate_classes(harness.catalog / "autotune-artifacts.json")
            self.assertEqual(published["qwen3-8b"], "class-8b")
            self.assertEqual(catalog_release.authoring_rate_classes(), published)

            source_path = harness.catalog / "autotune-artifacts-source.json"
            source = json.loads(source_path.read_text())
            source["models"]["qwen3-8b"]["rate_class"] = "class-3b"
            source_path.write_bytes(canonical(source))
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.cmd_emit_coordinator_rate_card(harness.root / "rewards-block.yaml")
            self.assertIn("must agree", str(caught.exception))
            self.assertFalse((harness.root / "rewards-block.yaml").exists())
            with self.assertRaises(catalog_release.CatalogError) as drift:
                catalog_release.verify()
            self.assertIn(f"generated drift: {catalog_release.ARTIFACT_FEED_PATH}", str(drift.exception))

    def test_verify_directory_needs_the_pair_beside_a_five_feed_manifest(self):
        """The acceptance signer's invariant: the provider payload stays at nine
        catalog names, so verifying an artifact-bound RELEASE needs a separate
        directory holding the nine payload files plus the verified pair."""
        with self.harness() as harness:
            self.activate(harness)
            staged = harness.stage(harness.root / "staged")
            nine = harness.root / "nine"
            shutil.copytree(staged, nine)
            (nine / "autotune-artifacts.json").unlink()
            (nine / "autotune-artifacts.json.sig").unlink()
            with self.assertRaises(catalog_release.CatalogError):
                catalog_release.verify_directory(nine)
            catalog_release.verify_directory(staged)

    def test_five_feed_release_passes_the_compatibility_manifest_catalog_component(self):
        """AC-CAT-15 FUNCTIONALLY, not as a relation between two constants.

        A test that only compares `ARTIFACT_BOUND_RELEASE_FEEDS` to
        `RATE_CARD_BOUND_RELEASE_FEEDS | {feed}` stays green if the five-feed
        branch stops reading the artifact body or emits the wrong `files` map. So
        run the real `catalog_component` over a real generated five-feed release.
        """
        with self.harness() as harness:
            release_id = self.activate(harness)
            directory = harness.stage(harness.root / "component")
            component = compatibility_set.catalog_component(directory, directory)

            self.assertEqual(component["release_id"], release_id)
            self.assertEqual(
                sorted(component["files"]), sorted(compatibility_set.CATALOG_FILES)
            )
            self.assertNotIn("autotune-artifacts.json", component["files"])
            for name, digest in component["files"].items():
                with self.subTest(name):
                    self.assertEqual(
                        digest, catalog_release.sha256((directory / name).read_bytes())
                    )

            # The artifact feed is not in the `files` map, but it IS validated:
            # release.json binds five feeds, so the body has to be there and match.
            feed = (directory / "autotune-artifacts.json").read_bytes()
            (directory / "autotune-artifacts.json").unlink()
            with self.assertRaises(compatibility_set.ManifestError) as caught:
                compatibility_set.catalog_component(directory, directory)
            self.assertIn("autotune-artifacts.json", str(caught.exception))

            corrupted = feed[:10] + bytes([feed[10] ^ 0x20]) + feed[11:]
            self.assertEqual(len(corrupted), len(feed))
            (directory / "autotune-artifacts.json").write_bytes(corrupted)
            with self.assertRaises(compatibility_set.ManifestError) as caught:
                compatibility_set.catalog_component(directory, directory)
            self.assertIn("digest does not match", str(caught.exception))

    def test_a_pre_activation_static_artifact_leftover_fails_verify(self):
        """Artifact-feed presence must AGREE across the catalog directory,
        dist/static, `release.json`, and the ledger. A body or sidecar left under
        dist/static by an abandoned activation attempt is bound by nothing, yet
        `resign-autotune-static.sh` would sign it and the release would ship a feed
        no manifest, ledger row, or signer accounts for."""
        for leftover in ("autotune-artifacts.json", "autotune-artifacts.json.sig"):
            with self.subTest(leftover=leftover):
                with self.harness() as harness:
                    harness.bump("published-2026-09-26-leftover-v1", "2026-09-26T00:00:00Z")
                    harness.cut()
                    self.assertFalse((harness.catalog / "autotune-artifacts.json").exists())
                    (harness.static / leftover).write_bytes(b"{}")
                    with self.assertRaises(catalog_release.CatalogError) as caught:
                        catalog_release.verify()
                    self.assertIn("publishes no artifact feed", str(caught.exception))
                    self.assertIn(leftover, str(caught.exception))

    def test_the_signer_refuses_a_pre_activation_static_artifact_leftover(self):
        """`resign-autotune-static.sh` signs whatever artifact body is present
        under dist/static, so the same presence-agreement rule has to hold there:
        the shell guard runs after `generate` and before any signing."""
        script = (ROOT / "scripts" / "resign-autotune-static.sh").read_text()
        guard = script.split('catalog-release.py" "${GENERATE_ARGS[@]}"', 1)[1].split("sign_one", 1)[0]
        self.assertIn('if [ ! -f "$CATALOG_DIR/autotune-artifacts.json" ]; then', guard)
        self.assertIn('-e "$STATIC_DIR/autotune-artifacts.json"', guard)
        self.assertIn('-e "$STATIC_DIR/autotune-artifacts.json.sig"', guard)
        self.assertIn("fatal", guard)


class ReleaseOrderingTest(unittest.TestCase):
    """`generated_at` is RFC3339 with any explicit offset, so "the latest release"
    is a CHRONOLOGICAL question. Lexical string order answers it wrongly, and both
    helpers feed decisions that must not be wrong: which release the §3.7.4
    rebinding check authenticates against, and which release's admission tiers the
    §3.7.8 intake-decision rule compares to."""

    def row(self, release_id: str, generated_at: str, artifact_bound: bool) -> dict:
        names = (
            catalog_release.ARTIFACT_BOUND_LEDGER_FEEDS
            if artifact_bound
            else catalog_release.RATE_CARD_BOUND_LEDGER_FEEDS
        )
        record = {
            "generated_at": generated_at,
            "policy_version": CANDIDATE_OBJ["policy_version"],
            "feeds": {
                name: {"bytes": 10, "sha256": "a" * 64, "signer_key_id": "k", "version": release_id}
                for name in names
            },
        }
        if artifact_bound:
            record["artifact_bindings"] = []
            record["intake_decision_sha256"] = None
        return record

    # 2026-09-19T23:00:00-02:00 is 2026-09-20T01:00:00Z: LATER than
    # 2026-09-20T00:00:00Z, but lexically smaller.
    EARLIER = ("published-a-v1", "2026-09-20T00:00:00Z")
    LATER = ("published-b-v1", "2026-09-19T23:00:00-02:00")

    def test_latest_artifact_bound_release_is_chronological_not_lexical(self):
        releases = {
            self.EARLIER[0]: self.row(*self.EARLIER, artifact_bound=True),
            self.LATER[0]: self.row(*self.LATER, artifact_bound=True),
        }
        self.assertEqual(
            catalog_release.latest_artifact_bound_release(releases)[0], self.LATER[0]
        )

    def test_latest_release_is_chronological_not_lexical(self):
        releases = {
            self.EARLIER[0]: self.row(*self.EARLIER, artifact_bound=False),
            self.LATER[0]: self.row(*self.LATER, artifact_bound=False),
        }
        self.assertEqual(catalog_release.latest_release(releases)[0], self.LATER[0])

    def test_fractional_seconds_do_not_reorder_the_same_instant(self):
        """`...:00Z` and `...:00.000Z` are the same instant spelled two ways;
        lexically the fractional form sorts LATER. The tie-break must be the
        release ID, not the spelling."""
        releases = {
            "published-zz-v1": self.row("published-zz-v1", "2026-09-20T00:00:00Z", artifact_bound=False),
            "published-aa-v1": self.row("published-aa-v1", "2026-09-20T00:00:00.000Z", artifact_bound=False),
        }
        self.assertEqual(catalog_release.latest_release(releases)[0], "published-zz-v1")

    def test_an_offset_release_id_is_only_the_tie_breaker(self):
        releases = {
            "published-zz-v1": self.row("published-zz-v1", "2026-09-20T00:00:00Z", artifact_bound=False),
            "published-aa-v1": self.row("published-aa-v1", "2026-09-21T00:00:00+02:00", artifact_bound=False),
        }
        self.assertEqual(catalog_release.latest_release(releases)[0], "published-aa-v1")


class RenewalFlowTest(unittest.TestCase):
    """The scheduled freshness renewal, driven through the real code path.

    `scripts/renew-autotune-static-feed.sh` runs monthly against a production
    signing key: the signed feed carries a 30-day client freshness horizon, so a
    renewal that cannot complete strands every provider that restarts after the
    horizon. Its restamp is `catalog-release.py restamp`, and these tests run that
    restamp → generate → sign → generate → verify sequence in both the
    CB-policy-bound five-feed state and the artifact-bound six-feed state.
    """

    NOW = "2026-10-05T09:15:00Z"

    @classmethod
    def setUpClass(cls):
        cls.openssl = catalog_release.openssl_executable()

    @contextlib.contextmanager
    def harness(self):
        with tempfile.TemporaryDirectory() as raw:
            with HermeticRelease(pathlib.Path(raw) / "repo", self.openssl) as harness:
                yield harness

    def assert_atomic_release(self, harness, release_id: str, generated_at: str) -> dict:
        candidate = json.loads((harness.catalog / "autotune-candidates.json").read_text())
        demand = json.loads((harness.catalog / "demand-rank.json").read_text())
        rate_card = json.loads((harness.catalog / "rate-card.json").read_text())
        source = json.loads((harness.catalog / "rate-card-source.json").read_text())
        self.assertEqual(candidate["version"], release_id)
        self.assertEqual(demand["version"], release_id)
        for name, obj in (
            ("candidate", candidate), ("demand", demand),
            ("rate-card", rate_card), ("rate-card-source", source),
        ):
            self.assertEqual(obj["generated_at"], generated_at, name)
        return harness.ledger()["releases"][release_id]

    def test_pre_activation_renewal_restamps_generates_and_verifies(self):
        release_id = "published-2026-10-05-inband-provenance-v1"
        with self.harness() as harness:
            catalog_release.restamp(release_id, self.NOW)
            harness.cut()
            row = self.assert_atomic_release(harness, release_id, self.NOW)
            self.assertEqual(set(row["feeds"]), catalog_release.CB_POLICY_BOUND_LEDGER_FEEDS)

    def test_post_activation_renewal_restamps_generates_and_verifies(self):
        with self.harness() as harness:
            harness.measure_sizes()
            harness.bump("published-2026-09-26-activation-v1", "2026-09-26T00:00:00Z")
            harness.cut(activate_artifact_feed=True)
            previous = harness.stage(harness.root / "previous")

            release_id = "published-2026-10-05-inband-provenance-v1"
            catalog_release.restamp(release_id, self.NOW)
            harness.cut(previous_release_dir=previous)
            row = self.assert_atomic_release(harness, release_id, self.NOW)
            self.assertEqual(set(row["feeds"]), catalog_release.ARTIFACT_BOUND_LEDGER_FEEDS)
            feed = json.loads((harness.catalog / "autotune-artifacts.json").read_text())
            self.assertEqual(feed["release_id"], release_id)
            self.assertEqual(feed["generated_at"], self.NOW)

    def test_continuity_check_covers_the_artifact_feed_by_presence_and_content(self):
        """The freshness-only deploy guard in `renew-autotune-static-feed.sh`. A
        restamp changes only release-derived fields; a change confined to the
        artifact feed's `models` — or the feed appearing or disappearing — is a
        catalog release and must not ride the scheduled renewal."""
        restamped = "published-2026-10-05-inband-provenance-v1"
        with self.harness() as harness:
            harness.measure_sizes()
            harness.bump("published-2026-09-26-activation-v1", "2026-09-26T00:00:00Z")
            harness.cut(activate_artifact_feed=True)
            live = harness.stage(harness.root / "live")
            incoming = harness.stage(harness.root / "incoming")
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), [])

            def rewrite(name: str, **fields) -> dict:
                path = incoming / name
                obj = json.loads(path.read_text())
                obj.update(fields)
                path.write_bytes(catalog_release.canonical_bytes(obj))
                return obj

            rewrite("autotune-candidates.json", version=restamped, generated_at=self.NOW)
            rewrite("demand-rank.json", version=restamped, generated_at=self.NOW)
            rewrite("rate-card.json", generated_at=self.NOW)
            feed = rewrite(
                "autotune-artifacts.json", version=restamped, release_id=restamped,
                generated_at=self.NOW, candidate_catalog_sha256="0" * 64,
            )
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), [])
            catalog_release.cmd_continuity_check(incoming, live)

            feed["models"]["qwen3-8b"]["rate_class"] = "class-3b"
            (incoming / "autotune-artifacts.json").write_bytes(catalog_release.canonical_bytes(feed))
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), ["autotune-artifacts.json"])
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.cmd_continuity_check(incoming, live)
            self.assertIn("autotune-artifacts.json", str(caught.exception))
            self.assertIn("freshness-only", str(caught.exception))

            (incoming / "autotune-artifacts.json").unlink()
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), ["autotune-artifacts.json"])
            (live / "autotune-artifacts.json").unlink()
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), [])
            (live / "autotune-artifacts.json").write_bytes(catalog_release.canonical_bytes(feed))
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), ["autotune-artifacts.json"])

            (live / "autotune-artifacts.json").unlink()
            rewrite("autotune-candidates.json", policy_version="autotune-policy-v999")
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), ["autotune-candidates.json"])

    def test_continuity_check_covers_tier2_content_and_the_keyring_bytes(self):
        """#1688 B1: the renewal copies tier2-catalog.json and trusted-keys.json
        from main, so a Tier-2 model change or any keyring byte change is a
        content release and must not ride the unattended freshness renewal. A
        Tier-2 re-sign that moves only its signing envelope stays freshness."""
        with self.harness() as harness:
            harness.measure_sizes()
            live = harness.stage(harness.root / "live")
            incoming = harness.stage(harness.root / "incoming")
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), [])
            tier2_path = incoming / "tier2-catalog.json"
            original_tier2 = tier2_path.read_bytes()
            tier2 = json.loads(original_tier2)
            self.assertTrue(tier2["models"], "fixture must carry Tier-2 models")

            resigned = dict(tier2)
            resigned.update(
                issued_at="2099-01-01T00:00:00Z", expires_at="2099-02-01T00:00:00Z",
                signature="c2lnbmF0dXJl", catalog_id="tier2-resigned", version="tier2-resigned",
            )
            tier2_path.write_text(json.dumps(resigned))
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), [])
            catalog_release.cmd_continuity_check(incoming, live)

            changed = json.loads(original_tier2)
            first = changed["models"][0]
            first["sha256"] = ("1" if first["sha256"][0] != "1" else "2") + first["sha256"][1:]
            tier2_path.write_text(json.dumps(changed))
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), ["tier2-catalog.json"])
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.cmd_continuity_check(incoming, live)
            self.assertIn("tier2-catalog.json", str(caught.exception))
            self.assertIn(
                "content release — use the catalog-content lane, not freshness renewal", str(caught.exception)
            )
            tier2_path.write_bytes(original_tier2)

            keys_path = incoming / "trusted-keys.json"
            # Same JSON content, different bytes: the keyring is byte-compared.
            keys_path.write_text(json.dumps(json.loads(keys_path.read_text()), sort_keys=True))
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), ["trusted-keys.json"])
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.cmd_continuity_check(incoming, live)
            self.assertIn("trusted-keys.json", str(caught.exception))
            self.assertIn("catalog-content lane", str(caught.exception))

    def test_continuity_ignores_cb_tuple_sha256_but_flags_an_entry_change(self):
        """A CB entry's `tuple_sha256` hashes the release stamps, so every
        re-stamp changes it; it is release-derived and must not read as drift.
        Any other entry field moving is content drift."""
        with self.harness() as harness:
            harness.measure_sizes()
            live = harness.stage(harness.root / "live")
            incoming = harness.stage(harness.root / "incoming")
            name = catalog_release.CB_POLICY_FEED_NAME
            entry = {"model_key": "qwen3-8b", "max_batch": 4, "tuple_sha256": "a" * 64}
            for directory in (live, incoming):
                obj = json.loads((directory / name).read_text())
                obj["entries"] = [dict(entry)]
                (directory / name).write_bytes(catalog_release.canonical_bytes(obj))
            obj = json.loads((incoming / name).read_text())
            obj.update(release_id="restamped-v2", generated_at=self.NOW, expires_at="2027-01-01T00:00:00Z",
                       candidate_catalog_sha256="0" * 64)
            obj["entries"][0]["tuple_sha256"] = "b" * 64
            (incoming / name).write_bytes(catalog_release.canonical_bytes(obj))
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), [])

            obj["entries"][0]["max_batch"] = 8
            (incoming / name).write_bytes(catalog_release.canonical_bytes(obj))
            self.assertEqual(catalog_release.feed_continuity_drift(incoming, live), [name])

    def test_pricing_only_check_accepts_only_credit_rate_moves_of_existing_rows(self):
        """`pricing-only-check` lets the catalog-content lane skip the canary:
        it passes only when the credit rates of existing rate-card rows are the
        sole content drift vs live."""
        name = catalog_release.RATE_CARD_FEED_NAME
        with self.harness() as harness:
            harness.measure_sizes()
            live = harness.stage(harness.root / "live")
            incoming = harness.stage(harness.root / "incoming")
            original = (incoming / name).read_bytes()

            def card(mutate) -> None:
                obj = json.loads(original)
                obj.update(version="restamped-v2", generated_at=self.NOW)
                mutate(obj)
                (incoming / name).write_bytes(catalog_release.canonical_bytes(obj))

            def refused(fragment: str) -> None:
                with self.assertRaises(catalog_release.CatalogError) as caught:
                    catalog_release.cmd_pricing_only_check(incoming, live)
                self.assertIn(fragment, str(caught.exception))

            # No content drift at all is not a pricing release.
            refused("none")

            def reprice(obj):
                row = obj["rows"]["default"]
                row["prompt_rate_per_mtok"] += 1
                row["prompt_cache_hit_rate_per_mtok"] += 1
                row["completion_rate_per_mtok"] += 1

            card(reprice)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                catalog_release.cmd_pricing_only_check(incoming, live)
            self.assertIn("1 existing rate-card row(s)", out.getvalue())

            def add_row(obj):
                reprice(obj)
                obj["rows"]["brand-new-model"] = dict(obj["rows"]["default"])

            card(add_row)
            refused("row set changed")

            def drop_row(obj):
                reprice(obj)
                obj["rows"].pop(next(k for k in obj["rows"] if k != "default"))

            card(drop_row)
            refused("row set changed")

            def share(obj):
                reprice(obj)
                obj["rows"]["default"]["provider_share_bps"] -= 1

            card(share)
            refused("provider_share_bps")

            def multiplier(obj):
                obj["rows"]["default"]["global_multiplier_ppm"] += 1

            card(multiplier)
            refused("global_multiplier_ppm")

            def usd(obj):
                reprice(obj)
                obj["usd_per_million_credits"] = 2.0

            card(usd)
            refused("usd_per_million_credits")

            # A rate move plus drift in any other feed is a full content release.
            card(reprice)
            demand = json.loads((incoming / "demand-rank.json").read_text())
            demand["policy_version"] = "autotune-policy-v999"
            (incoming / "demand-rank.json").write_bytes(catalog_release.canonical_bytes(demand))
            refused("demand-rank.json")

    def test_restamping_the_generated_rate_card_instead_of_its_source_aborts(self):
        """The regression this replaced. `rate-card.json` is MATERIALISED from
        `rate-card-source.json`, so re-dating the generated file is reverted by the
        very next `generate` and the atomic-release check then aborts the renewal
        on a rate card whose date no longer matches the candidate catalog."""
        release_id = "published-2026-10-05-inband-provenance-v1"
        with self.harness() as harness:
            for name in ("autotune-candidates.json", "demand-rank.json"):
                path = harness.catalog / name
                obj = json.loads(path.read_text())
                obj["version"] = release_id
                obj["generated_at"] = self.NOW
                path.write_bytes(catalog_release.canonical_bytes(obj))
            rate_card_path = harness.catalog / "rate-card.json"
            rate_card = json.loads(rate_card_path.read_text())
            rate_card["generated_at"] = self.NOW
            rate_card_path.write_bytes(catalog_release.canonical_bytes(rate_card))
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.generate(harness.KEY_ID)
            self.assertIn("rate-card generated_at", str(caught.exception))

    def test_restamp_falls_back_to_the_published_rate_card_without_a_source(self):
        """A checkout that predates the §3.3.1 authoring source has no
        `rate-card-source.json`; there `rate-card.json` IS the source of truth."""
        release_id = "published-2026-10-05-inband-provenance-v1"
        with self.harness() as harness:
            (harness.catalog / "rate-card-source.json").unlink()
            catalog_release.restamp(release_id, self.NOW)
            harness.cut()
            rate_card = json.loads((harness.catalog / "rate-card.json").read_text())
            self.assertEqual(rate_card["generated_at"], self.NOW)

    def test_restamp_rejects_a_malformed_timestamp(self):
        with self.harness() as harness:
            with self.assertRaises(catalog_release.CatalogError):
                catalog_release.restamp("published-2026-10-05-v1", "2026-10-05 09:15:00")
            with self.assertRaises(catalog_release.CatalogError):
                catalog_release.restamp("published-2026-10-05-v1", "2026-10-05T09:15:00")

    def test_the_renewal_script_delegates_the_restamp_to_the_generator(self):
        """The shell script must not hand-edit the release inputs: which files are
        SOURCES and which are GENERATED is the generator's knowledge, and a
        duplicate in shell is exactly how the two drifted apart."""
        script = (ROOT / "scripts" / "renew-autotune-static-feed.sh").read_text()
        self.assertIn("catalog-release.py restamp", script)
        restamp_block = script.split("catalog-release.py restamp", 1)[1].split("\n\n", 1)[0]
        self.assertIn("--release-id", restamp_block)
        self.assertIn("--generated-at", restamp_block)
        before_generate = script.split("catalog-release.py \"${GENERATE_ARGS[@]}\"", 1)[0]
        self.assertNotIn('rc = cat_dir / "rate-card.json"', before_generate)


class PreviousReleaseDirectoryTest(unittest.TestCase):
    """SPEC-023 §3.7.4: the previous release is an AUTHENTICATED named input."""

    @classmethod
    def setUpClass(cls):
        cls.openssl = catalog_release.openssl_executable()

    @contextlib.contextmanager
    def activated(self):
        with tempfile.TemporaryDirectory() as raw:
            with HermeticRelease(pathlib.Path(raw) / "repo", self.openssl) as harness:
                harness.measure_sizes()
                harness.bump("published-2026-09-26-activation-v1", "2026-09-26T00:00:00Z")
                harness.cut(activate_artifact_feed=True)
                previous = harness.stage(harness.root / "previous")
                ledger = catalog_release.validate_release_ledger(
                    (harness.catalog / "release-ledger.json").read_bytes()
                )
                yield harness, previous, ledger["releases"]

    def test_a_conforming_previous_release_loads(self):
        with self.activated() as (harness, previous, releases):
            loaded = catalog_release.load_previous_release(previous, releases)
            self.assertEqual(loaded["release_id"], "published-2026-09-26-activation-v1")

    def test_tampered_feed_bytes_fail_the_release_json_binding(self):
        """Changing the staged feed and re-signing it with the trusted key is not
        enough: `release.json` still binds the original digest and length."""
        with self.activated() as (harness, previous, releases):
            feed = json.loads((previous / "autotune-artifacts.json").read_text())
            del feed["models"]["qwen3-8b"]
            body = canonical(feed)
            (previous / "autotune-artifacts.json").write_bytes(body)
            harness.sign_into(previous, "autotune-artifacts.json", body)
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.load_previous_release(previous, releases)
            self.assertIn("does not match its release.json binding", str(caught.exception))

    def test_ledger_bindings_must_equal_the_signed_feed_exactly(self):
        """Missing pair, extra pair, or a differing identity: the previous
        release's ledger row and its signed feed must agree element for element,
        or the rebinding check is comparing against unproven history."""
        release_id = "published-2026-09-26-activation-v1"
        extra = {
            "artifact_id": "mlx-4bit-extra",
            "hash": "5" * 64,
            "hash_algorithm": catalog_release.SNAPSHOT_MANIFEST_ALG,
            "model_key": "zzz-not-published",
        }
        mutations = {
            "missing pair": lambda rows: rows.pop(),
            "extra pair": lambda rows: rows.append(extra),
            "changed identity": lambda rows: rows[0].update({"hash": "4" * 64}),
        }
        with self.activated() as (harness, previous, releases):
            for name, mutate in mutations.items():
                with self.subTest(name):
                    mutated = copy.deepcopy(releases)
                    mutate(mutated[release_id]["artifact_bindings"])
                    with self.assertRaises(catalog_release.CatalogError) as caught:
                        catalog_release.load_previous_release(previous, mutated)
                    self.assertIn(
                        "do not equal the release-ledger artifact_bindings", str(caught.exception)
                    )

    def test_the_wrong_release_fails_closed(self):
        with self.activated() as (harness, previous, releases):
            manifest = json.loads((previous / "release.json").read_text())
            manifest["release_id"] = "published-2026-01-01-someone-elses-v1"
            (previous / "release.json").write_bytes(
                json.dumps(manifest, indent=2, sort_keys=True).encode() + b"\n"
            )
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.load_previous_release(previous, releases)
            self.assertIn("the ledger's latest artifact-bound release is", str(caught.exception))

    def test_two_valid_concurrently_trusted_signers_fail_closed(self):
        """AC-CAT-1 / §3.7.2 across the PREVIOUS release.

        Every other check in `load_previous_release` is per-feed: digest, length,
        sidecar-vs-binding signer, and Ed25519 verification under the trusted
        keyring. A previous release whose artifact feed is signed by a second
        concurrently trusted key — with `release.json` and the ledger row both
        honestly recording that second key — satisfies all of them, and would
        otherwise become the rebinding authority for every later release. The
        equality is over the AUTHENTICATED signers, so re-signing with a real
        second trusted key is the condition that has to fail, not a doctored
        sidecar `key_id`.
        """
        with self.activated() as (harness, previous, releases):
            body = (previous / "autotune-artifacts.json").read_bytes()
            harness.sign_into(previous, "autotune-artifacts.json", body, key_id=harness.ALT_KEY_ID)
            manifest = json.loads((previous / "release.json").read_text())
            manifest["feeds"]["autotune-artifacts.json"]["signer_key_id"] = harness.ALT_KEY_ID
            (previous / "release.json").write_bytes(
                json.dumps(manifest, indent=2, sort_keys=True).encode() + b"\n"
            )
            rotated = copy.deepcopy(releases)
            release_id = "published-2026-09-26-activation-v1"
            rotated[release_id]["feeds"]["autotune-artifacts.json"]["signer_key_id"] = harness.ALT_KEY_ID
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.load_previous_release(previous, rotated)
            self.assertIn("must equal the candidate-catalog signer", str(caught.exception))

    def test_the_wrong_signer_fails_closed(self):
        with self.activated() as (harness, previous, releases):
            sidecar = json.loads((previous / "autotune-artifacts.json.sig").read_text())
            sidecar["key_id"] = "some-other-key-v9"
            (previous / "autotune-artifacts.json.sig").write_text(json.dumps(sidecar))
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.load_previous_release(previous, releases)
            self.assertIn("not the", str(caught.exception))

    def test_an_invalid_signature_fails_closed(self):
        with self.activated() as (harness, previous, releases):
            sidecar = json.loads((previous / "autotune-artifacts.json.sig").read_text())
            raw = bytearray(base64.b64decode(sidecar["signature"]))
            raw[0] ^= 0xFF
            sidecar["signature"] = base64.b64encode(bytes(raw)).decode("ascii")
            (previous / "autotune-artifacts.json.sig").write_text(json.dumps(sidecar))
            with self.assertRaises(catalog_release.CatalogError) as caught:
                catalog_release.load_previous_release(previous, releases)
            self.assertIn("signature", str(caught.exception).lower())


if __name__ == "__main__":
    unittest.main()


class IntakeDecisionManifestTest(unittest.TestCase):
    """SPEC-023 §16.8 / AC-CAT-21 (v0.10.4): the closed intake-decision
    manifest, re-derived from the privately retained sources."""

    AS_OF = "2026-10-01T00:00:00Z"
    KEY = "qwen3-8b"

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.audit_dir = pathlib.Path(self.tmp.name) / "intake-audit"
        self.release_dir = self.audit_dir / CANDIDATE_OBJ["version"]
        self.release_dir.mkdir(parents=True)
        self.demand_obj = catalog_release.validate_demand(DEMAND_BYTES)
        self.artifact_obj = feed_from(artifact_source())
        self.thresholds = {
            "INTAKE_DEMAND_RANK_MAX": 100,
            "INTAKE_OFFER_FLOOR": 3,
            "INTAKE_BUYER_REQUEST_FLOOR": 250,
            "INTAKE_UNKNOWN_KEY_BUCKETS": 64,
            "INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET": 64,
            "INTAKE_UNKNOWN_KEY_DISTINCT_CAP": 10000,
            "INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT": 10,
            "INTAKE_K_ANONYMITY_MIN": 3,
            "INTAKE_FLEET_FIT_MIN_PCT": 25,
            "INTAKE_COLDSTART_SLOTS": 1,
            "tier_target": "<= 16 GB",
        }
        self.stats_bytes = self.write("stats-intake.json", self.stats_source())
        self.offers_bytes = self.write("model-admission-intake.json", self.offers_source())

    def write(self, name: str, obj: dict, mode: int = 0o600) -> bytes:
        data = json.dumps(obj, sort_keys=True).encode()
        path = self.release_dir / name
        path.write_bytes(data)
        path.chmod(mode)
        return data

    def stats_source(self, buckets: list | None = None, window_end: str = "2026-09-30T00:00:00Z") -> dict:
        window = {
            "window_id": "3f1c0a9b7d2e4c6f8a1b3d5e7f9a0c2d",
            "window_start": "2026-08-31T00:00:00Z",
            "window_end": window_end,
            "parameters": {
                "key_buckets": 64, "principals_per_bucket": 64, "distinct_key_cap": 10000,
                "buyer_request_floor": 250, "principal_cap_pct": 10, "principal_cap_requests": 25,
                "k_anonymity_min": 3, "window_max_days": 30,
            },
            "eligibility_policy_id": "9a2e6c1d4b8f0a3e5c7d9b1f3a5c7e90",
            "buckets": [{"model_key": self.KEY, "lower_bound": 300, "count": 300, "error": 0}] if buckets is None else buckets,
            "suppressed_bucket_count": 7,
            "other_suppressed": {"request_count": 57, "request_count_saturated": False, "distinct_key_count": 41, "distinct_key_count_saturated": False},
        }
        classes = []
        counts = {16: 4, 32: 5}
        for floor in (8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 512):
            if floor in counts:
                classes.append({"ram_gb_floor": floor, "provider_count": counts[floor], "suppressed": False})
            else:
                classes.append({"ram_gb_floor": floor, "provider_count": None, "suppressed": True})
        return {
            "schema_version": "macprovider.stats-intake.v1",
            "generated_at": "2026-09-30T12:00:00Z",
            "stale_after": "2026-09-30T12:15:00Z",
            "unmatched_models": {"contract": "SPEC-023-16.2a", "windows": [window]},
            "fleet_ram": {
                "window_start": "2026-08-31T12:00:00Z", "window_end": "2026-09-30T12:00:00Z",
                "k_anonymity_min": 3, "provider_total": 12, "provider_suppressed": 3, "classes": classes,
            },
            "methodology": {
                "version": "SPEC-017-v0.2.1",
                "unmatched_models": "SPEC-023 §16.2(a) Space-Saving summary over complete 30-day epochs only",
                "fleet_ram": "verified, trusted hardware profiles bucketed by unified memory class floor",
                "redaction": "aggregated counts only",
            },
        }

    def offers_source(self, rows: list | None = None) -> dict:
        return {
            "schema": "model_admission_intake_offer_counts.v1",
            "nonce": "5e8d1c2b3a4f60718293a4b5c6d7e8f9",
            "generated_at": "2026-09-30T12:00:00Z",
            "window_start": "2026-08-31T12:00:00Z",
            "window_end": "2026-09-30T12:00:00Z",
            "k_anonymity_min": 3,
            "rows": [{"catalog_model_key": self.KEY, "distinct_provider_offer_count": 4, "suppressed": False}] if rows is None else rows,
        }

    def admit_entry(self) -> dict:
        rank = self.demand_obj["rows"][self.KEY]["rank"]
        return {
            "model_key": self.KEY,
            "action": "admit_listed",
            "observation_window_start": "2026-08-31T00:00:00Z",
            "observation_window_end": "2026-09-30T12:00:00Z",
            "as_of": self.AS_OF,
            "signals": {
                "openrouter_demand_rank": rank,
                "demand_rank_absent_reason": None if rank is not None else "unranked",
                "demand_rank_source_sha256": catalog_release.sha256(DEMAND_BYTES),
                "distinct_provider_offer_count": 4,
                "distinct_provider_offer_suppressed": False,
                "distinct_provider_offer_absent_reason": None,
                "distinct_provider_offer_source_sha256": catalog_release.sha256(self.offers_bytes),
                "distinct_provider_offer_window_start": "2026-08-31T12:00:00Z",
                "distinct_provider_offer_window_end": "2026-09-30T12:00:00Z",
                "unmatched_model_request_count": 300,
                "unmatched_model_request_suppressed": False,
                "unmatched_model_request_absent_reason": None,
                "unmatched_model_request_source_sha256": catalog_release.sha256(self.stats_bytes),
                "unmatched_model_request_window_id": "3f1c0a9b7d2e4c6f8a1b3d5e7f9a0c2d",
                "unmatched_model_request_window_start": "2026-08-31T00:00:00Z",
                "unmatched_model_request_window_end": "2026-09-30T00:00:00Z",
                "fleet_fit_fraction_ppm": 750000,
                "fleet_fit_absent_reason": None,
                "fleet_fit_source_sha256": catalog_release.sha256(self.stats_bytes),
                "fleet_fit_window_start": "2026-08-31T12:00:00Z",
                "fleet_fit_window_end": "2026-09-30T12:00:00Z",
            },
            "admission_clause": "provider_offer",
            "fit_clause": "fleet_fit",
            "coldstart_slot_used": False,
            "listed_since": None,
            "promotion": None,
            "operator_decision": "admitted",
            "operator_role": "catalog-operator",
        }

    def promote_entry(self) -> dict:
        row = CANDIDATE_OBJ["rows"][self.KEY]
        return {
            "model_key": self.KEY,
            "action": "promote_recommendable",
            "observation_window_start": None,
            "observation_window_end": None,
            "as_of": self.AS_OF,
            "signals": None,
            "admission_clause": None,
            "fit_clause": None,
            "coldstart_slot_used": False,
            "listed_since": "2026-08-15T00:00:00Z",
            "promotion": {
                "rate_class": "class-8b",
                "rate_row_resolved": True,
                "rate_card_source_sha256": catalog_release.sha256(RATE_CARD_SOURCE_BYTES),
                "demand_rank_recommendable": True,
                "demand_rank_source_sha256": catalog_release.sha256(DEMAND_BYTES),
                "bench_provenance_source": row["bench_gate"]["provenance"]["source"],
                "operator_admission_reference": "release-notes#qwen3-8b",
            },
            "operator_decision": "promoted",
            "operator_role": "catalog-operator",
        }

    def manifest(self, decisions: list) -> dict:
        return {
            "schema_version": "macprovider.intake-decision.v1",
            "release_id": CANDIDATE_OBJ["version"],
            "generated_at": self.AS_OF,
            "thresholds": dict(self.thresholds),
            "decisions": decisions,
        }

    def validate(self, manifest: dict, previous_tiers=None, audit_dir="default", previous_statuses=None,
                 candidate_obj=None) -> dict:
        return catalog_release.validate_intake_decision(
            json.dumps(manifest).encode(),
            release_id=CANDIDATE_OBJ["version"],
            candidate_obj=CANDIDATE_OBJ if candidate_obj is None else candidate_obj,
            artifact_obj=self.artifact_obj,
            demand_obj=self.demand_obj,
            demand_bytes=DEMAND_BYTES,
            previous_tiers=previous_tiers,
            audit_dir=self.audit_dir if audit_dir == "default" else audit_dir,
            previous_statuses=previous_statuses,
        )

    def rejects(self, manifest: dict, fragment: str, **kwargs) -> None:
        with self.assertRaises(catalog_release.CatalogError) as caught:
            self.validate(manifest, **kwargs)
        self.assertIn(fragment, str(caught.exception))

    def clear_sources(self) -> None:
        """A promotion-only release retains no coordinator source; a retained
        file the manifest does not cite fails closed (rule 9)."""
        for name in ("stats-intake.json", "model-admission-intake.json"):
            path = self.release_dir / name
            if path.exists():
                path.unlink()

    # SPEC-023 §16.9 (SPEC-023-R026): macprovider.intake-decision.v2.
    def pool_pair(self) -> tuple[str, str]:
        artifact = self.artifact_obj["models"][self.KEY]["artifacts"]["mlx-4bit"]
        return artifact["hash_algorithm"], artifact["hash"]

    def pool_proven_source(self, **row_overrides) -> dict:
        algorithm, artifact_hash = self.pool_pair()
        row = {
            "artifact_hash_algorithm": algorithm, "artifact_hash": artifact_hash,
            "paid_request_count": 120, "distinct_provider_count": 4, "suppressed": False,
            "license_id": "Apache-2.0", "probe_evidence_digest": "e" * 64, "probe_evaluated_at": "2026-09-29T00:00:00Z",
        }
        row.update(row_overrides)
        return {
            "schema": "model_admission_pool_proven.v1",
            "nonce": "0123456789abcdef0123456789abcdef",
            "generated_at": "2026-09-30T12:00:00Z",
            "window_start": "2026-08-31T12:00:00Z",
            "window_end": "2026-09-30T12:00:00Z",
            "k_anonymity_min": 3,
            "rows": [row],
        }

    def write_pool_proven(self, **row_overrides) -> bytes:
        return self.write("model-admission-pool-proven.json", self.pool_proven_source(**row_overrides))

    def pool_proven_value(self, data: bytes) -> dict:
        frame = json.loads(data)
        value = dict(frame["rows"][0])
        value.update(window_start=frame["window_start"], window_end=frame["window_end"], source_sha256=catalog_release.sha256(data))
        return value

    def manifest_v2(self, decisions: list) -> dict:
        m = self.manifest(decisions)
        m["schema_version"] = "macprovider.intake-decision.v2"
        m["thresholds"]["intake_pool_paid_request_floor"] = 100
        for d in m["decisions"]:
            d.setdefault("pool_proven_evidence", None)
        return m

    def pool_entry(self, data: bytes) -> dict:
        entry = self.admit_entry()
        entry["admission_clause"] = "pool_proven"
        entry["pool_proven_evidence"] = self.pool_proven_value(data)
        return entry

    def test_v2_pool_proven_admission_is_re_derived(self):
        # A v2 decision without the pool clause carries a null value.
        self.validate(self.manifest_v2([self.admit_entry()]))
        data = self.write_pool_proven()
        self.validate(self.manifest_v2([self.pool_entry(data)]))
        self.rejects(self.manifest_v2([self.admit_entry()]), "not cited by the manifest")
        entry = self.admit_entry()
        entry["pool_proven_evidence"] = self.pool_proven_value(data)
        self.rejects(self.manifest_v2([entry]), "non-null exactly when admission_clause is pool_proven")
        entry = self.pool_entry(data)
        entry["pool_proven_evidence"] = None
        self.rejects(self.manifest_v2([entry]), "non-null exactly when admission_clause is pool_proven")
        promote = self.promote_entry()
        promote["pool_proven_evidence"] = self.pool_proven_value(data)
        (self.release_dir / "stats-intake.json").unlink()
        (self.release_dir / "model-admission-intake.json").unlink()
        self.rejects(self.manifest_v2([promote]), "pool_proven_evidence must be null for promote_recommendable")

    def test_v1_cannot_select_pool_proven_and_v2_is_closed(self):
        data = self.write_pool_proven()
        m = self.manifest([self.pool_entry(data)])
        self.rejects(m, "unknown key(s) ['pool_proven_evidence']")
        entry = self.pool_entry(data)
        del entry["pool_proven_evidence"]
        self.rejects(self.manifest([entry]), "admission_clause must be one of")
        m = self.manifest_v2([self.pool_entry(data)])
        del m["thresholds"]["intake_pool_paid_request_floor"]
        self.rejects(m, "missing key(s) ['intake_pool_paid_request_floor']")
        m = self.manifest_v2([self.pool_entry(data)])
        m["decisions"][0]["pool_proven_evidence"]["extra"] = 1
        self.rejects(m, "unknown key(s) ['extra']")

    def test_pool_proven_value_must_match_the_retained_frame(self):
        data = self.write_pool_proven()
        for field, value, fragment in (
            ("paid_request_count", 121, "disagrees with the retained source on ['paid_request_count']"),
            ("source_sha256", "d" * 64, "names no retained model-admission-pool-proven.json"),
            ("window_start", "2026-08-31T00:00:00Z", "disagrees with the retained source on ['window_start']"),
            ("artifact_hash", "f" * 64, "is not a verified artifact"),
            ("suppressed", 0, "disagrees with the retained source on ['suppressed']"),
            ("paid_request_count", 120.0, "disagrees with the retained source on ['paid_request_count']"),
        ):
            with self.subTest(field=field):
                entry = self.pool_entry(data)
                entry["pool_proven_evidence"][field] = value
                self.rejects(self.manifest_v2([entry]), fragment)

    def test_pool_proven_floors_licence_probe_and_suppression(self):
        for overrides, fragment in (
            ({"paid_request_count": 99}, "below intake_pool_paid_request_floor"),
            ({"distinct_provider_count": None, "paid_request_count": None, "suppressed": True}, "a suppressed pool-proven value satisfies no floor"),
            ({"probe_evidence_digest": None, "probe_evaluated_at": None}, "no current passing known-answer record"),
            ({"license_id": None}, "no agreed licence"),
        ):
            with self.subTest(overrides=overrides):
                data = self.write_pool_proven(**overrides)
                self.rejects(self.manifest_v2([self.pool_entry(data)]), fragment)
        data = self.write_pool_proven()
        m = self.manifest_v2([self.pool_entry(data)])
        m["thresholds"]["INTAKE_OFFER_FLOOR"] = 5
        self.rejects(m, "below INTAKE_OFFER_FLOOR")

    def test_pool_proven_frame_age_and_schema(self):
        data = self.write_pool_proven()
        m = self.manifest_v2([self.pool_entry(data)])
        m["generated_at"] = "2026-10-01T12:00:01Z"
        m["decisions"][0]["as_of"] = "2026-10-01T12:00:01Z"
        self.rejects(m, "more than 24 hours before the release")
        data = self.write_pool_proven()
        m = self.manifest_v2([self.pool_entry(data)])
        m["generated_at"] = "2026-09-30T11:59:59Z"
        self.rejects(m, "was generated after the intake decision")
        source = self.pool_proven_source()
        source["rows"][0]["probe_evaluated_at"] = "2026-08-01T00:00:00Z"
        data = self.write("model-admission-pool-proven.json", source)
        self.rejects(self.manifest_v2([self.pool_entry(data)]), "must lie in the trailing 30 days")
        source = self.pool_proven_source()
        source["schema"] = "model_admission_intake_offer_counts.v1"
        data = self.write("model-admission-pool-proven.json", source)
        self.rejects(self.manifest_v2([self.pool_entry(data)]), "schema must be model_admission_pool_proven.v1")
        data = self.write("model-admission-pool-proven.json", self.pool_proven_source(), mode=0o644)
        self.rejects(self.manifest_v2([self.pool_entry(data)]), "must be mode 0600")

    def test_intake_pool_proven_value_command_derives_the_value(self):
        data = self.write_pool_proven()
        with patch.object(catalog_release, "ARTIFACT_SOURCE_PATH", pathlib.Path(self.tmp.name) / "artifact-source.json"):
            (pathlib.Path(self.tmp.name) / "artifact-source.json").write_text(json.dumps(self.artifact_obj))
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                catalog_release.cmd_intake_pool_proven_value(CANDIDATE_OBJ["version"], self.KEY, self.audit_dir, None)
            self.assertEqual(json.loads(out.getvalue()), self.pool_proven_value(data))
            with self.assertRaises(catalog_release.CatalogError):
                catalog_release.cmd_intake_pool_proven_value(CANDIDATE_OBJ["version"], self.KEY, self.audit_dir, "f" * 64)

    def test_a_reconstructible_admission_and_promotion_are_accepted(self):
        self.validate(self.manifest([self.admit_entry()]))
        self.rejects(self.manifest([self.promote_entry()]), "not cited by the manifest")
        self.clear_sources()
        self.validate(self.manifest([self.promote_entry()]))

    def test_closed_schema_at_every_level(self):
        m = self.manifest([self.admit_entry()])
        m["extra"] = 1
        self.rejects(m, "unknown key(s) ['extra']")
        m = self.manifest([self.admit_entry()])
        m["thresholds"]["INTAKE_NEW_KNOB"] = 1
        self.rejects(m, "thresholds: unknown key(s)")
        m = self.manifest([self.admit_entry()])
        del m["thresholds"]["tier_target"]
        self.rejects(m, "missing key(s) ['tier_target']")
        m = self.manifest([self.admit_entry()])
        m["decisions"][0]["signals"]["novel"] = 1
        self.rejects(m, "signals: unknown key(s) ['novel']")
        m = self.manifest([self.admit_entry()])
        m["decisions"][0]["signals"]["fleet_fit_fraction_ppm"] = "750000"
        self.rejects(m, "fleet_fit_fraction_ppm: must be an integer")

    def test_fixed_k_floor_and_window_parameters(self):
        m = self.manifest([self.admit_entry()])
        m["thresholds"]["INTAKE_K_ANONYMITY_MIN"] = 5
        self.rejects(m, "INTAKE_K_ANONYMITY_MIN must be 3")
        m = self.manifest([self.admit_entry()])
        m["thresholds"]["INTAKE_UNKNOWN_KEY_BUCKETS"] = 32
        self.rejects(m, "differs from the selected window's parameters.key_buckets")
        m = self.manifest([self.admit_entry()])
        m["thresholds"]["INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT"] = 5
        self.rejects(m, "parameters.principal_cap_pct")

    def test_source_digests_and_the_audit_store(self):
        m = self.manifest([self.admit_entry()])
        m["decisions"][0]["signals"]["distinct_provider_offer_source_sha256"] = "d" * 64
        self.rejects(m, "does not equal the retained model-admission-intake.json digest")
        m = self.manifest([self.admit_entry()])
        m["decisions"][0]["signals"]["unmatched_model_request_source_sha256"] = "d" * 64
        self.rejects(m, "name one response and must be equal")
        m["decisions"][0]["signals"]["fleet_fit_source_sha256"] = "d" * 64
        self.rejects(m, "does not equal the retained stats-intake.json digest")
        self.rejects(self.manifest([self.admit_entry()]), "no intake audit store was given", audit_dir=None)
        (self.release_dir / "stray.json").write_bytes(b"{}")
        self.rejects(self.manifest([self.admit_entry()]), "not cited by the manifest: ['stray.json']")
        (self.release_dir / "stray.json").unlink()
        (self.release_dir / "stats-intake.json").unlink()
        self.rejects(self.manifest([self.admit_entry()]), "is missing from the intake audit store")

    def test_values_are_re_derived_from_the_retained_sources(self):
        m = self.manifest([self.admit_entry()])
        m["decisions"][0]["signals"]["distinct_provider_offer_count"] = 5
        self.rejects(m, "distinct_provider_offer_count does not match the retained source (4)")
        m = self.manifest([self.admit_entry()])
        m["decisions"][0]["signals"]["unmatched_model_request_count"] = 301
        self.rejects(m, "must equal the selected window's lower_bound")
        m = self.manifest([self.admit_entry()])
        m["decisions"][0]["signals"]["fleet_fit_fraction_ppm"] = 700000
        self.rejects(m, "fleet_fit_fraction_ppm must equal the value evaluated from the retained fleet_ram (750000)")
        m = self.manifest([self.admit_entry()])
        m["decisions"][0]["signals"]["unmatched_model_request_window_id"] = "0" * 32
        self.rejects(m, "must name the selected window")
        m = self.manifest([self.admit_entry()])
        m["decisions"][0]["signals"]["openrouter_demand_rank"] = 1
        m["decisions"][0]["signals"]["demand_rank_absent_reason"] = None
        self.rejects(m, "must equal demand-rank.json rows")

    def test_suppression_is_never_key_attributable_in_the_public_manifest(self):
        self.offers_bytes = self.write("model-admission-intake.json", self.offers_source(
            [{"catalog_model_key": self.KEY, "distinct_provider_offer_count": None, "suppressed": True}]))
        entry = self.admit_entry()
        entry["signals"]["distinct_provider_offer_source_sha256"] = catalog_release.sha256(self.offers_bytes)
        entry["signals"]["distinct_provider_offer_count"] = None
        entry["signals"]["distinct_provider_offer_suppressed"] = True
        entry["signals"]["distinct_provider_offer_absent_reason"] = "suppressed"
        entry["admission_clause"] = "buyer_request"
        self.rejects(self.manifest([entry]), "distinct_provider_offer_suppressed is always false")
        entry["signals"]["distinct_provider_offer_suppressed"] = False
        entry["signals"]["distinct_provider_offer_absent_reason"] = "no_observations"
        self.validate(self.manifest([entry]))
        entry["admission_clause"] = "provider_offer"
        self.rejects(self.manifest([entry]), "provider_offer clause is not satisfied")
        entry["admission_clause"] = "buyer_request"
        entry["signals"]["unmatched_model_request_suppressed"] = True
        self.rejects(self.manifest([entry]), "unmatched_model_request_suppressed is always false")

    def test_absent_signals_carry_a_reason_and_only_then(self):
        entry = self.admit_entry()
        entry["signals"]["fleet_fit_fraction_ppm"] = None
        self.rejects(self.manifest([entry]), "fleet_fit_absent_reason must be non-null exactly when fleet_fit_fraction_ppm is null")
        entry = self.admit_entry()
        entry["signals"]["fleet_fit_absent_reason"] = "no_observations"
        self.rejects(self.manifest([entry]), "fleet_fit_absent_reason must be non-null exactly when")

    def test_unavailable_sources_need_no_retained_file(self):
        # The demand_rank clause needs a ranked key. The production feed holds
        # qwen3-8b at rank null (held: not listed on OpenRouter), so this
        # fixture ranks it.
        self.demand_obj = copy.deepcopy(self.demand_obj)
        self.demand_obj["rows"][self.KEY]["rank"] = 18
        rank = self.demand_obj["rows"][self.KEY]["rank"]
        self.assertIsNotNone(rank)
        self.assertLessEqual(rank, 100)
        entry = self.admit_entry()
        s = entry["signals"]
        for prefix in ("distinct_provider_offer", "unmatched_model_request", "fleet_fit"):
            s[prefix + "_source_sha256"] = None
            s[prefix + "_window_start"] = None
            s[prefix + "_window_end"] = None
        s["distinct_provider_offer_count"] = None
        s["distinct_provider_offer_absent_reason"] = "source_unavailable"
        s["unmatched_model_request_count"] = None
        s["unmatched_model_request_absent_reason"] = "source_unavailable"
        s["unmatched_model_request_window_id"] = None
        s["fleet_fit_fraction_ppm"] = None
        s["fleet_fit_absent_reason"] = "source_unavailable"
        entry["admission_clause"] = "demand_rank"
        entry["fit_clause"] = "tier_target"
        entry["observation_window_start"] = None
        entry["observation_window_end"] = None
        for name in ("stats-intake.json", "model-admission-intake.json"):
            (self.release_dir / name).unlink()
        self.validate(self.manifest([entry]))
        entry["observation_window_start"] = "2026-08-31T00:00:00Z"
        self.rejects(self.manifest([entry]), "observation_window_* must be null when no windowed signal participates")

    def test_incomplete_window_and_staleness(self):
        # as_of far past every window: no complete window qualifies for the
        # buyer signal, so the entry must record incomplete_window.
        entry = self.admit_entry()
        entry["as_of"] = "2026-12-01T00:00:00Z"
        self.rejects(self.manifest([entry]), "no complete window qualifies within 31 days of as_of")
        # A stale offer window (source read long before as_of) is refused.
        self.offers_bytes = self.write("model-admission-intake.json", {**self.offers_source(), "generated_at": "2026-08-01T00:00:00Z", "window_start": "2026-07-02T00:00:00Z", "window_end": "2026-08-01T00:00:00Z"})
        entry = self.admit_entry()
        entry["signals"]["distinct_provider_offer_source_sha256"] = catalog_release.sha256(self.offers_bytes)
        entry["signals"]["distinct_provider_offer_window_start"] = "2026-07-02T00:00:00Z"
        entry["signals"]["distinct_provider_offer_window_end"] = "2026-08-01T00:00:00Z"
        entry["observation_window_start"] = "2026-07-02T00:00:00Z"
        self.rejects(self.manifest([entry]), "ends more than 31 days before as_of")
        self.offers_bytes = self.write("model-admission-intake.json", self.offers_source())
        # A source whose only window is not complete is rejected at parse.
        self.stats_bytes = self.write("stats-intake.json", self.stats_source(window_end="2026-09-05T00:00:00Z"))
        entry = self.admit_entry()
        entry["signals"]["unmatched_model_request_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        entry["signals"]["fleet_fit_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        self.rejects(self.manifest([entry]), "a served window is exactly 30 days")
        # No bucket for the key in the selected window → no_observations.
        self.stats_bytes = self.write("stats-intake.json", self.stats_source(buckets=[]))
        entry = self.admit_entry()
        entry["signals"]["unmatched_model_request_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        entry["signals"]["fleet_fit_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        self.rejects(self.manifest([entry]), "must equal the selected window's lower_bound for 'qwen3-8b' (None)")
        entry["signals"]["unmatched_model_request_count"] = None
        entry["signals"]["unmatched_model_request_absent_reason"] = "no_observations"
        self.validate(self.manifest([entry]))

    def test_envelope_clauses_and_coldstart(self):
        entry = self.admit_entry()
        entry["observation_window_end"] = "2026-09-30T00:00:00Z"
        self.rejects(self.manifest([entry]), "must be the envelope of the non-null signal windows")
        entry = self.admit_entry()
        entry["fit_clause"] = "tier_target"
        self.thresholds["tier_target"] = "<= 8 GB"
        self.rejects(self.manifest([entry]), "tier_target clause is not satisfied")
        self.thresholds["tier_target"] = "<= 16 GB"
        entry = self.admit_entry()
        entry["admission_clause"] = "coldstart_slot"
        entry["coldstart_slot_used"] = True
        self.thresholds["INTAKE_COLDSTART_SLOTS"] = 0
        self.rejects(self.manifest([entry]), "exceed INTAKE_COLDSTART_SLOTS")

    def test_promotion_requires_a_passing_buyer_ux_conformance_record(self):
        """#2107: no record, or a failed advertised capability, refuses the promotion."""
        missing = pathlib.Path(_BUYER_UX_TMP.name) / "absent.json"
        failing = pathlib.Path(_BUYER_UX_TMP.name) / "failing.json"
        write_buyer_ux_records(failing, [self.KEY], failing=("stream_tool_deltas",))
        # Re-audit r1: a passing record taken against another served model.
        foreign = pathlib.Path(_BUYER_UX_TMP.name) / "foreign.json"
        write_buyer_ux_records(foreign, [self.KEY], model="mlx-community/Qwen3-8B-8bit")
        manifest = self.manifest([self.promote_entry()])
        previous = catalog_release.candidate_admission_tiers(CANDIDATE_OBJ)
        previous[self.KEY] = 1  # listed before → promoted now
        self.clear_sources()
        for path, fragment in ((missing, "no record for"), (failing, "advertises tools but its checks failed"),
                               (foreign, "not the served model")):
            with patch.object(catalog_release, "BUYER_UX_CONFORMANCE_PATH", path):
                self.rejects(manifest, fragment, previous_tiers=previous)

    def test_promotion_with_conformance_owed(self):
        """SPEC-023 §16.11 rule 4: a first promotion (no record yet) marked
        conformance_owed goes ahead when the record file carries the key's
        owed entry for the served model; an existing failing record still
        blocks, and the marker takes only `true`."""
        served = CANDIDATE_OBJ["rows"][self.KEY]["model_id"]
        RELEASE_ID = self.manifest([self.promote_entry()])["release_id"]
        owed_only = pathlib.Path(_BUYER_UX_TMP.name) / "owed-only.json"
        owed_only.write_text(json.dumps({"schema_version": buyer_ux.SCHEMA, "records": {},
                                         "owed": {self.KEY: {"model": served, "release_id": RELEASE_ID}}}))
        failing_owed = pathlib.Path(_BUYER_UX_TMP.name) / "failing-owed.json"
        write_buyer_ux_records(failing_owed, [self.KEY], failing=("stream_tool_deltas",))
        doc = json.loads(failing_owed.read_text())
        doc["owed"] = {self.KEY: {"model": served, "release_id": RELEASE_ID}}
        failing_owed.write_text(json.dumps(doc))
        wrong_model = pathlib.Path(_BUYER_UX_TMP.name) / "owed-wrong-model.json"
        wrong_model.write_text(json.dumps({"schema_version": buyer_ux.SCHEMA, "records": {},
                                           "owed": {self.KEY: {"model": "mlx-community/Qwen3-8B-8bit", "release_id": RELEASE_ID}}}))
        other_release = pathlib.Path(_BUYER_UX_TMP.name) / "owed-other-release.json"
        other_release.write_text(json.dumps({"schema_version": buyer_ux.SCHEMA, "records": {},
                                             "owed": {self.KEY: {"model": served, "release_id": "published-other-v1"}}}))
        no_owed = pathlib.Path(_BUYER_UX_TMP.name) / "owed-absent.json"
        no_owed.write_text(json.dumps({"schema_version": buyer_ux.SCHEMA, "records": {}}))
        previous = catalog_release.candidate_admission_tiers(CANDIDATE_OBJ)
        previous[self.KEY] = 1
        self.clear_sources()
        entry = self.promote_entry()
        entry["promotion"]["conformance_owed"] = True
        owed_manifest = self.manifest([entry])
        with patch.object(catalog_release, "BUYER_UX_CONFORMANCE_PATH", owed_only):
            self.validate(owed_manifest, previous_tiers=previous)
            # Without the marker the missing record still refuses.
            self.rejects(self.manifest([self.promote_entry()]), "no record for", previous_tiers=previous)
        for path, fragment in ((failing_owed, "advertises tools but its checks failed"),
                               (wrong_model, "not the served model"),
                               (no_owed, "has no owed entry"),
                               (other_release, "not the promoting release")):
            with patch.object(catalog_release, "BUYER_UX_CONFORMANCE_PATH", path):
                self.rejects(owed_manifest, fragment, previous_tiers=previous)
        for value in (False, "true", 1, None):
            entry = self.promote_entry()
            entry["promotion"]["conformance_owed"] = value
            with patch.object(catalog_release, "BUYER_UX_CONFORMANCE_PATH", owed_only):
                self.rejects(self.manifest([entry]), "conformance_owed must be true when present", previous_tiers=previous)

    def test_promotion_rules(self):
        self.clear_sources()
        entry = self.promote_entry()
        entry["admission_clause"] = "demand_rank"
        self.rejects(self.manifest([entry]), "admission_clause must be null for promote_recommendable")
        entry = self.promote_entry()
        entry["promotion"] = None
        self.rejects(self.manifest([entry]), "promotion: must be an object")
        # SPEC-023 v0.22.25: the listed-dwell knob is removed. A promotion
        # with no listed_days_elapsed is accepted at any dwell; the removed
        # field and the removed threshold both fail the closed schema.
        entry = self.promote_entry()
        entry["listed_since"] = "2026-09-30T00:00:00Z"
        self.validate(self.manifest([entry]))
        entry = self.promote_entry()
        entry["promotion"]["listed_days_elapsed"] = 45
        self.rejects(self.manifest([entry]), "promotion: unknown key(s) ['listed_days_elapsed']")
        manifest = self.manifest([self.promote_entry()])
        manifest["thresholds"]["INTAKE_MIN_LISTED_DAYS"] = 30
        self.rejects(manifest, "thresholds: unknown key(s) ['INTAKE_MIN_LISTED_DAYS']")
        entry = self.promote_entry()
        entry["listed_since"] = "2026-10-02T00:00:00Z"
        self.rejects(self.manifest([entry]), "listed_since must not be after as_of")
        entry = self.promote_entry()
        entry["listed_since"] = None
        self.rejects(self.manifest([entry]), "listed_since")
        entry = self.promote_entry()
        entry["promotion"]["bench_provenance_source"] = "omlx_seeded"
        self.rejects(self.manifest([entry]), "bench_provenance_source must equal the row's provenance and not be omlx_seeded")
        entry = self.promote_entry()
        entry["observation_window_start"] = "2026-08-31T00:00:00Z"
        self.rejects(self.manifest([entry]), "observation_window_* must be null for promote_recommendable")

    def test_one_entry_per_transition(self):
        previous = catalog_release.candidate_admission_tiers(CANDIDATE_OBJ)
        previous[self.KEY] = 1  # listed before → promoted now
        self.clear_sources()
        self.validate(self.manifest([self.promote_entry()]), previous_tiers=previous)
        self.rejects(self.manifest([]), "no entry for admitted/promoted key(s) ['qwen3-8b']", previous_tiers=previous)
        self.rejects(self.manifest([self.admit_entry()]), "action must be promote_recommendable", previous_tiers=previous)
        del previous[self.KEY]  # absent → recommendable takes admit_recommendable
        self.rejects(self.manifest([self.promote_entry()]), "action must be admit_recommendable", previous_tiers=previous)
        other = catalog_release.candidate_admission_tiers(CANDIDATE_OBJ)
        self.rejects(self.manifest([self.admit_entry()]), "is not admitted or promoted by this release", previous_tiers=other)

    def one_release_entry(self) -> dict:
        """SPEC-023 §16.3 [v0.22.61]: list and promote a new key in one release."""
        entry = self.admit_entry()
        entry["action"] = "admit_recommendable"
        entry["promotion"] = self.promote_entry()["promotion"]
        entry["operator_decision"] = "promoted"
        return entry

    def test_one_release_intake_lists_and_promotes_a_new_key(self):
        previous = catalog_release.candidate_admission_tiers(CANDIDATE_OBJ)
        del previous[self.KEY]  # truly absent from the previous release
        # (a) full admission + promotion data verifies, with and without previous tiers.
        self.validate(self.manifest([self.one_release_entry()]), previous_tiers=previous)
        self.validate(self.manifest([self.one_release_entry()]))
        # A listed-only or promotion-only entry is not enough for absent → recommendable.
        self.rejects(self.manifest([self.admit_entry()]), "action must be admit_recommendable", previous_tiers=previous)
        # (b) the admission half is required and validated.
        entry = self.one_release_entry()
        entry["signals"] = None
        self.rejects(self.manifest([entry]), "signals: must be an object", previous_tiers=previous)
        entry = self.one_release_entry()
        entry["admission_clause"] = None
        self.rejects(self.manifest([entry]), "admission_clause must be one of", previous_tiers=previous)
        entry = self.one_release_entry()
        entry["signals"]["distinct_provider_offer_count"] = 2
        self.rejects(self.manifest([entry]), "distinct_provider_offer_count does not match the retained source", previous_tiers=previous)
        entry = self.one_release_entry()
        entry["listed_since"] = "2026-08-15T00:00:00Z"
        self.rejects(self.manifest([entry]), "listed_since must be null for admit_recommendable", previous_tiers=previous)
        # (c) the promotion half is required and validated.
        entry = self.one_release_entry()
        entry["promotion"] = None
        self.rejects(self.manifest([entry]), "promotion: must be an object", previous_tiers=previous)
        entry = self.one_release_entry()
        del entry["promotion"]["rate_row_resolved"]
        self.rejects(self.manifest([entry]), "missing key(s) ['rate_row_resolved']", previous_tiers=previous)
        entry = self.one_release_entry()
        entry["promotion"]["bench_provenance_source"] = "omlx_seeded"
        self.rejects(self.manifest([entry]), "not be omlx_seeded", previous_tiers=previous)
        entry = self.one_release_entry()
        entry["operator_decision"] = "admitted"
        self.rejects(self.manifest([entry]), "operator_decision must be 'promoted' for admit_recommendable", previous_tiers=previous)
        # (d) 1 → 2 still takes promote_recommendable, not the one-release action.
        previous[self.KEY] = 1
        self.rejects(self.manifest([self.one_release_entry()]), "action must be promote_recommendable", previous_tiers=previous)
        self.clear_sources()
        self.validate(self.manifest([self.promote_entry()]), previous_tiers=previous)

    def test_one_release_intake_needs_an_absent_or_candidate_previous_row(self):
        """SPEC-023 §16.3 [v0.22.61]: `blocked` and `candidate` share tier 0;
        only `candidate` (or absence) may go straight to recommendable."""
        previous = catalog_release.candidate_admission_tiers(CANDIDATE_OBJ)
        previous[self.KEY] = 0
        statuses = {key: row["runtime_status"] for key, row in CANDIDATE_OBJ["rows"].items()}
        statuses[self.KEY] = "candidate"
        self.validate(self.manifest([self.one_release_entry()]), previous_tiers=previous, previous_statuses=statuses)
        statuses[self.KEY] = "blocked"
        self.rejects(self.manifest([self.one_release_entry()]), "'qwen3-8b' was blocked in the previous release",
                     previous_tiers=previous, previous_statuses=statuses)
        # A present tier-0 row whose status is unknown fails closed.
        self.rejects(self.manifest([self.one_release_entry()]), "was of unknown status in the previous release",
                     previous_tiers=previous)
        # blocked → listed via admit_listed is unchanged.
        listed = copy.deepcopy(CANDIDATE_OBJ)
        listed["rows"][self.KEY]["runtime_status"] = "listed"
        self.validate(self.manifest([self.admit_entry()]), previous_tiers=previous, previous_statuses=statuses,
                      candidate_obj=listed)

    def test_one_release_intake_counts_coldstart_and_checks_pool_evidence(self):
        entry = self.one_release_entry()
        entry["coldstart_slot_used"] = True
        entry["admission_clause"] = "coldstart_slot"
        self.validate(self.manifest([entry]))
        self.thresholds["INTAKE_COLDSTART_SLOTS"] = 0
        self.rejects(self.manifest([entry]), "exceed INTAKE_COLDSTART_SLOTS")
        self.thresholds["INTAKE_COLDSTART_SLOTS"] = 1
        data = self.write_pool_proven()
        entry = self.one_release_entry()
        entry["admission_clause"] = "pool_proven"
        entry["pool_proven_evidence"] = self.pool_proven_value(data)
        self.validate(self.manifest_v2([entry]))
        entry["pool_proven_evidence"]["paid_request_count"] = 121
        self.rejects(self.manifest_v2([entry]), "disagrees with the retained source on ['paid_request_count']")
        entry = self.one_release_entry()
        entry["pool_proven_evidence"] = self.pool_proven_value(data)
        self.rejects(self.manifest_v2([entry]), "non-null exactly when admission_clause is pool_proven")

    def test_one_release_intake_without_previous_tiers_checks_the_current_tier(self):
        listed = copy.deepcopy(CANDIDATE_OBJ)
        listed["rows"][self.KEY]["runtime_status"] = "listed"
        self.rejects(self.manifest([self.one_release_entry()]), "is not at the tier its action implies", candidate_obj=listed)

    def test_demotion_needs_no_intake_entry(self):
        """(e) Demotion rules are unchanged: 2 → 1 and 2 → 0 need no entry, and
        an entry for a demoted key fails closed."""
        self.clear_sources()
        current = catalog_release.candidate_admission_tiers(CANDIDATE_OBJ)
        self.assertEqual(current[self.KEY], 2)
        previous = dict(current)
        previous["retired-model"] = 2  # recommendable before, absent now
        self.validate(self.manifest([]), previous_tiers=previous)
        self.rejects(self.manifest([self.promote_entry()]), "is not admitted or promoted by this release", previous_tiers=previous)

    def test_source_hardening_rules(self):
        # More than three windows is not a SPEC-017 response.
        src = self.stats_source()
        extra = [dict(src["unmatched_models"]["windows"][0], window_id=f"{i:032x}", window_start=f"2026-0{i}-01T00:00:00Z", window_end=f"2026-0{i}-31T00:00:00Z") for i in (5, 6, 7)]
        src["unmatched_models"]["windows"] += extra
        self.stats_bytes = self.write("stats-intake.json", src)
        entry = self.admit_entry()
        entry["signals"]["unmatched_model_request_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        entry["signals"]["fleet_fit_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        self.rejects(self.manifest([entry]), "more than 3 windows")
        # A non-UTC or sub-second timestamp form is not one byte string per instant.
        for bad in ("2026-09-30T12:00:00+00:00", "2026-09-30T12:00:00.000Z", "2026-09-30 12:00:00Z"):
            src = self.stats_source()
            src["generated_at"] = bad
            self.stats_bytes = self.write("stats-intake.json", src)
            entry = self.admit_entry()
            entry["signals"]["unmatched_model_request_source_sha256"] = catalog_release.sha256(self.stats_bytes)
            entry["signals"]["fleet_fit_source_sha256"] = catalog_release.sha256(self.stats_bytes)
            self.rejects(self.manifest([entry]), "RFC3339 UTC timestamp with second precision")
        # The per-principal cap never exceeds a tenth of the floor.
        src = self.stats_source()
        src["unmatched_models"]["windows"][0]["parameters"]["principal_cap_pct"] = 11
        src["unmatched_models"]["windows"][0]["parameters"]["principal_cap_requests"] = 27
        self.stats_bytes = self.write("stats-intake.json", src)
        entry = self.admit_entry()
        entry["signals"]["unmatched_model_request_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        entry["signals"]["fleet_fit_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        self.rejects(self.manifest([entry]), "principal_cap_pct in [1, 10]")
        m = self.manifest([self.admit_entry()])
        m["thresholds"]["INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT"] = 11
        self.rejects(m, "INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT must be in [1, 10]")
        # The methodology object is closed.
        src = self.stats_source()
        src["methodology"]["extra"] = "x"
        self.stats_bytes = self.write("stats-intake.json", src)
        entry = self.admit_entry()
        entry["signals"]["unmatched_model_request_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        entry["signals"]["fleet_fit_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        self.rejects(self.manifest([entry]), "methodology: unknown key(s)")
        # The fleet histogram's counts must reconcile with provider_total.
        src = self.stats_source()
        src["fleet_ram"]["provider_suppressed"] = 2
        self.stats_bytes = self.write("stats-intake.json", src)
        entry = self.admit_entry()
        entry["signals"]["unmatched_model_request_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        entry["signals"]["fleet_fit_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        self.rejects(self.manifest([entry]), "provider_total must equal the emitted counts plus provider_suppressed")
        # The amendment has landed (SPEC-017 header >= 0.2.1): the
        # not-landed reason is no longer a valid absence.
        self.assertTrue(catalog_release.spec017_intake_amendment_landed())
        entry = self.admit_entry()
        s = entry["signals"]
        s["unmatched_model_request_count"] = None
        s["unmatched_model_request_absent_reason"] = "spec017_amendment_not_landed"
        s["unmatched_model_request_source_sha256"] = None
        s["unmatched_model_request_window_id"] = None
        s["unmatched_model_request_window_start"] = None
        s["unmatched_model_request_window_end"] = None
        self.rejects(self.manifest([entry]), "spec017_amendment_not_landed is not a valid reason")
        # A retained source readable by others is not an operator-private store.
        self.stats_bytes = self.write("stats-intake.json", self.stats_source(), mode=0o644)
        self.rejects(self.manifest([self.admit_entry()]), "must be mode 0600")
        self.stats_bytes = self.write("stats-intake.json", self.stats_source())

    def test_duplicate_keys_in_retained_sources_and_manifest_are_rejected(self):
        # Exact retained bytes are parsed strictly: a duplicate object key is
        # not last-value-wins, it is a rejected source.
        raw = json.dumps(self.stats_source(), sort_keys=True)
        dup = raw.replace('"schema_version": "macprovider.stats-intake.v1"', '"schema_version": "x", "schema_version": "macprovider.stats-intake.v1"', 1).encode()
        path = self.release_dir / "stats-intake.json"
        path.write_bytes(dup)
        path.chmod(0o600)
        self.stats_bytes = dup
        entry = self.admit_entry()
        entry["signals"]["unmatched_model_request_source_sha256"] = catalog_release.sha256(dup)
        entry["signals"]["fleet_fit_source_sha256"] = catalog_release.sha256(dup)
        self.rejects(self.manifest([entry]), "duplicate object key 'schema_version'")
        self.stats_bytes = self.write("stats-intake.json", self.stats_source())
        with self.assertRaises(catalog_release.CatalogError) as ctx:
            catalog_release.validate_intake_decision(
                b'{"schema_version": "a", "schema_version": "b"}', release_id="r", candidate_obj={"rows": {}},
                artifact_obj=None, demand_obj={"rows": {}}, demand_bytes=b"", previous_tiers=None, audit_dir=None)
        self.assertIn("duplicate object key", str(ctx.exception))

    def test_bucket_ordering_is_part_of_the_wire_contract(self):
        src = self.stats_source(buckets=[
            {"model_key": "b-key", "lower_bound": 300, "count": 300, "error": 0},
            {"model_key": "a-key", "lower_bound": 300, "count": 300, "error": 0},
        ])
        self.stats_bytes = self.write("stats-intake.json", src)
        entry = self.admit_entry()
        entry["signals"]["unmatched_model_request_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        entry["signals"]["fleet_fit_source_sha256"] = catalog_release.sha256(self.stats_bytes)
        entry["signals"]["unmatched_model_request_count"] = None
        entry["signals"]["unmatched_model_request_absent_reason"] = "no_observations"
        self.rejects(self.manifest([entry]), "ordered by lower_bound descending")
        self.stats_bytes = self.write("stats-intake.json", self.stats_source())

    def test_fleet_fit_ppm_is_floored_to_the_grid(self):
        # 9 of 12 fit exactly (750 000); 7 of 12 (583 333) floors to 550 000.
        src = self.stats_source()
        fleet = src["fleet_ram"]
        self.assertEqual(catalog_release.fleet_fit_fraction_ppm(fleet, 12), 750000)
        classes = {c["ram_gb_floor"]: c for c in fleet["classes"]}
        classes[16]["provider_count"] = 3
        classes[32]["provider_count"] = 4
        fleet["provider_total"] = 12
        fleet["provider_suppressed"] = 5
        self.assertEqual(catalog_release.fleet_fit_fraction_ppm(fleet, 12), 550000)
        self.assertEqual(catalog_release.fleet_fit_fraction_ppm(fleet, 28), 300000)
        self.assertIsNone(catalog_release.fleet_fit_fraction_ppm({**fleet, "provider_total": 0}, 12))
