"""Unit tests for scripts/ops/lib/pearl-cli-config.py plan() (SPEC-002-R004)."""
import argparse
import datetime
import importlib.util
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "ops" / "lib" / "pearl-cli-config.py"
spec = importlib.util.spec_from_file_location("pearl_cli_config_under_test", SCRIPT)
pcc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pcc)

SHA = "ab" * 20
TARGET = "test/repo:v1.8.232@%s" % SHA
NEW = "test/repo:v1.8.240@%s" % SHA
CONFIG = """coordinator:
  compatibility_set:
    target_id: %s
    accepted_ids:
    - %s
    revoked_ids:
    - test/repo:v1.8.235@%s
  require_gateway_context: true
coordinator_advertised_version:
  latest_binary_version: "1.8.232"
""" % (TARGET, TARGET, SHA)
NOW = datetime.datetime(2026, 10, 10, tzinfo=datetime.timezone.utc)


def args(**kw):
    base = dict(recommend=None, privacy_setup=None, revoke=None)
    base.update(kw)
    return argparse.Namespace(**base)


class RecommendTest(unittest.TestCase):
    def test_recommend_moves_only_target_and_latest(self):
        new, summary = pcc.plan(CONFIG, args(recommend=("1.8.240", NEW)), NOW)
        self.assertEqual(summary, {"target_id": NEW, "latest_binary_version": "1.8.240"})
        self.assertIn("target_id: %s" % NEW, new)
        self.assertIn("    - %s\n" % TARGET, new)  # deprecated accepted_ids untouched

    def test_recommend_refuses_foreign_revoked_and_malformed_targets(self):
        for target, why in (("other/repo:v1.8.240@%s" % SHA, "repository"),
                            ("test/repo:v1.8.235@%s" % SHA, "revoked_ids"),
                            ("test/repo:v1.8.0240@%s" % SHA, "malformed"),
                            ("test/repo:v9223372036854775808.0.0@%s" % SHA, "malformed"),
                            (NEW + "\n", "malformed")):
            with self.assertRaisesRegex(pcc.Refused, why):
                pcc.plan(CONFIG, args(recommend=("1.8.240", target)), NOW)



class RevokeTest(unittest.TestCase):
    OLD1 = "test/repo:v1.8.100@%s" % SHA
    OLD2 = "test/repo:v1.8.101@%s" % SHA

    def test_revoke_appends_exact_ids_once(self):
        new, summary = pcc.plan(CONFIG, args(revoke=[self.OLD1, self.OLD2, self.OLD1, "test/repo:v1.8.235@%s" % SHA]), NOW)
        self.assertEqual(summary["revoked_added"], [self.OLD1, self.OLD2])
        self.assertIn("    - test/repo:v1.8.235@%s\n    - %s\n    - %s\n" % (SHA, self.OLD1, self.OLD2), new)

    def test_revoke_creates_the_list_after_target(self):
        bare = CONFIG.replace("    revoked_ids:\n    - test/repo:v1.8.235@%s\n" % SHA, "")
        new, _ = pcc.plan(bare, args(revoke=[self.OLD1]), NOW)
        self.assertIn("    target_id: %s\n    revoked_ids:\n    - %s\n" % (TARGET, self.OLD1), new)

    def test_revoke_refuses_target_and_foreign_ids(self):
        for item in (TARGET, "other/repo:v1.8.100@%s" % SHA, "test/repo:v1.8.0100@%s" % SHA):
            with self.assertRaises(pcc.Refused):
                pcc.plan(CONFIG, args(revoke=[item]), NOW)

    def test_rollback_recommends_older_and_revokes_the_current_target(self):
        # SPEC-020-R007: one edit moves the target back and revokes the release
        # it moves off; the new target itself stays unrevocable.
        bad = "test/repo:v1.8.233@%s" % ("cd" * 20)
        config = CONFIG.replace(TARGET, bad, 1).replace('"1.8.232"', '"1.8.233"')
        new, summary = pcc.plan(config, args(recommend=("1.8.232", TARGET), revoke=[bad]), NOW)
        self.assertEqual(summary, {"target_id": TARGET, "latest_binary_version": "1.8.232", "revoked_added": [bad]})
        self.assertIn("    target_id: %s\n" % TARGET, new)
        self.assertIn("    - %s\n" % bad, new)
        with self.assertRaisesRegex(pcc.Refused, "refusing to revoke the target"):
            pcc.plan(config, args(recommend=("1.8.232", TARGET), revoke=[bad, TARGET]), NOW)
        with self.assertRaisesRegex(pcc.Refused, "refusing to revoke the target"):
            pcc.plan(config, args(revoke=[bad]), NOW)

    def test_checked_in_seed_is_consistent(self):
        script = pathlib.Path(__file__).resolve().parents[1] / "legacy-compatibility-revocations.py"
        out = subprocess.run([sys.executable, str(script), "check"], capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)


VQ = {
    "provider_id": "prov-test-0001", "binary_version": "1.8.250", "hardware_chip": "Apple M2 Ultra",
    "ram_gb": 192, "max_context_tokens": 8192, "max_concurrency": 1,
    "model_id": "mlx-community/Qwen2-VL-2B-Instruct-4bit", "model_hash": "a" * 64,
    "model_hash_algorithm": "macprovider.snapshot-manifest.v1", "weights_manifest_sha256": "b" * 64,
    "processor_digest": "c" * 64, "runtime": "mlx_cache", "runtime_revision": "d" * 40,
    "media_profile": "qwen2vl-inline-v1", "qualification_digest": "e" * 64,
}


def vq(**kw):
    entry = dict(VQ)
    entry.update(kw)
    return entry


def vq_plan(text, entry=None):
    import yaml
    return pcc.vq_overlay_plan(text, yaml.safe_load(text) or {}, entry or dict(VQ))


class VisionQualificationRecordTest(unittest.TestCase):
    def test_valid_record_round_trips_canonically(self):
        self.assertEqual(pcc.vq_parse(pcc.vq_canonical(VQ)), VQ)
        self.assertEqual(pcc.vq_digest(VQ), pcc.vq_digest(dict(reversed(list(VQ.items())))))

    def test_yaml_record_is_accepted(self):
        text = "".join("%s: %s\n" % (k, v if isinstance(v, int) else '"%s"' % v) for k, v in VQ.items())
        self.assertEqual(pcc.vq_parse(text.encode()), VQ)

    def test_missing_and_unknown_fields_refused_without_values(self):
        entry = dict(VQ)
        del entry["processor_digest"]
        with self.assertRaisesRegex(pcc.Refused, "missing: processor_digest") as ctx:
            pcc.vq_validate(entry)
        self.assertNotIn("prov-test-0001", str(ctx.exception))
        with self.assertRaisesRegex(pcc.Refused, "unknown: 1"):
            pcc.vq_validate(vq(extra="x"))

    def test_bad_digests_types_and_tuple_refused(self):
        for entry, why in ((vq(qualification_digest="E" * 64), "qualification_digest must be a lowercase sha256"),
                           (vq(model_hash="a" * 63), "model_hash must be a lowercase sha256"),
                           (vq(processor_digest="sha256:" + "c" * 64), "processor_digest must be"),
                           (vq(ram_gb=0), "ram_gb must be a positive integer"),
                           (vq(max_concurrency=True), "max_concurrency must be a positive integer"),
                           (vq(max_context_tokens="8192"), "max_context_tokens must be a positive integer"),
                           (vq(provider_id=" "), "provider_id must be a non-blank"),
                           (vq(hardware_chip="M2\nx"), "hardware_chip must be a non-blank"),
                           (vq(model_id="mlx-community/Qwen2-VL-7B-Instruct-4bit"), "model_id must be"),
                           (vq(runtime="mlx"), "runtime must be mlx_cache"),
                           (vq(media_profile="other"), "media_profile must be"),
                           (vq(model_hash_algorithm="sha256"), "model_hash_algorithm must be")):
            with self.assertRaisesRegex(pcc.Refused, why):
                pcc.vq_validate(entry)

    def test_duplicate_keys_refused(self):
        raw = pcc.vq_canonical(VQ)[:-1] + b',"ram_gb":1}'
        with self.assertRaisesRegex(pcc.Refused, "duplicate"):
            pcc.vq_parse(raw)
        with self.assertRaisesRegex(pcc.Refused, "duplicate"):
            pcc.vq_parse(b"ram_gb: 1\nram_gb: 2\n")


class VisionQualificationOverlayTest(unittest.TestCase):
    def test_appends_routing_to_an_overlay_without_one(self):
        import yaml
        new = vq_plan("relay_blind:\n  enabled: true\n")
        self.assertEqual(yaml.safe_load(new), {"relay_blind": {"enabled": True},
                                               "routing": {"vision_qualifications": [VQ]}})
        self.assertTrue(new.startswith("relay_blind:\n  enabled: true\nrouting:\n"))
        self.assertEqual(yaml.safe_load(vq_plan("")), {"routing": {"vision_qualifications": [VQ]}})

    def test_inserts_into_an_existing_routing_mapping(self):
        import yaml
        text = "routing:  # operator\n    # keep\n    sticky_enabled: true\n    max_retries: 3\nother:\n  x: 1\n"
        new = vq_plan(text)
        self.assertEqual(yaml.safe_load(new), {"routing": {"sticky_enabled": True, "max_retries": 3,
                                                           "vision_qualifications": [VQ]}, "other": {"x": 1}})
        self.assertIn("    sticky_enabled: true\n    max_retries: 3\nother:\n  x: 1\n", new)

    def test_identical_entry_is_idempotent(self):
        once = vq_plan("routing:\n  sticky_enabled: true\n")
        self.assertEqual(vq_plan(once), once)

    def test_different_existing_list_refused(self):
        for text in (vq_plan("", vq(provider_id="other")),
                     "routing:\n  vision_qualifications: []\n",
                     vq_plan("") + "    extra: 1\n"):
            with self.assertRaisesRegex(pcc.Refused, "different routing.vision_qualifications"):
                vq_plan(text)

    def test_empty_list_is_valid(self):
        self.assertTrue(pcc.ro_entries_valid([]))
        self.assertFalse(pcc.ro_entries_valid(["github:x"]))
        self.assertFalse(pcc.ro_entries_valid("github:1"))
        self.assertEqual(pcc.ro_entries({"compute_integrity": {"scoring": {"reference_operators": None}}}), [])
        self.assertIsNone(pcc.ro_entries({"compute_integrity": {"scoring": {}}}))

    def prune(self, text):
        import yaml

        new = pcc.ro_prune_plan(text, yaml.safe_load(text) or {})
        return new, (yaml.safe_load(new) or {})

    def test_prune_shapes(self):
        cases = [
            ("relay_blind:\n  enabled: true\n", {"relay_blind": {"enabled": True}}),
            ("compute_integrity:\n  scoring:\n    reference_operators: [github:7]\n    corpus_path: /c.json\n",
             {"compute_integrity": {"scoring": {"corpus_path": "/c.json"}}}),
            ("compute_integrity:\n  sample_rate: 0.5\n  scoring:\n    reference_operators:\n    - github:7\n",
             {"compute_integrity": {"sample_rate": 0.5}}),
            ("a: 1\ncompute_integrity:  # ci\n  scoring:\n    reference_operators: []\nb: 2\n", {"a": 1, "b": 2}),
            ("compute_integrity:\n  scoring:\n    reference_operators:\n", {}),
        ]
        for text, want in cases:
            _, got = self.prune(text)
            self.assertEqual(got, want, text)

    def test_prune_unchanged_when_absent(self):
        text = "compute_integrity:\n  scoring:\n    corpus_path: /c.json\n"
        self.assertEqual(self.prune(text)[0], text)

    def test_unsafe_overlay_shapes_refused(self):
        for text, why in (("routing: {sticky_enabled: true}\n", "anchor"),
                          ("routing: 3\n", "not a block mapping"),
                          ("{relay_blind: {enabled: true}}\n", "flow mapping"),
                          ("- a\n", "not a YAML mapping")):
            with self.assertRaisesRegex(pcc.Refused, why):
                vq_plan(text) if not text.startswith("- ") else pcc.vq_overlay_plan(text, {}, dict(VQ))


class VisionQualificationFileTest(unittest.TestCase):
    """The record and the staged copy are checked on the descriptor read."""

    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.addCleanup(subprocess.run, ["rm", "-rf", self.dir])

    def write(self, name, data=None, mode=0o600, directory=None):
        path = os.path.join(directory or self.dir, name)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
        os.write(fd, pcc.vq_canonical(VQ) if data is None else data)
        os.close(fd)
        os.chmod(path, mode)
        return path

    def test_private_record_is_read_and_validated(self):
        out = os.path.join(self.dir, "canonical.json")
        facts = pcc.validate_vq_file(self.write("r.json"), out)
        self.assertEqual(facts, {"fields": 15, "entry_sha256": pcc.vq_digest(VQ)})
        with open(out, "rb") as f:
            self.assertEqual(f.read(), pcc.vq_canonical(VQ))

    def test_unsafe_files_refused(self):
        target = self.write("target.json")
        link = os.path.join(self.dir, "link.json")
        os.symlink(target, link)
        hard = os.path.join(self.dir, "hard.json")
        os.link(target, hard)
        shared = os.path.join(self.dir, "shared")
        os.mkdir(shared)
        os.chmod(shared, 0o775)
        # A directory inside the private test dir: its parent passes the
        # parent-directory check on every platform (Linux /tmp is 1777).
        adir = os.path.join(self.dir, "adir")
        os.mkdir(adir, 0o700)
        for path, why in ((link, "is a symlink"),
                          (hard, "regular file with one link"),
                          (self.write("open.json", mode=0o644), "must be mode 0600"),
                          (self.write("group.json", mode=0o640), "must be mode 0600"),
                          (self.write("big.json", b"x" * (pcc.VQ_MAX_BYTES + 1)), "larger than"),
                          (self.write("r.json", directory=shared), "not writable by group or others"),
                          (adir, "regular file")):
            with self.subTest(why=why), self.assertRaisesRegex(pcc.Refused, why):
                pcc.read_private_record(path, pcc.VQ_MAX_BYTES, "qualification record")

    def test_staged_record_must_match_and_be_private(self):
        staged = self.write("staged", pcc.vq_canonical(VQ))
        a = argparse.Namespace(vq_staged=staged, vq_sha256=pcc.vq_digest(VQ))
        self.assertEqual(pcc.read_vq_staged(a), VQ)
        os.chmod(staged, 0o644)
        with self.assertRaisesRegex(pcc.Refused, "must be mode 0600"):
            pcc.read_vq_staged(a)
        os.chmod(staged, 0o600)
        with self.assertRaisesRegex(pcc.Refused, "differs from the validated"):
            pcc.read_vq_staged(argparse.Namespace(vq_staged=staged, vq_sha256="0" * 64))
        link = os.path.join(self.dir, "staged-link")
        os.symlink(staged, link)
        with self.assertRaisesRegex(pcc.Refused, "is a symlink"):
            pcc.read_vq_staged(argparse.Namespace(vq_staged=link, vq_sha256=pcc.vq_digest(VQ)))


class VisionQualificationOverlayStateTest(unittest.TestCase):
    def test_valid_absent_and_invalid_live_entries(self):
        self.assertEqual(pcc.vq_overlay_state(None), {"overlay_entries_sha256": None, "overlay_entries_valid": None,
                                                      "overlay_invalid_reason": None})
        self.assertEqual(pcc.vq_overlay_state([dict(VQ)]),
                         {"overlay_entries_sha256": [pcc.vq_digest(VQ)], "overlay_entries_valid": True,
                          "overlay_invalid_reason": None})
        # The coordinator accepts a non-hex model_hash; the ops rules do not.
        state = pcc.vq_overlay_state([dict(VQ), vq(model_hash="z" * 64, provider_id="VQ-SECRET")])
        self.assertEqual(state["overlay_entries_sha256"], [pcc.vq_digest(VQ), "invalid"])
        self.assertIs(state["overlay_entries_valid"], False)
        self.assertIn("model_hash must be a lowercase sha256", state["overlay_invalid_reason"])
        self.assertNotIn("VQ-SECRET", json.dumps(state))
        self.assertEqual(pcc.vq_overlay_state(["x"])["overlay_entries_sha256"], ["invalid"])


class VisionQualificationParityTest(unittest.TestCase):
    """scripts/ops/testdata/vision-qualification-corpus.json is shared with
    phase4-coordinator/internal/config/vision_qualification_parity_test.go."""

    def test_ops_validator_matches_corpus_and_is_never_looser(self):
        corpus = json.loads((SCRIPT.parents[1] / "testdata" / "vision-qualification-corpus.json").read_text())
        names = [c["name"] for c in corpus["cases"]]
        self.assertEqual(len(names), len(set(names)))
        self.assertIn("non_hex_model_hash", names)
        for case in corpus["cases"]:
            with self.subTest(case=case["name"]):
                if case["ops_valid"]:
                    self.assertTrue(case["go_valid"], "the ops validator must never accept what the coordinator rejects")
                try:
                    pcc.vq_validate(case["record"])
                    ok = True
                except pcc.Refused:
                    ok = False
                self.assertEqual(ok, case["ops_valid"])


class VisionQualificationApplyRollbackTest(unittest.TestCase):
    """Any failure once the edited overlay may be on disk restores the
    original bytes, proves them, and proves a recovery restart; a rollback
    that cannot be proven is refused as unproven state."""

    ORIGINAL = b"relay_blind:\n  enabled: true\n"

    def setUp(self):
        import contextlib
        import yaml
        from unittest import mock
        self.mock = mock
        self.dir = tempfile.mkdtemp()
        self.addCleanup(subprocess.run, ["rm", "-rf", self.dir])
        self.overlay = os.path.join(self.dir, "overlay.yaml")
        with open(self.overlay, "wb") as f:
            f.write(self.ORIGINAL)
        staged = os.path.join(self.dir, "vq.staged")
        with open(staged, "wb") as f:
            f.write(pcc.vq_canonical(VQ))
        self.args = argparse.Namespace(
            vq_staged=staged, vq_sha256=pcc.vq_digest(VQ), overlay=self.overlay,
            config=os.path.join(self.dir, "config.yaml"), backup_root=os.path.join(self.dir, "backups"),
            unit="coordinator.service", healthz="http://127.0.0.1:1/healthz")
        self.new = vq_plan(self.ORIGINAL.decode()).encode()
        self.real_install = pcc.install
        self.installs = 0
        self.recovery = mock.Mock(return_value=subprocess.CompletedProcess([], 0))
        for name, value in (("guard", lambda a: contextlib.nullcontext()),
                            ("read_vq_staged", lambda a: dict(VQ)),
                            ("running", lambda a: (1, "/bin/coordinator", {}, os.getuid(), os.getgid())),
                            ("load_effective", lambda a: ({}, yaml.safe_load(self.ORIGINAL))),
                            ("as_service", lambda *a: subprocess.CompletedProcess([], 0)),
                            ("healthz", lambda url: {}),
                            ("applied", lambda a: True)):
            patcher = mock.patch.object(pcc, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        patcher = mock.patch.object(pcc.subprocess, "run", self.recovery)
        patcher.start()
        self.addCleanup(patcher.stop)

    def install(self, fail_on):
        """install(): the real os.replace, then the FAIL_ON-th call raises
        (after the replace when it is the edit, before it otherwise)."""
        def fake(tmp, path):
            self.installs += 1
            if self.installs == fail_on == 1:
                os.replace(tmp, path)
                raise OSError("directory fsync failed")
            if self.installs == fail_on:
                raise OSError("rollback write failed")
            self.real_install(tmp, path)
        patcher = self.mock.patch.object(pcc, "install", fake)
        patcher.start()
        self.addCleanup(patcher.stop)

    def overlay_bytes(self):
        with open(self.overlay, "rb") as f:
            return f.read()

    def leftovers(self):
        return sorted(n for n in os.listdir(self.dir) if n.startswith(".cli-release-"))

    def test_fsync_failure_after_replace_restores_and_recovers(self):
        self.install(fail_on=1)
        restart = self.mock.Mock()
        with self.mock.patch.object(pcc, "restart", restart):
            with self.assertRaisesRegex(pcc.Refused, "original overlay is restored \\(bytes verified\\) and a "
                                                     "recovery restart brought the coordinator back"):
                pcc.apply_vision_qualification(self.args)
        restart.assert_not_called()
        self.assertEqual(self.overlay_bytes(), self.ORIGINAL)
        self.assertEqual(self.recovery.call_args[0][0], ["systemctl", "restart", "coordinator.service"])
        self.assertEqual(self.leftovers(), [])
        self.assertFalse(os.path.lexists(self.args.vq_staged))

    def test_concurrent_overlay_change_is_preserved_not_overwritten(self):
        foreign = b"relay_blind:\n  enabled: false\n"
        def restart(args, pid):
            with open(self.overlay, "wb") as f:
                f.write(foreign)
            raise pcc.Refused("restart boom")
        with self.mock.patch.object(pcc, "restart", restart):
            with self.assertRaisesRegex(pcc.Refused, "overlay changed under the task") as cm:
                pcc.apply_vision_qualification(self.args)
        self.assertIn("UNPROVEN", str(cm.exception))
        self.assertEqual(self.overlay_bytes(), foreign)
        self.recovery.assert_not_called()

    def test_restart_and_rollback_write_failure_is_unproven(self):
        self.install(fail_on=2)
        with self.mock.patch.object(pcc, "restart", self.mock.Mock(side_effect=pcc.Refused("restart boom"))):
            with self.assertRaisesRegex(pcc.Refused, "restart boom.*restoring the original overlay failed "
                                                     "\\(OSError\\)") as cm:
                pcc.apply_vision_qualification(self.args)
        self.assertIn("UNPROVEN", str(cm.exception))
        self.assertIn(self.overlay, str(cm.exception))
        self.recovery.assert_not_called()
        self.assertEqual(self.overlay_bytes(), self.new)
        self.assertEqual(self.leftovers(), [])

    def test_recovery_restart_failure_is_unproven(self):
        self.install(fail_on=0)
        for setup in (lambda: setattr(self.recovery, "return_value", subprocess.CompletedProcess([], 1)),
                      lambda: setattr(self.recovery, "side_effect", FileNotFoundError("systemctl")),
                      self.failing_healthz):
            with self.subTest(setup=setup):
                with open(self.overlay, "wb") as f:
                    f.write(self.ORIGINAL)
                with open(self.args.vq_staged, "wb") as f:
                    f.write(pcc.vq_canonical(VQ))
                setup()
                with self.mock.patch.object(pcc, "restart", self.mock.Mock(side_effect=OSError("boom"))):
                    with self.assertRaisesRegex(pcc.Refused, "original overlay is restored on disk \\(bytes "
                                                             "verified\\) but the coordinator is not proven live"):
                        pcc.apply_vision_qualification(self.args)
                self.assertEqual(self.overlay_bytes(), self.ORIGINAL)

    def failing_healthz(self):
        self.recovery.side_effect = None
        self.recovery.return_value = subprocess.CompletedProcess([], 0)
        patcher = self.mock.patch.object(pcc, "healthz", side_effect=pcc.Refused("/healthz did not recover"))
        patcher.start()
        self.addCleanup(patcher.stop)


# --- stream-ceiling twin walls (SPEC-002 FR-P11a C2) ------------------------

REPO = pathlib.Path(__file__).resolve().parents[2]
SC_BASE = b"""# coordinator base
routing:
  preflight_timeout_s: 5
  # #760/#784 twin wall
  request_timeout_s: 900
  failover_enabled: true
provider_http:
  timeout_s: 900
"""
SC_OVERLAY = b"relay_blind:\n  enabled: true\n"
SC_GATEWAY = b"""timeouts:
  coordinator_request_seconds: 300
  coordinator_header_timeout_seconds: 960
  coordinator_admission_seconds: 120
  stream_ceiling_floor_seconds: 60
  stream_ceiling_max_seconds: 900
  non_stream_request_seconds: 960
  streaming_idle_ms: 10000
quotas:
  reservation_max_age_hours: 24
"""


def sc_docs(base=SC_BASE, overlay=SC_OVERLAY, gateway=SC_GATEWAY):
    import yaml
    return tuple(yaml.safe_load(b) or {} for b in (base, overlay, gateway))


class StreamCeilingPlanTest(unittest.TestCase):
    def test_pearl_posture_is_raised_and_passes_c2(self):
        import yaml
        coord, gw = pcc.sc_plan(*sc_docs())
        self.assertEqual(coord, {("routing", "request_timeout_s"): ("base", 900, 3600),
                                 ("provider_http", "timeout_s"): ("base", 900, 3600)})
        self.assertEqual(gw, {"stream_ceiling_max_seconds": (900, 3600), "non_stream_request_seconds": (960, 3660),
                              "coordinator_header_timeout_seconds": (960, 3660)})
        base, overlay, gateway = pcc.sc_render(SC_BASE, SC_OVERLAY, SC_GATEWAY, coord, gw)
        self.assertEqual(overlay, SC_OVERLAY)
        self.assertIn(b"  # #760/#784 twin wall\n  request_timeout_s: 3600\n", base)
        self.assertIn(b"  streaming_idle_ms: 10000\n", gateway)
        b, g = yaml.safe_load(base), yaml.safe_load(gateway)
        self.assertIsNone(pcc.sc_c2(b["routing"]["request_timeout_s"], b["provider_http"]["timeout_s"],
                                    pcc.sc_gateway_timeouts(g)))
        self.assertEqual(pcc.sc_plan(b, {}, g), ({}, {}))

    def test_today_posture_fails_c2_only_after_a_partial_raise(self):
        _, _, g = sc_docs()
        self.assertIsNone(pcc.sc_c2(900, 900, pcc.sc_gateway_timeouts(g)))
        self.assertIn("non_stream_request_seconds", pcc.sc_c2(3600, 3600, pcc.sc_gateway_timeouts(g)))

    def test_overlay_value_is_edited_where_it_is_set(self):
        overlay = b"routing:\n  request_timeout_s: 1200\n"
        coord, _ = pcc.sc_plan(*sc_docs(overlay=overlay))
        self.assertEqual(coord[("routing", "request_timeout_s")], ("overlay", 1200, 3600))
        base, new_overlay, _ = pcc.sc_render(SC_BASE, overlay, SC_GATEWAY, coord, {})
        self.assertEqual(new_overlay, b"routing:\n  request_timeout_s: 3600\n")
        self.assertIn(b"request_timeout_s: 900\n", base)

    def test_higher_live_walls_are_never_lowered(self):
        base = SC_BASE.replace(b"request_timeout_s: 900", b"request_timeout_s: 7200")
        gateway = SC_GATEWAY.replace(b"reservation_max_age_hours: 24", b"reservation_max_age_hours: 24")
        coord, gw = pcc.sc_plan(*sc_docs(base=base, gateway=gateway))
        self.assertNotIn(("routing", "request_timeout_s"), coord)
        self.assertEqual(gw["non_stream_request_seconds"], (960, 7201))
        self.assertEqual(gw["coordinator_header_timeout_seconds"], (960, 7201))

    def test_missing_keys_are_refused(self):
        with self.assertRaisesRegex(pcc.Refused, "provider_http.timeout_s is set in neither"):
            pcc.sc_plan(*sc_docs(base=b"routing:\n  request_timeout_s: 900\n"))
        with self.assertRaisesRegex(pcc.Refused, "non_stream_request_seconds is not set"):
            pcc.sc_plan(*sc_docs(gateway=SC_GATEWAY.replace(b"  non_stream_request_seconds: 960\n", b"")))
        with self.assertRaisesRegex(pcc.Refused, "non-negative integer"):
            pcc.sc_plan(*sc_docs(base=SC_BASE.replace(b"timeout_s: 900\n", b"timeout_s: true\n")))

    def test_short_reservation_window_fails_c2(self):
        _, _, g = sc_docs(gateway=SC_GATEWAY.replace(b"reservation_max_age_hours: 24", b"reservation_max_age_hours: 1"))
        self.assertIn("reservation_max_age_hours", pcc.sc_c2(3600, 3600, dict(pcc.sc_gateway_timeouts(g),
                      stream_ceiling_max_seconds=3600, non_stream_request_seconds=3660,
                      coordinator_header_timeout_seconds=3660)))

    def test_edit_that_touches_another_key_is_refused(self):
        text = "timeouts:\n  stream_ceiling_max_seconds: 900\n  nested:\n    stream_ceiling_max_seconds: 1\n"
        with self.assertRaisesRegex(pcc.Refused, "anchor|changed more"):
            pcc.sc_edit(text, "timeouts", {"stream_ceiling_max_seconds": 3600}, "gateway.yaml")

    def test_gateway_on_another_config_is_not_applied(self):
        from unittest import mock
        with tempfile.NamedTemporaryFile() as cfg:
            a = argparse.Namespace(gateway_config=cfg.name, gateway_unit="gateway.service")
            with mock.patch.object(pcc, "main_start", lambda unit: 2 ** 40):
                with mock.patch.object(pcc, "sc_running_gateway", mock.Mock(side_effect=pcc.Refused("other config"))):
                    self.assertFalse(pcc.sc_gateway_applied(a))
                with mock.patch.object(pcc, "sc_running_gateway", lambda a: "7"):
                    self.assertTrue(pcc.sc_gateway_applied(a))

    def test_targets_match_the_tracked_configs(self):
        import yaml
        coord = yaml.safe_load((REPO / "phase4-coordinator/dist/coordinator.yaml").read_text())
        self.assertEqual(coord["routing"]["request_timeout_s"], pcc.SC_STREAM_CEILING)
        self.assertEqual(coord["provider_http"]["timeout_s"], pcc.SC_STREAM_CEILING)
        gateway = yaml.safe_load((REPO / "phase5-gateway/gateway.yaml.example").read_text())["timeouts"]
        self.assertEqual(gateway["stream_ceiling_max_seconds"], pcc.SC_STREAM_CEILING)
        self.assertEqual(gateway["non_stream_request_seconds"], pcc.SC_NON_STREAM_WALL)
        self.assertEqual(gateway["coordinator_header_timeout_seconds"], pcc.SC_NON_STREAM_WALL)
        self.assertIn("StreamCeilingMaxSeconds:     3600,",
                      (REPO / "phase5-gateway/internal/config/config.go").read_text())
        limits = yaml.safe_load((REPO / "phase5-gateway/gateway.yaml.example").read_text())["limits"]
        self.assertEqual(limits["model_max_output_tokens"], pcc.SC_MODEL_MAX_OUTPUT_TOKENS)

    def test_output_limit_is_added_raised_and_never_lowered(self):
        import yaml
        glm = "zai-org/glm-5.3-flash"
        unc = "zai-org/glm-5.3-flash-uncensored"
        absent = "limits:\n  max_tokens_per_request: 32768\n  # keep\nkill_switch:\n  demo_only: false\n"
        for text in (absent, absent.replace("  # keep\n", "  model_max_output_tokens: {}\n"), "timeouts:\n  a: 1\n"):
            plan = pcc.sc_output_plan(yaml.safe_load(text))
            self.assertEqual(plan, {glm: (None, 65536), unc: (None, 65536)})
            new = pcc.sc_output_edit(text, plan)
            doc = yaml.safe_load(new)
            self.assertEqual(doc["limits"]["model_max_output_tokens"], {glm: 65536, unc: 65536})
            self.assertEqual(pcc.sc_output_plan(doc), {})
        self.assertIn("  # keep\n", pcc.sc_output_edit(absent, {glm: (None, 65536), unc: (None, 65536)}))
        lower = "limits:\n  model_max_output_tokens:\n    %s: 32768\n    other/x: 5\n" % glm
        plan = pcc.sc_output_plan(yaml.safe_load(lower))
        self.assertEqual(plan, {glm: (32768, 65536), unc: (None, 65536)})
        self.assertEqual(yaml.safe_load(pcc.sc_output_edit(lower, plan))["limits"]["model_max_output_tokens"],
                         {glm: 65536, unc: 65536, "other/x": 5})
        self.assertEqual(pcc.sc_output_plan(yaml.safe_load(lower.replace("32768", "131072"))), {unc: (None, 65536)})
        # The live map holds the first target only: the second is added beside it.
        live = "limits:\n  model_max_output_tokens:\n    %s: 65536\n  max_tokens_per_request: 32768\n" % glm
        plan = pcc.sc_output_plan(yaml.safe_load(live))
        self.assertEqual(plan, {unc: (None, 65536)})
        self.assertEqual(yaml.safe_load(pcc.sc_output_edit(live, plan))["limits"]["model_max_output_tokens"],
                         {glm: 65536, unc: 65536})
        # An alias key of the same model next to the target would fail gateway validation.
        with self.assertRaises(pcc.Refused):
            pcc.sc_output_plan(yaml.safe_load("limits:\n  model_max_output_tokens:\n    z-ai/glm-5.3-flash: 1\n    %s: 1\n" % glm))
        with self.assertRaisesRegex(pcc.Refused, "has entries but not"):
            pcc.sc_output_plan(yaml.safe_load("limits:\n  model_max_output_tokens:\n    z-ai/glm-5.3-flash: 1\n"))


class StreamCeilingApplyTest(unittest.TestCase):
    """The apply restarts the coordinator before the gateway, and any
    failure once edited bytes may be on disk restores all three files and
    restarts both services onto them."""

    def setUp(self):
        import contextlib
        from unittest import mock
        self.mock = mock
        self.dir = tempfile.mkdtemp()
        self.addCleanup(subprocess.run, ["rm", "-rf", self.dir])
        self.paths = {}
        for name, data in (("config", SC_BASE), ("overlay", SC_OVERLAY), ("gateway", SC_GATEWAY)):
            self.paths[name] = os.path.join(self.dir, name + ".yaml")
            with open(self.paths[name], "wb") as f:
                f.write(data)
        self.args = argparse.Namespace(
            config=self.paths["config"], overlay=self.paths["overlay"], gateway_config=self.paths["gateway"],
            backup_root=os.path.join(self.dir, "backups"), unit="coordinator.service",
            gateway_unit="gateway.service", healthz="http://127.0.0.1:1/healthz",
            gateway_healthz="http://127.0.0.1:2/healthz")
        self.events = []
        self.systemctl = mock.Mock(side_effect=self.fake_run)
        for name, value in (("guard", lambda a: contextlib.nullcontext()),
                            ("running", lambda a: (1, "/bin/coordinator", {}, os.getuid(), os.getgid())),
                            ("sc_running_gateway", lambda a: "7"),
                            ("as_service", lambda *a: subprocess.CompletedProcess([], 0)),
                            ("healthz", lambda url: {}),
                            ("applied", lambda a: True),
                            ("sc_gateway_applied", lambda a: True)):
            patcher = mock.patch.object(pcc, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        patcher = mock.patch.object(pcc.subprocess, "run", self.systemctl)
        patcher.start()
        self.addCleanup(patcher.stop)

    def fake_run(self, cmd, *a, **kw):
        self.events.append(" ".join(cmd))
        return subprocess.CompletedProcess(cmd, 0)

    def read(self, name):
        with open(self.paths[name], "rb") as f:
            return f.read()

    def test_success_raises_both_files_and_restarts_coordinator_first(self):
        restarts = []
        with self.mock.patch.object(pcc, "restart", lambda a, pid: restarts.append("coordinator")), \
                self.mock.patch.object(pcc, "sc_restart_gateway", lambda a, pid: restarts.append("gateway")):
            pcc.apply_stream_ceiling(self.args)
        self.assertEqual(restarts, ["coordinator", "gateway"])
        self.assertIn(b"request_timeout_s: 3600", self.read("config"))
        self.assertEqual(self.read("overlay"), SC_OVERLAY)
        self.assertIn(b"stream_ceiling_max_seconds: 3600", self.read("gateway"))
        backups = os.listdir(self.args.backup_root)
        self.assertEqual(len(backups), 1)
        with open(os.path.join(self.args.backup_root, backups[0], "gateway.yaml"), "rb") as f:
            self.assertEqual(f.read(), SC_GATEWAY)
        self.assertEqual(sorted(n for n in os.listdir(self.dir) if n.startswith(".cli-release-")), [])

    def test_gateway_restart_failure_restores_files_and_restarts_both(self):
        with self.mock.patch.object(pcc, "restart", lambda a, pid: None), \
                self.mock.patch.object(pcc, "sc_restart_gateway", self.mock.Mock(side_effect=pcc.Refused("gw boom"))):
            with self.assertRaisesRegex(pcc.Refused, "gw boom.*original files are restored \\(bytes verified\\) "
                                                     "and both services were restarted"):
                pcc.apply_stream_ceiling(self.args)
        self.assertEqual((self.read("config"), self.read("overlay"), self.read("gateway")),
                         (SC_BASE, SC_OVERLAY, SC_GATEWAY))
        # Rollback restarts the gateway before the coordinator (C2 holds throughout).
        self.assertEqual(self.events, ["systemctl restart gateway.service", "systemctl restart coordinator.service"])

    def test_coordinator_recovery_failure_still_recovers_the_gateway(self):
        with self.mock.patch.object(pcc, "restart", lambda a, pid: None), \
                self.mock.patch.object(pcc, "sc_restart_gateway", self.mock.Mock(side_effect=pcc.Refused("gw boom"))), \
                self.mock.patch.object(pcc, "recovery_restart", self.mock.Mock(side_effect=pcc.Refused("coord down"))):
            with self.assertRaisesRegex(pcc.Refused, "recovery is UNPROVEN for coordinator: coord down"):
                pcc.apply_stream_ceiling(self.args)
        self.assertEqual(self.read("gateway"), SC_GATEWAY)
        self.assertEqual(self.events, ["systemctl restart gateway.service"])

    def test_gateway_restart_starts_after_the_config_second(self):
        import time
        os.utime(self.paths["gateway"])
        with self.mock.patch.object(pcc, "sc_running_gateway", lambda a: "8"), \
                self.mock.patch.object(pcc, "sc_gateway_applied", lambda a: True):
            pcc.sc_restart_gateway(self.args, "7")
        self.assertGreater(int(time.time()), int(os.stat(self.paths["gateway"]).st_ctime))

    def test_failed_install_leaves_no_temporary_copy(self):
        def failing_install(tmp, path):
            raise OSError("rename failed")
        with self.mock.patch.object(pcc, "install", failing_install), \
                self.mock.patch.object(pcc, "sc_restart_gateway", lambda a, pid: None):
            with self.assertRaises(pcc.Refused):
                pcc.apply_stream_ceiling(self.args)
        self.assertEqual(sorted(n for n in os.listdir(self.dir) if n.startswith(".cli-release-")), [])

    def test_rejected_coordinator_config_changes_nothing(self):
        restart = self.mock.Mock()
        with self.mock.patch.object(pcc, "as_service", lambda *a: subprocess.CompletedProcess([], 1)), \
                self.mock.patch.object(pcc, "restart", restart):
            with self.assertRaisesRegex(pcc.Refused, "rejects the edited config"):
                pcc.apply_stream_ceiling(self.args)
        restart.assert_not_called()
        self.assertEqual((self.read("config"), self.read("gateway")), (SC_BASE, SC_GATEWAY))
        self.assertEqual(sorted(n for n in os.listdir(self.dir) if n.startswith(".cli-release-")), [])

    def test_concurrent_gateway_change_is_left_as_found(self):
        foreign = b"timeouts:\n  stream_ceiling_max_seconds: 1\n"
        def gateway_restart(args, pid):
            with open(self.paths["gateway"], "wb") as f:
                f.write(foreign)
            raise pcc.Refused("gw boom")
        with self.mock.patch.object(pcc, "restart", lambda a, pid: None), \
                self.mock.patch.object(pcc, "sc_restart_gateway", gateway_restart):
            with self.assertRaisesRegex(pcc.Refused, "UNPROVEN"):
                pcc.apply_stream_ceiling(self.args)
        self.assertEqual(self.read("gateway"), foreign)
        self.assertEqual(self.events, [])

    def test_output_limit_alone_restarts_only_the_gateway(self):
        restarts = []
        with self.mock.patch.object(pcc, "restart", lambda a, pid: restarts.append("coordinator")), \
                self.mock.patch.object(pcc, "sc_restart_gateway", lambda a, pid: restarts.append("gateway")):
            pcc.apply_stream_ceiling(self.args)
            gateway = self.read("gateway").replace(b"  model_max_output_tokens:\n    zai-org/glm-5.3-flash: 65536\n    zai-org/glm-5.3-flash-uncensored: 65536\n", b"")
            with open(self.paths["gateway"], "wb") as f:
                f.write(gateway)
            config = self.read("config")
            restarts.clear()
            pcc.apply_stream_ceiling(self.args)
        self.assertEqual(restarts, ["gateway"])
        self.assertEqual(self.read("config"), config)
        self.assertIn(b"zai-org/glm-5.3-flash: 65536", self.read("gateway"))

    def test_walls_already_live_are_done_without_a_restart(self):
        with self.mock.patch.object(pcc, "restart", lambda a, pid: None), \
                self.mock.patch.object(pcc, "sc_restart_gateway", lambda a, pid: None):
            pcc.apply_stream_ceiling(self.args)
        restart, gw_restart = self.mock.Mock(), self.mock.Mock()
        with self.mock.patch.object(pcc, "restart", restart), \
                self.mock.patch.object(pcc, "sc_restart_gateway", gw_restart):
            pcc.apply_stream_ceiling(self.args)
        restart.assert_not_called()
        gw_restart.assert_not_called()


class ReferenceOperatorsTest(unittest.TestCase):
    """compute_integrity.scoring.reference_operators (SPEC-036 FR-26). The key
    cases are TestComputeIntegrityReferenceOperatorsValidate's."""
    OPS = ["github:12345", "provider:mp-abc"]

    def test_key_rules_match_the_coordinator(self):
        self.assertEqual(pcc.ro_validate(list(self.OPS)), self.OPS)
        self.assertTrue(pcc.ro_valid_key("github:%d" % (2**63 - 1)))
        self.assertTrue(pcc.ro_valid_key("provider:" + "p" * 64))
        self.assertTrue(pcc.ro_valid_key("provider:Mp_a.b-9"))
        for bad in (["github:"], ["github:12a"], ["gh:1"], ["provider:"], ["provider:a b"], ["github:1", "github:1"],
                    ["github:0"], ["github:007"], ["github:+5"], ["github:-5"], ["github:%d" % 2**63],
                    ["github:" + "9" * 21], ["provider:" + "p" * 65], ["provider:a/b"], ["provider:a\x7f"],
                    ["provider:\ud800"], ["github:\ud800"], [], [7]):
            with self.assertRaises(pcc.Refused, msg=bad):
                pcc.ro_validate(bad)

    def test_argument_parsing_and_digest(self):
        ops = pcc.ro_parse_arg(" github:12345,provider:mp-abc\n")
        self.assertEqual(ops, self.OPS)
        self.assertEqual(pcc.ro_canonical(ops), b'["github:12345","provider:mp-abc"]')
        self.assertEqual(json.loads(bytes.fromhex(pcc.ro_canonical(ops).hex())), ops)

    def plan(self, text):
        import yaml

        overlay = yaml.safe_load(text) or {}
        new = pcc.ro_overlay_plan(text, overlay, list(self.OPS))
        return new, yaml.safe_load(new)

    def test_overlay_shapes(self):
        cases = [
            ("relay_blind:\n  enabled: true\n", {"relay_blind": {"enabled": True}}),
            ("compute_integrity:\n  sample_rate: 0.5\n", {"compute_integrity": {"sample_rate": 0.5}}),
            ("compute_integrity:\n  scoring:\n    corpus_path: /c.json\nrouting:\n  x: 1\n",
             {"compute_integrity": {"scoring": {"corpus_path": "/c.json"}}, "routing": {"x": 1}}),
            ("compute_integrity:\n  scoring:\n    reference_operators:\n    - github:7\n    corpus_path: /c.json\n",
             {"compute_integrity": {"scoring": {"corpus_path": "/c.json"}}}),
            ("compute_integrity:\n    scoring:\n        reference_operators: [\"github:7\"]  # old\n"
             "        corpus_path: /c.json\n", {"compute_integrity": {"scoring": {"corpus_path": "/c.json"}}}),
        ]
        for text, rest in cases:
            _, got = self.plan(text)
            want = json.loads(json.dumps(rest))
            want.setdefault("compute_integrity", {}).setdefault("scoring", {})["reference_operators"] = self.OPS
            self.assertEqual(got, want, text)

    def test_unchanged_when_already_set(self):
        text = "compute_integrity:\n  scoring:\n    reference_operators: [github:12345, provider:mp-abc]\n"
        new, _ = self.plan(text)
        self.assertEqual(new, text)

    def test_empty_list_is_valid(self):
        self.assertTrue(pcc.ro_entries_valid([]))
        self.assertFalse(pcc.ro_entries_valid(["github:x"]))
        self.assertFalse(pcc.ro_entries_valid("github:1"))
        self.assertEqual(pcc.ro_entries({"compute_integrity": {"scoring": {"reference_operators": None}}}), [])
        self.assertIsNone(pcc.ro_entries({"compute_integrity": {"scoring": {}}}))

    def prune(self, text):
        import yaml

        new = pcc.ro_prune_plan(text, yaml.safe_load(text) or {})
        return new, (yaml.safe_load(new) or {})

    def test_prune_shapes(self):
        cases = [
            ("relay_blind:\n  enabled: true\n", {"relay_blind": {"enabled": True}}),
            ("compute_integrity:\n  scoring:\n    reference_operators: [github:7]\n    corpus_path: /c.json\n",
             {"compute_integrity": {"scoring": {"corpus_path": "/c.json"}}}),
            ("compute_integrity:\n  sample_rate: 0.5\n  scoring:\n    reference_operators:\n    - github:7\n",
             {"compute_integrity": {"sample_rate": 0.5}}),
            ("a: 1\ncompute_integrity:  # ci\n  scoring:\n    reference_operators: []\nb: 2\n", {"a": 1, "b": 2}),
            ("compute_integrity:\n  scoring:\n    reference_operators:\n", {}),
        ]
        for text, want in cases:
            _, got = self.prune(text)
            self.assertEqual(got, want, text)

    def test_prune_unchanged_when_absent(self):
        text = "compute_integrity:\n  scoring:\n    corpus_path: /c.json\n"
        self.assertEqual(self.prune(text)[0], text)

    def test_unsafe_overlay_shapes_refused(self):
        for text in ("{compute_integrity: {scoring: {}}}\n", "compute_integrity: {scoring: {corpus_path: /c}}\n",
                     "compute_integrity:\n  scoring: {corpus_path: /c}\n"):
            with self.assertRaises(pcc.Refused, msg=text):
                self.plan(text)


class RouterBackendConfigTest(unittest.TestCase):
    """#2688 validate-router-backend and gateway.yaml router_backend editing."""

    SAMPLE = {
        "enabled": True,
        "base_url": "https://router.example.invalid/v1",
        "api_key": "env:MALIBU_ROUTER_API_KEY",
        "timeout_s": 120,
        "max_concurrency": 16,
        "per_model_concurrency": 8,
        "cache_key_secret": "env:MALIBU_ROUTER_CACHE_SECRET",
        "breaker_failure_threshold": 5,
        "breaker_cooldown_s": 30,
        "models": [
            {
                "id": "zai-org/glm-5.3-uncensored",
                "upstream_id": "zai-org/glm-5.3-uncensored",
                "owned_by": "malibu-router",
                "max_output_tokens": 16384,
                "context_window": 131072,
                "reasoning": True,
                "tools": True,
            }
        ],
    }

    def test_validate_accepts_json_and_yaml_and_hides_secrets(self):
        import io
        import yaml
        from contextlib import redirect_stdout

        with tempfile.TemporaryDirectory() as tmp:
            os.chmod(tmp, 0o700)
            for suffix, payload in (
                (".json", json.dumps({"router_backend": self.SAMPLE})),
                (".yaml", yaml.safe_dump({"router_backend": self.SAMPLE})),
            ):
                p = os.path.join(tmp, "rb" + suffix)
                fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
                with os.fdopen(fd, "w") as f:
                    f.write(payload)
                buf = io.StringIO()
                with redirect_stdout(buf):
                    pcc.main(["validate-router-backend", p])
                out = buf.getvalue().strip()
                parsed = json.loads(out)
                self.assertEqual(parsed["enabled"], True)
                self.assertEqual(parsed["model_count"], 1)
                self.assertRegex(parsed["config_sha256"], r"^[0-9a-f]{64}$")
                self.assertNotIn("router.example.invalid", out)
                self.assertNotIn("MALIBU_ROUTER_API_KEY", out)
                self.assertNotIn("zai-org", out)

    def test_validate_refuses_raw_secret_duplicate_id_and_bad_limits(self):
        with self.assertRaisesRegex(pcc.Refused, "env:VAR_NAME"):
            bad = dict(self.SAMPLE, api_key="sk-raw-secret-literal")
            pcc.rb_validate(bad)
        with self.assertRaisesRegex(pcc.Refused, "https://"):
            bad = dict(self.SAMPLE, base_url="http://router.example.invalid/v1")
            pcc.rb_validate(bad)
        with self.assertRaisesRegex(pcc.Refused, "duplicates"):
            dup = dict(self.SAMPLE, models=[
                dict(self.SAMPLE["models"][0], id="Model/A"),
                dict(self.SAMPLE["models"][0], id="model/a"),
            ])
            pcc.rb_validate(dup)
        with self.assertRaisesRegex(pcc.Refused, "positive integer"):
            bad = dict(self.SAMPLE, models=[dict(self.SAMPLE["models"][0], max_output_tokens=0)])
            pcc.rb_validate(bad)
        with self.assertRaisesRegex(pcc.Refused, "262144"):
            bad = dict(self.SAMPLE, models=[dict(self.SAMPLE["models"][0], max_output_tokens=300000)])
            pcc.rb_validate(bad)
        with self.assertRaisesRegex(pcc.Refused, "collides"):
            col = dict(self.SAMPLE, models=[
                dict(self.SAMPLE["models"][0], id="openai/gpt-oss-120b"),
                dict(self.SAMPLE["models"][0], id="gpt-oss-120b"),
            ])
            pcc.rb_validate(col)
        with self.assertRaisesRegex(pcc.Refused, "userinfo, query, or fragment"):
            bad = dict(self.SAMPLE, base_url="https://router.example.invalid/v1?x=1")
            pcc.rb_validate(bad)
        with self.assertRaisesRegex(pcc.Refused, "positive integer"):
            bad = dict(self.SAMPLE, models=[dict(self.SAMPLE["models"][0], context_window=-1)])
            pcc.rb_validate(bad)
        with self.assertRaisesRegex(pcc.Refused, r"models\[0\]\.base_url"):
            bad = dict(self.SAMPLE, models=[dict(self.SAMPLE["models"][0], base_url="http://remote.example.invalid/v1")])
            pcc.rb_validate(bad)
        with self.assertRaisesRegex(pcc.Refused, r"models\[0\]\.api_key"):
            bad = dict(self.SAMPLE, models=[dict(self.SAMPLE["models"][0], api_key="sk-literal-secret")])
            pcc.rb_validate(bad)

        ok = dict(self.SAMPLE, models=[dict(
            self.SAMPLE["models"][0],
            base_url="http://127.0.0.1:18080/_relay/text",
            api_key="env:MALIBU_RELAY_API_KEY",
            allow_spillover=True,
        )])
        parsed = pcc.rb_validate(ok)
        self.assertEqual(parsed["models"][0]["base_url"], "http://127.0.0.1:18080/_relay/text")
        self.assertEqual(parsed["models"][0]["api_key"], "env:MALIBU_RELAY_API_KEY")
        self.assertIs(parsed["models"][0]["allow_spillover"], True)

    def test_render_gateway_yaml_insert_replace_and_idempotent(self):
        import yaml

        cfg = pcc.rb_validate(self.SAMPLE)
        base = (
            "# gateway header\n"
            "listen:\n"
            "  bind_address: 127.0.0.1\n"
            "  port: 8080\n"
        ).encode()
        inserted = pcc.rb_render_gateway_yaml(base, cfg)
        self.assertIn(b"# gateway header\n", inserted)
        self.assertEqual(yaml.safe_load(inserted)["router_backend"], cfg)
        # Replacing with identical config leaves exact bytes untouched.
        self.assertEqual(pcc.rb_render_gateway_yaml(inserted, cfg), inserted)
        # Updating in place preserves following sections and comments.
        with_following = (
            "# top\n"
            "router_backend:\n"
            "  enabled: false\n\n"
            "# tail\n"
            "timeouts:\n"
            "  stream_ceiling_max_seconds: 3600\n"
        ).encode()
        replaced = pcc.rb_render_gateway_yaml(with_following, cfg)
        self.assertIn(b"# top\n", replaced)
        self.assertIn(b"# tail\n", replaced)
        loaded = yaml.safe_load(replaced)
        self.assertEqual(loaded["router_backend"], cfg)
        self.assertEqual(loaded["timeouts"], {"stream_ceiling_max_seconds": 3600})

        # Empty inline '{}' shape replaces cleanly; mid-file inline shape refuses instead of appending duplicate.
        empty_inline = b"listen:\n  port: 8080\nrouter_backend: {}\n"
        replaced_empty = pcc.rb_render_gateway_yaml(empty_inline, cfg)
        self.assertEqual(yaml.safe_load(replaced_empty)["router_backend"], cfg)
        mid_inline = b"listen:\n  port: 8080\nrouter_backend: {enabled: false}\n"
        with self.assertRaisesRegex(pcc.Refused, "inline"):
            pcc.rb_render_gateway_yaml(mid_inline, cfg)
        duplicate_keys = b"router_backend:\n  enabled: false\nrouter_backend:\n  enabled: true\n"
        with self.assertRaisesRegex(pcc.Refused, "multiple"):
            pcc.rb_render_gateway_yaml(duplicate_keys, cfg)

    def test_apply_router_backend_preinstall_check_failure_does_not_rollback_restart(self):
        import types
        from contextlib import nullcontext
        from unittest import mock

        cfg = pcc.rb_validate(self.SAMPLE)
        with tempfile.TemporaryDirectory() as tmp:
            os.chmod(tmp, 0o700)
            gw_cfg = os.path.join(tmp, "gateway.yaml")
            staged = os.path.join(tmp, ".router-backend.staging")
            gw_exe = os.path.join(tmp, "gateway-bin")
            with open(gw_cfg, "wb") as f:
                f.write(b"listen:\n  port: 8080\n")
            with open(staged, "wb") as f:
                f.write(pcc.rb_canonical(cfg))
            os.chmod(staged, 0o600)
            with open(gw_exe, "wb") as f:
                f.write(b"#!/bin/sh\nexit 0\n")
            os.chmod(gw_exe, 0o755)
            args = types.SimpleNamespace(
                rb_staged=staged,
                rb_sha256=pcc.rb_digest(cfg),
                gateway_config=gw_cfg,
                backup_root=os.path.join(tmp, "backups"),
                gateway_unit="macprovider-gateway.service",
            )
            fake_proc = (
                gw_exe,
                {"MALIBU_ROUTER_API_KEY": "k", "MALIBU_ROUTER_CACHE_SECRET": "s"},
                os.geteuid(),
                os.getegid(),
            )
            with mock.patch.object(pcc, "guard", return_value=nullcontext()), \
                 mock.patch.object(pcc, "safe_parent"), \
                 mock.patch.object(pcc, "sc_running_gateway", return_value="123"), \
                 mock.patch.object(pcc, "_rb_gateway_proc_context", return_value=fake_proc), \
                 mock.patch.object(pcc, "as_service", return_value=types.SimpleNamespace(returncode=1)), \
                 mock.patch.object(pcc, "rb_rollback") as rollback_mock, \
                 mock.patch.object(pcc, "sc_restart_gateway") as restart_mock:
                with self.assertRaisesRegex(pcc.Refused, "-check"):
                    pcc.apply_router_backend(args)
                rollback_mock.assert_not_called()
                restart_mock.assert_not_called()
            with open(gw_cfg, "rb") as f:
                self.assertEqual(f.read(), b"listen:\n  port: 8080\n")

    def test_router_backend_alias_normalization_url_fragment_and_per_model_env_preflight(self):
        import types
        from contextlib import nullcontext
        from unittest import mock

        self.assertEqual(pcc._rb_normalize_model_key("z-ai/glm-5.3-flash"), "zai-org/glm-5.3-flash")
        self.assertEqual(pcc._rb_normalize_model_key("google/gemini-4-neon"), "gemini-4-neon")
        with self.assertRaisesRegex(pcc.Refused, "query, or fragment"):
            pcc._rb_validate_url("https://api.example.com/v1?")
        with self.assertRaisesRegex(pcc.Refused, "query, or fragment"):
            pcc._rb_validate_url("https://api.example.com/v1#frag")

        cfg = pcc.rb_validate({
            **self.SAMPLE,
            "models": [
                {
                    "id": "openai/gpt-6.2-astra",
                    "upstream_id": "gpt-6.2-astra",
                    "owned_by": "openai",
                    "base_url": "http://127.0.0.1:18080/_relay/gpt",
                    "api_key": "env:MALIBU_RELAY_API_KEY",
                    "max_output_tokens": 4096,
                    "context_window": 131072,
                }
            ],
        })
        with tempfile.TemporaryDirectory() as tmp:
            os.chmod(tmp, 0o700)
            gw_cfg = os.path.join(tmp, "gateway.yaml")
            staged = os.path.join(tmp, ".router-backend.staging")
            gw_exe = os.path.join(tmp, "gateway-bin")
            with open(gw_cfg, "wb") as f:
                f.write(b"listen:\n  port: 8080\n")
            with open(staged, "wb") as f:
                f.write(pcc.rb_canonical(cfg))
            os.chmod(staged, 0o600)
            with open(gw_exe, "wb") as f:
                f.write(b"#!/bin/sh\nexit 0\n")
            os.chmod(gw_exe, 0o755)
            args = types.SimpleNamespace(
                rb_staged=staged,
                rb_sha256=pcc.rb_digest(cfg),
                gateway_config=gw_cfg,
                backup_root=os.path.join(tmp, "backups"),
                gateway_unit="macprovider-gateway.service",
            )
            fake_proc = (
                gw_exe,
                {"MALIBU_ROUTER_API_KEY": "k", "MALIBU_ROUTER_CACHE_SECRET": "s"},
                os.geteuid(),
                os.getegid(),
            )
            with mock.patch.object(pcc, "guard", return_value=nullcontext()), \
                 mock.patch.object(pcc, "safe_parent"), \
                 mock.patch.object(pcc, "sc_running_gateway", return_value="123"), \
                 mock.patch.object(pcc, "_rb_gateway_proc_context", return_value=fake_proc):
                with self.assertRaisesRegex(pcc.Refused, "MALIBU_RELAY_API_KEY"):
                    pcc.apply_router_backend(args)


if __name__ == "__main__":
    unittest.main()
