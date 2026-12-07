#!/usr/bin/env python3
"""Generate and verify the immutable SPEC-023 catalog release bundle."""

from __future__ import annotations

import argparse
import base64
import contextlib
import copy
import datetime as _dt
import hashlib
import importlib.util
import json
import math
import os
import pathlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import types
import unicodedata
from datetime import datetime, timedelta, timezone


ROOT = pathlib.Path(__file__).resolve().parents[1]
OPENROUTER_PRICING_ENGINE_PATH = ROOT / "scripts" / "openrouter_pricing_engine.py"


def load_openrouter_pricing_engine():
    source = OPENROUTER_PRICING_ENGINE_PATH.read_bytes()
    module = types.ModuleType("openrouter_pricing_engine")
    module.__file__ = str(OPENROUTER_PRICING_ENGINE_PATH)
    module.__loader__ = None
    module.__package__ = ""
    module.__spec__ = importlib.util.spec_from_loader(
        "openrouter_pricing_engine",
        loader=None,
        origin=str(OPENROUTER_PRICING_ENGINE_PATH),
    )
    sys.modules["openrouter_pricing_engine"] = module
    try:
        exec(compile(source, str(OPENROUTER_PRICING_ENGINE_PATH), "exec"), module.__dict__)
    except Exception:
        sys.modules.pop("openrouter_pricing_engine", None)
        raise
    return module, hashlib.sha256(source).hexdigest()


openrouter_pricing_engine, OPENROUTER_PRICING_ENGINE_SHA256 = load_openrouter_pricing_engine()

_baselines_spec = importlib.util.spec_from_file_location(
    "cb_release_baselines", ROOT / "scripts" / "cb_release_baselines.py"
)
if _baselines_spec is None or _baselines_spec.loader is None:
    raise RuntimeError("continuous-batching baseline module is unavailable")
_cb_baselines = importlib.util.module_from_spec(_baselines_spec)
_baselines_spec.loader.exec_module(_cb_baselines)
CB_POLICY_SCHEMA = _cb_baselines.CB_POLICY_SCHEMA
CB_POLICY_TUPLE_SCHEMA = _cb_baselines.CB_POLICY_TUPLE_SCHEMA
CB_POLICY_TUPLE_DOMAIN = _cb_baselines.CB_POLICY_TUPLE_DOMAIN
CB_POLICY_OPTIONAL_ENTRY_FIELDS = _cb_baselines.CB_POLICY_OPTIONAL_ENTRY_FIELDS
CB_MAX_SERVED_SLOTS_LIMIT = _cb_baselines.CB_MAX_SERVED_SLOTS_LIMIT
valid_max_served_slots = _cb_baselines.valid_max_served_slots
REQUIRED_CB_BASELINES = _cb_baselines.REQUIRED_CB_BASELINES
CB_QUALIFIED_PROVENANCE_SOURCES = _cb_baselines.CB_QUALIFIED_PROVENANCE_SOURCES


CATALOG_DIR = ROOT / "phase3-binary" / "catalog" / "autotune"
STATIC_DIR = ROOT / "phase3-binary" / "dist" / "static"
SWIFT_SOURCE = ROOT / "phase3-binary" / "Sources" / "macprovider-cli" / "AutotuneRecommend.swift"
SWIFT_GENERATED = ROOT / "phase3-binary" / "Sources" / "macprovider-cli" / "AutotuneCatalog.generated.swift"
GO_REJECTED_RELEASES_GENERATED = ROOT / "phase4-coordinator" / "internal" / "autotune" / "rejected_release_ids.generated.go"
KEYS_PATH = CATALOG_DIR / "trusted-keys.json"
MANIFEST_PATH = CATALOG_DIR / "release.json"
# SPEC-023 §3.8 (R028): one detached signature over the exact release.json
# bytes. Per-feed sidecars keep shipping beside it until CLIs that predate the
# manifest have left the fleet.
MANIFEST_SIGNATURE_NAME = "release.json.sig"
MANIFEST_SIGNATURE_PATH = CATALOG_DIR / MANIFEST_SIGNATURE_NAME
LEDGER_PATH = CATALOG_DIR / "release-ledger.json"
TIER2_BINDING_PATH = CATALOG_DIR / "tier2-identity-binding.json"
TIER2_BINDING_SCHEMA = "macprovider.tier2-identity-binding.v1"
TIER2_CATALOG_PATH = CATALOG_DIR / "tier2-catalog.json"
TIER2_CATALOG_FEED_NAME = "tier2-catalog.json"
RATE_CARD_FEED_NAME = "rate-card.json"
ARTIFACT_FEED_NAME = "autotune-artifacts.json"
ARTIFACT_FEED_PATH = CATALOG_DIR / ARTIFACT_FEED_NAME
ARTIFACT_SOURCE_PATH = CATALOG_DIR / "autotune-artifacts-source.json"
ARTIFACT_SOURCE_SCHEMA = "macprovider.autotune-artifacts-source.v1"
ARTIFACT_FEED_SOURCE_VALUE = "operator_curated_autotune_artifact_catalog"
CB_POLICY_FEED_NAME = "continuous-batching-policy.json"
CB_POLICY_FEED_PATH = CATALOG_DIR / CB_POLICY_FEED_NAME
CB_POLICY_SOURCE_PATH = CATALOG_DIR / "continuous-batching-policy-source.json"
CB_POLICY_SOURCE_SCHEMA = "macprovider.continuous-batching-policy-source.v1"
CB_POLICY_TRANSITION_RELEASE_ID = "published-2026-09-25-artifact-hash-correction-v1"
CB_POLICY_TRANSITION_FEED_RECORD = {
    "bytes": 391,
    "sha256": "f5a1cb54c7c3e290d0930477be8ee731bf8b3dff5e2cb336564f0bf1b317fddd",
    "signer_key_id": "streamvc-autotune-static-v4",
    "version": CB_POLICY_TRANSITION_RELEASE_ID,
}
RATE_CARD_SOURCE_PATH = CATALOG_DIR / "rate-card-source.json"
BUYER_UX_CONFORMANCE_PATH = CATALOG_DIR / "buyer-ux-conformance.json"
BUYER_UX_CONFORMANCE_SCRIPT = ROOT / "scripts" / "buyer_ux_conformance.py"


def _load_buyer_ux_module():
    """The SPEC-023 §16.11 conformance module ships beside this verifier
    (catalog-verifier-bundle.txt); without it no copy of the verifier runs."""
    spec = importlib.util.spec_from_file_location("buyer_ux_conformance", BUYER_UX_CONFORMANCE_SCRIPT)
    if spec is None or not BUYER_UX_CONFORMANCE_SCRIPT.exists():
        raise SystemExit(f"catalog-release: {BUYER_UX_CONFORMANCE_SCRIPT} is missing; ship scripts/catalog-verifier-bundle.txt in full")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


BUYER_UX = _load_buyer_ux_module()
RATE_CARD_SOURCE_SCHEMA = "macprovider.rate-card-source.v1"
MARKET_PEG_BIND_PATH = CATALOG_DIR / "market-peg-bind.json"
MARKET_PEG_BIND_SCHEMA = "macprovider.market-peg-bind.v1"
INTAKE_DECISION_PATH = CATALOG_DIR / "intake-decision.json"
LEDGER_SCHEMA_V2 = "macprovider.autotune-release-ledger.v2"
LEDGER_SCHEMA_V3 = "macprovider.autotune-release-ledger.v3"
LEGACY_LEDGER_FEEDS = frozenset({"autotune-candidates.json", "demand-rank.json"})
TIER2_BOUND_LEDGER_FEEDS = LEGACY_LEDGER_FEEDS | {TIER2_CATALOG_FEED_NAME}
RATE_CARD_BOUND_LEDGER_FEEDS = TIER2_BOUND_LEDGER_FEEDS | {RATE_CARD_FEED_NAME}
CB_POLICY_BOUND_LEDGER_FEEDS = RATE_CARD_BOUND_LEDGER_FEEDS | {CB_POLICY_FEED_NAME}
ARTIFACT_BOUND_LEDGER_FEEDS = CB_POLICY_BOUND_LEDGER_FEEDS | {ARTIFACT_FEED_NAME}
# SPEC-023 §12.5 (R024): the native-MTP admission sidecar is a ledger-bound
# release feed. Its companion files (projection manifest, signed challenge
# bank) are bound by digest inside every sidecar entry, not as feeds.
LEDGER_SCHEMA_V4 = "macprovider.autotune-release-ledger.v4"
NATIVE_MTP_ADMISSION_FEED_NAME = "native-mtp-admission.json"
NATIVE_MTP_MANIFEST_NAME = "native-mtp-artifact-manifest.json"
NATIVE_MTP_BANK_NAME = "native-mtp-selftest-bank.json"
PACKAGE_RESOLVED_REPO_PATH = "phase3-binary/Package.resolved"
PACKAGE_RESOLVED_PATH = ROOT / PACKAGE_RESOLVED_REPO_PATH
NATIVE_MTP_TUPLE_INPUT_PATH = CATALOG_DIR / "native-mtp-admission-tuple.json"
NATIVE_MTP_RELEASE_INPUT_PATH = CATALOG_DIR / "native-mtp-admission-release.json"
NATIVE_MTP_BOUND_LEDGER_FEEDS = ARTIFACT_BOUND_LEDGER_FEEDS | {NATIVE_MTP_ADMISSION_FEED_NAME}
# Every feed set that carries the artifact feed (and so artifact_bindings).
ARTIFACT_BEARING_FEED_SETS = (ARTIFACT_BOUND_LEDGER_FEEDS, NATIVE_MTP_BOUND_LEDGER_FEEDS)
NATIVE_MTP_SIDECAR_GENERATOR_PATH = ROOT / "scripts" / "native_mtp_admission_sidecar.py"
# Below SPEC-023's 90-day sidecar maximum, so a weekly renewal never lapses.
NATIVE_MTP_SIDECAR_VALIDITY_DAYS = 89
# SPEC-048 0.1.81 same-architecture variant declarations (optional source).
NATIVE_MTP_VARIANTS_PATH = CATALOG_DIR / "native-mtp-variants.json"
# Exact snapshot-manifest.v1 bytes ("<path>\n<size>\n<sha256>\n" per file,
# as scripts/publish-model-mirror.py writes them), named `<artifact hash>.manifest`.
SNAPSHOT_MANIFESTS_DIR = CATALOG_DIR / "snapshot-manifests"
NATIVE_MTP_VARIANTS_SCHEMA = "macprovider.native-mtp-variants.v1"
HEX64 = re.compile(r"^[0-9a-f]{64}$")
# Issue #2404: the provider's canary cache namespace is
# `native_mtp:<64-hex tuple>:<challenge_id>`, and providers up to CLI 1.8.292
# refuse a canary request whose namespace exceeds 128 bytes as
# `invalid_message`. 128 - len("native_mtp:") - 64 - 1 = 52.
NATIVE_MTP_CHALLENGE_ID_MAX_BYTES = 52
HEX40 = re.compile(r"^[0-9a-f]{40}$")
ARTIFACT_ID = re.compile(r"^[a-z0-9][a-z0-9-]{0,63}$")
FULL_DATE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
# SPEC-023 §3.3.1 rule 1: closed rate-class enum. Extending it is a SPEC revision.
RATE_CLASSES = frozenset({
    "class-3b", "class-8b", "class-20b-moe", "class-30b-moe",
    "class-32b", "class-70b", "class-120b-moe",
})
# SPEC-023 §3.3.1 rule 3: a source row/class carries ONLY these three fields.
RATE_CREDIT_FIELDS = ("completion_rate_per_mtok", "prompt_cache_hit_rate_per_mtok", "prompt_rate_per_mtok")
# SPEC-023 §3.3.1 rule 4: the exact published-JSON -> coordinator-YAML mapping.
COORDINATOR_RATE_FIELD_MAP = {
    "prompt_rate_per_mtok": "prompt_credits_per_mtok",
    "prompt_cache_hit_rate_per_mtok": "prompt_cache_hit_credits_per_mtok",
    "completion_rate_per_mtok": "completion_credits_per_mtok",
}
SNAPSHOT_MANIFEST_ALG = "macprovider.snapshot-manifest.v1"
GGUF_FILE_ALG = "macprovider.gguf-file.v1"
# SPEC-023 §3.7.4 closed artifact-identity matrix: runtime_format determines the
# only legal hash_algorithm, source_ref.kind set, and allowed_runtime_sources set.
ARTIFACT_IDENTITY_MATRIX = {
    # SPEC-023 v0.17.0: mlx_lm.server (mlxlm_loopback) serves the same snapshot;
    # v0.20.0 (#1690 M9): so does oMLX (omlx_loopback).
    "mlx_safetensors": (SNAPSHOT_MANIFEST_ALG, frozenset({"huggingface_revision"}), frozenset({"mlx_cache", "mlxlm_loopback", "omlx_loopback"})),
    "gguf": (GGUF_FILE_ALG, frozenset({"ollama_library_tag", "huggingface_revision"}), frozenset({
        "ollama_loopback", "llamacpp_loopback", "lmstudio_loopback", "openai_compatible_loopback",
    })),
}
ARTIFACT_VERIFICATION_STATUSES = frozenset({"declared", "verified", "blocked"})
GGUF_FILE_PATH_PATTERN = re.compile(r"^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*\.gguf$")
# SPEC-023 v0.17.1 rollout gate: the oldest SPEC-023 consumer (provider CLI
# and coordinator) that must read every feed this generator emits. A tuple
# introduced by a later revision is refused at generation until this floor is
# raised, in a reviewed change, after every consumer implements it.
ARTIFACT_FEED_CONSUMER_FLOOR = (0, 16, 0)
# allowed_runtime_sources value -> the SPEC-023 revision that made it legal.
ARTIFACT_RUNTIME_SOURCE_MIN_CONSUMER = {"mlxlm_loopback": (0, 17, 0), "omlx_loopback": (0, 20, 0)}
# (runtime_format, source_ref.kind) -> the SPEC-023 revision that made the
# source tuple legal. This is independent of allowed_runtime_sources floors.
ARTIFACT_SOURCE_KIND_MIN_CONSUMER = {("gguf", "huggingface_revision"): (0, 16, 0)}
# SPEC-005 §5.5 NormalizeModelKey parity (phase4-coordinator/internal/billing/formula.go).
KNOWN_MODEL_NAMESPACES = frozenset({"mlx-community", "openai", "google", "meta-llama", "nvidia", "qwen"})
TIER2_HASH_SCOPES = {
    "primary_weight_file",
    "artifact_manifest",
    SNAPSHOT_MANIFEST_ALG,
    "coordinator_endorsed_incremental",
}
TIER2_SIG_PATTERN = re.compile(r"^[A-Za-z0-9_-]{86}$")
MODEL_KEY = re.compile(r"^[a-z0-9][a-z0-9._/-]{0,127}$")
MODEL_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$")
RFC3339 = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$")
# The artifact feed's `generated_at` grammar, identical in the generator, the
# coordinator, and the CLI: the form `generate` stamps — seconds precision,
# `Z` or an explicit `±HH:MM` offset, no fractional seconds — so no consumer
# can accept a stamp another rejects (SPEC-023 §3.7.3).
ARTIFACT_FEED_TIMESTAMP = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:Z|[+-]\d{2}:\d{2})$")
# One numeric domain for an artifact's `min_ram_gb` in every consumer: a
# positive number no larger than this bound (1 PiB), so the generator's global
# int64 parsing limit and the consumers' float decoding agree on every verdict.
ARTIFACT_MIN_RAM_GB_MAX = 1_048_576
INT64_MIN = -(2**63)
INT64_MAX = 2**63 - 1
OPENSSL_PROBE_TIMEOUT_SECONDS = 5
OPENSSL_VERIFY_TIMEOUT_SECONDS = 15
SIGN_CATALOG_GO_PATH = ROOT / "scripts" / "sign-catalog.go"
COORDINATOR_YAML_PATH = ROOT / "phase4-coordinator" / "dist" / "coordinator.yaml"
TIER2_PUBLIC_KEY_PATH = ROOT / "security" / "tier2-catalog-public.key"
GO_PROBE_TIMEOUT_SECONDS = 5
TIER2_SIGN_VERIFY_TIMEOUT_SECONDS = 60
FIXED_GO_EXECUTABLES = (
    "/opt/homebrew/bin/go",
    "/usr/local/go/bin/go",
    "/usr/local/bin/go",
    "/private/var/macprovider-go-verifier/bin/go",
)
ALWAYS_ROOT_TRUSTED_GO_EXECUTABLES = frozenset({"/private/var/macprovider-go-verifier/bin/go"})
REQUIRE_SEALED_GO_ENV = "CATALOG_RELEASE_REQUIRE_SEALED_GO_VERIFIER"


class CatalogError(RuntimeError):
    pass


def fail(message: str) -> None:
    raise CatalogError(message)


def strict_json(data: bytes, label: str) -> dict:
    def reject_pairs(pairs: list[tuple[str, object]]) -> dict:
        value = {}
        for key, item in pairs:
            if key in value:
                fail(f"{label}: duplicate object key {key!r}")
            value[key] = item
        return value

    def reject_constant(constant: str) -> object:
        fail(f"{label}: non-standard numeric constant {constant}")

    def bounded_int(raw: str) -> int:
        value = int(raw)
        if value < INT64_MIN or value > INT64_MAX:
            fail(f"{label}: integer is outside the signed 64-bit runtime range")
        return value

    try:
        text = data.decode("utf-8")
        decoder = json.JSONDecoder(
            object_pairs_hook=reject_pairs,
            parse_constant=reject_constant,
            parse_int=bounded_int,
        )
        value, end = decoder.raw_decode(text)
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        fail(f"{label}: invalid JSON: {exc}")
    if text[end:].strip():
        fail(f"{label}: trailing JSON data")
    if not isinstance(value, dict):
        fail(f"{label}: top level must be an object")
    return value


def exact_keys(value: dict, allowed: set[str], required: set[str], label: str) -> None:
    keys = set(value)
    missing = required - keys
    unknown = keys - allowed
    if missing:
        fail(f"{label}: missing fields {sorted(missing)}")
    if unknown:
        fail(f"{label}: unknown fields {sorted(unknown)}")


def parse_timestamp(raw: object, label: str) -> datetime:
    """Validate an RFC3339 `generated_at` and return the AWARE `datetime`.

    Anything that ORDERS releases must compare these instants, never the raw
    strings: the grammar admits any explicit offset and optional fractional
    seconds, so lexical string order is not chronological order.
    """
    if not isinstance(raw, str) or not RFC3339.fullmatch(raw):
        fail(f"{label}: generated_at must be RFC3339 with an explicit timezone")
    try:
        parsed = datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except ValueError as exc:
        fail(f"{label}: generated_at must be RFC3339: {exc}")
    if parsed.utcoffset() is None:
        fail(f"{label}: generated_at must include a timezone")
    return parsed


def parse_time(raw: object, label: str) -> None:
    parse_timestamp(raw, label)


def finite_number(value: object) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def validate_candidate_workloads(row: dict, row_key: str) -> None:
    drafts = row.get("draft_candidates")
    if drafts is None:
        drafts = []
    if not isinstance(drafts, list):
        fail(f"candidate row {row_key}: draft_candidates must be an array")
    for index, draft in enumerate(drafts):
        if not isinstance(draft, dict):
            fail(f"candidate row {row_key}: draft_candidates[{index}] must be an object")
        exact_keys(draft, {"draft_model", "draft_model_artifact_sha256"}, {"draft_model", "draft_model_artifact_sha256"}, f"candidate row {row_key} draft {index}")
        if not isinstance(draft["draft_model"], str) or not isinstance(draft["draft_model_artifact_sha256"], str):
            fail(f"candidate row {row_key}: invalid draft candidate")

    profiles = row.get("workload_profiles")
    if profiles is None:
        return
    if not isinstance(profiles, dict):
        fail(f"candidate row {row_key}: workload_profiles must be an object")
    expected_ttft = {"short_chat": 8000, "medium_with_system": 12000, "long_context": 60000, "code_completion": 12000, "agent_style": 20000}
    context_caps = {"8gb": 8192, "16gb": 20000, "32gb": 50000, "64gb_plus": 120000}
    allowed_reasons = {"insufficient_samples", "gate_unmet", "hard_failure", "no_cells_evaluated"}
    for workload, tiers in profiles.items():
        if workload not in expected_ttft or not isinstance(tiers, dict) or not tiers:
            fail(f"candidate row {row_key}: invalid workload or tiers")
        for tier, profile in tiers.items():
            if tier not in context_caps or not isinstance(profile, dict):
                fail(f"candidate row {row_key}: invalid workload tier")
            allowed_profile = {"status", "no_winner_reason", "recommended", "gate_policy", "profile_metrics", "source", "candidate_source"}
            exact_keys(profile, allowed_profile, {"gate_policy", "profile_metrics", "source"}, f"candidate row {row_key} workload profile")
            if not isinstance(profile["source"], str) or not profile["source"]:
                fail(f"candidate row {row_key}: workload source required")
            gate = profile["gate_policy"]
            metrics = profile["profile_metrics"]
            gate_fields = {"min_samples", "max_p95_ttft_ms", "max_stop_token_leak_rate", "min_median_tps"}
            metric_fields = {"median_tps", "p95_ttft_ms", "stop_token_leak_rate", "spec_decode_acceptance_rate", "sample_count"}
            if not isinstance(gate, dict) or not isinstance(metrics, dict):
                fail(f"candidate row {row_key}: workload policy and metrics must be objects")
            exact_keys(gate, gate_fields, gate_fields, f"candidate row {row_key} workload gate")
            exact_keys(metrics, metric_fields, metric_fields, f"candidate row {row_key} workload metrics")
            if gate["min_samples"] != 20 or gate["max_p95_ttft_ms"] != expected_ttft[workload] or gate["max_stop_token_leak_rate"] != 0 or gate["min_median_tps"] is not None:
                fail(f"candidate row {row_key}: workload gate policy mismatch")
            if not isinstance(metrics["sample_count"], int) or isinstance(metrics["sample_count"], bool) or metrics["sample_count"] < 0:
                fail(f"candidate row {row_key}: invalid workload sample_count")
            for field in ("median_tps", "p95_ttft_ms"):
                if metrics[field] is not None and (not finite_number(metrics[field]) or metrics[field] < 0):
                    fail(f"candidate row {row_key}: invalid workload {field}")
            for field in ("stop_token_leak_rate", "spec_decode_acceptance_rate"):
                if metrics[field] is not None and (not finite_number(metrics[field]) or not 0 <= metrics[field] <= 1):
                    fail(f"candidate row {row_key}: invalid workload {field}")

            status = profile.get("status")
            if status == "no_winner":
                reason = profile.get("no_winner_reason")
                if reason not in allowed_reasons or profile.get("recommended") is not None or any(metrics[field] is not None for field in metric_fields - {"sample_count"}):
                    fail(f"candidate row {row_key}: invalid no_winner profile")
                samples = metrics["sample_count"]
                if reason in {"no_cells_evaluated", "hard_failure"} and samples != 0:
                    fail(f"candidate row {row_key}: invalid no_winner sample_count")
                if reason == "insufficient_samples" and not 0 < samples < gate["min_samples"]:
                    fail(f"candidate row {row_key}: invalid insufficient_samples count")
                if reason == "gate_unmet" and samples < gate["min_samples"]:
                    fail(f"candidate row {row_key}: invalid gate_unmet count")
                continue
            if status not in {None, "winner"} or profile.get("no_winner_reason") is not None:
                fail(f"candidate row {row_key}: invalid winner status")
            recommended = profile.get("recommended")
            if not isinstance(recommended, dict):
                fail(f"candidate row {row_key}: winner recommendation required")
            recommended_fields = {"kv_bits", "max_context_override", "max_concurrency_override", "draft_model", "draft_model_artifact_sha256", "num_draft_tokens"}
            exact_keys(recommended, recommended_fields, {"kv_bits", "max_context_override", "max_concurrency_override"}, f"candidate row {row_key} workload recommendation")
            if not all(isinstance(recommended[field], int) and not isinstance(recommended[field], bool) for field in ("kv_bits", "max_context_override", "max_concurrency_override")):
                fail(f"candidate row {row_key}: invalid winner knobs")
            if recommended["kv_bits"] < 0 or recommended["max_context_override"] <= 0 or recommended["max_concurrency_override"] <= 0 or metrics["p95_ttft_ms"] is None or metrics["p95_ttft_ms"] > gate["max_p95_ttft_ms"] or metrics["stop_token_leak_rate"] is None or metrics["stop_token_leak_rate"] > gate["max_stop_token_leak_rate"] or metrics["sample_count"] < gate["min_samples"]:
                fail(f"candidate row {row_key}: invalid winner metrics")
            has_draft = any(recommended.get(field) is not None for field in ("draft_model", "draft_model_artifact_sha256", "num_draft_tokens"))
            if not has_draft:
                continue
            source = profile.get("candidate_source")
            if not isinstance(recommended.get("draft_model"), str) or not isinstance(recommended.get("draft_model_artifact_sha256"), str) or not HEX64.fullmatch(recommended["draft_model_artifact_sha256"]) or not isinstance(recommended.get("num_draft_tokens"), int) or isinstance(recommended.get("num_draft_tokens"), bool) or not 1 <= recommended["num_draft_tokens"] <= 16 or recommended["max_concurrency_override"] > 1 or recommended["max_context_override"] > context_caps[tier] or not isinstance(source, str) or not source.startswith(("static_draft_candidates:", "research_fixture:", "local_operator_override:")):
                fail(f"candidate row {row_key}: invalid speculative recommendation")
            if source.startswith("static_draft_candidates:") and not any(draft["draft_model"] == recommended["draft_model"] and draft["draft_model_artifact_sha256"] == recommended["draft_model_artifact_sha256"] for draft in drafts):
                fail(f"candidate row {row_key}: speculative recommendation is not bound to draft_candidates")


def validate_candidate(data: bytes, *, require_provenance: bool = True) -> dict:
    value = strict_json(data, "autotune-candidates")
    top = {"version", "generated_at", "source", "policy_version", "rows"}
    exact_keys(value, top, {"version", "generated_at", "source", "policy_version", "rows"}, "autotune-candidates")
    if value["source"] != "operator_curated_autotune_candidate_catalog":
        fail("autotune-candidates: invalid source")
    if not isinstance(value["version"], str) or not value["version"] or value["version"].strip() != value["version"]:
        fail("autotune-candidates: version must be a non-empty trimmed string")
    if value["policy_version"] != "autotune-policy-v1":
        fail("autotune-candidates: unsupported policy_version")
    parse_time(value["generated_at"], "autotune-candidates")
    rows = value["rows"]
    if not isinstance(rows, dict) or not rows:
        fail("autotune-candidates: rows required")
    required = {"model_id", "min_ram_gb", "min_bandwidth_tier", "bench_gate", "runtime_status"}
    allowed = required | {"model_revision", "model_sha256", "notes", "draft_candidates", "workload_profiles"}
    for key, row in rows.items():
        if not isinstance(key, str) or not MODEL_KEY.fullmatch(key) or "//" in key or not isinstance(row, dict):
            fail("autotune-candidates: invalid row")
        exact_keys(row, allowed, required, f"candidate row {key}")
        if not isinstance(row["model_id"], str) or not MODEL_ID.fullmatch(row["model_id"]):
            fail(f"candidate row {key}: invalid model_id")
        revision = row.get("model_revision")
        artifact_hash = row.get("model_sha256")
        if revision is not None and (not isinstance(revision, str) or not HEX40.fullmatch(revision)):
            fail(f"candidate row {key}: model_revision must be lowercase 40-hex")
        if artifact_hash is not None and (not isinstance(artifact_hash, str) or not HEX64.fullmatch(artifact_hash)):
            fail(f"candidate row {key}: model_sha256 must be lowercase 64-hex")
        if row["runtime_status"] != "blocked" and (revision is None or artifact_hash is None):
            fail(f"candidate row {key}: downloadable model requires model_revision and model_sha256")
        if "notes" in row and not isinstance(row["notes"], str):
            fail(f"candidate row {key}: notes must be a string")
        if not isinstance(row["min_ram_gb"], int) or isinstance(row["min_ram_gb"], bool) or row["min_ram_gb"] < 0:
            fail(f"candidate row {key}: invalid min_ram_gb")
        if row["min_bandwidth_tier"] not in {"A", "B", "C", "S"}:
            fail(f"candidate row {key}: invalid min_bandwidth_tier")
        if row["runtime_status"] not in {"candidate", "listed", "recommendable", "blocked"}:
            fail(f"candidate row {key}: invalid runtime_status")
        gate = row["bench_gate"]
        if not isinstance(gate, dict):
            fail(f"candidate row {key}: bench_gate must be an object")
        required_gate_fields = {"min_sustained_tps", "max_4k_ttft_ms"}
        if require_provenance:
            required_gate_fields.add("provenance")
        exact_keys(
            gate,
            {"min_sustained_tps", "max_4k_ttft_ms", "provenance"},
            required_gate_fields,
            f"candidate row {key} bench_gate",
        )
        if not isinstance(gate["min_sustained_tps"], (int, float)) or isinstance(gate["min_sustained_tps"], bool) or not math.isfinite(gate["min_sustained_tps"]) or gate["min_sustained_tps"] < 0:
            fail(f"candidate row {key}: invalid min_sustained_tps")
        if not isinstance(gate["max_4k_ttft_ms"], int) or isinstance(gate["max_4k_ttft_ms"], bool) or gate["max_4k_ttft_ms"] < 0:
            fail(f"candidate row {key}: invalid max_4k_ttft_ms")
        if "provenance" in gate and gate["provenance"] is None:
            fail(f"candidate row {key}: bench_gate.provenance must be an object")
        provenance = gate.get("provenance")
        if provenance is not None:
            if not isinstance(provenance, dict):
                fail(f"candidate row {key}: bench_gate.provenance must be an object")
            provenance_fields = {"source", "hardware", "measured_at", "notes"}
            exact_keys(provenance, provenance_fields, {"source"}, f"candidate row {key} bench_gate provenance")
            if provenance["source"] not in {
                "measured_single_host",
                "runtime_validated_only",
                "policy",
                "no_throughput_bench",
                "never_benched",
                "legacy_unverified",
            }:
                fail(f"candidate row {key}: invalid bench_gate provenance source")
            for optional_field in ("hardware", "measured_at", "notes"):
                if optional_field in provenance and (
                    not isinstance(provenance[optional_field], str)
                    or not provenance[optional_field].strip()
                ):
                    fail(f"candidate row {key}: invalid bench_gate provenance {optional_field}")
        validate_candidate_workloads(row, key)
    # Reject keys that equal some model_id's normalized form while declaring a
    # different model_id. Go HighestClaimedTier prefers rowsByKey[normalized]
    # and would otherwise shadow the real model row (#608 audit MEDIUM).
    for key, row in rows.items():
        if key != row["model_id"].lower().strip() and any(
            other["model_id"].lower().strip() == key for other in rows.values()
        ):
            fail(
                f"candidate row {key}: key shadows model_id {key!r} but declares "
                f"model_id {row['model_id']!r}"
            )
    # Reject conflicting artifact hashes under one normalized model_id so every
    # consumer (including check-tier2-binding) inherits fail-closed parity.
    by_model_hash: dict[str, str] = {}
    for key, row in rows.items():
        artifact_hash = row.get("model_sha256")
        if not isinstance(artifact_hash, str) or not artifact_hash:
            continue
        normalized = row["model_id"].lower().strip()
        prior = by_model_hash.get(normalized)
        if prior is not None and prior != artifact_hash:
            fail(
                f"candidate row {key}: model_id {row['model_id']!r} has conflicting "
                f"model_sha256 across catalog keys"
            )
        by_model_hash[normalized] = artifact_hash
    return value


def validate_demand(data: bytes) -> dict:
    value = strict_json(data, "demand-rank")
    top = {"version", "generated_at", "source", "policy_version", "cold_start_floor", "diversification_band", "rows"}
    exact_keys(value, top, top, "demand-rank")
    if value["source"] != "openrouter_completion_token_rank_operator_curated":
        fail("demand-rank: invalid source")
    if not isinstance(value["version"], str) or not value["version"] or value["version"].strip() != value["version"]:
        fail("demand-rank: version must be a non-empty trimmed string")
    if value["policy_version"] != "autotune-policy-v1":
        fail("demand-rank: policy_version required")
    parse_time(value["generated_at"], "demand-rank")
    if not isinstance(value["cold_start_floor"], (int, float)) or isinstance(value["cold_start_floor"], bool) or value["cold_start_floor"] != 0.15:
        fail("demand-rank: cold_start_floor must equal 0.15")
    if not isinstance(value["diversification_band"], (int, float)) or isinstance(value["diversification_band"], bool) or value["diversification_band"] != 0.85:
        fail("demand-rank: diversification_band must equal 0.85")
    rows = value["rows"]
    if not isinstance(rows, dict) or not rows:
        fail("demand-rank: rows required")
    allowed = {
        "demand_weight", "rank", "recommendable", "min_provider_target",
        "ready_provider_count", "supply_deficit_multiplier", "min_dwell_hours",
    }
    required = {"demand_weight", "rank", "recommendable", "min_provider_target"}
    for key, row in rows.items():
        if not isinstance(row, dict):
            fail(f"demand row {key}: must be an object")
        exact_keys(row, allowed, required, f"demand row {key}")
        if not isinstance(row["demand_weight"], (int, float)) or isinstance(row["demand_weight"], bool) or not math.isfinite(row["demand_weight"]) or not 0 <= row["demand_weight"] <= 1:
            fail(f"demand row {key}: invalid demand_weight")
        if row.get("rank") is not None and (not isinstance(row["rank"], int) or isinstance(row["rank"], bool) or row["rank"] <= 0):
            fail(f"demand row {key}: invalid rank")
        if not isinstance(row["recommendable"], bool):
            fail(f"demand row {key}: recommendable must be boolean")
        if not isinstance(row["min_provider_target"], int) or isinstance(row["min_provider_target"], bool) or row["min_provider_target"] < 0:
            fail(f"demand row {key}: invalid min_provider_target")
        ready = row.get("ready_provider_count")
        if ready is not None and (not isinstance(ready, int) or isinstance(ready, bool) or ready < 0):
            fail(f"demand row {key}: invalid ready_provider_count")
        multiplier = row.get("supply_deficit_multiplier")
        if multiplier is not None and (not isinstance(multiplier, (int, float)) or isinstance(multiplier, bool) or not math.isfinite(multiplier) or not 0.5 <= multiplier <= 2.0):
            fail(f"demand row {key}: supply_deficit_multiplier must be in [0.5,2.0]")
        dwell = row.get("min_dwell_hours")
        if dwell is not None and (not isinstance(dwell, int) or isinstance(dwell, bool) or not 0 <= dwell <= 720):
            fail(f"demand row {key}: min_dwell_hours must be in [0,720]")
    ranked: dict[int, str] = {}
    for key, row in sorted(rows.items()):
        if row["rank"] is not None:
            if row["rank"] in ranked:
                fail(f"demand-rank: rank {row['rank']} is shared by {ranked[row['rank']]!r} and {key!r}")
            ranked[row["rank"]] = key
    return value


def canonical_bytes(value: dict) -> bytes:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode("utf-8")


def canonical_sorted_bytes(value: dict) -> bytes:
    """Deterministic compact JSON with every object key sorted.

    Generated feeds (the materialised rate card, the artifact feed) are emitted
    through this so two conforming generators fed one source produce identical
    bytes regardless of the source document's own key order.
    """
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode("utf-8")


def normalize_model_key(model: str) -> str:
    """Python port of SPEC-005 §5.5 `NormalizeModelKey`.

    Mirrors `phase4-coordinator/internal/billing/formula.go::NormalizeModelKey`
    exactly, including `knownModelNamespace` and `servedAliasNamespace`. It is
    used only for the §3.3.1 rule-7 authoring-time invariant ("a recommendable
    row MUST resolve to a rate row"), never for billing. The port is pinned by a
    table test so Go/Python drift fails a test rather than a release.

    Equivalence is scoped to `MODEL_KEY`-conforming input, which every caller
    enforces first: Python `str.strip()` / `str.lower()` and Go
    `strings.TrimSpace` / `strings.ToLower` differ on a few code points
    (U+001C–U+001F, U+0130) that the grammar cannot admit.
    """
    key = model.strip().lower()
    namespace = ""
    slash = key.find("/")
    if slash >= 0:
        namespace = key[:slash]
        if namespace in KNOWN_MODEL_NAMESPACES:
            key = key[slash + 1:]
    for suffix in ("-free", "-mxfp4-q8", "-4bit", "-8bit"):
        if key.endswith(suffix):
            key = key[: -len(suffix)]

    def served_alias(canonical_vendor: str) -> bool:
        return namespace in {"", "mlx-community", canonical_vendor}

    def rewritten() -> str:
        if served_alias("meta-llama") and key.startswith("llama-"):
            return "meta-llama/" + key
        if served_alias("meta-llama") and key.startswith("meta-llama-"):
            return "meta-llama/" + key[len("meta-"):]
        if served_alias("nvidia") and key.startswith("nvidia-nemotron-"):
            return key[len("nvidia-"):]
        if served_alias("openai") and key.startswith("gpt-oss-"):
            return "openai/" + key
        if served_alias("z-ai") and key.startswith("glm-"):
            return "z-ai/" + key
        return key

    normalized = rewritten()
    return EXACT_MODEL_KEY_ALIASES.get(normalized, normalized)


# Go `exactModelKeyAliases` (formula.go): whole normalized keys only.
EXACT_MODEL_KEY_ALIASES = {
    "z-ai/glm-5.3-flash": "zai-org/glm-5.3-flash",
    "jundot/glm-5.3-flash-oq4e-mtp": "zai-org/glm-5.3-flash",
    "z-ai/glm-5.3-flash-abliterated": "zai-org/glm-5.3-flash-abliterated",
    "grant-ai/glm-5.3-flash-abliterated-mlx": "zai-org/glm-5.3-flash-abliterated",
    "z-ai/glm-5.3-flash-uncensored": "zai-org/glm-5.3-flash-uncensored",
    "solstice-ai/glm-5.3-flash-uncensored-mlx-oq4e-dflash2": "zai-org/glm-5.3-flash-uncensored",
    "frogggias/ripple-65b-preview-mlx": "ricursiveai/ripple-65b-preview",
    "liquidai/lfm3-1.7b-mlx": "liquidai/lfm3-1.7b",
    "rapid-mlx/nvidia-nemotron-3.5-bolt-74b-a9b-mlx": "nemotron-3.5-bolt-74b-a9b",
    "minimax-m3.1-flash-oq3e-mtp": "minimaxai/minimax-m3.1-flash",
    "minimax/minimax-m3.1-flash": "minimaxai/minimax-m3.1-flash",
    "aug11/minimax-m3.1-flash-oq3e-mtp-abliterated": "minimaxai/minimax-m3.1-flash-abliterated",
    "minimax/minimax-m3.1-flash-abliterated": "minimaxai/minimax-m3.1-flash-abliterated",
    "tensorfold/deepseek-v4-flash-0731-mxfp4-mlx": "deepseek/deepseek-v4-flash",
    "deepseek-ai/deepseek-v4-flash-0731": "deepseek/deepseek-v4-flash",
    "aug11/deepseek-v4-flash-0731-mxfp4-mlx-abliterated": "deepseek/deepseek-v4-flash-abliterated",
    "latent-variable/qwen3.8-flash-next-heretic-2-oq4e-mtp": "qwen3.8-flash-next-abliterated",
    "inkling-2-mini-oq4e-mtp": "thinkingmachines/inkling-2-mini",
    "inkling-2-mini": "thinkingmachines/inkling-2-mini",
    "aug11/inkling-2-mini-oq4e-mtp-uncensored": "openuncensored/inkling-2-mini-uncensored",
    "inkling-2-mini-uncensored": "openuncensored/inkling-2-mini-uncensored",
    "autisticaf/huihui-qwen3.8-27b-abliterated-mlx": "qwen3.8-27b-uncensored",
    "dolphin-mistral-24b-venice-edition": "cognitivecomputations/dolphin-mistral-24b-venice-edition",
    "daisyrose-27b": "radixark/daisyrose-27b",
    "sage-s2.1-flash-oq4e-mtp": "hygaard/sage-s2.1-flash-oq4e-mtp",
    "gemma-4-26b-a4b-it": "google-gemma-4-26b-a4b-it",
}


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def extract_baked(name: str) -> dict:
    source = SWIFT_SOURCE.read_text()
    match = re.search(rf"static let {re.escape(name)} = \"\"\"\n(.*?)\n    \"\"\"", source, re.S)
    if not match:
        fail(f"cannot find {name} in {SWIFT_SOURCE}")
    body = "\n".join(
        line[4:] if line.startswith("    ") else line
        for line in match.group(1).splitlines()
    )
    return strict_json(body.encode("utf-8"), name)


def keyring(path: pathlib.Path = KEYS_PATH) -> dict[str, bytes]:
    data = strict_json(path.read_bytes(), "trusted-keys")
    exact_keys(data, {"schema_version", "keys"}, {"schema_version", "keys"}, "trusted-keys")
    if data["schema_version"] != "macprovider.autotune-keys.v1" or not isinstance(data["keys"], dict):
        fail("trusted-keys: invalid schema")
    result: dict[str, bytes] = {}
    for key_id, row in data["keys"].items():
        if not isinstance(row, dict):
            fail(f"trusted-keys: invalid row {key_id}")
        exact_keys(row, {"public_key_base64", "status"}, {"public_key_base64", "status"}, f"trusted key {key_id}")
        if row["status"] not in {"active", "bridge", "retired"}:
            fail(f"trusted key {key_id}: invalid status")
        try:
            raw = base64.b64decode(row["public_key_base64"], validate=True)
        except (ValueError, TypeError) as exc:
            fail(f"trusted key {key_id}: invalid base64: {exc}")
        if base64.b64encode(raw).decode("ascii") != row["public_key_base64"]:
            fail(f"trusted key {key_id}: base64 is not canonical")
        if len(raw) != 32:
            fail(f"trusted key {key_id}: Ed25519 public key must be 32 bytes")
        if row["status"] != "retired":
            result[key_id] = raw
    return result


def parse_sidecar(data: bytes, label: str) -> tuple[str, bytes]:
    value = strict_json(data, label)
    exact_keys(value, {"key_id", "alg", "signature"}, {"key_id", "alg", "signature"}, label)
    if value["alg"] != "ed25519" or not isinstance(value["key_id"], str):
        fail(f"{label}: invalid key_id or alg")
    try:
        signature = base64.b64decode(value["signature"], validate=True)
    except (ValueError, TypeError) as exc:
        fail(f"{label}: invalid signature base64: {exc}")
    if base64.b64encode(signature).decode("ascii") != value["signature"]:
        fail(f"{label}: signature base64 is not canonical")
    if len(signature) != 64:
        fail(f"{label}: Ed25519 signature must be 64 bytes")
    return value["key_id"], signature


def verify_release_manifest_signature(
    manifest_bytes: bytes, sidecar_bytes: bytes, keys: dict[str, bytes], label: str = MANIFEST_SIGNATURE_NAME,
) -> str:
    """SPEC-023 §3.8: authenticate release.json by its detached signature.

    The signer is the release's static-feed key: every bound feed except the
    Tier-2 catalog (signed by its own Tier-2 key) must name the same
    `signer_key_id` as the sidecar, so one signature stands for every feed
    digest the manifest binds. Returns the signing key ID.
    """
    manifest_obj = strict_json(manifest_bytes, "release.json")
    key_id, signature = parse_sidecar(sidecar_bytes, label)
    public_key = keys.get(key_id)
    if public_key is None:
        fail(f"{label}: unknown or retired key_id {key_id}")
    feeds = manifest_obj.get("feeds")
    if not isinstance(feeds, dict) or "autotune-candidates.json" not in feeds:
        fail(f"{label}: release.json binds no candidate catalog")
    for name, entry in sorted(feeds.items()):
        if name == TIER2_CATALOG_FEED_NAME:
            continue
        signer = entry.get("signer_key_id") if isinstance(entry, dict) else None
        if signer != key_id:
            fail(f"{label}: signed by {key_id!r} but release.json binds {name} to signer {signer!r}")
    verify_ed25519(public_key, signature, manifest_bytes, label)
    return key_id


def verify_release_manifest_sidecar(manifest_path: pathlib.Path, keys: dict[str, bytes]) -> str | None:
    """Verify `<dir>/release.json.sig` when present; None for a release cut
    before SPEC-023 §3.8, which carries only the per-feed sidecars."""
    sidecar_path = manifest_path.with_name(MANIFEST_SIGNATURE_NAME)
    if not sidecar_path.exists():
        return None
    return verify_release_manifest_signature(manifest_path.read_bytes(), sidecar_path.read_bytes(), keys)


def root_trusted_executable(candidate: str) -> bool:
    path = pathlib.Path(candidate)
    if not path.is_absolute() or ".." in path.parts:
        return False
    try:
        resolved = path.resolve(strict=True)
    except OSError:
        return False

    for checked_path in {path, resolved}:
        current = pathlib.Path(checked_path.anchor)
        components = [current]
        for component in checked_path.parts[1:]:
            current /= component
            components.append(current)
        for component in components:
            try:
                metadata = component.lstat()
            except OSError:
                return False
            if metadata.st_uid != 0:
                return False
            if not stat.S_ISLNK(metadata.st_mode) and metadata.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
                return False

    try:
        return resolved.is_file() and os.access(resolved, os.X_OK)
    except OSError:
        return False


def openssl_executable() -> str:
    override = os.environ.get("OPENSSL_BIN")
    if override and not pathlib.Path(override).is_absolute():
        fail("OPENSSL_BIN must be an absolute path to OpenSSL 3 or newer")
    candidates = [override] if override else [
        "/opt/homebrew/opt/openssl@3/bin/openssl",
        "/usr/local/opt/openssl@3/bin/openssl",
        shutil.which("openssl"),
    ]

    checked: list[str] = []
    for candidate in candidates:
        if not candidate or candidate in checked:
            continue
        checked.append(candidate)
        if os.geteuid() == 0 and not root_trusted_executable(candidate):
            continue
        try:
            result = subprocess.run(
                [candidate, "version"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=OPENSSL_PROBE_TIMEOUT_SECONDS,
            )
        except (OSError, subprocess.TimeoutExpired):
            continue
        version = re.match(r"^OpenSSL ([0-9]+)\.", result.stdout)
        if result.returncode == 0 and version and int(version.group(1)) >= 3:
            return candidate

    if override:
        fail("OPENSSL_BIN must identify a trusted OpenSSL 3 or newer executable; LibreSSL and OpenSSL 1.x are unsupported")
    fail("OpenSSL 3 or newer is required for Ed25519 catalog verification; LibreSSL and OpenSSL 1.x are unsupported")


def verify_ed25519(public_key: bytes, signature: bytes, message: bytes, label: str) -> None:
    # RFC 8410 SubjectPublicKeyInfo prefix for a raw Ed25519 public key.
    spki = bytes.fromhex("302a300506032b6570032100") + public_key
    with tempfile.TemporaryDirectory(prefix="macprovider-catalog-verify-") as tmp:
        tmpdir = pathlib.Path(tmp)
        pub_path = tmpdir / "public.der"
        sig_path = tmpdir / "signature.bin"
        msg_path = tmpdir / "message.bin"
        pub_path.write_bytes(spki)
        sig_path.write_bytes(signature)
        msg_path.write_bytes(message)
        try:
            result = subprocess.run(
                [openssl_executable(), "pkeyutl", "-verify", "-pubin", "-inkey", str(pub_path),
                 "-keyform", "DER", "-rawin", "-in", str(msg_path), "-sigfile", str(sig_path)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=OPENSSL_VERIFY_TIMEOUT_SECONDS,
            )
        except subprocess.TimeoutExpired:
            fail(f"{label}: signature verification timed out")
    if result.returncode != 0:
        fail(f"{label}: signature verification failed")


def generated_swift(
    candidate: bytes,
    demand: bytes,
    rate_card: bytes,
    cb_policy: bytes,
    signer_key_id: str | None = None,
    artifacts: bytes | None = None,
) -> str:
    """The compiled-in snapshot the CLI falls back to (SPEC-023 §3.5, §3.7.2).

    `artifacts` is the published artifact feed of an artifact-bound release,
    baked as base64 (`bakedArtifactFeedBase64`) so the compiled bytes are the
    exact signed bytes whatever string escapes the feed carries, together with
    the release-manifest-bound signer of that feed
    (`bakedArtifactFeedSignerKeyID`, read from the artifact sidecar — the
    generator's signer-equality gate makes it equal to `release.json`'s
    binding). A rate-card-bound release bakes `nil`, which the CLI treats
    exactly like v0.1 (§3.7.6 rule 6). Baking is how the feed reaches the
    provider — it is never a payload member (§3.7.8 Stage A).
    """
    trusted = keyring()
    swift_keys = "\n".join(
        f'        "{key_id}": "{base64.b64encode(raw).decode()}",'
        for key_id, raw in sorted(trusted.items())
    )
    if signer_key_id is None:
        sidecar = STATIC_DIR / "autotune-candidates.json.sig"
        if sidecar.exists():
            signer_key_id = parse_sidecar(sidecar.read_bytes(), sidecar.name)[0]
    swift_signer = f'"{signer_key_id}"' if signer_key_id is not None else "nil"
    artifact_signer = "nil"
    if artifacts is not None:
        artifact_sidecar = STATIC_DIR / (ARTIFACT_FEED_NAME + ".sig")
        if artifact_sidecar.exists():
            artifact_signer = f'"{parse_sidecar(artifact_sidecar.read_bytes(), artifact_sidecar.name)[0]}"'
    cb_policy_signer = "nil"
    cb_policy_sidecar = STATIC_DIR / (CB_POLICY_FEED_NAME + ".sig")
    if cb_policy_sidecar.exists():
        cb_policy_signer = f'"{parse_sidecar(cb_policy_sidecar.read_bytes(), cb_policy_sidecar.name)[0]}"'
    return (
        "// Generated by scripts/catalog-release.py. DO NOT EDIT.\n"
        "import Foundation\n\n"
        "extension AutotuneStaticInputs {\n"
        "    static let bakedDemandRankJSON = \"\"\"\n"
        + "    " + demand.decode("utf-8")
        + "\n    \"\"\"\n\n"
        "    static let bakedCandidateCatalogJSON = \"\"\"\n"
        + "    " + candidate.decode("utf-8")
        + "\n    \"\"\"\n"
        + "\n    static let bakedRateCardJSON = \"\"\"\n"
        + "    " + rate_card.decode("utf-8")
        + "\n    \"\"\"\n"
        + "\n    static let generatedTrustedPublicKeys = [\n"
        + swift_keys
        + "\n    ]\n"
        + f"\n    static let bakedCatalogSignerKeyID: String? = {swift_signer}\n"
        + f'\n    static let bakedContinuousBatchingPolicyBase64: String = "{base64.b64encode(cb_policy).decode("ascii")}"\n'
        + f"    static let bakedContinuousBatchingPolicySignerKeyID: String? = {cb_policy_signer}\n"
        + (
            f'\n    static let bakedArtifactFeedBase64: String? = "{base64.b64encode(artifacts).decode("ascii")}"\n'
            + f"    static let bakedArtifactFeedSignerKeyID: String? = {artifact_signer}\n"
            if artifacts is not None
            else "\n    static let bakedArtifactFeedBase64: String? = nil\n"
            "    static let bakedArtifactFeedSignerKeyID: String? = nil\n"
        )
        + "}\n"
    )


def validate_pair(candidate_obj: dict, demand_obj: dict) -> None:
    for field in ("version", "generated_at", "policy_version"):
        if candidate_obj[field] != demand_obj[field]:
            fail(f"candidate and demand {field} must match the atomic release")


def validate_release_inputs(candidate_obj: dict, demand_obj: dict, rate_card_obj: dict) -> None:
    validate_pair(candidate_obj, demand_obj)
    for field in ("generated_at", "policy_version"):
        if candidate_obj[field] != rate_card_obj[field]:
            fail(f"rate-card {field} must match the atomic release")


def validate_market_peg_bind(data: bytes) -> dict:
    value = strict_json(data, "market-peg-bind")
    fields = {"schema_version", "content_digest", "policy_digest", "engine_sha256", "ranking_window_end_date"}
    exact_keys(value, fields, fields, "market-peg-bind")
    if value["schema_version"] != MARKET_PEG_BIND_SCHEMA:
        fail(f"market-peg-bind: schema_version must be {MARKET_PEG_BIND_SCHEMA}")
    for field in ("content_digest", "policy_digest"):
        digest = value[field]
        if not isinstance(digest, str) or not digest.startswith("sha256:") or len(digest) != 71 or any(character not in "0123456789abcdef" for character in digest[7:]):
            fail(f"market-peg-bind: {field} must be sha256:<64 lowercase hex>")
    if not isinstance(value["engine_sha256"], str) or not HEX64.fullmatch(value["engine_sha256"]):
        fail("market-peg-bind: engine_sha256 must be <64 lowercase hex>")
    if not isinstance(value["ranking_window_end_date"], str) or not FULL_DATE.fullmatch(value["ranking_window_end_date"]):
        fail("market-peg-bind: ranking_window_end_date must be YYYY-MM-DD")
    return value


def validate_market_snapshot_liquidity_replay(snapshot: dict) -> None:
    if snapshot.get("schema_version") == 5:
        return
    # The per-row liquidity/median re-derivation is owned by the pricing engine's
    # authoritative validate_snapshot (single source of truth). Delegating here
    # keeps this release-side replay from diverging from the engine's pricing
    # basis (the engine switched from a 30d-token volume-weighted median to an
    # unweighted median over active endpoints gated by 30m request_count).
    try:
        openrouter_pricing_engine.validate_snapshot(snapshot)
    except openrouter_pricing_engine.EngineError as error:
        fail(f"market-peg: snapshot failed engine liquidity validation: {error}")
    rows = snapshot.get("rows")
    if not isinstance(rows, list):
        fail("market-peg: snapshot rows must be an array")
    metadata = snapshot.get("source", {}).get("fetch_metadata", {}) if isinstance(snapshot.get("source"), dict) else {}
    try:
        ranking_start = _dt.date.fromisoformat(metadata["ranking_window_start_date"])
        ranking_end = _dt.date.fromisoformat(metadata["ranking_window_end_date"])
    except (KeyError, TypeError, ValueError) as error:
        fail(f"market-peg: snapshot ranking window is invalid: {error}")
    for index, row in enumerate(rows):
        if not isinstance(row, dict):
            fail(f"market-peg: snapshot row {index} must be an object")
        try:
            row_date = _dt.date.fromisoformat(row["demand"]["ranking_date"])
        except (KeyError, TypeError, ValueError) as error:
            fail(f"market-peg: snapshot row {index} ranking_date is invalid: {error}")
        if row_date < ranking_start or row_date > ranking_end:
            fail(f"market-peg: snapshot row {index} ranking_date is outside the declared ranking window")


def validate_market_snapshot_wall_clock_freshness(snapshot: dict) -> None:
    if snapshot.get("schema_version") == 5:
        return
    metadata = snapshot.get("source", {}).get("fetch_metadata", {}) if isinstance(snapshot.get("source"), dict) else {}
    try:
        ranking_date = _dt.date.fromisoformat(metadata["ranking_window_end_date"])
    except (KeyError, TypeError, ValueError) as error:
        fail(f"market-peg: snapshot ranking_window_end_date is invalid: {error}")
    age = datetime.now(timezone.utc).date() - ranking_date
    if age < _dt.timedelta(0):
        fail("market-peg: snapshot ranking window is in the future at release time")
    # ranking_window_end_date is date-typed, not timestamped; reject at two
    # calendar days old so accepted cuts stay within the 48-hour intent.
    if age >= _dt.timedelta(days=2):
        fail("market-peg: snapshot ranking window is older than 48 hours at release time")


def validate_market_peg(
    rate_proposal_path: pathlib.Path,
    demand_proposal_path: pathlib.Path,
    snapshot_path: pathlib.Path,
    policy_path: pathlib.Path,
    candidate_obj: dict,
    demand_obj: dict,
    rate_card_obj: dict,
    *,
    enforce_wall_clock_freshness: bool = True,
    rate_classes: dict[str, str] | None = None,
    previous_release: dict | None = None,
    bind_path: pathlib.Path | None = None,
) -> None:
    snapshot_bytes = snapshot_path.read_bytes()
    policy_bytes = policy_path.read_bytes()
    bind = validate_market_peg_bind((MARKET_PEG_BIND_PATH if bind_path is None else bind_path).read_bytes())
    engine_sha256 = sha256(OPENROUTER_PRICING_ENGINE_PATH.read_bytes())
    if engine_sha256 != OPENROUTER_PRICING_ENGINE_SHA256:
        fail("market-peg-bind: executed engine source changed after catalog-release loaded")
    if bind["engine_sha256"] != OPENROUTER_PRICING_ENGINE_SHA256:
        fail("market-peg-bind: engine_sha256 does not match the executed engine bytes")
    if bind["policy_digest"] != "sha256:" + sha256(policy_bytes):
        fail("market-peg-bind: policy_digest does not match the named policy bytes")
    try:
        snapshot = json.loads(snapshot_bytes.decode("utf-8"))
        policy = json.loads(policy_bytes.decode("utf-8"))
        rate_proposal = json.loads(rate_proposal_path.read_text(encoding="utf-8"))
        demand_proposal = json.loads(demand_proposal_path.read_text(encoding="utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        fail(f"market-peg input is not valid UTF-8 JSON: {error}")
    if not isinstance(snapshot, dict) or not isinstance(policy, dict) or not isinstance(rate_proposal, dict) or not isinstance(demand_proposal, dict):
        fail("market-peg inputs must be JSON objects")
    if snapshot.get("schema_version") != openrouter_pricing_engine.SNAPSHOT_SCHEMA_VERSION:
        fail("market-peg: snapshot schema_version must be the current retained-liquidity schema")
    if bind["content_digest"] != snapshot.get("content_digest"):
        fail("market-peg-bind: content_digest does not match the named snapshot")
    metadata = snapshot.get("source", {}).get("fetch_metadata", {}) if isinstance(snapshot.get("source"), dict) else {}
    if bind["ranking_window_end_date"] != metadata.get("ranking_window_end_date"):
        fail("market-peg-bind: ranking_window_end_date does not match the named snapshot")
    validate_market_snapshot_liquidity_replay(snapshot)
    if enforce_wall_clock_freshness:
        validate_market_snapshot_wall_clock_freshness(snapshot)
    min_targets = openrouter_pricing_engine.normalize_min_provider_targets(demand_obj)
    try:
        replayed_rate = openrouter_pricing_engine.build_proposal(
            snapshot, policy, rate_card_obj,
            now=datetime.fromisoformat(rate_proposal["generated_at"].replace("Z", "+00:00")).astimezone(timezone.utc),
        )
        replayed_demand = openrouter_pricing_engine.build_demand_proposal(
            snapshot,
            policy,
            min_provider_targets=min_targets,
            recommendable_catalog=candidate_obj,
            now=datetime.fromisoformat(rate_proposal["generated_at"].replace("Z", "+00:00")).astimezone(timezone.utc),
            current_demand=demand_obj,
        )
        derived = openrouter_pricing_engine.derived_rate_row_index(policy)
    except (openrouter_pricing_engine.EngineError, KeyError, TypeError, ValueError) as error:
        fail(f"market-peg replay failed: {error}")
    if canonical_sorted_bytes(rate_proposal) != canonical_sorted_bytes(replayed_rate):
        fail("market-peg: rate-card proposal does not equal the engine replay")
    if canonical_sorted_bytes(demand_proposal) != canonical_sorted_bytes(replayed_demand):
        fail("market-peg: demand-rank proposal does not equal the engine replay")
    # SPEC-023 §3.3.2 rules 1-2: a held key (no liquid market, unlisted, or a
    # rule 5a pin under review) carries its exact current rate as its proposed
    # rate, and a derived row carries its base's; both are checked like any
    # priced row below.
    rates_by_model = {
        row["model_id"]: row["proposed_rates"]
        for bucket in ("added", "changed", "unchanged", "held")
        for row in replayed_rate[bucket]
    }
    held_models = {row["model_id"] for row in replayed_rate["held"]}
    recommendable = {key for key, row in candidate_obj["rows"].items() if row.get("runtime_status") == "recommendable"}
    class_priced = openrouter_pricing_engine.class_priced_index(policy)
    validate_market_peg_class_priced(class_priced, rate_card_obj, rate_classes)

    def require_published_equals(key: str, published: dict | None, proposal_rates: dict) -> None:
        if published is None:
            fail(f"market-peg: row {key!r} has no published rate row")
        for field in RATE_CREDIT_FIELDS:
            if published[field] != proposal_rates[field]:
                fail(f"market-peg: rate-card row {key!r}.{field} does not match the proposal")

    for key in sorted(recommendable - set(class_priced)):
        proposal_rates = rates_by_model.get(key)
        if proposal_rates is None:
            fail(f"market-peg: recommendable row {key!r} has no replayed proposal rate")
        require_published_equals(key, resolved_rate_row(rate_card_obj["rows"], key), proposal_rates)
        replayed_row = replayed_demand["rows"].get(key)
        if replayed_row is None:
            fail(f"market-peg: recommendable row {key!r} has no replayed demand-rank row")
        for field in ("demand_weight", "rank"):
            if demand_obj["rows"][key][field] != replayed_row[field]:
                fail(f"market-peg: demand-rank row {key!r}.{field} does not match the proposal")
    for key in sorted(derived):
        proposal_rates = rates_by_model.get(key)
        if proposal_rates is None:
            fail(f"market-peg: derived rate row {key!r} has no replayed proposal rate (its base {derived[key]['base_model_id']!r} has none)")
        require_published_equals(key, rate_card_obj["rows"].get(key), proposal_rates)
    if previous_release is not None:
        # The replay runs against the release's own rate card, so a held rate
        # equals itself there; the authenticated previous release proves it is
        # the rate that was already live.
        previous_rates = previous_release["rate_card_obj"]["rows"]
        previous_demand = previous_release["demand_obj"]["rows"]
        for key in sorted(held_models):
            previous = resolved_rate_row(previous_rates, key)
            if previous is None:
                fail(f"market-peg: held row {key!r} has no rate row in the previous release")
            require_published_equals(key, resolved_rate_row(rate_card_obj["rows"], key), previous)
        # A key with no demand signal is held at min(previous weight, the
        # lowest-ranked cohort key's weight), rank null (rule 1).
        ceiling = openrouter_pricing_engine.demand_hold_ceiling(replayed_demand["rows"])
        for key in sorted(replayed_demand["rows"]):
            if openrouter_pricing_engine.snapshot_demand_rank(snapshot, policy, key) is None:
                previous = previous_demand.get(key)
                if previous is None or demand_obj["rows"][key]["demand_weight"] != min(previous["demand_weight"], ceiling):
                    fail(f"market-peg: demand-rank row {key!r} has no demand signal but its demand_weight is not min(previous release weight, lowest cohort weight)")
    if demand_obj.get("source") != replayed_demand.get("source"):
        fail("market-peg: demand-rank source does not match the OpenRouter proposal")
    # Rule 8: `default` follows the minimum-completion MAPPED row; a derived row
    # repeats its base's rates and is not a candidate.
    mapped_rates = {key: rates for key, rates in rates_by_model.items() if key not in derived}
    if not mapped_rates:
        fail("market-peg: replay produced no proposal rates")
    minimum_key = min(mapped_rates, key=lambda key: mapped_rates[key]["completion_rate_per_mtok"])
    minimum_rates = mapped_rates[minimum_key]
    for field in ("prompt_rate_per_mtok", "prompt_cache_hit_rate_per_mtok", "completion_rate_per_mtok"):
        if rate_card_obj["rows"]["default"][field] != minimum_rates[field]:
            fail(f"market-peg: rate-card default.{field} does not match the minimum-completion mapped row")


def validate_market_peg_class_priced(class_priced: dict, rate_card_obj: dict, rate_classes: dict[str, str] | None) -> None:
    """SPEC-023 §3.3.2 rule 3: a class-priced key is priced only by its declared
    §3.3.1 rate class, or by its policy `operator_rates`, so a market-pegged
    release cannot reprice it: its published row must resolve and equal them."""
    if not class_priced:
        return
    if not RATE_CARD_SOURCE_PATH.exists():
        fail(f"market-peg: class_priced_models needs {RATE_CARD_SOURCE_PATH.name} class rates")
    classes = validate_rate_card_source(RATE_CARD_SOURCE_PATH.read_bytes())["classes"]
    for key, entry in sorted(class_priced.items()):
        if rate_classes is not None and rate_classes.get(key) != entry["rate_class"]:
            fail(f"market-peg: class-priced key {key!r} rate_class {entry['rate_class']!r} does not match its artifact-feed rate_class {rate_classes.get(key)!r}")
        class_rates = classes.get(entry["rate_class"])
        if class_rates is None:
            fail(f"market-peg: class-priced key {key!r} declares {entry['rate_class']!r} but the rate-card source has no rates for it")
        if openrouter_pricing_engine.rate_row_key(rate_card_obj["rows"], key) != entry["canonical_model_id"]:
            fail(f"market-peg: class-priced key {key!r} does not resolve to its rate row {entry['canonical_model_id']!r}")
        published = rate_card_obj["rows"][entry["canonical_model_id"]]
        operator_rates = entry.get(openrouter_pricing_engine.OPERATOR_RATES_KEY)
        expected_rates = class_rates if operator_rates is None else operator_rates
        expected_name = repr(entry["rate_class"]) if operator_rates is None else "its operator"
        for field in RATE_CREDIT_FIELDS:
            if published[field] != expected_rates[field]:
                fail(f"market-peg: class-priced row {entry['canonical_model_id']!r}.{field} does not equal {expected_name} rates")


def rate_card_projection_hash(value: dict) -> str:
    def json_number(raw: int | float) -> str:
        if isinstance(raw, int):
            return str(raw)
        if raw.is_integer():
            return str(int(raw))
        return f"{raw:.15f}".rstrip("0").rstrip(".")

    default_row = value["rows"]["default"]
    parts = [
        '{"global_multiplier_ppm":',
        str(default_row["global_multiplier_ppm"]),
        ',"provider_share_bps":',
        str(default_row["provider_share_bps"]),
        ',"rows":{',
    ]
    for index, key in enumerate(sorted(value["rows"])):
        if index > 0:
            parts.append(",")
        row = value["rows"][key]
        parts.extend([
            json.dumps(key, separators=(",", ":")),
            ':{"completion_rate_per_mtok":',
            str(row["completion_rate_per_mtok"]),
            ',"global_multiplier_ppm":',
            str(row["global_multiplier_ppm"]),
            ',"prompt_cache_hit_rate_per_mtok":',
            str(row["prompt_cache_hit_rate_per_mtok"]),
            ',"prompt_rate_per_mtok":',
            str(row["prompt_rate_per_mtok"]),
            ',"provider_share_bps":',
            str(row["provider_share_bps"]),
            "}",
        ])
    parts.extend([
        '},"usd_per_million_credits":',
        json_number(value["usd_per_million_credits"]),
        "}",
    ])
    return sha256("".join(parts).encode())


def validate_rate_card(data: bytes) -> dict:
    value = strict_json(data, "rate-card")
    exact_keys(
        value,
        {"version", "policy_version", "generated_at", "usd_per_million_credits", "rows"},
        {"version", "policy_version", "generated_at", "usd_per_million_credits", "rows"},
        "rate-card",
    )
    if not isinstance(value["version"], str) or not value["version"].strip() or value["version"].strip() != value["version"]:
        fail("rate-card: version required")
    if not isinstance(value["policy_version"], str) or not value["policy_version"].strip() or value["policy_version"].strip() != value["policy_version"]:
        fail("rate-card: policy_version required")
    parse_time(value["generated_at"], "rate-card generated_at")
    usd = value["usd_per_million_credits"]
    if not isinstance(usd, (int, float)) or isinstance(usd, bool) or not math.isfinite(usd) or usd < 0:
        fail("rate-card: usd_per_million_credits must be finite and >= 0")
    rows = value["rows"]
    if not isinstance(rows, dict) or not rows:
        fail("rate-card: rows required")
    if "default" not in rows:
        fail("rate-card: default row required")
    row_fields = {
        "prompt_rate_per_mtok",
        "prompt_cache_hit_rate_per_mtok",
        "completion_rate_per_mtok",
        "provider_share_bps",
        "global_multiplier_ppm",
    }
    for key, row in rows.items():
        if key != "default":
            if not MODEL_KEY.fullmatch(key):
                fail(f"rate-card row {key}: invalid model key")
            # Same invariant as `validate_rate_card_source`, in the SHARED
            # validator so `verify-directory` and the parity gate enforce it on
            # bytes they did not generate: billing resolves exact spelling first.
            normalized = normalize_model_key(key)
            if normalized != key and not superseded_alias_row(key, row, rows):
                fail(
                    f"rate-card row {key}: must be the SPEC-005 normalized model key "
                    f"({normalized!r}); billing resolves exact spelling first"
                )
        if not isinstance(row, dict):
            fail(f"rate-card row {key}: row must be an object")
        exact_keys(row, row_fields, row_fields, f"rate-card row {key}")
        for field in ("prompt_rate_per_mtok", "prompt_cache_hit_rate_per_mtok", "completion_rate_per_mtok", "global_multiplier_ppm"):
            value_int = row[field]
            if not isinstance(value_int, int) or isinstance(value_int, bool) or value_int < 0:
                fail(f"rate-card row {key}: {field} must be >= 0")
        share = row["provider_share_bps"]
        if not isinstance(share, int) or isinstance(share, bool) or not 0 <= share <= 10000:
            fail(f"rate-card row {key}: provider_share_bps must be in [0,10000]")
    # SPEC-023 §3.3.1 rule 3: `provider_share_bps` and `global_multiplier_ppm` are
    # RELEASE-GLOBAL values materialised onto every published row, "identical
    # across every row of a release". The published feed carries them only per
    # row, so the `default` row is their in-band representation and every other
    # row MUST equal it. This lives in the shared validator, not in expansion, so
    # `verify`, `verify-directory`, and the parity gate all enforce it on bytes
    # they did not generate (a signed feed whose non-default row carries a
    # different share would otherwise verify).
    globals_row = rows["default"]
    for key in sorted(rows):
        for field in ("provider_share_bps", "global_multiplier_ppm"):
            if rows[key][field] != globals_row[field]:
                fail(
                    f"rate-card row {key}: {field}={rows[key][field]} is not the release-global "
                    f"value {globals_row[field]}; SPEC-023 §3.3.1 rule 3 requires it on every row"
                )
    expected_version = rate_card_projection_hash(value)
    if value["version"] != expected_version:
        fail(f"rate-card: version must equal projection hash {expected_version}")
    return value


def superseded_alias_row(key: str, row: object, rows: dict) -> bool:
    """True for a row an exact alias folds onto its target row at identical
    rates (#2530 5.2: `gemma-4-26b-a4b-it`). The card keeps that row for
    normalizers without the alias table (shipped CLIs, older coordinators), and
    every spelling prices the same. Only a declared exact alias qualifies, never
    an arbitrary spelling."""
    target = EXACT_MODEL_KEY_ALIASES.get(key)
    return target is not None and target in rows and rows[target] == row


def _credit_row(value: object, label: str) -> dict:
    """Validate one `rate-card-source.json` row/class body (SPEC-023 §3.3.1 rule 3).

    A source row or class carries EXACTLY the three credit-rate fields. Declaring
    `provider_share_bps` or `global_multiplier_ppm` on either is rejected here:
    those are release-global values and a per-class share is not representable in
    the coordinator billing fallback the expansion writes into.
    """
    if not isinstance(value, dict):
        fail(f"{label}: must be an object")
    exact_keys(value, set(RATE_CREDIT_FIELDS), set(RATE_CREDIT_FIELDS), label)
    for field in RATE_CREDIT_FIELDS:
        credit = value[field]
        if not isinstance(credit, int) or isinstance(credit, bool) or credit < 0:
            fail(f"{label}: {field} must be an integer >= 0")
    return value


def validate_rate_card_source(data: bytes, label: str = "rate-card-source") -> dict:
    """Validate the never-published rate-card authoring source (SPEC-023 §3.3.1 rule 3).

    The top level is the exact closed set below; `rows` and `classes` MAY be
    empty objects but MUST be present. An unknown key, a missing key, a
    wrong-typed value, an unknown `schema_version`, or a row/class entry with any
    field beyond the three credit-rate fields fails the release closed before
    signing (AC-CAT-9).
    """
    value = strict_json(data, label)
    top = {
        "schema_version", "generated_at", "policy_version", "usd_per_million_credits",
        "provider_share_bps", "global_multiplier_ppm", "rows", "classes",
    }
    exact_keys(value, top, top, label)
    if value["schema_version"] != RATE_CARD_SOURCE_SCHEMA:
        fail(f"{label}: schema_version must be {RATE_CARD_SOURCE_SCHEMA}")
    if not isinstance(value["policy_version"], str) or value["policy_version"].strip() != value["policy_version"] or not value["policy_version"]:
        fail(f"{label}: policy_version must be a non-empty trimmed string")
    parse_time(value["generated_at"], label)
    usd = value["usd_per_million_credits"]
    if not isinstance(usd, (int, float)) or isinstance(usd, bool) or not math.isfinite(usd) or usd < 0:
        fail(f"{label}: usd_per_million_credits must be finite and >= 0")
    share = value["provider_share_bps"]
    if not isinstance(share, int) or isinstance(share, bool) or not 0 <= share <= 10000:
        fail(f"{label}: provider_share_bps must be in [0,10000]")
    multiplier = value["global_multiplier_ppm"]
    if not isinstance(multiplier, int) or isinstance(multiplier, bool) or multiplier < 0:
        fail(f"{label}: global_multiplier_ppm must be an integer >= 0")
    # `global_multiplier_ppm` is already bounded to the coordinator's int64
    # domain by `strict_json`, which rejects any wider integer at parse time.
    rows = value["rows"]
    classes = value["classes"]
    if not isinstance(rows, dict) or not isinstance(classes, dict):
        fail(f"{label}: rows and classes must be objects")
    for key, row in rows.items():
        if key != "default":
            if not MODEL_KEY.fullmatch(key):
                fail(f"{label} row {key}: invalid model key")
            # §3.3.1 rule 3: `rows` maps NORMALIZED model keys. Billing resolves
            # exact spelling before `NormalizeModelKey`, so an un-normalized
            # explicit row would price one spelling of a model differently from
            # its equivalents. Requiring every key to be its own normalization
            # also makes two rows colliding under normalization unrepresentable.
            normalized = normalize_model_key(key)
            if normalized != key and not superseded_alias_row(key, row, rows):
                fail(
                    f"{label} row {key}: must be the SPEC-005 normalized model key "
                    f"({normalized!r}); billing resolves exact spelling first"
                )
        _credit_row(row, f"{label} row {key}")
    for name, entry in classes.items():
        if name not in RATE_CLASSES:
            fail(f"{label} class {name}: unknown rate_class")
        _credit_row(entry, f"{label} class {name}")
    return value


def expand_rate_card(source_obj: dict, rate_classes: dict[str, str], candidate_obj: dict) -> bytes:
    """Materialise the published §3.3 rate card from the §3.3.1 authoring source.

    `rate_classes` maps an artifact-feed model key to the `rate_class` its entry
    declares. Precedence is rule 5: an explicit source row is published verbatim
    and the class expansion for that key is discarded. Because a source row is
    schema-forced to carry all three credit fields, a partial override is not
    representable, so the rule-5 ambiguity case cannot be authored. Rule 4's
    release-global `provider_share_bps` / `global_multiplier_ppm` are materialised
    onto every published row without rounding or unit conversion.

    An explicit row resolves the same way rule 7 (and SPEC-005 §5.5 rate
    resolution) resolves one: by EXACT key first, then by `NormalizeModelKey`.
    The catalog carries both spellings — the artifact feed and candidate catalog
    key `nvidia/nemotron-3-nano-30b-a3b` is priced by the published row
    `nemotron-3-nano-30b-a3b` — so exact-key-only lookup would treat a
    fully-priced key as unpriced and demand class rates for it. Resolving through
    normalization publishes NO new row for the key: the explicit row already
    prices it, and adding a second spelling would change the published bytes.
    A declared `rate_class` whose class has no rates is therefore an error only
    when no explicit row resolves for that key.

    A class row is materialised under `NormalizeModelKey(key)`, never under the
    artifact-feed spelling: rule 4 requires the published and coordinator rows
    to carry the same normalized key, and billing resolves exact spelling BEFORE
    normalization, so a class row published under `vendor/model` would make
    `model` and `vendor/model` — one model — resolve to different rows. Two
    artifact keys that normalize to one key must declare one class; anything
    else is an authoring conflict that fails closed rather than letting sort
    order pick the price.
    """
    explicit = source_obj["rows"]
    rows: dict[str, dict] = {}
    for key in sorted(explicit):
        rows[key] = dict(explicit[key])
    class_owner: dict[str, tuple[str, str]] = {}
    for key in sorted(rate_classes):
        # Precedence is decided against the EXPLICIT rows only: a row this loop
        # materialised for an earlier spelling of the same model is not an
        # override, it is the collision the owner check below has to see.
        if key in explicit and key != "default":
            continue
        normalized = normalize_model_key(key)
        if normalized == "default":
            fail(f"rate-card expansion: model key {key!r} normalizes to the reserved row 'default'")
        if normalized in explicit:
            continue
        name = rate_classes[key]
        entry = source_obj["classes"].get(name)
        if entry is None:
            fail(
                f"rate-card expansion: model key {key!r} declares rate_class {name!r} "
                "but the rate-card source has no rates for that class, and no explicit "
                f"row resolves for it by exact key or NormalizeModelKey ({normalized!r})"
            )
        owner = class_owner.get(normalized)
        if owner is not None:
            if owner[1] != name:
                fail(
                    f"rate-card expansion: model keys {owner[0]!r} and {key!r} both normalize to "
                    f"{normalized!r} but declare rate classes {owner[1]!r} and {name!r}; one "
                    "normalized key prices one way"
                )
            continue
        class_owner[normalized] = (key, name)
        rows[normalized] = dict(entry)
    for row in rows.values():
        row["provider_share_bps"] = source_obj["provider_share_bps"]
        row["global_multiplier_ppm"] = source_obj["global_multiplier_ppm"]
    value = {
        "generated_at": source_obj["generated_at"],
        "policy_version": source_obj["policy_version"],
        "rows": rows,
        "usd_per_million_credits": source_obj["usd_per_million_credits"],
        "version": "",
    }
    value["version"] = rate_card_projection_hash(value)
    rate_card = canonical_sorted_bytes(value)
    rate_card_obj = validate_rate_card(rate_card)
    require_recommendable_rate_rows(candidate_obj, rate_card_obj)
    return rate_card


def require_recommendable_rate_rows(candidate_obj: dict, rate_card_obj: dict) -> None:
    """SPEC-023 §3.3.1 rule 7 / AC-CAT-10: every `recommendable` candidate row MUST
    resolve to a concrete published rate row by exact key or `NormalizeModelKey`.
    Reaching only the `default` row does not satisfy the authoring-time invariant.
    """
    rows = rate_card_obj["rows"]
    for key, row in sorted(candidate_obj["rows"].items()):
        if row["runtime_status"] != "recommendable":
            continue
        if key in rows and key != "default":
            key_row = rows[key]
        else:
            normalized = normalize_model_key(key)
            if normalized not in rows or normalized == "default":
                fail(
                    f"rate-card: recommendable candidate row {key!r} resolves to no rate-card "
                    f"row by exact key or NormalizeModelKey ({normalized!r}); the default row "
                    "does not satisfy SPEC-023 §3.3.1 rule 7"
                )
            key_row = rows[normalized]
        served = row.get("model_id")
        if isinstance(served, str) and served:
            served_row = resolved_rate_row(rows, served)
            if served_row is None:
                fail(
                    f"rate-card: recommendable candidate row {key!r} served model_id {served!r} "
                    "resolves to no rate-card row by exact key or NormalizeModelKey; the default "
                    "row does not satisfy SPEC-023 §3.3.1 rule 7"
                )
            if served_row != key_row:
                fail(
                    f"rate-card: recommendable candidate row {key!r} and served model_id "
                    f"{served!r} resolve to different rate-card rows"
                )


def resolved_rate_row(rows: dict, key: str) -> dict | None:
    if key in rows and key != "default":
        return rows[key]
    normalized = normalize_model_key(key)
    if normalized in rows and normalized != "default":
        return rows[normalized]
    return None


def cb_policy_tuple_sha256(
    *,
    release_id: str,
    policy_version: str,
    generated_at: str,
    expires_at: str,
    candidate_catalog_sha256: str,
    signer_key_id: str,
    entry: dict,
) -> str:
    entry_without_digest = dict(entry)
    entry_without_digest.pop("tuple_sha256", None)
    identity = {
        "schema_version": CB_POLICY_TUPLE_SCHEMA,
        "release_id": release_id,
        "policy_version": policy_version,
        "generated_at": generated_at,
        "expires_at": expires_at,
        "candidate_catalog_sha256": candidate_catalog_sha256,
        "signer_key_id": signer_key_id,
        "entry": entry_without_digest,
    }
    return sha256(CB_POLICY_TUPLE_DOMAIN + canonical_sorted_bytes(identity))


def require_short_string(value: object, label: str, *, ascii_only: bool = False) -> str:
    if not isinstance(value, str) or not 1 <= len(value.encode("utf-8")) <= 256:
        fail(f"{label}: must be a non-empty string no longer than 256 bytes")
    if value.strip() != value or any(ord(ch) < 0x20 or ord(ch) == 0x7f for ch in value):
        fail(f"{label}: must be a trimmed string without control characters")
    if ascii_only and any(not 0x21 <= ord(ch) <= 0x7e for ch in value):
        fail(f"{label}: must be visible ASCII")
    return value


def validate_cb_policy(
    data: bytes,
    candidate: bytes,
    candidate_obj: dict,
    label: str = "continuous-batching-policy",
    signer_key_id: str | None = None,
) -> dict:
    value = strict_json(data, label)
    top = {
        "schema_version", "release_id", "policy_version", "generated_at", "expires_at",
        "candidate_catalog_sha256", "signer_key_id", "entries",
    }
    exact_keys(value, top, top, label)
    if value["schema_version"] != CB_POLICY_SCHEMA:
        fail(f"{label}: schema_version must be {CB_POLICY_SCHEMA}")
    if value["release_id"] != candidate_obj["version"]:
        fail(f"{label}: release_id must match the candidate catalog version")
    if value["generated_at"] != candidate_obj["generated_at"]:
        fail(f"{label}: generated_at must match the candidate catalog release")
    if value["policy_version"] != candidate_obj["policy_version"]:
        fail(f"{label}: policy_version must match the candidate catalog policy_version")
    generated_at = parse_timestamp(value["generated_at"], f"{label}.generated_at")
    expires_at = parse_timestamp(value["expires_at"], f"{label}.expires_at")
    if generated_at >= expires_at:
        fail(f"{label}: expires_at must be after generated_at")
    if value["candidate_catalog_sha256"] != sha256(candidate):
        fail(f"{label}: candidate_catalog_sha256 does not match the candidate catalog bytes")
    require_short_string(value["signer_key_id"], f"{label}.signer_key_id", ascii_only=True)
    if signer_key_id is not None and value["signer_key_id"] != signer_key_id:
        fail(f"{label}: signer_key_id must match the authenticated sidecar signer")
    entries = value["entries"]
    if not isinstance(entries, list) or len(entries) > 10_000:
        fail(f"{label}: entries must be an array with at most 10000 items")
    entry_fields = {
        "tuple_sha256", "model_key", "model_id", "model_sha256", "tokenizer_sha256",
        "chat_template_sha256", "cache_class", "kv_dtype", "requires_moe", "hardware_class",
        "metallib_sha256", "kernel_identifier", "rollout", "cached_turns_accepted", "provenance",
    }
    provenance_fields = {
        "source", "status", "evidence_id", "package_manifest_sha256",
        "studio_campaign_sha256", "provider_cli_version", "live_executable_cdhash",
    }
    seen_tuples: set[str] = set()
    required_baseline = os.environ.get("MACPROVIDER_REQUIRED_CB_BASELINE", "")
    if required_baseline and required_baseline not in REQUIRED_CB_BASELINES:
        fail(f"{label}: unknown MACPROVIDER_REQUIRED_CB_BASELINE {required_baseline!r}")
    required_baseline_found = False
    for index, entry in enumerate(entries):
        entry_label = f"{label}.entries[{index}]"
        if not isinstance(entry, dict):
            fail(f"{entry_label}: must be an object")
        exact_keys(entry, entry_fields | CB_POLICY_OPTIONAL_ENTRY_FIELDS, entry_fields, entry_label)
        if "max_served_slots" in entry and not valid_max_served_slots(entry["max_served_slots"]):
            fail(f"{entry_label}: max_served_slots must be an integer from 1 to {CB_MAX_SERVED_SLOTS_LIMIT}")
        tuple_sha256 = entry["tuple_sha256"]
        if not isinstance(tuple_sha256, str) or not HEX64.fullmatch(tuple_sha256):
            fail(f"{entry_label}: tuple_sha256 must be lowercase 64-hex")
        expected_tuple_sha256 = cb_policy_tuple_sha256(
            release_id=value["release_id"],
            policy_version=value["policy_version"],
            generated_at=value["generated_at"],
            expires_at=value["expires_at"],
            candidate_catalog_sha256=value["candidate_catalog_sha256"],
            signer_key_id=value["signer_key_id"],
            entry=entry,
        )
        if tuple_sha256 != expected_tuple_sha256:
            fail(f"{entry_label}: tuple_sha256 does not match canonical tuple identity")
        if tuple_sha256 in seen_tuples:
            fail(f"{entry_label}: duplicate tuple_sha256")
        seen_tuples.add(tuple_sha256)
        model_key = entry["model_key"]
        if not isinstance(model_key, str) or not MODEL_KEY.fullmatch(model_key) or "//" in model_key:
            fail(f"{entry_label}: invalid model_key")
        row = candidate_obj["rows"].get(model_key)
        if row is None:
            fail(f"{entry_label}: model_key is absent from the candidate catalog")
        if entry["model_id"] != model_key:
            fail(f"{entry_label}: model_id must equal model_key for the current runtime descriptor contract")
        if entry["model_sha256"] != row.get("model_sha256"):
            fail(f"{entry_label}: model_sha256 does not match the candidate catalog row")
        if row["runtime_status"] not in {"candidate", "listed", "recommendable"}:
            fail(f"{entry_label}: runtime_status is not eligible for CB policy distribution")
        for field in ("model_id", "hardware_class", "kernel_identifier"):
            require_short_string(entry[field], f"{entry_label}.{field}")
        if entry["cache_class"] not in {"KVCacheSimple", "mixed"}:
            fail(f"{entry_label}: cache_class must be KVCacheSimple or mixed")
        if entry["kv_dtype"] not in {"fp16", "bf16"}:
            fail(f"{entry_label}: kv_dtype must be fp16 or bf16")
        for field in ("model_sha256", "tokenizer_sha256", "chat_template_sha256", "metallib_sha256"):
            if not isinstance(entry[field], str) or not HEX64.fullmatch(entry[field]):
                fail(f"{entry_label}: {field} must be lowercase 64-hex")
        for field in ("requires_moe", "cached_turns_accepted"):
            if not isinstance(entry[field], bool):
                fail(f"{entry_label}: {field} must be boolean")
        if entry["rollout"] not in {"off", "canary", "on"}:
            fail(f"{entry_label}: rollout must be off, canary, or on")
        provenance = entry["provenance"]
        if not isinstance(provenance, dict):
            fail(f"{entry_label}.provenance: must be an object")
        exact_keys(provenance, provenance_fields, provenance_fields, f"{entry_label}.provenance")
        if provenance["source"] not in CB_QUALIFIED_PROVENANCE_SOURCES:
            fail(f"{entry_label}.provenance: source is unsupported")
        if provenance["status"] != "qualified":
            fail(f"{entry_label}.provenance: status must be qualified")
        for field in ("evidence_id", "provider_cli_version"):
            require_short_string(provenance[field], f"{entry_label}.provenance.{field}")
        for field in ("package_manifest_sha256", "studio_campaign_sha256"):
            if not isinstance(provenance[field], str) or not HEX64.fullmatch(provenance[field]):
                fail(f"{entry_label}.provenance: {field} must be lowercase 64-hex")
        if not isinstance(provenance["live_executable_cdhash"], str) or not HEX40.fullmatch(provenance["live_executable_cdhash"]):
            fail(f"{entry_label}.provenance: live_executable_cdhash must be lowercase 40-hex")
        if required_baseline and all(
            entry.get(field) == expected
            for field, expected in REQUIRED_CB_BASELINES[required_baseline].items()
        ):
            if entry["rollout"] not in {"canary", "on"}:
                fail(f"{label}: required CB baseline {required_baseline} rollout must be canary or on")
            required_baseline_found = True
    if required_baseline and not required_baseline_found:
        fail(f"{label}: required CB baseline {required_baseline} is missing")
    # SPEC-023 v0.22.28: every generated, assembled or verified policy is held
    # to the consumer floor.
    require_cb_policy_consumer_floor(entries)
    return value


def require_cb_policy_consumer_floor(entries: list, floor: tuple = None) -> None:
    """SPEC-023 v0.22.28: refuse a CB entry field the consumer floor cannot read."""
    violation = _cb_baselines.cb_policy_consumer_floor_violation(entries, floor)
    if violation is not None:
        fail(f"continuous-batching-policy.{violation}")


def cb_policy_source_entries() -> list[dict]:
    if not CB_POLICY_SOURCE_PATH.exists():
        return []
    source = strict_json(CB_POLICY_SOURCE_PATH.read_bytes(), CB_POLICY_SOURCE_PATH.name)
    exact_keys(
        source,
        {"schema_version", "entries"},
        {"schema_version", "entries"},
        CB_POLICY_SOURCE_PATH.name,
    )
    if source["schema_version"] != CB_POLICY_SOURCE_SCHEMA:
        fail(f"{CB_POLICY_SOURCE_PATH.name}: unsupported schema_version")
    entries = source["entries"]
    if not isinstance(entries, list):
        fail(f"{CB_POLICY_SOURCE_PATH.name}.entries: must be an array")
    result: list[dict] = []
    for index, entry in enumerate(entries):
        if not isinstance(entry, dict):
            fail(f"{CB_POLICY_SOURCE_PATH.name}.entries[{index}]: must be an object")
        if "tuple_sha256" in entry:
            fail(
                f"{CB_POLICY_SOURCE_PATH.name}.entries[{index}]: tuple_sha256 is generated, not authored"
            )
        result.append(dict(entry))
    require_cb_cached_turns_variant_grant(result, CB_POLICY_SOURCE_PATH.name)
    # The guard's review metadata; the signed entry schema does not carry it.
    for entry in result:
        for field in CB_POLICY_SOURCE_ONLY_FIELDS:
            entry.pop(field, None)
    return result


# SPEC-038 v0.3.40 same-architecture variant. backend_family (the artifact's
# config.json model_type) and cached_turns_donor (the donor's model_key) are
# authored in the source only.
CB_POLICY_SOURCE_ONLY_FIELDS = ("backend_family", "cached_turns_donor")
# Fields an AC-26 grant does not depend on (item 3); every other field is the
# variant scope.
CB_VARIANT_IDENTITY_FIELDS = frozenset({
    "model_id", "model_key", "model_sha256", "tokenizer_sha256", "chat_template_sha256",
    "cached_turns_accepted", "provenance", *CB_POLICY_SOURCE_ONLY_FIELDS,
})
CB_AC26_EVIDENCE_ID = re.compile(r"(?:^|[-_.])ac26(?:[-_.]|$)")


def require_cb_cached_turns_variant_grant(entries: list[dict], label: str) -> None:
    """Refuse a cached-turns grant that neither its own nor a donor's AC-26 proof backs.

    A false entry is always allowed: SPEC-038 runs AC-26 leg (a) with the
    signed false entry loaded. A true entry cites an AC-26 evidence id in its
    provenance and names its backend_family. Without cached_turns_donor it is
    a donor (its own full AC-26 proof). With it, the named donor must be a
    donor in the same (variant scope, backend_family).
    """
    def variant_scope(entry: dict) -> str:
        return json.dumps(
            {k: v for k, v in entry.items() if k not in CB_VARIANT_IDENTITY_FIELDS},
            sort_keys=True,
        )

    def granted(entry: dict) -> bool:
        return entry.get("cached_turns_accepted", False) is True

    donors: dict[tuple[str, str], set[str]] = {}
    for index, entry in enumerate(entries):
        if not granted(entry):
            continue
        entry_label = f"{label}.entries[{index}]"
        family = entry.get("backend_family")
        if not isinstance(family, str) or not family:
            fail(
                f"{entry_label}: an entry with cached_turns_accepted true must name its "
                "backend_family (the artifact's config.json model_type)"
            )
        provenance = entry.get("provenance")
        evidence_id = provenance.get("evidence_id") if isinstance(provenance, dict) else None
        if not isinstance(evidence_id, str) or not CB_AC26_EVIDENCE_ID.search(evidence_id):
            fail(
                f"{entry_label}: cached_turns_accepted true needs provenance.evidence_id citing its "
                "AC-26 evidence (an 'ac26' token); see the Sticky retained-KV proof (AC-26) step of "
                "docs/runbooks/continuous-batching-enable-gate.md"
            )
        if "cached_turns_donor" not in entry:
            donors.setdefault((variant_scope(entry), family), set()).add(entry.get("model_key"))
    for index, entry in enumerate(entries):
        if not granted(entry) or "cached_turns_donor" not in entry:
            continue
        donor_key = entry["cached_turns_donor"]
        if donor_key not in donors.get((variant_scope(entry), entry["backend_family"]), set()):
            fail(
                f"{label}.entries[{index}]: {entry.get('model_key')} takes cached_turns_accepted from "
                f"{donor_key!r}, which is not a granted donor with the same CB tuple fields in backend "
                f"family {entry['backend_family']} (SPEC-038 v0.3.40 items 1-3)"
            )


CB_POLICY_STRUCTURAL_EXPIRES_AT = "9999-12-31T23:59:59Z"


def default_cb_policy(candidate: bytes, candidate_obj: dict, signer_key_id: str | None = None) -> bytes:
    signer = signer_key_id
    if signer is None:
        sidecar = STATIC_DIR / "autotune-candidates.json.sig"
        if sidecar.exists():
            signer = parse_sidecar(sidecar.read_bytes(), sidecar.name)[0]
    if signer is None:
        signer = "streamvc-autotune-static-v4"
    value: dict = {
        "candidate_catalog_sha256": sha256(candidate),
        "entries": cb_policy_source_entries(),
        # SPEC-038 v0.3.13: the CB policy only revokes and never expires;
        # expires_at stays a structural field older CLIs still parse.
        "expires_at": CB_POLICY_STRUCTURAL_EXPIRES_AT,
        "generated_at": candidate_obj["generated_at"],
        "policy_version": candidate_obj["policy_version"],
        "release_id": candidate_obj["version"],
        "schema_version": CB_POLICY_SCHEMA,
        "signer_key_id": signer,
    }
    for entry in value["entries"]:
        entry["tuple_sha256"] = cb_policy_tuple_sha256(
            release_id=value["release_id"],
            policy_version=value["policy_version"],
            generated_at=value["generated_at"],
            expires_at=value["expires_at"],
            candidate_catalog_sha256=value["candidate_catalog_sha256"],
            signer_key_id=value["signer_key_id"],
            entry=entry,
        )
    policy = canonical_sorted_bytes(value)
    validate_cb_policy(policy, candidate, candidate_obj, signer_key_id=signer)
    return policy


def parse_coordinator_rewards(text: str) -> tuple[float, float, dict[str, dict]]:
    """Read `rewards.provider_share`, `rewards.global_multiplier`, and the inline
    `rewards.rate_card` fallback rows from the committed coordinator config.

    Deliberately a narrow, fail-closed reader for exactly the block SPEC-023
    §3.3.1 rule 4 maps into, rather than a YAML dependency (this repo pins its
    dependency set) or a `sed`-shaped rewrite. Anything it does not recognise
    inside the block fails the release closed instead of being ignored.
    """
    share: str | None = None
    multiplier: str | None = None
    rows: dict[str, dict] = {}
    in_rewards = False
    in_rate_card = False
    current: str | None = None
    for raw_line in text.splitlines():
        if "\t" in raw_line:
            if raw_line.strip().startswith("#") or not raw_line.strip():
                continue
            if not in_rewards:
                # Tabs outside the block are the YAML loader's concern, not
                # this indentation parser's; do not misreport them as a
                # rewards-block defect.
                continue
            if raw_line[:1] not in (" ", "\t"):
                break  # a new top-level key ends the rewards block
            fail("coordinator.yaml: tabs are not permitted in the rewards block")
        line = re.sub(r"(?:(?<=\s)|^)#.*$", "", raw_line).rstrip()
        if not line.strip():
            continue
        indent = len(line) - len(line.lstrip(" "))
        body = line.strip()
        if indent == 0:
            if in_rewards:
                break
            in_rewards = body == "rewards:"
            continue
        if not in_rewards:
            continue
        if indent == 2:
            in_rate_card = False
            current = None
            if body == "rate_card:":
                in_rate_card = True
            elif body.startswith("provider_share:"):
                share = body.split(":", 1)[1].strip()
            elif body.startswith("global_multiplier:"):
                multiplier = body.split(":", 1)[1].strip()
            continue
        if not in_rate_card:
            continue
        if indent == 4:
            if not body.endswith(":"):
                fail(f"coordinator.yaml: unexpected rewards.rate_card entry {body!r}")
            current = body[:-1].strip().strip("\"'")
            if current in rows:
                fail(f"coordinator.yaml: duplicate rewards.rate_card row {current!r}")
            rows[current] = {}
            continue
        if indent == 6 and current is not None:
            name, _, value = body.partition(":")
            name = name.strip()
            if name not in COORDINATOR_RATE_FIELD_MAP.values():
                fail(f"coordinator.yaml: rewards.rate_card.{current}.{name} is not a credit field")
            if name in rows[current]:
                fail(f"coordinator.yaml: duplicate rewards.rate_card.{current}.{name}")
            try:
                rows[current][name] = int(value.strip())
            except ValueError:
                fail(f"coordinator.yaml: rewards.rate_card.{current}.{name} must be an integer")
            continue
        fail(f"coordinator.yaml: unexpected line in the rewards block: {raw_line.strip()!r}")
    if share is None or multiplier is None:
        fail("coordinator.yaml: rewards.provider_share and rewards.global_multiplier are required")
    try:
        return float(share), float(multiplier), rows
    except ValueError:
        fail("coordinator.yaml: rewards.provider_share and rewards.global_multiplier must be numbers")


def scaled_nonnegative_integer(raw: float, scale: int, label: str) -> int:
    """Port of Go `int64(math.Round(v * float64(scale)))` for a non-negative `v`.

    `billing.ParseShareBps` / `billing.ParseMultiplierPPM` multiply the value the
    coordinator PARSED — a binary64 — by the binary64 scale, then round half away
    from zero. Reconstructing the value's shortest decimal text and rounding a
    `Decimal` is a different computation: it answers what the operator WROTE, not
    what the coordinator computes, and the two disagree whenever the binary64
    product falls just off a half unit that the decimal text lands exactly on.
    The release gate would then accept a signed `provider_share_bps` the
    coordinator never derives, so the parity rule (§3.3.1 rule 9) would be
    enforcing the wrong integer.

    So: do exactly what Go does. `math.Round` compares the FRACTIONAL PART to one
    half; it never forms `x + 0.5`, and that distinction is not academic.
    `math.floor(x + 0.5)` answers one unit HIGH whenever the binary64 SUM rounds
    up onto the integer boundary `x` itself sits below — the value is then carried
    across on an addition's rounding error rather than on its own magnitude. The
    product `0.49999999999999994` (the largest binary64 below one half, which
    `4.9999999999999996e-05 * 10000` produces exactly) is the case: `floor(x+0.5)`
    answers 1 bps, `math.Round` answers 0, and the release gate would then accept
    a signed `provider_share_bps` settlement never derives.

    `x - math.floor(x)` is EXACT for every `0 <= x < 2**52`, so the comparison
    below is Go's semantics with no intermediate rounding at all; at or above
    2**52 every binary64 is already an integer.
    `scripts/tests/fixtures/rate_global_rounding_cases.json` pins the vectors
    IMMEDIATELY below and above the half-unit products against BOTH this port and
    the Go functions themselves.
    """
    if not isinstance(raw, (int, float)) or isinstance(raw, bool):
        fail(f"{label}: expected a finite non-negative number, got {raw!r}")
    value = float(raw)
    if not math.isfinite(value) or value < 0:
        fail(f"{label}: expected a finite non-negative number, got {raw!r}")
    scaled = value * float(scale)
    if not math.isfinite(scaled):
        fail(f"{label}: {raw!r} scaled by {scale} is not finite")
    if scaled >= 2.0 ** 52:
        rounded = int(scaled)
    else:
        truncated = math.floor(scaled)
        rounded = int(truncated) + 1 if scaled - truncated >= 0.5 else int(truncated)
    if rounded > INT64_MAX:
        # Go's float64 -> int64 conversion is implementation-defined out of
        # range; a "parity" integer wider than int64 is not what billing holds.
        fail(f"{label}: {raw!r} scaled by {scale} exceeds the coordinator int64 domain")
    return rounded


def check_rate_card_parity(rate_card_obj: dict, coordinator_text: str) -> None:
    """SPEC-023 §3.3.1 rule 9 / AC-CAT-14: generated-feed vs billing-config parity.

    The published rows and the coordinator inline fallback rows must agree
    row-for-row under the rule-4 mapping, and the release-global share/multiplier
    must equal the coordinator globals after unit conversion. Any disagreement,
    in either direction, fails the release closed before signing.
    """
    share, multiplier, coordinator_rows = parse_coordinator_rewards(coordinator_text)
    published = rate_card_obj["rows"]
    missing = sorted(set(published) - set(coordinator_rows))
    extra = sorted(set(coordinator_rows) - set(published))
    if missing:
        fail(f"rate-card parity: coordinator rewards.rate_card is missing rows {missing}")
    if extra:
        fail(f"rate-card parity: coordinator rewards.rate_card has extra rows {extra}")
    for key in sorted(published):
        coordinator_row = coordinator_rows[key]
        for field, coordinator_field in COORDINATOR_RATE_FIELD_MAP.items():
            if coordinator_field not in coordinator_row:
                fail(f"rate-card parity: coordinator rewards.rate_card.{key} is missing {coordinator_field}")
            if coordinator_row[coordinator_field] != published[key][field]:
                fail(
                    f"rate-card parity: {key}.{field}={published[key][field]} disagrees with "
                    f"coordinator rewards.rate_card.{key}.{coordinator_field}={coordinator_row[coordinator_field]}"
                )
        unknown = sorted(set(coordinator_row) - set(COORDINATOR_RATE_FIELD_MAP.values()))
        if unknown:
            fail(f"rate-card parity: coordinator rewards.rate_card.{key} carries non-credit fields {unknown}")
    # Mirrors billing.ParseShareBps / billing.ParseMultiplierPPM (round-half-away).
    # Checked on EVERY published row, not only `default`: the globals are
    # release-global (rule 3) and the coordinator holds exactly one of each, so a
    # non-default row that disagrees is a money-path divergence even though the
    # projection hash only quotes the default row's copy.
    expected_share = scaled_nonnegative_integer(share, 10000, "coordinator rewards.provider_share")
    expected_multiplier = scaled_nonnegative_integer(
        multiplier, 1000000, "coordinator rewards.global_multiplier"
    )
    for key in sorted(published):
        row = published[key]
        if row["provider_share_bps"] != expected_share:
            fail(
                f"rate-card parity: {key}.provider_share_bps={row['provider_share_bps']} disagrees "
                f"with coordinator rewards.provider_share={share}"
            )
        if row["global_multiplier_ppm"] != expected_multiplier:
            fail(
                f"rate-card parity: {key}.global_multiplier_ppm={row['global_multiplier_ppm']} disagrees "
                f"with coordinator rewards.global_multiplier={multiplier}"
            )


def coordinator_rate_card_yaml(rate_card_obj: dict) -> str:
    """Deterministic `rewards.rate_card:` block for the published rows.

    The operator pastes this into `phase4-coordinator/dist/coordinator.yaml` when
    a class expansion introduces or changes a fallback row; the rule-9 parity gate
    above then refuses to cut a release until the committed config agrees. The
    generator emits rather than rewrites because that file carries reviewed
    money-path provenance comments that a machine rewrite would destroy.
    """
    lines = ["  rate_card:"]
    for key in sorted(rate_card_obj["rows"]):
        lines.append(f"    {key}:")
        for field, coordinator_field in COORDINATOR_RATE_FIELD_MAP.items():
            lines.append(f"      {coordinator_field}: {rate_card_obj['rows'][key][field]}")
    return "\n".join(lines) + "\n"


# #1693 L1: the pricing lane replaces exactly the `rewards.rate_card` block of the
# live base yaml with the block bytes of the reviewed commit's tracked config.
# One character class refuses tabs, CR (CRLF), a BOM anywhere, every other C0/C1
# control and DEL, and the Unicode line separators: `str.splitlines` (used by
# `parse_coordinator_rewards`) and YAML disagree on those, so the pre-filter and
# the coordinator could otherwise see different line structures.
COORDINATOR_YAML_FORBIDDEN_CHARS = re.compile("[\x00-\x09\x0b-\x1f\x7f-\x9f  ﻿]")
# Inside `rewards`: anchors, aliases, tags, flow collections and block scalars.
COORDINATOR_REWARDS_FORBIDDEN_SYNTAX = frozenset("&*!{}[]|>")
SPLICE_PREFILTER_PROBE = "rewards:\n  provider_share: 0\n  global_multiplier: 0\n"


def _yaml_code(line: str) -> str:
    """The line with its comment removed (same rule as `parse_coordinator_rewards`)."""
    return re.sub(r"(?:(?<=\s)|^)#.*$", "", line).rstrip()


def _yaml_key(code: str) -> str:
    return code.partition(":")[0].strip().strip("\"'")


def coordinator_rate_card_block_span(data: bytes, label: str) -> tuple[int, int]:
    """Byte span `[start, end)` of the `rewards.rate_card` block (#1693 L1 boundary).

    Exactly one column-0 `rewards:` and exactly one `rate_card:` child. The block
    runs from the `rate_card:` line through the line before the first following
    non-blank line (comment or not) indented at or above the child indent, or to
    EOF; deeper-indented comments belong to the block and blank lines directly
    before the boundary stay outside. Anything this line-based reader cannot
    model unambiguously is refused rather than guessed; the coordinator's
    `--expect-base-equivalent` dry-load is the authoritative splice proof.
    """
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError as exc:
        fail(f"{label}: not UTF-8: {exc}")
    forbidden = COORDINATOR_YAML_FORBIDDEN_CHARS.search(text)
    if forbidden:
        line_no = text.count("\n", 0, forbidden.start()) + 1
        fail(
            f"{label}: line {line_no}: character U+{ord(forbidden.group()):04X} is refused "
            "(tabs, CR/CRLF, BOM, control characters and Unicode line separators)"
        )
    lines = text.split("\n")
    starts = [0]
    for line in lines[:-1]:
        starts.append(starts[-1] + len(line) + 1)

    def indent(line: str) -> int:
        return len(line) - len(line.lstrip(" "))

    top_keys: set[str] = set()
    last_top_bare = False
    rewards_at: list[int] = []
    for index, line in enumerate(lines):
        code = _yaml_code(line)
        if not code or indent(line) != 0:
            continue
        if code in ("---", "...") or code.startswith(("--- ", "... ", "%")):
            fail(f"{label}: line {index + 1}: multi-document markers and directives are refused")
        if code == "-" or code.startswith("- "):
            # A column-0 block-sequence entry is the value of the preceding
            # top-level key (`providers:` then `- provider_id: ...`), not a key.
            # It is only accepted under a bare `key:` (no inline value).
            if not top_keys:
                fail(f"{label}: line {index + 1}: a top-level sequence document is refused")
            if not last_top_bare:
                fail(f"{label}: line {index + 1}: a column-0 sequence entry must follow a bare top-level key")
            continue
        last_top_bare = code.endswith(":")
        key = _yaml_key(code)
        if key in top_keys:
            fail(f"{label}: line {index + 1}: duplicate top-level key {key!r}")
        top_keys.add(key)
        if key == "rewards":
            rewards_at.append(index)
    if len(rewards_at) != 1:
        fail(f"{label}: expected exactly one column-0 rewards: key, found {len(rewards_at)}")
    rewards = rewards_at[0]
    if _yaml_code(lines[rewards]) != "rewards:":
        fail(f"{label}: line {rewards + 1}: rewards must be a block mapping (`rewards:`)")

    child_indent: int | None = None
    child_keys: set[str] = set()
    rate_card_at: list[int] = []
    for index in range(rewards + 1, len(lines)):
        line = lines[index]
        code = _yaml_code(line)
        if not code:
            continue
        if indent(line) == 0:
            break
        bad = sorted(COORDINATOR_REWARDS_FORBIDDEN_SYNTAX & set(code))
        if bad:
            fail(
                f"{label}: line {index + 1}: {''.join(bad)!r} in rewards is refused "
                "(anchors, aliases, tags, flow collections, block scalars)"
            )
        if child_indent is None:
            child_indent = indent(line)
        if indent(line) < child_indent:
            fail(f"{label}: line {index + 1}: inconsistent indentation in rewards")
        if indent(line) == child_indent:
            key = _yaml_key(code)
            if key in child_keys:
                fail(f"{label}: line {index + 1}: duplicate rewards key {key!r}")
            child_keys.add(key)
            if key == "rate_card":
                rate_card_at.append(index)
    if len(rate_card_at) != 1 or child_indent is None:
        fail(f"{label}: expected exactly one rewards.rate_card child, found {len(rate_card_at)}")
    head = rate_card_at[0]
    if _yaml_code(lines[head]).strip() != "rate_card:":
        fail(f"{label}: line {head + 1}: rewards.rate_card must be a block mapping (`rate_card:`)")
    last = head
    for index in range(head + 1, len(lines)):
        line = lines[index]
        if not line.strip():
            continue
        if indent(line) <= child_indent:
            break
        last = index
    start = starts[head]
    end = starts[last] + len(lines[last]) + (1 if last < len(lines) - 1 else 0)
    return len(text[:start].encode("utf-8")), len(text[:end].encode("utf-8"))


def extract_coordinator_rate_card_block(data: bytes, label: str) -> bytes:
    """The L1 `rewards.rate_card` block bytes, pre-filtered by `parse_coordinator_rewards`.

    The rows parsed from the block alone must equal the rows parsed from the
    whole file, so a comment at or above the child indent that splits the rate
    card (leaving rows outside the extracted bytes) is refused, not truncated.
    """
    start, end = coordinator_rate_card_block_span(data, label)
    block = data[start:end]
    _, _, file_rows = parse_coordinator_rewards(data.decode("utf-8"))
    _, _, block_rows = parse_coordinator_rewards(SPLICE_PREFILTER_PROBE + block.decode("utf-8"))
    if file_rows != block_rows:
        fail(f"{label}: rewards.rate_card rows lie outside the extracted block; refusing an ambiguous boundary")
    return block


def splice_coordinator_rate_card(live: bytes, block: bytes) -> bytes:
    """Output = live prefix + `block` + live suffix, with byte identity asserted (#1693 L1)."""
    start, end = coordinator_rate_card_block_span(live, "live config")
    extract_coordinator_rate_card_block(live, "live config")
    if not block.endswith(b"\n"):
        fail("block: must end with a newline")
    prefix, suffix = live[:start], live[end:]
    output = prefix + block + suffix
    spliced = extract_coordinator_rate_card_block(output, "spliced config")
    if output[:start] != prefix or output[start + len(block):] != suffix or spliced != block:
        fail("block: does not re-extract as exactly the supplied bytes under the L1 boundary rules")
    live_share, live_multiplier, _ = parse_coordinator_rewards(live.decode("utf-8"))
    out_share, out_multiplier, rows = parse_coordinator_rewards(output.decode("utf-8"))
    if (live_share, live_multiplier) != (out_share, out_multiplier):
        fail("spliced config: rewards globals changed; the splice may replace only rewards.rate_card")
    if "default" not in rows:
        fail("block: rewards.rate_card.default is required")
    for key, row in sorted(rows.items()):
        missing = sorted(set(COORDINATOR_RATE_FIELD_MAP.values()) - set(row))
        if missing:
            fail(f"block: rewards.rate_card.{key} is missing {missing}")
    return output


def write_new_file(path: pathlib.Path, data: bytes) -> None:
    """Create `path` exclusively (never follows or replaces an existing entry), mode 0600, fsynced."""
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        view = memoryview(data)
        while view:
            view = view[os.write(fd, view):]
        os.fsync(fd)
    finally:
        os.close(fd)


def cmd_splice_coordinator_rate_card(live_config: pathlib.Path, block_path: pathlib.Path, output: pathlib.Path) -> None:
    live = live_config.read_bytes()
    block = block_path.read_bytes()
    spliced = splice_coordinator_rate_card(live, block)
    start, _ = coordinator_rate_card_block_span(live, "live config")
    write_new_file(output, spliced)
    print(json.dumps({
        "live_config_sha256": sha256(live),
        "block_sha256": sha256(block),
        "output_sha256": sha256(spliced),
        "prefix_bytes": start,
        "suffix_bytes": len(spliced) - start - len(block),
    }, sort_keys=True))


def cmd_extract_coordinator_rate_card_block(config: pathlib.Path, output: pathlib.Path | None) -> None:
    data = config.read_bytes()
    block = extract_coordinator_rate_card_block(data, str(config))
    if output is not None:
        write_new_file(output, block)
    _, _, rows = parse_coordinator_rewards(data.decode("utf-8"))
    print(json.dumps({
        "config_sha256": sha256(data),
        "block_sha256": sha256(block),
        "block_bytes": len(block),
        "rows": len(rows),
    }, sort_keys=True))


def _validate_artifact_source_ref(entry: dict, expected_kinds: frozenset[str], label: str) -> None:
    ref = entry["source_ref"]
    if not isinstance(ref, dict):
        fail(f"{label}: source_ref must be an object")
    kind = ref.get("kind")
    if kind not in expected_kinds:
        fail(
            f"{label}: runtime_format {entry['runtime_format']!r} requires "
            f"source_ref.kind in {sorted(expected_kinds)!r}, not {kind!r}"
        )
    if kind == "huggingface_revision":
        fields = {"kind", "repo_id", "revision"}
        if entry["runtime_format"] == "gguf":
            fields.add("file_path")
        exact_keys(ref, fields, fields, f"{label} source_ref")
        if not isinstance(ref["repo_id"], str) or not MODEL_ID.fullmatch(ref["repo_id"]):
            fail(f"{label}: source_ref.repo_id must be a HuggingFace repo id")
        if not isinstance(ref["revision"], str) or not HEX40.fullmatch(ref["revision"]):
            fail(f"{label}: source_ref.revision must be an immutable lowercase 40-hex commit")
        if entry["runtime_format"] == "gguf":
            file_path = ref["file_path"]
            segments = file_path.split("/") if isinstance(file_path, str) else []
            if (
                not isinstance(file_path, str)
                or len(file_path.encode("utf-8")) > 255
                or not GGUF_FILE_PATH_PATTERN.fullmatch(file_path)
                or any(segment in {".", ".."} for segment in segments)
            ):
                fail(
                    f"{label}: gguf source_ref.file_path must be at most 255 UTF-8 bytes and match "
                    "^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*\\.gguf$ with no '.' or '..' segment"
                )
    else:
        fields = {"kind", "library_tag", "digest"}
        exact_keys(ref, fields, fields, f"{label} source_ref")
        if not isinstance(ref["library_tag"], str) or not ref["library_tag"].strip():
            fail(f"{label}: source_ref.library_tag required")
        digest = ref["digest"]
        if not isinstance(digest, str) or not digest.startswith("sha256:") or not HEX64.fullmatch(digest[len("sha256:"):]):
            fail(f"{label}: source_ref.digest must be 'sha256:' plus lowercase 64-hex")
        # SPEC-023 §3.7.4: both fields describe the same GGUF bytes.
        if digest != "sha256:" + entry["hash"]:
            fail(f"{label}: gguf source_ref.digest must equal 'sha256:' + hash")


def validate_artifact_entry(entry: object, label: str, *, allow_unmeasured_size: bool) -> None:
    """Validate one `artifacts.<artifact_id>` object (SPEC-023 §3.7.3, §3.7.4).

    The field set is closed, and the four identity fields are validated as one
    closed matrix row: `runtime_format` determines the only legal
    `hash_algorithm`, `source_ref.kind`, and `allowed_runtime_sources` set. Any
    other tuple is a feed-integrity failure at generation (AC-CAT-16).
    """
    if not isinstance(entry, dict):
        fail(f"{label}: artifact entry must be an object")
    allowed = {
        "runtime_format", "quantization", "source_ref", "hash_algorithm", "hash",
        "size_bytes", "min_ram_gb", "allowed_runtime_sources", "verification_status",
        "verified_at", "notes",
    }
    exact_keys(entry, allowed, allowed - {"notes"}, label)
    runtime_format = entry["runtime_format"]
    if runtime_format not in ARTIFACT_IDENTITY_MATRIX:
        fail(f"{label}: unknown runtime_format {runtime_format!r}")
    algorithm, kinds, sources = ARTIFACT_IDENTITY_MATRIX[runtime_format]
    if entry["hash_algorithm"] != algorithm:
        fail(
            f"{label}: runtime_format {runtime_format!r} requires hash_algorithm "
            f"{algorithm!r}, not {entry['hash_algorithm']!r}"
        )
    if not isinstance(entry["quantization"], str) or not entry["quantization"].strip():
        fail(f"{label}: quantization must be a non-empty string")
    if not isinstance(entry["hash"], str) or not HEX64.fullmatch(entry["hash"]):
        fail(f"{label}: hash must be lowercase 64-hex")
    size = entry["size_bytes"]
    if size is None:
        if not allow_unmeasured_size:
            fail(f"{label}: size_bytes must be measured before the release is generated")
    elif not isinstance(size, int) or isinstance(size, bool) or size <= 0:
        fail(f"{label}: size_bytes must be an integer > 0")
    if not finite_number(entry["min_ram_gb"]) or not 0 < entry["min_ram_gb"] <= ARTIFACT_MIN_RAM_GB_MAX:
        fail(f"{label}: min_ram_gb must be a number in (0, {ARTIFACT_MIN_RAM_GB_MAX}]")
    runtime_sources = entry["allowed_runtime_sources"]
    if (
        not isinstance(runtime_sources, list)
        or not runtime_sources
        or not all(isinstance(item, str) for item in runtime_sources)
    ):
        fail(f"{label}: allowed_runtime_sources must be a non-empty array of strings")
    if len(set(runtime_sources)) != len(runtime_sources):
        fail(f"{label}: allowed_runtime_sources must not repeat an adapter")
    outside = sorted(set(runtime_sources) - sources)
    if outside:
        fail(
            f"{label}: runtime_format {runtime_format!r} may not allow runtime sources "
            f"{outside} (permitted: {sorted(sources)})"
        )
    status = entry["verification_status"]
    if status not in ARTIFACT_VERIFICATION_STATUSES:
        fail(f"{label}: invalid verification_status {status!r}")
    if status == "verified" and "openai_compatible_loopback" in runtime_sources:
        fail(f"{label}: a verified artifact may not allow openai_compatible_loopback")
    verified_at = entry["verified_at"]
    if status == "verified":
        if not isinstance(verified_at, str) or not FULL_DATE.fullmatch(verified_at):
            fail(f"{label}: verified_at must be an RFC3339 full-date (YYYY-MM-DD) when verified")
        try:
            datetime.strptime(verified_at, "%Y-%m-%d")
        except ValueError as exc:
            fail(f"{label}: verified_at is not a real date: {exc}")
    elif verified_at is not None:
        fail(f"{label}: verified_at must be null unless verification_status is 'verified'")
    if "notes" in entry and not isinstance(entry["notes"], str):
        fail(f"{label}: notes must be a string")
    _validate_artifact_source_ref(entry, kinds, label)


def validate_artifact_models(models: object, label: str, *, allow_unmeasured_size: bool) -> None:
    """Validate the shared `models` block of the artifact source and published feed."""
    # SPEC-023 §3.7.3: `models` is an object; only each model's `artifacts` is
    # non-empty. A release whose catalog has no `listed`/`recommendable` row
    # publishes an empty map (R004 binds entries to those rows only).
    if not isinstance(models, dict):
        fail(f"{label}: models must be an object")
    for model_key, entry in models.items():
        model_label = f"{label} model {model_key}"
        if not isinstance(model_key, str) or not MODEL_KEY.fullmatch(model_key) or "//" in model_key:
            fail(f"{label}: invalid model key {model_key!r}")
        if not isinstance(entry, dict):
            fail(f"{model_label}: must be an object")
        exact_keys(
            entry,
            {"rate_class", "primary_artifact_id", "artifacts"},
            {"primary_artifact_id", "artifacts"},
            model_label,
        )
        if "rate_class" in entry and entry["rate_class"] not in RATE_CLASSES:
            fail(f"{model_label}: invalid rate_class {entry['rate_class']!r}")
        artifacts = entry["artifacts"]
        if not isinstance(artifacts, dict) or not artifacts:
            fail(f"{model_label}: artifacts must be a non-empty object")
        for artifact_id, artifact in artifacts.items():
            if not isinstance(artifact_id, str) or not ARTIFACT_ID.fullmatch(artifact_id):
                fail(f"{model_label}: artifact_id {artifact_id!r} does not match ^[a-z0-9][a-z0-9-]{{0,63}}$")
            validate_artifact_entry(
                artifact,
                f"{model_label} artifact {artifact_id}",
                allow_unmeasured_size=allow_unmeasured_size,
            )
        primary_id = entry["primary_artifact_id"]
        if not isinstance(primary_id, str) or primary_id not in artifacts:
            fail(f"{model_label}: primary_artifact_id {primary_id!r} does not name an artifact of this model")
        if artifacts[primary_id]["runtime_format"] != "mlx_safetensors":
            fail(f"{model_label}: primary_artifact_id must name an mlx_safetensors artifact")


def require_unique_artifact_hashes(models: dict, label: str) -> None:
    """SPEC-023 §3.7.4 / AC-CAT-18: within one feed a `(hash_algorithm, hash)` pair
    MUST appear under exactly one model key and exactly one `artifact_id`.

    This is a NEW check that closes the opposite direction from
    `validate_candidate`'s conflicting-`model_sha256` check; neither subsumes the
    other and a release fails closed on either.
    """
    seen: dict[tuple[str, str], tuple[str, str]] = {}
    for model_key in sorted(models):
        for artifact_id in sorted(models[model_key]["artifacts"]):
            artifact = models[model_key]["artifacts"][artifact_id]
            identity = (artifact["hash_algorithm"], artifact["hash"])
            prior = seen.get(identity)
            if prior is not None:
                fail(
                    f"{label}: ({identity[0]}, {identity[1]}) appears under both "
                    f"{prior[0]}/{prior[1]} and {model_key}/{artifact_id}; one hash must "
                    "resolve to exactly one pricing identity"
                )
            seen[identity] = (model_key, artifact_id)


def require_primary_artifact_consistency(models: dict, candidate_obj: dict, label: str) -> None:
    """SPEC-023 §3.7.5 / AC-CAT-5: primary-artifact consistency with the candidate row.

    Every `listed` or `recommendable` row MUST have a model entry whose primary
    artifact is `verified` and identity-identical to that row. A `candidate` row is
    out of scope for the `verified` requirement only: its primary artifact MAY stay
    `declared`, but must still be present, `mlx_safetensors`, and identity-
    corresponding. `blocked` rows are out of scope as before.
    """
    rows = candidate_obj["rows"]
    for model_key in sorted(models):
        if model_key not in rows:
            fail(f"{label}: model key {model_key!r} is absent from the candidate catalog")
    for model_key in sorted(rows):
        row = rows[model_key]
        status = row["runtime_status"]
        if status == "blocked":
            continue
        entry = models.get(model_key)
        if entry is None:
            if status == "candidate":
                continue
            fail(f"{label}: {status} candidate row {model_key!r} has no artifact-feed model entry")
        primary = entry["artifacts"][entry["primary_artifact_id"]]
        if primary["hash"] != row.get("model_sha256"):
            fail(f"{label}: model {model_key} primary artifact hash does not equal the candidate model_sha256")
        if primary["source_ref"]["repo_id"] != row["model_id"]:
            fail(f"{label}: model {model_key} primary artifact repo_id does not equal the candidate model_id")
        if primary["source_ref"]["revision"] != row.get("model_revision"):
            fail(f"{label}: model {model_key} primary artifact revision does not equal the candidate model_revision")
        if primary["min_ram_gb"] != row["min_ram_gb"]:
            fail(f"{label}: model {model_key} primary artifact min_ram_gb does not equal the candidate min_ram_gb")
        if status != "candidate" and primary["verification_status"] != "verified":
            fail(f"{label}: {status} candidate row {model_key!r} requires a verified primary artifact")
        if status == "recommendable" and "rate_class" not in entry:
            fail(f"{label}: recommendable candidate row {model_key!r} must declare a rate_class")


def validate_artifact_source(
    data: bytes,
    candidate_obj: dict | None = None,
    label: str = "autotune-artifacts-source",
) -> dict:
    """Validate the operator-authored artifact-feed source document.

    The source carries the `models` block verbatim; the generator supplies the
    release-bound header (`version`, `release_id`, `generated_at`,
    `policy_version`, `candidate_catalog_sha256`). `size_bytes` MAY be `null` here
    to mean "the operator has not measured this artifact yet"; generation then
    fails closed rather than publishing a fabricated byte count.

    STRUCTURAL checks — schema closure, the identity-tuple matrix, artifact_id
    grammar, GGUF digest equality, global hash uniqueness — always run: they are
    properties of the document alone. Consistency with the CANDIDATE CATALOG runs
    only when `candidate_obj` is supplied, which is activation time and every
    artifact-bound cut. Pre-activation the source is committed but unpublished and
    may still carry unmeasured sizes, so an ordinary candidate-catalog change
    (adding a row, updating an identity) must not block the four-feed release it
    has always produced; that drift is caught at the release cut that would
    actually publish the feed. See `docs/runbooks/catalog-artifact-feed-release.md`.
    """
    value = strict_json(data, label)
    top = {"schema_version", "source", "models"}
    exact_keys(value, top, top, label)
    if value["schema_version"] != ARTIFACT_SOURCE_SCHEMA:
        fail(f"{label}: schema_version must be {ARTIFACT_SOURCE_SCHEMA}")
    if value["source"] != ARTIFACT_FEED_SOURCE_VALUE:
        fail(f"{label}: source must be {ARTIFACT_FEED_SOURCE_VALUE}")
    validate_artifact_models(value["models"], label, allow_unmeasured_size=True)
    require_unique_artifact_hashes(value["models"], label)
    if candidate_obj is not None:
        require_primary_artifact_consistency(value["models"], candidate_obj, label)
    return value


def build_artifact_feed(source_obj: dict, candidate: bytes, candidate_obj: dict) -> bytes:
    """Materialise the published, release-bound artifact feed from the source."""
    value = {
        "candidate_catalog_sha256": sha256(candidate),
        "generated_at": candidate_obj["generated_at"],
        "models": source_obj["models"],
        "policy_version": candidate_obj["policy_version"],
        "release_id": candidate_obj["version"],
        "source": ARTIFACT_FEED_SOURCE_VALUE,
        "version": candidate_obj["version"],
    }
    feed = canonical_sorted_bytes(value)
    validate_artifact_feed(feed, candidate, candidate_obj)
    require_feed_consumer_floor(value["models"])
    return feed


def require_feed_consumer_floor(models: dict, floor: tuple = None) -> None:
    """SPEC-023 v0.17.1: refuse to emit a tuple the consumer floor cannot read."""
    floor = ARTIFACT_FEED_CONSUMER_FLOOR if floor is None else floor
    for key, model in sorted(models.items()):
        for artifact_id, entry in sorted(model["artifacts"].items()):
            source_kind = entry["source_ref"]["kind"]
            needed = ARTIFACT_SOURCE_KIND_MIN_CONSUMER.get((entry["runtime_format"], source_kind))
            if needed is not None and floor < needed:
                fail(
                    f"models.{key}.artifacts.{artifact_id}: runtime_format {entry['runtime_format']!r} with "
                    f"source_ref.kind {source_kind!r} needs every consumer at SPEC-023 "
                    f"v{'.'.join(map(str, needed))}; the generator consumer floor is "
                    f"v{'.'.join(map(str, floor))} (raise ARTIFACT_FEED_CONSUMER_FLOOR only after the rollout)"
                )
            for source in entry["allowed_runtime_sources"]:
                needed = ARTIFACT_RUNTIME_SOURCE_MIN_CONSUMER.get(source)
                if needed is not None and floor < needed:
                    fail(
                        f"models.{key}.artifacts.{artifact_id}: allowed_runtime_sources {source!r} needs every "
                        f"consumer at SPEC-023 v{'.'.join(map(str, needed))}; the generator consumer floor is "
                        f"v{'.'.join(map(str, floor))} (raise ARTIFACT_FEED_CONSUMER_FLOOR only after the rollout)"
                    )


def validate_artifact_feed(
    data: bytes,
    candidate: bytes,
    candidate_obj: dict,
    label: str = "autotune-artifacts",
) -> dict:
    """Validate a published artifact feed against SPEC-023 §3.7.3-§3.7.5.

    Every failure here is `catalog_artifact_feed_integrity_failure` at generation:
    the release fails closed before signing and no artifact of the feed may be
    matched, priced, or settled.
    """
    value = strict_json(data, label)
    top = {
        "version", "generated_at", "policy_version", "source", "release_id",
        "candidate_catalog_sha256", "models",
    }
    exact_keys(value, top, top, label)
    if value["source"] != ARTIFACT_FEED_SOURCE_VALUE:
        fail(f"{label}: source must be {ARTIFACT_FEED_SOURCE_VALUE}")
    parse_time(value["generated_at"], label)
    if not ARTIFACT_FEED_TIMESTAMP.fullmatch(value["generated_at"]):
        fail(f"{label}: generated_at must be RFC3339 at seconds precision with an explicit timezone")
    for field in ("version", "release_id", "policy_version"):
        if not isinstance(value[field], str) or not value[field] or value[field] != value[field].strip():
            fail(f"{label}: {field} must be a non-empty trimmed string")
    for field in ("version", "release_id"):
        if value[field] != candidate_obj["version"]:
            fail(f"{label}: {field} must equal the candidate catalog version for this release")
    if value["generated_at"] != candidate_obj["generated_at"]:
        fail(f"{label}: generated_at must equal the candidate catalog generated_at")
    if value["policy_version"] != candidate_obj["policy_version"]:
        fail(f"{label}: policy_version must equal the candidate catalog policy_version")
    digest = value["candidate_catalog_sha256"]
    if not isinstance(digest, str) or not HEX64.fullmatch(digest):
        fail(f"{label}: candidate_catalog_sha256 must be lowercase 64-hex")
    if digest != sha256(candidate):
        fail(f"{label}: candidate_catalog_sha256 does not match the candidate catalog bytes")
    validate_artifact_models(value["models"], label, allow_unmeasured_size=False)
    require_unique_artifact_hashes(value["models"], label)
    require_primary_artifact_consistency(value["models"], candidate_obj, label)
    return value


def artifact_bindings(feed_obj: dict) -> list[dict]:
    """SPEC-023 §3.7.8 `artifact_bindings` wire shape.

    One element per published `(model_key, artifact_id)` pair regardless of
    `verification_status`, ordered ascending by `model_key` then `artifact_id`
    compared as UTF-8 bytes. The order is part of the wire shape, so two
    conforming generators fed one feed emit byte-identical bindings.
    """
    rows: list[dict] = []
    models = feed_obj["models"]
    for model_key in sorted(models, key=lambda key: key.encode("utf-8")):
        artifacts = models[model_key]["artifacts"]
        for artifact_id in sorted(artifacts, key=lambda key: key.encode("utf-8")):
            artifact = artifacts[artifact_id]
            rows.append({
                "artifact_id": artifact_id,
                "hash": artifact["hash"],
                "hash_algorithm": artifact["hash_algorithm"],
                "model_key": model_key,
            })
    return rows


def artifact_rate_classes(feed_obj: dict) -> dict[str, str]:
    return {
        model_key: entry["rate_class"]
        for model_key, entry in feed_obj["models"].items()
        if "rate_class" in entry
    }


def artifact_binding_history(
    releases: dict[str, dict],
    label: str = "release ledger",
) -> dict[tuple[str, str], tuple[str, str]]:
    """Reconstruct every `(model_key, artifact_id) -> (hash_algorithm, hash)`
    binding recorded across `releases`, which §3.7.8 makes the durable authority
    for the §3.7.4 cross-release rebinding check.

    Two rows recording one pair under two identities is itself a §3.7.4 violation
    — a retired `artifact_id` stays bound to its bytes forever — so this fails
    closed rather than letting a later row shadow an earlier one.
    """
    prior: dict[tuple[str, str], tuple[str, str]] = {}
    for release_id in sorted(releases):
        record = releases[release_id]
        if not isinstance(record, dict):
            continue
        for binding in record.get("artifact_bindings") or []:
            pair = (binding["model_key"], binding["artifact_id"])
            identity = (binding["hash_algorithm"], binding["hash"])
            existing = prior.get(pair)
            if existing is not None and existing != identity:
                fail(
                    f"{label}: artifact {pair[0]}/{pair[1]} is recorded with two "
                    f"different bindings across published releases "
                    f"({existing[0]}:{existing[1]} vs {identity[0]}:{identity[1]})"
                )
            prior[pair] = identity
    return prior


def require_artifact_signer_equality(
    artifact_signer: object,
    candidate_signer: object,
    label: str,
) -> None:
    """SPEC-023 §3.7.2: one release's artifact feed and candidate catalog MUST be
    signed by the SAME operator key.

    Keyring membership is not the test. During a rotation bridge more than one key
    is concurrently trusted, so two feeds can each carry a valid signature, each
    agree with its own `release.json` binding and its own ledger `signer_key_id`,
    and still bind an artifact identity authority to a catalog no single operator
    ever signed together. Every place that establishes artifact-feed authority —
    generating this release's manifest, validating any artifact-bound ledger row,
    and authenticating a previous release directory — routes through here so the
    equality is one rule with one error, not three near-copies.
    """
    if not isinstance(artifact_signer, str) or not artifact_signer:
        fail(f"{label}: the artifact feed must record a signer key ID")
    if not isinstance(candidate_signer, str) or not candidate_signer:
        fail(f"{label}: the candidate catalog must record a signer key ID")
    if artifact_signer != candidate_signer:
        fail(
            f"{label}: {ARTIFACT_FEED_NAME} signer {artifact_signer!r} must equal the "
            f"candidate-catalog signer {candidate_signer!r} for this release"
        )


def artifact_bound_row(record: object) -> bool:
    return (
        isinstance(record, dict)
        and isinstance(record.get("feeds"), dict)
        and set(record["feeds"]) in ARTIFACT_BEARING_FEED_SETS
    )


def native_mtp_bound_row(record: object) -> bool:
    return (
        isinstance(record, dict)
        and isinstance(record.get("feeds"), dict)
        and set(record["feeds"]) == NATIVE_MTP_BOUND_LEDGER_FEEDS
    )


def release_history(ledger: dict[str, dict], current_release_id: str) -> dict[str, dict]:
    """Every recorded release EXCEPT the one being generated.

    Regenerating one release_id — the idempotent re-run `resign-autotune-static.sh`
    performs before and after replacing the sidecars — must not see that
    release's own freshly written ledger row as prior history, or the second
    generation would reject its own bindings as a rebinding and no artifact-bound
    release could ever be signed.
    """
    return {
        release_id: record
        for release_id, record in ledger["releases"].items()
        if release_id != current_release_id
    }


def release_order_key(release_id: str, record: dict, label: str = "release ledger") -> tuple[datetime, str]:
    """Chronological ordering key for one ledger row.

    The INSTANT first, `release_id` only as the deterministic tie-breaker. Raw
    `generated_at` strings must never be compared: `2026-09-20T00:00:00Z` and
    `2026-09-19T23:00:00-02:00` are one hour apart in the other direction from
    their lexical order, and a fractional-second spelling reorders again. Getting
    this wrong picks the wrong "previous release" — the authority the §3.7.4
    rebinding check and the §3.7.8 intake-transition comparison both read from.
    """
    return parse_timestamp(record["generated_at"], f"{label} release {release_id}"), release_id


def latest_artifact_bound_release(releases: dict[str, dict]) -> tuple[str, dict] | None:
    """The most recently generated artifact-bound row in `releases`.

    Ordered chronologically by `generated_at` then `release_id`; because §3.7.8
    forbids reverting to a smaller feed set, this is also "the previous release"
    whenever any row is artifact-bound.
    """
    rows = [
        (release_order_key(release_id, record), release_id, record)
        for release_id, record in releases.items()
        if artifact_bound_row(record)
    ]
    if not rows:
        return None
    _, release_id, record = max(rows, key=lambda row: row[0])
    return release_id, record


def load_previous_release(
    directory: pathlib.Path,
    releases: dict[str, dict],
    keys: dict[str, bytes] | None = None,
) -> dict:
    """Authenticate the previous artifact-bound release DIRECTORY (§3.7.4 input).

    The rebinding check's prior-binding authority has to be a named, signed
    release, not raw JSON bytes an operator points at: unauthenticated previous
    feed bytes prove nothing about which release they came from, and the ledger
    row alone does not prove the operator is comparing against the right one.

    This verifies the directory's `release.json`, every static feed's digest and
    length against it, and every detached Ed25519 signature under the repo's
    TRUSTED keyring; requires each sidecar's signer to equal the signer
    `release.json` binds; requires the directory to be the release the ledger
    records as the latest artifact-bound one, with `release.json` feed bindings
    equal to that row's (which carries the per-feed versions the ledger validator
    already checked); and requires its published artifact bindings to equal that
    row's `artifact_bindings` EXACTLY — no missing pair, no extra pair, no
    differing identity.
    """
    expected = latest_artifact_bound_release(releases)
    if expected is None:
        fail(
            "--previous-release-dir was supplied but the release ledger records no "
            "earlier artifact-bound release to compare against"
        )
    expected_release_id, record = expected
    manifest_path = directory / "release.json"
    if not manifest_path.exists():
        fail(f"--previous-release-dir {directory}: missing release.json")
    previous_manifest = strict_json(manifest_path.read_bytes(), "previous release.json")
    if previous_manifest.get("release_id") != expected_release_id:
        fail(
            f"--previous-release-dir {directory}: binds release "
            f"{previous_manifest.get('release_id')!r}, but the ledger's latest artifact-bound "
            f"release is {expected_release_id!r}"
        )
    feeds = previous_manifest.get("feeds")
    if not isinstance(feeds, dict) or set(feeds) not in ARTIFACT_BEARING_FEED_SETS:
        fail(
            f"--previous-release-dir {directory}: release.json must bind the artifact-bound "
            f"six-feed set {sorted(ARTIFACT_BOUND_LEDGER_FEEDS)} (or it plus "
            f"{NATIVE_MTP_ADMISSION_FEED_NAME})"
        )
    if feeds != record["feeds"]:
        fail(
            f"--previous-release-dir {directory}: release.json feed bindings do not equal the "
            f"release-ledger row for {expected_release_id!r}"
        )
    keys = keyring() if keys is None else keys
    bodies: dict[str, bytes] = {}
    authenticated_signers: dict[str, str] = {}
    signed_names = ("autotune-candidates.json", "demand-rank.json", RATE_CARD_FEED_NAME, ARTIFACT_FEED_NAME)
    for name in signed_names:
        path = directory / name
        if not path.exists():
            fail(f"--previous-release-dir {directory}: missing {name}")
        body = path.read_bytes()
        binding = feeds[name]
        if sha256(body) != binding["sha256"] or len(body) != binding["bytes"]:
            fail(f"--previous-release-dir {directory}: {name} does not match its release.json binding")
        sidecar_path = directory / f"{name}.sig"
        if not sidecar_path.exists():
            fail(f"--previous-release-dir {directory}: missing {name}.sig")
        key_id, signature = parse_sidecar(sidecar_path.read_bytes(), sidecar_path.name)
        if key_id != binding["signer_key_id"]:
            fail(
                f"--previous-release-dir {directory}: {name}.sig is signed by {key_id!r}, not the "
                f"{binding['signer_key_id']!r} release.json binds"
            )
        public_key = keys.get(key_id)
        if public_key is None:
            fail(f"--previous-release-dir {directory}: {name}.sig key_id {key_id!r} is not trusted")
        verify_ed25519(public_key, signature, body, f"previous {name}.sig")
        bodies[name] = body
        authenticated_signers[name] = key_id
    # §3.7.2 equality over the AUTHENTICATED signers, not the recorded ones. Every
    # check above is per-feed: a directory whose artifact feed and candidate
    # catalog were signed by two different concurrently trusted keys satisfies all
    # of them and would otherwise become rebinding authority.
    require_artifact_signer_equality(
        authenticated_signers[ARTIFACT_FEED_NAME],
        authenticated_signers["autotune-candidates.json"],
        f"--previous-release-dir {directory}",
    )
    previous_candidate_obj = validate_candidate(bodies["autotune-candidates.json"])
    previous_feed_obj = validate_artifact_feed(
        bodies[ARTIFACT_FEED_NAME],
        bodies["autotune-candidates.json"],
        previous_candidate_obj,
        label="previous autotune-artifacts",
    )
    if artifact_bindings(previous_feed_obj) != record["artifact_bindings"]:
        fail(
            f"--previous-release-dir {directory}: the signed artifact feed's bindings do not "
            f"equal the release-ledger artifact_bindings for {expected_release_id!r}"
        )
    return {
        "release_id": expected_release_id,
        "feed_obj": previous_feed_obj,
        "candidate_obj": previous_candidate_obj,
        "record": record,
        # Authenticated above; a market-pegged cut proves held rows against them.
        "rate_card_obj": validate_rate_card(bodies[RATE_CARD_FEED_NAME]),
        "demand_obj": validate_demand(bodies["demand-rank.json"]),
    }


def require_no_artifact_rebinding(
    feed_obj: dict,
    history: dict[str, dict],
    previous_release: dict | None,
) -> None:
    """SPEC-023 §3.7.4 / AC-CAT-19: an `artifact_id` MUST NOT be rebound to
    different bytes, within or across releases.

    The prior-binding authority is the release ledger's history (every row EXCEPT
    the release being generated) plus the previous release's authenticated signed
    artifact feed, so the verdict is reconstructible from named release inputs.
    For the FIRST artifact-bound release there is no previous release and no
    recorded binding: every binding is new and the check passes vacuously. Once
    an EARLIER release has been recorded with the artifact-bound feed set, the
    previous signed release directory becomes a REQUIRED generator input.
    """
    prior = artifact_binding_history(history)
    if previous_release is not None:
        for binding in artifact_bindings(previous_release["feed_obj"]):
            pair = (binding["model_key"], binding["artifact_id"])
            identity = (binding["hash_algorithm"], binding["hash"])
            existing = prior.get(pair)
            if existing is not None and existing != identity:
                fail(
                    f"previous autotune-artifacts: artifact {pair[0]}/{pair[1]} disagrees with "
                    "the binding the release ledger records for it"
                )
            prior[pair] = identity
    elif prior:
        fail(
            "generate: --previous-release-dir is required once an earlier release has been "
            "recorded with the artifact-bound feed set; the previous release's signed "
            "directory is a named input to the rebinding check"
        )
    for binding in artifact_bindings(feed_obj):
        pair = (binding["model_key"], binding["artifact_id"])
        identity = (binding["hash_algorithm"], binding["hash"])
        existing = prior.get(pair)
        if existing is not None and existing != identity:
            fail(
                f"autotune-artifacts: artifact_id {pair[1]!r} of model {pair[0]!r} is rebound "
                f"from {existing[0]}:{existing[1]} to {identity[0]}:{identity[1]}; publish new "
                "bytes under a NEW artifact_id and retire the old id as blocked"
            )


def load_native_mtp_sidecar_generator():
    source = NATIVE_MTP_SIDECAR_GENERATOR_PATH.read_bytes()
    module = types.ModuleType("native_mtp_admission_sidecar")
    module.__file__ = str(NATIVE_MTP_SIDECAR_GENERATOR_PATH)
    exec(compile(source, str(NATIVE_MTP_SIDECAR_GENERATOR_PATH), "exec"), module.__dict__)
    return module


# Loaded at import, like the pricing engine: the shipped verifier bundle must
# carry the generator (scripts/catalog-verifier-bundle.txt).
NATIVE_MTP_SIDECAR_GENERATOR = load_native_mtp_sidecar_generator()


def validate_native_mtp_admission(
    sidecar: bytes,
    manifest_bytes: bytes,
    bank: bytes,
    candidate_obj: dict,
    artifact_obj: dict | None,
    signer_key_id: str | None,
    label: str = NATIVE_MTP_ADMISSION_FEED_NAME,
    require_bank_release: bool = False,
) -> dict:
    """SPEC-023 §12.5: the closed sidecar grammar (the generator's validator),
    bound to this release, its signer, its verified artifacts, and the exact
    projection-manifest and challenge-bank bytes every entry names."""
    generator = NATIVE_MTP_SIDECAR_GENERATOR
    try:
        body = generator.validate_sidecar(generator.strict_json_loads(sidecar.decode("utf-8")))
    except (generator.SidecarError, UnicodeDecodeError) as error:
        fail(f"{label}: {error}")
    if generator.canonical_bytes(body) != sidecar:
        fail(f"{label}: not canonical bytes")
    if artifact_obj is None:
        fail(f"{label}: a native-MTP admission requires the artifact-bound feed set")
    if body["release_id"] != candidate_obj["version"]:
        fail(f"{label}: release_id {body['release_id']!r} is not this release {candidate_obj['version']!r}")
    if signer_key_id is not None and body["signer_key_id"] != signer_key_id:
        fail(f"{label}: signer_key_id {body['signer_key_id']!r} is not the release signer {signer_key_id!r}")
    verified = {
        (model_key, artifact_id): artifact
        for model_key, model in artifact_obj["models"].items()
        for artifact_id, artifact in model["artifacts"].items()
    }
    for index, entry in enumerate(body["entries"]):
        entry_label = f"{label} entries[{index}]"
        artifact = verified.get((entry["model_key"], entry["artifact_id"]))
        if (
            artifact is None
            or artifact.get("verification_status") != "verified"
            or artifact["hash_algorithm"] != entry["hash_algorithm"]
            or artifact["hash"] != entry["artifact_hash"]
        ):
            fail(f"{entry_label}: does not name a verified artifact of this release's artifact feed")
        if entry["artifact_manifest_sha256"] != sha256(manifest_bytes):
            fail(f"{entry_label}: artifact_manifest_sha256 does not match {NATIVE_MTP_MANIFEST_NAME}")
        if entry["challenge_bank_sha256"] != sha256(bank):
            fail(f"{entry_label}: challenge_bank_sha256 does not match {NATIVE_MTP_BANK_NAME}")
        # The provider selects the entry's artifacts from the projection and
        # rejects the whole admission set when the projection does not name
        # exactly the sidecar's model keys (v280 shipped one model short).
        try:
            generator.read_projection(
                manifest_bytes, [item["model_key"] for item in body["entries"]], entry["model_key"]
            )
        except (generator.SidecarError, UnicodeDecodeError, ValueError) as error:
            fail(f"{entry_label}: {NATIVE_MTP_MANIFEST_NAME}: {error}")
    # The provider runs the self-test only from a bank that names the same
    # release as the admission set (ModelRuntime.loadNativeMTPSelfTestChallenge).
    # Enforced for releases cut from source; already-published directories
    # (live and rollback targets) predate the check and still verify.
    if not require_bank_release:
        return body
    try:
        bank_obj = json.loads(bank)
    except ValueError:
        fail(f"{NATIVE_MTP_BANK_NAME}: not JSON")
    if not isinstance(bank_obj, dict) or bank_obj.get("release_id") != body["release_id"]:
        fail(f"{NATIVE_MTP_BANK_NAME}: release_id {bank_obj.get('release_id') if isinstance(bank_obj, dict) else None!r} is not this release {body['release_id']!r}")
    return body


def mlx_swift_lm_pin(resolved_text: str, where: str) -> str:
    try:
        resolved = json.loads(resolved_text)
        pins = [pin for pin in resolved["pins"] if pin["identity"] == "mlx-swift-lm"]
        revision = pins[0]["state"]["revision"] if len(pins) == 1 else None
    except (ValueError, KeyError, TypeError) as error:
        fail(f"native-MTP runtime_revision: cannot read mlx-swift-lm pin from {where}: {error}")
    if not isinstance(revision, str) or re.fullmatch(r"[0-9a-f]{40}", revision) is None:
        fail(f"native-MTP runtime_revision: {where} must have exactly one valid mlx-swift-lm pin")
    return revision


def bound_release_package_resolved(source_commit: object) -> str:
    """Package.resolved at the provider release the admission is bound to.
    A commit this repository lacks, or any git failure, refuses."""
    if not isinstance(source_commit, str) or re.fullmatch(r"[0-9a-f]{40}", source_commit) is None:
        fail(f"native-MTP release input: source_commit {source_commit!r} is not a full lowercase commit id")
    try:
        shown = subprocess.run(
            ["git", "-C", str(ROOT), "show", f"{source_commit}:{PACKAGE_RESOLVED_REPO_PATH}"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired, ValueError) as error:
        fail(f"native-MTP runtime_revision: git show for bound release {source_commit} failed: {error}")
    if shown.returncode != 0:
        fail(
            f"native-MTP runtime_revision: cannot read {PACKAGE_RESOLVED_REPO_PATH} at bound release "
            f"{source_commit} (verification needs a full-history checkout): {shown.stderr.strip()}"
        )
    return shown.stdout


def require_native_mtp_runtime_pin(body: dict, source_commit: object) -> None:
    """A source-tree release must admit the runtime its bound provider
    release compiled.

    The release input binds one signed provider build (source_commit). Its
    runtime is the mlx-swift-lm pin at that commit, not at the checkout's
    HEAD: main may move the pin before the next CLI cut, and the admission
    must keep matching the binary that serves until the cut rebinds it.
    A historical signed release directory is not checked here.
    """
    revision = mlx_swift_lm_pin(
        bound_release_package_resolved(source_commit), f"Package.resolved at bound release {source_commit}"
    )
    for index, entry in enumerate(body["entries"]):
        if entry["runtime_revision"] != revision:
            fail(
                f"native-MTP entries[{index}].runtime_revision {entry['runtime_revision']!r} "
                f"differs from the bound release {source_commit} Package.resolved mlx-swift-lm pin {revision!r}"
            )


def resolve_native_mtp_admission(
    candidate_obj: dict,
    artifact_obj: dict | None,
    signer_key_id: str | None,
) -> tuple[bytes, dict, bytes, bytes] | None:
    """Build the release's native-MTP admission sidecar from the committed
    tuple input and the release input. Absent tuple input: no admission."""
    tuple_present = NATIVE_MTP_TUPLE_INPUT_PATH.exists()
    if tuple_present != NATIVE_MTP_RELEASE_INPUT_PATH.exists():
        fail(
            f"generate: {NATIVE_MTP_TUPLE_INPUT_PATH.name} and {NATIVE_MTP_RELEASE_INPUT_PATH.name} "
            "must be committed together"
        )
    if not tuple_present:
        return None
    require_native_mtp_variants_current(artifact_obj)
    generator = NATIVE_MTP_SIDECAR_GENERATOR
    try:
        sidecar = generator.build(
            generator.strict_json_loads(NATIVE_MTP_TUPLE_INPUT_PATH.read_text("utf-8")),
            generator.strict_json_loads(NATIVE_MTP_RELEASE_INPUT_PATH.read_text("utf-8")),
        )
    except generator.SidecarError as error:
        fail(f"generate: native-MTP admission: {error}")
    try:
        release_input = generator.strict_json_loads(NATIVE_MTP_RELEASE_INPUT_PATH.read_text("utf-8"))
    except (OSError, ValueError, generator.SidecarError) as error:
        fail(f"generate: cannot read {NATIVE_MTP_RELEASE_INPUT_PATH.name}: {error}")
    release_entry = release_input.get("entry") if isinstance(release_input, dict) else None
    if not isinstance(release_entry, dict):
        fail(f"generate: {NATIVE_MTP_RELEASE_INPUT_PATH.name} has no entry object")
    # source_commit selects the runtime pin; it must be the signed provider
    # build the entry binds, not a free choice.
    if release_entry.get("source_commit") != release_entry.get("provider_revision"):
        fail(f"generate: {NATIVE_MTP_RELEASE_INPUT_PATH.name} entry source_commit differs from provider_revision")
    require_native_mtp_runtime_pin(generator.strict_json_loads(sidecar.decode("utf-8")), release_entry.get("source_commit"))
    manifest_bytes = (CATALOG_DIR / NATIVE_MTP_MANIFEST_NAME).read_bytes()
    bank = (CATALOG_DIR / NATIVE_MTP_BANK_NAME).read_bytes()
    body = validate_native_mtp_admission(
        sidecar, manifest_bytes, bank, candidate_obj, artifact_obj, signer_key_id, require_bank_release=True,
    )
    return sidecar, body, manifest_bytes, bank


# SPEC-048 0.1.81: the fields a variant declares. Every other tuple field,
# every evidence digest and every bound comes from the donor's entry. The
# quantization block (0.1.103) is the variant's own: the provider recomputes
# every signed quantization field from the loaded artifact.
NATIVE_MTP_VARIANT_KEYS = {
    "model_key", "donor_model_key", "artifact_id", "artifact_hash", "tokenizer_sha256",
    "mtp_manifest_sha256", "projection_artifacts", "quantization",
}
NATIVE_MTP_VARIANT_OPTIONAL_KEYS = {"mtp_artifact_sha256", "self_check_record", "fit_evidence"}
# SPEC-048 0.1.126: a variant whose served weights exceed its donor's binds its
# own R012 fit evidence: the R015 policy and analysis of a run on the variant
# artifact, each committed under docs/evidence/ and named by SHA-256.
NATIVE_MTP_FIT_EVIDENCE_KEYS = {"policy", "analysis"}
NATIVE_MTP_FIT_EVIDENCE_DIR = "docs/evidence/"
NATIVE_MTP_R015_POLICY_SCHEMA = "macprovider.native-mtp-r015-policy.v1"
NATIVE_MTP_R015_ANALYSIS_SCHEMA = "macprovider.native-mtp-r015-analysis.v1"
NATIVE_MTP_R012_FREE_MEMORY_FLOOR = 0.1
NATIVE_MTP_R015_CELL_ID = re.compile(r"s([1-9][0-9]*)-p([1-9][0-9]*)-o([1-9][0-9]*)")
NATIVE_MTP_SELF_CHECK_RECORD_KEYS = {
    "expected_token_ids", "expected_terminal_reason", "expected_counters", "expected_committed_state_sha256",
}
# A variant must equal its donor on these tuple-class fields (adapter, quant
# kind and decode shape); its own entry copies them, so this only guards a
# hand-edited donor.
NATIVE_MTP_VARIANT_CLASS_KEYS = (
    "mtp_family_adapter", "mtp_state_class", "mtp_head_count", "proposal_depth", "cache_state_classes",
)


def _native_mtp_projection_models(manifest: dict, tuple_entries: list[dict]) -> dict:
    if manifest.get("schema_version") == NATIVE_MTP_SIDECAR_GENERATOR.PROJECTION_V2_SCHEMA:
        return dict(manifest["models"])
    keys = {entry["model_key"] for entry in tuple_entries}
    if len(keys) != 1:
        fail(f"{NATIVE_MTP_MANIFEST_NAME}: a v1 projection serves exactly one model_key")
    return {next(iter(keys)): manifest["artifacts"]}


def native_mtp_variant_artifact(artifact_obj: dict | None, model_key: str, artifact_id: str) -> dict | None:
    if artifact_obj is None:
        return None
    return ((artifact_obj.get("models") or {}).get(model_key) or {}).get("artifacts", {}).get(artifact_id)


def expand_native_mtp_variants(
    tuple_inputs: list, bank: dict, manifest: dict, variants_obj: dict, artifact_obj: dict | None = None
) -> tuple[list, dict, dict]:
    """SPEC-048 0.1.81 same-architecture variant: derive each variant's tuple
    input, self-test bank entry and projection from its donor. Pure; earlier
    output for a declared variant is replaced, so the result is a fixpoint."""
    generator = NATIVE_MTP_SIDECAR_GENERATOR
    label = NATIVE_MTP_VARIANTS_PATH.name
    exact_keys(variants_obj, {"schema_version", "variants"}, {"schema_version", "variants"}, label)
    if variants_obj["schema_version"] != NATIVE_MTP_VARIANTS_SCHEMA:
        fail(f"{label}: schema_version must be {NATIVE_MTP_VARIANTS_SCHEMA}")
    variants = variants_obj["variants"]
    if not isinstance(variants, list) or not variants:
        fail(f"{label}: variants must be a non-empty list")
    variant_keys = [v.get("model_key") if isinstance(v, dict) else None for v in variants]
    if len(set(variant_keys)) != len(variant_keys):
        fail(f"{label}: duplicate variant model_key")
    base_inputs = [item for item in tuple_inputs if item["entry"]["model_key"] not in variant_keys]
    base_bank_entries = [entry for entry in bank["entries"] if entry["model_id"] not in variant_keys]
    models = {
        key: artifacts
        for key, artifacts in _native_mtp_projection_models(manifest, [i["entry"] for i in tuple_inputs]).items()
        if key not in variant_keys
    }
    donors = {item["entry"]["model_key"]: item for item in base_inputs}
    out_inputs = list(base_inputs)
    out_bank = list(base_bank_entries)
    for index, variant in enumerate(variants):
        vlabel = f"{label} variants[{index}]"
        if not isinstance(variant, dict):
            fail(f"{vlabel}: must be an object")
        if "quantization" not in variant:
            fail(f"{vlabel}: declares no quantization block of its own; the donor's would fail the "
                 "provider's load-time quantization check")
        exact_keys(
            variant, NATIVE_MTP_VARIANT_KEYS | NATIVE_MTP_VARIANT_OPTIONAL_KEYS, NATIVE_MTP_VARIANT_KEYS, vlabel
        )
        donor_input = donors.get(variant["donor_model_key"])
        if donor_input is None:
            fail(f"{vlabel}: donor_model_key {variant['donor_model_key']!r} is not an admitted non-variant tuple")
        donor = donor_input["entry"]
        for key in ("artifact_hash", "tokenizer_sha256", "mtp_manifest_sha256", "mtp_artifact_sha256"):
            if key in variant:
                generator._str(variant[key], f"{vlabel}.{key}", generator.SHA256)
        generator._projection_artifacts(variant["projection_artifacts"], f"{vlabel}.projection_artifacts")
        generator.validate_quantization(variant["quantization"], f"{vlabel}.quantization")
        if variant["quantization"]["kind"] != donor["quantization"]["kind"]:
            fail(f"{vlabel}: quantization.kind {variant['quantization']['kind']!r} differs from the donor's "
                 f"{donor['quantization']['kind']!r}; it needs its own admission")
        entry = copy.deepcopy(donor)
        for key in ("model_key", "artifact_id", "artifact_hash", "tokenizer_sha256", "mtp_manifest_sha256"):
            entry[key] = variant[key]
        # SPEC-048 MTP-13: the variant inherits only on the donor's quantization
        # kind, read from the artifact feed and from its declared block. The
        # signed block is the declared one: group size, per-layer exceptions and
        # representation manifest are the variant artifact's, not the donor's.
        own = native_mtp_variant_artifact(artifact_obj, variant["model_key"], variant["artifact_id"])
        donor_artifact = native_mtp_variant_artifact(artifact_obj, donor["model_key"], donor["artifact_id"])
        own_kind = own.get("quantization") if own else None
        donor_kind = donor_artifact.get("quantization") if donor_artifact else None
        if not isinstance(own_kind, str) or not own_kind.strip():
            fail(f"{vlabel}: the artifact feed has no quantization kind for the variant artifact "
                 f"{variant['model_key']!r}/{variant['artifact_id']!r}")
        if own_kind != donor_kind:
            fail(f"{vlabel}: quantization kind {own_kind!r} differs from the donor's {donor_kind!r}; "
                 "it needs its own admission")
        if own.get("hash") != variant["artifact_hash"] or not HEX64.fullmatch(str(own.get("hash"))):
            fail(f"{vlabel}: artifact_hash does not match the variant artifact's feed record")
        entry["quantization"] = copy.deepcopy(variant["quantization"])
        entry["ordinary_baseline"] = {**entry["ordinary_baseline"], "artifact_hash": variant["artifact_hash"]}
        for key in NATIVE_MTP_VARIANT_CLASS_KEYS:
            if entry.get(key) != donor.get(key):
                fail(f"{vlabel}: {key} differs from the donor")
        out_inputs.append({"schema_version": donor_input["schema_version"], "entry": entry})
        donor_challenges = [
            c for c in base_bank_entries
            if c["model_id"] == donor["model_key"] and c["model_hash"] == donor["artifact_hash"]
        ]
        if len(donor_challenges) != 1:
            fail(f"{vlabel}: the donor needs exactly one self-test bank entry, found {len(donor_challenges)}")
        challenge = copy.deepcopy(donor_challenges[0])
        if "mtp_artifact_sha256" in variant:
            mtp_artifact = variant["mtp_artifact_sha256"]
        elif challenge["artifact_sha256"] == donor["artifact_hash"]:
            mtp_artifact = variant["artifact_hash"]
        else:
            fail(f"{vlabel}: the donor's drafter is a separate artifact; declare mtp_artifact_sha256")
        challenge.update({
            "challenge_id": f"{challenge['challenge_id']}-v{sha256(variant['model_key'].encode('utf-8'))[:12]}",
            "model_id": variant["model_key"],
            "model_hash": variant["artifact_hash"],
            "tokenizer_sha256": variant["tokenizer_sha256"],
            "artifact_sha256": mtp_artifact,
            "mtp_manifest_sha256": variant["mtp_manifest_sha256"],
        })
        # The donor's prompt; the variant's own MTP-16 output when recorded.
        # Without a record the donor's expectations stand: the provider's
        # on-device check does not compare them, the R033 canary does.
        record = variant.get("self_check_record")
        if record is not None:
            if not isinstance(record, dict):
                fail(f"{vlabel}.self_check_record must be an object")
            exact_keys(record, NATIVE_MTP_SELF_CHECK_RECORD_KEYS, NATIVE_MTP_SELF_CHECK_RECORD_KEYS, f"{vlabel}.self_check_record")
            tokens = record["expected_token_ids"]
            if not isinstance(tokens, list) or not all(isinstance(t, int) and not isinstance(t, bool) and t >= 0 for t in tokens):
                fail(f"{vlabel}.self_check_record.expected_token_ids must be a list of token ids")
            challenge.update({key: copy.deepcopy(record[key]) for key in NATIVE_MTP_SELF_CHECK_RECORD_KEYS})
            challenge["expected_token_id_sha256"] = sha256(("[" + ",".join(str(t) for t in tokens) + "]").encode("utf-8"))
        out_bank.append(challenge)
        models[variant["model_key"]] = variant["projection_artifacts"]
    out_bank.sort(key=lambda entry: entry["challenge_id"])
    ids = [entry["challenge_id"] for entry in out_bank]
    if len(set(ids)) != len(ids):
        fail(f"{NATIVE_MTP_BANK_NAME}: duplicate challenge_id after variant expansion")
    for challenge_id in ids:
        if len(challenge_id.encode("utf-8")) > NATIVE_MTP_CHALLENGE_ID_MAX_BYTES:
            fail(f"{NATIVE_MTP_BANK_NAME}: challenge_id {challenge_id!r} exceeds "
                 f"{NATIVE_MTP_CHALLENGE_ID_MAX_BYTES} bytes; the provider's canary cache namespace "
                 "native_mtp:<tuple sha256>:<challenge_id> must fit 128 bytes")
    out_inputs.sort(key=lambda item: item["entry"]["model_key"])
    return out_inputs, {**bank, "entries": out_bank}, json.loads(generator.build_projection(models))


def native_mtp_variant_files(artifact_obj: dict | None = None) -> dict[pathlib.Path, bytes] | None:
    """The committed native-MTP inputs as the variant declarations make them,
    or None without declarations. The release input re-binds to the new bank
    and projection bytes."""
    if not NATIVE_MTP_VARIANTS_PATH.exists():
        return None
    variants_obj = strict_json(NATIVE_MTP_VARIANTS_PATH.read_bytes(), NATIVE_MTP_VARIANTS_PATH.name)
    tuple_value = json.loads(NATIVE_MTP_TUPLE_INPUT_PATH.read_text("utf-8"))
    tuple_inputs = tuple_value if isinstance(tuple_value, list) else [tuple_value]
    bank = strict_json((CATALOG_DIR / NATIVE_MTP_BANK_NAME).read_bytes(), NATIVE_MTP_BANK_NAME)
    manifest = strict_json((CATALOG_DIR / NATIVE_MTP_MANIFEST_NAME).read_bytes(), NATIVE_MTP_MANIFEST_NAME)
    inputs, bank, manifest = expand_native_mtp_variants(
        tuple_inputs, bank, manifest, variants_obj, artifact_obj
    )
    bank_bytes = canonical_sorted_bytes(bank)
    manifest_bytes = NATIVE_MTP_SIDECAR_GENERATOR.canonical_bytes(manifest)
    release = json.loads(NATIVE_MTP_RELEASE_INPUT_PATH.read_text("utf-8"))
    release["entry"]["challenge_bank_sha256"] = sha256(bank_bytes)
    release["entry"]["artifact_manifest_sha256"] = sha256(manifest_bytes)
    return {
        NATIVE_MTP_TUPLE_INPUT_PATH: (json.dumps(inputs, indent=2, sort_keys=True) + "\n").encode("utf-8"),
        CATALOG_DIR / NATIVE_MTP_BANK_NAME: bank_bytes,
        CATALOG_DIR / NATIVE_MTP_MANIFEST_NAME: manifest_bytes,
        NATIVE_MTP_RELEASE_INPUT_PATH: (json.dumps(release, indent=2, sort_keys=True) + "\n").encode("utf-8"),
    }


def cmd_native_mtp_variants() -> None:
    artifact_obj = json.loads(ARTIFACT_SOURCE_PATH.read_bytes()) if ARTIFACT_SOURCE_PATH.exists() else None
    files = native_mtp_variant_files(artifact_obj)
    if files is None:
        fail(f"native-mtp-variants: {NATIVE_MTP_VARIANTS_PATH.name} is absent")
    for path, data in files.items():
        path.write_bytes(data)
    print(f"catalog-release: native-MTP variants expanded into {', '.join(sorted(p.name for p in files))}")


NATIVE_MTP_SELF_CHECK_EVENT = re.compile(
    r"event=native_mtp_self_check_record challenge_id=(\S+) record=(\{.*\})\s*$"
)


def bind_native_mtp_self_check_record(model_key: str, source: pathlib.Path,
                                      variants_path: pathlib.Path = NATIVE_MTP_VARIANTS_PATH,
                                      bank_path: pathlib.Path = CATALOG_DIR / NATIVE_MTP_BANK_NAME) -> str:
    """SPEC-048 MTP-16: bind a variant's captured on-device self-check output
    as its `self_check_record`. SOURCE is the provider log (or a lab job log)
    holding exactly one `event=native_mtp_self_check_record` line for the
    variant's expanded challenge, or the job's JSON `{"challenge_id", "record"}`.
    Returns the bound challenge id; the caller re-expands the variants."""
    label = f"bind-native-mtp-self-check-record {model_key!r}"
    text = source.read_text("utf-8")
    found = []
    try:
        body = json.loads(text)
    except ValueError:
        body = None
    if isinstance(body, dict) and set(body) == {"challenge_id", "record"}:
        found.append((body["challenge_id"], body["record"]))
    else:
        for line in text.splitlines():
            match = NATIVE_MTP_SELF_CHECK_EVENT.search(line)
            if match:
                found.append((match.group(1), strict_json(match.group(2).encode("utf-8"), label)))
    bank = strict_json(bank_path.read_bytes(), bank_path.name)
    challenges = [c["challenge_id"] for c in bank.get("entries", []) if c.get("model_id") == model_key]
    if len(challenges) != 1:
        fail(f"{label}: the expanded self-test bank needs exactly one challenge for it, found {len(challenges)}")
    found = [(cid, record) for cid, record in found if cid == challenges[0]]
    if len(found) != 1:
        fail(f"{label}: {source} must hold exactly one self-check record for challenge "
             f"{challenges[0]!r}, found {len(found)}")
    record = found[0][1]
    if not isinstance(record, dict):
        fail(f"{label}: the record must be an object")
    exact_keys(record, NATIVE_MTP_SELF_CHECK_RECORD_KEYS, NATIVE_MTP_SELF_CHECK_RECORD_KEYS, label)
    tokens = record["expected_token_ids"]
    if (not isinstance(tokens, list) or not tokens
            or not all(isinstance(t, int) and not isinstance(t, bool) and t >= 0 for t in tokens)):
        fail(f"{label}: expected_token_ids must be a non-empty list of token ids")
    if not isinstance(record["expected_committed_state_sha256"], str) or not HEX64.fullmatch(
            record["expected_committed_state_sha256"]):
        fail(f"{label}: expected_committed_state_sha256 must be a lowercase SHA-256")
    variants_obj = strict_json(variants_path.read_bytes(), variants_path.name)
    matches = [v for v in variants_obj.get("variants", []) if v.get("model_key") == model_key]
    if len(matches) != 1:
        fail(f"{label}: {variants_path.name} declares {len(matches)} variants with that model_key")
    matches[0]["self_check_record"] = copy.deepcopy(record)
    variants_path.write_bytes((json.dumps(variants_obj, indent=2, sort_keys=True, ensure_ascii=False) + "\n")
                              .encode("utf-8"))
    return challenges[0]


def native_mtp_weight_bytes(artifact_obj: dict, model_key: str, artifact_id: str,
                            manifests_dir: pathlib.Path = SNAPSHOT_MANIFESTS_DIR) -> int:
    """The served weight bytes of a feed artifact: the `.safetensors` sizes in
    its committed snapshot manifest. The manifest's SHA-256 must be the feed's
    artifact hash, so the file list is the one the provider verifies."""
    label = f"native-MTP weight bytes {model_key!r}/{artifact_id!r}"
    artifact = native_mtp_variant_artifact(artifact_obj, model_key, artifact_id)
    if artifact is None or not HEX64.fullmatch(str(artifact.get("hash"))):
        fail(f"{label}: the artifact feed has no hash for it")
    path = manifests_dir / f"{artifact['hash']}.manifest"
    if not path.is_file():
        fail(f"{label}: R012 needs its snapshot manifest {path.name} in {manifests_dir.name}/")
    data = path.read_bytes()
    if sha256(data) != artifact["hash"]:
        fail(f"{label}: {path.name} does not hash to the feed's artifact hash")
    lines = data.decode("utf-8").split("\n")
    if len(lines) < 4 or lines[-1] != "" or (len(lines) - 1) % 3:
        fail(f"{label}: {path.name} is not snapshot-manifest.v1 bytes")
    total, paths = 0, []
    for i in range(0, len(lines) - 1, 3):
        rel, size, digest = lines[i:i + 3]
        if not rel or not size.isdigit() or not HEX64.fullmatch(digest):
            fail(f"{label}: {path.name} has a malformed record at line {i + 1}")
        paths.append(rel)
        if rel.endswith(".safetensors"):
            total += int(size)
    if paths != sorted(set(paths)):
        fail(f"{label}: {path.name} paths are not sorted and unique")
    if total == 0:
        fail(f"{label}: {path.name} lists no .safetensors weights")
    return total


def _native_mtp_fit_evidence_file(ref: object, label: str, evidence_root: pathlib.Path) -> dict:
    if not isinstance(ref, dict):
        fail(f"{label} must be an object")
    exact_keys(ref, {"path", "sha256"}, {"path", "sha256"}, label)
    path, digest = ref["path"], ref["sha256"]
    if not isinstance(digest, str) or not HEX64.fullmatch(digest):
        fail(f"{label}.sha256 must be a lowercase SHA-256")
    parts = pathlib.PurePosixPath(path).parts if isinstance(path, str) else ()
    if (not isinstance(path, str) or not path.startswith(NATIVE_MTP_FIT_EVIDENCE_DIR) or not path.endswith(".json")
            or path.startswith("/") or "\\" in path or "//" in path
            or any(part in ("", ".", "..") for part in parts)):
        fail(f"{label}.path must be a .json file under {NATIVE_MTP_FIT_EVIDENCE_DIR}")
    # Resolve strictly: no component may be a symlink, and the resolved file
    # must sit inside the repository's evidence directory.
    current = evidence_root
    for part in parts:
        current = current / part
        if current.is_symlink():
            fail(f"{label}: {path} has a symlinked component {part!r}")
    file_path = evidence_root / path
    if not file_path.is_file():
        fail(f"{label}: {path} is not a committed file")
    evidence_dir = (evidence_root / NATIVE_MTP_FIT_EVIDENCE_DIR).resolve()
    resolved = file_path.resolve(strict=True)
    if not resolved.is_relative_to(evidence_dir):
        fail(f"{label}: {path} resolves outside {NATIVE_MTP_FIT_EVIDENCE_DIR}")
    data = resolved.read_bytes()
    if sha256(data) != digest:
        fail(f"{label}: {path} does not hash to {digest}")
    body = strict_json(data, label)
    if not isinstance(body, dict):
        fail(f"{label}: {path} must hold a JSON object")
    return body


def _native_mtp_fit_number(value: object) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _native_mtp_fit_int(value: object) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def require_native_mtp_variant_fit_evidence(variant: dict, donor: dict, label: str,
                                            evidence_root: pathlib.Path = ROOT) -> None:
    """SPEC-048 0.1.126 R012 own fit evidence: an R015 run on the variant's own
    target, MTP head and tokenizer, on the donor's hardware RAM, that ran a cell
    at the donor's prompt bound, a cell at the donor's qualified slots and the
    full sustained run, and measured no memory failure, no hard failure and at
    least the 10% free-memory floor in every cell."""
    evidence = variant.get("fit_evidence")
    if not isinstance(evidence, dict):
        fail(f"{label}.fit_evidence must be an object")
    exact_keys(evidence, NATIVE_MTP_FIT_EVIDENCE_KEYS, NATIVE_MTP_FIT_EVIDENCE_KEYS, f"{label}.fit_evidence")
    policy = _native_mtp_fit_evidence_file(evidence["policy"], f"{label}.fit_evidence.policy", evidence_root)
    analysis = _native_mtp_fit_evidence_file(evidence["analysis"], f"{label}.fit_evidence.analysis", evidence_root)
    plabel, alabel = f"{label}.fit_evidence.policy", f"{label}.fit_evidence.analysis"
    if policy.get("schema") != NATIVE_MTP_R015_POLICY_SCHEMA:
        fail(f"{plabel}: schema must be {NATIVE_MTP_R015_POLICY_SCHEMA}")
    if policy.get("target_sha256") != variant["artifact_hash"]:
        fail(f"{plabel}: target_sha256 does not name the variant's artifact_hash")
    if policy.get("model_id") != variant["model_key"]:
        fail(f"{plabel}: model_id does not name the variant's model_key")
    mtp_head = variant.get("mtp_artifact_sha256")
    if not isinstance(mtp_head, str) or not HEX64.fullmatch(mtp_head):
        fail(f"{label}: a variant with fit_evidence must declare a hex mtp_artifact_sha256")
    if policy.get("mtp_sha256") != mtp_head:
        fail(f"{plabel}: mtp_sha256 does not name the variant's mtp_artifact_sha256")
    if policy.get("tokenizer_sha256") != variant.get("tokenizer_sha256"):
        fail(f"{plabel}: tokenizer_sha256 does not name the variant's tokenizer_sha256")
    ram_gb, ram_bytes = policy.get("ram_gb"), donor.get("ram_bytes")
    if not _native_mtp_fit_int(ram_gb) or not _native_mtp_fit_int(ram_bytes) or ram_gb * 2**30 != ram_bytes:
        fail(f"{plabel}: ram_gb {ram_gb!r} does not match the tuple's ram_bytes {ram_bytes!r}")
    prompt_bound = donor.get("max_prompt_tokens")
    if not _native_mtp_fit_int(prompt_bound) or prompt_bound <= 0:
        fail(f"{label}: the donor has no max_prompt_tokens bound for own fit evidence to cover")
    measured_bound = policy.get("maximum_prompt_tokens")
    if not _native_mtp_fit_int(measured_bound) or measured_bound < prompt_bound:
        fail(f"{plabel}: maximum_prompt_tokens {measured_bound!r} is below the donor's "
             f"max_prompt_tokens {prompt_bound}")
    qualified_slots = donor.get("qualified_slots")
    if not _native_mtp_fit_int(qualified_slots) or qualified_slots <= 0:
        fail(f"{label}: the donor has no qualified_slots for own fit evidence to cover")
    sustained_seconds = policy.get("sustained_seconds")
    if not _native_mtp_fit_number(sustained_seconds) or sustained_seconds <= 0:
        fail(f"{plabel}: sustained_seconds {sustained_seconds!r} must be a positive number")
    floor = (policy.get("thresholds") or {}).get("min_available_memory_fraction")
    if not _native_mtp_fit_number(floor) or floor < NATIVE_MTP_R012_FREE_MEMORY_FLOOR:
        fail(f"{plabel}: min_available_memory_fraction {floor!r} is below the R012 "
             f"{NATIVE_MTP_R012_FREE_MEMORY_FLOOR} free-memory floor")
    if analysis.get("schema") != NATIVE_MTP_R015_ANALYSIS_SCHEMA:
        fail(f"{alabel}: schema must be {NATIVE_MTP_R015_ANALYSIS_SCHEMA}")
    if analysis.get("policy_sha256") != evidence["policy"]["sha256"]:
        fail(f"{alabel}: policy_sha256 does not name the bound policy")
    cells = analysis.get("cells")
    if not isinstance(cells, list) or not cells or not all(isinstance(c, dict) for c in cells):
        fail(f"{alabel}: cells must be a non-empty list of objects")
    shapes = {}
    for cell in cells:
        cell_id = cell.get("cell_id")
        match = NATIVE_MTP_R015_CELL_ID.fullmatch(cell_id) if isinstance(cell_id, str) else None
        if match is None or cell_id in shapes:
            fail(f"{alabel}: cell_id {cell_id!r} must be a unique s<slots>-p<prompt>-o<output> id")
        shapes[cell_id] = (int(match.group(1)), int(match.group(2)))
        if cell.get("memory_failures") != []:
            fail(f"{alabel}: cell {cell_id!r} records memory failures {cell.get('memory_failures')!r}")
        if cell.get("hard_failures") != []:
            fail(f"{alabel}: cell {cell_id!r} records hard failures {cell.get('hard_failures')!r}")
        measured = cell.get("min_available_memory_fraction")
        if not _native_mtp_fit_number(measured) or measured < NATIVE_MTP_R012_FREE_MEMORY_FLOOR:
            fail(f"{alabel}: cell {cell_id!r} measured min_available_memory_fraction {measured!r} is below the "
                 f"R012 {NATIVE_MTP_R012_FREE_MEMORY_FLOOR} free-memory floor")
        runs = cell.get("sustained_runs", 0)
        if not _native_mtp_fit_int(runs) or runs < 0:
            fail(f"{alabel}: cell {cell_id!r} sustained_runs {runs!r} must be a non-negative integer")
        if runs > 0:
            sustained = cell.get("sustained_min_available_memory_fraction")
            if not _native_mtp_fit_number(sustained) or sustained < NATIVE_MTP_R012_FREE_MEMORY_FLOOR:
                fail(f"{alabel}: cell {cell_id!r} sustained min_available_memory_fraction {sustained!r} is below "
                     f"the R012 {NATIVE_MTP_R012_FREE_MEMORY_FLOOR} free-memory floor")
    if not any(prompt >= prompt_bound for _, prompt in shapes.values()):
        fail(f"{alabel}: no cell ran at the donor's max_prompt_tokens {prompt_bound}")
    if not any(slots >= qualified_slots for slots, _ in shapes.values()):
        fail(f"{alabel}: no cell ran at the donor's qualified_slots {qualified_slots}")
    sustained_id = policy.get("sustained_cell_id")
    sustained_cell = next((c for c in cells if c.get("cell_id") == sustained_id), None)
    if sustained_cell is None:
        fail(f"{alabel}: the policy's sustained cell {sustained_id!r} has no analysed cell")
    duration = sustained_cell.get("sustained_duration_seconds")
    if (not _native_mtp_fit_number(duration) or duration < sustained_seconds
            or not _native_mtp_fit_int(sustained_cell.get("sustained_runs")) or sustained_cell["sustained_runs"] <= 0):
        fail(f"{alabel}: the sustained cell {sustained_id!r} ran {duration!r} s, short of the policy's "
             f"sustained_seconds {sustained_seconds}")


def require_native_mtp_variant_weight_fit(variants: list, donors: dict, artifact_obj: dict,
                                          manifests_dir: pathlib.Path = SNAPSHOT_MANIFESTS_DIR,
                                          evidence_root: pathlib.Path = ROOT) -> None:
    """R012 (SPEC-048 0.1.103): a variant's served weights are no larger than
    its donor's, so the donor's fit evidence covers it. Non-weight snapshot
    files (GGUF, mmproj, docs) are not loaded and do not count. A larger
    variant passes only on its own bound fit evidence (0.1.126); declared
    evidence is checked whether or not it is needed."""
    for variant in variants:
        donor = donors[variant["donor_model_key"]]
        label = f"generate: native-MTP variant {variant['model_key']!r}"
        own = native_mtp_weight_bytes(artifact_obj, variant["model_key"], variant["artifact_id"], manifests_dir)
        donor_bytes = native_mtp_weight_bytes(artifact_obj, donor["model_key"], donor["artifact_id"], manifests_dir)
        if "fit_evidence" in variant:
            require_native_mtp_variant_fit_evidence(variant, donor, label, evidence_root)
        elif own > donor_bytes:
            fail(f"{label}: R012 served weight bytes {own} exceed "
                 f"its donor's {donor_bytes}; it needs its own fit evidence")


def require_native_mtp_variants_current(artifact_obj: dict | None) -> None:
    """generate: the committed inputs equal the variant expansion, and each
    variant passes the computed R012 weight-size check: its served weights
    are no larger than its donor's, so the donor's fit evidence covers it."""
    files = native_mtp_variant_files(artifact_obj)
    if files is None:
        return
    for path, data in files.items():
        if path.read_bytes() != data:
            fail(f"generate: {path.name} is stale against {NATIVE_MTP_VARIANTS_PATH.name}; run "
                 "`catalog-release.py native-mtp-variants`")
    if artifact_obj is None:
        fail("generate: a native-MTP variant requires the artifact-bound feed set")
    variants = strict_json(NATIVE_MTP_VARIANTS_PATH.read_bytes(), NATIVE_MTP_VARIANTS_PATH.name)["variants"]
    donors = {i["entry"]["model_key"]: i["entry"] for i in json.loads(files[NATIVE_MTP_TUPLE_INPUT_PATH])}
    require_native_mtp_variant_weight_fit(variants, donors, artifact_obj)


def verify_native_mtp_bank_signature(directory: pathlib.Path, bank: bytes, body: dict, keys: dict[str, bytes]) -> None:
    sidecar_path = directory / f"{NATIVE_MTP_BANK_NAME}.sig"
    key_id, signature = parse_sidecar(sidecar_path.read_bytes(), sidecar_path.name)
    if key_id != body["challenge_bank_signer_key_id"]:
        fail(f"{sidecar_path.name}: key_id {key_id!r} is not the sidecar challenge_bank_signer_key_id")
    public_key = keys.get(key_id)
    if public_key is None:
        fail(f"{sidecar_path.name}: unknown or retired key_id {key_id}")
    verify_ed25519(public_key, signature, bank, sidecar_path.name)


def manifest(
    candidate: bytes,
    demand: bytes,
    rate_card: bytes,
    cb_policy: bytes,
    candidate_obj: dict,
    demand_obj: dict,
    rate_card_obj: dict,
    cb_policy_obj: dict,
    sidecar_directory: pathlib.Path = STATIC_DIR,
    signer_key_id: str | None = None,
    tier2: bytes | None = None,
    tier2_obj: dict | None = None,
    tier2_signer_key_id: str | None = None,
    artifacts: bytes | None = None,
    artifact_obj: dict | None = None,
    native_mtp: bytes | None = None,
    native_mtp_obj: dict | None = None,
) -> bytes:
    validate_release_inputs(candidate_obj, demand_obj, rate_card_obj)
    validate_cb_policy(cb_policy, candidate, candidate_obj)
    static_feed_names = ["autotune-candidates.json", "demand-rank.json", RATE_CARD_FEED_NAME, CB_POLICY_FEED_NAME]
    if artifacts is not None:
        static_feed_names.append(ARTIFACT_FEED_NAME)
    if native_mtp is not None:
        if artifacts is None or native_mtp_obj is None:
            fail("manifest: a native-MTP admission requires the artifact feed and its parsed body")
        static_feed_names.append(NATIVE_MTP_ADMISSION_FEED_NAME)
    signer_ids = {}
    if signer_key_id is not None:
        signer_ids = {name: signer_key_id for name in static_feed_names}
    else:
        for name in static_feed_names:
            sidecar_path = sidecar_directory / f"{name}.sig"
            if sidecar_path.exists():
                signer_ids[name] = parse_sidecar(sidecar_path.read_bytes(), sidecar_path.name)[0]
    if artifacts is not None:
        # SPEC-023 §3.7.2 signer-identity equality is a CHECKED equality, not an
        # assumption (AC-CAT-1).
        artifact_signer = signer_ids.get(ARTIFACT_FEED_NAME)
        candidate_signer = signer_ids.get("autotune-candidates.json")
        if artifact_signer is None or candidate_signer is None:
            fail("manifest: the artifact feed and the candidate catalog must both be signed before binding")
        require_artifact_signer_equality(artifact_signer, candidate_signer, "manifest")
    cb_policy_signer = signer_ids.get(CB_POLICY_FEED_NAME)
    candidate_signer = signer_ids.get("autotune-candidates.json")
    if cb_policy_signer is None or candidate_signer is None:
        fail("manifest: the CB policy and the candidate catalog must both be signed before binding")
    require_artifact_signer_equality(cb_policy_signer, candidate_signer, "manifest")
    validate_cb_policy(cb_policy, candidate, candidate_obj, signer_key_id=cb_policy_signer)
    feeds = {
        "autotune-candidates.json": {
            "sha256": sha256(candidate), "bytes": len(candidate), "version": candidate_obj["version"],
            "signer_key_id": signer_ids.get("autotune-candidates.json"),
        },
        "demand-rank.json": {
            "sha256": sha256(demand), "bytes": len(demand), "version": demand_obj["version"],
            "signer_key_id": signer_ids.get("demand-rank.json"),
        },
        RATE_CARD_FEED_NAME: {
            "sha256": sha256(rate_card), "bytes": len(rate_card), "version": rate_card_obj["version"],
            "signer_key_id": signer_ids.get(RATE_CARD_FEED_NAME),
        },
        CB_POLICY_FEED_NAME: {
            "sha256": sha256(cb_policy), "bytes": len(cb_policy), "version": cb_policy_obj["release_id"],
            "signer_key_id": signer_ids.get(CB_POLICY_FEED_NAME),
        },
    }
    if tier2 is not None:
        if tier2_obj is None:
            fail("manifest: tier2 bytes provided without a parsed tier2_obj")
        if not tier2_signer_key_id:
            fail("manifest: tier2 bytes provided without an authenticated tier2_signer_key_id")
        # Tier-2 is versioned by its own catalog_id, not the autotune release
        # train, so it is bound as a feed member without claiming release_id
        # identity (#608 Partial: ledger feed membership). `signer_key_id`
        # comes from the caller's authentication result (verify_tier2_signature),
        # NOT from tier2_obj["signature"]["key_id"]: that field is metadata
        # alongside the signature, not part of the signed canonical body in
        # sign-catalog.go, so it is not itself authenticated (#608 audit).
        feeds[TIER2_CATALOG_FEED_NAME] = {
            "sha256": sha256(tier2), "bytes": len(tier2), "version": tier2_obj["catalog_id"],
            "signer_key_id": tier2_signer_key_id,
        }
    if artifacts is not None:
        if artifact_obj is None:
            fail("manifest: artifact feed bytes provided without a parsed artifact_obj")
        # Release-train versioned like the candidate and demand feeds (§3.7.8).
        feeds[ARTIFACT_FEED_NAME] = {
            "sha256": sha256(artifacts), "bytes": len(artifacts), "version": artifact_obj["version"],
            "signer_key_id": signer_ids.get(ARTIFACT_FEED_NAME),
        }
    if native_mtp is not None:
        # SPEC-023 §12.5: the sidecar signer equals the candidate signer and
        # the body's own signer_key_id; version is the release id.
        native_signer = signer_ids.get(NATIVE_MTP_ADMISSION_FEED_NAME)
        if native_signer is None:
            fail("manifest: the native-MTP admission sidecar must be signed before binding")
        require_artifact_signer_equality(native_signer, signer_ids.get("autotune-candidates.json"), "manifest")
        if native_mtp_obj["signer_key_id"] != native_signer:
            fail("manifest: native-MTP admission body signer_key_id differs from its signature key_id")
        feeds[NATIVE_MTP_ADMISSION_FEED_NAME] = {
            "sha256": sha256(native_mtp), "bytes": len(native_mtp), "version": native_mtp_obj["release_id"],
            "signer_key_id": native_signer,
        }
    value = {
        "schema_version": "macprovider.autotune-release.v1",
        "release_id": candidate_obj["version"],
        "generated_at": candidate_obj["generated_at"],
        "policy_version": candidate_obj["policy_version"],
        "feeds": feeds,
    }
    return json.dumps(value, indent=2, sort_keys=True).encode("utf-8") + b"\n"


def release_record(
    manifest_bytes: bytes,
    bindings: list[dict] | None = None,
    intake_decision_sha256: str | None = None,
) -> tuple[str, dict]:
    value = strict_json(manifest_bytes, "release manifest")
    exact_keys(
        value,
        {"schema_version", "release_id", "generated_at", "policy_version", "feeds"},
        {"schema_version", "release_id", "generated_at", "policy_version", "feeds"},
        "release manifest",
    )
    if value["schema_version"] != "macprovider.autotune-release.v1":
        fail("release manifest: unsupported schema_version")
    release_id = value["release_id"]
    if not isinstance(release_id, str) or not release_id:
        fail("release manifest: release_id required")
    record = {
        "generated_at": value["generated_at"],
        "policy_version": value["policy_version"],
        "feeds": value["feeds"],
    }
    artifact_bound = set(value["feeds"]) in ARTIFACT_BEARING_FEED_SETS
    if artifact_bound != (bindings is not None):
        fail(
            "release manifest: artifact_bindings are REQUIRED exactly when the release "
            "binds the artifact-bound six-feed set"
        )
    if artifact_bound:
        # SPEC-023 §3.7.8: a v3 artifact-bound row is the exact closed set
        # {generated_at, policy_version, feeds, artifact_bindings, intake_decision_sha256}.
        record["artifact_bindings"] = bindings
        record["intake_decision_sha256"] = intake_decision_sha256
    if set(value["feeds"]) == NATIVE_MTP_BOUND_LEDGER_FEEDS:
        # SPEC-023 §12.5: a v4 row adds the sidecar feed record's SHA-256.
        record["native_mtp_admission_sha256"] = value["feeds"][NATIVE_MTP_ADMISSION_FEED_NAME]["sha256"]
    return release_id, record


def validate_artifact_binding_rows(bindings: object, label: str) -> None:
    """SPEC-023 §3.7.8 / AC-CAT-19: the concrete `artifact_bindings` wire shape."""
    # §3.7.8 completeness: exactly one element per published pair — an empty
    # feed binds an empty array.
    if not isinstance(bindings, list):
        fail(f"{label}: artifact_bindings must be an array")
    fields = {"model_key", "artifact_id", "hash_algorithm", "hash"}
    seen_pairs: set[tuple[str, str]] = set()
    seen_hashes: set[tuple[str, str]] = set()
    previous: tuple[bytes, bytes] | None = None
    algorithms = {algorithm for algorithm, _, _ in ARTIFACT_IDENTITY_MATRIX.values()}
    for index, binding in enumerate(bindings):
        entry_label = f"{label} artifact_bindings[{index}]"
        if not isinstance(binding, dict):
            fail(f"{entry_label}: must be an object")
        exact_keys(binding, fields, fields, entry_label)
        if not all(isinstance(binding[field], str) for field in fields):
            fail(f"{entry_label}: every value must be a string")
        if not MODEL_KEY.fullmatch(binding["model_key"]) or "//" in binding["model_key"]:
            fail(f"{entry_label}: invalid model_key")
        if not ARTIFACT_ID.fullmatch(binding["artifact_id"]):
            fail(f"{entry_label}: artifact_id does not match ^[a-z0-9][a-z0-9-]{{0,63}}$")
        if binding["hash_algorithm"] not in algorithms:
            fail(f"{entry_label}: hash_algorithm is not a SPEC-023 §3.7.4 matrix algorithm")
        if not HEX64.fullmatch(binding["hash"]):
            fail(f"{entry_label}: hash must be lowercase 64-hex")
        pair = (binding["model_key"], binding["artifact_id"])
        if pair in seen_pairs:
            fail(f"{entry_label}: duplicate (model_key, artifact_id)")
        seen_pairs.add(pair)
        identity = (binding["hash_algorithm"], binding["hash"])
        if identity in seen_hashes:
            fail(f"{entry_label}: duplicate (hash_algorithm, hash)")
        seen_hashes.add(identity)
        ordering = (binding["model_key"].encode("utf-8"), binding["artifact_id"].encode("utf-8"))
        if previous is not None and ordering <= previous:
            fail(f"{entry_label}: artifact_bindings must ascend by model_key then artifact_id (UTF-8 bytes)")
        previous = ordering


def validate_ledger_feed(feed: object, label: str) -> None:
    if not isinstance(feed, dict):
        fail(f"{label}: feed binding must be an object")
    fields = {"bytes", "sha256", "signer_key_id", "version"}
    exact_keys(feed, fields, fields, label)
    if (
        not isinstance(feed["bytes"], int)
        or isinstance(feed["bytes"], bool)
        or feed["bytes"] <= 0
        or not isinstance(feed["sha256"], str)
        or not HEX64.fullmatch(feed["sha256"])
        or not isinstance(feed["signer_key_id"], str)
        or not feed["signer_key_id"]
        or not isinstance(feed["version"], str)
        or not feed["version"]
    ):
        fail(f"{label}: invalid feed binding")


def validate_release_ledger(data: bytes, label: str = "release ledger") -> dict[str, dict]:
    value = strict_json(data, label)
    schema_version = value.get("schema_version")
    if schema_version == "macprovider.autotune-release-ledger.v1":
        exact_keys(value, {"schema_version", "releases"}, {"schema_version", "releases"}, label)
        value = {"releases": value["releases"], "tombstones": {}}
    elif schema_version in (LEDGER_SCHEMA_V2, LEDGER_SCHEMA_V3, LEDGER_SCHEMA_V4):
        exact_keys(value, {"schema_version", "releases", "tombstones"}, {"schema_version", "releases", "tombstones"}, label)
    else:
        fail(f"{label}: invalid schema")
    document_schema = schema_version if schema_version in (LEDGER_SCHEMA_V3, LEDGER_SCHEMA_V4) else LEDGER_SCHEMA_V2
    if not isinstance(value["releases"], dict) or not isinstance(value["tombstones"], dict):
        fail(f"{label}: releases and tombstones must be objects")
    overlapping_release_ids = set(value["releases"]).intersection(value["tombstones"])
    if overlapping_release_ids:
        release_id = sorted(overlapping_release_ids)[0]
        fail(f"{label}: release ID {release_id!r} cannot be both published and tombstoned")
    for release_id, record in value["releases"].items():
        if not isinstance(release_id, str) or not release_id or not isinstance(record, dict):
            fail(f"{label}: invalid release entry {release_id!r}")
        base_row_fields = {"generated_at", "policy_version", "feeds"}
        artifact_row_fields = base_row_fields | {"artifact_bindings", "intake_decision_sha256"}
        # SPEC-023 §3.7.8: within one v3 document, artifact_bindings and
        # intake_decision_sha256 are REQUIRED exactly when the row's feed-name set
        # is the artifact-bound six-feed set, and PROHIBITED otherwise. A row
        # written under v1 or v2 keeps its exact three-key shape forever.
        artifact_bound = isinstance(record.get("feeds"), dict) and set(record["feeds"]) in ARTIFACT_BEARING_FEED_SETS
        native_bound = native_mtp_bound_row(record)
        row_fields = artifact_row_fields if artifact_bound else base_row_fields
        if native_bound:
            row_fields = row_fields | {"native_mtp_admission_sha256"}
        exact_keys(record, row_fields, row_fields, f"{label} release {release_id}")
        if artifact_bound and document_schema not in (LEDGER_SCHEMA_V3, LEDGER_SCHEMA_V4):
            fail(
                f"{label}: release {release_id!r} binds the artifact-bound feed set but the "
                f"ledger is serialized as {document_schema}; it must be {LEDGER_SCHEMA_V3}"
            )
        if native_bound and document_schema != LEDGER_SCHEMA_V4:
            fail(
                f"{label}: release {release_id!r} binds {NATIVE_MTP_ADMISSION_FEED_NAME} but the "
                f"ledger is serialized as {document_schema}; it must be {LEDGER_SCHEMA_V4}"
            )
        if not isinstance(record["generated_at"], str) or (record["policy_version"] is not None and not isinstance(record["policy_version"], str)) or not isinstance(record["feeds"], dict):
            fail(f"{label}: invalid release entry {release_id!r}")
        parse_time(record["generated_at"], f"{label} release {release_id}")
        feed_names = set(record["feeds"])
        # Historical-safe: old releases keep their original 2-feed,
        # Tier-2-bound 3-feed, and rate-card-bound 4-feed shapes. Current
        # releases bind the signed CB policy as the fifth immutable SPEC-023
        # input, and artifact-bound releases add autotune-artifacts.json as the
        # sixth.
        if feed_names not in (LEGACY_LEDGER_FEEDS, TIER2_BOUND_LEDGER_FEEDS, RATE_CARD_BOUND_LEDGER_FEEDS, CB_POLICY_BOUND_LEDGER_FEEDS, ARTIFACT_BOUND_LEDGER_FEEDS, NATIVE_MTP_BOUND_LEDGER_FEEDS):
            fail(
                f"{label}: release {release_id!r} feeds must be exactly "
                f"{sorted(LEGACY_LEDGER_FEEDS)} (historical) or "
                f"{sorted(TIER2_BOUND_LEDGER_FEEDS)} (Tier-2 bound) or "
                f"{sorted(RATE_CARD_BOUND_LEDGER_FEEDS)} (rate-card bound) or "
                f"{sorted(CB_POLICY_BOUND_LEDGER_FEEDS)} (CB-policy bound) or "
                f"{sorted(ARTIFACT_BOUND_LEDGER_FEEDS)} (artifact bound) or "
                f"{sorted(NATIVE_MTP_BOUND_LEDGER_FEEDS)} (native-MTP bound)"
            )
        if artifact_bound:
            validate_artifact_binding_rows(record["artifact_bindings"], f"{label} release {release_id}")
            intake_digest = record["intake_decision_sha256"]
            if intake_digest is not None and (not isinstance(intake_digest, str) or not HEX64.fullmatch(intake_digest)):
                fail(f"{label}: release {release_id!r} intake_decision_sha256 must be lowercase 64-hex or null")
        for feed_name, feed in record["feeds"].items():
            validate_ledger_feed(feed, f"{label} release {release_id} {feed_name}")
            # tier2-catalog.json and rate-card.json are versioned by their own
            # content identities, not the autotune release train (see manifest()).
            if feed_name not in {TIER2_CATALOG_FEED_NAME, RATE_CARD_FEED_NAME} and feed["version"] != release_id:
                fail(f"{label}: feed version does not match release ID {release_id!r}")
        if feed_names in (CB_POLICY_BOUND_LEDGER_FEEDS, ARTIFACT_BOUND_LEDGER_FEEDS, NATIVE_MTP_BOUND_LEDGER_FEEDS):
            require_artifact_signer_equality(
                record["feeds"][CB_POLICY_FEED_NAME]["signer_key_id"],
                record["feeds"]["autotune-candidates.json"]["signer_key_id"],
                f"{label} release {release_id}",
            )
        if artifact_bound:
            # After validate_ledger_feed, so both signer IDs are known-good strings.
            require_artifact_signer_equality(
                record["feeds"][ARTIFACT_FEED_NAME]["signer_key_id"],
                record["feeds"]["autotune-candidates.json"]["signer_key_id"],
                f"{label} release {release_id}",
            )
        if native_bound:
            # SPEC-023 §12.5: the sidecar signer equals the candidate signer,
            # and the row digest equals the sidecar feed record's SHA-256.
            require_artifact_signer_equality(
                record["feeds"][NATIVE_MTP_ADMISSION_FEED_NAME]["signer_key_id"],
                record["feeds"]["autotune-candidates.json"]["signer_key_id"],
                f"{label} release {release_id}",
            )
            if record["native_mtp_admission_sha256"] != record["feeds"][NATIVE_MTP_ADMISSION_FEED_NAME]["sha256"]:
                fail(f"{label}: release {release_id!r} native_mtp_admission_sha256 does not equal its feed record")
    # SPEC-023 §3.7.4 across the WHOLE document, not only within one row: an
    # `artifact_id` may not be rebound to different bytes in a later release
    # either. Enforced here, in the shared ledger validator, so `verify` rejects a
    # hand-assembled and correctly signed release that reuses a
    # `(model_key, artifact_id)` under a new identity — generation is not the only
    # path a ledger reaches the release host by.
    artifact_binding_history(value["releases"], label)
    for release_id, tombstone in value["tombstones"].items():
        if not isinstance(release_id, str) or not release_id or not isinstance(tombstone, dict):
            fail(f"{label}: invalid tombstone entry {release_id!r}")
        exact_keys(
            tombstone,
            {"status", "reason", "observed_bindings"},
            {"status", "reason", "observed_bindings"},
            f"{label} tombstone {release_id}",
        )
        bindings = tombstone["observed_bindings"]
        if tombstone["status"] != "permanently_rejected" or tombstone["reason"] != "historical_release_id_rebound" or not isinstance(bindings, list) or len(bindings) < 2:
            fail(f"{label}: invalid tombstone entry {release_id!r}")
        seen = set()
        binding_fields = {"candidate_bytes", "candidate_sha256", "demand_bytes", "demand_sha256", "generated_at", "signer_key_id"}
        for index, binding in enumerate(bindings):
            if not isinstance(binding, dict):
                fail(f"{label}: invalid tombstone binding {release_id!r}")
            exact_keys(binding, binding_fields, binding_fields, f"{label} tombstone {release_id} binding {index}")
            parse_time(binding["generated_at"], f"{label} tombstone {release_id} binding {index}")
            if (
                not isinstance(binding["candidate_bytes"], int)
                or isinstance(binding["candidate_bytes"], bool)
                or binding["candidate_bytes"] <= 0
                or not isinstance(binding["demand_bytes"], int)
                or isinstance(binding["demand_bytes"], bool)
                or binding["demand_bytes"] <= 0
                or not isinstance(binding["candidate_sha256"], str)
                or not HEX64.fullmatch(binding["candidate_sha256"])
                or not isinstance(binding["demand_sha256"], str)
                or not HEX64.fullmatch(binding["demand_sha256"])
                or not isinstance(binding["signer_key_id"], str)
                or not binding["signer_key_id"]
            ):
                fail(f"{label}: invalid tombstone binding {release_id!r}")
            identity = (binding["candidate_sha256"], binding["demand_sha256"], binding["signer_key_id"])
            if identity in seen:
                fail(f"{label}: duplicate tombstone binding {release_id!r}")
            seen.add(identity)
    return {
        "schema_version": document_schema,
        "releases": value["releases"],
        "tombstones": value["tombstones"],
    }


def empty_release_ledger() -> dict:
    return {"schema_version": LEDGER_SCHEMA_V2, "releases": {}, "tombstones": {}}


def ledger_bytes(ledger: dict) -> bytes:
    value = {
        "schema_version": ledger.get("schema_version", LEDGER_SCHEMA_V2),
        "releases": ledger["releases"],
        "tombstones": ledger["tombstones"],
    }
    return json.dumps(value, indent=2, sort_keys=True).encode("utf-8") + b"\n"


def generated_rejected_releases_go(ledger: dict[str, dict]) -> str:
    entries = "\n".join(
        f"\t{json.dumps(release_id)}: {{}},"
        for release_id in sorted(ledger["tombstones"])
    )
    if entries:
        entries += "\n"
    return (
        "// Generated by scripts/catalog-release.py. DO NOT EDIT.\n"
        "package autotune\n\n"
        "var permanentlyRejectedReleaseIDs = map[string]struct{}{\n"
        f"{entries}"
        "}\n\n"
        "func IsPermanentlyRejectedReleaseID(releaseID string) bool {\n"
        "\t_, rejected := permanentlyRejectedReleaseIDs[releaseID]\n"
        "\treturn rejected\n"
        "}\n"
    )


def is_tier2_enrichment(base_record: dict, current_record: dict) -> bool:
    """Return true only for the one-way #608 legacy 2-feed -> Tier-2-bound shape.

    Existing current releases may be enriched with authenticated Tier-2 bytes
    without re-signing the unchanged autotune/demand feed bytes. No other
    rebinding is allowed: the two historical feed records, generated_at, and
    policy_version must be byte-for-byte identical.
    """
    if base_record.get("generated_at") != current_record.get("generated_at"):
        return False
    if base_record.get("policy_version") != current_record.get("policy_version"):
        return False
    base_feeds = base_record.get("feeds")
    current_feeds = current_record.get("feeds")
    if not isinstance(base_feeds, dict) or not isinstance(current_feeds, dict):
        return False
    if set(base_feeds) != LEGACY_LEDGER_FEEDS or set(current_feeds) != TIER2_BOUND_LEDGER_FEEDS:
        return False
    for feed_name in LEGACY_LEDGER_FEEDS:
        if current_feeds.get(feed_name) != base_feeds.get(feed_name):
            return False
    return True


def is_rate_card_enrichment(base_record: dict, current_record: dict) -> bool:
    """Return true only for one-way Tier-2-bound -> rate-card-bound enrichment."""
    if base_record.get("generated_at") != current_record.get("generated_at"):
        return False
    if base_record.get("policy_version") != current_record.get("policy_version"):
        return False
    base_feeds = base_record.get("feeds")
    current_feeds = current_record.get("feeds")
    if not isinstance(base_feeds, dict) or not isinstance(current_feeds, dict):
        return False
    if set(base_feeds) != TIER2_BOUND_LEDGER_FEEDS or set(current_feeds) != RATE_CARD_BOUND_LEDGER_FEEDS:
        return False
    for feed_name in TIER2_BOUND_LEDGER_FEEDS:
        if current_feeds.get(feed_name) != base_feeds.get(feed_name):
            return False
    return True


def is_cb_policy_enrichment(release_id: str, base_record: dict, current_record: dict) -> bool:
    """Return true only for one-way rate-card-bound -> CB-policy-bound enrichment."""
    if release_id != CB_POLICY_TRANSITION_RELEASE_ID:
        return False
    if base_record.get("generated_at") != current_record.get("generated_at"):
        return False
    if base_record.get("policy_version") != current_record.get("policy_version"):
        return False
    base_feeds = base_record.get("feeds")
    current_feeds = current_record.get("feeds")
    if not isinstance(base_feeds, dict) or not isinstance(current_feeds, dict):
        return False
    if set(base_feeds) != RATE_CARD_BOUND_LEDGER_FEEDS or set(current_feeds) != CB_POLICY_BOUND_LEDGER_FEEDS:
        return False
    for feed_name in RATE_CARD_BOUND_LEDGER_FEEDS:
        if current_feeds.get(feed_name) != base_feeds.get(feed_name):
            return False
    return current_feeds.get(CB_POLICY_FEED_NAME) == CB_POLICY_TRANSITION_FEED_RECORD


def require_ledger_evolution(base: dict, current: dict) -> None:
    # SPEC-023 §3.7.8 activation: once a release is published with the
    # artifact-bound feed set the ledger is serialized as v3 forever, and every
    # NEW release row must itself be artifact-bound. A later ledger serialized as
    # v2, or a later release recorded without artifact_bindings, is a downgrade.
    if base.get("schema_version") == LEDGER_SCHEMA_V3 and current.get("schema_version") not in (LEDGER_SCHEMA_V3, LEDGER_SCHEMA_V4):
        fail(
            "release ledger: an artifact-bound ledger may not be downgraded from "
            f"{LEDGER_SCHEMA_V3} to {current.get('schema_version')}"
        )
    if base.get("schema_version") == LEDGER_SCHEMA_V4 and current.get("schema_version") != LEDGER_SCHEMA_V4:
        fail(
            "release ledger: a native-MTP-bound ledger may not be downgraded from "
            f"{LEDGER_SCHEMA_V4} to {current.get('schema_version')}"
        )
    # Monotonicity over the COMPLETE current ledger in chronological order, not
    # only over rows the base already had: a single delta can introduce BOTH the
    # first artifact-bound activation row and a later four-feed row, and a
    # base-only verdict says "not activated yet" for both. Once any row is
    # artifact-bound, every chronologically later row must be too.
    ordered = sorted(
        current["releases"].items(),
        key=lambda item: release_order_key(item[0], item[1], "release ledger"),
    )
    seen_activation: str | None = None
    seen_native: str | None = None
    for release_id, record in ordered:
        # SPEC-023 §12.5: after the first native-MTP-bound release a later
        # release cannot drop the sidecar feed.
        if native_mtp_bound_row(record):
            seen_native = seen_native or release_id
        elif seen_native is not None:
            fail(
                f"release ledger: release {release_id!r} drops {NATIVE_MTP_ADMISSION_FEED_NAME} after "
                f"the native-MTP-bound release {seen_native!r}; it is mandatory from that release forward"
            )
        if artifact_bound_row(record):
            if seen_activation is None:
                seen_activation = release_id
            continue
        if seen_activation is not None:
            fail(
                f"release ledger: release {release_id!r} reverts to "
                f"{sorted(set(record.get('feeds', {})))} after the artifact-bound activation "
                f"release {seen_activation!r}; {sorted(ARTIFACT_BOUND_LEDGER_FEEDS)} is "
                "mandatory from that release forward"
            )
    activated = any(artifact_bound_row(record) for record in base["releases"].values())
    native_activated = any(native_mtp_bound_row(record) for record in base["releases"].values())
    for release_id, base_record in base["releases"].items():
        if release_id not in current["releases"]:
            fail(f"release ledger: published release {release_id!r} was removed")
        if (
            current["releases"][release_id] != base_record
            and not is_tier2_enrichment(base_record, current["releases"][release_id])
            and not is_rate_card_enrichment(base_record, current["releases"][release_id])
            and not is_cb_policy_enrichment(release_id, base_record, current["releases"][release_id])
        ):
            fail(f"release ledger: published release {release_id!r} was rebound to different content")
    for release_id, base_tombstone in base["tombstones"].items():
        if release_id not in current["tombstones"]:
            fail(f"release ledger: tombstone {release_id!r} was removed")
        if current["tombstones"][release_id] != base_tombstone:
            fail(f"release ledger: tombstone {release_id!r} was changed")
    for release_id, current_record in current["releases"].items():
        if release_id in base["releases"]:
            continue
        feed_names = set(current_record["feeds"])
        if native_activated and feed_names != NATIVE_MTP_BOUND_LEDGER_FEEDS:
            fail(
                f"release ledger: new release {release_id!r} drops {NATIVE_MTP_ADMISSION_FEED_NAME} "
                "after the native-MTP-bound release"
            )
        if activated and feed_names not in ARTIFACT_BEARING_FEED_SETS:
            fail(
                f"release ledger: new release {release_id!r} reverts to "
                f"{sorted(feed_names)} after the artifact-bound activation release; "
                f"{sorted(ARTIFACT_BOUND_LEDGER_FEEDS)} is mandatory from that release forward"
            )
        if feed_names not in (CB_POLICY_BOUND_LEDGER_FEEDS, ARTIFACT_BOUND_LEDGER_FEEDS, NATIVE_MTP_BOUND_LEDGER_FEEDS):
            fail(
                f"release ledger: new release {release_id!r} is missing mandatory "
                f"{sorted(CB_POLICY_BOUND_LEDGER_FEEDS)} feed membership"
            )


def base_release_ledger() -> dict[str, dict]:
    base_ref = os.environ.get("CATALOG_RELEASE_BASE_REF", "origin/main")
    relative_path = LEDGER_PATH.relative_to(ROOT).as_posix()
    resolve = subprocess.run(
        ["git", "rev-parse", "--verify", f"{base_ref}^{{commit}}"],
        cwd=ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if resolve.returncode != 0:
        fail(f"release ledger base ref is unavailable: {base_ref}")
    probe = subprocess.run(
        ["git", "cat-file", "-e", f"{base_ref}:{relative_path}"],
        cwd=ROOT,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    if probe.returncode != 0:
        return empty_release_ledger()
    result = subprocess.run(
        ["git", "show", f"{base_ref}:{relative_path}"],
        cwd=ROOT,
        check=True,
        capture_output=True,
    )
    return validate_release_ledger(result.stdout, f"release ledger at {base_ref}")


def highest_claimed_autotune_rows(candidate_obj: dict) -> dict[str, tuple[str, dict]]:
    """Return model_id(lower) -> (catalog_key, row) matching Go HighestClaimedTier."""
    rows = candidate_obj["rows"]
    by_model: dict[str, list[tuple[str, dict]]] = {}
    for key, row in rows.items():
        normalized = row["model_id"].lower().strip()
        by_model.setdefault(normalized, []).append((key, row))
    best: dict[str, tuple[str, dict]] = {}
    for normalized, entries in by_model.items():
        # Go checks rowsByKey[normalizedModelID] first, even when that key's
        # row declares a different model_id. validate_candidate rejects that
        # shadowing shape, so the direct hit here is always consistent.
        if normalized in rows:
            best[normalized] = (normalized, rows[normalized])
            continue
        best_key, best_row = entries[0]
        for key, row in entries[1:]:
            if row["min_ram_gb"] > best_row["min_ram_gb"] or (
                row["min_ram_gb"] == best_row["min_ram_gb"] and key < best_key
            ):
                best_key, best_row = key, row
        best[normalized] = (best_key, best_row)
    return best


def derive_tier2_identity_binding(candidate: bytes, candidate_obj: dict) -> bytes:
    """Deterministic unsigned Tier-2 identity rows derived from autotune (#608)."""
    models = []
    for normalized, (key, row) in sorted(highest_claimed_autotune_rows(candidate_obj).items()):
        artifact_hash = row.get("model_sha256")
        if not isinstance(artifact_hash, str) or not artifact_hash:
            continue
        entry = {
            "catalog_key": key,
            "min_ram_gb": row["min_ram_gb"],
            "model_id": row["model_id"],
            "model_revision": row.get("model_revision"),
            "sha256": artifact_hash,
        }
        models.append(entry)
    if not models:
        fail("tier2 identity binding: no autotune rows with model_sha256")
    # Detect conflicting hashes under the same model_id across autotune keys.
    by_model: dict[str, str] = {}
    for key, row in candidate_obj["rows"].items():
        artifact_hash = row.get("model_sha256")
        if not isinstance(artifact_hash, str) or not artifact_hash:
            continue
        normalized = row["model_id"].lower().strip()
        prior = by_model.get(normalized)
        if prior is not None and prior != artifact_hash:
            fail(
                f"tier2 identity binding: autotune model_id {row['model_id']!r} "
                f"has conflicting model_sha256 values across catalog keys"
            )
        by_model[normalized] = artifact_hash
    binding = {
        "schema_version": TIER2_BINDING_SCHEMA,
        "release_id": candidate_obj["version"],
        "generated_at": candidate_obj["generated_at"],
        "policy_version": candidate_obj["policy_version"],
        "autotune_candidates_sha256": sha256(candidate),
        "models": models,
    }
    return json.dumps(binding, indent=2, sort_keys=True).encode("utf-8") + b"\n"


def validate_tier2_identity_binding(data: bytes, candidate: bytes, candidate_obj: dict) -> dict:
    value = strict_json(data, "tier2 identity binding")
    exact_keys(
        value,
        {
            "schema_version",
            "release_id",
            "generated_at",
            "policy_version",
            "autotune_candidates_sha256",
            "models",
        },
        {
            "schema_version",
            "release_id",
            "generated_at",
            "policy_version",
            "autotune_candidates_sha256",
            "models",
        },
        "tier2 identity binding",
    )
    if value["schema_version"] != TIER2_BINDING_SCHEMA:
        fail("tier2 identity binding: unsupported schema_version")
    if value["release_id"] != candidate_obj["version"]:
        fail("tier2 identity binding: release_id does not match autotune release")
    if value["generated_at"] != candidate_obj["generated_at"]:
        fail("tier2 identity binding: generated_at does not match autotune release")
    if value["policy_version"] != candidate_obj["policy_version"]:
        fail("tier2 identity binding: policy_version does not match autotune release")
    if value["autotune_candidates_sha256"] != sha256(candidate):
        fail("tier2 identity binding: autotune_candidates_sha256 drift")
    if data != derive_tier2_identity_binding(candidate, candidate_obj):
        fail("tier2 identity binding: generated drift from autotune candidates")
    return value


def validate_tier2_catalog(data: bytes, allow_expired: bool = False) -> dict:
    """Structural validation of a signed Tier-2 catalog (scripts/sign-catalog.go shape).

    This locks the JSON shape (fields, hash format, signature envelope) so
    `generate`/`verify` can safely record `signer_key_id` + digest as a
    release-ledger feed member (#608 Partial: ledger feed membership).
    It does not authenticate the Ed25519 signature bytes —
    every caller that trusts the catalog as "signed" (`generate`, `verify`,
    `verify_directory`) MUST also call `verify_tier2_signature` on the same
    bytes before recording `signer_key_id` anywhere. Cross-catalog identity
    agreement is enforced separately by `check_tier2_binding`.
    """
    value = strict_json(data, "tier2-catalog")
    top = {"catalog_id", "issued_at", "expires_at", "models", "signature", "version"}
    exact_keys(value, top, top, "tier2-catalog")
    if not isinstance(value["catalog_id"], str) or not value["catalog_id"].strip():
        fail("tier2-catalog: catalog_id required")
    parse_time(value["issued_at"], "tier2-catalog issued_at")
    parse_time(value["expires_at"], "tier2-catalog expires_at")
    issued = datetime.fromisoformat(value["issued_at"].replace("Z", "+00:00"))
    expires = datetime.fromisoformat(value["expires_at"].replace("Z", "+00:00"))
    if issued >= expires:
        fail("tier2-catalog: issued_at must be before expires_at")
    if not allow_expired and datetime.now(timezone.utc) >= expires:
        fail("tier2-catalog: expires_at must be in the future (catalog has expired)")
    version = value["version"]
    if not isinstance(version, int) or isinstance(version, bool) or version != 1:
        fail("tier2-catalog: version must be 1")
    models = value["models"]
    if not isinstance(models, list) or not models:
        fail("tier2-catalog: models required")
    seen_models: set[str] = set()
    model_fields = {"artifact_kind", "hash_scope", "model_id", "min_ram_gb", "notes", "sha256", "source"}
    model_required = {"artifact_kind", "hash_scope", "model_id", "sha256", "source"}
    for idx, entry in enumerate(models):
        if not isinstance(entry, dict):
            fail(f"tier2-catalog: models[{idx}] must be an object")
        exact_keys(entry, model_fields, model_required, f"tier2-catalog models[{idx}]")
        if entry["artifact_kind"] != "mlx_weight_file":
            fail(f"tier2-catalog models[{idx}]: unsupported artifact_kind")
        if not isinstance(entry["hash_scope"], str) or entry["hash_scope"] not in TIER2_HASH_SCOPES:
            fail(f"tier2-catalog models[{idx}]: unsupported hash_scope")
        model_id = entry["model_id"]
        if not isinstance(model_id, str) or not model_id.strip():
            fail(f"tier2-catalog models[{idx}]: model_id required")
        normalized = model_id.lower().strip()
        if normalized in seen_models:
            fail(f"tier2-catalog models[{idx}]: duplicate model_id {model_id!r}")
        seen_models.add(normalized)
        if not isinstance(entry["sha256"], str) or not HEX64.fullmatch(entry["sha256"]):
            fail(f"tier2-catalog models[{idx}]: sha256 must be lowercase 64-hex")
        if not isinstance(entry["source"], str) or not entry["source"].strip():
            fail(f"tier2-catalog models[{idx}]: source required")
        min_ram = entry.get("min_ram_gb")
        if min_ram is not None and (not isinstance(min_ram, int) or isinstance(min_ram, bool) or min_ram < 1):
            fail(f"tier2-catalog models[{idx}]: min_ram_gb must be a positive integer")
        notes = entry.get("notes")
        if notes is not None and not isinstance(notes, str):
            fail(f"tier2-catalog models[{idx}]: notes must be a string")
    signature = value["signature"]
    if not isinstance(signature, dict):
        fail("tier2-catalog: signature must be an object")
    exact_keys(signature, {"alg", "key_id", "sig"}, {"alg", "key_id", "sig"}, "tier2-catalog signature")
    if signature["alg"] != "Ed25519":
        fail("tier2-catalog: signature.alg must be Ed25519")
    if not isinstance(signature["key_id"], str) or not signature["key_id"].strip():
        fail("tier2-catalog: signature.key_id required")
    if not isinstance(signature["sig"], str) or not signature["sig"].strip():
        fail("tier2-catalog: signature.sig required")
    if not TIER2_SIG_PATTERN.fullmatch(signature["sig"]):
        fail(
            "tier2-catalog: signature.sig must be exactly 86 unpadded base64url "
            "characters ([A-Za-z0-9_-]), matching Go's ed25519+RawURLEncoding output"
        )
    canonical_urlsafe_b64_decode(signature["sig"], 64, "tier2-catalog: signature.sig")
    return value


def _yaml_block_value(text: str, block: str, key: str) -> str | None:
    """Read `block.key` from a simple flat YAML mapping.

    Mirrors `yaml_block_value` in phase4-coordinator/dist/deploy-pearl-vps.sh
    so both tools agree on the same coordinator.yaml without adding a PyYAML
    dependency to this script.
    """
    block_start = re.compile(r"^[ \t]*" + re.escape(block) + r":[ \t]*$")
    top_level = re.compile(r"^[^\s#][^:]*:")
    key_line = re.compile(r"^[ \t]*" + re.escape(key) + r":[ \t]*(.*)$")
    in_block = False
    for raw_line in text.splitlines():
        line = re.sub(r"[ \t]+#.*$", "", raw_line)
        if not in_block:
            if block_start.match(line):
                in_block = True
            continue
        if top_level.match(line):
            break
        match = key_line.match(line)
        if match:
            return match.group(1).strip().strip("\"'")
    return None


def canonical_urlsafe_b64_decode(value: str, expected_len: int, label: str) -> bytes:
    """Decode unpadded base64url and reject any input that is not itself the
    canonical encoding of the decoded bytes.

    Plain `base64.urlsafe_b64decode` tolerates trailing-character
    malleability: the last symbol's unused low bits are ignored, so e.g. two
    distinct 86-character strings can decode to the same 64-byte Ed25519
    signature, or a non-canonical string can still decode to a valid-length
    key. Re-encoding the decoded bytes and requiring an exact match pins the
    accepted alphabet to exactly what Go's `RawURLEncoding` would emit
    (#608 audit).
    """
    padded = value + "=" * (-len(value) % 4)
    try:
        decoded = base64.urlsafe_b64decode(padded)
    except (ValueError, TypeError) as exc:
        fail(f"{label} is not valid base64url: {exc}")
    if len(decoded) != expected_len:
        fail(f"{label} must decode to exactly {expected_len} bytes")
    if base64.urlsafe_b64encode(decoded).rstrip(b"=").decode("ascii") != value:
        fail(f"{label} is not canonically encoded (non-canonical base64url padding bits)")
    return decoded


def require_trusted_regular_input(path: pathlib.Path, label: str, max_bytes: int) -> None:
    """Reject link/substitution hazards on files used as trust authority."""
    if not path.is_absolute() or ".." in path.parts:
        fail(f"{label} must use an absolute normalized path")
    try:
        metadata = path.lstat()
    except OSError as exc:
        fail(f"{label} cannot be inspected: {exc}")
    if (
        path.is_symlink()
        or not stat.S_ISREG(metadata.st_mode)
        or metadata.st_nlink != 1
        or metadata.st_size <= 0
        or metadata.st_size > max_bytes
    ):
        fail(f"{label} must be a bounded regular non-symlink single-link file")
    if os.geteuid() != 0:
        return
    current = pathlib.Path(path.anchor)
    for part in path.parts[1:]:
        current /= part
        try:
            component = current.lstat()
        except OSError as exc:
            fail(f"{label} path component {current} cannot be inspected: {exc}")
        if component.st_uid != 0 or stat.S_ISLNK(component.st_mode):
            fail(f"{label} path must be root-owned and symlink-free when privileged: {current}")
        writable = component.st_mode & (stat.S_IWGRP | stat.S_IWOTH)
        sticky_root_directory = stat.S_ISDIR(component.st_mode) and component.st_mode & stat.S_ISVTX
        if writable and not sticky_root_directory:
            fail(f"{label} path is group/world-writable when privileged: {current}")


def load_tier2_trusted_public_key(
    public_key_path: pathlib.Path | None = None,
    coordinator_config_path: pathlib.Path | None = None,
    coordinator_overlay_path: pathlib.Path | None = None,
) -> str:
    """Resolve the trusted Tier-2 Ed25519 public key used to authenticate a
    signed `tier2-catalog.json` before it can be trusted as a release feed
    member.

    Reads `tier2.catalog_public_key` from the same committed
    `phase4-coordinator/dist/coordinator.yaml` that `deploy-pearl-vps.sh`
    pins before upload, so `catalog-release.py` and the deploy pipeline
    agree on one trusted key. Deliberately no environment-variable override:
    an ambient env var would let anything that can set process environment
    (not just a reviewed PR touching the committed trust root) swap the
    trusted key. Tests instead monkeypatch the module-level
    `COORDINATOR_YAML_PATH` constant, the same pattern already used for
    `TIER2_CATALOG_PATH`.
    """
    if public_key_path is not None and coordinator_config_path is not None:
        fail("tier2-catalog: specify only one explicit Tier-2 trust-root source")
    if coordinator_overlay_path is not None:
        if coordinator_config_path is None:
            fail("tier2-catalog: --tier2-coordinator-overlay requires --tier2-coordinator-config")
        # The coordinator merges its overlay over the base config (overlay keys
        # override), so an overlay tier2.catalog_public_key is the live key.
        require_trusted_regular_input(
            coordinator_overlay_path,
            f"tier2-catalog: trusted Tier-2 public key overlay {coordinator_overlay_path}",
            1024 * 1024,
        )
        overlay_key = (_yaml_block_value(coordinator_overlay_path.read_text(), "tier2", "catalog_public_key") or "").strip()
        if overlay_key:
            canonical_urlsafe_b64_decode(
                overlay_key, 32, f"tier2-catalog: trusted public key in {coordinator_overlay_path}"
            )
            return overlay_key
    explicit_path = public_key_path or coordinator_config_path
    if explicit_path is not None:
        source = str(explicit_path)
        size_limit = 1024 if public_key_path is not None else 1024 * 1024
        require_trusted_regular_input(
            explicit_path,
            f"tier2-catalog: trusted Tier-2 public key source {source}",
            size_limit,
        )
        text = explicit_path.read_text()
        candidate = (
            text.strip()
            if public_key_path is not None
            else (_yaml_block_value(text, "tier2", "catalog_public_key") or "").strip()
        )
        if not candidate:
            fail(f"tier2-catalog: tier2.catalog_public_key is empty in {source}")
        canonical_urlsafe_b64_decode(candidate, 32, f"tier2-catalog: trusted public key in {source}")
        return candidate
    default_coordinator = ROOT / "phase4-coordinator" / "dist" / "coordinator.yaml"
    if COORDINATOR_YAML_PATH.exists() or COORDINATOR_YAML_PATH != default_coordinator or not TIER2_PUBLIC_KEY_PATH.exists():
        source = str(COORDINATOR_YAML_PATH)
        require_trusted_regular_input(
            COORDINATOR_YAML_PATH,
            f"tier2-catalog: configured Tier-2 public key source {source}",
            1024 * 1024,
        )
        candidate = (_yaml_block_value(COORDINATOR_YAML_PATH.read_text(), "tier2", "catalog_public_key") or "").strip()
    else:
        source = str(TIER2_PUBLIC_KEY_PATH)
        require_trusted_regular_input(
            TIER2_PUBLIC_KEY_PATH,
            f"tier2-catalog: configured Tier-2 public key source {source}",
            4096,
        )
        candidate = TIER2_PUBLIC_KEY_PATH.read_text().strip()
    if not candidate:
        fail(f"tier2-catalog: tier2.catalog_public_key is empty in {source}; cannot authenticate signed Tier-2 catalogs")
    canonical_urlsafe_b64_decode(candidate, 32, f"tier2-catalog: trusted public key in {source}")
    return candidate


def go_executable() -> str:
    """Locate a trusted Go toolchain executable for `verify_tier2_signature`.

    Mirrors `openssl_executable()`'s hardening where it matters for Tier-2:
    no environment override, no PATH-selected binary, a fixed absolute
    candidate list, a root-ownership check when running privileged, and a
    version probe before trusting the binary. Tier-2 authenticity must not
    depend on ambient process environment.
    """
    sealed_requirement = os.environ.get(REQUIRE_SEALED_GO_ENV)
    if sealed_requirement not in (None, "1"):
        fail(f"{REQUIRE_SEALED_GO_ENV} must be unset or exactly 1")
    require_sealed = sealed_requirement == "1"

    candidates = [
        candidate
        for candidate in FIXED_GO_EXECUTABLES
        if candidate in ALWAYS_ROOT_TRUSTED_GO_EXECUTABLES
    ] + [
        candidate
        for candidate in FIXED_GO_EXECUTABLES
        if candidate not in ALWAYS_ROOT_TRUSTED_GO_EXECUTABLES
    ]

    checked: list[str] = []
    for candidate in candidates:
        if not candidate or candidate in checked:
            continue
        checked.append(candidate)
        sealed_candidate = candidate in ALWAYS_ROOT_TRUSTED_GO_EXECUTABLES
        if sealed_candidate:
            if not os.path.lexists(candidate):
                if require_sealed:
                    fail(f"required sealed Go verifier toolchain is missing: {candidate}")
                continue
            if not root_trusted_executable(candidate):
                fail(f"sealed Go verifier toolchain is not root-trusted: {candidate}")
        elif os.geteuid() == 0 and not root_trusted_executable(candidate):
            continue
        try:
            result = subprocess.run(
                [candidate, "version"],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=GO_PROBE_TIMEOUT_SECONDS,
            )
        except (OSError, subprocess.TimeoutExpired):
            if sealed_candidate:
                fail(f"sealed Go verifier toolchain cannot execute: {candidate}")
            continue
        if result.returncode == 0 and re.match(r"^go version go\d", result.stdout):
            return candidate
        if sealed_candidate:
            fail(f"sealed Go verifier toolchain failed its version probe: {candidate}")

    fail("a Go toolchain is required to authenticate the signed Tier-2 catalog's Ed25519 signature")


def require_trusted_verifier_source(path: pathlib.Path) -> None:
    """Reject substituted verifier source before treating `go run` as proof."""
    require_trusted_regular_input(
        path,
        f"tier2-catalog: signature verifier source {path}",
        1024 * 1024,
    )


def tier2_trusted_key_fingerprint(public_key_b64: str) -> str:
    """Stable identifier for a trusted Tier-2 Ed25519 public key.

    Used as `signer_key_id` in the manifest/ledger instead of the catalog's
    own `signature.key_id` claim: `sign-catalog.go`'s canonical signed body
    excludes the entire `signature` object (see `canonicalCatalogJSON`), so
    `key_id` is unauthenticated metadata alongside the signature, not part
    of what Ed25519 actually covers. Recording it verbatim would let anyone
    who can produce a validly-signed catalog choose an arbitrary
    `signer_key_id` for the immutable ledger (#608 audit). Fingerprinting the
    trusted key itself ties the recorded identity to what was cryptographically
    proven, and changes only if the trusted key configuration changes.
    """
    padded = public_key_b64 + "=" * (-len(public_key_b64) % 4)
    raw_key = base64.urlsafe_b64decode(padded)
    return "tier2-coordinator-key:" + hashlib.sha256(raw_key).hexdigest()[:16]


def verify_tier2_signature(
    raw: bytes,
    public_key_path: pathlib.Path | None = None,
    coordinator_config_path: pathlib.Path | None = None,
    coordinator_overlay_path: pathlib.Path | None = None,
    allow_expired: bool = False,
) -> str:
    """Authenticate a Tier-2 catalog's Ed25519 signature before any caller
    may trust it as "signed" (#608 Partial: ledger feed membership).

    Delegates to `sign-catalog.go verify`, the same canonicalization and
    verification `deploy-pearl-vps.sh` already runs before upload, instead
    of reimplementing Go's exact struct-field JSON encoding in Python.
    `validate_tier2_catalog` alone only locks the JSON shape; it does not
    prove authenticity. Returns the authenticated signer's key fingerprint
    for the caller to bind into `manifest()` as `tier2_signer_key_id`.
    """
    go_bin = go_executable()
    require_trusted_verifier_source(SIGN_CATALOG_GO_PATH)
    public_key = load_tier2_trusted_public_key(public_key_path, coordinator_config_path, coordinator_overlay_path)
    with tempfile.TemporaryDirectory(prefix="macprovider-tier2-verify-") as tmp:
        tmpdir = pathlib.Path(tmp)
        catalog_path = tmpdir / "tier2-catalog.json"
        pubkey_path = tmpdir / "tier2-catalog.pub"
        catalog_path.write_bytes(raw)
        pubkey_path.write_text(public_key + "\n")
        try:
            result = subprocess.run(
                [go_bin, "run", str(SIGN_CATALOG_GO_PATH), "verify", "-public-key", str(pubkey_path)]
                + (["-allow-expired"] if allow_expired else [])
                + [str(catalog_path)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=TIER2_SIGN_VERIFY_TIMEOUT_SECONDS,
                cwd=str(ROOT),
            )
        except subprocess.TimeoutExpired:
            fail("tier2-catalog: signature verification timed out")
    if result.returncode != 0:
        detail = (result.stderr.strip() or result.stdout.strip() or "unknown error")
        fail(f"tier2-catalog: signature verification failed: {detail}")
    return tier2_trusted_key_fingerprint(public_key)


def load_tier2_models(tier2_data: bytes) -> dict[str, str]:
    value = strict_json(tier2_data, "tier2-catalog")
    models = value.get("models")
    if not isinstance(models, list) or not models:
        fail("tier2-catalog: models required")
    out: dict[str, str] = {}
    for idx, entry in enumerate(models):
        if not isinstance(entry, dict):
            fail(f"tier2-catalog: models[{idx}] must be an object")
        model_id = entry.get("model_id")
        sha = entry.get("sha256")
        if not isinstance(model_id, str) or not model_id.strip():
            fail(f"tier2-catalog: models[{idx}] model_id required")
        if not isinstance(sha, str) or not HEX64.fullmatch(sha):
            fail(f"tier2-catalog: models[{idx}] sha256 must be lowercase 64-hex")
        normalized = model_id.lower().strip()
        if normalized in out and out[normalized] != sha:
            fail(f"tier2-catalog: duplicate model_id {model_id!r} with conflicting sha256")
        out[normalized] = sha
    return out


def check_tier2_binding(candidate_data: bytes, tier2_data: bytes) -> None:
    """Fail closed when Tier-2 and autotune disagree on overlapping model hashes."""
    candidate_obj = validate_candidate(candidate_data)
    tier2_models = load_tier2_models(tier2_data)
    claimed = highest_claimed_autotune_rows(candidate_obj)
    conflicts = []
    for normalized, (key, row) in sorted(claimed.items()):
        auto_hash = row.get("model_sha256")
        if not isinstance(auto_hash, str) or not auto_hash:
            continue
        tier2_hash = tier2_models.get(normalized)
        if tier2_hash is None:
            continue
        if tier2_hash != auto_hash:
            conflicts.append(
                f"model_id {row['model_id']!r} autotune({candidate_obj['version']}/{key})={auto_hash} "
                f"conflicts with tier2={tier2_hash}"
            )
    if conflicts:
        fail(f"autotune/tier2 identity conflict on {len(conflicts)} model(s): " + "; ".join(conflicts))


def load_tier2_republish_template(data: bytes) -> dict:
    """Parse an operator-reviewed Tier-2 catalog body used as a republish
    template for `stage-tier2-republish` (#608). Accepts either the unsigned
    body shape or the full signed shape (an optional `signature` object is
    ignored; the staged output is always unsigned)."""
    value = strict_json(data, "tier2 republish template")
    allowed = {"catalog_id", "expires_at", "issued_at", "models", "version", "signature"}
    required = {"catalog_id", "expires_at", "issued_at", "models", "version"}
    exact_keys(value, allowed, required, "tier2 republish template")
    if value["version"] != 1:
        fail("tier2 republish template: version must be 1")
    if not isinstance(value["catalog_id"], str) or not value["catalog_id"].strip():
        fail("tier2 republish template: catalog_id must be a non-empty string")
    if not isinstance(value["issued_at"], str) or not value["issued_at"].strip():
        fail("tier2 republish template: issued_at must be a non-empty string")
    if not isinstance(value["expires_at"], str) or not value["expires_at"].strip():
        fail("tier2 republish template: expires_at must be a non-empty string")
    models = value["models"]
    if not isinstance(models, list) or not models:
        fail("tier2 republish template: models must be a non-empty array")
    allowed_entry = {"artifact_kind", "hash_scope", "model_id", "min_ram_gb", "notes", "sha256", "source"}
    required_entry = {"artifact_kind", "hash_scope", "model_id", "sha256", "source"}
    seen: set[str] = set()
    for idx, entry in enumerate(models):
        label = f"tier2 republish template models[{idx}]"
        if not isinstance(entry, dict):
            fail(f"{label}: must be an object")
        exact_keys(entry, allowed_entry, required_entry, label)
        if entry["artifact_kind"] != "mlx_weight_file":
            fail(f"{label}: artifact_kind must be mlx_weight_file")
        if entry["hash_scope"] not in TIER2_HASH_SCOPES:
            fail(f"{label}: unsupported hash_scope")
        if not isinstance(entry["model_id"], str) or not entry["model_id"].strip():
            fail(f"{label}: model_id must be a non-empty string")
        if not isinstance(entry["sha256"], str) or not HEX64.fullmatch(entry["sha256"]):
            fail(f"{label}: sha256 must be lowercase 64-hex")
        if not isinstance(entry["source"], str) or not entry["source"].strip():
            fail(f"{label}: source must be a non-empty string")
        if "min_ram_gb" in entry and entry["min_ram_gb"] is not None and (
            not isinstance(entry["min_ram_gb"], int)
            or isinstance(entry["min_ram_gb"], bool)
            or entry["min_ram_gb"] < 1
        ):
            fail(f"{label}: min_ram_gb must be a positive integer")
        if "notes" in entry and entry["notes"] is not None and not isinstance(entry["notes"], str):
            fail(f"{label}: notes must be a string")
        normalized = entry["model_id"].strip().lower()
        if normalized in seen:
            fail(f"{label}: duplicate model_id {entry['model_id']!r}")
        seen.add(normalized)
    return value


def stage_tier2_republish(template_obj: dict, binding_obj: dict) -> tuple[bytes, list[str]]:
    """Project autotune-derived hashes from a validated
    `tier2-identity-binding.json` object onto an operator-reviewed Tier-2
    republish template, changing only `sha256` for model_ids that overlap.

    This is deliberately NOT `derive_tier2_unsigned_body`: it never invents
    `hash_scope`, `artifact_kind`, `min_ram_gb`, `notes`, or `source` — those
    stay exactly as the operator wrote them in the template. It only closes
    autotune/Tier-2 identity drift (#608) so the result can be reviewed and
    handed to `scripts/sign-catalog.go sign`. It is not a second identity
    authority: the caller must still run `check-tier2-binding` (this
    function calls it internally) before treating the output as republish-
    ready, and Pearl upload still goes through the reviewed sign + deploy
    path, never this script alone.
    """
    binding_by_model: dict[str, str] = {}
    for entry in binding_obj["models"]:
        binding_by_model[entry["model_id"].strip().lower()] = entry["sha256"]
    changed: list[str] = []
    updated_models = []
    for entry in template_obj["models"]:
        normalized = entry["model_id"].strip().lower()
        autotune_hash = binding_by_model.get(normalized)
        new_entry = dict(entry)
        if autotune_hash is not None and autotune_hash != entry["sha256"]:
            changed.append(f"{entry['model_id']}: {entry['sha256']} -> {autotune_hash}")
            new_entry["sha256"] = autotune_hash
        updated_models.append(new_entry)
    body = {
        "catalog_id": template_obj["catalog_id"],
        "expires_at": template_obj["expires_at"],
        "issued_at": template_obj["issued_at"],
        "models": updated_models,
        "version": template_obj["version"],
    }
    return json.dumps(body, indent=2, sort_keys=True).encode("utf-8") + b"\n", changed


def derive_tier2_unsigned_body(
    candidate_obj: dict,
    *,
    catalog_id: str,
    issued_at: str,
    expires_at: str,
) -> bytes:
    """Keep Tier-2 authoring under operator review, even with the typed scope.

    A candidate row supplies model identity and hash but not every reviewed
    Tier-2 metadata field or the decision to grant Tier-2 coverage. Use the
    derived identity binding plus an operator-reviewed body before signing.
    """
    del candidate_obj, catalog_id, issued_at, expires_at
    fail(
        "derive-tier2 remains disabled: candidate rows do not authorize Tier-2 "
        "metadata or coverage. Use tier2-identity-binding.json from `generate` "
        "and `check-tier2-binding` against an operator-reviewed signed Tier-2 catalog."
    )


def require_tier2_catalog() -> tuple[bytes, dict, str]:
    """Bind signed Tier-2 bytes as a release feed member when `generate` runs.

    Historical release-ledger rows generated before this capability existed
    keep their original 2-feed shape (`validate_release_ledger` accepts both
    shapes), but Step B makes every current/new release bind a canonical
    `tier2-catalog.json` feed member. Absence is fail-closed.
    """
    if not TIER2_CATALOG_PATH.exists():
        fail(
            "generate: tier2-catalog.json is missing. Every current catalog "
            "release must bind a signed Tier-2 catalog as a release-ledger "
            f"feed member; place it at {TIER2_CATALOG_PATH}."
        )
    tier2 = TIER2_CATALOG_PATH.read_bytes()
    tier2_obj = validate_tier2_catalog(tier2)
    tier2_signer_key_id = verify_tier2_signature(tier2)
    return tier2, tier2_obj, tier2_signer_key_id


def updated_release_ledger(
    manifest_bytes: bytes,
    bindings: list[dict] | None = None,
    intake_decision_sha256: str | None = None,
) -> bytes:
    current = validate_release_ledger(LEDGER_PATH.read_bytes()) if LEDGER_PATH.exists() else empty_release_ledger()
    require_ledger_evolution(base_release_ledger(), current)
    release_id, record = release_record(manifest_bytes, bindings, intake_decision_sha256)
    if release_id in current["tombstones"]:
        fail(f"release ledger: release ID {release_id!r} is permanently rejected")
    existing = current["releases"].get(release_id)
    if (
        existing is not None
        and existing != record
        and not is_tier2_enrichment(existing, record)
        and not is_rate_card_enrichment(existing, record)
        and not is_cb_policy_enrichment(release_id, existing, record)
    ):
        fail(f"release ledger: release ID {release_id!r} is already bound to different content")
    schema_version = current["schema_version"]
    if bindings is not None and schema_version != LEDGER_SCHEMA_V4:
        schema_version = LEDGER_SCHEMA_V3
    if "native_mtp_admission_sha256" in record:
        schema_version = LEDGER_SCHEMA_V4
    updated = {
        "schema_version": schema_version,
        "releases": dict(current["releases"]),
        "tombstones": dict(current["tombstones"]),
    }
    updated["releases"][release_id] = record
    require_ledger_evolution(current, updated)
    return ledger_bytes(updated)


def resolve_artifact_feed(candidate: bytes, candidate_obj: dict) -> tuple[bytes | None, dict | None]:
    """Materialise the release's artifact feed from the operator-authored source.

    Absence of `autotune-artifacts-source.json` is the pre-activation state: no
    artifact feed is generated, the release keeps the rate-card-bound four-feed
    set, and v0.1 behaviour is unchanged (§3.7.6 rule 6). Committing the source
    alone does not activate anything either — activation is the operator release
    cut that publishes the generated feed and records the artifact-bound ledger
    row (§3.7.8 Stage A).
    """
    if not ARTIFACT_SOURCE_PATH.exists():
        return None, None
    source_obj = validate_artifact_source(ARTIFACT_SOURCE_PATH.read_bytes(), candidate_obj)
    artifacts = build_artifact_feed(source_obj, candidate, candidate_obj)
    return artifacts, validate_artifact_feed(artifacts, candidate, candidate_obj)


def published_artifact_feed(
    candidate: bytes,
    candidate_obj: dict,
    feed_path: pathlib.Path,
) -> tuple[bytes | None, dict | None]:
    """Re-derive the artifact feed for a release that has already published one.

    Pre-activation the published feed is absent while the operator-authored source
    may already be committed. That state is valid and leaves v0.1 behaviour
    untouched, so the source is only STRUCTURALLY checked here; the measured-size,
    candidate-consistency, and signing requirements bite at `generate`, which is
    the operator release cut.
    """
    if not feed_path.exists():
        if ARTIFACT_SOURCE_PATH.exists():
            validate_artifact_source(ARTIFACT_SOURCE_PATH.read_bytes())
        return None, None
    if not ARTIFACT_SOURCE_PATH.exists():
        fail(
            f"generated drift: {feed_path} is published but {ARTIFACT_SOURCE_PATH.name} is "
            "missing; the published feed must be reproducible from named release inputs"
        )
    return resolve_artifact_feed(candidate, candidate_obj)


def published_feed_rate_classes(feed_path: pathlib.Path) -> dict[str, str] | None:
    """The `rate_class` map bound by the PUBLISHED artifact feed, read from its
    committed bytes — not re-derived from the source, which is the only way a
    source-vs-published comparison can observe a disagreement.

    Only the document's own structure is checked here: release binding
    (`candidate_catalog_sha256`, `version`, `generated_at`) is `verify`'s job and
    is legitimately stale between `restamp` and the `generate` that rewrites the
    feed, which is exactly when `emit-coordinator-rate-card` is run.
    """
    if not feed_path.exists():
        return None
    label = feed_path.name
    value = strict_json(feed_path.read_bytes(), label)
    top = {
        "version", "generated_at", "policy_version", "source", "release_id",
        "candidate_catalog_sha256", "models",
    }
    exact_keys(value, top, top, label)
    validate_artifact_models(value["models"], label, allow_unmeasured_size=False)
    return artifact_rate_classes(value)


def authoring_rate_classes() -> dict[str, str]:
    """The §3.3.1 `rate_class` map for AUTHORING-time projections of the rate card.

    `rate_class` is authored on `autotune-artifacts-source.json` and only reaches
    the published feed at the activation release cut. Reading the classes through
    the PUBLISHED feed alone therefore deadlocks the first activation: a model key
    priced solely by class expands to no published row before the feed exists, so
    `emit-coordinator-rate-card` cannot emit the coordinator fallback row that
    rule-9 parity requires before `generate --activate-artifact-feed` will publish
    that same feed. The published bytes are the right authority for VERIFYING a
    release; they are the wrong authority for projecting the config a not-yet-cut
    release needs.

    So: published feed when one exists, the authored source when none does, and
    an equality between the two when both exist. The published side is read from
    the committed feed BYTES: re-deriving it from the source would compare the
    source with itself and could never see the source drift away from what the
    release actually binds.
    """
    published = published_feed_rate_classes(ARTIFACT_FEED_PATH)
    if not ARTIFACT_SOURCE_PATH.exists():
        if published is not None:
            fail(
                f"generated drift: {ARTIFACT_FEED_NAME} is published but {ARTIFACT_SOURCE_PATH.name} is "
                "missing; the published feed must be reproducible from named release inputs"
            )
        return {}
    source_obj = validate_artifact_source(ARTIFACT_SOURCE_PATH.read_bytes())
    authored = artifact_rate_classes({"models": source_obj["models"]})
    if published is None:
        return authored
    if authored != published:
        fail(
            f"rate-card: {ARTIFACT_SOURCE_PATH.name} declares rate classes {authored} but the "
            f"published {ARTIFACT_FEED_NAME} binds {published}; the authoring source and the "
            "published feed must agree before either can price a release"
        )
    return published


def resolve_rate_card(rate_classes: dict[str, str], candidate_obj: dict) -> bytes:
    """Materialise the published rate card, from `rate-card-source.json` when the
    operator has adopted the §3.3.1 authoring source and from the committed
    published feed otherwise."""
    if RATE_CARD_SOURCE_PATH.exists():
        source_obj = validate_rate_card_source(RATE_CARD_SOURCE_PATH.read_bytes())
        if source_obj["policy_version"] != candidate_obj["policy_version"]:
            fail("rate-card-source: policy_version must match the atomic release")
        return expand_rate_card(source_obj, rate_classes, candidate_obj)
    if rate_classes:
        fail(
            "rate-card: the artifact feed declares rate classes but "
            f"{RATE_CARD_SOURCE_PATH.name} is absent; class expansion needs its authoring source"
        )
    rate_card_obj = validate_rate_card((CATALOG_DIR / RATE_CARD_FEED_NAME).read_bytes())
    require_recommendable_rate_rows(candidate_obj, rate_card_obj)
    return canonical_bytes(rate_card_obj)


def intake_decision_digest() -> str | None:
    """§3.7.8 `intake_decision_sha256`: the digest of the release's committed
    §16.8 intake-decision manifest, or `null` for a release that adds no `listed`
    row and promotes no row to `recommendable`. The §16.8 manifest schema and the
    tier-change completeness rule (AC-CAT-21) are owned by the listed-tier intake
    slice; this slice records the digest the ledger row is required to carry, and
    `require_intake_decision` below decides when `null` is permitted."""
    if INTAKE_DECISION_PATH.exists():
        return sha256(INTAKE_DECISION_PATH.read_bytes())
    return None


# SPEC-023 §3.7.8 speaks of a row being "added as listed" or "promoted to
# recommendable". The §3.2 candidate-catalog spelling of the pre-admission states
# is `candidate` / `blocked`; ranking them lets one comparison cover all three
# named transitions (absent → listed/recommendable, pre-admission → listed/
# recommendable, listed → recommendable) while a DEMOTION, which needs no intake
# decision, is not mistaken for one.
CANDIDATE_ADMISSION_TIER = {"blocked": 0, "candidate": 0, "listed": 1, "recommendable": 2}


def candidate_admission_tiers(candidate_obj: dict) -> dict[str, int]:
    return {
        key: CANDIDATE_ADMISSION_TIER[row["runtime_status"]]
        for key, row in candidate_obj["rows"].items()
    }


def latest_release(releases: dict[str, dict]) -> tuple[str, dict] | None:
    """The most recently generated recorded release, chronologically then by id."""
    if not releases:
        return None
    _, release_id, record = max(
        (
            (release_order_key(release_id, record), release_id, record)
            for release_id, record in releases.items()
        ),
        key=lambda row: row[0],
    )
    return release_id, record


def previous_candidate_admission(
    candidate_obj: dict,
    history: dict[str, dict],
    previous_release: dict | None,
) -> dict[str, int] | None:
    """The previous release's per-key admission tiers, or `None` when unknown.

    Two named release inputs can supply it:

    1. `--previous-release-dir`, whose candidate catalog is authenticated against
       the trusted keyring and the ledger row (`load_previous_release`).
    2. For the ACTIVATION release, where no previous release directory is
       required, the ledger's own `autotune-candidates.json` digest for the
       preceding release. A freshness-style release re-stamps only `version` and
       `generated_at`, so re-stamping the current catalog with the preceding
       release's values and canonicalising reproduces its exact bytes when — and
       only when — nothing else changed. Digest equality is therefore a PROOF
       that the candidate rows, and so every admission tier, are unchanged.

    Any other state returns `None`: prior admission is unavailable and the caller
    fails closed rather than assuming no transition occurred.
    """
    previous = previous_candidate_catalog(candidate_obj, history, previous_release)
    return None if previous is None else candidate_admission_tiers(previous)


def previous_candidate_statuses(
    candidate_obj: dict,
    history: dict[str, dict],
    previous_release: dict | None,
) -> dict[str, str] | None:
    """The previous release's per-key runtime_status, from the same proof as
    previous_candidate_admission. SPEC-023 §16.3 [v0.22.61] needs it because
    `blocked` and `candidate` share admission tier 0."""
    previous = previous_candidate_catalog(candidate_obj, history, previous_release)
    return None if previous is None else {key: row["runtime_status"] for key, row in previous["rows"].items()}


def previous_candidate_catalog(
    candidate_obj: dict,
    history: dict[str, dict],
    previous_release: dict | None,
) -> dict | None:
    """The previous release's candidate catalog under previous_candidate_admission's
    two proofs, or `None` when unknown."""
    if previous_release is not None:
        return previous_release["candidate_obj"]
    latest = latest_release(history)
    if latest is None:
        return None
    release_id, record = latest
    binding = record["feeds"].get("autotune-candidates.json")
    if not isinstance(binding, dict):
        return None
    restamped = dict(candidate_obj)
    restamped["version"] = release_id
    restamped["generated_at"] = record["generated_at"]
    if sha256(canonical_bytes(restamped)) != binding["sha256"]:
        return None
    return candidate_obj


def intake_transitions(previous_tiers: dict[str, int], current_tiers: dict[str, int]) -> list[str]:
    """Keys this release adds as `listed`/`recommendable` or promotes upward."""
    changed = []
    for key in sorted(current_tiers):
        tier = current_tiers[key]
        if tier < 1:
            continue
        previous = previous_tiers.get(key)
        if previous is None or tier > previous:
            changed.append(key)
    return changed


def require_intake_decision(
    candidate_obj: dict,
    previous_tiers: dict[str, int] | None,
    digest: str | None,
    *,
    activation: bool,
) -> None:
    """SPEC-023 §3.7.8: `intake_decision_sha256` is `null` ONLY for a release that
    adds no `listed` row and promotes no row to `recommendable`.

    Hashing `intake-decision.json` when it happens to exist is not that rule — it
    lets a signed, settlement-adjacent catalog admit or promote a model with no
    release-bound record of the decision that admitted it. The comparison needs
    the previous release's candidate statuses, which the ledger does not carry
    (it carries their digest), so this is a GENERATION-time gate on named release
    inputs rather than a document validator.
    """
    if previous_tiers is None:
        if not activation:
            fail(
                "release ledger: the previous release's candidate admission state is "
                "unavailable, so this release cannot prove it adds no listed row and "
                "promotes no row to recommendable; pass --previous-release-dir"
            )
        if digest is None:
            fail(
                "release ledger: the activation release's candidate catalog differs from the "
                f"preceding release's, so intake_decision_sha256 may not be null; commit "
                f"{INTAKE_DECISION_PATH.name} recording the §16.8 intake decision"
            )
        return
    changed = intake_transitions(previous_tiers, candidate_admission_tiers(candidate_obj))
    if changed and digest is None:
        fail(
            "release ledger: intake_decision_sha256 is null but this release admits or "
            f"promotes {changed}; SPEC-023 §3.7.8 requires the §16.8 intake-decision digest "
            f"for every added listed row and every promotion to recommendable"
        )


def artifact_feed_activation_state(
    candidate_obj: dict,
    ledger: dict[str, dict],
    *,
    activate: bool,
) -> str:
    """Decide whether THIS generation builds an artifact feed (§3.7.8 Stage A).

    Activation is a deliberate operator release cut, never a side effect of a
    file being committed. Committing `autotune-artifacts-source.json` must leave
    `generate`, `resign-autotune-static.sh`, and the scheduled freshness renewal
    producing the same four-feed release they produce today.

    The state is read from the release ledger, the published feed, and one
    explicit flag:

    * `pre_activation` — no earlier artifact-bound row, no artifact-bound row for
      this release, no published feed, and no `--activate-artifact-feed`. The
      source is schema-validated (unmeasured sizes allowed) and nothing is built.
    * `activation` — `--activate-artifact-feed` on a release_id no earlier
      release row already claims, or the idempotent re-run of that same release
      after its row exists. No previous release directory is required.
    * `post_activation` — an EARLIER release row is artifact-bound. The feed is
      mandatory and `--previous-release-dir` is a required rebinding input.
    """
    release_id = candidate_obj["version"]
    history = release_history(ledger, release_id)
    history_activated = latest_artifact_bound_release(history) is not None
    self_row = ledger["releases"].get(release_id)
    if history_activated:
        if activate:
            previous_id, _ = latest_artifact_bound_release(history)
            fail(
                f"--activate-artifact-feed applies only to the FIRST artifact-bound release; "
                f"release {previous_id!r} already activated the feed, so this release is a "
                "normal artifact-bound cut (pass --previous-release-dir instead)"
            )
        return "post_activation"
    if artifact_bound_row(self_row):
        return "activation"
    if activate:
        if self_row is not None:
            fail(
                f"--activate-artifact-feed requires a NEW release_id: {release_id!r} is already "
                "recorded in the release ledger without the artifact-bound feed set, and an "
                "already-published release may not be enriched with an artifact feed"
            )
        return "activation"
    if ARTIFACT_FEED_PATH.exists():
        fail(
            f"{ARTIFACT_FEED_PATH.name} is published but no release-ledger row binds it. "
            "Re-run with --activate-artifact-feed to cut the activation release, or remove "
            "the stale generated feed; generation never activates the feed implicitly"
        )
    return "pre_activation"


# Distribution surfaces later slices own. Stage A is not servable until each is
# done, so `status` names them explicitly rather than letting a green generator
# read as "ready to publish". Coordinator serving (/v1/catalog-artifacts route,
# nginx allow-through) and the live release gate landed with slice 2b.
# All distribution surfaces have landed (2b: serving + live gate; 2b-ii:
# release assets, coordinator deploy, scheduled renewal); the tuple stays so
# `status` and its test keep the shape for any future surface.
PENDING_DISTRIBUTION_SURFACES: tuple[tuple[str, str], ...] = ()
# Operator step at the activation deploy (not a code surface): the coordinator
# answers 404 on /v1/catalog-artifacts until its config names the feed pair.
ACTIVATION_DEPLOY_STEPS = (
    ("coordinator config", "set autotune.catalog_artifacts_path + autotune.catalog_artifacts_sig_path in the deploy that installs the activation release (phase4-coordinator/dist/coordinator.yaml); the route answers 404 until then"),
)
# Requirements this slice records but does not enforce; each is owned by a
# later slice and named here so `status` never reads as complete.
DEFERRED_REQUIREMENTS = (
    ("§16.8 intake-decision manifest schema (AC-CAT-21)", "intake_decision_digest() records the digest only; closed-schema validation and tier-change completeness are owned by the listed-tier intake slice (SPEC-023-R006, epic #1453 slice 5)"),
)


def artifact_activation_prerequisites(candidate_obj: dict, ledger: dict[str, dict]) -> list[tuple[bool, str]]:
    """Generator-side prerequisites for `--activate-artifact-feed`, each with its
    satisfied/unmet verdict. `status` prints them; activation refuses on any unmet
    one so the operator sees the whole list instead of one failure at a time."""
    checks: list[tuple[bool, str]] = []
    release_id = candidate_obj["version"]
    if not ARTIFACT_SOURCE_PATH.exists():
        return [(False, f"{ARTIFACT_SOURCE_PATH.name} is committed")]
    checks.append((True, f"{ARTIFACT_SOURCE_PATH.name} is committed"))
    try:
        source_obj = validate_artifact_source(ARTIFACT_SOURCE_PATH.read_bytes(), candidate_obj)
    except CatalogError as exc:
        return checks + [(False, f"{ARTIFACT_SOURCE_PATH.name} validates against the candidate catalog: {exc}")]
    checks.append((True, f"{ARTIFACT_SOURCE_PATH.name} validates against the candidate catalog"))
    unmeasured = sorted(
        f"{model_key}/{artifact_id}"
        for model_key, model in source_obj["models"].items()
        for artifact_id, artifact in model["artifacts"].items()
        if artifact.get("size_bytes") is None
    )
    checks.append((
        not unmeasured,
        "every artifact size_bytes is measured"
        + (f" (unmeasured: {', '.join(unmeasured)})" if unmeasured else ""),
    ))
    checks.append((RATE_CARD_SOURCE_PATH.exists(), f"{RATE_CARD_SOURCE_PATH.name} is committed"))
    if RATE_CARD_SOURCE_PATH.exists():
        try:
            rate_source = validate_rate_card_source(RATE_CARD_SOURCE_PATH.read_bytes())
            expand_rate_card(rate_source, artifact_rate_classes({"models": source_obj["models"]}), candidate_obj)
            checks.append((True, "every declared rate_class resolves to an explicit row or class rates"))
        except CatalogError as exc:
            checks.append((False, f"every declared rate_class resolves: {exc}"))
    self_row = ledger["releases"].get(release_id)
    checks.append((
        self_row is None or artifact_bound_row(self_row),
        f"release_id {release_id!r} is new (an already-published release may not be enriched)",
    ))
    checks.append((
        latest_artifact_bound_release(release_history(ledger, release_id)) is None,
        "no earlier release has already activated the artifact feed",
    ))
    return checks


def require_rate_card_unchanged_at_activation(rate_card_obj: dict, history: dict[str, dict]) -> None:
    """SPEC-023 §3.3.1 rule 8 / AC-CAT-10 as a GENERATION gate, not a fact about
    today's seed data.

    Pre-activation the artifact feed is unpublished, so the class map that
    reaches `expand_rate_card` is empty and only explicit rows are published.
    The activation release is therefore the first release at which class
    expansion can add or change a row — exactly the release rule 8 governs and
    §3.7.8 makes irreversible. The ledger already records each release's
    rate-card projection `version` (`rate_card_projection_hash`: rows +
    release globals + usd_per_million_credits), so equality with the latest
    recorded release IS the byte-identity check. It is slightly stronger than
    rule 8 (it covers the globals too), which is what the rule's own last
    sentence asks for: an intended price change is a separate reviewed release.
    """
    latest = latest_release(history)
    if latest is None:
        # No preceding recorded release: rule 8 is vacuous (there is no rows
        # map to be identical to). Reachable only on a bootstrapped ledger.
        return
    previous_id, record = latest
    previous = (record.get("feeds") or {}).get(RATE_CARD_FEED_NAME, {}).get("version")
    if previous is None:
        # A money-path gate must not fail open on an unknown prior: a legacy
        # two- or three-feed row cannot prove byte identity either way.
        fail(
            f"SPEC-023 §3.3.1 rule 8: the preceding release {previous_id!r} records no rate-card "
            "feed, so the activation release's rate card cannot be proven byte-identical to it"
        )
    if previous != rate_card_obj["version"]:
        fail(
            "SPEC-023 §3.3.1 rule 8: the activation release must publish rate-card rows "
            f"byte-identical to the preceding release {previous_id!r} (projection {previous} != "
            f"{rate_card_obj['version']}); class expansion is not a repricing event — reprice in "
            "a separate reviewed release, before or after activation"
        )


# ---------------------------------------------------------------------------
# SPEC-023 §16.8 intake-decision manifest (BYOM v0.2 slice 5, v0.10.4)
# ---------------------------------------------------------------------------

INTAKE_DECISION_SCHEMA = "macprovider.intake-decision.v1"
# SPEC-023 §16.9 (SPEC-023-R026): v2 adds the pool_proven clause.
INTAKE_DECISION_SCHEMA_V2 = "macprovider.intake-decision.v2"
MODEL_ADMISSION_POOL_PROVEN_SCHEMA = "model_admission_pool_proven.v1"
MODEL_ADMISSION_POOL_PROVEN_FILE = "model-admission-pool-proven.json"
INTAKE_POOL_PROVEN_MAX_AGE = _dt.timedelta(hours=24)  # §16.9 source retention
INTAKE_POOL_PROVEN_ALGORITHMS = ("macprovider.gguf-file.v1", "macprovider.snapshot-manifest.v1")
STATS_INTAKE_SCHEMA = "macprovider.stats-intake.v1"
MODEL_ADMISSION_INTAKE_SCHEMA = "model_admission_intake_offer_counts.v1"
INTAKE_K_ANONYMITY_MIN = 3  # SPEC-023 v0.10.4 §16.4: fixed, not release-tunable
INTAKE_CADENCE_DAYS = 31  # SPEC-023 §16.8 rule 3: one cadence period
INTAKE_SAFETY_MARGIN_GB = 4  # §16.2(c) / §5 headroom rule
INTAKE_FLEET_FIT_PPM_BUCKET = 50_000  # §16.2(c) [v0.10.4]: recorded fraction is floored to a 5% grid
INTAKE_WINDOW_DAYS = 30  # SPEC-017 §3.2a: a served window is exactly one 30-day epoch
INTAKE_MAX_EMITTED_WINDOWS = 3  # SPEC-017 §5.2b.5
INTAKE_MAX_PRINCIPAL_CAP_PCT = 10  # §16.4 [v0.10.4]: the cap never exceeds a tenth of the floor
INTAKE_RFC3339_UTC_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
INTAKE_THRESHOLD_INT_KEYS = (
    "INTAKE_DEMAND_RANK_MAX",
    "INTAKE_OFFER_FLOOR",
    "INTAKE_BUYER_REQUEST_FLOOR",
    "INTAKE_UNKNOWN_KEY_BUCKETS",
    "INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET",
    "INTAKE_UNKNOWN_KEY_DISTINCT_CAP",
    "INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT",
    "INTAKE_K_ANONYMITY_MIN",
    "INTAKE_FLEET_FIT_MIN_PCT",
    "INTAKE_COLDSTART_SLOTS",
)
INTAKE_THRESHOLD_KEYS = frozenset(INTAKE_THRESHOLD_INT_KEYS) | {"tier_target"}
INTAKE_THRESHOLD_KEYS_V2 = INTAKE_THRESHOLD_KEYS | {"intake_pool_paid_request_floor"}
INTAKE_DECISION_KEYS = frozenset({
    "model_key", "action", "observation_window_start", "observation_window_end", "as_of",
    "signals", "admission_clause", "fit_clause", "coldstart_slot_used", "listed_since",
    "promotion", "operator_decision", "operator_role",
})
INTAKE_SIGNAL_KEYS = frozenset({
    "openrouter_demand_rank", "demand_rank_absent_reason", "demand_rank_source_sha256",
    "distinct_provider_offer_count", "distinct_provider_offer_suppressed",
    "distinct_provider_offer_absent_reason", "distinct_provider_offer_source_sha256",
    "distinct_provider_offer_window_start", "distinct_provider_offer_window_end",
    "unmatched_model_request_count", "unmatched_model_request_suppressed",
    "unmatched_model_request_absent_reason", "unmatched_model_request_source_sha256",
    "unmatched_model_request_window_id", "unmatched_model_request_window_start",
    "unmatched_model_request_window_end",
    "fleet_fit_fraction_ppm", "fleet_fit_absent_reason", "fleet_fit_source_sha256",
    "fleet_fit_window_start", "fleet_fit_window_end",
})
INTAKE_DECISION_KEYS_V2 = INTAKE_DECISION_KEYS | {"pool_proven_evidence"}
INTAKE_PROMOTION_KEYS = frozenset({
    "rate_class", "rate_row_resolved", "rate_card_source_sha256",
    "demand_rank_recommendable", "demand_rank_source_sha256", "bench_provenance_source",
    "operator_admission_reference",
})
# SPEC-023 §16.8 rule 1 [v0.22.61]: admit_recommendable lists and promotes a
# new key in one release and carries both the admission and promotion halves.
INTAKE_ACTIONS = ("admit_listed", "promote_recommendable", "admit_recommendable")
INTAKE_ADMISSION_CLAUSES = ("demand_rank", "provider_offer", "buyer_request", "coldstart_slot")
INTAKE_ADMISSION_CLAUSES_V2 = INTAKE_ADMISSION_CLAUSES + ("pool_proven",)
INTAKE_FIT_CLAUSES = ("fleet_fit", "tier_target")
INTAKE_ABSENT_REASONS = {
    "demand_rank_absent_reason": ("unranked",),
    "distinct_provider_offer_absent_reason": ("suppressed", "no_observations", "source_unavailable"),
    "unmatched_model_request_absent_reason": ("spec017_amendment_not_landed", "suppressed", "no_observations", "incomplete_window", "source_unavailable"),
    "fleet_fit_absent_reason": ("no_observations", "source_unavailable"),
}
INTAKE_NO_SOURCE_REASONS = {"spec017_amendment_not_landed", "source_unavailable"}
INTAKE_MODEL_KEY_RE = re.compile(r"^[a-z0-9._/-]{1,128}$")
INTAKE_TIER_TARGET_RE = re.compile(r"^<= ([1-9][0-9]{0,3}) GB$")
INTAKE_WINDOW_ID_RE = re.compile(r"^[0-9a-f]{32}$")
FLEET_RAM_CLASS_FLOORS = (8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 512)
STATS_INTAKE_WINDOW_KEYS = frozenset({
    "window_id", "window_start", "window_end", "parameters", "eligibility_policy_id",
    "buckets", "suppressed_bucket_count", "other_suppressed",
})
STATS_INTAKE_METHODOLOGY_KEYS = frozenset({"version", "unmatched_models", "fleet_ram", "redaction"})
STATS_INTAKE_PARAMETER_KEYS = frozenset({
    "key_buckets", "principals_per_bucket", "distinct_key_cap", "buyer_request_floor",
    "principal_cap_pct", "principal_cap_requests", "k_anonymity_min", "window_max_days",
})
STATS_INTAKE_BUCKET_KEYS = frozenset({"model_key", "lower_bound", "count", "error"})
STATS_INTAKE_OTHER_KEYS = frozenset({"request_count", "request_count_saturated", "distinct_key_count", "distinct_key_count_saturated"})
STATS_INTAKE_FLEET_KEYS = frozenset({"window_start", "window_end", "k_anonymity_min", "provider_total", "provider_suppressed", "classes"})
STATS_INTAKE_CLASS_KEYS = frozenset({"ram_gb_floor", "provider_count", "suppressed"})
STATS_INTAKE_TOP_KEYS = frozenset({"schema_version", "generated_at", "stale_after", "unmatched_models", "fleet_ram", "methodology"})
MODEL_ADMISSION_INTAKE_KEYS = frozenset({"schema", "nonce", "generated_at", "window_start", "window_end", "k_anonymity_min", "rows"})
MODEL_ADMISSION_INTAKE_ROW_KEYS = frozenset({"catalog_model_key", "distinct_provider_offer_count", "suppressed"})
MODEL_ADMISSION_POOL_PROVEN_ROW_KEYS = (
    "artifact_hash_algorithm", "artifact_hash", "paid_request_count", "distinct_provider_count",
    "suppressed", "license_id", "probe_evidence_digest", "probe_evaluated_at",
)
POOL_PROVEN_VALUE_KEYS = frozenset(MODEL_ADMISSION_POOL_PROVEN_ROW_KEYS) | {"window_start", "window_end", "source_sha256"}
INTAKE_THRESHOLD_TO_PARAMETER = {
    "INTAKE_UNKNOWN_KEY_BUCKETS": "key_buckets",
    "INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET": "principals_per_bucket",
    "INTAKE_UNKNOWN_KEY_DISTINCT_CAP": "distinct_key_cap",
    "INTAKE_BUYER_REQUEST_FLOOR": "buyer_request_floor",
    "INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT": "principal_cap_pct",
    "INTAKE_K_ANONYMITY_MIN": "k_anonymity_min",
}


def default_intake_audit_dir() -> pathlib.Path:
    """SPEC-023 §16.8 rule 9: the operator's private intake audit store."""
    configured = os.environ.get("MACPROVIDER_INTAKE_AUDIT_DIR", "").strip()
    if configured:
        return pathlib.Path(configured).expanduser()
    return pathlib.Path.home() / ".config" / "macprovider" / "intake-audit"


def _intake_closed(obj: object, keys: frozenset, label: str) -> dict:
    if not isinstance(obj, dict):
        fail(f"{label}: must be an object")
    unknown = sorted(set(obj) - keys)
    missing = sorted(keys - set(obj))
    if unknown:
        fail(f"{label}: unknown key(s) {unknown}")
    if missing:
        fail(f"{label}: missing key(s) {missing}")
    return obj


def _intake_rfc3339(value: object, label: str, nullable: bool = False) -> _dt.datetime | None:
    """Exactly the SPEC-017 §5.2b / SPEC-023 §16.8 timestamp form: RFC3339
    UTC with second precision and the literal `Z` — one byte string per
    instant, so window equality is byte equality."""
    if value is None:
        if nullable:
            return None
        fail(f"{label}: must be an RFC3339 UTC timestamp")
    if not isinstance(value, str) or not INTAKE_RFC3339_UTC_RE.fullmatch(value):
        fail(f"{label}: must be an RFC3339 UTC timestamp with second precision (YYYY-MM-DDTHH:MM:SSZ)")
    try:
        parsed = _dt.datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    except ValueError:
        fail(f"{label}: must be a valid RFC3339 UTC timestamp")
    return parsed.replace(tzinfo=_dt.timezone.utc)


def _intake_int(value: object, label: str, minimum: int = 0, nullable: bool = False) -> int | None:
    if value is None and nullable:
        return None
    if not isinstance(value, int) or isinstance(value, bool) or value < minimum:
        fail(f"{label}: must be an integer >= {minimum}")
    return value


def _intake_bool(value: object, label: str) -> bool:
    if not isinstance(value, bool):
        fail(f"{label}: must be a boolean")
    return value


def _intake_digest(value: object, label: str, nullable: bool = True) -> str | None:
    if value is None and nullable:
        return None
    if not isinstance(value, str) or not HEX64.fullmatch(value):
        fail(f"{label}: must be a lowercase 64-hex digest")
    return value


def validate_intake_thresholds(thresholds: object, v2: bool = False) -> dict:
    """§16.8 rule 5: every §16.4 knob, no more, no less; the fixed k floor.
    A v2 decision (§16.9) also carries intake_pool_paid_request_floor."""
    t = _intake_closed(thresholds, INTAKE_THRESHOLD_KEYS_V2 if v2 else INTAKE_THRESHOLD_KEYS, "intake-decision.thresholds")
    if v2:
        _intake_int(t["intake_pool_paid_request_floor"], "intake-decision.thresholds.intake_pool_paid_request_floor", minimum=1)
    for key in INTAKE_THRESHOLD_INT_KEYS:
        _intake_int(t[key], f"intake-decision.thresholds.{key}", minimum=0)
    if t["INTAKE_K_ANONYMITY_MIN"] != INTAKE_K_ANONYMITY_MIN:
        fail(f"intake-decision.thresholds.INTAKE_K_ANONYMITY_MIN must be {INTAKE_K_ANONYMITY_MIN} (fixed in SPEC-023 v0.10.4 §16.4)")
    if t["INTAKE_OFFER_FLOOR"] < t["INTAKE_K_ANONYMITY_MIN"]:
        fail("intake-decision.thresholds: INTAKE_OFFER_FLOOR must be >= INTAKE_K_ANONYMITY_MIN (SPEC-023 §16.2(b))")
    if not 1 <= t["INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT"] <= INTAKE_MAX_PRINCIPAL_CAP_PCT:
        fail(f"intake-decision.thresholds.INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT must be in [1, {INTAKE_MAX_PRINCIPAL_CAP_PCT}]")
    if not 0 <= t["INTAKE_FLEET_FIT_MIN_PCT"] <= 100:
        fail("intake-decision.thresholds.INTAKE_FLEET_FIT_MIN_PCT must be in [0, 100]")
    if not isinstance(t["tier_target"], str) or not INTAKE_TIER_TARGET_RE.fullmatch(t["tier_target"]):
        fail("intake-decision.thresholds.tier_target must match '<= <N> GB'")
    return t


def intake_tier_target_gb(tier_target: str) -> int:
    return int(INTAKE_TIER_TARGET_RE.fullmatch(tier_target).group(1))


def intake_verified_min_ram(artifact_obj: dict | None, key: str) -> list[int]:
    """`min_ram_gb` of every verified artifact of the key (§16.1 P1 input)."""
    if artifact_obj is None:
        return []
    model = (artifact_obj.get("models") or {}).get(key) or {}
    out = []
    for artifact in (model.get("artifacts") or {}).values():
        if isinstance(artifact, dict) and artifact.get("verification_status") == "verified" and isinstance(artifact.get("min_ram_gb"), int):
            out.append(artifact["min_ram_gb"])
    return out


def fleet_fit_fraction_ppm(fleet_ram: dict, min_ram_gb: int) -> int | None:
    """SPEC-023 §16.2(c) over the SPEC-017 §5.2b.6 histogram: unsuppressed
    classes whose floor − 4 ≥ min_ram_gb, over provider_total; conservative
    by class floor, then floored to the 50 000 ppm grid so the public
    manifest never reproduces the exact fleet ratio. None when the fleet is
    empty."""
    total = fleet_ram["provider_total"]
    if total == 0:
        return None
    fit = 0
    for cls in fleet_ram["classes"]:
        if cls["suppressed"] or cls["provider_count"] is None:
            continue
        if cls["ram_gb_floor"] - INTAKE_SAFETY_MARGIN_GB >= min_ram_gb:
            fit += cls["provider_count"]
    exact = fit * 1_000_000 // total
    return exact // INTAKE_FLEET_FIT_PPM_BUCKET * INTAKE_FLEET_FIT_PPM_BUCKET


def spec017_intake_amendment_landed() -> bool:
    """SPEC-023 §16.7: the buyer-demand signal exists from SPEC-017 v0.2.1.
    The gate is keyed on the SPEC-017 `**Version:**` header — the version of
    record — never on a manifest's own claim."""
    try:
        head = (ROOT / "specs" / "SPEC-017-network-stats-api.md").read_text().splitlines()[:15]
    except OSError:
        return False
    for line in head:
        match = re.match(r"\*\*Version:\*\*\s*v?([0-9]+(?:\.[0-9]+)*)", line)
        if match:
            return tuple(int(x) for x in match.group(1).split(".")) >= (0, 2, 1)
    return False


def validate_stats_intake_source(data: bytes) -> dict:
    """Closed-schema parse of a `macprovider.stats-intake.v1` response
    (SPEC-017 v0.2.1 §5.2b): unknown, missing, or wrong-typed keys fail."""
    obj = strict_json(data, "stats-intake.json")
    top = _intake_closed(obj, STATS_INTAKE_TOP_KEYS, "stats-intake.json")
    if top["schema_version"] != STATS_INTAKE_SCHEMA:
        fail(f"stats-intake.json: schema_version must be {STATS_INTAKE_SCHEMA}")
    _intake_rfc3339(top["generated_at"], "stats-intake.json.generated_at")
    _intake_rfc3339(top["stale_after"], "stats-intake.json.stale_after")
    um = _intake_closed(top["unmatched_models"], frozenset({"contract", "windows"}), "stats-intake.json.unmatched_models")
    if um["contract"] != "SPEC-023-16.2a":
        fail("stats-intake.json.unmatched_models.contract must be SPEC-023-16.2a")
    if not isinstance(um["windows"], list):
        fail("stats-intake.json.unmatched_models.windows must be an array")
    if len(um["windows"]) > INTAKE_MAX_EMITTED_WINDOWS:
        fail(f"stats-intake.json.unmatched_models.windows carries more than {INTAKE_MAX_EMITTED_WINDOWS} windows")
    seen_ids = set()
    for index, window in enumerate(um["windows"]):
        label = f"stats-intake.json.unmatched_models.windows[{index}]"
        w = _intake_closed(window, STATS_INTAKE_WINDOW_KEYS, label)
        if not isinstance(w["window_id"], str) or not INTAKE_WINDOW_ID_RE.fullmatch(w["window_id"]) or w["window_id"] in seen_ids:
            fail(f"{label}.window_id must be unique 32-hex")
        seen_ids.add(w["window_id"])
        start = _intake_rfc3339(w["window_start"], f"{label}.window_start")
        end = _intake_rfc3339(w["window_end"], f"{label}.window_end")
        if end - start != _dt.timedelta(days=INTAKE_WINDOW_DAYS):
            fail(f"{label}: a served window is exactly {INTAKE_WINDOW_DAYS} days (only complete epochs are served)")
        params = _intake_closed(w["parameters"], STATS_INTAKE_PARAMETER_KEYS, f"{label}.parameters")
        for key in STATS_INTAKE_PARAMETER_KEYS:
            _intake_int(params[key], f"{label}.parameters.{key}", minimum=1)
        if params["k_anonymity_min"] != INTAKE_K_ANONYMITY_MIN or params["window_max_days"] != INTAKE_WINDOW_DAYS:
            fail(f"{label}.parameters: k_anonymity_min must be {INTAKE_K_ANONYMITY_MIN} and window_max_days {INTAKE_WINDOW_DAYS}")
        if not 1 <= params["principal_cap_pct"] <= INTAKE_MAX_PRINCIPAL_CAP_PCT or params["principal_cap_requests"] != params["buyer_request_floor"] * params["principal_cap_pct"] // 100:
            fail(f"{label}.parameters.principal_cap_requests must equal floor(buyer_request_floor × principal_cap_pct / 100) with principal_cap_pct in [1, {INTAKE_MAX_PRINCIPAL_CAP_PCT}]")
        if not isinstance(w["eligibility_policy_id"], str) or not INTAKE_WINDOW_ID_RE.fullmatch(w["eligibility_policy_id"]):
            fail(f"{label}.eligibility_policy_id must be 32-hex")
        _intake_int(w["suppressed_bucket_count"], f"{label}.suppressed_bucket_count")
        if len(w["buckets"] if isinstance(w["buckets"], list) else []) + w["suppressed_bucket_count"] > params["key_buckets"]:
            fail(f"{label}: buckets plus suppressed_bucket_count exceed key_buckets")
        if not isinstance(w["buckets"], list):
            fail(f"{label}.buckets must be an array")
        keys = set()
        for bindex, bucket in enumerate(w["buckets"]):
            blabel = f"{label}.buckets[{bindex}]"
            bk = _intake_closed(bucket, STATS_INTAKE_BUCKET_KEYS, blabel)
            if not isinstance(bk["model_key"], str) or not INTAKE_MODEL_KEY_RE.fullmatch(bk["model_key"]) or bk["model_key"] in keys:
                fail(f"{blabel}.model_key must be a unique normalized key")
            keys.add(bk["model_key"])
            lower = _intake_int(bk["lower_bound"], f"{blabel}.lower_bound")
            count = _intake_int(bk["count"], f"{blabel}.count")
            error = _intake_int(bk["error"], f"{blabel}.error")
            if lower != count - error or lower < params["buyer_request_floor"]:
                fail(f"{blabel}: lower_bound must equal count - error and clear buyer_request_floor")
            if bindex > 0:
                prev = w["buckets"][bindex - 1]
                if prev["lower_bound"] < lower or (prev["lower_bound"] == lower and prev["model_key"].encode() > bk["model_key"].encode()):
                    fail(f"{label}.buckets must be ordered by lower_bound descending, then model_key ascending")
        other = _intake_closed(w["other_suppressed"], STATS_INTAKE_OTHER_KEYS, f"{label}.other_suppressed")
        _intake_int(other["request_count"], f"{label}.other_suppressed.request_count")
        _intake_int(other["distinct_key_count"], f"{label}.other_suppressed.distinct_key_count")
        _intake_bool(other["request_count_saturated"], f"{label}.other_suppressed.request_count_saturated")
        _intake_bool(other["distinct_key_count_saturated"], f"{label}.other_suppressed.distinct_key_count_saturated")
    fleet = _intake_closed(top["fleet_ram"], STATS_INTAKE_FLEET_KEYS, "stats-intake.json.fleet_ram")
    fleet_start = _intake_rfc3339(fleet["window_start"], "stats-intake.json.fleet_ram.window_start")
    fleet_end = _intake_rfc3339(fleet["window_end"], "stats-intake.json.fleet_ram.window_end")
    if fleet_end - fleet_start != _dt.timedelta(days=INTAKE_WINDOW_DAYS):
        fail(f"stats-intake.json.fleet_ram: the window is exactly {INTAKE_WINDOW_DAYS} days")
    if fleet["k_anonymity_min"] != INTAKE_K_ANONYMITY_MIN:
        fail(f"stats-intake.json.fleet_ram.k_anonymity_min must be {INTAKE_K_ANONYMITY_MIN}")
    _intake_int(fleet["provider_total"], "stats-intake.json.fleet_ram.provider_total")
    _intake_int(fleet["provider_suppressed"], "stats-intake.json.fleet_ram.provider_suppressed")
    if not isinstance(fleet["classes"], list) or [c.get("ram_gb_floor") if isinstance(c, dict) else None for c in fleet["classes"]] != list(FLEET_RAM_CLASS_FLOORS):
        fail("stats-intake.json.fleet_ram.classes must be exactly the eleven class floors in order")
    for cindex, cls in enumerate(fleet["classes"]):
        clabel = f"stats-intake.json.fleet_ram.classes[{cindex}]"
        c = _intake_closed(cls, STATS_INTAKE_CLASS_KEYS, clabel)
        _intake_bool(c["suppressed"], f"{clabel}.suppressed")
        count = _intake_int(c["provider_count"], f"{clabel}.provider_count", nullable=True)
        if c["suppressed"] != (count is None):
            fail(f"{clabel}: provider_count is null exactly when suppressed")
        if count is not None and count < INTAKE_K_ANONYMITY_MIN:
            fail(f"{clabel}: an unsuppressed class must hold at least k providers")
    emitted = sum(c["provider_count"] for c in fleet["classes"] if c["provider_count"] is not None)
    if emitted + fleet["provider_suppressed"] != fleet["provider_total"]:
        fail("stats-intake.json.fleet_ram: provider_total must equal the emitted counts plus provider_suppressed")
    methodology = _intake_closed(top["methodology"], STATS_INTAKE_METHODOLOGY_KEYS, "stats-intake.json.methodology")
    for key in STATS_INTAKE_METHODOLOGY_KEYS:
        if not isinstance(methodology[key], str) or not methodology[key]:
            fail(f"stats-intake.json.methodology.{key} must be a non-empty string")
    return top


def validate_model_admission_intake_source(data: bytes) -> dict:
    """Closed-schema parse of `model_admission_intake_offer_counts.v1`
    (SPEC-047 v0.1.6)."""
    obj = strict_json(data, "model-admission-intake.json")
    top = _intake_closed(obj, MODEL_ADMISSION_INTAKE_KEYS, "model-admission-intake.json")
    if top["schema"] != MODEL_ADMISSION_INTAKE_SCHEMA:
        fail(f"model-admission-intake.json: schema must be {MODEL_ADMISSION_INTAKE_SCHEMA}")
    if not isinstance(top["nonce"], str) or not INTAKE_WINDOW_ID_RE.fullmatch(top["nonce"]):
        fail("model-admission-intake.json.nonce must be 32-hex (one build, one byte string)")
    generated = _intake_rfc3339(top["generated_at"], "model-admission-intake.json.generated_at")
    start = _intake_rfc3339(top["window_start"], "model-admission-intake.json.window_start")
    end = _intake_rfc3339(top["window_end"], "model-admission-intake.json.window_end")
    if end != generated or start != generated - _dt.timedelta(days=30):
        fail("model-admission-intake.json: window_end must equal generated_at and window_start generated_at - 30 days")
    if top["k_anonymity_min"] != INTAKE_K_ANONYMITY_MIN:
        fail(f"model-admission-intake.json.k_anonymity_min must be {INTAKE_K_ANONYMITY_MIN}")
    if not isinstance(top["rows"], list):
        fail("model-admission-intake.json.rows must be an array")
    previous = None
    for index, row in enumerate(top["rows"]):
        label = f"model-admission-intake.json.rows[{index}]"
        r = _intake_closed(row, MODEL_ADMISSION_INTAKE_ROW_KEYS, label)
        key = r["catalog_model_key"]
        if not isinstance(key, str) or not INTAKE_MODEL_KEY_RE.fullmatch(key):
            fail(f"{label}.catalog_model_key must be a normalized key")
        if previous is not None and key.encode() <= previous.encode():
            fail("model-admission-intake.json.rows must ascend by catalog_model_key with no repeats")
        previous = key
        count = _intake_int(r["distinct_provider_offer_count"], f"{label}.distinct_provider_offer_count", nullable=True)
        _intake_bool(r["suppressed"], f"{label}.suppressed")
        if r["suppressed"] != (count is None):
            fail(f"{label}: distinct_provider_offer_count is null exactly when suppressed")
        if count is not None and count < INTAKE_K_ANONYMITY_MIN:
            fail(f"{label}: an unsuppressed count must be at least k")
    return top


def validate_model_admission_pool_proven_source(data: bytes) -> dict:
    """Closed-schema parse of `model_admission_pool_proven.v1` (SPEC-047-R012),
    the only source a §16.9 pool-proven value may cite."""
    label = MODEL_ADMISSION_POOL_PROVEN_FILE
    obj = strict_json(data, label)
    top = _intake_closed(obj, MODEL_ADMISSION_INTAKE_KEYS, label)
    if top["schema"] != MODEL_ADMISSION_POOL_PROVEN_SCHEMA:
        fail(f"{label}: schema must be {MODEL_ADMISSION_POOL_PROVEN_SCHEMA}")
    if not isinstance(top["nonce"], str) or not INTAKE_WINDOW_ID_RE.fullmatch(top["nonce"]):
        fail(f"{label}.nonce must be 32-hex (one build, one byte string)")
    generated = _intake_rfc3339(top["generated_at"], f"{label}.generated_at")
    start = _intake_rfc3339(top["window_start"], f"{label}.window_start")
    end = _intake_rfc3339(top["window_end"], f"{label}.window_end")
    if end != generated or start != generated - _dt.timedelta(days=30):
        fail(f"{label}: window_end must equal generated_at and window_start generated_at - 30 days")
    if top["k_anonymity_min"] != INTAKE_K_ANONYMITY_MIN:
        fail(f"{label}.k_anonymity_min must be {INTAKE_K_ANONYMITY_MIN}")
    if not isinstance(top["rows"], list):
        fail(f"{label}.rows must be an array")
    previous = None
    for index, row in enumerate(top["rows"]):
        where = f"{label}.rows[{index}]"
        r = _intake_closed(row, frozenset(MODEL_ADMISSION_POOL_PROVEN_ROW_KEYS), where)
        if r["artifact_hash_algorithm"] not in INTAKE_POOL_PROVEN_ALGORITHMS:
            fail(f"{where}.artifact_hash_algorithm must be one of {INTAKE_POOL_PROVEN_ALGORITHMS}")
        _intake_digest(r["artifact_hash"], f"{where}.artifact_hash", nullable=False)
        key = (r["artifact_hash_algorithm"].encode(), r["artifact_hash"].encode())
        if previous is not None and key <= previous:
            fail(f"{label}.rows must ascend by artifact_hash_algorithm then artifact_hash with no repeats")
        previous = key
        suppressed = _intake_bool(r["suppressed"], f"{where}.suppressed")
        paid = _intake_int(r["paid_request_count"], f"{where}.paid_request_count", minimum=1, nullable=True)
        distinct = _intake_int(r["distinct_provider_count"], f"{where}.distinct_provider_count", minimum=INTAKE_K_ANONYMITY_MIN, nullable=True)
        if suppressed != (paid is None) or suppressed != (distinct is None):
            fail(f"{where}: paid_request_count and distinct_provider_count are null exactly when suppressed")
        if r["license_id"] is not None and (not isinstance(r["license_id"], str) or not r["license_id"].strip() or len(r["license_id"]) > 128):
            fail(f"{where}.license_id must be null or a non-empty string")
        digest = _intake_digest(r["probe_evidence_digest"], f"{where}.probe_evidence_digest")
        at = _intake_rfc3339(r["probe_evaluated_at"], f"{where}.probe_evaluated_at", nullable=True)
        if (digest is None) != (at is None):
            fail(f"{where}: probe_evidence_digest and probe_evaluated_at are null together")
        if at is not None and not (generated - _dt.timedelta(days=30) <= at <= generated):
            fail(f"{where}.probe_evaluated_at must lie in the trailing 30 days (a current passing record)")
    return top


def pool_proven_value_from_source(frame: dict, source_sha256: str, algorithm: str, artifact_hash: str) -> dict | None:
    """SPEC-023 §16.9: the closed pool-proven value for one exact pair,
    re-derived from the retained frame; None when the frame has no row."""
    row = next((r for r in frame["rows"] if r["artifact_hash_algorithm"] == algorithm and r["artifact_hash"] == artifact_hash), None)
    if row is None:
        return None
    value = {key: row[key] for key in MODEL_ADMISSION_POOL_PROVEN_ROW_KEYS}
    value["window_start"] = frame["window_start"]
    value["window_end"] = frame["window_end"]
    value["source_sha256"] = source_sha256
    return value


def intake_verified_artifact_pairs(artifact_obj: dict | None, key: str) -> list[tuple[str, str]]:
    """(hash_algorithm, hash) of every verified artifact of the key."""
    if artifact_obj is None:
        return []
    model = (artifact_obj.get("models") or {}).get(key) or {}
    out = []
    for artifact in (model.get("artifacts") or {}).values():
        if isinstance(artifact, dict) and artifact.get("verification_status") == "verified":
            out.append((artifact.get("hash_algorithm"), artifact.get("hash")))
    return out


def validate_pool_proven_evidence(value: object, *, key: str, thresholds: dict, artifact_obj: dict | None,
                                  sources: "IntakeSources", cited: set[str], release_generated: _dt.datetime, label: str) -> None:
    """SPEC-023 §16.9 admission: the closed value equals the retained
    SPEC-047-R012 row for an exact verified artifact pair of the key,
    unsuppressed, at or above both floors, with a licence and a current
    passing known-answer record; the frame is at most 24 hours older than
    the release."""
    v = _intake_closed(value, POOL_PROVEN_VALUE_KEYS, f"{label}.pool_proven_evidence")
    source_digest = _intake_digest(v["source_sha256"], f"{label}.pool_proven_evidence.source_sha256", nullable=False)
    frame, digest = sources.pool_proven()
    cited.add(MODEL_ADMISSION_POOL_PROVEN_FILE)
    if source_digest != digest:
        fail(f"{label}.pool_proven_evidence.source_sha256 names no retained {MODEL_ADMISSION_POOL_PROVEN_FILE}")
    frame_generated = _intake_rfc3339(frame["generated_at"], f"{MODEL_ADMISSION_POOL_PROVEN_FILE}.generated_at")
    if frame_generated > release_generated:
        fail(f"{label}: {MODEL_ADMISSION_POOL_PROVEN_FILE} was generated after the intake decision; it cannot be evidence for it")
    if release_generated - frame_generated > INTAKE_POOL_PROVEN_MAX_AGE:
        fail(f"{label}: {MODEL_ADMISSION_POOL_PROVEN_FILE} was generated more than 24 hours before the release (SPEC-023 §16.9)")
    pair = (v["artifact_hash_algorithm"], v["artifact_hash"])
    if pair not in intake_verified_artifact_pairs(artifact_obj, key):
        fail(f"{label}: the pool-proven pair is not a verified artifact of {key!r} in the artifact feed")
    expected = pool_proven_value_from_source(frame, digest, *pair)
    if expected is None:
        fail(f"{label}: the retained {MODEL_ADMISSION_POOL_PROVEN_FILE} has no row for the pool-proven pair")
    # Type-exact comparison: JSON true never equals 1, nor 120 equal 120.0.
    differing = sorted(k for k in POOL_PROVEN_VALUE_KEYS if type(v[k]) is not type(expected[k]) or v[k] != expected[k])
    if differing:
        fail(f"{label}.pool_proven_evidence disagrees with the retained source on {differing}")
    if v["suppressed"]:
        fail(f"{label}: a suppressed pool-proven value satisfies no floor")
    if v["paid_request_count"] < thresholds["intake_pool_paid_request_floor"]:
        fail(f"{label}: paid_request_count is below intake_pool_paid_request_floor")
    if v["distinct_provider_count"] < thresholds["INTAKE_OFFER_FLOOR"]:
        fail(f"{label}: distinct_provider_count is below INTAKE_OFFER_FLOOR")
    if v["probe_evidence_digest"] is None:
        fail(f"{label}: no current passing known-answer record for the pair (SPEC-047-R011)")
    if v["license_id"] is None:
        fail(f"{label}: no agreed licence for the pair (§16.1 P3)")


def select_intake_window(stats_intake: dict, as_of: _dt.datetime) -> dict | None:
    """SPEC-023 §16.2(a) [v0.10.4]: the complete window with the latest
    window_start whose window_end is within one cadence period before as_of."""
    cutoff = as_of - _dt.timedelta(days=INTAKE_CADENCE_DAYS)
    best = None
    for window in stats_intake["unmatched_models"]["windows"]:
        end = _intake_rfc3339(window["window_end"], "window_end")
        if end < cutoff or end > as_of:
            continue
        if best is None or window["window_start"] > best["window_start"]:
            best = window
    return best


class IntakeSources:
    """The operator's retained coordinator responses for one release
    (SPEC-023 §16.8 rule 9), loaded lazily and validated once."""

    def __init__(self, audit_dir: pathlib.Path | None, release_id: str):
        self.dir = None if audit_dir is None else audit_dir / release_id
        self._stats = None
        self._stats_bytes = None
        self._offers = None
        self._offers_bytes = None
        self._pool_proven = None
        self._pool_proven_bytes = None

    def _read(self, name: str) -> bytes:
        if self.dir is None:
            fail(f"intake-decision: a coordinator source was cited but no intake audit store was given; pass --intake-audit-dir (SPEC-023 §16.8 rule 9)")
        path = self.dir / name
        if not path.is_file():
            fail(f"intake-decision: retained source {path} is missing from the intake audit store")
        if os.name == "posix" and path.stat().st_mode & 0o077:
            fail(f"intake-decision: retained source {path} must be mode 0600 (SPEC-023 §16.8 rule 9: the store is operator-private)")
        return path.read_bytes()

    def stats(self) -> tuple[dict, str]:
        if self._stats is None:
            self._stats_bytes = self._read("stats-intake.json")
            self._stats = validate_stats_intake_source(self._stats_bytes)
        return self._stats, sha256(self._stats_bytes)

    def offers(self) -> tuple[dict, str]:
        if self._offers is None:
            self._offers_bytes = self._read("model-admission-intake.json")
            self._offers = validate_model_admission_intake_source(self._offers_bytes)
        return self._offers, sha256(self._offers_bytes)

    def pool_proven(self) -> tuple[dict, str]:
        if self._pool_proven is None:
            self._pool_proven_bytes = self._read(MODEL_ADMISSION_POOL_PROVEN_FILE)
            self._pool_proven = validate_model_admission_pool_proven_source(self._pool_proven_bytes)
        return self._pool_proven, sha256(self._pool_proven_bytes)

    def uncited(self, cited: set[str]) -> list[str]:
        if self.dir is None or not self.dir.is_dir():
            return []
        return sorted(p.name for p in self.dir.iterdir() if p.is_file() and p.name not in cited)


def _intake_absent_pair(signals: dict, value_key: str, reason_key: str, label: str) -> None:
    value, reason = signals[value_key], signals[reason_key]
    if (value is None) != (reason is not None):
        fail(f"{label}: {reason_key} must be non-null exactly when {value_key} is null")
    if reason is not None and reason not in INTAKE_ABSENT_REASONS[reason_key]:
        fail(f"{label}.{reason_key}: unknown reason {reason!r}")


def validate_intake_admit_entry(entry: dict, thresholds: dict, candidate_obj: dict, artifact_obj: dict | None,
                                demand_obj: dict, demand_digest: str, sources: IntakeSources, cited: set[str], label: str,
                                v2: bool = False, release_generated: _dt.datetime | None = None) -> None:
    key = entry["model_key"]
    action = entry["action"]
    as_of = _intake_rfc3339(entry["as_of"], f"{label}.as_of")
    if entry["listed_since"] is not None:
        fail(f"{label}.listed_since must be null for {action}")
    # SPEC-023 §16.3 [v0.22.61]: admit_recommendable lists and promotes in one
    # release, so it carries the promotion object, validated separately.
    if action == "admit_listed":
        if entry["promotion"] is not None:
            fail(f"{label}.promotion must be null for admit_listed")
        if entry["operator_decision"] != "admitted":
            fail(f"{label}.operator_decision must be 'admitted' for admit_listed")
    signals = _intake_closed(entry["signals"], INTAKE_SIGNAL_KEYS, f"{label}.signals")
    clauses = INTAKE_ADMISSION_CLAUSES_V2 if v2 else INTAKE_ADMISSION_CLAUSES
    if entry["admission_clause"] not in clauses:
        fail(f"{label}.admission_clause must be one of {clauses}")
    if v2 and (entry["pool_proven_evidence"] is None) != (entry["admission_clause"] != "pool_proven"):
        fail(f"{label}.pool_proven_evidence is non-null exactly when admission_clause is pool_proven")
    if entry["fit_clause"] not in INTAKE_FIT_CLAUSES:
        fail(f"{label}.fit_clause must be one of {INTAKE_FIT_CLAUSES}")
    if _intake_bool(entry["coldstart_slot_used"], f"{label}.coldstart_slot_used") != (entry["admission_clause"] == "coldstart_slot"):
        fail(f"{label}: coldstart_slot_used is true exactly when admission_clause is coldstart_slot")
    # §16.1 P1: a verified artifact with min_ram_gb.
    verified_ram = intake_verified_min_ram(artifact_obj, key)
    if not verified_ram:
        fail(f"{label}: {key!r} has no verified artifact in the artifact feed (SPEC-023 §16.1 P1)")
    # Absent-reason pairs (rule 2).
    for value_key, reason_key in (
        ("openrouter_demand_rank", "demand_rank_absent_reason"),
        ("distinct_provider_offer_count", "distinct_provider_offer_absent_reason"),
        ("unmatched_model_request_count", "unmatched_model_request_absent_reason"),
        ("fleet_fit_fraction_ppm", "fleet_fit_absent_reason"),
    ):
        _intake_absent_pair(signals, value_key, reason_key, label)
    # Demand rank: always read from the release-bound signed feed.
    rank = _intake_int(signals["openrouter_demand_rank"], f"{label}.signals.openrouter_demand_rank", minimum=1, nullable=True)
    if _intake_digest(signals["demand_rank_source_sha256"], f"{label}.signals.demand_rank_source_sha256", nullable=False) != demand_digest:
        fail(f"{label}.signals.demand_rank_source_sha256 must equal the digest of the release-bound demand-rank.json")
    row_rank = (demand_obj["rows"].get(key) or {}).get("rank")
    if rank != row_rank:
        fail(f"{label}.signals.openrouter_demand_rank must equal demand-rank.json rows[{key!r}].rank ({row_rank!r})")
    # Provider offers (SPEC-047 v0.1.6).
    offer_count = _intake_int(signals["distinct_provider_offer_count"], f"{label}.signals.distinct_provider_offer_count", nullable=True)
    offer_suppressed = _intake_bool(signals["distinct_provider_offer_suppressed"], f"{label}.signals.distinct_provider_offer_suppressed")
    if offer_suppressed:
        fail(f"{label}: distinct_provider_offer_suppressed is always false in the public manifest (SPEC-023 §16.8 rule 4 [v0.10.4])")
    offer_digest = _intake_digest(signals["distinct_provider_offer_source_sha256"], f"{label}.signals.distinct_provider_offer_source_sha256")
    offer_reason = signals["distinct_provider_offer_absent_reason"]
    offer_start = _intake_rfc3339(signals["distinct_provider_offer_window_start"], f"{label}.signals.distinct_provider_offer_window_start", nullable=True)
    offer_end = _intake_rfc3339(signals["distinct_provider_offer_window_end"], f"{label}.signals.distinct_provider_offer_window_end", nullable=True)
    if (offer_digest is None) != (offer_reason in INTAKE_NO_SOURCE_REASONS):
        fail(f"{label}: distinct_provider_offer_source_sha256 is null exactly when the source was unavailable")
    if (offer_start is None) != (offer_digest is None) or (offer_end is None) != (offer_digest is None):
        fail(f"{label}: distinct_provider_offer_window_* are null exactly when the source digest is null")
    if offer_digest is not None:
        offers, digest = sources.offers()
        cited.add("model-admission-intake.json")
        if digest != offer_digest:
            fail(f"{label}.signals.distinct_provider_offer_source_sha256 does not equal the retained model-admission-intake.json digest")
        row = next((r for r in offers["rows"] if r["catalog_model_key"] == key), None)
        # SPEC-023 §16.8 rule 4 [v0.10.4]: the public manifest never
        # distinguishes a suppressed row from an absent one.
        expected_count = None if row is None else row["distinct_provider_offer_count"]
        if offer_count != expected_count:
            fail(f"{label}: distinct_provider_offer_count does not match the retained source ({expected_count!r})")
        if expected_count is None and offer_reason != "no_observations":
            fail(f"{label}: an absent or suppressed source row records no_observations")
        if signals["distinct_provider_offer_window_start"] != offers["window_start"] or signals["distinct_provider_offer_window_end"] != offers["window_end"]:
            fail(f"{label}: distinct_provider_offer_window_* must equal the retained source window")
    elif offer_count is not None:
        fail(f"{label}: an unavailable offer source cannot carry a value")
    # Buyer demand + fleet fit (SPEC-017 v0.2.1).
    unmatched_count = _intake_int(signals["unmatched_model_request_count"], f"{label}.signals.unmatched_model_request_count", nullable=True)
    unmatched_suppressed = _intake_bool(signals["unmatched_model_request_suppressed"], f"{label}.signals.unmatched_model_request_suppressed")
    unmatched_digest = _intake_digest(signals["unmatched_model_request_source_sha256"], f"{label}.signals.unmatched_model_request_source_sha256")
    unmatched_reason = signals["unmatched_model_request_absent_reason"]
    fleet_ppm = _intake_int(signals["fleet_fit_fraction_ppm"], f"{label}.signals.fleet_fit_fraction_ppm", nullable=True)
    fleet_digest = _intake_digest(signals["fleet_fit_source_sha256"], f"{label}.signals.fleet_fit_source_sha256")
    fleet_reason = signals["fleet_fit_absent_reason"]
    if unmatched_suppressed:
        fail(f"{label}: unmatched_model_request_suppressed is always false against a macprovider.stats-intake.v1 source")
    if unmatched_reason == "spec017_amendment_not_landed" and spec017_intake_amendment_landed():
        fail(f"{label}: spec017_amendment_not_landed is not a valid reason once CONFORMANCE.json records SPEC-017 >= 0.2.1 (SPEC-023 §16.7); use source_unavailable")
    if (unmatched_digest is None) != (unmatched_reason in INTAKE_NO_SOURCE_REASONS):
        fail(f"{label}: unmatched_model_request_source_sha256 is null exactly when the source was unavailable or not landed")
    if (fleet_digest is None) != (fleet_reason == "source_unavailable"):
        fail(f"{label}: fleet_fit_source_sha256 is null exactly when the source was unavailable")
    if unmatched_digest is not None and fleet_digest is not None and unmatched_digest != fleet_digest:
        fail(f"{label}: unmatched_model_request_source_sha256 and fleet_fit_source_sha256 name one response and must be equal")
    window_id = signals["unmatched_model_request_window_id"]
    window_start = _intake_rfc3339(signals["unmatched_model_request_window_start"], f"{label}.signals.unmatched_model_request_window_start", nullable=True)
    window_end = _intake_rfc3339(signals["unmatched_model_request_window_end"], f"{label}.signals.unmatched_model_request_window_end", nullable=True)
    triple_present = window_id is not None
    if (window_start is None) != (not triple_present) or (window_end is None) != (not triple_present):
        fail(f"{label}: unmatched_model_request_window_id/start/end are null together")
    if triple_present and (not isinstance(window_id, str) or not INTAKE_WINDOW_ID_RE.fullmatch(window_id)):
        fail(f"{label}.signals.unmatched_model_request_window_id must be 32-hex")
    if unmatched_count is not None and not triple_present:
        fail(f"{label}: a non-null unmatched_model_request_count needs its window triple")
    if unmatched_digest is not None or fleet_digest is not None:
        stats, digest = sources.stats()
        cited.add("stats-intake.json")
        if unmatched_digest is not None and unmatched_digest != digest:
            fail(f"{label}.signals.unmatched_model_request_source_sha256 does not equal the retained stats-intake.json digest")
        if fleet_digest is not None and fleet_digest != digest:
            fail(f"{label}.signals.fleet_fit_source_sha256 does not equal the retained stats-intake.json digest")
        if unmatched_digest is not None:
            selected = select_intake_window(stats, as_of)
            if selected is None:
                if unmatched_reason != "incomplete_window" or triple_present:
                    fail(f"{label}: no complete window qualifies within {INTAKE_CADENCE_DAYS} days of as_of; record incomplete_window with a null window triple")
            else:
                if not triple_present or window_id != selected["window_id"] or signals["unmatched_model_request_window_start"] != selected["window_start"] or signals["unmatched_model_request_window_end"] != selected["window_end"]:
                    fail(f"{label}: the unmatched window triple must name the selected window {selected['window_id']}")
                for threshold_key, parameter_key in INTAKE_THRESHOLD_TO_PARAMETER.items():
                    if thresholds[threshold_key] != selected["parameters"][parameter_key]:
                        fail(f"{label}: thresholds.{threshold_key} ({thresholds[threshold_key]}) differs from the selected window's parameters.{parameter_key} ({selected['parameters'][parameter_key]})")
                bucket = next((b for b in selected["buckets"] if b["model_key"] == key), None)
                expected = None if bucket is None else bucket["lower_bound"]
                if unmatched_count != expected:
                    fail(f"{label}: unmatched_model_request_count must equal the selected window's lower_bound for {key!r} ({expected!r})")
                if bucket is None and unmatched_reason != "no_observations":
                    fail(f"{label}: a key with no bucket in the selected window records no_observations")
        if fleet_digest is not None:
            fleet = stats["fleet_ram"]
            expected_ppm = max((fleet_fit_fraction_ppm(fleet, ram) for ram in verified_ram), key=lambda v: -1 if v is None else v)
            if fleet_ppm != expected_ppm:
                fail(f"{label}: fleet_fit_fraction_ppm must equal the value evaluated from the retained fleet_ram ({expected_ppm!r})")
            if expected_ppm is None and fleet_reason != "no_observations":
                fail(f"{label}: an empty fleet records no_observations")
            if signals["fleet_fit_window_start"] != fleet["window_start"] or signals["fleet_fit_window_end"] != fleet["window_end"]:
                fail(f"{label}: fleet_fit_window_* must equal the retained fleet_ram window")
    else:
        if unmatched_count is not None or fleet_ppm is not None or triple_present:
            fail(f"{label}: an unavailable stats-intake source cannot carry values or a window")
    fleet_start = _intake_rfc3339(signals["fleet_fit_window_start"], f"{label}.signals.fleet_fit_window_start", nullable=True)
    fleet_end = _intake_rfc3339(signals["fleet_fit_window_end"], f"{label}.signals.fleet_fit_window_end", nullable=True)
    if (fleet_start is None) != (fleet_digest is None) or (fleet_end is None) != (fleet_digest is None):
        fail(f"{label}: fleet_fit_window_* are null exactly when the source digest is null")
    # Rule 3: staleness per signal and the envelope.
    windows = [w for w in (offer_end, window_end, fleet_end) if w is not None]
    starts = [w for w in (offer_start, window_start, fleet_start) if w is not None]
    cutoff = as_of - _dt.timedelta(days=INTAKE_CADENCE_DAYS)
    for end in windows:
        if end < cutoff:
            fail(f"{label}: a signal window ends more than {INTAKE_CADENCE_DAYS} days before as_of (stale evidence)")
    env_start = _intake_rfc3339(entry["observation_window_start"], f"{label}.observation_window_start", nullable=True)
    env_end = _intake_rfc3339(entry["observation_window_end"], f"{label}.observation_window_end", nullable=True)
    if windows:
        if env_start != min(starts) or env_end != max(windows):
            fail(f"{label}: observation_window_* must be the envelope of the non-null signal windows")
    elif env_start is not None or env_end is not None:
        fail(f"{label}: observation_window_* must be null when no windowed signal participates")
    # Rule 4 and §16.3: the selected clause must be satisfied by an unsuppressed value.
    clause = entry["admission_clause"]
    if clause == "demand_rank":
        if rank is None or rank > thresholds["INTAKE_DEMAND_RANK_MAX"]:
            fail(f"{label}: demand_rank clause is not satisfied (rank {rank!r} vs INTAKE_DEMAND_RANK_MAX)")
    elif clause == "provider_offer":
        if offer_count is None or offer_count < thresholds["INTAKE_OFFER_FLOOR"]:
            fail(f"{label}: provider_offer clause is not satisfied")
    elif clause == "buyer_request":
        if unmatched_count is None or unmatched_count < thresholds["INTAKE_BUYER_REQUEST_FLOOR"]:
            fail(f"{label}: buyer_request clause is not satisfied")
    elif clause == "pool_proven":
        validate_pool_proven_evidence(entry["pool_proven_evidence"], key=key, thresholds=thresholds, artifact_obj=artifact_obj,
                                      sources=sources, cited=cited, release_generated=release_generated, label=label)
    fit = entry["fit_clause"]
    if fit == "fleet_fit":
        if fleet_ppm is None or fleet_ppm < thresholds["INTAKE_FLEET_FIT_MIN_PCT"] * 10_000:
            fail(f"{label}: fleet_fit clause is not satisfied")
    else:
        target = intake_tier_target_gb(thresholds["tier_target"])
        if min(verified_ram) + INTAKE_SAFETY_MARGIN_GB > target:
            fail(f"{label}: tier_target clause is not satisfied (best verified artifact needs {min(verified_ram) + INTAKE_SAFETY_MARGIN_GB} GB > {target} GB)")


def validate_intake_promote_entry(entry: dict, candidate_obj: dict, artifact_obj: dict | None, demand_obj: dict, demand_digest: str, label: str,
                                  release_id: str | None = None) -> None:
    key = entry["model_key"]
    action = entry["action"]
    as_of = _intake_rfc3339(entry["as_of"], f"{label}.as_of")
    if entry["operator_decision"] != "promoted":
        fail(f"{label}.operator_decision must be 'promoted' for {action}")
    # admit_recommendable: the admission half (signals, clauses, windows,
    # listed_since null) is validated by validate_intake_admit_entry.
    if action == "promote_recommendable":
        for field in ("signals", "admission_clause", "fit_clause", "pool_proven_evidence"):
            if entry.get(field) is not None:
                fail(f"{label}.{field} must be null for promote_recommendable")
        if _intake_bool(entry["coldstart_slot_used"], f"{label}.coldstart_slot_used"):
            fail(f"{label}.coldstart_slot_used must be false for promote_recommendable")
        if entry["observation_window_start"] is not None or entry["observation_window_end"] is not None:
            fail(f"{label}.observation_window_* must be null for promote_recommendable")
        listed_since = _intake_rfc3339(entry["listed_since"], f"{label}.listed_since")
        if listed_since > as_of:
            fail(f"{label}.listed_since must not be after as_of")
    # SPEC-023 §16.11 rule 4: `conformance_owed` is the one optional promotion
    # key, and only `true` is a value (absent means the record is required now).
    promotion_keys = INTAKE_PROMOTION_KEYS
    if isinstance(entry["promotion"], dict) and "conformance_owed" in entry["promotion"]:
        promotion_keys = INTAKE_PROMOTION_KEYS | {"conformance_owed"}
    promotion = _intake_closed(entry["promotion"], promotion_keys, f"{label}.promotion")
    conformance_owed = "conformance_owed" in promotion
    if conformance_owed and promotion["conformance_owed"] is not True:
        fail(f"{label}.promotion.conformance_owed must be true when present")
    if promotion["rate_class"] not in RATE_CLASSES:
        fail(f"{label}.promotion.rate_class must be a §3.3.1 rate class")
    # §3.7 / v0.10.1 rule 2: the key's rate_class lives on its artifact-feed
    # model entry, never on the candidate row.
    feed_rate_class = (((artifact_obj or {}).get("models") or {}).get(key) or {}).get("rate_class")
    if promotion["rate_class"] != feed_rate_class:
        fail(f"{label}.promotion.rate_class must equal the artifact feed's rate_class for {key!r} ({feed_rate_class!r})")
    if promotion["rate_row_resolved"] is not True:
        fail(f"{label}.promotion.rate_row_resolved must be true")
    rate_source_digest = _intake_digest(promotion["rate_card_source_sha256"], f"{label}.promotion.rate_card_source_sha256", nullable=False)
    if RATE_CARD_SOURCE_PATH.exists() and rate_source_digest != sha256(RATE_CARD_SOURCE_PATH.read_bytes()):
        fail(f"{label}.promotion.rate_card_source_sha256 must equal the digest of rate-card-source.json")
    if promotion["demand_rank_recommendable"] is not True:
        fail(f"{label}.promotion.demand_rank_recommendable must be true")
    if (demand_obj["rows"].get(key) or {}).get("recommendable") is not True:
        fail(f"{label}: demand-rank.json rows[{key!r}].recommendable is not true")
    if _intake_digest(promotion["demand_rank_source_sha256"], f"{label}.promotion.demand_rank_source_sha256", nullable=False) != demand_digest:
        fail(f"{label}.promotion.demand_rank_source_sha256 must equal the digest of the release-bound demand-rank.json")
    row = candidate_obj["rows"].get(key) or {}
    provenance = ((row.get("bench_gate") or {}).get("provenance") or {}).get("source")
    if promotion["bench_provenance_source"] != provenance or provenance == "omlx_seeded":
        fail(f"{label}.promotion.bench_provenance_source must equal the row's provenance and not be omlx_seeded")
    reference = promotion["operator_admission_reference"]
    if not isinstance(reference, str) or not reference.strip() or len(reference) > 256:
        fail(f"{label}.promotion.operator_admission_reference must be a non-empty string")
    require_buyer_ux_conformance(key, row, label, conformance_owed=conformance_owed, release_id=release_id)


def require_buyer_ux_conformance(key: str, row: dict, label: str, *, conformance_owed: bool = False,
                                 release_id: str | None = None) -> None:
    """SPEC-023 §16.11 (#2107): a key is promoted to `recommendable` only with
    a buyer-UX conformance record that passes for every capability its served
    model advertises on /v1/models. Rule 4: a first promotion (no record yet)
    marked `conformance_owed` goes ahead when the record file holds the key's
    owed entry for the served model; an existing record always decides."""
    module = BUYER_UX
    model_id = row.get("served_model_id") or row.get("model_id") or key
    try:
        module.require_promotable(key, model_id, module.advertised_capabilities(model_id), BUYER_UX_CONFORMANCE_PATH,
                                  conformance_owed=conformance_owed, release_id=release_id)
    except module.ConformanceError as err:
        fail(f"{label}: {err}")


def validate_intake_decision(
    data: bytes,
    *,
    release_id: str,
    candidate_obj: dict,
    artifact_obj: dict | None,
    demand_obj: dict,
    demand_bytes: bytes,
    previous_tiers: dict[str, int] | None,
    audit_dir: pathlib.Path | None,
    previous_statuses: dict[str, str] | None = None,
) -> dict:
    """SPEC-023 §16.8 / AC-CAT-21: the closed manifest, one entry per tier
    change, every signal re-derived from the retained sources, and the
    §16.3 rule re-evaluated for every entry. Fails closed on any
    disagreement."""
    obj = strict_json(data, "intake-decision.json")
    top = _intake_closed(obj, frozenset({"schema_version", "release_id", "generated_at", "thresholds", "decisions"}), "intake-decision")
    if top["schema_version"] not in (INTAKE_DECISION_SCHEMA, INTAKE_DECISION_SCHEMA_V2):
        fail(f"intake-decision.schema_version must be {INTAKE_DECISION_SCHEMA} or {INTAKE_DECISION_SCHEMA_V2}")
    v2 = top["schema_version"] == INTAKE_DECISION_SCHEMA_V2
    if top["release_id"] != release_id:
        fail(f"intake-decision.release_id must equal the release id {release_id!r}")
    release_generated = _intake_rfc3339(top["generated_at"], "intake-decision.generated_at")
    thresholds = validate_intake_thresholds(top["thresholds"], v2=v2)
    if not isinstance(top["decisions"], list):
        fail("intake-decision.decisions must be an array")
    current_tiers = candidate_admission_tiers(candidate_obj)
    expected_actions: dict[str, str] = {}
    if previous_tiers is not None:
        for key in intake_transitions(previous_tiers, current_tiers):
            previous = previous_tiers.get(key, 0)
            tier = current_tiers[key]
            if tier == 2 and previous == 1:
                expected_actions[key] = "promote_recommendable"
            elif tier == 2:
                # SPEC-023 §16.3 [v0.22.61]: a key absent from the previous
                # release, or `candidate` in it, may be listed and promoted in
                # one release (admit_recommendable). A `blocked` key, or one
                # whose previous status is unknown, is listed first.
                if key in previous_tiers:
                    status = None if previous_statuses is None else previous_statuses.get(key)
                    if status != "candidate":
                        fail(f"intake-decision: {key!r} was {status or 'of unknown status'} in the previous release; "
                             "admit_recommendable needs a key absent from it or `candidate` in it, so admit it as "
                             "listed first (SPEC-023 §16.3)")
                expected_actions[key] = "admit_recommendable"
            else:
                expected_actions[key] = "admit_listed"
    demand_digest = sha256(demand_bytes)
    sources = IntakeSources(audit_dir, release_id)
    cited: set[str] = set()
    seen: set[str] = set()
    coldstart = 0
    for index, entry in enumerate(top["decisions"]):
        label = f"intake-decision.decisions[{index}]"
        e = _intake_closed(entry, INTAKE_DECISION_KEYS_V2 if v2 else INTAKE_DECISION_KEYS, label)
        key = e["model_key"]
        if not isinstance(key, str) or not INTAKE_MODEL_KEY_RE.fullmatch(key) or key in seen:
            fail(f"{label}.model_key must be a unique normalized key")
        seen.add(key)
        if key not in candidate_obj["rows"]:
            fail(f"{label}: {key!r} is not a candidate-catalog row")
        if e["action"] not in INTAKE_ACTIONS:
            fail(f"{label}.action must be one of {INTAKE_ACTIONS}")
        if previous_tiers is not None:
            if key not in expected_actions:
                fail(f"{label}: {key!r} is not admitted or promoted by this release (SPEC-023 §16.8 rule 1)")
            if expected_actions[key] != e["action"]:
                fail(f"{label}.action must be {expected_actions[key]} for {key!r}")
        elif current_tiers[key] < (1 if e["action"] == "admit_listed" else 2):
            fail(f"{label}: {key!r} is not at the tier its action implies")
        if not isinstance(e["operator_role"], str) or not e["operator_role"].strip():
            fail(f"{label}.operator_role must be a non-empty string")
        if e["action"] in ("admit_listed", "admit_recommendable"):
            validate_intake_admit_entry(e, thresholds, candidate_obj, artifact_obj, demand_obj, demand_digest, sources, cited, label,
                                        v2=v2, release_generated=release_generated)
            if e["coldstart_slot_used"]:
                coldstart += 1
        if e["action"] in ("promote_recommendable", "admit_recommendable"):
            validate_intake_promote_entry(e, candidate_obj, artifact_obj, demand_obj, demand_digest, label, release_id=release_id)
    if previous_tiers is not None:
        missing = sorted(set(expected_actions) - seen)
        if missing:
            fail(f"intake-decision: no entry for admitted/promoted key(s) {missing} (SPEC-023 §16.8 rule 1)")
    if coldstart > thresholds["INTAKE_COLDSTART_SLOTS"]:
        fail(f"intake-decision: {coldstart} coldstart_slot entries exceed INTAKE_COLDSTART_SLOTS")
    uncited = sources.uncited(cited)
    if uncited:
        fail(f"intake-decision: retained source file(s) not cited by the manifest: {uncited}")
    return top


def cmd_intake_pool_proven_value(release_id: str, model_key: str, audit_dir: pathlib.Path | None, artifact_hash: str | None) -> None:
    """SPEC-023 §16.9: print the closed pool_proven_evidence value for one
    candidate key, derived from the retained SPEC-047-R012 frame and the
    committed artifact feed, so no operator assembles it by hand. Exactly one
    verified artifact pair of the key must have a row (or --artifact-hash
    names it); the value is printed whatever its floors, and the generator
    still decides admission."""
    if not INTAKE_MODEL_KEY_RE.fullmatch(model_key):
        fail(f"intake-pool-proven-value: {model_key!r} is not a normalized key")
    if artifact_hash is not None and not HEX64.fullmatch(artifact_hash):
        fail("intake-pool-proven-value: --artifact-hash must be lowercase 64-hex")
    artifact_obj = json.loads(ARTIFACT_SOURCE_PATH.read_bytes()) if ARTIFACT_SOURCE_PATH.exists() else None
    pairs = [pair for pair in intake_verified_artifact_pairs(artifact_obj, model_key) if artifact_hash is None or pair[1] == artifact_hash]
    if not pairs:
        fail(f"intake-pool-proven-value: {model_key!r} has no verified artifact{'' if artifact_hash is None else ' with that hash'} in the artifact feed source")
    sources = IntakeSources(audit_dir if audit_dir is not None else default_intake_audit_dir(), release_id)
    frame, digest = sources.pool_proven()
    values = [v for v in (pool_proven_value_from_source(frame, digest, *pair) for pair in pairs) if v is not None]
    if len(values) != 1:
        fail(f"intake-pool-proven-value: {len(values)} verified artifact pairs of {model_key!r} have a row in the retained frame; name one with --artifact-hash")
    print(json.dumps(values[0], indent=2, sort_keys=True))


def check_intake_decision_manifest(
    candidate_obj: dict,
    artifact_obj: dict | None,
    demand_obj: dict,
    demand_bytes: bytes,
    previous_tiers: dict[str, int] | None,
    audit_dir: pathlib.Path | None,
    previous_statuses: dict[str, str] | None = None,
) -> None:
    """Generate/verify hook: when the manifest is committed, validate it
    against the release inputs; a release whose manifest is absent is
    governed by require_intake_decision alone."""
    if not INTAKE_DECISION_PATH.exists():
        return
    validate_intake_decision(
        INTAKE_DECISION_PATH.read_bytes(),
        release_id=candidate_obj["version"],
        candidate_obj=candidate_obj,
        artifact_obj=artifact_obj,
        demand_obj=demand_obj,
        demand_bytes=demand_bytes,
        previous_tiers=previous_tiers,
        audit_dir=audit_dir,
        previous_statuses=previous_statuses,
    )


def generate(
    signer_key_id: str | None = None,
    previous_release_dir: pathlib.Path | None = None,
    activate_artifact_feed: bool = False,
    intake_audit_dir: pathlib.Path | None = None,
    market_peg: tuple[pathlib.Path, pathlib.Path, pathlib.Path, pathlib.Path] | None = None,
    market_pegged: bool = False,
) -> None:
    candidate_path = CATALOG_DIR / "autotune-candidates.json"
    demand_path = CATALOG_DIR / "demand-rank.json"
    rate_card_path = CATALOG_DIR / RATE_CARD_FEED_NAME
    candidate_obj = validate_candidate(candidate_path.read_bytes(), require_provenance=True)
    demand_obj = validate_demand(demand_path.read_bytes())
    candidate = canonical_bytes(candidate_obj)
    demand = canonical_bytes(demand_obj)
    ledger_before = validate_release_ledger(LEDGER_PATH.read_bytes()) if LEDGER_PATH.exists() else empty_release_ledger()
    state = artifact_feed_activation_state(candidate_obj, ledger_before, activate=activate_artifact_feed)
    if state == "activation":
        unmet = [detail for satisfied, detail in artifact_activation_prerequisites(candidate_obj, ledger_before) if not satisfied]
        if unmet:
            fail(
                "--activate-artifact-feed refused: the artifact feed is not activatable yet. "
                "Unmet prerequisites: " + "; ".join(unmet)
                + ". Run `catalog-release.py status` for the full activation checklist."
            )
    if state == "pre_activation":
        artifacts, artifact_obj = None, None
        if ARTIFACT_SOURCE_PATH.exists():
            # Structural only: the committed source may still carry unmeasured
            # `size_bytes` and may lag a candidate-catalog change, and a
            # pre-activation release must keep producing the rate-card-bound
            # four-feed set unchanged. Candidate consistency is an activation-time
            # prerequisite (`status`), not a gate on the four-feed train.
            validate_artifact_source(ARTIFACT_SOURCE_PATH.read_bytes())
    else:
        if not ARTIFACT_SOURCE_PATH.exists():
            fail(
                f"generate: this release is artifact-bound but {ARTIFACT_SOURCE_PATH.name} is missing; "
                "the published feed must be reproducible from named release inputs"
            )
        artifacts, artifact_obj = resolve_artifact_feed(candidate, candidate_obj)
    rate_classes = artifact_rate_classes(artifact_obj) if artifact_obj is not None else {}
    # The market replay gate is scoped to releases that claim market provenance:
    # either the operator passed --market-pegged or committed the provenance bind.
    # Manual/non-market rate-card edits remain governed by parity plus activation
    # unchanged-rate-card checks; forcing a market bind there would block them.
    market_pegged = market_pegged or MARKET_PEG_BIND_PATH.exists()
    rate_card = resolve_rate_card(rate_classes, candidate_obj)
    rate_card_obj = validate_rate_card(rate_card)
    if market_peg is None and market_pegged:
        fail("generate: market-pegged releases require all four named --market-* paths")
    previous_release = None
    if artifact_obj is not None and previous_release_dir is not None:
        previous_release = load_previous_release(previous_release_dir, release_history(ledger_before, candidate_obj["version"]))
    if market_peg is not None:
        # Held rates and held demand weights are proved only against the
        # previous signed release; the replay against the release's own feeds
        # cannot tell a held rate from an edited one.
        if previous_release is None and latest_artifact_bound_release(release_history(ledger_before, candidate_obj["version"])) is not None:
            fail("generate: a market-pegged release needs --previous-release-dir so held rows are checked against the previous signed release")
        validate_market_peg(
            *market_peg, candidate_obj, demand_obj, rate_card_obj,
            rate_classes=rate_classes if artifact_obj is not None else None,
            previous_release=previous_release,
        )
    if state == "activation":
        require_rate_card_unchanged_at_activation(rate_card_obj, release_history(ledger_before, candidate_obj["version"]))
    validate_release_inputs(candidate_obj, demand_obj, rate_card_obj)
    check_rate_card_parity(rate_card_obj, COORDINATOR_YAML_PATH.read_text()) if COORDINATOR_YAML_PATH.exists() else None
    if signer_key_id is not None and signer_key_id not in keyring():
        fail(f"cannot generate for unknown or retired signer key ID: {signer_key_id}")
    cb_policy = default_cb_policy(candidate, candidate_obj, signer_key_id=signer_key_id)
    cb_policy_obj = validate_cb_policy(cb_policy, candidate, candidate_obj, signer_key_id=signer_key_id)
    native_mtp_admission = resolve_native_mtp_admission(candidate_obj, artifact_obj, signer_key_id)
    native_mtp, native_mtp_obj, native_mtp_manifest, native_mtp_bank = native_mtp_admission or (None, None, None, None)
    tier2, tier2_obj, tier2_signer_key_id = require_tier2_catalog()
    check_tier2_binding(candidate, tier2)
    # Compute every derived artifact before mutating on-disk release state so a
    # binding/derivation failure cannot leave a partially updated ledger.
    manifest_bytes = manifest(
        candidate, demand, rate_card, cb_policy, candidate_obj, demand_obj, rate_card_obj, cb_policy_obj,
        signer_key_id=signer_key_id, tier2=tier2, tier2_obj=tier2_obj,
        tier2_signer_key_id=tier2_signer_key_id, artifacts=artifacts, artifact_obj=artifact_obj,
        native_mtp=native_mtp, native_mtp_obj=native_mtp_obj,
    )
    bindings = None
    intake_digest = intake_decision_digest()
    if artifact_obj is not None:
        history = release_history(ledger_before, candidate_obj["version"])
        require_no_artifact_rebinding(artifact_obj, history, previous_release)
        previous_tiers = previous_candidate_admission(candidate_obj, history, previous_release)
        require_intake_decision(
            candidate_obj,
            previous_tiers,
            intake_digest,
            activation=state == "activation",
        )
        check_intake_decision_manifest(
            candidate_obj, artifact_obj, demand_obj, demand_path.read_bytes(), previous_tiers,
            intake_audit_dir if intake_audit_dir is not None else default_intake_audit_dir(),
            previous_statuses=previous_candidate_statuses(candidate_obj, history, previous_release),
        )
        bindings = artifact_bindings(artifact_obj)
    binding_bytes = derive_tier2_identity_binding(candidate, candidate_obj)
    swift_text = generated_swift(candidate, demand, rate_card, cb_policy, signer_key_id, artifacts=artifacts)
    next_ledger = updated_release_ledger(manifest_bytes, bindings, intake_digest)
    rejected_go = generated_rejected_releases_go(validate_release_ledger(next_ledger))
    CATALOG_DIR.mkdir(parents=True, exist_ok=True)
    STATIC_DIR.mkdir(parents=True, exist_ok=True)
    candidate_path.write_bytes(candidate)
    demand_path.write_bytes(demand)
    rate_card_path.write_bytes(rate_card)
    (STATIC_DIR / "autotune-candidates.json").write_bytes(candidate)
    (STATIC_DIR / "demand-rank.json").write_bytes(demand)
    (STATIC_DIR / RATE_CARD_FEED_NAME).write_bytes(rate_card)
    CB_POLICY_FEED_PATH.write_bytes(cb_policy)
    (STATIC_DIR / CB_POLICY_FEED_NAME).write_bytes(cb_policy)
    if artifacts is not None:
        ARTIFACT_FEED_PATH.write_bytes(artifacts)
        (STATIC_DIR / ARTIFACT_FEED_NAME).write_bytes(artifacts)
    if native_mtp is not None:
        # The sidecar is generated; the manifest and bank are committed inputs
        # published beside it (SPEC-023 §12.5 Stage A, external assets).
        (CATALOG_DIR / NATIVE_MTP_ADMISSION_FEED_NAME).write_bytes(native_mtp)
        (STATIC_DIR / NATIVE_MTP_ADMISSION_FEED_NAME).write_bytes(native_mtp)
        (STATIC_DIR / NATIVE_MTP_MANIFEST_NAME).write_bytes(native_mtp_manifest)
        (STATIC_DIR / NATIVE_MTP_BANK_NAME).write_bytes(native_mtp_bank)
    SWIFT_GENERATED.write_text(swift_text)
    # A manifest signature covers exact bytes: a regenerated release.json that
    # differs drops the stale signature until the signing step re-signs it.
    if MANIFEST_SIGNATURE_PATH.exists() and (not MANIFEST_PATH.exists() or MANIFEST_PATH.read_bytes() != manifest_bytes):
        MANIFEST_SIGNATURE_PATH.unlink()
    MANIFEST_PATH.write_bytes(manifest_bytes)
    LEDGER_PATH.write_bytes(next_ledger)
    TIER2_BINDING_PATH.write_bytes(binding_bytes)
    if GO_REJECTED_RELEASES_GENERATED.parent.exists():
        GO_REJECTED_RELEASES_GENERATED.write_text(rejected_go)
    artifact_note = f" artifacts={sha256(artifacts)}" if artifacts is not None else ""
    print(
        f"generated catalog release {candidate_obj['version']} "
        f"candidate={sha256(candidate)} demand={sha256(demand)} rate_card={sha256(rate_card)} "
        f"tier2_binding={sha256(binding_bytes)} tier2_catalog={sha256(tier2)}{artifact_note}"
    )


def migrate_swift_source() -> None:
    source = SWIFT_SOURCE.read_text()
    if "static let bakedCandidateCatalogJSON" not in source:
        return
    pattern = r"extension AutotuneStaticInputs \{\n.*?(?=    static let bakedRateCardJSON)"
    replacement = (
        "extension AutotuneStaticInputs {\n"
        "    // Rate card remains an independently refreshed coordinator projection.\n"
    )
    updated, count = re.subn(pattern, replacement, source, count=1, flags=re.S)
    if count != 1:
        fail("could not migrate baked candidate/demand constants out of AutotuneRecommend.swift")
    SWIFT_SOURCE.write_text(updated)


def restamp(release_id: str, generated_at: str) -> None:
    """Re-date the release's SOURCE OF TRUTH inputs for a freshness-only renewal.

    The signed feed carries a 30-day client freshness horizon
    (`AutotuneRecommend.loadSignedStatic`), so a scheduled job re-stamps and
    re-signs the same content every month. Content is otherwise byte-identical:
    the candidate and demand feeds take the new `version` + `generated_at`, and
    the rate card takes the date only — its `version` is a rows-projection hash
    that a freshness renewal MUST NOT change.

    The rate card is re-dated at its SOURCE. Since the §3.3.1 authoring source was
    adopted, `rate-card.json` is a GENERATED file: `generate` materialises it from
    `rate-card-source.json` on every run. Re-dating the generated file directly
    would be silently reverted by the very next `generate`, and the atomic-release
    check (`validate_release_inputs`) would then abort the renewal on a rate-card
    `generated_at` that no longer matches the re-stamped candidate catalog. So the
    source is re-dated when it exists, and only a checkout that predates the
    source falls back to re-dating the published file.
    """
    parse_timestamp(generated_at, "restamp --generated-at")
    if not release_id or release_id.strip() != release_id:
        fail("restamp: --release-id must be a non-empty unpadded release ID")
    for name in ("autotune-candidates.json", "demand-rank.json"):
        path = CATALOG_DIR / name
        if not path.exists():
            fail(f"restamp: {path} is missing")
        value = strict_json(path.read_bytes(), name)
        value["version"] = release_id
        value["generated_at"] = generated_at
        path.write_bytes(canonical_bytes(value))
    if RATE_CARD_SOURCE_PATH.exists():
        source = strict_json(RATE_CARD_SOURCE_PATH.read_bytes(), RATE_CARD_SOURCE_PATH.name)
        source["generated_at"] = generated_at
        RATE_CARD_SOURCE_PATH.write_text(json.dumps(source, indent=2, sort_keys=True) + "\n")
        restamped_rate_card = RATE_CARD_SOURCE_PATH.name
    else:
        rate_card_path = CATALOG_DIR / RATE_CARD_FEED_NAME
        if not rate_card_path.exists():
            fail(f"restamp: {rate_card_path} is missing")
        value = strict_json(rate_card_path.read_bytes(), RATE_CARD_FEED_NAME)
        value["generated_at"] = generated_at
        rate_card_path.write_bytes(canonical_bytes(value))
        restamped_rate_card = RATE_CARD_FEED_NAME
    native_note = ""
    if NATIVE_MTP_RELEASE_INPUT_PATH.exists():
        # SPEC-023 §12.5 (G4): the admission sidecar binds this release_id and
        # expires within 90 days, so a renewal re-binds it to the new release
        # and restarts its window. Every tuple and binary field is unchanged.
        native = strict_json(NATIVE_MTP_RELEASE_INPUT_PATH.read_bytes(), NATIVE_MTP_RELEASE_INPUT_PATH.name)
        issued = parse_timestamp(generated_at, "restamp --generated-at").astimezone(timezone.utc)
        native["release_id"] = release_id
        native["issued_at"] = issued.strftime("%Y-%m-%dT%H:%M:%SZ")
        native["expires_at"] = (issued + timedelta(days=NATIVE_MTP_SIDECAR_VALIDITY_DAYS)).strftime("%Y-%m-%dT%H:%M:%SZ")
        bank_path = CATALOG_DIR / NATIVE_MTP_BANK_NAME
        if bank_path.exists():
            # The self-test bank names its release and has its own short window;
            # re-bind both, then the sidecar entry to the new bank bytes.
            bank = strict_json(bank_path.read_bytes(), NATIVE_MTP_BANK_NAME)
            window = parse_timestamp(bank["expires_at"], "bank expires_at") - parse_timestamp(bank["issued_at"], "bank issued_at")
            bank["release_id"] = release_id
            bank["issued_at"] = native["issued_at"]
            bank["expires_at"] = (issued + window).strftime("%Y-%m-%dT%H:%M:%SZ")
            bank_bytes = canonical_sorted_bytes(bank)
            bank_path.write_bytes(bank_bytes)
            native["entry"]["challenge_bank_sha256"] = sha256(bank_bytes)
        NATIVE_MTP_RELEASE_INPUT_PATH.write_text(json.dumps(native, indent=2, sort_keys=True) + "\n")
        native_note = f"; {NATIVE_MTP_RELEASE_INPUT_PATH.name} and {NATIVE_MTP_BANK_NAME} re-bound"
    print(
        f"catalog-release: re-stamped candidate/demand version={release_id} "
        f"generated_at={generated_at} ({restamped_rate_card} date only){native_note}"
    )


def bootstrap(release_id: str, generated_at: str, policy_version: str) -> None:
    candidate = extract_baked("bakedCandidateCatalogJSON")
    demand = extract_baked("bakedDemandRankJSON")
    for value in (candidate, demand):
        value["version"] = release_id
        value["generated_at"] = generated_at
        value["policy_version"] = policy_version
    CATALOG_DIR.mkdir(parents=True, exist_ok=True)
    (CATALOG_DIR / "autotune-candidates.json").write_bytes(canonical_bytes(candidate))
    (CATALOG_DIR / "demand-rank.json").write_bytes(canonical_bytes(demand))
    if not KEYS_PATH.exists():
        keys = {
            "schema_version": "macprovider.autotune-keys.v1",
            "keys": {
                "streamvc-autotune-static-v4": {
                    "public_key_base64": "zTKDIdMmKKkO1Cgf5OdTzMOytVqW7U8SGsJ9XrzAltU=",
                    "status": "active",
                },
                "streamvc-autotune-static-v5": {
                    "public_key_base64": "vpTgWfvvrnbc1QhdTAxULFisoDU7jQ4mB1yZIHIGjBA=",
                    "status": "bridge",
                }
            },
        }
        KEYS_PATH.write_text(json.dumps(keys, indent=2, sort_keys=True) + "\n")
    generate()
    migrate_swift_source()


MARKET_PEG_INPUT_NAMES = (
    "openrouter-rate-card-proposal.json",
    "openrouter-demand-rank-proposal.json",
    "openrouter-pricing-snapshot.json",
    "openrouter_pricing_policy.json",
)
MARKET_PEG_EVIDENCE_ROOT = ROOT / "docs" / "research" / "openrouter-snapshots"


def verify(
    previous_release_dir: pathlib.Path | None = None,
    intake_audit_dir: pathlib.Path | None = None,
    market_peg_dir: pathlib.Path | None = None,
) -> None:
    candidate_path = CATALOG_DIR / "autotune-candidates.json"
    demand_path = CATALOG_DIR / "demand-rank.json"
    rate_card_path = CATALOG_DIR / RATE_CARD_FEED_NAME
    cb_policy_path = CATALOG_DIR / CB_POLICY_FEED_NAME
    candidate = candidate_path.read_bytes()
    demand = demand_path.read_bytes()
    rate_card = rate_card_path.read_bytes()
    cb_policy = cb_policy_path.read_bytes()
    candidate_obj = validate_candidate(candidate)
    demand_obj = validate_demand(demand)
    rate_card_obj = validate_rate_card(rate_card)
    cb_policy_obj = validate_cb_policy(cb_policy, candidate, candidate_obj)
    # The market-peg replay inputs: the archived evidence directory named by
    # --market-peg-dir (bind plus the four named inputs), or the legacy layout
    # of a bind in the catalog directory with the inputs at the repo root.
    market_peg_inputs: tuple[tuple[pathlib.Path, ...], pathlib.Path] | None = None
    if market_peg_dir is not None:
        missing = [name for name in (*MARKET_PEG_INPUT_NAMES, MARKET_PEG_BIND_PATH.name) if not (market_peg_dir / name).exists()]
        if missing:
            fail(f"--market-peg-dir {market_peg_dir}: missing " + ", ".join(missing))
        market_peg_inputs = (tuple(market_peg_dir / name for name in MARKET_PEG_INPUT_NAMES), market_peg_dir / MARKET_PEG_BIND_PATH.name)
    elif MARKET_PEG_BIND_PATH.exists():
        missing = [name for name in MARKET_PEG_INPUT_NAMES if not (ROOT / name).exists()]
        if missing:
            fail("market-peg-bind: named proposal/snapshot/policy inputs are missing: " + ", ".join(missing))
        market_peg_inputs = (tuple(ROOT / name for name in MARKET_PEG_INPUT_NAMES), MARKET_PEG_BIND_PATH)
    validate_release_inputs(candidate_obj, demand_obj, rate_card_obj)
    if candidate != canonical_bytes(candidate_obj) or demand != canonical_bytes(demand_obj) or rate_card != canonical_bytes(rate_card_obj) or cb_policy != canonical_sorted_bytes(cb_policy_obj):
        fail("canonical feed files must use deterministic compact JSON with no trailing newline")
    artifacts, artifact_obj = published_artifact_feed(candidate, candidate_obj, ARTIFACT_FEED_PATH)
    if artifacts is not None and ARTIFACT_FEED_PATH.read_bytes() != artifacts:
        fail(f"generated drift: {ARTIFACT_FEED_PATH}")
    rate_classes = artifact_rate_classes(artifact_obj) if artifact_obj is not None else {}
    if resolve_rate_card(rate_classes, candidate_obj) != rate_card:
        fail(f"generated drift: {rate_card_path} does not match its authoring source")
    check_rate_card_parity(rate_card_obj, COORDINATOR_YAML_PATH.read_text()) if COORDINATOR_YAML_PATH.exists() else None
    expected = {
        STATIC_DIR / "autotune-candidates.json": candidate,
        STATIC_DIR / "demand-rank.json": demand,
        STATIC_DIR / RATE_CARD_FEED_NAME: rate_card,
        STATIC_DIR / CB_POLICY_FEED_NAME: cb_policy,
    }
    if artifacts is not None:
        expected[STATIC_DIR / ARTIFACT_FEED_NAME] = artifacts
    else:
        # Artifact-feed presence must AGREE across the catalog directory,
        # dist/static, release.json, and the ledger. The manifest and ledger sides
        # are equalities below; dist/static is not, because a pre-activation
        # release simply omits the feed from `expected`. A body or sidecar left
        # under dist/static would then be signed by `resign-autotune-static.sh`,
        # published as a release asset, and bound by nothing — a feed the fleet
        # could fetch that no release, ledger row, or signature set accounts for.
        orphaned = [
            path
            for path in (STATIC_DIR / ARTIFACT_FEED_NAME, STATIC_DIR / f"{ARTIFACT_FEED_NAME}.sig")
            if path.exists()
        ]
        if orphaned:
            fail(
                f"{', '.join(str(path) for path in orphaned)} exists but this release publishes no "
                f"artifact feed ({ARTIFACT_FEED_PATH.name} is absent from the catalog directory and "
                "no ledger row binds it); remove the stale static file or cut the activation release"
            )
    for path, body in expected.items():
        if path.read_bytes() != body:
            fail(f"generated drift: {path}")
    if SWIFT_GENERATED.read_text() != generated_swift(candidate, demand, rate_card, cb_policy, artifacts=artifacts):
        fail(f"generated drift: {SWIFT_GENERATED}")
    tier2, tier2_obj, tier2_signer_key_id = require_tier2_catalog()
    check_tier2_binding(candidate, tier2)
    native_mtp_admission = resolve_native_mtp_admission(candidate_obj, artifact_obj, None)
    native_mtp = native_mtp_obj = native_mtp_bank = None
    native_paths = (
        STATIC_DIR / NATIVE_MTP_ADMISSION_FEED_NAME, STATIC_DIR / f"{NATIVE_MTP_ADMISSION_FEED_NAME}.sig",
        STATIC_DIR / NATIVE_MTP_MANIFEST_NAME, STATIC_DIR / NATIVE_MTP_BANK_NAME, STATIC_DIR / f"{NATIVE_MTP_BANK_NAME}.sig",
        CATALOG_DIR / NATIVE_MTP_ADMISSION_FEED_NAME,
    )
    if native_mtp_admission is None:
        orphaned = [str(path) for path in native_paths if path.exists()]
        if orphaned:
            fail(f"{', '.join(orphaned)} exists but this release binds no native-MTP admission")
    else:
        native_mtp, native_mtp_obj, native_mtp_manifest, native_mtp_bank = native_mtp_admission
        for path, body in (
            (CATALOG_DIR / NATIVE_MTP_ADMISSION_FEED_NAME, native_mtp),
            (STATIC_DIR / NATIVE_MTP_ADMISSION_FEED_NAME, native_mtp),
            (STATIC_DIR / NATIVE_MTP_MANIFEST_NAME, native_mtp_manifest),
            (STATIC_DIR / NATIVE_MTP_BANK_NAME, native_mtp_bank),
        ):
            if not path.exists() or path.read_bytes() != body:
                fail(f"generated drift: {path}")
    expected_manifest = manifest(
        candidate, demand, rate_card, cb_policy, candidate_obj, demand_obj, rate_card_obj, cb_policy_obj,
        tier2=tier2, tier2_obj=tier2_obj, tier2_signer_key_id=tier2_signer_key_id,
        artifacts=artifacts, artifact_obj=artifact_obj,
        native_mtp=native_mtp, native_mtp_obj=native_mtp_obj,
    )
    if MANIFEST_PATH.read_bytes() != expected_manifest:
        fail(f"generated drift: {MANIFEST_PATH}")
    ledger = validate_release_ledger(LEDGER_PATH.read_bytes())
    require_ledger_evolution(base_release_ledger(), ledger)
    # Rule 8 is re-derived here, not only at `generate`: `verify` is the gate
    # CI runs on the committed bytes, so an activation release cut by a stale
    # generator is still caught while it is head. The release is the ACTIVATION
    # release exactly when it publishes the feed and no earlier row is bound.
    verify_history = release_history(ledger, candidate_obj["version"])
    if artifact_obj is not None and not any(artifact_bound_row(row) for row in verify_history.values()):
        require_rate_card_unchanged_at_activation(rate_card_obj, verify_history)
    previous_release = None
    if artifact_obj is not None and previous_release_dir is not None:
        previous_release = load_previous_release(previous_release_dir, verify_history)
    if market_peg_inputs is not None:
        market_paths, bind_path = market_peg_inputs
        validate_market_peg(
            *market_paths,
            candidate_obj,
            demand_obj,
            rate_card_obj,
            # generate() enforces the 48-hour release-time freshness window.
            # verify() audits already-committed historical releases, so replay
            # must not start failing solely because wall-clock time advanced.
            enforce_wall_clock_freshness=False,
            rate_classes=rate_classes if artifact_obj is not None else None,
            previous_release=previous_release,
            bind_path=bind_path,
        )
        if previous_release is None:
            print(
                f"verify: NOTICE: release {candidate_obj['version']} replayed its market peg, but held "
                "rates and held demand weights were NOT checked against the previous release; "
                "pass --previous-release-dir <previous signed release directory> to check them"
            )
        else:
            print(f"verified market peg for {candidate_obj['version']} against {previous_release['release_id']}")
    elif (MARKET_PEG_EVIDENCE_ROOT / candidate_obj["version"] / MARKET_PEG_BIND_PATH.name).exists():
        print(
            f"verify: NOTICE: release {candidate_obj['version']} is market-pegged and its market peg was "
            f"NOT replayed; pass --market-peg-dir docs/research/openrouter-snapshots/{candidate_obj['version']} "
            "and --previous-release-dir to replay it"
        )
    release_id, record = release_record(
        expected_manifest,
        artifact_bindings(artifact_obj) if artifact_obj is not None else None,
        intake_decision_digest(),
    )
    if release_id in ledger["tombstones"]:
        fail(f"release ledger permanently rejects current release {release_id!r}")
    if ledger["releases"].get(release_id) != record:
        fail(f"release ledger does not bind current release {release_id!r} to the manifest")
    if LEDGER_PATH.read_bytes() != ledger_bytes(ledger):
        fail(f"generated drift: {LEDGER_PATH}")
    if GO_REJECTED_RELEASES_GENERATED.exists() and GO_REJECTED_RELEASES_GENERATED.read_text() != generated_rejected_releases_go(ledger):
        fail(f"generated drift: {GO_REJECTED_RELEASES_GENERATED}")
    if not TIER2_BINDING_PATH.exists():
        fail(f"missing tier2 identity binding: {TIER2_BINDING_PATH}")
    validate_tier2_identity_binding(TIER2_BINDING_PATH.read_bytes(), candidate, candidate_obj)
    # SPEC-023 §3.7.8: `intake_decision_sha256` may be null ONLY for a release
    # that adds no `listed` row and promotes no row to `recommendable`. That is a
    # TRANSITION rule, so deciding it needs the previous release's candidate
    # admission state — which the ledger does not carry, only the digest of. With
    # `--previous-release-dir` this re-derives the same verdict `generate` reached
    # from the same authenticated input. Without it the verdict is not
    # reconstructible, and `verify` says so instead of passing silently: a
    # hand-assembled artifact-bound release that admits or promotes a row while
    # recording `null` is exactly what a silent pass would bless.
    if artifact_obj is not None:
        history = release_history(ledger, release_id)
        if previous_release is not None:
            previous_tiers = previous_candidate_admission(candidate_obj, history, previous_release)
            require_intake_decision(
                candidate_obj,
                previous_tiers,
                intake_decision_digest(),
                activation=latest_artifact_bound_release(history) is None,
            )
            check_intake_decision_manifest(
                candidate_obj, artifact_obj, demand_obj, demand, previous_tiers,
                intake_audit_dir if intake_audit_dir is not None else default_intake_audit_dir(),
                previous_statuses=previous_candidate_statuses(candidate_obj, history, previous_release),
            )
            print(
                f"verified intake-decision transitions for {release_id} against "
                f"{previous_release['release_id']}"
            )
        else:
            # Without the previous release the TRANSITION rule cannot be
            # re-derived, but the committed manifest itself is still checked
            # against this release's inputs and retained sources.
            check_intake_decision_manifest(
                candidate_obj, artifact_obj, demand_obj, demand, None,
                intake_audit_dir if intake_audit_dir is not None else default_intake_audit_dir(),
            )
            print(
                f"verify: NOTICE: release {release_id} is artifact-bound and its "
                "intake_decision_sha256 transition rule (SPEC-023 §3.7.8) was NOT re-derived; "
                "pass --previous-release-dir <previous signed release directory> to check it"
            )
    keys = keyring()
    signed = dict(expected)
    if native_mtp is not None:
        signed[STATIC_DIR / NATIVE_MTP_ADMISSION_FEED_NAME] = native_mtp
        verify_native_mtp_bank_signature(STATIC_DIR, native_mtp_bank, native_mtp_obj, keys)
    for path, body in signed.items():
        sidecar_path = pathlib.Path(str(path) + ".sig")
        key_id, signature = parse_sidecar(sidecar_path.read_bytes(), sidecar_path.name)
        public_key = keys.get(key_id)
        if public_key is None:
            fail(f"{sidecar_path.name}: unknown or retired key_id {key_id}")
        verify_ed25519(public_key, signature, body, sidecar_path.name)
    manifest_signer = verify_release_manifest_sidecar(MANIFEST_PATH, keys)
    if manifest_signer is None:
        print(
            f"verify: NOTICE: release {candidate_obj['version']} carries no {MANIFEST_SIGNATURE_NAME} "
            "(cut before SPEC-023 §3.8); its feeds are authenticated by their per-feed sidecars only"
        )
    else:
        print(f"verified release manifest signature key_id={manifest_signer}")
    print(
        f"verified catalog release {candidate_obj['version']} "
        f"candidate={sha256(candidate)} demand={sha256(demand)} rate_card={sha256(rate_card)} "
        f"tier2_binding={sha256(TIER2_BINDING_PATH.read_bytes())} tier2_catalog={sha256(tier2)}"
    )


def verify_directory(
    directory: pathlib.Path,
    tier2_public_key_file: pathlib.Path | None = None,
    tier2_coordinator_config: pathlib.Path | None = None,
    tier2_coordinator_overlay: pathlib.Path | None = None,
    allow_expired_tier2: bool = False,
) -> None:
    candidate_path = directory / "autotune-candidates.json"
    demand_path = directory / "demand-rank.json"
    rate_card_path = directory / RATE_CARD_FEED_NAME
    cb_policy_path = directory / CB_POLICY_FEED_NAME
    for path in (candidate_path, demand_path, rate_card_path, cb_policy_path):
        if not path.exists():
            fail(f"release directory is missing required {path.name} feed")
    candidate = candidate_path.read_bytes()
    demand = demand_path.read_bytes()
    rate_card = rate_card_path.read_bytes()
    cb_policy = cb_policy_path.read_bytes()
    candidate_obj = validate_candidate(candidate)
    demand_obj = validate_demand(demand)
    rate_card_obj = validate_rate_card(rate_card)
    cb_policy_obj = validate_cb_policy(cb_policy, candidate, candidate_obj)
    validate_release_inputs(candidate_obj, demand_obj, rate_card_obj)
    if candidate != canonical_bytes(candidate_obj) or demand != canonical_bytes(demand_obj) or rate_card != canonical_bytes(rate_card_obj) or cb_policy != canonical_sorted_bytes(cb_policy_obj):
        fail("release directory feeds are not deterministic canonical bytes")
    tier2_path = directory / "tier2-catalog.json"
    if not tier2_path.exists():
        fail("release directory is missing required tier2-catalog.json feed")
    tier2 = tier2_path.read_bytes()
    tier2_obj = validate_tier2_catalog(tier2, allow_expired=allow_expired_tier2)
    tier2_signer_key_id = verify_tier2_signature(
        tier2, tier2_public_key_file, tier2_coordinator_config, tier2_coordinator_overlay, allow_expired_tier2
    )
    check_tier2_binding(candidate, tier2)
    artifact_path = directory / ARTIFACT_FEED_NAME
    artifacts = artifact_obj = None
    signed_feeds = [(candidate_path, candidate), (demand_path, demand), (rate_card_path, rate_card), (cb_policy_path, cb_policy)]
    if artifact_path.exists():
        artifacts = artifact_path.read_bytes()
        artifact_obj = validate_artifact_feed(artifacts, candidate, candidate_obj)
        # SPEC-023 v0.17.1: an assembled release is held to the same floor.
        require_feed_consumer_floor(artifact_obj["models"])
        if artifacts != canonical_sorted_bytes(artifact_obj):
            fail("release directory artifact feed is not deterministic canonical bytes")
        require_recommendable_rate_rows(candidate_obj, rate_card_obj)
        signed_feeds.append((artifact_path, artifacts))
    native_mtp_path = directory / NATIVE_MTP_ADMISSION_FEED_NAME
    native_mtp = native_mtp_obj = native_mtp_bank = None
    _validate_native_mtp_release_closure(directory, native_mtp_path.exists())
    if native_mtp_path.exists():
        for name in (NATIVE_MTP_MANIFEST_NAME, NATIVE_MTP_BANK_NAME, f"{NATIVE_MTP_BANK_NAME}.sig"):
            if not (directory / name).exists():
                fail(f"release directory binds {NATIVE_MTP_ADMISSION_FEED_NAME} but is missing {name}")
        native_mtp = native_mtp_path.read_bytes()
        native_mtp_bank = (directory / NATIVE_MTP_BANK_NAME).read_bytes()
        native_mtp_obj = validate_native_mtp_admission(
            native_mtp, (directory / NATIVE_MTP_MANIFEST_NAME).read_bytes(), native_mtp_bank,
            candidate_obj, artifact_obj, None,
        )
        signed_feeds.append((native_mtp_path, native_mtp))
    expected_manifest = manifest(
        candidate, demand, rate_card, cb_policy, candidate_obj, demand_obj, rate_card_obj, cb_policy_obj, directory,
        tier2=tier2, tier2_obj=tier2_obj, tier2_signer_key_id=tier2_signer_key_id,
        artifacts=artifacts, artifact_obj=artifact_obj,
        native_mtp=native_mtp, native_mtp_obj=native_mtp_obj,
    )
    if (directory / "release.json").read_bytes() != expected_manifest:
        fail("release directory manifest does not bind the feed bytes")
    keys = keyring(directory / "trusted-keys.json")
    if native_mtp is not None:
        verify_native_mtp_bank_signature(directory, native_mtp_bank, native_mtp_obj, keys)
    for path, body in signed_feeds:
        sidecar_path = pathlib.Path(str(path) + ".sig")
        key_id, signature = parse_sidecar(sidecar_path.read_bytes(), sidecar_path.name)
        public_key = keys.get(key_id)
        if public_key is None:
            fail(f"{sidecar_path.name}: unknown or retired key_id {key_id}")
        verify_ed25519(public_key, signature, body, sidecar_path.name)
    manifest_signer = verify_release_manifest_sidecar(directory / "release.json", keys)
    if manifest_signer is not None:
        print(f"verified release manifest signature key_id={manifest_signer}")
    binding_path = directory / "tier2-identity-binding.json"
    if binding_path.exists():
        validate_tier2_identity_binding(binding_path.read_bytes(), candidate, candidate_obj)
        print(f"verified repo-local tier2 identity binding for {candidate_obj['version']}")
    print(f"verified tier2 catalog {tier2_obj['catalog_id']} feed membership against release {candidate_obj['version']}")
    print(f"verified release directory {candidate_obj['version']} candidate={sha256(candidate)} demand={sha256(demand)} rate_card={sha256(rate_card)}")


def cmd_emit_coordinator_rate_card(output_path: pathlib.Path | None, from_source: bool = False) -> None:
    """Emit the `rewards.rate_card:` block that the release's published rate card
    requires of `phase4-coordinator/dist/coordinator.yaml` (SPEC-023 §3.3.1 rule 4).

    The generator emits rather than rewrites: coordinator.yaml carries reviewed
    money-path provenance comments, so the operator pastes the changed rows into
    the reviewed config and the rule-9 parity gate (`check_rate_card_parity`,
    enforced by `generate` and `verify`) then refuses to cut a release until the
    two sides agree row-for-row.

    The `rate_class` map comes from `authoring_rate_classes`, so a class-only row
    projects its coordinator fallback BEFORE the activation release publishes the
    artifact feed. Emitting is a projection of reviewed authoring inputs, not a
    verification of published bytes: requiring the published feed here would make
    the first activation circular, since the release that publishes it will not be
    cut until parity already holds.
    """
    candidate_obj = validate_candidate((CATALOG_DIR / "autotune-candidates.json").read_bytes())
    if from_source:
        # Post-activation the source and the published feed legitimately
        # disagree while a class change is being authored, and the next cut
        # needs the coordinator rows BEFORE it can publish the feed that would
        # make them agree. `--from-source` projects the AUTHORED classes and
        # says so; it never touches published bytes.
        source_obj = validate_artifact_source(ARTIFACT_SOURCE_PATH.read_bytes())
        rate_classes = artifact_rate_classes({"models": source_obj["models"]})
        print(
            "emit-coordinator-rate-card: NOTICE: projecting rate classes from "
            f"{ARTIFACT_SOURCE_PATH.name} (authoring input), not from the published feed",
            file=sys.stderr,
        )
    else:
        rate_classes = authoring_rate_classes()
    rate_card_obj = validate_rate_card(resolve_rate_card(rate_classes, candidate_obj))
    block = coordinator_rate_card_yaml(rate_card_obj)
    if output_path is not None:
        output_path.write_text(block)
        print(f"emit-coordinator-rate-card: wrote {len(rate_card_obj['rows'])} rows to {output_path}")
    else:
        print(block, end="")


RENEWAL_CONTINUITY_FEEDS = ("autotune-candidates.json", "demand-rank.json", RATE_CARD_FEED_NAME, CB_POLICY_FEED_NAME)
# The artifact feed carries its release binding in four fields; everything else
# (`source`, `policy_version`, `models`) is catalog CONTENT a freshness renewal
# must not change. `candidate_catalog_sha256` follows the restamped candidate
# bytes, so it is release-derived too.
RENEWAL_ARTIFACT_RELEASE_FIELDS = ("version", "release_id", "generated_at", "candidate_catalog_sha256")


RENEWAL_NATIVE_MTP_RELEASE_FIELDS = ("release_id", "issued_at", "expires_at")


def feed_continuity_drift(incoming: pathlib.Path, live: pathlib.Path) -> list[str]:
    """Freshness-only guard for `renew-autotune-static-feed.sh` (dates-only delta).

    Returns the names of feeds whose CONTENT differs between the staged release
    and the live one once release-derived fields are stripped. The artifact feed
    is compared by presence AND content: a renewal may neither add, drop, nor
    rewrite it — the first artifact-bound release and every model change are
    deliberate catalog release cuts (`docs/runbooks/catalog-artifact-feed-release.md`),
    never the scheduled freshness path. Tier-2 is compared with only its
    signing envelope stripped (`_TIER2_ENVELOPE_FIELDS`), so an expiry re-sign
    stays freshness-only while any model change is drift; `trusted-keys.json`
    must be byte-equal. The under-lock recheck on Pearl runs this same function
    from the shipped verifier bundle (`catalog-verifier-bundle.txt`).
    """
    drift: list[str] = []

    def stripped(path: pathlib.Path, fields: tuple[str, ...]) -> str:
        obj = strict_json(path.read_bytes(), str(path))
        for field in fields:
            obj.pop(field, None)
        return json.dumps(obj, sort_keys=True)

    renewal_fields = {
        "autotune-candidates.json": ("version", "generated_at"),
        "demand-rank.json": ("version", "generated_at"),
        RATE_CARD_FEED_NAME: ("version", "generated_at"),
        CB_POLICY_FEED_NAME: ("release_id", "generated_at", "expires_at", "candidate_catalog_sha256"),
    }
    def cb_content(path: pathlib.Path) -> str:
        # Each CB entry's `tuple_sha256` hashes the release stamps (release_id,
        # generated_at, expires_at, candidate digest, signer) with the entry, so
        # it changes on every re-stamp. It is release-derived; `verify`
        # recomputes it against the new stamps.
        obj = strict_json(path.read_bytes(), str(path))
        for field in renewal_fields[CB_POLICY_FEED_NAME]:
            obj.pop(field, None)
        for entry in obj.get("entries", []):
            if isinstance(entry, dict):
                entry.pop("tuple_sha256", None)
        return json.dumps(obj, sort_keys=True)

    for name in RENEWAL_CONTINUITY_FEEDS:
        if name == CB_POLICY_FEED_NAME:
            if cb_content(incoming / name) != cb_content(live / name):
                drift.append(name)
        elif stripped(incoming / name, renewal_fields[name]) != stripped(live / name, renewal_fields[name]):
            drift.append(name)
    incoming_feed = incoming / ARTIFACT_FEED_NAME
    live_feed = live / ARTIFACT_FEED_NAME
    if incoming_feed.exists() != live_feed.exists():
        drift.append(ARTIFACT_FEED_NAME)
    elif incoming_feed.exists() and stripped(incoming_feed, RENEWAL_ARTIFACT_RELEASE_FIELDS) != stripped(
        live_feed, RENEWAL_ARTIFACT_RELEASE_FIELDS
    ):
        drift.append(ARTIFACT_FEED_NAME)
    # SPEC-023 §12.5 (G4): a renewal re-binds the native-MTP sidecar and the
    # self-test bank to the new release and restarts their windows (restamp);
    # presence, every entry, the projection manifest, and the bank's content
    # must be unchanged, and each entry must name the re-bound bank bytes.
    incoming_native = incoming / NATIVE_MTP_ADMISSION_FEED_NAME
    live_native = live / NATIVE_MTP_ADMISSION_FEED_NAME
    if incoming_native.exists() != live_native.exists():
        drift.append(NATIVE_MTP_ADMISSION_FEED_NAME)
    elif incoming_native.exists():
        def native_content(path: pathlib.Path) -> str:
            obj = strict_json(path.read_bytes(), str(path))
            for field in RENEWAL_NATIVE_MTP_RELEASE_FIELDS:
                obj.pop(field, None)
            for entry in obj.get("entries", []):
                if isinstance(entry, dict):
                    entry.pop("challenge_bank_sha256", None)
            return json.dumps(obj, sort_keys=True)

        incoming_bank = incoming / NATIVE_MTP_BANK_NAME
        incoming_obj = strict_json(incoming_native.read_bytes(), str(incoming_native))
        bank_digest = sha256(incoming_bank.read_bytes()) if incoming_bank.exists() else None
        if native_content(incoming_native) != native_content(live_native) or any(
            not isinstance(entry, dict) or entry.get("challenge_bank_sha256") != bank_digest
            for entry in incoming_obj.get("entries", [])
        ):
            drift.append(NATIVE_MTP_ADMISSION_FEED_NAME)
        name = NATIVE_MTP_MANIFEST_NAME
        if not (incoming / name).exists() or not (live / name).exists() or (incoming / name).read_bytes() != (live / name).read_bytes():
            drift.append(name)
        name = NATIVE_MTP_BANK_NAME
        if not (incoming / name).exists() or not (live / name).exists() or stripped(
            incoming / name, RENEWAL_NATIVE_MTP_RELEASE_FIELDS
        ) != stripped(live / name, RENEWAL_NATIVE_MTP_RELEASE_FIELDS):
            drift.append(name)
    if _tier2_content(incoming)[0] != _tier2_content(live)[0]:
        drift.append(TIER2_CATALOG_FEED_NAME)
    if (incoming / "trusted-keys.json").read_bytes() != (live / "trusted-keys.json").read_bytes():
        drift.append("trusted-keys.json")
    return drift


def cmd_continuity_check(incoming: pathlib.Path, live: pathlib.Path) -> None:
    drift = feed_continuity_drift(incoming, live)
    if drift:
        fail(
            "content drift vs live feed in " + ", ".join(drift)
            + " — renewal is freshness-only; this is a content release — use the catalog-content lane,"
            " not freshness renewal"
        )
    print("continuity-check: dates-only delta confirmed")


RATE_CARD_CREDIT_FIELDS = ("prompt_rate_per_mtok", "prompt_cache_hit_rate_per_mtok", "completion_rate_per_mtok")


def cmd_pricing_only_check(incoming: pathlib.Path, live: pathlib.Path) -> None:
    """Pricing-only guard for the catalog-content lane.

    Passes only when the staged release differs from the live one in the three
    credit rates of existing rate-card rows: every other feed is continuous
    (`feed_continuity_drift`), the row key set is identical, every non-stamp
    top-level rate-card field is equal, and each row's non-rate fields are
    unchanged. Providers never bill — the coordinator applies the rate card —
    so such a release needs no canary custody proof or canary restart.
    """
    drift = feed_continuity_drift(incoming, live)
    if drift != [RATE_CARD_FEED_NAME]:
        fail("pricing-only-check: content drift vs live is " + (", ".join(drift) if drift else "none") + ", not rate-card.json alone")
    new = strict_json((incoming / RATE_CARD_FEED_NAME).read_bytes(), "incoming rate-card")
    old = strict_json((live / RATE_CARD_FEED_NAME).read_bytes(), "live rate-card")
    if not isinstance(new, dict) or not isinstance(old, dict):
        fail("pricing-only-check: rate-card must be an object")
    stamps = ("version", "generated_at", "rows")
    new_top = {k: v for k, v in new.items() if k not in stamps}
    old_top = {k: v for k, v in old.items() if k not in stamps}
    if new_top != old_top:
        changed = sorted(k for k in set(new_top) | set(old_top) if new_top.get(k) != old_top.get(k))
        fail("pricing-only-check: rate-card top-level field(s) changed: " + ", ".join(changed))
    new_rows, old_rows = new.get("rows"), old.get("rows")
    if not isinstance(new_rows, dict) or not isinstance(old_rows, dict):
        fail("pricing-only-check: rate-card rows must be an object")
    if set(new_rows) != set(old_rows):
        added = sorted(set(new_rows) - set(old_rows))
        removed = sorted(set(old_rows) - set(new_rows))
        fail(f"pricing-only-check: rate-card row set changed (added {added}, removed {removed})")
    moved = 0
    for key in sorted(new_rows):
        a, b = new_rows[key], old_rows[key]
        if not isinstance(a, dict) or not isinstance(b, dict):
            fail(f"pricing-only-check: rate-card row {key} must be an object")
        rest_a = {k: v for k, v in a.items() if k not in RATE_CARD_CREDIT_FIELDS}
        rest_b = {k: v for k, v in b.items() if k not in RATE_CARD_CREDIT_FIELDS}
        if rest_a != rest_b:
            changed = sorted(k for k in set(rest_a) | set(rest_b) if rest_a.get(k) != rest_b.get(k))
            fail(f"pricing-only-check: rate-card row {key} non-rate field(s) changed: " + ", ".join(changed))
        if a != b:
            moved += 1
    print(f"pricing-only-check: only credit rates of {moved} existing rate-card row(s) changed")


# #1688 A2: `compare-live` decides whether a runtime deploy may touch the live
# catalog. Weekly renewals mint a release_id + generated_at on Pearl that are
# never committed, so identity is decided by CONTENT, never by ledger IDs alone.
COMPARE_LIVE_EXIT_REGRESSION = 3
# Per-feed release.json fields that are functions of the restamped bytes: a
# renewal rewrites candidates/demand `version`+`generated_at` and the rate card
# `generated_at`, so their `sha256`/`bytes` move, and candidates/demand
# `version` IS the release id. The rate card `version` is a rows-projection hash
# (content) and is kept. Tier-2 and artifact entries are fully derived from
# envelopes compared on their own, so all three are stripped for them.
_RELEASE_FEED_DERIVED_FIELDS = {
    "autotune-candidates.json": ("version", "sha256", "bytes"),
    "demand-rank.json": ("version", "sha256", "bytes"),
    RATE_CARD_FEED_NAME: ("sha256", "bytes"),
    CB_POLICY_FEED_NAME: ("version", "sha256", "bytes"),
    TIER2_CATALOG_FEED_NAME: ("version", "sha256", "bytes"),
    ARTIFACT_FEED_NAME: ("version", "sha256", "bytes"),
    NATIVE_MTP_ADMISSION_FEED_NAME: ("version", "sha256", "bytes"),
}
# Tier-2 envelope fields that carry signing time/identity, not model content.
_TIER2_ENVELOPE_FIELDS = ("issued_at", "expires_at", "signature", "catalog_id", "version")


def _load_release_manifest(directory: pathlib.Path) -> dict:
    manifest = strict_json((directory / "release.json").read_bytes(), f"{directory}/release.json")
    if not isinstance(manifest.get("release_id"), str) or not isinstance(manifest.get("feeds"), dict):
        fail(f"{directory}/release.json: release_id and feeds are required")
    for name, entry in manifest["feeds"].items():
        if name not in _RELEASE_FEED_DERIVED_FIELDS or not isinstance(entry, dict):
            fail(f"{directory}/release.json: unexpected feed entry {name!r}")
    for name in RENEWAL_CONTINUITY_FEEDS + (TIER2_CATALOG_FEED_NAME,):
        if name not in manifest["feeds"]:
            fail(f"{directory}/release.json: feed {name} is required")
    return manifest


def _stripped_release_manifest(manifest: dict) -> str:
    obj = json.loads(json.dumps(manifest))
    obj.pop("release_id", None)
    obj.pop("generated_at", None)
    for name, entry in obj["feeds"].items():
        for field in _RELEASE_FEED_DERIVED_FIELDS[name]:
            entry.pop(field, None)
    return json.dumps(obj, sort_keys=True)


def tier2_stripped_sha256(raw: bytes, label: str) -> str:
    """sha256 of the Tier-2 catalog with its renewal envelope (R016,
    `_TIER2_ENVELOPE_FIELDS`) removed, as canonical sorted-key JSON: the
    identity a freshness re-sign preserves."""
    obj = strict_json(raw, label)
    if not isinstance(obj.get("models"), list):
        fail(f"{label}: models must be a list")
    for field in _TIER2_ENVELOPE_FIELDS:
        obj.pop(field, None)
    return sha256(canonical_sorted_bytes(obj))


TIER2_CATALOG_REPO_PATH = "phase3-binary/catalog/autotune/tier2-catalog.json"


def load_tier2_content_index(data: bytes, label: str) -> dict[str, str]:
    """{raw Tier-2 sha256: tier2_stripped_sha256} built by `tier2-content-index`."""
    obj = strict_json(data, label)
    if not isinstance(obj, dict):
        fail(f"{label}: must be a JSON object")
    for raw_sha, stripped in obj.items():
        if not HEX64.fullmatch(raw_sha) or not isinstance(stripped, str) or not HEX64.fullmatch(stripped):
            fail(f"{label}: entries must map a lowercase sha256 to a lowercase sha256")
    return dict(obj)


def build_tier2_content_index(repo: pathlib.Path, rev: str, ledger: dict) -> dict[str, str]:
    """Walk `rev`'s history of the committed Tier-2 catalog and map every
    ledger row's Tier-2 sha256 to its stripped-content digest. Rows whose
    Tier-2 bytes appear in no commit are omitted (compare-live then falls back
    to the incoming-bytes rule for them)."""
    wanted = {
        row["feeds"][TIER2_CATALOG_FEED_NAME]["sha256"]
        for row in ledger["releases"].values()
        if TIER2_CATALOG_FEED_NAME in row["feeds"]
    }
    log = subprocess.run(
        ["git", "-C", str(repo), "log", "--format=%H", rev, "--", TIER2_CATALOG_REPO_PATH],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, text=True,
    )
    if log.returncode != 0:
        fail(f"tier2-content-index: git log {rev} failed: {log.stderr.strip()}")
    index: dict[str, str] = {}
    for commit in log.stdout.split():
        if not wanted - index.keys():
            break
        raw = _git_show(repo, commit, TIER2_CATALOG_REPO_PATH)
        if raw is None:
            continue  # the commit deleted the file
        digest = sha256(raw)
        if digest in wanted and digest not in index:
            index[digest] = tier2_stripped_sha256(raw, f"{commit}:{TIER2_CATALOG_REPO_PATH}")
    return dict(sorted(index.items()))


def cmd_tier2_content_index(repo: pathlib.Path, rev: str, ledger_path: pathlib.Path) -> None:
    ledger = validate_release_ledger(ledger_path.read_bytes(), str(ledger_path))
    print(json.dumps(build_tier2_content_index(repo, rev, ledger), sort_keys=True))


def _tier2_content(directory: pathlib.Path) -> tuple[str, datetime]:
    label = f"{directory}/{TIER2_CATALOG_FEED_NAME}"
    obj = strict_json((directory / TIER2_CATALOG_FEED_NAME).read_bytes(), label)
    if not isinstance(obj.get("models"), list):
        fail(f"{label}: models must be a list")
    expires_at = parse_timestamp(obj.get("expires_at"), f"{label} expires_at")
    for field in _TIER2_ENVELOPE_FIELDS:
        obj.pop(field, None)
    return json.dumps(obj, sort_keys=True), expires_at


def live_equivalence_reasons(incoming: pathlib.Path, live: pathlib.Path) -> list[str]:
    """Why the live release is NOT content-equivalent to the incoming one ([] = equivalent).

    Detached `.sig` sidecars are not compared: each signs its JSON's exact
    (restamped) bytes, the JSON content and `signer_key_id` are compared, and
    both sides were verified by verify-directory before they could be live or
    staged.
    """
    reasons: list[str] = []
    incoming_manifest = _load_release_manifest(incoming)
    live_manifest = _load_release_manifest(live)
    if set(incoming_manifest["feeds"]) != set(live_manifest["feeds"]):
        reasons.append("release feed sets differ (artifact-bound vs unbound)")
    # Same semantics as the freshness-renewal guard, artifact feed included.
    reasons.extend(
        "trusted-keys.json differs" if name == "trusted-keys.json" else f"{name} content differs"
        for name in feed_continuity_drift(incoming, live)
    )
    if not reasons and _stripped_release_manifest(incoming_manifest) != _stripped_release_manifest(live_manifest):
        reasons.append("release.json differs beyond release-derived fields")
    incoming_expires = _tier2_content(incoming)[1]
    live_expires = _tier2_content(live)[1]
    if live_expires < incoming_expires:
        reasons.append(f"{TIER2_CATALOG_FEED_NAME}: incoming carries a fresher Tier-2 (later expires_at)")
    return reasons


def _live_matches_ledger_row(
    incoming: pathlib.Path, live: pathlib.Path, live_manifest: dict, release_id: str, row: dict,
    tier2_index: dict[str, str] | None = None,
) -> bool:
    """True when live's feeds, re-stamped to the row's recorded identity, hash to the row.

    The ledger records only whole-file sha256/bytes/version per feed, never the
    bytes, so content equality is decided by REVERSING a renewal: a renewal
    changes only candidates/demand `version`+`generated_at`, the rate card
    `generated_at`, and the artifact feed's release fields. Writing the row's
    values back reproduces the committed bytes exactly iff the content is the
    committed release's content.

    Tier-2 is the exception: a freshness re-sign rewrites its whole envelope
    (`_TIER2_ENVELOPE_FIELDS`, signature included), which cannot be reversed
    from a digest. Live Tier-2 therefore matches the row when its raw bytes
    hash to the row, OR when the INCOMING Tier-2 bytes hash to the row (so they
    are the bytes the row names) and live equals them modulo the envelope — the
    same stripped comparison `live_equivalence_reasons` uses, OR when
    `tier2_index` (built from git history by `tier2-content-index`) maps the
    row's Tier-2 sha256 to live's stripped-content digest. A row proven by
    none of these does not match (fail closed: a regression verdict,
    overridable by the operator).
    """
    feeds = row["feeds"]
    if set(feeds) != set(live_manifest["feeds"]):
        return False
    for name, recorded in feeds.items():
        raw = (live / name).read_bytes()
        if name in RENEWAL_CONTINUITY_FEEDS:
            obj = strict_json(raw, f"{live}/{name}")
            if name == CB_POLICY_FEED_NAME:
                obj["release_id"] = release_id
                obj["generated_at"] = row["generated_at"]
                obj["candidate_catalog_sha256"] = feeds["autotune-candidates.json"]["sha256"]
                raw = canonical_sorted_bytes(obj)
            else:
                if name != RATE_CARD_FEED_NAME:
                    obj["version"] = recorded["version"]
                obj["generated_at"] = row["generated_at"]
                raw = canonical_bytes(obj)
        elif name == ARTIFACT_FEED_NAME:
            obj = strict_json(raw, f"{live}/{name}")
            obj["version"] = recorded["version"]
            obj["release_id"] = release_id
            obj["generated_at"] = row["generated_at"]
            obj["candidate_catalog_sha256"] = feeds["autotune-candidates.json"]["sha256"]
            raw = canonical_sorted_bytes(obj)
        elif name == NATIVE_MTP_ADMISSION_FEED_NAME and (sha256(raw), len(raw)) != (recorded["sha256"], recorded["bytes"]):
            # A renewal rewrites the sidecar's release_id and validity window,
            # which the row's digest cannot reverse. Live matches the row when
            # the incoming sidecar IS the row's bytes and live equals it with
            # those renewal fields stripped.
            incoming_raw = (incoming / name).read_bytes()
            if (sha256(incoming_raw), len(incoming_raw)) != (recorded["sha256"], recorded["bytes"]):
                return False
            if NATIVE_MTP_ADMISSION_FEED_NAME in feed_continuity_drift(incoming, live):
                return False
            continue
        elif name == TIER2_CATALOG_FEED_NAME and (sha256(raw), len(raw)) != (recorded["sha256"], recorded["bytes"]):
            if tier2_index is not None and tier2_index.get(recorded["sha256"]) == tier2_stripped_sha256(raw, f"{live}/{name}"):
                continue
            incoming_raw = (incoming / name).read_bytes()
            if (sha256(incoming_raw), len(incoming_raw)) != (recorded["sha256"], recorded["bytes"]):
                return False
            if _tier2_content(live)[0] != _tier2_content(incoming)[0]:
                return False
            continue
        if sha256(raw) != recorded["sha256"] or len(raw) != recorded["bytes"]:
            return False
    return True


def compare_live(
    incoming: pathlib.Path, live: pathlib.Path, ledger_path: pathlib.Path,
    tier2_index_path: pathlib.Path | None = None,
) -> dict:
    """Classify live vs incoming: equivalent, descends (live is in the incoming ledger), or regression."""
    ledger = validate_release_ledger(ledger_path.read_bytes(), str(ledger_path))
    tier2_index = (
        None if tier2_index_path is None
        else load_tier2_content_index(tier2_index_path.read_bytes(), str(tier2_index_path))
    )
    incoming_manifest = _load_release_manifest(incoming)
    live_manifest = _load_release_manifest(live)
    ids = {"incoming_release_id": incoming_manifest["release_id"], "live_release_id": live_manifest["release_id"]}
    reasons = live_equivalence_reasons(incoming, live)
    if not reasons:
        return {"verdict": "equivalent", "reasons": [], **ids}
    for release_id, row in ledger["releases"].items():
        if _live_matches_ledger_row(incoming, live, live_manifest, release_id, row, tier2_index):
            return {"verdict": "descends", "reasons": reasons, "matched_ledger_release": release_id, **ids}
    reasons.append("live content matches no release in the incoming release-ledger.json")
    return {"verdict": "regression", "reasons": reasons, **ids}


def cmd_compare_live(
    incoming: pathlib.Path, live: pathlib.Path, ledger_path: pathlib.Path,
    tier2_index_path: pathlib.Path | None = None,
) -> int:
    try:
        result = compare_live(incoming, live, ledger_path, tier2_index_path)
    except (KeyError, TypeError, ValueError, AttributeError) as exc:
        fail(f"compare-live: malformed release input: {exc!r}")
    print(json.dumps(result, sort_keys=True))
    return COMPARE_LIVE_EXIT_REGRESSION if result["verdict"] == "regression" else 0


def cmd_same_envelope(staged: pathlib.Path, existing: pathlib.Path) -> None:
    """Deploy guard: is the existing immutable release envelope the staged one?

    The envelope directory name hashes every file except release.json.sig
    (SPEC-023 §3.8), so one name can hold the same release with or without the
    manifest signature. Every other file must match byte for byte and the
    file sets must agree. A signature present on both sides must be identical;
    a signature present on one side only must verify over that side's
    release.json, which is then byte-identical to the other side's.
    """
    def regular_files(directory: pathlib.Path) -> dict[str, pathlib.Path]:
        if directory.is_symlink() or not directory.is_dir():
            fail(f"same-envelope: {directory} is not a directory")
        files: dict[str, pathlib.Path] = {}
        for child in directory.iterdir():
            if child.is_symlink() or not child.is_file():
                fail(f"same-envelope: {child} is not a regular file")
            files[child.name] = child
        return files

    staged_files, existing_files = regular_files(staged), regular_files(existing)
    sig = MANIFEST_SIGNATURE_NAME
    staged_names, existing_names = set(staged_files) - {sig}, set(existing_files) - {sig}
    if staged_names != existing_names:
        fail(
            "same-envelope: file sets differ "
            f"(staged only: {sorted(staged_names - existing_names)}, existing only: {sorted(existing_names - staged_names)})"
        )
    for name in sorted(staged_names):
        if staged_files[name].read_bytes() != existing_files[name].read_bytes():
            fail(f"same-envelope: {name} differs")
    if sig in staged_files and sig in existing_files:
        if staged_files[sig].read_bytes() != existing_files[sig].read_bytes():
            fail(f"same-envelope: {sig} differs")
    elif sig in staged_files or sig in existing_files:
        side, directory = ("staged", staged) if sig in staged_files else ("existing", existing)
        key_id = verify_release_manifest_sidecar(directory / "release.json", keyring(directory / "trusted-keys.json"))
        print(f"same-envelope: only the {side} envelope carries {sig} (key_id={key_id}); it verifies over the identical release.json")
    print(f"same-envelope: {existing} holds the staged release")


# #1688 C3: serving closure, deny-by-default. A recommendable candidate row that
# also carries a rate-card row is something buyers can be routed to and billed
# for, so its served model MUST be pinned by Tier-2 to the same hash unless it
# is listed, with a reviewed reason, in `not-buyer-serving.json`.
NOT_BUYER_SERVING_PATH = CATALOG_DIR / "not-buyer-serving.json"
NOT_BUYER_SERVING_SCHEMA = "macprovider.not-buyer-serving.v1"


def load_serving_exclusions(data: bytes, label: str) -> set[str]:
    obj = strict_json(data, label)
    exact_keys(obj, {"schema_version", "models"}, {"schema_version", "models"}, label)
    if obj["schema_version"] != NOT_BUYER_SERVING_SCHEMA:
        fail(f"{label}: schema_version must be {NOT_BUYER_SERVING_SCHEMA}")
    if not isinstance(obj["models"], list):
        fail(f"{label}: models must be a list")
    out: set[str] = set()
    for idx, entry in enumerate(obj["models"]):
        entry_label = f"{label}: models[{idx}]"
        if not isinstance(entry, dict):
            fail(f"{entry_label} must be an object")
        exact_keys(entry, {"model_id", "reason"}, {"model_id", "reason"}, entry_label)
        model_id, reason = entry["model_id"], entry["reason"]
        if not isinstance(model_id, str) or not MODEL_ID.fullmatch(model_id):
            fail(f"{entry_label}: model_id must be an org/name model id")
        if not isinstance(reason, str) or not reason.strip():
            fail(f"{entry_label}: reason required")
        normalized = model_id.lower().strip()
        if normalized in out:
            fail(f"{entry_label}: duplicate model_id {model_id!r}")
        out.add(normalized)
    return out


def _served_rows(candidate_obj: dict, rate_card_obj: dict, tier2_models: dict[str, str]):
    """(model_id, normalized, auto_hash, pinned) for every recommendable, rate-carded row."""
    for key, row in candidate_obj["rows"].items():
        if row["runtime_status"] != "recommendable" or resolved_rate_row(rate_card_obj["rows"], key) is None:
            continue
        normalized = row["model_id"].lower().strip()
        auto_hash = row.get("model_sha256")
        pinned = isinstance(auto_hash, str) and tier2_models.get(normalized) == auto_hash
        yield row["model_id"], normalized, auto_hash, pinned


def serving_closure_failures(
    candidate_obj: dict, rate_card_obj: dict, tier2_data: bytes, excluded: set[str]
) -> list[str]:
    """Served model ids (recommendable + rate row) lacking a matching Tier-2 hash, not excluded."""
    tier2_models = load_tier2_models(tier2_data)
    return sorted({
        model_id
        for model_id, normalized, _, pinned in _served_rows(candidate_obj, rate_card_obj, tier2_models)
        if not pinned and normalized not in excluded
    })


def stale_serving_exclusions(
    candidate_obj: dict, rate_card_obj: dict, tier2_data: bytes, excluded: set[str]
) -> list[str]:
    """Excluded model ids that the release pins anyway (Tier-2 model_id+sha256 match).

    An exclusion only excuses a missing pin; it adds no routing predicate
    (SPEC-008), so a pinned model is buyer-serving whatever the file says, and
    keeping its exclusion would hide it from evidence (e)."""
    tier2_models = load_tier2_models(tier2_data)
    return sorted({
        model_id
        for model_id, normalized, _, pinned in _served_rows(candidate_obj, rate_card_obj, tier2_models)
        if pinned and normalized in excluded
    })


def _fail_stale_exclusions(stale: list[str]) -> None:
    if stale:
        fail("; ".join(f"remove the exclusion: {model} is structurally buyer-serving" for model in stale))


def check_serving_closure(
    candidate_data: bytes, rate_card_data: bytes, tier2_data: bytes, excluded: set[str]
) -> None:
    check_tier2_binding(candidate_data, tier2_data)
    candidate_obj, rate_card_obj = validate_candidate(candidate_data), validate_rate_card(rate_card_data)
    _fail_stale_exclusions(stale_serving_exclusions(candidate_obj, rate_card_obj, tier2_data, excluded))
    failures = serving_closure_failures(candidate_obj, rate_card_obj, tier2_data, excluded)
    if failures:
        fail(
            f"serving closure: {len(failures)} recommendable rate-carded model(s) have no matching "
            "Tier-2 model_id+sha256 and are not listed in not-buyer-serving.json: " + ", ".join(failures)
        )


def buyer_serving_set(release: pathlib.Path) -> dict[str, dict]:
    """The models `release` lets buyers be routed to and billed for (#1688 R017 evidence (e)).

    Structural, like the runtime: recommendable, rate-carded, AND pinned by
    Tier-2 to the same model_id+sha256. Exclusions are NOT subtracted: they
    excuse a missing pin and add no routing predicate, so they cannot make a
    pinned model non-serving. Keyed by normalized model_id.
    """
    candidate_obj = validate_candidate((release / "autotune-candidates.json").read_bytes())
    rate_card_obj = validate_rate_card((release / RATE_CARD_FEED_NAME).read_bytes())
    tier2_models = load_tier2_models((release / TIER2_CATALOG_FEED_NAME).read_bytes())
    return {
        normalized: {"model_id": model_id, "sha256": auto_hash}
        for model_id, normalized, auto_hash, pinned in _served_rows(candidate_obj, rate_card_obj, tier2_models)
        if pinned
    }


def check_release_exclusions(release: pathlib.Path, excluded: set[str]) -> None:
    """Refuse an exclusion file that lists a model `release` pins (a stale exclusion)."""
    _fail_stale_exclusions(stale_serving_exclusions(
        validate_candidate((release / "autotune-candidates.json").read_bytes()),
        validate_rate_card((release / RATE_CARD_FEED_NAME).read_bytes()),
        (release / TIER2_CATALOG_FEED_NAME).read_bytes(),
        excluded,
    ))


def buyer_serving_diff(incoming: dict[str, dict], live: dict[str, dict]) -> dict:
    """added/removed by model_id; changed = same model_id served at a different sha256."""
    return {
        "added": [incoming[k] for k in sorted(incoming.keys() - live.keys())],
        "removed": [live[k] for k in sorted(live.keys() - incoming.keys())],
        "changed": [
            {"model_id": incoming[k]["model_id"], "live_sha256": live[k]["sha256"], "sha256": incoming[k]["sha256"]}
            for k in sorted(incoming.keys() & live.keys())
            if incoming[k]["sha256"] != live[k]["sha256"]
        ],
    }


def cmd_buyer_serving_set(
    release: pathlib.Path,
    exclusions_path: pathlib.Path | None,
    live: pathlib.Path | None,
    live_exclusions_path: pathlib.Path | None,
) -> None:
    def load(path: pathlib.Path | None) -> set[str]:
        return set() if path is None else load_serving_exclusions(path.read_bytes(), str(path))

    try:
        # The incoming exclusions must not list a model the release pins; the
        # live ones are schema-checked only (live is history, judged as served).
        check_release_exclusions(release, load(exclusions_path))
        incoming_set = buyer_serving_set(release)
        if live is None:
            if live_exclusions_path is not None:
                fail("buyer-serving-set: --live-exclusions requires --diff-live")
            result: dict = {"models": [incoming_set[k] for k in sorted(incoming_set)]}
        else:
            # An exclusion dropped by the incoming release makes a model newly
            # buyer-serving; reusing one file for both sides would hide that.
            if (exclusions_path is None) != (live_exclusions_path is None):
                fail("buyer-serving-set: --diff-live needs both --exclusions and --live-exclusions, or neither")
            load(live_exclusions_path)
            result = buyer_serving_diff(incoming_set, buyer_serving_set(live))
    except (KeyError, TypeError, ValueError, AttributeError) as exc:
        fail(f"buyer-serving-set: malformed release input: {exc!r}")
    print(json.dumps(result, sort_keys=True))


# #1688 C2: `content-gate` decides, offline, whether a committed release may go
# live through the catalog-content lane (no runtime release). Deny-by-default:
# `ok` only when every rule holds; otherwise `lane` names where the change must go.
CONTENT_GATE_EXIT_NOT_ELIGIBLE = 3
CONTENT_GATE_MAX_AGE = _dt.timedelta(days=30)
CONTENT_GATE_MAX_FUTURE = _dt.timedelta(minutes=10)
# Most-restrictive lane first: a release that is both a keyring change and a
# pricing change is a full provider-app release, not a pricing correction.
# #1693: an eligible rows-only pricing diff is `ok` in the catalog-content lane;
# the pricing refusals rank after `unverified-commit` / `stale-or-future` so
# those still win the reported lane.
CONTENT_GATE_LANE_ORDER = (
    "invalid-release", "full-provider-app", "unknown-predecessor",
    "unverified-commit", "stale-or-future", "pricing-globals", "pricing-unacked-move",
    "freshness-or-noop",
)
# Committed location of every release-directory file (repo-relative).
_CONTENT_GATE_STATIC_FILES = tuple(
    name + suffix
    for name in ("autotune-candidates.json", "demand-rank.json", RATE_CARD_FEED_NAME, ARTIFACT_FEED_NAME)
    for suffix in ("", ".sig")
)
_CONTENT_GATE_CATALOG_FILES = ("release.json", "release.json.sig", "trusted-keys.json", TIER2_CATALOG_FEED_NAME)


def _content_gate_committed_path(name: str) -> str:
    if name in _CONTENT_GATE_STATIC_FILES:
        return f"phase3-binary/dist/static/{name}"
    return f"phase3-binary/catalog/autotune/{name}"


def _git_show(repo: pathlib.Path, commit: str, path: str) -> bytes | None:
    result = subprocess.run(
        ["git", "-C", str(repo), "show", f"{commit}:{path}"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False,
    )
    return result.stdout if result.returncode == 0 else None


def _native_mtp_binding_module():
    # Load the reviewed verifier shipped beside this catalog verifier. A caller
    # cannot replace verification with an object or a claimed success boolean.
    path = ROOT / "scripts" / "native_mtp_binding_bundle.py"
    spec = importlib.util.spec_from_file_location("native_mtp_binding_bundle", path)
    if spec is None or spec.loader is None:
        raise ValueError("native binding bundle verifier is unavailable")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def _validate_native_mtp_release_closure(directory: pathlib.Path, native_mtp_present: bool) -> None:
    try:
        _native_mtp_binding_module().validate_release_directory(
            directory, native_mtp_present=native_mtp_present,
        )
    except ValueError as exc:
        fail(f"native MTP release file closure: {exc}")


def content_gate_commit_reasons(release: pathlib.Path, commit: str, repo: pathlib.Path = ROOT) -> list[str]:
    if not HEX40.fullmatch(commit):
        return [f"--commit must be a full 40-hex commit sha, got {commit!r}"]
    ancestor = subprocess.run(
        ["git", "-C", str(repo), "merge-base", "--is-ancestor", commit, "origin/main"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
    )
    if ancestor.returncode != 0:
        return [f"commit {commit} is not an ancestor of origin/main"]
    reasons = []
    for name in _CONTENT_GATE_STATIC_FILES + _CONTENT_GATE_CATALOG_FILES:
        local = release / name
        committed = _git_show(repo, commit, _content_gate_committed_path(name))
        if not local.exists() and committed is None:
            continue
        if not local.exists() or committed is None or local.read_bytes() != committed:
            reasons.append(f"{name} bytes differ from {_content_gate_committed_path(name)} at {commit}")
    return reasons


def _content_gate_invariants(directory: pathlib.Path) -> dict:
    """Fields a catalog-content release may never change (they need a provider-app release)."""
    manifest_obj = _load_release_manifest(directory)
    tier2_obj = strict_json((directory / TIER2_CATALOG_FEED_NAME).read_bytes(), f"{directory}/{TIER2_CATALOG_FEED_NAME}")
    feed_fields = {}
    for name in RENEWAL_CONTINUITY_FEEDS + ((ARTIFACT_FEED_NAME,) if (directory / ARTIFACT_FEED_NAME).exists() else ()):
        obj = strict_json((directory / name).read_bytes(), f"{directory}/{name}")
        feed_fields[name] = {k: obj.get(k) for k in ("schema_version", "policy_version", "source")}
    return {
        "policy_version": manifest_obj.get("policy_version"),
        "schema_version": {
            "release.json": manifest_obj.get("schema_version"),
            TIER2_CATALOG_FEED_NAME: tier2_obj.get("version"),
            **{name: fields["schema_version"] for name, fields in feed_fields.items()},
        },
        "feed_policy_versions": {name: fields["policy_version"] for name, fields in feed_fields.items()},
        "feed_sources": {name: fields["source"] for name, fields in feed_fields.items()},
        "signer_key_id": {
            **{name: entry.get("signer_key_id") for name, entry in manifest_obj["feeds"].items()},
            "tier2-catalog.json#signature.key_id": (tier2_obj.get("signature") or {}).get("key_id")
            if isinstance(tier2_obj.get("signature"), dict) else None,
        },
        "artifact_bound": ARTIFACT_FEED_NAME in manifest_obj["feeds"],
    }


def _rate_card_rows_content(directory: pathlib.Path) -> str:
    obj = strict_json((directory / RATE_CARD_FEED_NAME).read_bytes(), f"{directory}/{RATE_CARD_FEED_NAME}")
    # generated_at is restamped; version is the rows-projection hash (moves with
    # rows); policy_version is judged by the full-provider-app rule.
    for field in ("generated_at", "version", "policy_version"):
        obj.pop(field, None)
    return json.dumps(obj, sort_keys=True)


# #1693 effective-price diff. A pricing release may move a SERVED model onto a
# different rate row (a removal drops it to `default`; an addition can shadow a
# normalized key). Such a move is refused unless the reviewed commit lists it.
ACKNOWLEDGED_PRICING_MOVES_PATH = CATALOG_DIR / "acknowledged-pricing-moves.json"
ACKNOWLEDGED_PRICING_MOVES_SCHEMA = "macprovider.acknowledged-pricing-moves.v1"
PRICING_EFFECTIVE_DIFF_SCHEMA = "macprovider.pricing-effective-diff.v1"
COORDINATOR_CONFIG_REPO_PATH = "phase4-coordinator/dist/coordinator.yaml"
# `MODEL_KEY` modulo ASCII case: on these names Python and Go `NormalizeModelKey`
# agree exactly (ASCII only, no whitespace, so strip/lower cannot diverge). Any
# other name is left to the Go validator (C2) and reported as unresolved.
PRICING_RESOLVABLE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$")


# Unicode general categories that must never reach an operator's terminal raw:
# controls, format characters (every bidi embedding/override/isolate and mark,
# U+061C, U+200E/U+200F, U+202A-U+202E, U+2066-U+2069, zero-width characters)
# and line/paragraph separators.
ESCAPED_UNICODE_CATEGORIES = frozenset({"Cc", "Cf", "Zl", "Zp"})


def escape_model_name(name: str) -> str:
    """Render a buyer-controlled name for the diff and terminal. C0, DEL, C1 and the
    backslash itself become `\\xNN`; any other Cc/Cf/Zl/Zp code point becomes
    `\\uXXXX` (`\\UXXXXXXXX` above U+FFFF). Every escape starts with a backslash
    and its letter fixes its length, and a literal backslash is always escaped,
    so the encoding is injective and its output has no control, format or
    separator character."""
    out = []
    for ch in name:
        code = ord(ch)
        if code < 0x20 or 0x7F <= code <= 0x9F or ch == "\\":
            out.append(f"\\x{code:02x}")
        elif unicodedata.category(ch) in ESCAPED_UNICODE_CATEGORIES:
            out.append(f"\\u{code:04x}" if code <= 0xFFFF else f"\\U{code:08x}")
        else:
            out.append(ch)
    return "".join(out)


def pricing_canonical_bytes(value: object) -> bytes:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("ascii")


def pricing_credit_rows(rows: dict) -> dict:
    """Published rate-card rows projected onto the three credit fields."""
    return {key: {field: row[field] for field in RATE_CREDIT_FIELDS} for key, row in rows.items()}


def coordinator_credit_rows(text: str) -> dict:
    """`rewards.rate_card` of a coordinator yaml mapped onto the published credit fields (rule 4)."""
    _, _, rows = parse_coordinator_rewards(text)
    out = {}
    for key, row in rows.items():
        missing = sorted(set(COORDINATOR_RATE_FIELD_MAP.values()) - set(row))
        if missing:
            fail(f"coordinator.yaml: rewards.rate_card.{key} is missing {missing}")
        out[key] = {field: row[coordinator_field] for field, coordinator_field in COORDINATOR_RATE_FIELD_MAP.items()}
    if "default" not in out:
        fail("coordinator.yaml: rewards.rate_card.default is required")
    return out


def pricing_table_sha256(credit_rows: dict) -> str:
    return sha256(pricing_canonical_bytes(credit_rows))


def pricing_rows_diff(live: dict, candidate: dict) -> dict:
    """Row-level credit diff: {changed, added, removed} (the gate's `pricing` object)."""
    return {
        "changed": [
            {"row": escape_model_name(key), "old": live[key], "new": candidate[key]}
            for key in sorted(live.keys() & candidate.keys())
            if live[key] != candidate[key]
        ],
        "added": [{"row": escape_model_name(key), "new": candidate[key]} for key in sorted(candidate.keys() - live.keys())],
        "removed": [{"row": escape_model_name(key), "old": live[key]} for key in sorted(live.keys() - candidate.keys())],
    }


def rate_row_for(rows: dict, model: str) -> str | None:
    """Port of `billing.RateFor` returning the resolved ROW KEY: exact, else
    normalized (when it differs), else `default`."""
    if model in rows:
        return model
    normalized = normalize_model_key(model)
    if normalized != model and normalized in rows:
        return normalized
    return "default" if "default" in rows else None


def load_pricing_move_acks(data: bytes, label: str) -> set[tuple[str, str, str]]:
    """`acknowledged-pricing-moves.json`: {schema_version, description?, moves: [{model, from_row, to_row}]}.

    An entry acknowledges exactly one served model moving from one resolved rate
    row to another; it never covers a different origin or destination row.
    """
    obj = strict_json(data, label)
    exact_keys(obj, {"schema_version", "description", "moves"}, {"schema_version", "moves"}, label)
    if obj["schema_version"] != ACKNOWLEDGED_PRICING_MOVES_SCHEMA:
        fail(f"{label}: schema_version must be {ACKNOWLEDGED_PRICING_MOVES_SCHEMA!r}")
    if "description" in obj and not isinstance(obj["description"], str):
        fail(f"{label}: description must be a string")
    if not isinstance(obj["moves"], list):
        fail(f"{label}: moves must be a list")
    acks: set[tuple[str, str, str]] = set()
    for index, entry in enumerate(obj["moves"]):
        entry_label = f"{label}: moves[{index}]"
        if not isinstance(entry, dict):
            fail(f"{entry_label}: must be an object")
        exact_keys(entry, {"model", "from_row", "to_row"}, {"model", "from_row", "to_row"}, entry_label)
        if not all(isinstance(entry[field], str) and entry[field] for field in ("model", "from_row", "to_row")):
            fail(f"{entry_label}: model, from_row and to_row must be non-empty strings")
        if entry["from_row"] == entry["to_row"]:
            fail(f"{entry_label}: from_row equals to_row; that is not a move")
        triple = (entry["model"], entry["from_row"], entry["to_row"])
        if triple in acks:
            fail(f"{entry_label}: duplicate acknowledgement")
        acks.add(triple)
    return acks


def pricing_move_is_own_row(name: str, old_row: str, new_row: str) -> bool:
    """SPEC-023-R019 rule 2 (v0.18.1): a served name that resolved to `default`
    and now resolves to an added row whose key is exactly that name is the
    intended effect of adding the row, not an unreviewed move. Every other move
    (a removal, a row capturing a different or normalized name, a move between
    two non-default rows) still needs an acknowledgement."""
    return old_row == "default" and new_row != "default" and new_row == name


def release_model_names(directory: pathlib.Path) -> set[str]:
    """Every catalog key and served `model_id` of a release directory."""
    obj = strict_json((directory / "autotune-candidates.json").read_bytes(), f"{directory}/autotune-candidates.json")
    names = set()
    for key, row in obj["rows"].items():
        names.add(key)
        if isinstance(row.get("model_id"), str) and row["model_id"]:
            names.add(row["model_id"])
    return names


def pricing_model_moves(live: dict, candidate: dict, names: set[str], acks: set[tuple[str, str, str]]) -> dict:
    """Per served name: the rows RateFor resolves before and after, when row or credits move."""
    models, unresolved, unacknowledged = [], [], []
    for name in sorted(names, key=escape_model_name):
        if not PRICING_RESOLVABLE_NAME.fullmatch(name):
            unresolved.append(escape_model_name(name))
            continue
        old_row, new_row = rate_row_for(live, name), rate_row_for(candidate, name)
        if old_row is None or new_row is None:
            fail(f"pricing diff: {escape_model_name(name)!r} resolves to no row (default row missing)")
        if old_row == new_row and live[old_row] == candidate[new_row]:
            continue
        move = old_row != new_row
        models.append({
            "model": escape_model_name(name),
            "old_row": escape_model_name(old_row),
            "new_row": escape_model_name(new_row),
            "old": live[old_row],
            "new": candidate[new_row],
            "move": move,
        })
        if move and (name, old_row, new_row) not in acks and not pricing_move_is_own_row(name, old_row, new_row):
            unacknowledged.append(escape_model_name(name))
    return {"models": models, "unresolved_names": unresolved, "unacknowledged_moves": unacknowledged}


def load_model_name_list(data: bytes, label: str) -> set[str]:
    try:
        value = json.loads(data.decode("utf-8"), object_pairs_hook=lambda pairs: fail(f"{label}: must be a JSON array of strings"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        fail(f"{label}: invalid JSON: {exc}")
    if not isinstance(value, list) or not all(isinstance(name, str) for name in value):
        fail(f"{label}: must be a JSON array of strings")
    return set(value)


def names_sha256(names: set[str]) -> str:
    return sha256(pricing_canonical_bytes(sorted(escape_model_name(name) for name in names)))


def pricing_effective_diff(
    live: dict,
    candidate: dict,
    base_names: set[str],
    pinned_names: set[str],
    ack_data: bytes,
    new_names: set[str] = frozenset(),
) -> tuple[dict, dict]:
    """(diff, new): `diff` is the operator-acked object over table keys ∪ release
    names ∪ PINNED names; `new` covers only names first seen after pinning and is
    kept out of the digest, so a name leaving the window never invalidates the
    ack while a new name that creates an unacknowledged move still refuses."""
    acks = load_pricing_move_acks(ack_data, "acknowledged-pricing-moves.json")
    names = set(base_names) | set(live) | set(candidate) | set(pinned_names)
    moves = pricing_model_moves(live, candidate, names, acks)
    diff = {
        "schema_version": PRICING_EFFECTIVE_DIFF_SCHEMA,
        "live_table_sha256": pricing_table_sha256(live),
        "candidate_table_sha256": pricing_table_sha256(candidate),
        "acknowledged_moves_sha256": sha256(ack_data),
        "pinned_names_sha256": names_sha256(set(pinned_names)),
        "names_sha256": names_sha256(names),
        "rows": pricing_rows_diff(live, candidate),
        **moves,
    }
    return diff, pricing_model_moves(live, candidate, set(new_names) - names, acks)


PRICING_ACKNOWLEDGED_SCHEMA = "macprovider.pricing-acknowledged.v1"
# The coordinator validator's resolved-rate fields (`autotuneResolvedRate`).
PRICING_RESOLVED_RATE_FIELDS = ("completion_credits_per_mtok", "prompt_cache_hit_credits_per_mtok", "prompt_credits_per_mtok")


def _pricing_resolved_rate(value: object, label: str) -> dict:
    if not isinstance(value, dict):
        fail(f"{label}: must be an object")
    fields = {"row_key", *PRICING_RESOLVED_RATE_FIELDS}
    exact_keys(value, fields, fields, label)
    if not isinstance(value["row_key"], str) or not value["row_key"]:
        fail(f"{label}: row_key must be a non-empty string (no matching row and no default)")
    for field in PRICING_RESOLVED_RATE_FIELDS:
        if type(value[field]) is not int or value[field] < 0:
            fail(f"{label}: {field} must be a non-negative integer")
    return {"row_key": value["row_key"], **{field: value[field] for field in PRICING_RESOLVED_RATE_FIELDS}}


def _pricing_resolution_entry(value: object, label: str) -> dict:
    if not isinstance(value, dict):
        fail(f"{label}: must be an object")
    exact_keys(value, {"name", "old", "new"}, {"name", "old", "new"}, label)
    if not isinstance(value["name"], str):
        fail(f"{label}: name must be a string")
    return {
        "name": value["name"],
        "old": _pricing_resolved_rate(value["old"], f"{label}.old"),
        "new": _pricing_resolved_rate(value["new"], f"{label}.new"),
    }


def pricing_acknowledged_object(diff: dict, resolutions: object) -> dict:
    """The object the operator acknowledges (#1693 L3): the effective diff plus
    the coordinator binary's resolution of every digested name outside the
    Python key grammar (`diff.unresolved_names`), with old/new row key and all
    three credits, escaped and sorted. Resolutions of names first seen after
    pinning stay out of it (judged only by the move check), so a name leaving
    or entering the 30-day window never changes the acknowledged digest."""
    digested = diff.get("unresolved_names")
    if not isinstance(digested, list) or not all(isinstance(name, str) for name in digested):
        fail("pricing diff: unresolved_names must be a list of strings")
    if not isinstance(resolutions, list):
        fail("model_resolutions must be a list")
    wanted = set(digested)
    entries: dict[str, dict] = {}
    for index, value in enumerate(resolutions):
        entry = _pricing_resolution_entry(value, f"model_resolutions[{index}]")
        name = escape_model_name(entry["name"])
        if name not in wanted:
            continue
        if name in entries:
            fail(f"model_resolutions: duplicate resolution for {name!r}")
        entries[name] = {
            "name": name,
            **{side: dict(entry[side], row_key=escape_model_name(entry[side]["row_key"])) for side in ("old", "new")},
        }
    missing = sorted(wanted - entries.keys())
    if missing:
        fail(f"model_resolutions: the coordinator binary did not resolve {missing}")
    return {
        "schema_version": PRICING_ACKNOWLEDGED_SCHEMA,
        "effective_diff": diff,
        "model_resolutions": [entries[name] for name in sorted(entries)],
    }


def cmd_pricing_effective_diff(
    live_config: pathlib.Path | None,
    live_rate_card: pathlib.Path | None,
    candidate_rate_card: pathlib.Path,
    releases: list[pathlib.Path],
    pinned_names_path: pathlib.Path,
    new_names_path: pathlib.Path | None,
    ack_path: pathlib.Path,
    output: pathlib.Path,
) -> int:
    if (live_config is None) == (live_rate_card is None):
        fail("pricing-effective-diff: exactly one of --live-config / --live-rate-card is required")
    if live_config is not None:
        try:
            live_text = live_config.read_bytes().decode("utf-8")
        except UnicodeDecodeError as exc:
            fail(f"{live_config}: not UTF-8: {exc}")
        live = coordinator_credit_rows(live_text)
    else:
        live = pricing_credit_rows(validate_rate_card(live_rate_card.read_bytes())["rows"])
    candidate = pricing_credit_rows(validate_rate_card(candidate_rate_card.read_bytes())["rows"])
    base_names: set[str] = set()
    try:
        for release in releases:
            base_names |= release_model_names(release)
    except (KeyError, TypeError, AttributeError) as exc:
        fail(f"pricing-effective-diff: malformed release input: {exc!r}")
    pinned = load_model_name_list(pinned_names_path.read_bytes(), str(pinned_names_path))
    new = set() if new_names_path is None else load_model_name_list(new_names_path.read_bytes(), str(new_names_path))
    diff, new_moves = pricing_effective_diff(live, candidate, base_names, pinned, ack_path.read_bytes(), new)
    data = pricing_canonical_bytes(diff)
    write_new_file(output, data)
    ok = not diff["unacknowledged_moves"] and not new_moves["unacknowledged_moves"]
    print(json.dumps({
        "ok": ok,
        "pricing_diff_sha256": sha256(data),
        "pinned_names_sha256": diff["pinned_names_sha256"],
        "unresolved_names": diff["unresolved_names"],
        "unacknowledged_moves": diff["unacknowledged_moves"],
        "new_names": new_moves,
        "output": str(output),
    }, sort_keys=True, ensure_ascii=True))
    return 0 if ok else CONTENT_GATE_EXIT_NOT_ELIGIBLE


def _content_gate_pricing(
    release: pathlib.Path,
    live: pathlib.Path,
    by_lane: dict[str, list[str]],
    ack_data: bytes | None,
    pricing_diff: bytes | None,
    pricing_diff_sha256: str | None,
) -> dict:
    """#1693 pricing scope. Returns the `pricing` rows diff; appends refusals to `by_lane`."""
    release_obj = strict_json((release / RATE_CARD_FEED_NAME).read_bytes(), f"{release}/{RATE_CARD_FEED_NAME}")
    live_obj = strict_json((live / RATE_CARD_FEED_NAME).read_bytes(), f"{live}/{RATE_CARD_FEED_NAME}")
    live_rows, release_rows = live_obj["rows"], release_obj["rows"]
    if "default" not in release_rows:
        by_lane["invalid-release"].append("rate-card.json removes the default row")
        return {"changed": [], "added": [], "removed": []}
    if release_obj["usd_per_million_credits"] != live_obj["usd_per_million_credits"]:
        by_lane["pricing-globals"].append(
            f"rate-card usd_per_million_credits changed vs live "
            f"({live_obj['usd_per_million_credits']} -> {release_obj['usd_per_million_credits']}); runtime lane"
        )
    for field in ("provider_share_bps", "global_multiplier_ppm"):
        changed_rows = sorted(key for key, row in release_rows.items() if row[field] != live_rows["default"][field])
        if changed_rows:
            by_lane["pricing-globals"].append(
                f"rate-card {field} differs from live on rows {changed_rows}; runtime lane"
            )
    live_credits, release_credits = pricing_credit_rows(live_rows), pricing_credit_rows(release_rows)
    rows_diff = pricing_rows_diff(live_credits, release_credits)
    if not any(rows_diff.values()):
        return rows_diff
    if ack_data is None:
        by_lane["pricing-unacked-move"].append("acknowledged-pricing-moves.json is unavailable; a pricing release needs it")
        return rows_diff
    try:
        acks = load_pricing_move_acks(ack_data, "acknowledged-pricing-moves.json")
    except CatalogError as exc:
        by_lane["pricing-unacked-move"].append(str(exc))
        return rows_diff
    names = release_model_names(release) | release_model_names(live)
    offline = pricing_model_moves(live_credits, release_credits, names | set(live_credits) | set(release_credits), acks)
    for name in offline["unacknowledged_moves"]:
        by_lane["pricing-unacked-move"].append(
            f"served model {name!r} moves rate row without an entry in acknowledged-pricing-moves.json"
        )
    if pricing_diff is None:
        return rows_diff
    reasons = by_lane["pricing-unacked-move"]
    if sha256(pricing_diff) != pricing_diff_sha256:
        reasons.append("pricing-diff.json sha256 does not match --pricing-diff-sha256")
        return rows_diff
    try:
        acknowledged = strict_json(pricing_diff, "pricing-diff.json")
        top = {"schema_version", "effective_diff", "model_resolutions"}
        exact_keys(acknowledged, top, top, "pricing-diff.json")
        if acknowledged["schema_version"] != PRICING_ACKNOWLEDGED_SCHEMA:
            fail(f"pricing-diff.json: schema_version must be {PRICING_ACKNOWLEDGED_SCHEMA!r}")
        diff = acknowledged["effective_diff"]
        if not isinstance(diff, dict) or diff.get("schema_version") != PRICING_EFFECTIVE_DIFF_SCHEMA:
            fail(f"pricing-diff.json: schema_version must be {PRICING_EFFECTIVE_DIFF_SCHEMA!r}")
        expected = {
            "live_table_sha256": pricing_table_sha256(live_credits),
            "candidate_table_sha256": pricing_table_sha256(release_credits),
            "acknowledged_moves_sha256": sha256(ack_data),
            "rows": rows_diff,
        }
        for field, value in expected.items():
            if diff.get(field) != value:
                reasons.append(f"pricing-diff.json {field} does not match this release, live and acknowledgements")
        escaped_acks = {tuple(escape_model_name(part) for part in ack) for ack in acks}
        models = diff.get("models")
        if not isinstance(models, list) or not isinstance(diff.get("unacknowledged_moves"), list):
            fail("pricing-diff.json: models and unacknowledged_moves must be lists")
        for name in diff["unacknowledged_moves"]:
            reasons.append(f"pricing-diff.json lists unacknowledged move {name!r}")
        for entry in models:
            if (entry["old_row"] != entry["new_row"] and (entry["model"], entry["old_row"], entry["new_row"]) not in escaped_acks
                    and not pricing_move_is_own_row(entry["model"], entry["old_row"], entry["new_row"])):
                reasons.append(f"pricing-diff.json move {entry['model']!r} is not acknowledged")
        # The coordinator-resolved names: exactly the digested unresolved names,
        # each in the validator's shape, every row move acknowledged.
        resolutions = acknowledged["model_resolutions"]
        if not isinstance(resolutions, list):
            fail("pricing-diff.json: model_resolutions must be a list")
        checked = [_pricing_resolution_entry(value, f"pricing-diff.json model_resolutions[{index}]") for index, value in enumerate(resolutions)]
        if [entry["name"] for entry in checked] != diff.get("unresolved_names"):
            reasons.append("pricing-diff.json model_resolutions do not cover exactly the digested unresolved names")
        for entry in checked:
            if entry["old"]["row_key"] != entry["new"]["row_key"] and (
                entry["name"], entry["old"]["row_key"], entry["new"]["row_key"]
            ) not in escaped_acks and not pricing_move_is_own_row(entry["name"], entry["old"]["row_key"], entry["new"]["row_key"]):
                reasons.append(f"pricing-diff.json coordinator-resolved move {entry['name']!r} is not acknowledged")
    except (CatalogError, KeyError, TypeError) as exc:
        reasons.append(f"pricing-diff.json malformed: {exc}")
    return rows_diff


def content_gate_commit_block(release: pathlib.Path, commit: str, repo: pathlib.Path) -> tuple[str | None, list[str]]:
    """The commit's tracked coordinator `rate_card` block must equal the release rows (#1693)."""
    committed = _git_show(repo, commit, COORDINATOR_CONFIG_REPO_PATH)
    if committed is None:
        return None, [f"commit {commit} lacks {COORDINATOR_CONFIG_REPO_PATH}"]
    try:
        block = extract_coordinator_rate_card_block(committed, f"{COORDINATOR_CONFIG_REPO_PATH}@{commit}")
        release_obj = strict_json((release / RATE_CARD_FEED_NAME).read_bytes(), f"{release}/{RATE_CARD_FEED_NAME}")
        check_rate_card_parity(release_obj, committed.decode("utf-8"))
    except CatalogError as exc:
        return None, [f"{COORDINATOR_CONFIG_REPO_PATH} at {commit} does not bind the release rate card: {exc}"]
    return sha256(block), []


def content_gate(
    release: pathlib.Path,
    live: pathlib.Path,
    ledger_path: pathlib.Path,
    *,
    commit: str | None = None,
    now: datetime | None = None,
    exclusions_data: bytes | None = None,
    repo: pathlib.Path = ROOT,
    tier2_index_path: pathlib.Path | None = None,
    ack_data: bytes | None = None,
    pricing_diff: bytes | None = None,
    pricing_diff_sha256: str | None = None,
    tier2_coordinator_config: pathlib.Path | None = None,
) -> dict:
    now = now or datetime.now(timezone.utc)
    by_lane: dict[str, list[str]] = {lane: [] for lane in CONTENT_GATE_LANE_ORDER}
    try:
        # stdout carries exactly one JSON verdict; verify-directory's progress lines go to stderr.
        with contextlib.redirect_stdout(sys.stderr):
            # An explicit Tier-2 trust root (#1693): a shipped verifier bundle
            # has no repository coordinator.yaml beside it, so the lane passes
            # the reviewed commit's bytes (sha-pinned) instead.
            if tier2_coordinator_config is None:
                verify_directory(release)
            else:
                verify_directory(release, tier2_coordinator_config=tier2_coordinator_config)
    except CatalogError as exc:
        by_lane["invalid-release"].append(f"verify-directory: {exc}")
    manifest_obj = _load_release_manifest(release)
    live_manifest = _load_release_manifest(live)

    incoming_inv, live_inv = _content_gate_invariants(release), _content_gate_invariants(live)
    for field in ("policy_version", "schema_version", "feed_policy_versions", "feed_sources", "signer_key_id", "artifact_bound"):
        if incoming_inv[field] != live_inv[field]:
            by_lane["full-provider-app"].append(
                f"{field} changed vs live: {json.dumps(live_inv[field], sort_keys=True)} -> "
                f"{json.dumps(incoming_inv[field], sort_keys=True)}"
            )
    keyring_changed = (release / "trusted-keys.json").read_bytes() != (live / "trusted-keys.json").read_bytes()
    if keyring_changed:
        by_lane["full-provider-app"].append("trusted-keys.json bytes changed vs live")
    # SPEC-023 §3.8: once the live release carries a signed manifest, a
    # successor without one would silently drop that authentication.
    if (live / MANIFEST_SIGNATURE_NAME).exists() and not (release / MANIFEST_SIGNATURE_NAME).exists():
        by_lane["invalid-release"].append(
            f"live release carries {MANIFEST_SIGNATURE_NAME}; the candidate has none"
        )

    rate_card_changed = _rate_card_rows_content(release) != _rate_card_rows_content(live)

    candidate_obj = strict_json((release / "autotune-candidates.json").read_bytes(), f"{release}/autotune-candidates.json")
    generated_at = parse_timestamp(candidate_obj.get("generated_at"), "autotune-candidates.json generated_at")
    if generated_at < now - CONTENT_GATE_MAX_AGE:
        by_lane["stale-or-future"].append(f"autotune-candidates.json generated_at {candidate_obj['generated_at']} is older than 30 days")
    if generated_at > now + CONTENT_GATE_MAX_FUTURE:
        by_lane["stale-or-future"].append(
            f"autotune-candidates.json generated_at {candidate_obj['generated_at']} is more than 10 minutes in the future"
        )

    committed_ledger: tempfile._TemporaryFileWrapper | None = None
    ack_missing = False
    if commit is not None:
        commit_reasons = content_gate_commit_reasons(release, commit, repo)
        by_lane["unverified-commit"].extend(commit_reasons)
        if not commit_reasons:
            # The reviewed commit, not the operator's working tree, decides the
            # predecessor ledger and the serving exclusions (#1688).
            ledger_bytes = _git_show(repo, commit, str(LEDGER_PATH.relative_to(ROOT)))
            exclusions_data = _git_show(repo, commit, str(NOT_BUYER_SERVING_PATH.relative_to(ROOT)))
            if ledger_bytes is None or exclusions_data is None:
                by_lane["unverified-commit"].append(
                    f"commit {commit} lacks {LEDGER_PATH.relative_to(ROOT)} or {NOT_BUYER_SERVING_PATH.relative_to(ROOT)}"
                )
            else:
                committed_ledger = tempfile.NamedTemporaryFile(prefix="content-gate-ledger-", suffix=".json")
                committed_ledger.write(ledger_bytes)
                committed_ledger.flush()
                ledger_path = pathlib.Path(committed_ledger.name)
            # #1693: the reviewed commit, not the working tree, supplies the acknowledgements.
            ack_data = _git_show(repo, commit, str(ACKNOWLEDGED_PRICING_MOVES_PATH.relative_to(ROOT)))
            ack_missing = ack_data is None

    if ack_data is None and commit is None and ACKNOWLEDGED_PRICING_MOVES_PATH.exists():
        ack_data = ACKNOWLEDGED_PRICING_MOVES_PATH.read_bytes()
    pricing = _content_gate_pricing(release, live, by_lane, ack_data, pricing_diff, pricing_diff_sha256)
    if ack_missing and any(pricing.values()):
        by_lane["unverified-commit"].append(f"commit {commit} lacks {ACKNOWLEDGED_PRICING_MOVES_PATH.relative_to(ROOT)}")
    commit_block_sha256 = None
    if commit is not None and any(pricing.values()) and not by_lane["unverified-commit"]:
        commit_block_sha256, block_reasons = content_gate_commit_block(release, commit, repo)
        by_lane["unverified-commit"].extend(block_reasons)

    try:
        if compare_live(release, live, ledger_path, tier2_index_path)["verdict"] == "regression":
            by_lane["unknown-predecessor"].append("live content matches no release in the release ledger (modulo renewal restamp)")
    finally:
        if committed_ledger is not None:
            committed_ledger.close()

    if exclusions_data is None:
        exclusions_data = NOT_BUYER_SERVING_PATH.read_bytes()
    try:
        check_serving_closure(
            (release / "autotune-candidates.json").read_bytes(),
            (release / RATE_CARD_FEED_NAME).read_bytes(),
            (release / TIER2_CATALOG_FEED_NAME).read_bytes(),
            load_serving_exclusions(exclusions_data, "not-buyer-serving.json"),
        )
    except CatalogError as exc:
        by_lane["invalid-release"].append(str(exc))

    feeds_changed = feed_continuity_drift(release, live)
    manifest_changed = _stripped_release_manifest(manifest_obj) != _stripped_release_manifest(live_manifest)
    if not feeds_changed and not manifest_changed:
        by_lane["freshness-or-noop"].append("release content equals live content; nothing to ship through the content lane")

    reasons = [reason for lane in CONTENT_GATE_LANE_ORDER for reason in by_lane[lane]]
    lane = next((name for name in CONTENT_GATE_LANE_ORDER if by_lane[name]), "catalog-content")
    return {
        "ok": not reasons,
        "lane": lane,
        "reasons": reasons,
        "release_id": manifest_obj["release_id"],
        "live_release_id": live_manifest["release_id"],
        "changed": {
            "feeds": feeds_changed,
            "tier2_models_changed": TIER2_CATALOG_FEED_NAME in feeds_changed,
            "rate_card_rows_changed": rate_card_changed,
            "trusted_keys_changed": keyring_changed,
            "release_manifest_changed": manifest_changed,
        },
        "pricing": pricing,
        "commit_block_sha256": commit_block_sha256,
        "acknowledged_moves_sha256": None if ack_data is None else sha256(ack_data),
        "pricing_diff_sha256": pricing_diff_sha256 if pricing_diff is not None else None,
    }


def cmd_content_gate(
    release: pathlib.Path, live: pathlib.Path, ledger: pathlib.Path | None, commit: str | None, now_raw: str | None,
    tier2_index_path: pathlib.Path | None = None,
    ack_path: pathlib.Path | None = None,
    pricing_diff_path: pathlib.Path | None = None,
    pricing_diff_sha256: str | None = None,
    tier2_coordinator_config: pathlib.Path | None = None,
) -> int:
    if (pricing_diff_path is None) != (pricing_diff_sha256 is None):
        fail("content-gate: --pricing-diff and --pricing-diff-sha256 go together")
    if pricing_diff_sha256 is not None and not HEX64.fullmatch(pricing_diff_sha256):
        fail("content-gate: --pricing-diff-sha256 must be 64 lowercase hex")
    if ack_path is not None and commit is not None:
        fail("content-gate: --acknowledged-moves is read from --commit when a commit is given")
    try:
        now = parse_timestamp(now_raw, "--now") if now_raw is not None else None
        if ledger is None:
            ledger = release / "release-ledger.json" if (release / "release-ledger.json").exists() else LEDGER_PATH
        result = content_gate(
            release, live, ledger, commit=commit, now=now, tier2_index_path=tier2_index_path,
            ack_data=None if ack_path is None else ack_path.read_bytes(),
            pricing_diff=None if pricing_diff_path is None else pricing_diff_path.read_bytes(),
            pricing_diff_sha256=pricing_diff_sha256, tier2_coordinator_config=tier2_coordinator_config,
        )
    except (KeyError, TypeError, ValueError, AttributeError, OSError) as exc:
        fail(f"content-gate: malformed release input: {exc!r}")
    print(json.dumps(result, sort_keys=True))
    return 0 if result["ok"] else CONTENT_GATE_EXIT_NOT_ELIGIBLE


def cmd_status() -> None:
    """Print the artifact-feed activation state and its outstanding prerequisites.

    Every distribution surface has landed (the coordinator serves the feed and
    the live gate verifies it; the release pipeline publishes, deploys, and
    renews it), so what gates activation now is the generator-side prerequisite
    list above and the operator's activation-deploy step; any future surface is
    added to `PENDING_DISTRIBUTION_SURFACES`. Printing an explicit "not
    activatable yet" state — rather than letting a
    green `verify` imply readiness — is what keeps the operator from cutting a
    release whose fifth feed no consumer can fetch.
    """
    candidate_obj = validate_candidate((CATALOG_DIR / "autotune-candidates.json").read_bytes())
    ledger = validate_release_ledger(LEDGER_PATH.read_bytes()) if LEDGER_PATH.exists() else empty_release_ledger()
    release_id = candidate_obj["version"]
    history = release_history(ledger, release_id)
    activated = latest_artifact_bound_release(history)
    published = ARTIFACT_FEED_PATH.exists()
    if activated is not None:
        state = "post-activation"
    elif artifact_bound_row(ledger["releases"].get(release_id)) or published:
        state = "activation (this release)"
    else:
        state = "pre-activation"
    print(f"catalog release      : {release_id}")
    print(f"ledger schema        : {ledger['schema_version']}")
    print(f"artifact-feed state  : {state}")
    print(f"published feed       : {'yes' if published else 'no'} ({ARTIFACT_FEED_PATH})")
    if activated is not None:
        print(f"activated by release : {activated[0]}")
        print("previous release     : --previous-release-dir is REQUIRED for the next cut")
    else:
        print("previous release     : not required (this would be the activation release)")
    print("")
    print("Generator-side activation prerequisites (--activate-artifact-feed refuses on any unmet):")
    prerequisites = artifact_activation_prerequisites(candidate_obj, ledger)
    for satisfied, detail in prerequisites:
        print(f"  [{'x' if satisfied else ' '}] {detail}")
    print("")
    print("Deferred requirements (recorded, not enforced by this slice):")
    for requirement, detail in DEFERRED_REQUIREMENTS:
        print(f"  [ ] {requirement}: {detail}")
    print("")
    print("Activation-deploy operator steps:")
    for surface, detail in ACTIVATION_DEPLOY_STEPS:
        print(f"  [ ] {surface}: {detail}")
    print("Distribution surfaces still pending:")
    for surface, detail in PENDING_DISTRIBUTION_SURFACES:
        print(f"  [ ] {surface}: {detail}")
    if not PENDING_DISTRIBUTION_SURFACES:
        print("  (none — serving, live gate, release assets, coordinator deploy, and scheduled renewal have landed; activation is gated by the prerequisites above)")
    print("")
    if any(not satisfied for satisfied, _ in prerequisites):
        print("NOT ACTIVATABLE: generator-side prerequisites are unmet.")
    elif activated is not None:
        print("ACTIVATED: cut artifact-bound releases with --previous-release-dir.")
    else:
        print(
            "Generator prerequisites are met. Activation additionally requires every "
            "distribution surface above; see docs/runbooks/catalog-artifact-feed-release.md."
        )


def cmd_check_tier2_binding(
    candidate_path: pathlib.Path,
    tier2_path: pathlib.Path,
    require_serving: bool = False,
    rate_card_path: pathlib.Path | None = None,
    exclusions_path: pathlib.Path | None = None,
) -> None:
    if not require_serving:
        if rate_card_path is not None or exclusions_path is not None:
            fail("check-tier2-binding: --rate-card/--exclusions require --require-serving")
        check_tier2_binding(candidate_path.read_bytes(), tier2_path.read_bytes())
        print(f"tier2 binding ok: {tier2_path} agrees with {candidate_path}")
        return
    rate_card_path = rate_card_path or CATALOG_DIR / RATE_CARD_FEED_NAME
    excluded = (
        load_serving_exclusions(exclusions_path.read_bytes(), str(exclusions_path))
        if exclusions_path is not None
        else set()
    )
    check_serving_closure(candidate_path.read_bytes(), rate_card_path.read_bytes(), tier2_path.read_bytes(), excluded)
    print(
        f"tier2 serving closure ok: every recommendable rate-carded model in {candidate_path} is pinned by "
        f"{tier2_path} ({len(excluded)} excluded)"
    )


def cmd_derive_tier2(
    candidate_path: pathlib.Path,
    output_path: pathlib.Path,
    *,
    catalog_id: str,
    issued_at: str,
    expires_at: str,
) -> None:
    candidate = candidate_path.read_bytes()
    candidate_obj = validate_candidate(candidate)
    # Intentionally fail closed: do not write a mislabeled unsigned body.
    derive_tier2_unsigned_body(
        candidate_obj,
        catalog_id=catalog_id,
        issued_at=issued_at,
        expires_at=expires_at,
    )
    del output_path


def cmd_stage_tier2_republish(
    candidate_path: pathlib.Path,
    binding_path: pathlib.Path,
    template_path: pathlib.Path,
    output_path: pathlib.Path,
) -> None:
    """Stage an UNSIGNED Tier-2 republish body that resolves autotune/Tier-2
    identity drift (#608) for a reviewed `template_path` catalog, using the
    already-generated `tier2-identity-binding.json` as the autotune hash
    source. Fails closed (does not write `output_path`) unless the staged
    result agrees with `candidate_path` on every overlapping model_id, so a
    caller cannot accidentally ship a body that still conflicts."""
    candidate = candidate_path.read_bytes()
    candidate_obj = validate_candidate(candidate)
    binding_data = binding_path.read_bytes()
    validate_tier2_identity_binding(binding_data, candidate, candidate_obj)
    binding_obj = strict_json(binding_data, "tier2 identity binding")
    template_obj = load_tier2_republish_template(template_path.read_bytes())
    staged, changed = stage_tier2_republish(template_obj, binding_obj)
    check_tier2_binding(candidate, staged)
    output_path.write_bytes(staged)
    if changed:
        print("stage-tier2-republish: updated sha256 for " + "; ".join(changed))
    else:
        print("stage-tier2-republish: template already agrees with autotune; no sha256 changes")
    print(
        f"stage-tier2-republish: wrote unsigned body to {output_path} "
        f"(autotune release={candidate_obj['version']!r}, models={len(template_obj['models'])}). "
        "Review the diff, then sign with scripts/sign-catalog.go and republish "
        "through the reviewed deploy path. This output is not a second identity "
        "authority; check-tier2-binding already passed against the pinned candidate."
    )


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    bootstrap_parser = sub.add_parser("bootstrap")
    bootstrap_parser.add_argument("--release-id", required=True)
    bootstrap_parser.add_argument("--generated-at", required=True)
    bootstrap_parser.add_argument("--policy-version", default="autotune-policy-v1")
    restamp_parser = sub.add_parser(
        "restamp",
        help=(
            "re-date the release SOURCE inputs for a freshness-only renewal "
            "(candidate/demand version + generated_at, rate-card source date); "
            "run `generate` afterwards to materialise the published feeds"
        ),
    )
    restamp_parser.add_argument("--release-id", required=True)
    restamp_parser.add_argument("--generated-at", required=True)
    sub.add_parser(
        "native-mtp-variants",
        help="SPEC-048 0.1.81: expand native-mtp-variants.json into the committed tuple input, "
        "self-test bank, projection manifest and release input",
    )
    generate_parser = sub.add_parser("generate")
    generate_parser.add_argument("--signer-key-id")
    generate_parser.add_argument(
        "--intake-audit-dir",
        type=pathlib.Path,
        help=(
            "operator's private intake audit store holding <release_id>/stats-intake.json and "
            "model-admission-intake.json (SPEC-023 §16.8 rule 9); defaults to "
            "$MACPROVIDER_INTAKE_AUDIT_DIR or ~/.config/macprovider/intake-audit"
        ),
    )
    generate_parser.add_argument(
        "--previous-release-dir",
        type=pathlib.Path,
        help=(
            "previous artifact-bound release directory (release.json + feeds + sidecars); "
            "authenticated against the trusted keyring and the release ledger, and a REQUIRED "
            "input once an EARLIER release has been recorded with the artifact-bound feed set "
            "(SPEC-023 §3.7.4)"
        ),
    )
    generate_parser.add_argument(
        "--activate-artifact-feed",
        action="store_true",
        help=(
            "cut the FIRST artifact-bound release (SPEC-023 §3.7.8 Stage A). Required: "
            "committing autotune-artifacts-source.json never activates the feed on its own. "
            "Refused while any generator-side prerequisite is unmet; see `status`."
        ),
    )
    generate_parser.add_argument("--market-rate-proposal", type=pathlib.Path)
    generate_parser.add_argument("--market-demand-proposal", type=pathlib.Path)
    generate_parser.add_argument("--market-snapshot", type=pathlib.Path)
    generate_parser.add_argument("--market-policy", type=pathlib.Path)
    generate_parser.add_argument(
        "--market-pegged",
        action="store_true",
        help="require the four --market-* inputs and bind this cut to the replayed OpenRouter proposals",
    )
    verify_parser = sub.add_parser("verify")
    verify_parser.add_argument("--intake-audit-dir", type=pathlib.Path, help="see generate --intake-audit-dir")
    verify_parser.add_argument(
        "--previous-release-dir",
        type=pathlib.Path,
        help=(
            "previous artifact-bound release directory, authenticated exactly as `generate` "
            "authenticates it. Supplying it re-derives the SPEC-023 §3.7.8 intake-decision "
            "transition rule (whether intake_decision_sha256 may be null) from the previous "
            "release's candidate admission state. Without it, an artifact-bound release is "
            "verified in every other respect and `verify` prints a NOTICE that the transition "
            "rule was not re-derived"
        ),
    )
    verify_parser.add_argument(
        "--market-peg-dir",
        type=pathlib.Path,
        help=(
            "archived market-peg evidence directory (market-peg-bind.json plus the rate-card and "
            "demand-rank proposals, snapshot and policy under their named-input file names). "
            "verify replays the SPEC-023 §3.3.2 rule 2 market peg from it; with "
            "--previous-release-dir it also checks held rates and held demand weights against "
            "the previous release. Needs the engine bytes the bind names"
        ),
    )
    bind_parser = sub.add_parser(
        "bind-native-mtp-self-check-record",
        help="SPEC-048 MTP-16: bind a variant's captured self-check output into native-mtp-variants.json "
        "as self_check_record, then re-expand the variants",
    )
    bind_parser.add_argument("--model-key", required=True)
    bind_parser.add_argument("--source", required=True, type=pathlib.Path,
                             help="provider or lab job log with the event=native_mtp_self_check_record line, "
                             "or the job's selfcheck-record.json")
    sub.add_parser(
        "status",
        help="print the artifact-feed activation state and its outstanding prerequisites",
    )
    pool_proven_parser = sub.add_parser(
        "intake-pool-proven-value",
        help=(
            "print the SPEC-023 §16.9 pool_proven_evidence value for a candidate key from the retained "
            "<release_id>/model-admission-pool-proven.json and the artifact feed source"
        ),
    )
    pool_proven_parser.add_argument("--release-id", required=True)
    pool_proven_parser.add_argument("--model-key", required=True)
    pool_proven_parser.add_argument("--artifact-hash")
    pool_proven_parser.add_argument("--intake-audit-dir", type=pathlib.Path, help="see generate --intake-audit-dir")
    continuity_parser = sub.add_parser(
        "continuity-check",
        help=(
            "freshness-renewal guard: fail unless the staged release differs from the live "
            "release only in release-derived fields (dates, release id, candidate digest); "
            "the artifact feed must match by presence and content"
        ),
    )
    continuity_parser.add_argument("--incoming", type=pathlib.Path, required=True)
    continuity_parser.add_argument("--live", type=pathlib.Path, required=True)
    pricing_only_parser = sub.add_parser(
        "pricing-only-check",
        help=(
            "catalog-content guard: fail unless the staged release differs from the live release "
            "only in the credit rates of existing rate-card rows (no canary needed)"
        ),
    )
    pricing_only_parser.add_argument("--incoming", type=pathlib.Path, required=True)
    pricing_only_parser.add_argument("--live", type=pathlib.Path, required=True)
    compare_parser = sub.add_parser(
        "compare-live",
        help=(
            "runtime-deploy catalog guard (#1688 A2): print one JSON verdict comparing the staged "
            "release with the live one by CONTENT. Exit 0 = equivalent (skip activation) or "
            "descends (live equals a release in --ledger; activate); exit 3 = regression; "
            "exit 1 = malformed or unreadable input (fail closed)"
        ),
    )
    compare_parser.add_argument("--incoming", type=pathlib.Path, required=True)
    compare_parser.add_argument("--live", type=pathlib.Path, required=True)
    compare_parser.add_argument("--ledger", type=pathlib.Path, required=True, help="the incoming tag's release-ledger.json")
    compare_parser.add_argument(
        "--tier2-content-index",
        type=pathlib.Path,
        help="tier2-content-index output: proves a Tier-2 freshness re-sign of any ledger row from git history",
    )
    same_envelope_parser = sub.add_parser(
        "same-envelope",
        help=(
            "deploy guard: exit 0 when --existing holds the --staged release envelope byte for byte, "
            "allowing release.json.sig on one side only when it verifies over the identical release.json"
        ),
    )
    same_envelope_parser.add_argument("--staged", type=pathlib.Path, required=True)
    same_envelope_parser.add_argument("--existing", type=pathlib.Path, required=True)
    t2_index_parser = sub.add_parser(
        "tier2-content-index",
        help=(
            "print {ledger row Tier-2 sha256: stripped-content sha256} from the git history of "
            f"{TIER2_CATALOG_REPO_PATH} (rows found in no commit are omitted)"
        ),
    )
    t2_index_parser.add_argument("--repo", type=pathlib.Path, required=True)
    t2_index_parser.add_argument("--ledger", type=pathlib.Path, required=True)
    t2_index_parser.add_argument("--rev", default="HEAD", help="history to walk (default HEAD)")
    coordinator_parser = sub.add_parser(
        "emit-coordinator-rate-card",
        help="print the rewards.rate_card: block the published rate card requires",
    )
    coordinator_parser.add_argument("--output", type=pathlib.Path)
    coordinator_parser.add_argument(
        "--from-source",
        action="store_true",
        help=(
            "project rate classes from autotune-artifacts-source.json instead of the published "
            "feed; needed post-activation while a class change is being authored, since the next "
            "cut requires the coordinator rows before it can publish the feed"
        ),
    )
    directory_parser = sub.add_parser(
        "verify-directory",
        help=(
            "verify a staged release directory's feeds, manifest bindings, and signatures. "
            "It has no release ledger and no previous release, so the SPEC-023 §3.7.8 "
            "intake-decision TRANSITION rule is NOT checked here: a hand-assembled release is "
            "checked for transitions only by `verify --previous-release-dir` in the repository "
            "that holds the ledger"
        ),
    )
    directory_parser.add_argument("--directory", required=True, type=pathlib.Path)
    directory_parser.add_argument("--tier2-public-key-file", type=pathlib.Path)
    directory_parser.add_argument("--tier2-coordinator-config", type=pathlib.Path)
    directory_parser.add_argument(
        "--tier2-coordinator-overlay",
        type=pathlib.Path,
        help="coordinator overlay merged over --tier2-coordinator-config; its tier2.catalog_public_key wins when set",
    )
    directory_parser.add_argument(
        "--allow-expired-tier2",
        action="store_true",
        help=(
            "accept a Tier-2 catalog past expires_at (its signature and every other check still apply). "
            "Only for judging an ALREADY-LIVE release, never an incoming one"
        ),
    )
    check_parser = sub.add_parser("check-tier2-binding")
    check_parser.add_argument(
        "--candidate",
        type=pathlib.Path,
        default=CATALOG_DIR / "autotune-candidates.json",
        help="autotune-candidates.json path",
    )
    check_parser.add_argument("--tier2", required=True, type=pathlib.Path, help="signed or unsigned tier2-catalog.json")
    check_parser.add_argument(
        "--require-serving",
        action="store_true",
        help=(
            "deny-by-default serving closure (#1688 C3): every recommendable candidate row with a "
            "rate-card row must have a Tier-2 entry with the same model_id and sha256, unless "
            "listed in --exclusions"
        ),
    )
    check_parser.add_argument(
        "--rate-card",
        type=pathlib.Path,
        help=f"rate-card.json path for --require-serving (default {CATALOG_DIR / RATE_CARD_FEED_NAME})",
    )
    check_parser.add_argument(
        "--exclusions",
        type=pathlib.Path,
        help=f"not-buyer-serving.json for --require-serving (e.g. {NOT_BUYER_SERVING_PATH}); default: none",
    )
    serving_parser = sub.add_parser(
        "buyer-serving-set",
        help=(
            "print JSON {models:[{model_id,sha256}]}: every recommendable, rate-carded, non-excluded "
            "candidate row pinned by Tier-2 to the same model_id+sha256 (what buyers can be routed to). "
            "With --diff-live DIR print {added,removed,changed} of --release vs the live release"
        ),
    )
    serving_parser.add_argument("--release", required=True, type=pathlib.Path)
    serving_parser.add_argument("--exclusions", type=pathlib.Path, help="not-buyer-serving.json for --release (default: none)")
    serving_parser.add_argument("--diff-live", type=pathlib.Path, help="live release directory to diff against")
    serving_parser.add_argument(
        "--live-exclusions",
        type=pathlib.Path,
        help="not-buyer-serving.json in force for the live release; required with --diff-live when --exclusions is given",
    )
    gate_parser = sub.add_parser(
        "content-gate",
        help=(
            "catalog-content lane gate (#1688 C2): print one JSON verdict on whether --release may go "
            "live without a runtime release. Exit 0 = eligible; exit 3 = not eligible (see lane); "
            "exit 1 = malformed input"
        ),
    )
    gate_parser.add_argument("--release", required=True, type=pathlib.Path, help="assembled release directory")
    gate_parser.add_argument("--live", required=True, type=pathlib.Path, help="live release directory")
    gate_parser.add_argument(
        "--ledger",
        type=pathlib.Path,
        help="release-ledger.json (default: RELEASE/release-ledger.json, else the repository ledger)",
    )
    gate_parser.add_argument("--commit", help="full sha the release was cut from; must be an ancestor of origin/main")
    gate_parser.add_argument("--now", help="RFC3339 evaluation time (default: now, UTC)")
    gate_parser.add_argument(
        "--tier2-content-index",
        type=pathlib.Path,
        help="tier2-content-index output for the predecessor check (as compare-live)",
    )
    gate_parser.add_argument(
        "--acknowledged-moves",
        type=pathlib.Path,
        help="acknowledged-pricing-moves.json (default: the repository file; with --commit, the committed one)",
    )
    gate_parser.add_argument("--pricing-diff", type=pathlib.Path, help="pricing-effective-diff output to bind (#1693)")
    gate_parser.add_argument("--pricing-diff-sha256", help="sha256 of --pricing-diff the operator acknowledged")
    gate_parser.add_argument(
        "--tier2-coordinator-config",
        type=pathlib.Path,
        help=(
            "coordinator.yaml whose tier2.catalog_public_key authenticates --release's tier2-catalog.json "
            "(default: the repository phase4-coordinator/dist/coordinator.yaml)"
        ),
    )
    splice_parser = sub.add_parser(
        "splice-coordinator-rate-card",
        help=(
            "#1693 L1: write --output = --live-config with its rewards.rate_card block replaced by "
            "--block, byte-identical elsewhere. Exit 0 = written; exit 1 = refused/malformed (nothing written)"
        ),
    )
    splice_parser.add_argument("--live-config", required=True, type=pathlib.Path)
    splice_parser.add_argument("--block", required=True, type=pathlib.Path)
    splice_parser.add_argument("--output", required=True, type=pathlib.Path, help="created exclusively (must not exist), mode 0600")
    extract_parser = sub.add_parser(
        "extract-coordinator-rate-card-block",
        help="#1693: print the sha256 of a coordinator yaml's rewards.rate_card block (L1 boundary); exit 1 = refused",
    )
    extract_parser.add_argument("--config", required=True, type=pathlib.Path)
    extract_parser.add_argument("--output", type=pathlib.Path, help="also write the block bytes (created exclusively, mode 0600)")
    diff_parser = sub.add_parser(
        "pricing-effective-diff",
        help=(
            "#1693: effective-price diff per served model; writes canonical JSON to --output. "
            "Exit 0 = no unacknowledged move; exit 3 = unacknowledged move; exit 1 = malformed input"
        ),
    )
    diff_parser.add_argument("--live-config", type=pathlib.Path, help="live coordinator yaml (MoneyTable-A)")
    diff_parser.add_argument("--live-rate-card", type=pathlib.Path, help="live rate-card.json instead of --live-config")
    diff_parser.add_argument("--candidate-rate-card", required=True, type=pathlib.Path)
    diff_parser.add_argument(
        "--release", action="append", default=[], type=pathlib.Path,
        help="release dir whose catalog keys and model_ids are served (candidate, current, retained window); repeatable",
    )
    diff_parser.add_argument("--pinned-names", required=True, type=pathlib.Path, help="JSON array of model names pinned at preflight")
    diff_parser.add_argument(
        "--new-names", type=pathlib.Path,
        help="JSON array of names seen since pinning; checked for unacknowledged moves, kept out of the digest",
    )
    diff_parser.add_argument("--acknowledged-moves", required=True, type=pathlib.Path)
    diff_parser.add_argument("--output", required=True, type=pathlib.Path, help="created exclusively (must not exist), mode 0600")
    derive_parser = sub.add_parser("derive-tier2")
    derive_parser.add_argument(
        "--candidate",
        type=pathlib.Path,
        default=CATALOG_DIR / "autotune-candidates.json",
        help="autotune-candidates.json path",
    )
    derive_parser.add_argument("--output", required=True, type=pathlib.Path)
    derive_parser.add_argument("--catalog-id", required=True)
    derive_parser.add_argument("--issued-at", required=True)
    derive_parser.add_argument("--expires-at", required=True)
    stage_parser = sub.add_parser("stage-tier2-republish")
    stage_parser.add_argument(
        "--candidate",
        type=pathlib.Path,
        default=CATALOG_DIR / "autotune-candidates.json",
        help="autotune-candidates.json path",
    )
    stage_parser.add_argument(
        "--binding",
        type=pathlib.Path,
        default=TIER2_BINDING_PATH,
        help="tier2-identity-binding.json path (must match --candidate)",
    )
    stage_parser.add_argument(
        "--template",
        required=True,
        type=pathlib.Path,
        help="operator-reviewed Tier-2 catalog (signed or unsigned) to project autotune hashes into",
    )
    stage_parser.add_argument("--output", required=True, type=pathlib.Path)
    args = parser.parse_args()
    try:
        if args.command == "bootstrap":
            bootstrap(args.release_id, args.generated_at, args.policy_version)
        elif args.command == "restamp":
            restamp(args.release_id, args.generated_at)
        elif args.command == "native-mtp-variants":
            cmd_native_mtp_variants()
        elif args.command == "bind-native-mtp-self-check-record":
            challenge_id = bind_native_mtp_self_check_record(args.model_key, args.source)
            print(f"catalog-release: bound the self-check record of {challenge_id} to {args.model_key}")
            cmd_native_mtp_variants()
        elif args.command == "generate":
            market_args = (args.market_rate_proposal, args.market_demand_proposal, args.market_snapshot, args.market_policy)
            if any(value is None for value in market_args):
                if any(value is not None for value in market_args):
                    fail("generate: market ingest requires all four --market-* paths")
                market_args = None
            generate(args.signer_key_id, args.previous_release_dir, args.activate_artifact_feed, args.intake_audit_dir, market_args, market_pegged=args.market_pegged)
        elif args.command == "verify":
            verify(args.previous_release_dir, args.intake_audit_dir, args.market_peg_dir)
        elif args.command == "status":
            cmd_status()
        elif args.command == "intake-pool-proven-value":
            cmd_intake_pool_proven_value(args.release_id, args.model_key, args.intake_audit_dir, args.artifact_hash)
        elif args.command == "continuity-check":
            cmd_continuity_check(args.incoming, args.live)
        elif args.command == "pricing-only-check":
            cmd_pricing_only_check(args.incoming, args.live)
        elif args.command == "compare-live":
            return cmd_compare_live(args.incoming, args.live, args.ledger, args.tier2_content_index)
        elif args.command == "same-envelope":
            cmd_same_envelope(args.staged, args.existing)
        elif args.command == "tier2-content-index":
            cmd_tier2_content_index(args.repo, args.rev, args.ledger)
        elif args.command == "emit-coordinator-rate-card":
            cmd_emit_coordinator_rate_card(args.output, from_source=args.from_source)
        elif args.command == "verify-directory":
            verify_directory(
                args.directory,
                args.tier2_public_key_file,
                args.tier2_coordinator_config,
                args.tier2_coordinator_overlay,
                args.allow_expired_tier2,
            )
        elif args.command == "check-tier2-binding":
            cmd_check_tier2_binding(args.candidate, args.tier2, args.require_serving, args.rate_card, args.exclusions)
        elif args.command == "buyer-serving-set":
            cmd_buyer_serving_set(args.release, args.exclusions, args.diff_live, args.live_exclusions)
        elif args.command == "content-gate":
            return cmd_content_gate(
                args.release, args.live, args.ledger, args.commit, args.now, args.tier2_content_index,
                args.acknowledged_moves, args.pricing_diff, args.pricing_diff_sha256, args.tier2_coordinator_config,
            )
        elif args.command == "splice-coordinator-rate-card":
            cmd_splice_coordinator_rate_card(args.live_config, args.block, args.output)
        elif args.command == "extract-coordinator-rate-card-block":
            cmd_extract_coordinator_rate_card_block(args.config, args.output)
        elif args.command == "pricing-effective-diff":
            return cmd_pricing_effective_diff(
                args.live_config, args.live_rate_card, args.candidate_rate_card, args.release,
                args.pinned_names, args.new_names, args.acknowledged_moves, args.output,
            )
        elif args.command == "derive-tier2":
            cmd_derive_tier2(
                args.candidate,
                args.output,
                catalog_id=args.catalog_id,
                issued_at=args.issued_at,
                expires_at=args.expires_at,
            )
        elif args.command == "stage-tier2-republish":
            cmd_stage_tier2_republish(args.candidate, args.binding, args.template, args.output)
        else:
            fail(f"unknown command {args.command!r}")
    except (CatalogError, OSError, subprocess.SubprocessError) as exc:
        print(f"catalog-release: ERROR: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
