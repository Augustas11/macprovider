#!/usr/bin/env python3
"""Coordinator-side registrations of a provider CLI release (cli-release.sh).

A new CLI binary is served only when Pearl admits its compatibility_set_id
and knows its privacy code identity. Admission (SPEC-002-R004) is by
repository: the id is well-formed, from compatibility_set.target_id's
repository and not in revoked_ids, as the RUNNING coordinator reports on
/healthz (compatibility_policy_mode "repository", target, revocations), which
must equal the applied config. A runtime that reports no mode predates
repository admission and admits only its exact accepted_ids. Privacy needs a
privacy-class code
identity approval, either a signed `v<ver>.json` in
privacy_class.release_code_identities.metadata_dir (hot, re-read every
challenge interval) or a privacy_class.approved_code_identities entry
(restart-only config). SPEC-049-R006/R027.

Subcommands. The first three are sent over SSH (`python3 - CMD ... < this
file`) and print JSON; they never print credentials or the full config.

  facts CONFIG OVERLAY UNIT VERSION METRICS_URL
      read-only: the registration fields of the merged config, the release
      metadata pair for VERSION, the release public key, the sha256 of the
      on-disk config files next to the digests the RUNNING coordinator logged
      when it booted (event coordinator_config_applied, source boot, current
      systemd invocation), and the release versions the running coordinator
      has loaded (relayblind_privacy_release_identity_loaded).
  stage DIR VERSION OWNER GROUP JSON_B64 SIG_B64
      write v<VERSION>.json then v<VERSION>.json.sig atomically into DIR
      (created 0750 OWNER:GROUP when absent), mode 0640 OWNER:GROUP, then read
      both back. Refuses to replace a different existing pair.
  unapproved UNIT METRICS_URL [PROVIDER_ID|- SINCE]
      count posture_unapproved_code_identity rejections. Two arguments: the
      process-lifetime count, from relayblind_privacy_posture_rejections_total
      when served, else from the journal of the current coordinator
      invocation; "source" says which. Four arguments: journal lines since
      SINCE (journalctl syntax), naming PROVIDER_ID unless it is "-".

  evaluate FACTS_JSON VERSION COMPAT_ID PEARL_RELEASE_JSON PEARL_RELEASE_SIG HEALTHZ_JSON
      local: decide the metadata state and whether the candidate is fully
      registered; prints a JSON verdict. HEALTHZ_JSON is the live coordinator
      /healthz body; unreadable, or a policy that differs from the applied
      config, fails closed (policy_mismatch).
"""
import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import urllib.request

UNAPPROVED = "posture_unapproved_code_identity"
CONTEXT = {"file": ""}
VERSION = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
# Canonical release identity, as config.ValidateCompatibilitySetID: no leading
# zeros, every component within int64, at most 256 bytes.
COMPAT_ID = re.compile(r"^([A-Za-z0-9_.-]{1,64}/[A-Za-z0-9_.-]{1,100}):v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))@[0-9a-f]{40}$")
INT64_MAX = 2 ** 63 - 1
MAX_FILE = 1 << 20


def fail(msg):
    sys.stderr.write("release-registrations: %s\n" % msg)
    sys.exit(2)


def merge(base, over):
    # Mirrors config.LoadWithOverlay: the overlay decodes onto the base, so
    # mappings merge key by key and every other value is replaced.
    if isinstance(base, dict) and isinstance(over, dict):
        out = dict(base)
        for k, v in over.items():
            out[k] = merge(base.get(k), v) if k in base else v
        return out
    return over


def read_bounded(path):
    st = os.lstat(path)
    if not os.path.isfile(path) or os.path.islink(path) or st.st_size > MAX_FILE:
        raise OSError("not a bounded regular file")
    with open(path, "rb") as f:
        return f.read(MAX_FILE + 1)


def invocation_id(unit):
    inv = subprocess.run(["systemctl", "show", "-p", "InvocationID", "--value", unit],
                         capture_output=True, text=True, timeout=15).stdout.strip()
    return inv if re.match(r"^[0-9a-f]{32}$", inv) else None


def invocation_journal(unit):
    """Journal lines of the coordinator's current systemd invocation."""
    inv = invocation_id(unit)
    if inv is None:
        return None
    proc = subprocess.run(["journalctl", "_SYSTEMD_INVOCATION_ID=" + inv, "--no-pager", "-o", "cat"],
                          capture_output=True, text=True, timeout=60)
    return proc.stdout.splitlines() if proc.returncode == 0 else None


def boot_digests(lines):
    """config/overlay sha256 of the last boot or SIGHUP apply, or None.

    The JSON key stays boot_digests. A successful SIGHUP logs source sighup
    for the whole file; a rejected reload logs nothing, so a startup-only
    field that changed still fails closed against the previous proof."""
    found = None
    for line in lines or []:
        if "coordinator_config_applied" not in line:
            continue
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if event.get("event") == "coordinator_config_applied" and event.get("source") in ("boot", "sighup"):
            found = {"config_sha256": event.get("config_sha256", ""), "overlay_sha256": event.get("overlay_sha256", "")}
    return found


def fetch_metrics(url):
    try:
        with urllib.request.urlopen(url, timeout=10) as resp:
            return resp.read(8 << 20).decode()
    except Exception:
        return None


def loaded_versions(text):
    """Versions the running coordinator approves from release files; None
    when the metric is not served (an older coordinator, or no versions)."""
    if text is None:
        return None
    out = []
    for m in re.finditer(r'^relayblind_privacy_release_identity_loaded\{[^}]*binary_version="([0-9.]+)"[^}]*\}\s+1(?:\.0+)?\s*$',
                         text, re.M):
        out.append(m.group(1))
    return sorted(set(out)) if out else None


def facts(cfg_path, overlay_path, unit, version, metrics_url):
    import yaml  # remote side only

    if not VERSION.match(version):
        fail("bad version")
    cfg, disk = {}, {"config_sha256": "", "overlay_sha256": ""}
    for key, path in (("config_sha256", cfg_path), ("overlay_sha256", overlay_path)):
        if not path or path == "-":
            continue
        CONTEXT["file"] = os.path.basename(path)
        with open(path, "rb") as f:
            raw = f.read()
        disk[key] = hashlib.sha256(raw).hexdigest()
        cfg = merge(cfg, yaml.safe_load(raw) or {})
    coord = cfg.get("coordinator") or {}
    compat = coord.get("compatibility_set") or {}
    pc = cfg.get("privacy_class") or {}
    rel = pc.get("release_code_identities") or {}
    approved = []
    for e in pc.get("approved_code_identities") or []:
        if isinstance(e, dict):
            approved.append({k: (str(e[k]) if e.get(k) is not None else "") for k in
                             ("team_id", "signing_identifier", "code_cdhash", "binary_version")
                             if k in e})
    doc = {
        "target_id": str(compat.get("target_id") or ""),
        "accepted_ids": [str(x) for x in compat.get("accepted_ids") or []],
        "revoked_ids": [str(x) for x in compat.get("revoked_ids") or []],
        "privacy_class_enabled": bool(pc.get("enabled")),
        "approved_code_identities": approved,
        "denied_code_cdhashes": [str(x) for x in pc.get("denied_code_cdhashes") or []],
        "metadata_dir": str(rel.get("metadata_dir") or "").strip(),
        "public_key_path": str(rel.get("public_key_path") or "").strip(),
        "public_key_pem": None,
        "disk_digests": disk,
        "boot_digests": boot_digests(invocation_journal(unit)),
        "loaded_versions": loaded_versions(fetch_metrics(metrics_url)) if metrics_url != "-" else None,
        "metadata": None,
        "metadata_error": "",
    }
    if doc["public_key_path"]:
        try:
            doc["public_key_pem"] = read_bounded(doc["public_key_path"]).decode()
        except (OSError, UnicodeDecodeError) as exc:
            doc["metadata_error"] = "public key unreadable: %s" % exc
    md = doc["metadata_dir"]
    if md:
        name = os.path.join(md, "v%s.json" % version)
        if os.path.lexists(name) or os.path.lexists(name + ".sig"):
            try:
                doc["metadata"] = {
                    "json_b64": base64.b64encode(read_bounded(name)).decode(),
                    "sig_b64": base64.b64encode(read_bounded(name + ".sig")).decode(),
                }
            except OSError as exc:
                doc["metadata_error"] = "v%s pair unreadable: %s" % (version, exc)
    print(json.dumps(doc, sort_keys=True))


def write_atomic(directory, name, payload, uid, gid, mode=0o640):
    fd, tmp = tempfile.mkstemp(prefix=".stage-", dir=directory)
    try:
        os.fchown(fd, uid, gid)
        os.fchmod(fd, mode)
        os.write(fd, payload)
        os.fsync(fd)
        os.close(fd)
        fd = -1
        os.replace(tmp, os.path.join(directory, name))
    finally:
        if fd >= 0:
            os.close(fd)
        if os.path.exists(tmp):
            os.unlink(tmp)
    dfd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def stage(directory, version, owner, group, json_b64, sig_b64, public_dir):
    import grp
    import pwd

    if not VERSION.match(version) or not os.path.isabs(directory) or not os.path.isabs(public_dir):
        fail("bad version or directory")
    uid, gid = pwd.getpwnam(owner).pw_uid, grp.getgrnam(group).gr_gid
    payload, signature = base64.b64decode(json_b64, validate=True), base64.b64decode(sig_b64, validate=True)
    if not os.path.lexists(directory):
        os.mkdir(directory, 0o750)
        os.chown(directory, uid, gid)
        os.chmod(directory, 0o750)
    st = os.lstat(directory)
    if not os.path.isdir(directory) or os.path.islink(directory) or st.st_uid != uid or st.st_gid != gid \
            or st.st_mode & 0o7777 != 0o750:
        fail("%s must be a real directory %s:%s mode 0750" % (directory, owner, group))
    name = "v%s.json" % version
    target = os.path.join(directory, name)
    for path, want in ((target, payload), (target + ".sig", signature)):
        if os.path.lexists(path):
            try:
                have = read_bounded(path)
            except OSError:
                fail("%s exists and is not a regular file" % path)
            if have != want:
                fail("%s exists with different bytes; refusing to replace a signed release identity" % path)
    # Buyers check the build against this public copy, so it comes first: the
    # coordinator routes to the build once the private copy lands.
    os.makedirs(public_dir, exist_ok=True)
    os.chmod(public_dir, 0o755)  # whatever the umask, the web server must read it
    write_atomic(public_dir, name, payload, os.geteuid(), os.getegid(), 0o644)
    write_atomic(public_dir, name + ".sig", signature, os.geteuid(), os.getegid(), 0o644)
    # Payload first, signature last (as the Pearl updater): the coordinator
    # never pairs a new signature with an old payload.
    write_atomic(directory, name, payload, uid, gid)
    write_atomic(directory, name + ".sig", signature, uid, gid)
    out = {}
    for path, want in ((target, payload), (target + ".sig", signature)):
        st = os.lstat(path)
        if read_bounded(path) != want or st.st_gid != gid or not st.st_mode & 0o040:
            fail("%s did not read back as written (bytes, group or group-read)" % path)
        out[os.path.basename(path)] = hashlib.sha256(want).hexdigest()
    print(json.dumps(out, sort_keys=True))


def metric_count(url):
    text = fetch_metrics(url)
    if text is None:
        return None
    pat = re.compile(r'^relayblind_privacy_posture_rejections_total\{[^}]*reason="%s"[^}]*\}\s+([0-9.eE+]+)\s*$' % UNAPPROVED)
    seen_family = False
    for line in text.splitlines():
        if line.startswith("# TYPE relayblind_privacy_posture_rejections_total"):
            seen_family = True
        m = pat.match(line)
        if m:
            return int(float(m.group(1)))
    return 0 if seen_family else None


def journal_count(unit, since, provider_id):
    proc = subprocess.run(["journalctl", "-u", unit, "--since", since, "--no-pager", "-o", "cat"],
                          capture_output=True, text=True, timeout=60)
    if proc.returncode != 0:
        fail("journalctl failed: %s" % proc.stderr.strip()[:200])
    needle = '"provider_id":"%s"' % provider_id if provider_id else ""
    return sum(1 for line in proc.stdout.splitlines() if UNAPPROVED in line and needle in line)


def unapproved(unit, url, provider_id="", since=""):
    if since:
        if provider_id == "-":
            provider_id = ""
        if provider_id and not re.match(r"^[A-Za-z0-9_-]{1,128}$", provider_id):
            fail("bad provider id")
        print(json.dumps({"source": "journal", "since": since, "count": journal_count(unit, since, provider_id)}))
        return
    count = metric_count(url) if url and url != "-" else None
    if count is not None:
        # The counter is per process: the invocation id lets a caller tell a
        # restart (reset) between two samples.
        print(json.dumps({"source": "metric", "count": count, "invocation": invocation_id(unit)}))
        return
    lines = invocation_journal(unit)
    if lines is None:
        fail("neither the rejection metric nor the coordinator invocation journal is readable")
    print(json.dumps({"source": "journal", "count": sum(1 for line in lines if UNAPPROVED in line)}))


def verify_sig(pem, payload, signature):
    with tempfile.TemporaryDirectory() as d:
        paths = {}
        for name, data in (("key.pem", pem.encode()), ("m.json", payload), ("m.sig", signature)):
            paths[name] = os.path.join(d, name)
            with open(paths[name], "wb") as f:
                f.write(data)
        return subprocess.run(["openssl", "dgst", "-sha256", "-verify", paths["key.pem"], "-signature",
                               paths["m.sig"], paths["m.json"]], capture_output=True).returncode == 0


def code_identity(payload):
    ident = json.loads(payload)["provider_code_identity"]
    return {"team_id": ident["team_id"], "signing_identifier": ident["signing_identifier"],
            "code_cdhash": ident["slices"][0]["code_cdhash"], "binary_version": ident["binary_version"]}


def compat_repo(item):
    m = COMPAT_ID.fullmatch(item) if isinstance(item, str) else None
    if not m or len(item) > 256 or any(int(x) > INT64_MAX for x in m.group(2).split(".")):
        return None
    return m.group(1)


EQUIVALENT_COMPAT_REPOS = frozenset({"Augustas11/macprovider", "MalibuAI/malibu-apple"})


def same_compat_repo(lhs, rhs):
    return lhs is not None and (lhs == rhs or (lhs in EQUIVALENT_COMPAT_REPOS and rhs in EQUIVALENT_COMPAT_REPOS))


def compat_verdict(target, revoked, compat_id):
    """SPEC-002-R004 buyer-serving rejection of compat_id, or ''
    (config.CompatibilitySetConfig.RejectionCode)."""
    if not compat_id:
        return "compatibility_set_required"
    repo = compat_repo(compat_id)
    if repo is None:
        return "compatibility_set_invalid"
    if not same_compat_repo(compat_repo(target), repo):
        return "compatibility_set_repository_mismatch"
    if compat_id in revoked:
        return "provider_release_revoked"
    return ""


def read_seed(path):
    if not path:
        return set()
    try:
        return {l.strip() for l in open(path) if l.strip() and not l.startswith("#")}
    except OSError:
        return set()


def live_policy(f, health_path, applied, compat_id, seed):
    """(mode, live, mismatch, pending): the running coordinator's policy mode
    and (target, revoked) as /healthz reports it, why it cannot be trusted
    ('' when it equals the disk config), and the pending train edit that
    explains a difference while a reload is still due ('' when none).

    A difference is a pending edit only when the disk config is not the
    running one AND the disk policy differs from the live one exactly by
    train edits: target_id moved to the candidate (recommendation_bump)
    and/or seed ids added to revoked_ids (revocation_seed), every live
    revocation kept. Anything else fails closed."""
    try:
        health = json.load(open(health_path)) if health_path else None
    except (OSError, ValueError):
        health = None
    if not isinstance(health, dict):
        return "", None, "live /healthz is unreadable", ""
    mode = health.get("compatibility_policy_mode")
    if mode is None:
        return "legacy_exact", None, "", ""
    if mode != "repository":
        return str(mode), None, "live /healthz reports compatibility_policy_mode %r, not repository" % mode, ""
    target, revoked = health.get("compatibility_policy_target_id"), health.get("compatibility_policy_revoked_ids")
    if compat_repo(target) is None or not isinstance(revoked, list) or any(compat_repo(x) is None for x in revoked):
        return mode, None, "live /healthz compatibility policy is malformed", ""
    live = (target, set(revoked))
    disk_target, disk_revoked = f.get("target_id"), set(f.get("revoked_ids", []))
    if (disk_target, disk_revoked) == live:
        return mode, live, "", ""
    if not applied:
        target_ok = disk_target == target or (bool(compat_id) and disk_target == compat_id)
        extra = disk_revoked - live[1]
        if target_ok and live[1] <= disk_revoked and extra <= seed:
            edits = []
            if disk_target != target:
                edits.append("target_id -> %s" % disk_target)
            if extra:
                edits.append("%d seed revocation(s)" % len(extra))
            return mode, live, "", "; ".join(edits)
    if disk_target != target:
        return mode, live, "live /healthz target %r differs from the applied config target %r" % (target, disk_target), ""
    return mode, live, "live /healthz revoked_ids differ from the applied config", ""


def evaluate(facts_path, version, compat_id, prj, prjsig, health_path="", seed_path=""):
    f = json.load(open(facts_path))
    local = local_sig = None
    if prj and prjsig and os.path.isfile(prj) and os.path.isfile(prjsig):
        local, local_sig = open(prj, "rb").read(), open(prjsig, "rb").read()
    meta = f.get("metadata")
    remote = remote_sig = None
    if meta:
        remote, remote_sig = base64.b64decode(meta["json_b64"]), base64.b64decode(meta["sig_b64"])
    if not f.get("metadata_dir"):
        state = "unconfigured"
    elif remote is None:
        state = "missing"
    elif local is None:
        state = "present"
    else:
        state = "staged" if (remote, remote_sig) == (local, local_sig) else "mismatch"
    out = {"metadata_state": state, "missing": []}
    miss = out["missing"]
    # The applied proof is the last boot or SIGHUP coordinator_config_applied
    # event. A successful reload of the whole file counts. A rejected reload
    # logs nothing, so a startup-only field that changed stays unapplied.
    # An unreadable journal fails closed.
    boot, disk = f.get("boot_digests"), f.get("disk_digests")
    out["config_applied"] = bool(boot) and boot == disk
    if not out["config_applied"]:
        miss.append("the on-disk coordinator config differs from the config the running coordinator booted "
                    "with (or its boot digest is unreadable): restart-only registrations are not proven live")
    if not f.get("privacy_class_enabled"):
        miss.append("privacy_class.enabled is not true in the Pearl coordinator config")
    mode, live, mismatch, pending = live_policy(f, health_path, out["config_applied"], compat_id, read_seed(seed_path))
    out["compat_mode"], out["policy_mismatch"], out["pending_policy_edit"] = mode, mismatch, pending
    if mismatch:
        miss.append("compatibility policy not provable: %s" % mismatch)
        rejection = "policy_mismatch"
    elif mode == "legacy_exact":
        listed = compat_id == f.get("target_id") or compat_id in f.get("accepted_ids", [])
        rejection = "" if compat_id and listed else "compatibility_set_unaccepted"
    else:
        # Revocation is judged only against the running coordinator's policy.
        rejection = compat_verdict(live[0], live[1], compat_id or "")
    out["compat_rejection"] = rejection if compat_id else ""
    out["compat_accepted"] = bool(compat_id) and not rejection and out["config_applied"]
    out["target_applied"] = bool(compat_id) and compat_id == f.get("target_id") and out["config_applied"] and not mismatch
    if not compat_id:
        # Without the candidate's own id, acceptance cannot be proven: fail closed.
        miss.append("the candidate compatibility_set_id is unknown (no signed_byte_verification record and no "
                    "verified v%s tag to derive it from), so its compatibility acceptance cannot be proven" % version)
    elif rejection == "compatibility_set_unaccepted":
        miss.append("the running coordinator predates repository admission (SPEC-002-R004) and its accepted_ids "
                    "lacks %s: ship the coordinator runtime (scripts/ops/pearl-runtime.sh)" % compat_id)
    elif rejection and rejection != "policy_mismatch":
        miss.append("the compatibility policy does not admit %s: %s" % (compat_id, rejection))
    if local is None and remote is not None and f.get("public_key_pem") and verify_sig(f["public_key_pem"], remote, remote_sig):
        # A published release with no local bytes: the signed file names the identity.
        local, local_sig = remote, remote_sig
    if local is None:
        out["cdhash"] = ""
        miss.append("no verified candidate pearl-release.json is recorded (signed_byte_verification step)")
        print(json.dumps(out, sort_keys=True))
        return
    want = code_identity(local)
    cd = out["cdhash"] = want["code_cdhash"]
    if want["binary_version"] != version:
        miss.append("candidate provider_code_identity.binary_version %s != %s" % (want["binary_version"], version))
    release_ok, release_why = False, ""
    if not f.get("metadata_dir") or not f.get("public_key_path"):
        release_why = "privacy_class.release_code_identities is not configured"
    elif remote is None:
        release_why = "no v%s.json pair in %s" % (version, f["metadata_dir"])
    elif not f.get("public_key_pem"):
        release_why = f.get("metadata_error") or "release public key unreadable"
    elif not verify_sig(f["public_key_pem"], remote, remote_sig):
        release_why = "v%s.json does not verify against %s" % (version, f["public_key_path"])
    else:
        try:
            got = code_identity(remote)
        except (KeyError, IndexError, TypeError, ValueError):
            got = None
        release_ok = got == want
        release_why = "" if release_ok else "v%s.json names a different code identity" % version
        loaded = f.get("loaded_versions")
        if release_ok and version not in (loaded or []):
            # The file verifies on disk; only the running coordinator's own
            # metric proves it loaded it (key, permissions and reload all ok).
            release_ok = False
            release_why = ("the running coordinator does not report v%s as loaded "
                           "(relayblind_privacy_release_identity_loaded%s)"
                           % (version, " unreadable" if loaded is None else ""))
    entries = [e for e in f.get("approved_code_identities", []) if e.get("code_cdhash") == cd
               and e.get("team_id") == want["team_id"] and e.get("signing_identifier") == want["signing_identifier"]]
    config_ok = out["config_applied"] and any(
        e.get("binary_version", "") in ("", version) for e in entries)
    if cd in f.get("denied_code_cdhashes", []):
        out["approved_by"] = ""
        miss.append("code_cdhash %s is in privacy_class.denied_code_cdhashes" % cd)
    elif entries:
        # A config entry for the identity governs over release metadata.
        out["approved_by"] = "approved_code_identities" if config_ok else ""
        if not config_ok and out["config_applied"]:
            miss.append("privacy_class.approved_code_identities has a version-mismatched entry for "
                        "code_cdhash %s, which overrides release metadata" % cd)
    elif release_ok:
        out["approved_by"] = "release_metadata"
    else:
        out["approved_by"] = ""
        miss.append("privacy code identity %s (v%s) is not approved: %s and no approved_code_identities entry "
                    "(privacy_release_identity step)" % (cd, version, release_why))
    print(json.dumps(out, sort_keys=True))


def main(argv):
    if not argv:
        fail("usage: facts|stage|unapproved|evaluate ...")
    cmd, args = argv[0], argv[1:]
    if cmd == "facts" and len(args) == 5:
        facts(*args)
    elif cmd == "stage" and len(args) == 7:
        stage(*args)
    elif cmd == "unapproved" and len(args) in (2, 4):
        unapproved(*args)
    elif cmd == "evaluate" and len(args) in (5, 6, 7):
        evaluate(*args)
    else:
        fail("bad arguments for %s" % cmd)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except SystemExit:
        raise
    except BaseException as exc:
        # Parse and I/O errors can quote config bytes, secrets included: emit
        # a fixed message with the file name and error class only.
        sys.stderr.write("release-registrations: %s failed%s (%s)\n" % (
            (sys.argv[1:2] or ["?"])[0], " reading " + CONTEXT["file"] if CONTEXT["file"] else "",
            type(exc).__name__))
        sys.exit(2)
