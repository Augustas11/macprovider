#!/usr/bin/env python3
"""Sent over SSH by scripts/ops/cli-release.sh `next --run`: the CLI train's
Pearl coordinator.yaml edits. compatibility_set and latest_binary_version
reload on SIGHUP; privacy_class.release_code_identities still restarts.

  python3 - apply [layout flags] [--privacy-setup DIR KEY KEY_SHA256]
                  [--recommend VERSION TARGET_ID] [--revoke ID ...]

Under both Pearl locks (the installed, sha256-pinned coordinator_config_guard
LockSet: updater flock, coordinator deploy flock, refuse on a pricing
transaction journal) it:
  1. checks the running coordinator uses --config/--config-overlay exactly;
  2. edits coordinator.yaml with exact-anchor text transforms inside the
     compatibility_set / coordinator_advertised_version / privacy_class
     blocks, and proves the YAML changed by exactly the intended mutation;
  3. backs the file up under the backup root (0700);
  4. validates the new bytes with the running coordinator's binary, user and
     exact environment (/proc/<pid>/environ): --validate-config;
  5. atomically replaces the config, signals the unit, waits for /healthz and
     checks the postconditions. A compatibility or recommendation edit sends
     SIGHUP and requires the same main process. A privacy setup restarts.
     On failure, while the file still holds the bytes it wrote, it puts back
     the bytes it read under the same locks (never a whole-file backup) and
     signals again.

Admission needs no per-release edit (SPEC-002-R004): every well-formed
release identity from compatibility_set.target_id's repository is admitted
unless exactly listed in revoked_ids. --recommend moves only target_id and
latest_binary_version, and refuses a target that is foreign or revoked.
--revoke adds exact ids to compatibility_set.revoked_ids (the checked-in
one-time seed, or the release a rollback moves off); /healthz must then report
every one of them. --recommend PREV --revoke CURRENT_TARGET together is the
revoked-build rollback (SPEC-020-R007): the target after the edit is never
revoked.
Nothing secret is printed.

Also used by scripts/ops/pearl-runtime.sh PEARL_RUNTIME_TASK=compute-integrity-enable
(SPEC-036 FR-20 private corpus):
  python3 - ci-facts [layout flags] --ci-corpus PATH            read-only facts
  python3 - apply-compute-integrity [layout flags] --ci-corpus PATH
            --ci-staged STAGED --ci-sha256 SHA256
Under the same locks it checks the staged corpus (sha256, the coordinator's
corpus rules), installs it root-owned, coordinator group, mode 0640, adds
compute_integrity.scoring.corpus_path to the overlay (backup first), validates
with the running coordinator, restarts once and requires the new invocation to
log the corpus loaded and scheduling enabled; on failure it restores the
overlay and corpus and restarts again. Locally, `validate-corpus PATH` applies
the corpus rules to a file and prints only its size, prompt count and sha256.

Also used by scripts/ops/pearl-runtime.sh PEARL_RUNTIME_TASK=vision-qualification
(#2016 operator-reviewed native-vision qualification):
  python3 - vq-facts [layout flags]                             read-only facts
  python3 - apply-vision-qualification [layout flags] --vq-staged STAGED
            --vq-sha256 SHA256
Under the same locks it checks the staged canonical record (sha256, the
coordinator's VisionQualificationConfig rules), sets
routing.vision_qualifications to exactly [record] in the overlay (backup
first; refuses a different existing list), validates with the running
coordinator, restarts once and requires the new invocation to log the
on-disk files as its boot config; on failure it restores the overlay (when it
changed it) and makes one recovery restart with the same checks. The record
and the staged copy are read through one descriptor each (no symlink, one
link, owned by this user, mode 0600, in a directory no one else can write).
Locally, `validate-vision-qualification PATH [OUT]` applies
the rules and prints only the field count and the entry sha256.

Also used by scripts/ops/pearl-runtime.sh
PEARL_RUNTIME_TASK=compute-integrity-reference-operators (SPEC-036 FR-26):
  python3 - ro-facts [layout flags]                             read-only facts
  python3 - apply-reference-operators [layout flags] --ro-hex HEX --ro-sha256 SHA256
  python3 - apply-reference-operators [layout flags] --ro-remove
Under the same locks it sets compute_integrity.scoring.reference_operators in
the overlay to exactly the list (hex of its canonical JSON; the coordinator's
key rules), or with --ro-remove drops the key (and a scoring or
compute_integrity mapping it leaves empty), keeping every other key, with a
reparse proving the edit; backs
the overlay up, validates with the running coordinator, restarts once and
requires the new invocation to log that many reference operators; on failure
it restores the overlay (compare-and-swap) and makes one recovery restart.
Locally, `validate-reference-operators LIST` applies the key rules to a
comma- or whitespace-separated list and prints only its count, sha256 and the
hex apply argument.

Also used by scripts/ops/pearl-runtime.sh PEARL_RUNTIME_TASK=stream-ceiling
(SPEC-002 FR-P11a C2 twin walls, SPEC-006 §17.7.1):
  python3 - sc-facts [layout flags] --gateway-config PATH --gateway-unit UNIT
            --gateway-healthz URL                               read-only facts
  python3 - apply-stream-ceiling [same flags]
Under the same locks it raises, never lowers, coordinator
routing.request_timeout_s and provider_http.timeout_s (in the file that sets
each) to 3600 and gateway timeouts.stream_ceiling_max_seconds to 3600,
non_stream_request_seconds to 3660 and coordinator_header_timeout_seconds to
cover it, with exact-anchor edits a YAML reparse proves; checks the deploy
gate's C2/C2b relations on the result; backs the three files up; validates
the coordinator files with the running coordinator; restarts the coordinator,
then the gateway, and proves both booted with the new bytes. On failure it
restores the files (compare-and-swap) and restarts both onto them.

Also used by scripts/ops/catalog-activate.sh step buyer_ux_conformance
(SPEC-023 §16.11 buyer-UX conformance records, #2107):
  python3 - buc-facts [layout flags] --buc-path PATH            read-only facts
  python3 - apply-buyer-ux-conformance [layout flags] --buc-path PATH
            --buc-staged STAGED --buc-sha256 SHA256
Under the same locks it checks the staged record file (sha256, the
coordinator's loader rules), installs it root-owned, coordinator group, mode
0640, adds routing.buyer_ux_conformance_path to coordinator.yaml in place
(backup first; refuses a different existing value in either file), validates
with the running coordinator, then applies it: a runtime whose /healthz
reports buyer_ux_conformance_reloads gets one SIGHUP and must report the file's
sha256; an older runtime, which reads the file only at start, is restarted
once and must log no load error. On failure it restores coordinator.yaml and
the record file (compare-and-swap) and applies them again the same way.
"""
import argparse
import copy
import datetime
import errno
import hashlib
import importlib.util
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.request

VERSION = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+$")
# Canonical release identity: no leading zeros, components within int64 (the
# coordinator's config.ValidateCompatibilitySetID).
COMPAT_ID = re.compile(r"^([A-Za-z0-9_.-]{1,64}/[A-Za-z0-9_.-]{1,100}):v((?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*))@[0-9a-f]{40}$")
INT64_MAX = 2 ** 63 - 1


class Refused(Exception):
    pass


def block(text, header):
    """(start, end) of the lines indented under the one line matching header."""
    found = list(re.finditer(header, text, re.M))
    if len(found) != 1:
        raise Refused("expected exactly one %r anchor in coordinator.yaml, found %d" % (header, len(found)))
    m = found[0]
    indent = len(m.group(0)) - len(m.group(0).lstrip(" "))
    start = text.index("\n", m.end()) + 1 if "\n" in text[m.end():] else len(text)
    end = start
    for line in text[start:].splitlines(keepends=True):
        stripped = line.strip()
        if stripped and not stripped.startswith("#") and len(line) - len(line.lstrip(" ")) <= indent:
            break
        end += len(line)
    return start, end


EQUIVALENT_COMPAT_REPOS = frozenset({"Augustas11/macprovider", "MalibuAI/malibu-apple"})


def same_compat_repo(lhs, rhs):
    return lhs is not None and (lhs == rhs or (lhs in EQUIVALENT_COMPAT_REPOS and rhs in EQUIVALENT_COMPAT_REPOS))


def compat_repo(item):
    """owner/repo of a canonical compatibility_set_id, or None."""
    m = COMPAT_ID.fullmatch(item) if isinstance(item, str) else None
    if not m or len(item) > 256 or any(int(x) > INT64_MAX for x in m.group(2).split(".")):
        return None
    return m.group(1)


def add_revoked(text, ids):
    """Append ids to the block-style compatibility_set.revoked_ids, creating
    it right after target_id when absent."""
    start, end = block(text, r"^ *compatibility_set:[ \t]*$")
    body = text[start:end]
    found = list(re.finditer(r"^( *)revoked_ids:[ \t]*\n((?:\1 *- .*\n)+)", body, re.M))
    if found:
        m = found[0]
        if len(found) != 1:
            raise Refused("compatibility_set.revoked_ids must be one block-style list")
        prefix = m.group(2).splitlines()[0].split("- ", 1)[0]
        new = body[:m.end()] + "".join("%s- %s\n" % (prefix, i) for i in ids) + body[m.end():]
    else:
        if re.search(r"^ +revoked_ids:", body, re.M):
            raise Refused("compatibility_set.revoked_ids must be a block-style list")
        t = list(re.finditer(r"^( +)target_id:.*\n", body, re.M))
        if len(t) != 1:
            raise Refused("expected exactly one compatibility_set.target_id anchor")
        ind = t[0].group(1)
        new = body[:t[0].end()] + "%srevoked_ids:\n" % ind + "".join("%s- %s\n" % (ind, i) for i in ids) + body[t[0].end():]
    return text[:start] + new + text[end:]


def set_scalar(text, header, key, value):
    start, end = block(text, header)
    body = text[start:end]
    found = list(re.finditer(r"^( +)%s:[ \t]*(\S.*)$" % re.escape(key), body, re.M))
    if len(found) != 1:
        raise Refused("expected exactly one %s anchor" % key)
    m = found[0]
    quoted = m.group(2).strip()[:1] in ("'", '"')
    new = '%s%s: "%s"' % (m.group(1), key, value) if quoted else "%s%s: %s" % (m.group(1), key, value)
    return text[:start] + body[:m.start()] + new + body[m.end():] + text[end:]


def add_release_identities(text, metadata_dir, key_path):
    start, end = block(text, r"^privacy_class:[ \t]*$")
    body = text[start:end]
    if re.search(r"^ +release_code_identities:", body, re.M):
        raise Refused("privacy_class.release_code_identities already exists; refusing to rewrite it")
    first = next((l for l in body.splitlines() if l.strip() and not l.strip().startswith("#")), None)
    if first is None:
        raise Refused("privacy_class block is empty")
    ind = " " * (len(first) - len(first.lstrip(" ")))
    insert = "%srelease_code_identities:\n%s%smetadata_dir: %s\n%s%spublic_key_path: %s\n" % (
        ind, ind, ind, metadata_dir, ind, ind, key_path)
    return text[:start] + insert + text[start:]


def plan(text, args, now):
    """Return (new_text, expected_mutation(dict) -> None, summary)."""
    import yaml

    doc = yaml.safe_load(text) or {}
    compat = ((doc.get("coordinator") or {}).get("compatibility_set") or {})
    target = str(compat.get("target_id") or "")
    summary, new = {}, text

    if args.recommend:
        version, new_target = args.recommend
        if not VERSION.match(version):
            raise Refused("bad version")
        repo = compat_repo(new_target)
        if repo is None or not same_compat_repo(repo, compat_repo(target)):
            raise Refused("the new target %s is malformed or not from the current target's repository" % new_target)
        if new_target in [str(x) for x in compat.get("revoked_ids") or []]:
            raise Refused("the new target %s is in compatibility_set.revoked_ids" % new_target)
        if target != new_target:
            new = set_scalar(new, r"^ *compatibility_set:[ \t]*$", "target_id", new_target)
            summary["target_id"] = new_target
        latest = str(((doc.get("coordinator_advertised_version") or {}).get("latest_binary_version")) or "")
        if latest != version:
            new = set_scalar(new, r"^coordinator_advertised_version:[ \t]*$", "latest_binary_version", version)
            summary["latest_binary_version"] = version
    revoked_added = []
    if args.revoke:
        existing = [str(x) for x in compat.get("revoked_ids") or []]
        for item in args.revoke:
            if compat_repo(item) is None or not same_compat_repo(compat_repo(item), compat_repo(target)):
                raise Refused("revocation %s is malformed or not from the target's repository" % item)
            # The target after this edit may not be revoked. With --recommend
            # that is the new target, so revoking the release being moved off
            # is the revoked-build rollback (SPEC-020-R007).
            if item == (args.recommend[1] if args.recommend else target):
                raise Refused("refusing to revoke the target %s" % item)
            if item not in existing and item not in revoked_added:
                revoked_added.append(item)
        if revoked_added:
            new = add_revoked(new, revoked_added)
            summary["revoked_added"] = revoked_added
    if args.privacy_setup:
        rel = ((doc.get("privacy_class") or {}).get("release_code_identities") or {})
        if not rel.get("metadata_dir"):
            new = add_release_identities(new, args.privacy_setup[0], args.privacy_setup[1])
            summary["release_code_identities"] = args.privacy_setup[0]

    def expected(d):
        if revoked_added:
            cs = d.setdefault("coordinator", {}).setdefault("compatibility_set", {})
            cs["revoked_ids"] = [str(x) for x in cs.get("revoked_ids") or []] + revoked_added
        if args.recommend:
            cs = d.setdefault("coordinator", {}).setdefault("compatibility_set", {})
            cs["target_id"] = args.recommend[1]
            d.setdefault("coordinator_advertised_version", {})["latest_binary_version"] = args.recommend[0]
        if "release_code_identities" in summary:
            d.setdefault("privacy_class", {})["release_code_identities"] = {
                "metadata_dir": args.privacy_setup[0], "public_key_path": args.privacy_setup[1]}

    if new != text:
        want = copy.deepcopy(doc)
        expected(want)
        if yaml.safe_load(new) != want:
            raise Refused("the anchored edit did not produce exactly the intended YAML change")
    return new, summary


def overlay_conflicts(overlay_path, args):
    import yaml

    if not overlay_path or overlay_path == "-":
        return
    with open(overlay_path) as f:
        ov = yaml.safe_load(f) or {}
    if (args.recommend or args.revoke) and "compatibility_set" in (ov.get("coordinator") or {}):
        raise Refused("the overlay sets coordinator.compatibility_set; reconcile it first")
    if args.recommend and "latest_binary_version" in (ov.get("coordinator_advertised_version") or {}):
        raise Refused("the overlay sets coordinator_advertised_version.latest_binary_version; reconcile it first")
    if args.privacy_setup and "release_code_identities" in (ov.get("privacy_class") or {}):
        raise Refused("the overlay sets privacy_class.release_code_identities; reconcile it first")


def running(args):
    pid = subprocess.run(["systemctl", "show", "-p", "MainPID", "--value", args.unit],
                         capture_output=True, text=True, timeout=15).stdout.strip()
    if not pid.isdigit() or pid == "0":
        raise Refused("the coordinator unit has no main process")
    proc = os.path.join(args.proc, pid)
    with open(os.path.join(proc, "cmdline"), "rb") as f:
        argv = [a.decode() for a in f.read().split(b"\0") if a]
    if "--config" not in argv or "--config-overlay" not in argv or \
            argv[argv.index("--config") + 1] != args.config or argv[argv.index("--config-overlay") + 1] != args.overlay:
        raise Refused("the running coordinator does not use --config %s --config-overlay %s" % (args.config, args.overlay))
    with open(os.path.join(proc, "environ"), "rb") as f:
        env = dict(e.decode().split("=", 1) for e in f.read().split(b"\0") if b"=" in e)
    uid = gid = None
    with open(os.path.join(proc, "status")) as f:
        for line in f:
            if line.startswith("Uid:"):
                uid = int(line.split()[1])
            elif line.startswith("Gid:"):
                gid = int(line.split()[1])
    return pid, argv[0], env, uid, gid


def as_service(cmd, env, uid, gid, timeout):
    kw = {"user": uid, "group": gid}
    if os.geteuid() == 0:
        kw["extra_groups"] = []
    return subprocess.run(cmd, env=env, capture_output=True, timeout=timeout, **kw)


def write_like(path, data, ref):
    st = os.stat(ref)
    fd, tmp = tempfile.mkstemp(prefix=".cli-release-", dir=os.path.dirname(path))
    try:
        os.fchown(fd, st.st_uid, st.st_gid)
        os.fchmod(fd, st.st_mode & 0o777)
        os.write(fd, data)
        os.fsync(fd)
    finally:
        os.close(fd)
    return tmp


def install(tmp, path):
    os.replace(tmp, path)
    dfd = os.open(os.path.dirname(path), os.O_RDONLY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def healthz(url):
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        try:
            with opener.open(url, timeout=3) as resp:
                if resp.status == 200:
                    return json.loads(resp.read(1 << 20) or b"{}")
        except (OSError, ValueError):
            pass
        time.sleep(1)
    raise Refused("coordinator /healthz did not recover within 120 s")


def disk_digests(args):
    out = {}
    for key, path in (("config_sha256", args.config), ("overlay_sha256", args.overlay)):
        with open(path, "rb") as f:
            out[key] = hashlib.sha256(f.read()).hexdigest()
    return out


def boot_digests(unit):
    """config/overlay sha256 of the last coordinator_config_applied event this
    invocation logged with source boot or sighup, or None.

    A successful SIGHUP applies the whole file and logs source sighup. A
    rejected reload logs nothing, so the previous proof stands."""
    inv = subprocess.run(["systemctl", "show", "-p", "InvocationID", "--value", unit],
                         capture_output=True, text=True, timeout=15).stdout.strip()
    if not re.match(r"^[0-9a-f]{32}$", inv):
        return None
    proc = subprocess.run(["journalctl", "_SYSTEMD_INVOCATION_ID=" + inv, "--no-pager", "-o", "cat"],
                          capture_output=True, text=True, timeout=60)
    found = None
    for line in proc.stdout.splitlines() if proc.returncode == 0 else []:
        if "coordinator_config_applied" not in line:
            continue
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if event.get("event") == "coordinator_config_applied" and event.get("source") in ("boot", "sighup"):
            found = {"config_sha256": event.get("config_sha256", ""), "overlay_sha256": event.get("overlay_sha256", "")}
    return found


def applied(args):
    return boot_digests(args.unit) == disk_digests(args)


def restart(args, old_pid):
    subprocess.run(["systemctl", "restart", args.unit], check=True, timeout=120, capture_output=True)
    health = healthz(args.healthz)
    pid, _, _, _, _ = running(args)
    if pid == old_pid:
        raise Refused("the coordinator main process did not change after the restart")
    deadline = time.monotonic() + 30
    while not applied(args):
        if time.monotonic() > deadline:
            raise Refused("the restarted coordinator did not log the on-disk config as its boot config")
        time.sleep(1)
    return health


def live_and_applied(args, health):
    """A SIGHUP is live only when /healthz matches the request and the journal
    shows this invocation applied the on-disk file. check_live is a no-op
    when the resume carries no --recommend or --revoke, and a rejected reload
    still answers /healthz."""
    check_live(args, health)
    if not applied(args):
        raise Refused("the coordinator did not log the on-disk config as applied")


def check_live(args, health):
    if args.recommend and health.get("recommended_binary_version") != args.recommend[0]:
        raise Refused("/healthz recommends %r, not %s" % (health.get("recommended_binary_version"), args.recommend[0]))
    if args.recommend and health.get("compatibility_policy_target_id") != args.recommend[1]:
        raise Refused("/healthz compatibility_policy_target_id is %r, not %s" % (
            health.get("compatibility_policy_target_id"), args.recommend[1]))
    live = health.get("compatibility_policy_revoked_ids")
    if args.revoke and (not isinstance(live, list) or set(args.revoke) - set(live)):
        raise Refused("/healthz compatibility_policy_revoked_ids does not list every requested revocation")


def policy_preflight(args):
    """Before any edit: the --healthz listener must report the compatibility
    policy, or check_live can never pass and the restart is wasted (the
    buyer listener's /healthz has no compatibility_policy_* fields)."""
    if (args.recommend or args.revoke) and "compatibility_policy_mode" not in healthz(args.healthz):
        raise Refused("%s reports no compatibility_policy_mode; point --healthz at the provider listener" % args.healthz)


def privacy_preflight(args, env, uid, gid):
    metadata_dir, key_path, key_sha = args.privacy_setup
    for path in (metadata_dir, key_path):
        if not path.startswith("/") or not re.match(r"^[A-Za-z0-9._/-]+$", path):
            raise Refused("privacy setup paths must be absolute")
    with open(key_path, "rb") as f:
        if hashlib.sha256(f.read()).hexdigest() != key_sha:
            raise Refused("%s is not the repo release signing key" % key_path)
    test = shutil.which("test") or "/usr/bin/test"
    if as_service([test, "-r", key_path], env, uid, gid, 15).returncode != 0:
        raise Refused("the coordinator user cannot read %s" % key_path)
    if not os.path.lexists(metadata_dir):
        os.mkdir(metadata_dir, 0o750)
        os.chown(metadata_dir, os.geteuid(), gid)
        os.chmod(metadata_dir, 0o750)
    st = os.lstat(metadata_dir)
    if not os.path.isdir(metadata_dir) or os.path.islink(metadata_dir) or st.st_uid != os.geteuid() \
            or st.st_gid != gid or st.st_mode & 0o7777 != 0o750:
        raise Refused("%s must be a directory owned by the updater user and the coordinator group, mode 0750" % metadata_dir)


def reload_until(args, old_pid, ready):
    """SIGHUP the coordinator. The main process must stay old_pid, and
    ready(health) must succeed within BUC_SIGHUP_WAIT_S. A health mismatch
    during that window is retried; a changed pid is not."""
    healthz(args.healthz)
    if running(args)[0] != old_pid:
        raise Refused("the coordinator main process changed during the task")
    if subprocess.run(["systemctl", "kill", "--kill-who=main", "-s", "HUP", args.unit],
                      capture_output=True, timeout=30).returncode != 0:
        raise Refused("systemctl kill -s HUP failed")
    deadline = time.monotonic() + BUC_SIGHUP_WAIT_S
    last = Refused("the coordinator did not apply the config within %d s of the SIGHUP" % BUC_SIGHUP_WAIT_S)
    while True:
        health = healthz(args.healthz)
        if running(args)[0] != old_pid:
            raise Refused("the coordinator restarted instead of reloading")
        try:
            ready(health)
            return health
        except Refused as exc:
            last = exc
        if time.monotonic() > deadline:
            raise last
        time.sleep(1)


def same_policy(health, before):
    revoked = health.get("compatibility_policy_revoked_ids")
    if not isinstance(revoked, list):
        revoked = []
    before_revoked = before.get("compatibility_policy_revoked_ids")
    if not isinstance(before_revoked, list):
        before_revoked = []
    if health.get("recommended_binary_version") != before.get("recommended_binary_version") \
            or health.get("compatibility_policy_target_id") != before.get("compatibility_policy_target_id") \
            or set(revoked) != set(before_revoked):
        raise Refused("/healthz does not show the restored compatibility policy")


def guard(args):
    with open(args.guard, "rb") as f:
        source = f.read()
    if hashlib.sha256(source).hexdigest() != args.guard_sha256:
        raise Refused("the installed coordinator_config_guard.py differs from the reviewed source")
    spec = importlib.util.spec_from_loader("cli_release_config_guard", loader=None)
    module = importlib.util.module_from_spec(spec)
    exec(compile(source, args.guard, "exec"), module.__dict__)
    return module.LockSet(args.install_root, updater_lock=args.updater_lock,
                          required_uid=os.geteuid(), required_gid=os.getegid())


def apply(args):
    now = datetime.datetime.now(datetime.timezone.utc)
    with guard(args):
        pid, binary, env, uid, gid = running(args)
        overlay_conflicts(args.overlay, args)
        policy_preflight(args)
        if args.privacy_setup:
            privacy_preflight(args, env, uid, gid)
        with open(args.config, "rb") as f:
            original = f.read()
        new_text, summary = plan(original.decode(), args, now)
        new = new_text.encode()
        result = {"changed": new != original, **summary}
        if new == original:
            # Disk already holds the requested state. It is complete only when
            # the last boot or SIGHUP applied exactly these bytes and /healthz
            # matches. Otherwise validate and signal: SIGHUP for a
            # compatibility or recommendation edit, restart for privacy setup.
            if applied(args):
                check_live(args, healthz(args.healthz))
                print(json.dumps(result, sort_keys=True))
                return
            check = as_service([binary, "--validate-config", "--config", args.config, "--config-overlay", args.overlay],
                               env, uid, gid, 120)
            if check.returncode != 0:
                raise Refused("the running coordinator binary rejects the on-disk config (--validate-config)")
            if args.privacy_setup:
                check_live(args, restart(args, pid))
                result["restarted"] = True
            else:
                reload_until(args, pid, lambda health: live_and_applied(args, health))
                result["reloaded"] = True
            result["recovered_unapplied_config"] = True
            print(json.dumps(result, sort_keys=True))
            return
        stamp = now.strftime("%Y%m%dT%H%M%SZ")
        os.makedirs(args.backup_root, mode=0o700, exist_ok=True)
        backup = tempfile.mkdtemp(prefix="%s-cli-release-" % stamp, dir=args.backup_root)
        os.chmod(backup, 0o700)
        shutil.copy2(args.config, os.path.join(backup, os.path.basename(args.config)))
        result["backup"] = backup
        tmp = write_like(args.config, new, args.config)
        installed = False
        try:
            check = as_service([binary, "--validate-config", "--config", tmp, "--config-overlay", args.overlay],
                               env, uid, gid, 120)
            if check.returncode != 0:
                raise Refused("the running coordinator binary rejects the edited config (--validate-config)")
            install(tmp, args.config)
            installed = True
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
        before = None
        try:
            before = healthz(args.healthz)
            if args.privacy_setup:
                check_live(args, restart(args, pid))
            else:
                reload_until(args, pid, lambda health: live_and_applied(args, health))
        except Exception as exc:
            if not installed:
                raise
            with open(args.config, "rb") as f:
                changed = f.read() == new
            if not changed:
                raise
            install(write_like(args.config, original, args.config), args.config)
            if before is None:
                # The new bytes were installed and nothing was signaled.
                # Restoring the file puts the process and the disk back together.
                raise
            try:
                if args.privacy_setup:
                    subprocess.run(["systemctl", "restart", args.unit], check=True, timeout=120, capture_output=True)
                    same_policy(healthz(args.healthz), before)
                else:
                    reload_until(args, pid, lambda health: same_policy(health, before))
            except Exception as recovery_exc:
                try:
                    same_policy(healthz(args.healthz), before)
                except Exception as still:
                    raise Refused(
                        "the reload was refused (%s); the original config is on disk but /healthz was not restored (%s)"
                        % (exc, still)) from exc
                raise Refused(
                    "the reload was refused (%s); the original config is on disk and /healthz matches that snapshot, but recovery failed (%s)"
                    % (exc, recovery_exc)) from exc
            raise
        result["restarted" if args.privacy_setup else "reloaded"] = True
        print(json.dumps(result, sort_keys=True))


# --- compute-integrity private corpus (SPEC-036 FR-20) -----------------------
#
# Used by scripts/ops/pearl-runtime.sh PEARL_RUNTIME_TASK=compute-integrity-enable
# and scripts/compute-integrity-corpus.py. Nothing here prints corpus content.

# The coordinator's ParseCorpus (internal/computeintegrity/scoring_corpus.go):
# a version and a non-empty prompt list, each prompt a non-blank system and
# user message of at most 2 KiB of UTF-8. This copy is stricter (exact keys,
# no duplicate keys, no lone surrogates), so what it accepts the coordinator
# accepts; internal/computeintegrity/testdata/corpus_parse_cases.json pins both.
CORPUS_MAX_MESSAGE_BYTES = 2 * 1024
# Transport bound for the ops tooling, not a coordinator rule.
CORPUS_MAX_BYTES = 4 * 1024 * 1024
CI_EVENTS = ("compute_integrity_corpus_loaded", "compute_integrity_corpus_invalid",
             "compute_integrity_private_corpus_missing", "compute_integrity_scoring_started")


def parse_corpus(raw):
    """(version, prompt count) of a valid corpus document; Refused otherwise.
    Reasons never quote the document."""
    if len(raw) > CORPUS_MAX_BYTES:
        raise Refused("corpus is larger than %d bytes" % CORPUS_MAX_BYTES)

    def pairs(items):
        keys = [k for k, _ in items]
        if len(set(keys)) != len(keys):
            raise Refused("corpus has a duplicate JSON key")
        return dict(items)

    try:
        doc = json.loads(raw.decode("utf-8", errors="strict"), object_pairs_hook=pairs)
    except (UnicodeDecodeError, ValueError):
        raise Refused("corpus is not UTF-8 JSON")
    if not isinstance(doc, dict) or set(doc) != {"version", "prompts"}:
        raise Refused("corpus must be an object with exactly the keys version and prompts")
    version, prompts = doc["version"], doc["prompts"]
    if not isinstance(version, str) or not version.strip() or not isinstance(prompts, list) or not prompts:
        raise Refused("corpus version and prompts are required")
    for i, p in enumerate(prompts):
        if not isinstance(p, dict) or set(p) != {"system", "user"}:
            raise Refused("corpus prompt %d must have exactly the keys system and user" % i)
        for msg in (p["system"], p["user"]):
            if not isinstance(msg, str) or not msg.strip():
                raise Refused("corpus prompt %d has an empty message" % i)
            try:
                size = len(msg.encode("utf-8", errors="strict"))
            except UnicodeEncodeError:
                raise Refused("corpus prompt %d is not UTF-8" % i)
            if size > CORPUS_MAX_MESSAGE_BYTES:
                raise Refused("corpus prompt %d has a message over %d bytes" % (i, CORPUS_MAX_MESSAGE_BYTES))
    return version, len(prompts)


def validate_corpus_file(path):
    st = os.lstat(path)
    if not os.path.isfile(path) or os.path.islink(path):
        raise Refused("corpus is not a regular file")
    if st.st_size > CORPUS_MAX_BYTES:
        raise Refused("corpus is larger than %d bytes" % CORPUS_MAX_BYTES)
    with open(path, "rb") as f:
        raw = f.read(CORPUS_MAX_BYTES + 1)
    _, count = parse_corpus(raw)
    return {"prompts": count, "bytes": len(raw), "sha256": hashlib.sha256(raw).hexdigest(),
            "private": st.st_mode & 0o7777 == 0o600}


def load_effective(args):
    import yaml

    with open(args.config) as f:
        base = yaml.safe_load(f) or {}
    with open(args.overlay) as f:
        overlay = yaml.safe_load(f) or {}
    if not isinstance(base, dict) or not isinstance(overlay, dict):
        raise Refused("coordinator.yaml and the overlay must be YAML mappings")
    return base, overlay


def ci_scoring(doc):
    ci = doc.get("compute_integrity")
    if ci is None:
        return {}
    if not isinstance(ci, dict) or not isinstance(ci.get("scoring", {}) or {}, dict):
        raise Refused("compute_integrity must be a mapping with a scoring mapping")
    return ci.get("scoring") or {}


def invocation_events(unit, names):
    """Events named in names that the current coordinator invocation logged."""
    inv = subprocess.run(["systemctl", "show", "-p", "InvocationID", "--value", unit],
                         capture_output=True, text=True, timeout=15).stdout.strip()
    if not re.match(r"^[0-9a-f]{32}$", inv):
        raise Refused("cannot read the coordinator's invocation id")
    proc = subprocess.run(["journalctl", "_SYSTEMD_INVOCATION_ID=" + inv, "--no-pager", "-o", "cat"],
                          capture_output=True, text=True, timeout=60)
    if proc.returncode != 0:
        raise Refused("cannot read the coordinator's journal")
    found = []
    for line in proc.stdout.splitlines():
        if not any(n in line for n in names):
            continue
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if isinstance(event, dict) and event.get("event") in names:
            found.append(event)
    return found


def ci_journal(unit):
    """What the running coordinator logged about compute-integrity scoring."""
    out = {"scoring_started": None, "scoring_enabled": None, "corpus_loaded_prompts": None,
           "corpus_loaded_version": None, "corpus_invalid": False, "private_corpus_missing": False}
    for e in invocation_events(unit, CI_EVENTS):
        name = e.get("event")
        if name == "compute_integrity_scoring_started":
            out["scoring_started"] = True
            out["scoring_enabled"] = e.get("enabled") is True
        elif name == "compute_integrity_corpus_loaded":
            prompts = e.get("prompts")
            out["corpus_loaded_prompts"] = prompts if isinstance(prompts, int) else None
            out["corpus_loaded_version"] = e.get("version") if isinstance(e.get("version"), str) else None
        elif name == "compute_integrity_corpus_invalid":
            out["corpus_invalid"] = True
        elif name == "compute_integrity_private_corpus_missing":
            out["private_corpus_missing"] = True
    return out


def file_sha256(path):
    if not os.path.isfile(path) or os.path.islink(path):
        return None
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def ci_facts(args):
    # The files read must be the ones the running coordinator was started with.
    _, _, _, _, gid = running(args)
    base, overlay = load_effective(args)
    b, o = ci_scoring(base), ci_scoring(overlay)
    enabled = o.get("enabled", b.get("enabled", True))
    j = ci_journal(args.unit)
    facts = {
        "effective_corpus_path": str(o.get("corpus_path", b.get("corpus_path", "")) or ""),
        "overlay_corpus_path": str(o.get("corpus_path", "") or ""),
        "overlay_sets_compute_integrity": "compute_integrity" in overlay,
        "kill_switch": enabled is False,
        "installed_sha256": file_sha256(args.ci_corpus),
        # The running process loaded the corpus now installed (prompt count
        # and version); the version itself is never printed.
        "loaded_matches_installed": installed_matches(args.ci_corpus, args.unit, j),
        "installed_mode_ok": installed_mode_ok(args.ci_corpus, gid),
        "scoring_enabled": j["scoring_enabled"],
        "corpus_loaded_prompts": j["corpus_loaded_prompts"],
        "corpus_invalid": j["corpus_invalid"],
        "private_corpus_missing": j["private_corpus_missing"],
    }
    print(json.dumps(facts, sort_keys=True))


def main_start(unit):
    """Unix second the unit's current main process started, or None."""
    out = subprocess.run(["systemctl", "show", "--timestamp=unix", "-p", "ExecMainStartTimestamp", "--value", unit],
                         capture_output=True, text=True, timeout=15).stdout.strip()
    m = re.match(r"^@([0-9]+)$", out)
    return int(m.group(1)) if m else None


def installed_matches(path, unit, j):
    """The running process loaded the corpus installed now: the file has not
    changed since the process started (the coordinator reads it once at
    start; the journal carries no content hash) and its version and prompt
    count are the ones the process logged."""
    if not os.path.isfile(path) or os.path.islink(path):
        return False
    start = main_start(unit)
    try:
        if start is None or int(os.lstat(path).st_ctime) >= start:
            return False
        with open(path, "rb") as f:
            version, prompts = parse_corpus(f.read(CORPUS_MAX_BYTES + 1))
    except (OSError, Refused):
        return False
    return j["corpus_loaded_prompts"] == prompts and j["corpus_loaded_version"] == version


def installed_mode_ok(path, gid):
    """Root-owned (this process), the coordinator's group, exactly 0640."""
    try:
        st = os.lstat(path)
    except OSError:
        return False
    return os.path.isfile(path) and not os.path.islink(path) and st.st_uid == os.geteuid() \
        and st.st_gid == gid and st.st_mode & 0o7777 == 0o640


def safe_parent(path):
    """The directory a root process writes the corpus into, and every
    ancestor of its resolved path, is owned by root or this process's user
    and not writable by group or others (sticky directories excepted)."""
    cur = os.path.realpath(os.path.dirname(path))
    while True:
        st = os.lstat(cur)
        if st.st_uid not in (0, os.geteuid()) or (st.st_mode & 0o022 and not st.st_mode & 0o1000):
            raise Refused("%s must be owned by root and not writable by group or others" % cur)
        if cur == os.path.dirname(cur):
            return
        cur = os.path.dirname(cur)


def ci_overlay_plan(text, overlay, corpus_path):
    """New overlay text adding compute_integrity.scoring.corpus_path, or the
    same text when it is already set. Nothing else in the overlay changes."""
    import yaml

    if "compute_integrity" in overlay:
        if ci_scoring(overlay).get("corpus_path") == corpus_path:
            return text
        raise Refused("the overlay already sets compute_integrity; reconcile it first")
    if text.strip() and not isinstance(yaml.safe_load(text), (dict, type(None))):
        raise Refused("the overlay is not a YAML mapping")
    if text.strip().startswith("{"):
        raise Refused("the overlay is a flow mapping; refusing to append to it")
    sep = "" if not text or text.endswith("\n") else "\n"
    new = text + sep + "compute_integrity:\n  scoring:\n    corpus_path: %s\n" % corpus_path
    want = dict(overlay)
    want["compute_integrity"] = {"scoring": {"corpus_path": corpus_path}}
    if (yaml.safe_load(new) or {}) != want:
        raise Refused("the overlay edit did not produce exactly the intended YAML change")
    return new


def ci_loaded(j, prompts, version):
    return bool(j["scoring_enabled"]) and not j["corpus_invalid"] and \
        j["corpus_loaded_prompts"] == prompts and j["corpus_loaded_version"] == version


def ci_live(args, prompts, version):
    """The restarted coordinator loaded this corpus and scheduling is on."""
    deadline = time.monotonic() + 60
    while True:
        j = ci_journal(args.unit)
        if j["corpus_invalid"]:
            raise Refused("the coordinator logged compute_integrity_corpus_invalid; scheduling stays off")
        if j["scoring_started"]:
            if ci_loaded(j, prompts, version):
                return
            raise Refused("the coordinator started scoring without this corpus (enabled=%s prompts=%s)"
                          % (j["scoring_enabled"], j["corpus_loaded_prompts"]))
        if time.monotonic() > deadline:
            raise Refused("the coordinator did not log compute_integrity_scoring_started within 60 s")
        time.sleep(1)


def write_corpus(path, data, gid, uid=None, mode=0o640, prefix=".compute-integrity-corpus-"):
    """Install the corpus root-owned (this process), group = the coordinator's
    group, mode 0640: the coordinator runs as its own user and must read it.
    A rollback passes the replaced file's own owner, group and mode."""
    fd, tmp = tempfile.mkstemp(prefix=prefix, dir=os.path.dirname(path))
    try:
        os.fchown(fd, os.geteuid() if uid is None else uid, gid)
        os.fchmod(fd, mode)
        view = memoryview(data)
        while view:
            view = view[os.write(fd, view):]
        os.fsync(fd)
    finally:
        os.close(fd)
    try:
        install(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def read_staged(args):
    """The corpus the ops entry point staged root-only next to the target."""
    st = os.lstat(args.ci_staged)
    if not os.path.isfile(args.ci_staged) or os.path.islink(args.ci_staged) or st.st_uid != os.geteuid() \
            or st.st_mode & 0o077 or st.st_size > CORPUS_MAX_BYTES:
        raise Refused("the staged corpus must be a private regular file owned by this user")
    with open(args.ci_staged, "rb") as f:
        raw = f.read(CORPUS_MAX_BYTES + 1)
    if hashlib.sha256(raw).hexdigest() != args.ci_sha256:
        raise Refused("the staged corpus differs from the validated local corpus")
    version, prompts = parse_corpus(raw)
    return raw, version, prompts


def apply_compute_integrity(args):
    dest = args.ci_corpus
    if not re.match(r"^/[A-Za-z0-9._/-]+$", dest) or os.path.dirname(args.ci_staged) != os.path.dirname(dest):
        raise Refused("the corpus path must be absolute and the staged copy must sit next to it")
    try:
        with guard(args):
            raw, version, prompts = read_staged(args)
            safe_parent(dest)
            pid, binary, env, uid, gid = running(args)
            base, overlay = load_effective(args)
            if ci_scoring(overlay).get("enabled", ci_scoring(base).get("enabled", True)) is False:
                raise Refused("compute_integrity.scoring.enabled is false (the kill switch); reconcile it first")
            if os.path.lexists(dest) and (os.path.islink(dest) or not os.path.isfile(dest)):
                raise Refused("%s exists and is not a regular file" % dest)
            with open(args.overlay, "rb") as f:
                original_overlay = f.read()
            new_overlay = ci_overlay_plan(original_overlay.decode(), overlay, dest).encode()
            original_corpus = None
            if os.path.exists(dest):
                st = os.lstat(dest)
                with open(dest, "rb") as f:
                    original_corpus = (f.read(), st.st_uid, st.st_gid, st.st_mode & 0o7777)
            result = {"changed": new_overlay != original_overlay or original_corpus is None
                      or original_corpus[0] != raw,
                      "prompts": prompts, "corpus_path": dest}
            if not result["changed"] and (original_corpus[1:] == (os.geteuid(), gid, 0o640)) and applied(args) and ci_loaded(ci_journal(args.unit), prompts, version):
                # Disk holds the requested state and the running coordinator
                # loaded exactly it. Otherwise a validated restart loads it.
                print(json.dumps(result, sort_keys=True))
                return
            stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            tmp = None
            if new_overlay != original_overlay:
                os.makedirs(args.backup_root, mode=0o700, exist_ok=True)
                backup = tempfile.mkdtemp(prefix="%s-compute-integrity-" % stamp, dir=args.backup_root)
                os.chmod(backup, 0o700)
                shutil.copy2(args.overlay, os.path.join(backup, os.path.basename(args.overlay)))
                result["backup"] = backup
                tmp = write_like(args.overlay, new_overlay, args.overlay)
            try:
                check = as_service([binary, "--validate-config", "--config", args.config,
                                    "--config-overlay", tmp or args.overlay], env, uid, gid, 120)
                if check.returncode != 0:
                    raise Refused("the running coordinator binary rejects the edited overlay (--validate-config)")
                write_corpus(dest, raw, gid)
                test = shutil.which("test") or "/usr/bin/test"
                if as_service([test, "-r", dest], env, uid, gid, 15).returncode != 0:
                    raise Refused("the coordinator user cannot read %s" % dest)
                if tmp:
                    install(tmp, args.overlay)
            except Exception:
                # Before any restart: put the overlay back if it was already
                # replaced (a failure after the rename), then the corpus.
                with open(args.overlay, "rb") as f:
                    replaced = f.read() == new_overlay
                if tmp and new_overlay != original_overlay and replaced:
                    install(write_like(args.overlay, original_overlay, args.overlay), args.overlay)
                restore_corpus(dest, raw, original_corpus, gid)
                raise
            finally:
                if tmp and os.path.exists(tmp):
                    os.unlink(tmp)
            try:
                # The unchanged-since-start check works in whole seconds.
                time.sleep(1.1)
                restart(args, pid)
                ci_live(args, prompts, version)
            except Exception:
                with open(args.overlay, "rb") as f:
                    ours = f.read() == new_overlay
                if ours:
                    if new_overlay != original_overlay:
                        install(write_like(args.overlay, original_overlay, args.overlay), args.overlay)
                    restore_corpus(dest, raw, original_corpus, gid)
                    back = subprocess.run(["systemctl", "restart", args.unit], timeout=120, capture_output=True)
                    if back.returncode != 0:
                        raise Refused("the rollback restart failed; the overlay and corpus are restored on disk "
                                      "but not proven live: check the coordinator now")
                    healthz(args.healthz)
                    deadline = time.monotonic() + 30
                    while not applied(args):
                        if time.monotonic() > deadline:
                            raise Refused("after the rollback restart the coordinator did not log the restored "
                                          "config as its boot config: check the coordinator now")
                        time.sleep(1)
                    result["restored"] = True
                raise
            result["restarted"] = True
            print(json.dumps(result, sort_keys=True))
    finally:
        if os.path.lexists(args.ci_staged):
            os.unlink(args.ci_staged)


def restore_corpus(dest, ours, original, gid, prefix=".compute-integrity-corpus-"):
    """Put back the corpus file this run replaced, if it still holds ours."""
    if not os.path.isfile(dest) or os.path.islink(dest):
        return
    with open(dest, "rb") as f:
        if f.read() != ours:
            return
    if original is None:
        os.unlink(dest)
    else:
        data, uid, ogid, mode = original
        write_corpus(dest, data, ogid, uid=uid, mode=mode, prefix=prefix)


# --- native-vision qualification (#2016) -------------------------------------
#
# Used by scripts/ops/pearl-runtime.sh PEARL_RUNTIME_TASK=vision-qualification.
# The record names a provider, so it never enters this public repository and
# nothing here prints its values: only field names and the entry's sha256.

# routing.vision_qualifications[] (internal/config/config.go
# VisionQualificationConfig and its Validate rules). This copy is stricter
# (exact keys, types, lowercase sha256 hex for every digest the provider
# reports as one, the snapshot-manifest hash algorithm, printable ASCII), so
# what it accepts the coordinator accepts.
VQ_INT_FIELDS = ("ram_gb", "max_context_tokens", "max_concurrency")
VQ_HEX_FIELDS = ("model_hash", "weights_manifest_sha256", "processor_digest", "qualification_digest")
VQ_FIELDS = frozenset(("provider_id", "binary_version", "hardware_chip", "model_id", "model_hash_algorithm",
                       "runtime", "runtime_revision", "media_profile") + VQ_INT_FIELDS + VQ_HEX_FIELDS)
VQ_FIXED = {"model_id": "mlx-community/Qwen2-VL-2B-Instruct-4bit", "runtime": "mlx_cache",
            "media_profile": "qwen2vl-inline-v1", "model_hash_algorithm": "macprovider.snapshot-manifest.v1"}
VQ_MAX_BYTES = 64 * 1024
LOWER_HEX64 = re.compile(r"^[0-9a-f]{64}$")
PRINTABLE = re.compile(r"^[\x21-\x7e](?:[\x20-\x7e]*[\x21-\x7e])?$")


def vq_validate(entry):
    """The entry as a plain dict; Refused naming only the field otherwise."""
    if not isinstance(entry, dict) or set(entry) != VQ_FIELDS:
        names = set(entry) if isinstance(entry, dict) else set()
        raise Refused("the record must be a mapping with exactly the %d routing.vision_qualifications fields "
                      "(missing: %s; unknown: %d)" % (len(VQ_FIELDS), ", ".join(sorted(VQ_FIELDS - names)) or "none",
                                                      len(names - VQ_FIELDS)))
    for key in sorted(entry):
        value = entry[key]
        if key in VQ_INT_FIELDS:
            # Go int on Pearl's amd64 coordinator: int64.
            if type(value) is not int or not 0 < value <= INT64_MAX:
                raise Refused("%s must be a positive integer" % key)
        elif not isinstance(value, str) or not PRINTABLE.match(value) or len(value) > 256:
            raise Refused("%s must be a non-blank printable ASCII string of at most 256 bytes" % key)
        elif key in VQ_HEX_FIELDS and not LOWER_HEX64.match(value):
            raise Refused("%s must be a lowercase sha256 hex digest" % key)
        elif key in VQ_FIXED and value != VQ_FIXED[key]:
            raise Refused("%s must be %s (the qualified qwen2vl-inline-v1 runtime tuple)" % (key, VQ_FIXED[key]))
    return dict(entry)


def vq_canonical(entry):
    return json.dumps(entry, sort_keys=True, separators=(",", ":")).encode()


def vq_digest(entry):
    return hashlib.sha256(vq_canonical(entry)).hexdigest()


def vq_parse(raw):
    """A validated entry from JSON (or YAML) bytes."""
    if len(raw) > VQ_MAX_BYTES:
        raise Refused("the record is larger than %d bytes" % VQ_MAX_BYTES)

    def pairs(items):
        keys = [k for k, _ in items]
        if len(set(keys)) != len(keys):
            raise Refused("the record has a duplicate key")
        return dict(items)

    try:
        text = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        raise Refused("the record is not UTF-8")
    try:
        doc = json.loads(text, object_pairs_hook=pairs)
    except ValueError:
        import yaml

        class Strict(yaml.SafeLoader):
            pass

        def mapping(loader, node):
            keys = [loader.construct_object(k) for k, _ in node.value]
            if len(set(map(str, keys))) != len(keys):
                raise Refused("the record has a duplicate key")
            return loader.construct_mapping(node)

        Strict.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, mapping)
        try:
            doc = yaml.load(text, Loader=Strict)
        except yaml.YAMLError:
            raise Refused("the record is neither JSON nor YAML")
    return vq_validate(doc)


def read_private_record(path, max_bytes, what):
    """PATH's bytes, checked on the descriptors actually read (no check-then-
    reopen): its directory is owned by this user or root and not writable by
    group or others; the file is opened without following a symlink and must
    be a regular single-link file owned by this user, mode exactly 0600, at
    most max_bytes."""
    parent, name = os.path.split(os.path.abspath(path))
    dfd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC)
    try:
        dst = os.fstat(dfd)
        if dst.st_uid not in (0, os.geteuid()) or dst.st_mode & 0o022:
            raise Refused("the %s's directory must be owned by this user or root and not writable by group or others"
                          % what)
        try:
            fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK, dir_fd=dfd)
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                raise Refused("the %s is a symlink" % what)
            raise
    finally:
        os.close(dfd)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            raise Refused("the %s must be a regular file with one link" % what)
        if st.st_uid != os.geteuid():
            raise Refused("the %s must be owned by this user" % what)
        if stat.S_IMODE(st.st_mode) != 0o600:
            raise Refused("the %s must be mode 0600 (chmod 600 it)" % what)
        if st.st_size > max_bytes:
            raise Refused("the %s is larger than %d bytes" % (what, max_bytes))
        chunks, total = [], 0
        while total <= max_bytes:
            chunk = os.read(fd, max_bytes + 1 - total)
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        return b"".join(chunks)
    finally:
        os.close(fd)


def validate_vq_file(path, out=None):
    entry = vq_parse(read_private_record(path, VQ_MAX_BYTES, "qualification record"))
    if out:
        fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(vq_canonical(entry))
    return {"fields": len(entry), "entry_sha256": vq_digest(entry)}


def vq_entries(doc):
    """routing.vision_qualifications of one YAML document: None when absent."""
    routing = doc.get("routing")
    if routing is None:
        return None
    if not isinstance(routing, dict):
        raise Refused("routing must be a mapping")
    if "vision_qualifications" not in routing:
        return None
    if not isinstance(routing["vision_qualifications"], (list, type(None))):
        raise Refused("routing.vision_qualifications must be a list")
    return routing["vision_qualifications"] or []


def vq_overlay_plan(text, overlay, entry):
    """New overlay text setting routing.vision_qualifications to [entry], or
    the same text when it already is exactly that. Nothing else changes; an
    existing routing mapping keeps its keys (the coordinator merges nested
    overlay mappings and replaces lists)."""
    import yaml

    if text.strip() and not isinstance(yaml.safe_load(text), (dict, type(None))):
        raise Refused("the overlay is not a YAML mapping")
    if text.strip().startswith("{"):
        raise Refused("the overlay is a flow mapping; refusing to edit it")
    routing = overlay.get("routing", None)
    if "routing" in overlay and not isinstance(routing, dict):
        raise Refused("the overlay's routing is not a block mapping; reconcile it first")
    existing = vq_entries(overlay)
    if existing is not None:
        if existing == [entry]:
            return text
        raise Refused("the overlay already sets a different routing.vision_qualifications (%d entries); reconcile it first"
                      % len(existing))
    items = ["%s: %s" % (k, entry[k] if k in VQ_INT_FIELDS else json.dumps(entry[k])) for k in sorted(entry)]
    if routing is None:
        sep = "" if not text or text.endswith("\n") else "\n"
        new = text + sep + "routing:\n  vision_qualifications:\n" + \
            "".join(("  - " if i == 0 else "    ") + s + "\n" for i, s in enumerate(items))
    else:
        # Insert as the first key of the one top-level block-style routing
        # mapping, at the indentation of its existing keys.
        start, end = block(text, r"^routing:[ \t]*(#.*)?$")
        first = next((line for line in text[start:end].splitlines()
                      if line.strip() and not line.strip().startswith("#")), None)
        if first is None:
            raise Refused("the overlay's routing block is empty")
        ind = " " * (len(first) - len(first.lstrip(" ")))
        new = text[:start] + "%svision_qualifications:\n" % ind + \
            "".join("%s%s%s\n" % (ind, "- " if i == 0 else "  ", s) for i, s in enumerate(items)) + text[start:]
    want = copy.deepcopy(overlay)
    want.setdefault("routing", {})["vision_qualifications"] = [entry]
    if (yaml.safe_load(new) or {}) != want:
        raise Refused("the overlay edit did not produce exactly the intended YAML change")
    return new


def vq_overlay_state(entries):
    """Digests of the overlay's entries ("invalid" for one the record rules
    reject) and whether every entry passes them (None when the key is absent).
    The first rejection names a field only, never a value."""
    if entries is None:
        return {"overlay_entries_sha256": None, "overlay_entries_valid": None, "overlay_invalid_reason": None}
    digests, reason = [], None
    for e in entries:
        try:
            digests.append(vq_digest(vq_validate(e)))
        except Refused as exc:
            digests.append("invalid")
            reason = reason or str(exc)
    return {"overlay_entries_sha256": digests, "overlay_entries_valid": reason is None,
            "overlay_invalid_reason": reason}


def vq_facts(args):
    # The files read must be the ones the running coordinator was started with.
    running(args)
    base, overlay = load_effective(args)
    facts = {
        "overlay_sets_routing": "routing" in overlay,
        "base_entries": len(vq_entries(base) or []),
        # The running coordinator booted with exactly the files on disk.
        "applied": applied(args),
    }
    facts.update(vq_overlay_state(vq_entries(overlay)))
    print(json.dumps(facts, sort_keys=True))


def read_vq_staged(args):
    """The canonical record the ops entry point staged root-only."""
    raw = read_private_record(args.vq_staged, VQ_MAX_BYTES, "staged record")
    entry = vq_parse(raw)
    if vq_digest(entry) != args.vq_sha256 or raw != vq_canonical(entry):
        raise Refused("the staged record differs from the validated local record")
    return entry


def recovery_restart(args, on_disk):
    """After a failed restart: one more bounded restart of the files now on
    disk (ON_DISK says what they hold), then /healthz and the new invocation
    must log those files as its boot config. Any failure is a Refused that
    says the live state is unproven."""
    unproven = "%s but the coordinator is not proven live on it: check the coordinator and run status now" % on_disk
    try:
        back = subprocess.run(["systemctl", "restart", args.unit], timeout=120, capture_output=True).returncode
    except subprocess.TimeoutExpired:
        back = None
    except Exception as exc:
        raise Refused("the recovery restart failed (%s); %s" % (failure(exc), unproven))
    if back != 0:
        raise Refused("the recovery restart failed; %s" % unproven)
    try:
        healthz(args.healthz)
        deadline = time.monotonic() + 30
        while not applied(args):
            if time.monotonic() > deadline:
                raise Refused("the new invocation did not log the on-disk config as its boot config")
            time.sleep(1)
    except Exception as exc:
        raise Refused("after the recovery restart %s; %s" % (failure(exc), unproven))


def failure(exc):
    """A restart failure for an operator message: Refused text names no
    secret; anything else is reported by type only."""
    return str(exc) if isinstance(exc, Refused) else type(exc).__name__


def vq_rollback(args, original, new, backup, exc):
    """The overlay install or the restart failed after the edited bytes may
    have landed. Put the original bytes back, prove they are on disk, then
    restart onto them and prove the boot config. Always raises Refused.

    Compare-and-swap: only bytes this task wrote (or the original) are
    replaced; any other content is a concurrent change and is preserved."""
    try:
        with open(args.overlay, "rb") as f:
            current = f.read()
        if current not in (original, new):
            raise Refused("the overlay changed under the task (neither the original nor the installed bytes); "
                          "it was left as found and needs manual reconciliation")
        if current != original:
            tmp = write_like(args.overlay, original, args.overlay)
            try:
                install(tmp, args.overlay)
            finally:
                if os.path.lexists(tmp):
                    os.unlink(tmp)
        with open(args.overlay, "rb") as f:
            if f.read() != original:
                raise Refused("the overlay on disk is not the original bytes")
    except Exception as rexc:
        raise Refused("the overlay install or restart failed (%s) and restoring the original overlay failed (%s): "
                      "the overlay on disk and the running coordinator config are UNPROVEN; compare %s with the "
                      "backup in %s, then check the coordinator and run status now"
                      % (failure(exc), failure(rexc), args.overlay, backup))
    recovery_restart(args, "the original overlay is restored on disk (bytes verified)")
    raise Refused("the overlay install or restart failed (%s); the original overlay is restored (bytes verified) and "
                  "a recovery restart brought the coordinator back on it (/healthz answered, boot config verified)"
                  % failure(exc))


def apply_vision_qualification(args):
    if os.path.dirname(args.vq_staged) != os.path.dirname(args.overlay):
        raise Refused("the staged record must sit next to the overlay")
    try:
        with guard(args):
            entry = read_vq_staged(args)
            pid, binary, env, uid, gid = running(args)
            _, overlay = load_effective(args)
            with open(args.overlay, "rb") as f:
                original = f.read()
            new = vq_overlay_plan(original.decode(), overlay, entry).encode()
            result = {"changed": new != original, "entry_sha256": args.vq_sha256}
            if new == original:
                # The overlay already holds the entry. Done only when the
                # running coordinator booted with these bytes; otherwise a
                # validated restart loads them.
                if applied(args):
                    print(json.dumps(result, sort_keys=True))
                    return
                check = as_service([binary, "--validate-config", "--config", args.config,
                                    "--config-overlay", args.overlay], env, uid, gid, 120)
                if check.returncode != 0:
                    raise Refused("the running coordinator binary rejects the on-disk overlay (--validate-config)")
                try:
                    restart(args, pid)
                except Exception as exc:
                    # Nothing to restore: the overlay is unchanged. Bring the
                    # coordinator back on it and prove that, then report.
                    recovery_restart(args, "the overlay is unchanged on disk")
                    raise Refused("the restart failed (%s); a recovery restart brought the coordinator back on the "
                                  "unchanged overlay (/healthz answered, boot config verified): run status"
                                  % failure(exc))
                result["restarted"] = True
                result["recovered_unapplied_config"] = True
                print(json.dumps(result, sort_keys=True))
                return
            stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            os.makedirs(args.backup_root, mode=0o700, exist_ok=True)
            backup = tempfile.mkdtemp(prefix="%s-vision-qualification-" % stamp, dir=args.backup_root)
            os.chmod(backup, 0o700)
            shutil.copy2(args.overlay, os.path.join(backup, os.path.basename(args.overlay)))
            result["backup"] = backup
            tmp = write_like(args.overlay, new, args.overlay)
            try:
                check = as_service([binary, "--validate-config", "--config", args.config,
                                    "--config-overlay", tmp], env, uid, gid, 120)
                if check.returncode != 0:
                    raise Refused("the running coordinator binary rejects the edited overlay (--validate-config)")
                # From here the edited bytes may be on disk: any failure,
                # including one after os.replace, restores and proves.
                try:
                    install(tmp, args.overlay)
                    restart(args, pid)
                except Exception as exc:
                    vq_rollback(args, original, new, backup, exc)
            finally:
                if os.path.lexists(tmp):
                    os.unlink(tmp)
            result["restarted"] = True
            print(json.dumps(result, sort_keys=True))
    finally:
        if os.path.lexists(args.vq_staged):
            os.unlink(args.vq_staged)


# --- compute-integrity reference operators (SPEC-036 FR-26, #1644) ------------
#
# Used by scripts/ops/pearl-runtime.sh
# PEARL_RUNTIME_TASK=compute-integrity-reference-operators. An operator key can
# name a provider, so nothing here prints the keys: only their count and the
# sha256 of the canonical list.

RO_KEY = "reference_operators"
# internal/config/compute_integrity.go validReferenceOperator: a positive
# int64 in canonical decimal, or internal/providerid's provider id grammar.
RO_GITHUB = re.compile(r"[1-9][0-9]{0,18}")
RO_PROVIDER = re.compile(r"[a-zA-Z0-9_.-]{1,64}")


def ro_valid_key(op):
    """internal/config/compute_integrity.go validReferenceOperator."""
    if not isinstance(op, str):
        return False
    if op.startswith("github:"):
        uid = op[len("github:"):]
        return RO_GITHUB.fullmatch(uid) is not None and int(uid) <= INT64_MAX
    if op.startswith("provider:"):
        return RO_PROVIDER.fullmatch(op[len("provider:"):]) is not None
    return False


def ro_validate(ops):
    """The coordinator's compute_integrity.scoring.reference_operators rules,
    plus at least one key (this task sets the list; it never empties it)."""
    if not isinstance(ops, list) or not ops:
        raise Refused("reference_operators must be a non-empty list")
    for op in ops:
        if not ro_valid_key(op):
            raise Refused("reference_operators entries must be github:<user id> or provider:<provider id>")
    if len(set(ops)) != len(ops):
        raise Refused("reference_operators has a duplicate entry")
    return ops


def ro_parse_arg(raw):
    """Comma- or whitespace-separated keys, in order."""
    return ro_validate([op for op in re.split(r"[,\s]+", raw) if op])


def ro_canonical(ops):
    return json.dumps(ops, separators=(",", ":")).encode()


def ro_digest(ops):
    return hashlib.sha256(ro_canonical(ops)).hexdigest()


def ro_entries(doc):
    """compute_integrity.scoring.reference_operators of one document: None
    when absent, [] for null, otherwise the value as written (possibly not a
    list)."""
    s = ci_scoring(doc)
    if RO_KEY not in s:
        return None
    return [] if s[RO_KEY] is None else s[RO_KEY]


def ro_entries_valid(entries):
    """An empty list (or null) is valid: the coordinator accepts it and it
    names no reference scorer. Anything else must pass ro_validate."""
    if entries == []:
        return True
    try:
        ro_validate(entries)
        return True
    except Refused:
        return False


def ro_prune_plan(text, overlay):
    """New overlay text without compute_integrity.scoring.reference_operators,
    dropping a scoring or compute_integrity mapping it leaves empty (an empty
    overlay mapping would reach the coordinator as null), or the same text
    when the key is absent. A reparse proves it."""
    import yaml

    if text.strip() and not isinstance(yaml.safe_load(text), (dict, type(None))):
        raise Refused("the overlay is not a YAML mapping")
    if text.strip().startswith("{"):
        raise Refused("the overlay is a flow mapping; refusing to edit it")
    if ro_entries(overlay) is None:
        return text
    if not text.endswith("\n"):
        text += "\n"
    ci_start, ci_end = block(text, r"^compute_integrity:[ \t]*(#.*)?$")
    span, _ = ro_child(text, ci_start, ci_end, "scoring")
    if span is None or not re.match(r"^ *scoring:[ \t]*(#.*)?\n", text[span[0]:span[1]]):
        raise Refused("the overlay's compute_integrity.scoring is not a block mapping; reconcile it first")
    s_start = text.index("\n", span[0]) + 1
    key_span, _ = ro_child(text, s_start, span[1], RO_KEY)
    want = copy.deepcopy(overlay)
    del want["compute_integrity"]["scoring"][RO_KEY]
    if want["compute_integrity"]["scoring"]:
        new = text[:key_span[0]] + text[key_span[1]:]
    else:
        del want["compute_integrity"]["scoring"]
        if want["compute_integrity"]:
            new = text[:span[0]] + text[span[1]:]
        else:
            del want["compute_integrity"]
            header = re.search(r"^compute_integrity:[ \t]*(#.*)?$", text, re.M).start()
            new = text[:header] + text[ci_end:]
    if (yaml.safe_load(new) or {}) != want:
        raise Refused("the overlay edit did not produce exactly the intended YAML change")
    return new


def ro_render(ops):
    # JSON strings are YAML double-quoted scalars; the reparse check proves it.
    return "%s: [%s]" % (RO_KEY, ", ".join(json.dumps(op) for op in ops))


def ro_child(text, start, end, key):
    """((line_start, value_end) or None, indent) of the one KEY: line among
    the direct children of the block text[start:end]. A block sequence may sit
    at the key's own indentation."""
    sub = text[start:end]
    lines = list(re.finditer(r"^( *)([^ #\n][^\n]*)$", sub, re.M))
    if not lines:
        raise Refused("an empty mapping block in the overlay; reconcile it first")
    ind = len(lines[0].group(1))
    hits = [m for m in lines if len(m.group(1)) == ind and re.match(r"^%s:(\s|$)" % re.escape(key), m.group(2))]
    if not hits:
        return None, ind
    if len(hits) != 1:
        raise Refused("the overlay sets %s twice" % key)
    m = hits[0]
    pos = start + m.end() + 1
    for line in text[pos:end].splitlines(keepends=True):
        stripped = line.strip()
        lead = len(line) - len(line.lstrip(" "))
        if stripped and not stripped.startswith("#") and lead <= ind and not (lead == ind and stripped.startswith("- ")):
            break
        pos += len(line)
    return (start + m.start(), min(pos, end)), ind


def ro_overlay_plan(text, overlay, ops):
    """New overlay text setting compute_integrity.scoring.reference_operators
    to OPS, or the same text when it already is exactly that. Nothing else in
    the overlay changes; a reparse proves it."""
    import yaml

    if text.strip() and not isinstance(yaml.safe_load(text), (dict, type(None))):
        raise Refused("the overlay is not a YAML mapping")
    if text.strip().startswith("{"):
        raise Refused("the overlay is a flow mapping; refusing to edit it")
    if ro_entries(overlay) == ops:
        return text
    if "compute_integrity" not in overlay:
        sep = "" if not text or text.endswith("\n") else "\n"
        new = text + sep + "compute_integrity:\n  scoring:\n    %s\n" % ro_render(ops)
    else:
        if not text.endswith("\n"):
            text += "\n"
        ci_start, ci_end = block(text, r"^compute_integrity:[ \t]*(#.*)?$")
        span, ind = ro_child(text, ci_start, ci_end, "scoring")
        if span is None:
            new = text[:ci_start] + "%sscoring:\n%s  %s\n" % (" " * ind, " " * ind, ro_render(ops)) + text[ci_start:]
        else:
            if not re.match(r"^ *scoring:[ \t]*(#.*)?\n", text[span[0]:span[1]]):
                raise Refused("the overlay's compute_integrity.scoring is not a block mapping; reconcile it first")
            s_start = text.index("\n", span[0]) + 1
            if s_start >= span[1]:
                raise Refused("the overlay's compute_integrity.scoring block is empty")
            key_span, sind = ro_child(text, s_start, span[1], RO_KEY)
            line = "%s%s\n" % (" " * sind, ro_render(ops))
            if key_span is None:
                new = text[:s_start] + line + text[s_start:]
            else:
                new = text[:key_span[0]] + line + text[key_span[1]:]
    want = copy.deepcopy(overlay)
    ci = want.get("compute_integrity")
    if ci is None:
        want["compute_integrity"] = ci = {}
    if ci.get("scoring") is None:
        ci["scoring"] = {}
    ci["scoring"][RO_KEY] = list(ops)
    if (yaml.safe_load(new) or {}) != want:
        raise Refused("the overlay edit did not produce exactly the intended YAML change")
    return new


def ro_journal(unit):
    """(started, count): whether the running invocation logged
    compute_integrity_scoring_started, and the reference_operators count it
    carried (None from a coordinator that predates the setting)."""
    started, count = False, None
    for e in invocation_events(unit, ("compute_integrity_scoring_started",)):
        n = e.get(RO_KEY)
        started, count = True, n if isinstance(n, int) and not isinstance(n, bool) else None
    return started, count


def ro_journal_count(unit):
    return ro_journal(unit)[1]


def ro_facts(args):
    # The files read must be the ones the running coordinator was started with.
    running(args)
    base, overlay = load_effective(args)
    entries = ro_entries(overlay)
    valid = None if entries is None else ro_entries_valid(entries)
    started, logged = ro_journal(args.unit)
    facts = {
        "overlay_sha256": ro_digest(entries) if valid and entries else None,
        "overlay_count": len(entries) if valid else None,
        "overlay_valid": valid,
        "base_count": ro_base_count(base),
        "applied": applied(args),
        "logged_count": logged,
        # Started without a count: a coordinator older than FR-26.
        "predates_reference_operators": started and logged is None,
    }
    print(json.dumps(facts, sort_keys=True))


def ro_base_count(base):
    entries = ro_entries(base)
    return len(entries) if isinstance(entries, list) else 0


def ro_live(args, count):
    """The restarted coordinator logged exactly COUNT reference operators."""
    deadline = time.monotonic() + 60
    while True:
        started, n = ro_journal(args.unit)
        if n == count:
            return
        if n is not None:
            raise Refused("the restarted coordinator logged %d reference operators, not %d" % (n, count))
        if started:
            raise Refused("the restarted coordinator logged no reference_operators count: it predates "
                          "SPEC-036 FR-26; release the runtime first")
        if time.monotonic() > deadline:
            raise Refused("the restarted coordinator did not log compute_integrity_scoring_started within 60 s")
        time.sleep(1)


def apply_reference_operators(args):
    """Set the overlay list to --ro-hex, or with --ro-remove drop the key so
    the base file's list (normally none) applies."""
    ops = None
    if not args.ro_remove:
        try:
            ops = json.loads(bytes.fromhex(args.ro_hex).decode())
        except (ValueError, UnicodeDecodeError):
            raise Refused("--ro-hex is not a hex-encoded JSON list")
        ro_validate(ops)
        if ro_digest(ops) != args.ro_sha256:
            raise Refused("the reference operator list differs from the one validated at status")
    with guard(args):
        pid, binary, env, uid, gid = running(args)
        base, overlay = load_effective(args)
        with open(args.overlay, "rb") as f:
            original = f.read()
        if ops is None:
            new = ro_prune_plan(original.decode(), overlay).encode()
            count = ro_base_count(base)
            result = {"changed": new != original, "removed": True, "count": count}
        else:
            new = ro_overlay_plan(original.decode(), overlay, ops).encode()
            count = len(ops)
            result = {"changed": new != original, "count": count, "sha256": args.ro_sha256}
        if new == original:
            # The overlay already holds the requested state. Done when the
            # running coordinator booted with these bytes and logged the
            # count; otherwise a validated restart loads them.
            if applied(args) and ro_journal_count(args.unit) == count:
                print(json.dumps(result, sort_keys=True))
                return
            check = as_service([binary, "--validate-config", "--config", args.config,
                                "--config-overlay", args.overlay], env, uid, gid, 120)
            if check.returncode != 0:
                raise Refused("the running coordinator binary rejects the on-disk overlay (--validate-config)")
            try:
                restart(args, pid)
                ro_live(args, count)
            except Exception as exc:
                recovery_restart(args, "the overlay is unchanged on disk")
                raise Refused("the restart failed (%s); a recovery restart brought the coordinator back on the "
                              "unchanged overlay (/healthz answered, boot config verified): run status"
                              % failure(exc))
            result["restarted"] = True
            print(json.dumps(result, sort_keys=True))
            return
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        os.makedirs(args.backup_root, mode=0o700, exist_ok=True)
        backup = tempfile.mkdtemp(prefix="%s-reference-operators-" % stamp, dir=args.backup_root)
        os.chmod(backup, 0o700)
        shutil.copy2(args.overlay, os.path.join(backup, os.path.basename(args.overlay)))
        result["backup"] = backup
        tmp = write_like(args.overlay, new, args.overlay)
        try:
            check = as_service([binary, "--validate-config", "--config", args.config,
                                "--config-overlay", tmp], env, uid, gid, 120)
            if check.returncode != 0:
                raise Refused("the running coordinator binary rejects the edited overlay (--validate-config)")
            # From here the edited bytes may be on disk: any failure restores
            # the original overlay and proves the recovery restart.
            try:
                install(tmp, args.overlay)
                restart(args, pid)
                ro_live(args, count)
            except Exception as exc:
                vq_rollback(args, original, new, backup, exc)
        finally:
            if os.path.lexists(tmp):
                os.unlink(tmp)
        result["restarted"] = True
        print(json.dumps(result, sort_keys=True))


# --- buyer-UX conformance records (SPEC-023 §16.11, #2107) --------------------
#
# Used by scripts/ops/catalog-activate.sh step buyer_ux_conformance. The record
# file is public (phase3-binary/catalog/autotune/buyer-ux-conformance.json at
# origin/main); it only narrows what /v1/models publishes.

BUC_SCHEMA = "macprovider.buyer-ux-conformance.v1"
# The coordinator's buyerUXConformanceMaxBytes (internal/buyer/model_capabilities.go).
BUC_MAX_BYTES = 4 * 1024 * 1024
BUC_KEY = "buyer_ux_conformance_path"
# What a coordinator that reads the file only at start logs when it cannot.
BUC_UNREADABLE = "routing.buyer_ux_conformance_path unreadable"
BUC_TMP_PREFIX = ".buyer-ux-conformance-"
BUC_SIGHUP_WAIT_S = 60


def buc_validate(raw):
    """Record count of a record file the coordinator's loader accepts
    (loadBuyerUXConformance); Refused otherwise. This copy is stricter
    (records must be an object, capability fields typed), so what it accepts
    the coordinator accepts. Reasons never quote the file."""
    if len(raw) > BUC_MAX_BYTES:
        raise Refused("the record file is larger than %d bytes" % BUC_MAX_BYTES)
    try:
        doc = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        raise Refused("the record file is not JSON")
    if not isinstance(doc, dict) or doc.get("schema_version") != BUC_SCHEMA:
        raise Refused("the record file's schema_version is not %s" % BUC_SCHEMA)
    records = doc.get("records")
    if not isinstance(records, dict):
        raise Refused("the record file has no records object")
    for record in records.values():
        caps = record.get("capabilities") if isinstance(record, dict) else None
        model = record.get("model") if isinstance(record, dict) else None
        if not isinstance(model, str) or not model.strip() or not isinstance(caps, dict):
            raise Refused("a record lacks its model or capabilities")
        for field in ("tools", "reasoning", "response_format"):
            if field in caps and not isinstance(caps[field], bool):
                raise Refused("a record's capabilities.%s is not a boolean" % field)
        choice = caps.get("tool_choice")
        if choice is not None and not (isinstance(choice, list) and all(isinstance(m, str) for m in choice)):
            raise Refused("a record's capabilities.tool_choice is not a list of strings")
    # SPEC-023 §16.11 rule 4: owed entries mask a promoted model to the base set.
    owed = doc.get("owed", {})
    if not isinstance(owed, dict):
        raise Refused("the record file's owed is not an object")
    for entry in owed.values():
        model = entry.get("model") if isinstance(entry, dict) else None
        if not isinstance(model, str) or not model.strip():
            raise Refused("an owed entry lacks its model")
    return len(records)


def buc_routing(doc):
    """routing.buyer_ux_conformance_path of one YAML document: None when absent."""
    routing = doc.get("routing")
    if routing is None:
        return None
    if not isinstance(routing, dict):
        raise Refused("routing is not a mapping")
    value = routing.get(BUC_KEY)
    if value is not None and not isinstance(value, str):
        raise Refused("routing.%s is not a string" % BUC_KEY)
    return value


def buc_config_plan(text, base, overlay, dest):
    """New coordinator.yaml text with routing.buyer_ux_conformance_path: DEST
    as the first key of the top-level routing block, or the same text when it
    is already set. Nothing else in the file changes."""
    import yaml

    if buc_routing(overlay) not in (None, dest):
        raise Refused("the overlay sets routing.%s to another file; reconcile it first" % BUC_KEY)
    current = buc_routing(base)
    if current == dest:
        return text
    if current is not None:
        raise Refused("coordinator.yaml sets routing.%s to another file; reconcile it first" % BUC_KEY)
    if not isinstance(base.get("routing"), dict) or not base["routing"]:
        raise Refused("coordinator.yaml has no routing block")
    lines = text.splitlines(keepends=True)
    anchors = [i for i, line in enumerate(lines) if re.match(r"^routing:[ \t]*(#.*)?$", line.rstrip("\r\n"))]
    if len(anchors) != 1:
        raise Refused("coordinator.yaml does not have exactly one top-level routing: line")
    indent = None
    for line in lines[anchors[0] + 1:]:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        m = re.match(r"^( +)\S", line)
        if not m:
            raise Refused("cannot find the indentation of coordinator.yaml's routing block")
        indent = m.group(1)
        break
    if indent is None:
        raise Refused("cannot find the indentation of coordinator.yaml's routing block")
    if not lines[anchors[0]].endswith("\n"):
        raise Refused("coordinator.yaml's routing: line has no newline")
    new = "".join(lines[:anchors[0] + 1]) + "%s%s: %s\n" % (indent, BUC_KEY, dest) + "".join(lines[anchors[0] + 1:])
    want = copy.deepcopy(base)
    want["routing"][BUC_KEY] = dest
    if (yaml.safe_load(new) or {}) != want:
        raise Refused("the coordinator.yaml edit did not produce exactly the intended YAML change")
    return new


def buc_journal_unreadable(unit):
    """The current invocation logged that it could not load the record file."""
    inv = subprocess.run(["systemctl", "show", "-p", "InvocationID", "--value", unit],
                         capture_output=True, text=True, timeout=15).stdout.strip()
    if not re.match(r"^[0-9a-f]{32}$", inv):
        raise Refused("the coordinator unit has no invocation id")
    proc = subprocess.run(["journalctl", "_SYSTEMD_INVOCATION_ID=" + inv, "--no-pager", "-o", "cat"],
                          capture_output=True, text=True, timeout=60)
    if proc.returncode != 0:
        raise Refused("cannot read the coordinator journal")
    return BUC_UNREADABLE in proc.stdout


def buc_loaded(args, dest, sha, health):
    """The running coordinator holds the record file with SHA. A runtime that
    reports it on /healthz is asked; an older one reads the file only at
    start, so it must have booted with the on-disk config, after the file was
    last changed, and logged no load error."""
    if health.get("buyer_ux_conformance_reloads") is True:
        return health.get("buyer_ux_conformance_sha256") == sha
    if file_sha256(dest) != sha or not applied(args):
        return False
    start = main_start(args.unit)
    return start is not None and int(os.lstat(dest).st_ctime) < start and not buc_journal_unreadable(args.unit)


def buc_facts(args):
    # The files read must be the ones the running coordinator was started with.
    _, _, _, _, gid = running(args)
    base, overlay = load_effective(args)
    effective = buc_routing(overlay)
    if effective is None:
        effective = buc_routing(base)
    health = healthz(args.healthz)
    installed = file_sha256(args.buc_path)
    loaded = None
    if effective == args.buc_path and installed and buc_loaded(args, args.buc_path, installed, health):
        loaded = installed
    print(json.dumps({
        "effective_path": effective or "",
        "installed_sha256": installed,
        "installed_mode_ok": installed_mode_ok(args.buc_path, gid),
        "reloads": health.get("buyer_ux_conformance_reloads") is True,
        "loaded_sha256": loaded,
    }, sort_keys=True))


def read_buc_staged(args):
    """The record file the ops entry point staged root-only next to the target."""
    st = os.lstat(args.buc_staged)
    if not os.path.isfile(args.buc_staged) or os.path.islink(args.buc_staged) or st.st_uid != os.geteuid() \
            or st.st_mode & 0o077 or st.st_size > BUC_MAX_BYTES:
        raise Refused("the staged record file must be a private regular file owned by this user")
    with open(args.buc_staged, "rb") as f:
        raw = f.read(BUC_MAX_BYTES + 1)
    if hashlib.sha256(raw).hexdigest() != args.buc_sha256:
        raise Refused("the staged record file differs from origin/main's")
    return raw, buc_validate(raw)


def buc_hup(args):
    if subprocess.run(["systemctl", "kill", "--kill-who=main", "-s", "HUP", args.unit],
                      capture_output=True, timeout=30).returncode != 0:
        raise Refused("systemctl kill -s HUP failed")


def buc_sighup(args, pid, sha):
    """One SIGHUP to the ready coordinator (same main process before and after
    /healthz answers), then /healthz must report SHA from that same process
    within BUC_SIGHUP_WAIT_S."""
    healthz(args.healthz)
    if running(args)[0] != pid:
        raise Refused("the coordinator main process changed during the task")
    buc_hup(args)
    deadline = time.monotonic() + BUC_SIGHUP_WAIT_S
    while True:
        health = healthz(args.healthz)
        if running(args)[0] != pid:
            raise Refused("the coordinator restarted instead of reloading")
        if (health.get("buyer_ux_conformance_sha256") or None) == (sha or None):
            return
        if time.monotonic() > deadline:
            raise Refused("the coordinator did not report the record file within %d s of the SIGHUP "
                          "(journal: buyer_ux_conformance_reload)" % BUC_SIGHUP_WAIT_S)
        time.sleep(1)


def buc_rollback(args, cfg, dest, raw, original_file, gid, reloads, pid, prior_sha, backup, exc):
    """The install, SIGHUP or restart failed after edited bytes may have
    landed. Put back the original coordinator.yaml and record file
    (compare-and-swap: content this task did not write is left as found),
    then apply them again the same way. On a reloading runtime the recovery
    SIGHUP must bring back PRIOR_SHA, the digest in force before the task; a
    restored file that does not load (absent or malformed) leaves the new
    records in force under the keep-on-error rule, so a guarded recovery
    restart follows. Always raises Refused."""
    original_cfg, new_cfg = cfg
    try:
        with open(args.config, "rb") as f:
            current = f.read()
        if current not in (original_cfg, new_cfg):
            raise Refused("coordinator.yaml changed under the task; it was left as found")
        if current != original_cfg:
            tmp = write_like(args.config, original_cfg, args.config)
            try:
                install(tmp, args.config)
            finally:
                if os.path.lexists(tmp):
                    os.unlink(tmp)
        restore_corpus(dest, raw, original_file, gid, prefix=BUC_TMP_PREFIX)
    except Exception as rexc:
        raise Refused("applying the record file failed (%s) and restoring the originals failed (%s): "
                      "coordinator.yaml, %s and the running coordinator are UNPROVEN; compare with the backup "
                      "in %s, then check the coordinator and run status now"
                      % (failure(exc), failure(rexc), dest, backup or "(none: coordinator.yaml was unchanged)"))
    if reloads:
        try:
            buc_sighup(args, pid, prior_sha)
        except Exception as rexc:
            recovery_restart(args, "the original coordinator.yaml and record file are restored on disk; the recovery "
                             "SIGHUP did not bring back the previous records (%s)" % failure(rexc))
            raise Refused("applying the record file failed (%s); the originals are restored, the recovery SIGHUP "
                          "did not bring back the previous records, and a recovery restart brought the coordinator "
                          "back on the restored files (/healthz answered, boot config verified): run status"
                          % failure(exc))
        raise Refused("applying the record file failed (%s); the originals are restored and a recovery SIGHUP "
                      "brought back the previous records (/healthz digest verified): run status" % failure(exc))
    recovery_restart(args, "the original coordinator.yaml and record file are restored on disk")
    raise Refused("applying the record file failed (%s); the originals are restored and a recovery restart "
                  "brought the coordinator back on them (/healthz answered, boot config verified)" % failure(exc))


def apply_buyer_ux_conformance(args):
    dest = args.buc_path
    if os.path.dirname(args.buc_staged) != os.path.dirname(dest):
        raise Refused("the staged record file must sit next to the record path")
    try:
        with guard(args):
            raw, records = read_buc_staged(args)
            safe_parent(dest)
            pid, binary, env, uid, gid = running(args)
            base, overlay = load_effective(args)
            if os.path.lexists(dest) and (os.path.islink(dest) or not os.path.isfile(dest)):
                raise Refused("%s exists and is not a regular file" % dest)
            with open(args.config, "rb") as f:
                original_cfg = f.read()
            new_cfg = buc_config_plan(original_cfg.decode(), base, overlay, dest).encode()
            original_file = None
            if os.path.exists(dest):
                st = os.lstat(dest)
                with open(dest, "rb") as f:
                    original_file = (f.read(), st.st_uid, st.st_gid, st.st_mode & 0o7777)
            health = healthz(args.healthz)
            reloads = health.get("buyer_ux_conformance_reloads") is True
            prior_sha = health.get("buyer_ux_conformance_sha256")
            result = {"config_changed": new_cfg != original_cfg,
                      "file_changed": original_file is None or original_file[0] != raw,
                      "records": records, "path": dest, "sha256": args.buc_sha256,
                      "activation": "sighup" if reloads else "restart"}
            if not result["config_changed"] and not result["file_changed"] \
                    and original_file[1:] == (os.geteuid(), gid, 0o640) \
                    and buc_loaded(args, dest, args.buc_sha256, health):
                # Disk holds the requested state and the running coordinator
                # holds exactly it.
                result["activation"] = "none"
                print(json.dumps(result, sort_keys=True))
                return
            backup = None
            tmp = None
            if new_cfg != original_cfg:
                stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                os.makedirs(args.backup_root, mode=0o700, exist_ok=True)
                backup = tempfile.mkdtemp(prefix="%s-buyer-ux-conformance-" % stamp, dir=args.backup_root)
                os.chmod(backup, 0o700)
                shutil.copy2(args.config, os.path.join(backup, os.path.basename(args.config)))
                result["backup"] = backup
                tmp = write_like(args.config, new_cfg, args.config)
            try:
                check = as_service([binary, "--validate-config", "--config", tmp or args.config,
                                    "--config-overlay", args.overlay], env, uid, gid, 120)
                if check.returncode != 0:
                    raise Refused("the running coordinator binary rejects the edited config (--validate-config)")
                # From here edited bytes may be on disk: any failure restores
                # the originals (compare-and-swap) and applies them again.
                try:
                    write_corpus(dest, raw, gid, prefix=BUC_TMP_PREFIX)
                    test = shutil.which("test") or "/usr/bin/test"
                    if as_service([test, "-r", dest], env, uid, gid, 15).returncode != 0:
                        raise Refused("the coordinator user cannot read %s" % dest)
                    if tmp:
                        install(tmp, args.config)
                    if reloads:
                        buc_sighup(args, pid, args.buc_sha256)
                    else:
                        # The unchanged-since-start check works in whole seconds.
                        time.sleep(1.1)
                        restart(args, pid)
                        if buc_journal_unreadable(args.unit):
                            raise Refused("the restarted coordinator logged that it cannot read the record file")
                except Exception as exc:
                    buc_rollback(args, (original_cfg, new_cfg), dest, raw, original_file, gid, reloads, pid,
                                 prior_sha, backup, exc)
            finally:
                if tmp and os.path.lexists(tmp):
                    os.unlink(tmp)
            print(json.dumps(result, sort_keys=True))
    finally:
        if os.path.lexists(args.buc_staged):
            os.unlink(args.buc_staged)


# --- streaming ceiling twin walls (SPEC-002 FR-P11a C2, SPEC-006 §17.7.1) ---
#
# Used by scripts/ops/pearl-runtime.sh PEARL_RUNTIME_TASK=stream-ceiling. Pearl's
# configs are preserved live, so the raised walls in dist/coordinator.yaml and
# gateway.yaml.example reach Pearl only through this field-scoped, raise-only
# edit. SC_STREAM_CEILING and SC_NON_STREAM_WALL equal the tracked values
# (scripts/tests/test_pearl_cli_config.py pins the parity).

SC_STREAM_CEILING = 3600
# Gateway non-streaming wall: strictly above the coordinator request wall (C2).
SC_NON_STREAM_WALL = 3660
SC_COORDINATOR_KEYS = (("routing", "request_timeout_s"), ("provider_http", "timeout_s"))
# The gateway runtime defaults (phase5-gateway/internal/config/config.go)
# that apply when gateway.yaml omits a key; the stream ceiling default is the
# pre-3600 one, the value an older gateway binary falls back to.
SC_GATEWAY_DEFAULTS = {"coordinator_request_seconds": 300, "coordinator_header_timeout_seconds": 300,
                       "coordinator_admission_seconds": 120, "stream_ceiling_floor_seconds": 60,
                       "stream_ceiling_max_seconds": 900, "non_stream_request_seconds": 0}
SC_GATEWAY_RESERVATION_DEFAULT_HOURS = 24
# Per-model buyer output limits (SPEC-006 §5.4) the same task raises in
# gateway.yaml limits.model_max_output_tokens; equal to the tracked
# gateway.yaml.example map (parity pinned with the walls).
SC_MODEL_MAX_OUTPUT_TOKENS = {"zai-org/glm-5.3-flash": 65536, "zai-org/glm-5.3-flash-uncensored": 65536}


def sc_int(value, what):
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise Refused("%s must be a non-negative integer" % what)
    return value


def sc_load(path, what):
    import yaml

    with open(path, "rb") as f:
        raw = f.read()
    doc = yaml.safe_load(raw) or {}
    if not isinstance(doc, dict):
        raise Refused("%s must be a YAML mapping" % what)
    return raw, doc


def sc_section(doc, section, what):
    value = doc.get(section)
    if value is None:
        return {}
    if not isinstance(value, dict):
        raise Refused("%s %s must be a mapping" % (what, section))
    return value


def sc_coordinator_walls(base, overlay):
    """{(section, key): (effective value, "base"|"overlay")}. The overlay wins
    (--config-overlay); a key set in neither file is refused, because the
    deploy gate (C2) requires it explicit."""
    out = {}
    for section, key in SC_COORDINATOR_KEYS:
        name = "%s.%s" % (section, key)
        ov = sc_section(overlay, section, "the overlay")
        bs = sc_section(base, section, "coordinator.yaml")
        if key in ov:
            out[(section, key)] = (sc_int(ov[key], "overlay " + name), "overlay")
        elif key in bs:
            out[(section, key)] = (sc_int(bs[key], "coordinator.yaml " + name), "base")
        else:
            raise Refused("coordinator %s is set in neither coordinator.yaml nor the overlay; reconcile it first" % name)
    return out


def sc_gateway_timeouts(doc):
    t = sc_section(doc, "timeouts", "gateway.yaml")
    out = {}
    for key, default in SC_GATEWAY_DEFAULTS.items():
        out[key] = sc_int(t.get(key, default), "gateway timeouts." + key)
    out["explicit"] = sorted(k for k in SC_GATEWAY_DEFAULTS if k in t)
    quotas = sc_section(doc, "quotas", "gateway.yaml")
    out["reservation_max_age_hours"] = sc_int(quotas.get("reservation_max_age_hours", SC_GATEWAY_RESERVATION_DEFAULT_HOURS),
                                              "gateway quotas.reservation_max_age_hours")
    return out


def sc_non_stream(g):
    return g["non_stream_request_seconds"] or g["coordinator_request_seconds"]


def sc_c2(rt, pht, g):
    """The deploy gate's C2/C2b relations (phase4-coordinator/dist/
    check-deploy-config.sh) plus the gateway's own ceiling and reservation
    rules, on effective values. Returns the first violation or None."""
    stream_max, non_stream = g["stream_ceiling_max_seconds"], sc_non_stream(g)
    if rt < stream_max:
        return "coordinator routing.request_timeout_s (%d) is below gateway stream_ceiling_max_seconds (%d)" % (rt, stream_max)
    if pht < stream_max:
        return "coordinator provider_http.timeout_s (%d) is below gateway stream_ceiling_max_seconds (%d)" % (pht, stream_max)
    if non_stream <= rt:
        return "gateway non_stream_request_seconds (%d) is not above coordinator request_timeout_s (%d)" % (non_stream, rt)
    if g["coordinator_header_timeout_seconds"] < max(g["coordinator_admission_seconds"], non_stream):
        return "gateway coordinator_header_timeout_seconds (%d) is below max(admission, non-stream wall) (%d)" % (
            g["coordinator_header_timeout_seconds"], max(g["coordinator_admission_seconds"], non_stream))
    if stream_max < max(g["stream_ceiling_floor_seconds"], g["coordinator_request_seconds"]):
        return "gateway stream_ceiling_max_seconds (%d) is below its floor or coordinator_request_seconds" % stream_max
    if g["reservation_max_age_hours"] * 3600 < max(stream_max, non_stream) + 60:
        return "gateway quotas.reservation_max_age_hours (%d) does not outlive the longest request bound" % (
            g["reservation_max_age_hours"])
    return None


def sc_plan(base, overlay, gateway):
    """(coordinator edits {(section, key): (file, old, new)}, gateway edits
    {key: (old, new)}). Raise-only: a live value already at or above its
    target is kept."""
    walls = sc_coordinator_walls(base, overlay)
    coord = {}
    for (section, key), (value, where) in walls.items():
        if value < SC_STREAM_CEILING:
            coord[(section, key)] = (where, value, SC_STREAM_CEILING)
    rt = max(walls[("routing", "request_timeout_s")][0], SC_STREAM_CEILING)
    g = sc_gateway_timeouts(gateway)
    want = {"stream_ceiling_max_seconds": max(g["stream_ceiling_max_seconds"], SC_STREAM_CEILING)}
    want["non_stream_request_seconds"] = max(sc_non_stream(g), SC_NON_STREAM_WALL, rt + 1)
    want["coordinator_header_timeout_seconds"] = max(g["coordinator_header_timeout_seconds"],
                                                     want["non_stream_request_seconds"], g["coordinator_admission_seconds"])
    gw = {}
    for key, new in want.items():
        old = g[key] if key in g["explicit"] else None
        if old != new:
            if old is None:
                raise Refused("gateway timeouts.%s is not set in gateway.yaml; the deploy gate (C2) requires it explicit, "
                              "reconcile it first" % key)
            gw[key] = (old, new)
    return coord, gw


def sc_output_plan(doc):
    """{model: (old or None, new)} for limits.model_max_output_tokens.
    Raise-only and additive: an entry at or above its target is kept. A map
    holding none of the targets is refused, and so is an alias key
    of the same model beside the target, because that fails gateway validation."""
    limits = doc.get("limits")
    if limits is None:
        limits = {}
    if not isinstance(limits, dict):
        raise Refused("gateway limits must be a mapping")
    current = limits.get("model_max_output_tokens")
    if current is None:
        current = {}
    if not isinstance(current, dict):
        raise Refused("gateway limits.model_max_output_tokens must be a mapping")
    out = {}
    for model, want in sorted(SC_MODEL_MAX_OUTPUT_TOKENS.items()):
        tail = model.lower().rsplit("/", 1)[-1]
        for key in current:
            if model in current and key != model and str(key).lower().rsplit("/", 1)[-1] == tail:
                raise Refused("gateway limits.model_max_output_tokens key %s names the same model as %s; reconcile it first" % (key, model))
        if model in current:
            old = sc_int(current[model], "gateway limits.model_max_output_tokens[%s]" % model)
            if old < want:
                out[model] = (old, want)
        elif current and not set(current) & set(SC_MODEL_MAX_OUTPUT_TOKENS):
            raise Refused("gateway limits.model_max_output_tokens has entries but not %s; reconcile it first" % model)
        else:
            out[model] = (None, want)
    return out


def sc_output_edit(text, edits):
    """Set limits.model_max_output_tokens entries, proven by a YAML reparse
    to change exactly those entries."""
    import yaml

    expected = copy.deepcopy(yaml.safe_load(text) or {})
    if "limits" not in expected:
        text = text + ("" if text.endswith("\n") or not text else "\n") + "limits:\n"
    start, end = block(text, r"^limits:[ \t]*$")
    body = text[start:end]
    found = list(re.finditer(r"^( +)model_max_output_tokens:[ \t]*(\{[ \t]*\}|null|~)?[ \t]*$", body, re.M))
    raises = {m: v for m, (old, v) in edits.items() if old is not None}
    adds = {m: v for m, (old, v) in edits.items() if old is None}
    new = text
    if adds:
        if len(found) > 1:
            raise Refused("expected at most one limits.model_max_output_tokens anchor in gateway.yaml")
        first = next((l for l in body.splitlines() if l.strip() and not l.strip().startswith("#")), "  ")
        ind = found[0].group(1) if found else " " * (len(first) - len(first.lstrip(" ")))
        entries = "".join("%s%s%s: %d\n" % (ind, ind, m, v) for m, v in sorted(adds.items()))
        if found:
            m = found[0]
            body = body[:m.start()] + "%smodel_max_output_tokens:\n%s" % (ind, entries.rstrip("\n")) + body[m.end():]
        else:
            body = "%smodel_max_output_tokens:\n%s" % (ind, entries) + body
        new = text[:start] + body + text[end:]
    for model, value in sorted(raises.items()):
        new = set_scalar(new, r"^limits:[ \t]*$", model, value)
    limits = expected.get("limits") or {}
    expected["limits"] = limits
    if limits.get("model_max_output_tokens") is None:
        limits["model_max_output_tokens"] = {}
    for model, (_, value) in edits.items():
        limits["model_max_output_tokens"][model] = value
    if (yaml.safe_load(new) or {}) != expected:
        raise Refused("the gateway.yaml edit changed more than limits.model_max_output_tokens")
    return new


def sc_edit(text, header, edits, what):
    """Exact-anchor scalar edits under one top-level block, proven by a YAML
    reparse to change exactly those keys."""
    import yaml

    new = text
    expected = copy.deepcopy(yaml.safe_load(text) or {})
    for key, value in sorted(edits.items()):
        new = set_scalar(new, r"^%s:[ \t]*$" % re.escape(header), key, value)
        expected.setdefault(header, {})[key] = value
    if (yaml.safe_load(new) or {}) != expected:
        raise Refused("the %s edit changed more than %s.%s" % (what, header, "/".join(sorted(edits))))
    return new


def sc_render(base_raw, overlay_raw, gateway_raw, coord, gw, outputs=None):
    """New bytes for coordinator.yaml, the overlay and gateway.yaml."""
    files = {"base": base_raw.decode(), "overlay": overlay_raw.decode()}
    for where in ("base", "overlay"):
        by_section = {}
        for (section, key), (w, _, new) in coord.items():
            if w == where:
                by_section.setdefault(section, {})[key] = new
        for section, edits in sorted(by_section.items()):
            files[where] = sc_edit(files[where], section, edits, "coordinator " + where)
    gateway = gateway_raw.decode()
    if gw:
        gateway = sc_edit(gateway, "timeouts", {k: v[1] for k, v in gw.items()}, "gateway.yaml")
    if outputs:
        gateway = sc_output_edit(gateway, outputs)
    return files["base"].encode(), files["overlay"].encode(), gateway.encode()


def sc_running_gateway(args):
    """The gateway unit's main pid, refused unless it runs args.gateway_config."""
    pid = subprocess.run(["systemctl", "show", "-p", "MainPID", "--value", args.gateway_unit],
                         capture_output=True, text=True, timeout=15).stdout.strip()
    if not pid.isdigit() or pid == "0":
        raise Refused("the gateway unit has no main process")
    with open(os.path.join(args.proc, pid, "cmdline"), "rb") as f:
        argv = [a.decode() for a in f.read().split(b"\0") if a]
    configs = [argv[i + 1] for i, a in enumerate(argv[:-1]) if a in ("-config", "--config")]
    configs += [a.split("=", 1)[1] for a in argv if a.startswith(("-config=", "--config="))]
    if configs != [args.gateway_config]:
        raise Refused("the running gateway does not use --config %s" % args.gateway_config)
    return pid


def sc_gateway_applied(args):
    """The gateway main process runs --config args.gateway_config and started
    after that file last changed (it reads the file only at start)."""
    try:
        sc_running_gateway(args)
    except (Refused, OSError):
        return False
    start = main_start(args.gateway_unit)
    return start is not None and int(os.stat(args.gateway_config).st_ctime) < start


def sc_state(args):
    base_raw, base = sc_load(args.config, "coordinator.yaml")
    overlay_raw, overlay = sc_load(args.overlay, "the overlay")
    gateway_raw, gateway = sc_load(args.gateway_config, "gateway.yaml")
    return base_raw, base, overlay_raw, overlay, gateway_raw, gateway


def sc_facts(args):
    """Read-only: effective walls, the planned raise, and whether both
    services booted with the files on disk. No secret is printed."""
    _, base, _, overlay, _, gateway = sc_state(args)
    walls = sc_coordinator_walls(base, overlay)
    g = sc_gateway_timeouts(gateway)
    coord, gw = sc_plan(base, overlay, gateway)
    outputs = sc_output_plan(gateway)
    rt, pht = walls[("routing", "request_timeout_s")], walls[("provider_http", "timeout_s")]
    out = {
        "coordinator_request_timeout_s": rt[0],
        "coordinator_request_timeout_s_file": rt[1],
        "coordinator_provider_http_timeout_s": pht[0],
        "coordinator_provider_http_timeout_s_file": pht[1],
        "gateway_stream_ceiling_max_seconds": g["stream_ceiling_max_seconds"],
        "gateway_non_stream_request_seconds": sc_non_stream(g),
        "gateway_coordinator_header_timeout_seconds": g["coordinator_header_timeout_seconds"],
        "planned_coordinator": sorted("%s.%s %d->%d (%s)" % (s, k, o, n, w) for (s, k), (w, o, n) in coord.items()),
        "planned_gateway": sorted("timeouts.%s %d->%d" % (k, o, n) for k, (o, n) in gw.items()) +
                           sorted("limits.model_max_output_tokens[%s] %s->%d" % (m, "absent" if o is None else o, n)
                                  for m, (o, n) in outputs.items()),
        "c2_violation": sc_c2(rt[0], pht[0], g) or "",
        "coordinator_applied": applied(args),
        "gateway_applied": sc_gateway_applied(args),
    }
    print(json.dumps(out, sort_keys=True))


def sc_after_config_second(args):
    """Block until the clock is past the second gateway.yaml last changed,
    so the restarted process's start second (systemd reports whole seconds)
    is strictly later than the write and sc_gateway_applied can prove it."""
    changed = int(os.stat(args.gateway_config).st_ctime)
    while int(time.time()) <= changed:
        time.sleep(0.05)


def sc_restart_gateway(args, old_pid):
    sc_after_config_second(args)
    subprocess.run(["systemctl", "restart", args.gateway_unit], check=True, timeout=120, capture_output=True)
    healthz(args.gateway_healthz)
    if sc_running_gateway(args) == old_pid:
        raise Refused("the gateway main process did not change after the restart")
    if not sc_gateway_applied(args):
        raise Refused("the restarted gateway did not start after its config was written")


def sc_put_back(path, original, written, what):
    """Compare-and-swap restore: only bytes this task wrote are replaced."""
    with open(path, "rb") as f:
        current = f.read()
    if current not in (original, written):
        raise Refused("%s changed under the task (neither the original nor the installed bytes); it was left as found" % what)
    if current != original:
        tmp = write_like(path, original, path)
        try:
            install(tmp, path)
        finally:
            if os.path.lexists(tmp):
                os.unlink(tmp)
    with open(path, "rb") as f:
        if f.read() != original:
            raise Refused("%s on disk is not the original bytes" % what)


def sc_rollback(args, targets, backup, exc):
    """Restore every file this task wrote, then restart both services onto
    the originals and prove them. Always raises Refused."""
    try:
        for path, original, written, what in targets:
            sc_put_back(path, original, written, what)
    except Exception as rexc:
        raise Refused("the stream-ceiling install or restart failed (%s) and restoring the original files failed (%s): "
                      "coordinator.yaml, the overlay, gateway.yaml and both running services are UNPROVEN; compare "
                      "them with the backup in %s, then check both services and run status now"
                      % (failure(exc), failure(rexc), backup))
    # Both services are recovered independently, the gateway first: the
    # restored (lower) gateway ceiling then never sits above coordinator walls
    # that are still raised, the reverse of the install order (C2).
    failed = []
    try:
        sc_after_config_second(args)
        if subprocess.run(["systemctl", "restart", args.gateway_unit], timeout=120, capture_output=True).returncode != 0:
            raise Refused("systemctl restart failed")
        healthz(args.gateway_healthz)
        if not sc_gateway_applied(args):
            raise Refused("the gateway did not start after its restored config was written")
    except Exception as gexc:
        failed.append("gateway: %s" % failure(gexc))
    try:
        recovery_restart(args, "the original coordinator config is restored on disk (bytes verified)")
    except Exception as cexc:
        failed.append("coordinator: %s" % failure(cexc))
    if failed:
        raise Refused("the stream-ceiling install or restart failed (%s); the original files are restored (bytes "
                      "verified) but the recovery is UNPROVEN for %s: check both services and run status now"
                      % (failure(exc), "; ".join(failed)))
    raise Refused("the stream-ceiling install or restart failed (%s); the original files are restored (bytes verified) "
                  "and both services were restarted onto them (/healthz answered, boot verified)" % failure(exc))


# --- router-backend gateway config (#2688) -----------------------------------
#
# Used by scripts/ops/pearl-runtime.sh PEARL_RUNTIME_TASK=router-backend.
# The config names upstream base URLs and env:VAR secret references, so it
# never enters this public repository and nothing here prints URLs, keys, or
# upstream IDs: only model count, enabled flag, and config sha256.

RB_MAX_BYTES = 256 * 1024
RB_MODEL_MAX_OUTPUT_CEILING = 262144
RB_ENV_REF = re.compile(r"^env:[A-Z][A-Z0-9_]*$")
RB_INT_FIELDS = ("timeout_s", "max_concurrency", "per_model_concurrency",
                 "breaker_failure_threshold", "breaker_cooldown_s")
RB_TOP_FIELDS = frozenset(("enabled", "base_url", "api_key", "cache_key_secret", "models") + RB_INT_FIELDS)
RB_MODEL_BOOL_FIELDS = ("reasoning", "tools", "response_format", "allow_spillover")
RB_MODEL_FIELDS = frozenset(("id", "upstream_id", "owned_by", "base_url", "api_key", "max_output_tokens", "context_window") + RB_MODEL_BOOL_FIELDS)
RB_STRIP_NAMESPACES = frozenset(("mlx-community", "openai", "google", "meta-llama", "nvidia", "qwen"))
RB_STRIP_SUFFIXES = ("-free", "-mxfp4-q8", "-4bit", "-8bit")
RB_EXACT_MODEL_ALIASES = {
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


def _rb_normalize_served_alias(namespace, key):
    def served(vendor):
        return namespace == "" or namespace == "mlx-community" or namespace == vendor

    if served("meta-llama") and key.startswith("llama-"):
        return "meta-llama/" + key
    if served("meta-llama") and key.startswith("meta-llama-"):
        return "meta-llama/" + key[len("meta-"):]
    if served("nvidia") and key.startswith("nvidia-nemotron-"):
        return key[len("nvidia-"):]
    if served("openai") and key.startswith("gpt-oss-"):
        return "openai/" + key
    if served("z-ai") and key.startswith("glm-"):
        return "z-ai/" + key
    return key


def _rb_normalize_model_key(mid):
    key = mid.strip().lower()
    namespace = ""
    if "/" in key:
        namespace, rest = key.split("/", 1)
        if namespace in RB_STRIP_NAMESPACES:
            key = rest
    for suffix in RB_STRIP_SUFFIXES:
        if key.endswith(suffix):
            key = key[:-len(suffix)]
    normalized = _rb_normalize_served_alias(namespace, key)
    return RB_EXACT_MODEL_ALIASES.get(normalized, normalized)


def _rb_validate_url(raw_url):
    from urllib.parse import urlsplit

    if not isinstance(raw_url, str) or raw_url.strip() != raw_url or not raw_url or any(ch.isspace() for ch in raw_url):
        raise Refused("router_backend.base_url must be a non-empty URL with no whitespace")
    parsed = urlsplit(raw_url)
    host = (parsed.hostname or "").lower()
    if not host:
        raise Refused("router_backend.base_url must include a host")
    if parsed.username is not None or parsed.password is not None or parsed.query or parsed.fragment or "?" in raw_url or "#" in raw_url:
        raise Refused("router_backend.base_url must not contain userinfo, query, or fragment")
    if parsed.scheme == "https":
        return raw_url
    if parsed.scheme == "http" and host in ("127.0.0.1", "localhost", "::1"):
        return raw_url
    raise Refused("router_backend.base_url must use https:// (or loopback http:// for local tests)")


def rb_validate(doc):
    """Validate and canonicalize a router_backend dict (never echoing secrets/URLs)."""
    if not isinstance(doc, dict):
        raise Refused("the router-backend config must be a mapping")
    if set(doc) == {"router_backend"} and isinstance(doc["router_backend"], dict):
        doc = doc["router_backend"]
    unknown = set(doc) - RB_TOP_FIELDS
    if unknown:
        raise Refused("router_backend has unknown field(s): %s" % ", ".join(sorted(unknown)))
    enabled = doc.get("enabled")
    if type(enabled) is not bool:
        raise Refused("router_backend.enabled must be a boolean")
    out = {"enabled": enabled}
    for field in RB_INT_FIELDS:
        if field in doc and doc[field] is not None:
            val = doc[field]
            if type(val) is not int or not 0 < val <= INT64_MAX:
                raise Refused("router_backend.%s must be a positive integer" % field)
            out[field] = val
    if "cache_key_secret" in doc and doc["cache_key_secret"] not in (None, ""):
        secret_ref = doc["cache_key_secret"]
        if not isinstance(secret_ref, str) or not RB_ENV_REF.match(secret_ref):
            raise Refused("router_backend.cache_key_secret must be an env:VAR_NAME reference")
        out["cache_key_secret"] = secret_ref
    if not enabled:
        if "base_url" in doc and doc["base_url"] not in (None, ""):
            out["base_url"] = _rb_validate_url(doc["base_url"])
        if "api_key" in doc and doc["api_key"] not in (None, ""):
            if not isinstance(doc["api_key"], str) or not RB_ENV_REF.match(doc["api_key"]):
                raise Refused("router_backend.api_key must be an env:VAR_NAME reference")
            out["api_key"] = doc["api_key"]
        if "models" in doc and doc["models"] is not None:
            out["models"] = _rb_validate_models(doc["models"], require_non_empty=False)
        return out
    out["base_url"] = _rb_validate_url(doc.get("base_url"))
    api_key = doc.get("api_key")
    if not isinstance(api_key, str) or not RB_ENV_REF.match(api_key):
        raise Refused("router_backend.api_key must be an env:VAR_NAME reference (never a raw secret)")
    out["api_key"] = api_key
    for field in RB_INT_FIELDS:
        if field not in out:
            raise Refused("router_backend.%s is required when enabled is true" % field)
    out["models"] = _rb_validate_models(doc.get("models"), require_non_empty=True)
    return out


def _rb_validate_models(models, require_non_empty):
    if not isinstance(models, list) or (require_non_empty and len(models) == 0):
        raise Refused("router_backend.models must be a non-empty list")
    seen_lower = set()
    seen_norm = {}
    normalized = []
    for idx, item in enumerate(models):
        if not isinstance(item, dict):
            raise Refused("router_backend.models[%d] must be a mapping" % idx)
        unknown = set(item) - RB_MODEL_FIELDS
        if unknown:
            raise Refused("router_backend.models[%d] has unknown field(s): %s" % (idx, ", ".join(sorted(unknown))))
        mid = item.get("id")
        if not isinstance(mid, str) or not mid.strip() or mid != mid.strip() or not PRINTABLE.match(mid):
            raise Refused("router_backend.models[%d].id must be a trimmed non-empty printable string" % idx)
        lower = mid.lower()
        if lower in seen_lower:
            raise Refused("router_backend.models[%d].id duplicates an earlier model ID" % idx)
        seen_lower.add(lower)
        norm = _rb_normalize_model_key(mid)
        if not norm:
            raise Refused("router_backend.models[%d].id normalizes to empty string" % idx)
        if norm in seen_norm:
            raise Refused("router_backend.models[%d].id collides with %s under normalization" % (idx, seen_norm[norm]))
        seen_norm[norm] = mid
        uid = item.get("upstream_id")
        if not isinstance(uid, str) or not uid.strip() or uid != uid.strip() or not PRINTABLE.match(uid):
            raise Refused("router_backend.models[%d].upstream_id must be a trimmed non-empty printable string" % idx)
        mot = item.get("max_output_tokens")
        if type(mot) is not int or not 0 < mot <= RB_MODEL_MAX_OUTPUT_CEILING:
            raise Refused("router_backend.models[%d].max_output_tokens must be a positive integer <= %d" % (idx, RB_MODEL_MAX_OUTPUT_CEILING))
        cw = item.get("context_window")
        if type(cw) is not int or not 0 < cw <= INT64_MAX:
            raise Refused("router_backend.models[%d].context_window must be a positive integer" % idx)
        entry = {
            "id": mid,
            "upstream_id": uid,
            "max_output_tokens": mot,
            "context_window": cw,
        }
        if "owned_by" in item and item["owned_by"] not in (None, ""):
            ob = item["owned_by"]
            if not isinstance(ob, str) or not ob.strip() or ob != ob.strip() or not PRINTABLE.match(ob):
                raise Refused("router_backend.models[%d].owned_by must be a trimmed printable string" % idx)
            entry["owned_by"] = ob
        if "base_url" in item and item["base_url"] not in (None, ""):
            try:
                entry["base_url"] = _rb_validate_url(item["base_url"])
            except Refused:
                raise Refused("router_backend.models[%d].base_url must use https:// (or loopback http://)" % idx)
        if "api_key" in item and item["api_key"] not in (None, ""):
            mak = item["api_key"]
            if not isinstance(mak, str) or not RB_ENV_REF.match(mak):
                raise Refused("router_backend.models[%d].api_key must be an env:VAR_NAME reference (never a raw secret)" % idx)
            entry["api_key"] = mak
        for bfield in RB_MODEL_BOOL_FIELDS:
            if bfield in item and item[bfield] is not None:
                if type(item[bfield]) is not bool:
                    raise Refused("router_backend.models[%d].%s must be a boolean" % (idx, bfield))
                if item[bfield]:
                    entry[bfield] = True
        normalized.append(entry)
    return normalized


def rb_canonical(cfg):
    return json.dumps(cfg, sort_keys=True, separators=(",", ":")).encode()


def rb_digest(cfg):
    return hashlib.sha256(rb_canonical(cfg)).hexdigest()


def rb_summary(cfg):
    return {
        "config_sha256": rb_digest(cfg),
        "enabled": bool(cfg["enabled"]),
        "model_count": len(cfg.get("models") or []),
    }


def rb_parse(raw):
    """A validated router_backend dict from JSON (or YAML) bytes."""
    if len(raw) > RB_MAX_BYTES:
        raise Refused("the router-backend config is larger than %d bytes" % RB_MAX_BYTES)

    def pairs(items):
        keys = [k for k, _ in items]
        if len(set(keys)) != len(keys):
            raise Refused("the router-backend config has a duplicate key")
        return dict(items)

    try:
        text = raw.decode("utf-8", errors="strict")
    except UnicodeDecodeError:
        raise Refused("the router-backend config is not UTF-8")
    try:
        doc = json.loads(text, object_pairs_hook=pairs)
    except ValueError:
        import yaml

        class Strict(yaml.SafeLoader):
            pass

        def mapping(loader, node):
            keys = [loader.construct_object(k) for k, _ in node.value]
            if len(set(map(str, keys))) != len(keys):
                raise Refused("the router-backend config has a duplicate key")
            return loader.construct_mapping(node)

        Strict.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, mapping)
        try:
            doc = yaml.load(text, Loader=Strict)
        except yaml.YAMLError:
            raise Refused("the router-backend config is neither JSON nor YAML")
    return rb_validate(doc)


def validate_rb_file(path, out=None):
    cfg = rb_parse(read_private_record(path, RB_MAX_BYTES, "router-backend config"))
    if out:
        fd = os.open(out, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(rb_canonical(cfg))
    return rb_summary(cfg)


def rb_render_gateway_yaml(gateway_raw, cfg):
    """Insert or replace top-level router_backend: in gateway.yaml bytes,
    preserving surrounding keys/comments and verifying the YAML AST delta."""
    import yaml

    text = gateway_raw.decode("utf-8")
    existing = yaml.safe_load(text) or {}
    if not isinstance(existing, dict):
        raise Refused("gateway.yaml must be a YAML mapping")
    expected = copy.deepcopy(existing)
    expected["router_backend"] = cfg
    if (yaml.safe_load(text) or {}) == expected and "router_backend" in existing:
        # Check if already identical after normalization? Only return gateway_raw
        # if parsed AST already equals expected AND formatting matches block,
        # or if re-rendering produces identical AST when we still want canonical
        # representation. Returning gateway_raw when existing.get("router_backend") == cfg
        # keeps idempotency without touching manual formatting!
        return gateway_raw

    block = yaml.safe_dump({"router_backend": cfg}, sort_keys=False, default_flow_style=False)
    if not block.endswith("\n"):
        block += "\n"
    lines = text.splitlines(keepends=True)
    matches = [idx for idx, line in enumerate(lines) if re.match(r"^router_backend[ \t]*:", line)]
    if len(matches) > 1:
        raise Refused("gateway.yaml contains multiple top-level router_backend keys")
    start = None
    for idx, line in enumerate(lines):
        if re.match(r"^router_backend[ \t]*:[ \t]*(?:\{\}|null|~)?[ \t]*(?:#.*)?\r?\n?$", line):
            start = idx
            break
    if start is not None:
        end = start + 1
        while end < len(lines):
            line = lines[end]
            if line.strip() == "" or line.lstrip().startswith("#") or line[0].isspace():
                end += 1
                continue
            break
        # Keep any blank lines or column-0 section comments right before the next top-level key.
        while end > start + 1 and (lines[end - 1].strip() == "" or lines[end - 1].startswith("#")):
            end -= 1
        rendered_lines = lines[:start] + [block] + lines[end:]
    else:
        if re.search(r"^router_backend[ \t]*:", text, re.M):
            raise Refused("gateway.yaml uses an inline router_backend shape that cannot be edited safely in place")
        prefix = text if (not text or text.endswith("\n")) else text + "\n"
        if prefix and not prefix.endswith("\n\n"):
            prefix += "\n"
        rendered_lines = [prefix, block]
    new_text = "".join(rendered_lines)
    if (yaml.safe_load(new_text) or {}) != expected:
        raise Refused("the gateway.yaml router_backend edit changed other keys")
    return new_text.encode("utf-8")


def rb_facts(args):
    """Read-only: gateway router_backend state and whether the running gateway
    booted with the on-disk gateway.yaml. Never prints URLs or secrets."""
    _, gateway = sc_load(args.gateway_config, "gateway.yaml")
    rb = gateway.get("router_backend")
    out = {
        "applied": sc_gateway_applied(args),
        "present": isinstance(rb, dict),
        "config_sha256": "",
        "enabled": False,
        "model_count": 0,
        "valid": True,
        "invalid_reason": "",
    }
    if isinstance(rb, dict):
        try:
            validated = rb_validate(rb)
            out["config_sha256"] = rb_digest(validated)
            out["enabled"] = bool(validated["enabled"])
            out["model_count"] = len(validated.get("models") or [])
        except Refused as exc:
            out["valid"] = False
            out["invalid_reason"] = str(exc)
    elif rb is not None:
        out["valid"] = False
        out["invalid_reason"] = "router_backend in gateway.yaml is not a mapping"
    print(json.dumps(out, sort_keys=True))


def read_rb_staged(args):
    raw = read_private_record(args.rb_staged, RB_MAX_BYTES, "staged router-backend config")
    cfg = rb_parse(raw)
    if rb_digest(cfg) != args.rb_sha256 or raw != rb_canonical(cfg):
        raise Refused("the staged router-backend config differs from the validated local record")
    return cfg


def rb_rollback(args, original, written, backup, exc):
    try:
        sc_put_back(args.gateway_config, original, written, "gateway.yaml")
    except Exception as rexc:
        raise Refused("the router-backend install or gateway restart failed (%s) and restoring gateway.yaml failed "
                      "(%s): gateway.yaml and the running gateway are UNPROVEN; compare %s with the backup in %s, "
                      "then check the gateway and run status now"
                      % (failure(exc), failure(rexc), args.gateway_config, backup))
    try:
        sc_after_config_second(args)
        if subprocess.run(["systemctl", "restart", args.gateway_unit], timeout=120, capture_output=True).returncode != 0:
            raise Refused("systemctl restart failed")
        healthz(args.gateway_healthz)
        if not sc_gateway_applied(args):
            raise Refused("the gateway did not start after its restored config was written")
    except Exception as gexc:
        raise Refused("the router-backend install or gateway restart failed (%s); gateway.yaml is restored (bytes "
                      "verified) but gateway recovery is UNPROVEN (%s): check the gateway and run status now"
                      % (failure(exc), failure(gexc)))
    raise Refused("the router-backend install or gateway restart failed (%s); gateway.yaml is restored (bytes "
                  "verified) and the gateway restarted onto it (/healthz answered, boot verified)" % failure(exc))


def _rb_gateway_proc_context(args, pid):
    proc = os.path.join(args.proc, pid)
    with open(os.path.join(proc, "environ"), "rb") as f:
        env = dict(e.decode().split("=", 1) for e in f.read().split(b"\0") if b"=" in e)
    exe = os.path.realpath(os.path.join(proc, "exe"))
    uid = gid = None
    with open(os.path.join(proc, "status")) as f:
        for line in f:
            if line.startswith("Uid:"):
                uid = int(line.split()[1])
            elif line.startswith("Gid:"):
                gid = int(line.split()[1])
    return exe, env, uid, gid


def apply_router_backend(args):
    if os.path.dirname(args.rb_staged) != os.path.dirname(args.gateway_config):
        raise Refused("the staged router-backend config must sit next to gateway.yaml")
    safe_parent(args.gateway_config)
    if os.path.islink(args.gateway_config):
        raise Refused("gateway.yaml must not be a symlink")
    try:
        with guard(args):
            cfg = read_rb_staged(args)
            gw_pid = sc_running_gateway(args)
            gw_exe, gw_env, gw_uid, gw_gid = _rb_gateway_proc_context(args, gw_pid)
            for field in ("api_key", "cache_key_secret"):
                ref = cfg.get(field) or ""
                if ref.startswith("env:"):
                    var = ref[4:]
                    if not gw_env.get(var, "").strip():
                        raise Refused("gateway process environment is missing non-empty %s for router_backend.%s" % (var, field))
            for idx, entry in enumerate(cfg.get("models") or []):
                ref = entry.get("api_key") or ""
                if ref.startswith("env:"):
                    var = ref[4:]
                    if not gw_env.get(var, "").strip():
                        raise Refused("gateway process environment is missing non-empty %s for router_backend.models[%d].api_key" % (var, idx))
            gateway_raw, _ = sc_load(args.gateway_config, "gateway.yaml")
            new_gateway = rb_render_gateway_yaml(gateway_raw, cfg)
            result = {
                "changed": new_gateway != gateway_raw,
                "config_sha256": args.rb_sha256,
                "model_count": len(cfg.get("models") or []),
            }
            if new_gateway == gateway_raw:
                if sc_gateway_applied(args):
                    print(json.dumps(result, sort_keys=True))
                    return
                sc_restart_gateway(args, gw_pid)
                result["restarted"] = True
                result["recovered_unapplied_config"] = True
                print(json.dumps(result, sort_keys=True))
                return
            stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
            os.makedirs(args.backup_root, mode=0o700, exist_ok=True)
            backup = tempfile.mkdtemp(prefix="%s-router-backend-" % stamp, dir=args.backup_root)
            os.chmod(backup, 0o700)
            fd = os.open(os.path.join(backup, "gateway.yaml"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(gateway_raw)
            result["backup"] = backup
            tmp = write_like(args.gateway_config, new_gateway, args.gateway_config)
            try:
                if os.path.isfile(gw_exe) and os.access(gw_exe, os.X_OK):
                    check = as_service([gw_exe, "-config", tmp, "-check"], gw_env, gw_uid, gw_gid, 30)
                    if check.returncode != 0:
                        raise Refused("the running gateway binary rejected the rendered config (-check)")
                try:
                    install(tmp, args.gateway_config)
                    sc_restart_gateway(args, gw_pid)
                except Exception as exc:
                    rb_rollback(args, gateway_raw, new_gateway, backup, exc)
            finally:
                if os.path.lexists(tmp):
                    os.unlink(tmp)
            result["restarted"] = True
            print(json.dumps(result, sort_keys=True))
    finally:
        if os.path.lexists(args.rb_staged):
            os.unlink(args.rb_staged)


def apply_stream_ceiling(args):
    import yaml

    with guard(args):
        pid, binary, env, uid, gid = running(args)
        gw_pid = sc_running_gateway(args)
        base_raw, base, overlay_raw, overlay, gateway_raw, gateway = sc_state(args)
        coord, gw = sc_plan(base, overlay, gateway)
        outputs = sc_output_plan(gateway)
        new_base, new_overlay, new_gateway = sc_render(base_raw, overlay_raw, gateway_raw, coord, gw, outputs)
        nb, no, ng = (yaml.safe_load(b) or {} for b in (new_base, new_overlay, new_gateway))
        walls = sc_coordinator_walls(nb, no)
        violation = sc_c2(walls[("routing", "request_timeout_s")][0], walls[("provider_http", "timeout_s")][0],
                          sc_gateway_timeouts(ng))
        if violation:
            raise Refused("the planned walls fail the deploy gate: %s" % violation)
        result = {"planned_coordinator": len(coord), "planned_gateway": len(gw) + len(outputs)}
        if not coord and not gw and not outputs:
            # Disk already holds the walls. Done only when both services
            # booted with these bytes; otherwise restart onto them, the
            # coordinator first.
            restarted = []
            if not applied(args):
                check = as_service([binary, "--validate-config", "--config", args.config,
                                    "--config-overlay", args.overlay], env, uid, gid, 120)
                if check.returncode != 0:
                    raise Refused("the running coordinator binary rejects the on-disk config (--validate-config)")
                restart(args, pid)
                restarted.append("coordinator")
            if not sc_gateway_applied(args):
                sc_restart_gateway(args, gw_pid)
                restarted.append("gateway")
            result["restarted"] = restarted
            print(json.dumps(result, sort_keys=True))
            return
        stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        os.makedirs(args.backup_root, mode=0o700, exist_ok=True)
        backup = tempfile.mkdtemp(prefix="%s-stream-ceiling-" % stamp, dir=args.backup_root)
        os.chmod(backup, 0o700)
        for name, data in (("coordinator.yaml", base_raw), ("coordinator.pearl-overlays.yaml", overlay_raw),
                           ("gateway.yaml", gateway_raw)):
            fd = os.open(os.path.join(backup, name), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(data)
        result["backup"] = backup
        targets = [t for t in ((args.config, base_raw, new_base, "coordinator.yaml"),
                               (args.overlay, overlay_raw, new_overlay, "the overlay"),
                               (args.gateway_config, gateway_raw, new_gateway, "gateway.yaml")) if t[1] != t[2]]
        tmps = {}
        try:
            for path, _, new, _ in targets:
                tmps[path] = write_like(path, new, path)
            check = as_service([binary, "--validate-config", "--config", tmps.get(args.config, args.config),
                                "--config-overlay", tmps.get(args.overlay, args.overlay)], env, uid, gid, 120)
            if check.returncode != 0:
                raise Refused("the running coordinator binary rejects the edited config (--validate-config)")
            # From here edited bytes may be on disk: any failure restores and
            # proves. The coordinator restarts first, so the gateway ceiling
            # is never above the coordinator walls.
            # A gateway-only edit (an output limit) restarts only the gateway
            # when the coordinator already booted with its files.
            restart_coordinator = bool(coord) or not applied(args)
            try:
                for path, _, _, _ in targets:
                    install(tmps[path], path)
                    del tmps[path]
                if restart_coordinator:
                    restart(args, pid)
                sc_restart_gateway(args, gw_pid)
            except Exception as exc:
                sc_rollback(args, targets, backup, exc)
        finally:
            for tmp in tmps.values():
                if os.path.lexists(tmp):
                    os.unlink(tmp)
        result["restarted"] = ["coordinator", "gateway"] if restart_coordinator else ["gateway"]
        print(json.dumps(result, sort_keys=True))


def main(argv):
    if argv[:1] == ["validate-vision-qualification"]:
        # Local, read-only (OUT, when given, is a new 0600 file holding the
        # canonical record for staging): prints only the field count and the
        # entry sha256. A record that is not private (read_private_record) is
        # refused here, the one authoritative check.
        if len(argv) not in (2, 3):
            sys.stderr.write("usage: pearl-cli-config.py validate-vision-qualification PATH [OUT]\n")
            sys.exit(2)
        try:
            print(json.dumps(validate_vq_file(argv[1], argv[2] if len(argv) == 3 else None), sort_keys=True))
        except Refused as exc:
            sys.stderr.write("pearl-cli-config: REFUSED: %s\n" % exc)
            sys.exit(3)
        except OSError as exc:
            sys.stderr.write("pearl-cli-config: REFUSED: record unreadable (%s)\n" % type(exc).__name__)
            sys.exit(3)
        return
    if argv[:1] == ["validate-router-backend"]:
        # Local, read-only (OUT, when given, is a new 0600 file holding the
        # canonical router_backend JSON for staging): prints only enabled,
        # model_count, and config_sha256 (never URLs, secrets, or upstream IDs).
        if len(argv) not in (2, 3):
            sys.stderr.write("usage: pearl-cli-config.py validate-router-backend PATH [OUT]\n")
            sys.exit(2)
        try:
            print(json.dumps(validate_rb_file(argv[1], argv[2] if len(argv) == 3 else None), sort_keys=True))
        except Refused as exc:
            sys.stderr.write("pearl-cli-config: REFUSED: %s\n" % exc)
            sys.exit(3)
        except OSError as exc:
            sys.stderr.write("pearl-cli-config: REFUSED: config unreadable (%s)\n" % type(exc).__name__)
            sys.exit(3)
        return
    if argv[:1] == ["validate-reference-operators"]:
        # Local, read-only: prints the count, the sha256 and the hex of the
        # canonical list (the apply argument), never the keys as text. LIST
        # "none" asks to remove the overlay key.
        if len(argv) != 2:
            sys.stderr.write("usage: pearl-cli-config.py validate-reference-operators LIST|none\n")
            sys.exit(2)
        if argv[1].strip() == "none":
            print(json.dumps({"count": 0, "remove": True}, sort_keys=True))
            return
        try:
            ops = ro_parse_arg(argv[1])
        except Refused as exc:
            sys.stderr.write("pearl-cli-config: REFUSED: %s\n" % exc)
            sys.exit(3)
        print(json.dumps({"count": len(ops), "sha256": ro_digest(ops), "hex": ro_canonical(ops).hex()},
                         sort_keys=True))
        return
    if argv[:1] == ["validate-corpus"]:
        # Local, read-only: used by the ops entry point and the corpus generator.
        if len(argv) != 2:
            sys.stderr.write("usage: pearl-cli-config.py validate-corpus PATH\n")
            sys.exit(2)
        try:
            print(json.dumps(validate_corpus_file(argv[1]), sort_keys=True))
        except Refused as exc:
            sys.stderr.write("pearl-cli-config: REFUSED: %s\n" % exc)
            sys.exit(3)
        except OSError as exc:
            sys.stderr.write("pearl-cli-config: REFUSED: corpus unreadable (%s)\n" % type(exc).__name__)
            sys.exit(3)
        return
    p = argparse.ArgumentParser()
    p.add_argument("cmd", choices=["apply", "ci-facts", "apply-compute-integrity", "vq-facts",
                                   "apply-vision-qualification", "buc-facts", "apply-buyer-ux-conformance",
                                   "sc-facts", "apply-stream-ceiling", "ro-facts",
                                   "apply-reference-operators", "rb-facts", "apply-router-backend"])
    p.add_argument("--config", required=True)
    p.add_argument("--overlay", required=True)
    p.add_argument("--unit", required=True)
    p.add_argument("--install-root", required=True)
    p.add_argument("--guard", required=True)
    p.add_argument("--guard-sha256", required=True)
    p.add_argument("--updater-lock", required=True)
    p.add_argument("--backup-root", required=True)
    p.add_argument("--healthz", required=True)
    p.add_argument("--proc", default="/proc")
    p.add_argument("--privacy-setup", nargs=3, metavar=("DIR", "KEY", "KEY_SHA256"))
    p.add_argument("--recommend", nargs=2, metavar=("VERSION", "TARGET_ID"))
    p.add_argument("--revoke", nargs="+", metavar="ID")
    p.add_argument("--ci-corpus", metavar="PATH")
    p.add_argument("--ci-staged", metavar="PATH")
    p.add_argument("--ci-sha256", metavar="SHA256")
    p.add_argument("--vq-staged", metavar="PATH")
    p.add_argument("--vq-sha256", metavar="SHA256")
    p.add_argument("--buc-path", metavar="PATH")
    p.add_argument("--buc-staged", metavar="PATH")
    p.add_argument("--buc-sha256", metavar="SHA256")
    p.add_argument("--ro-hex", metavar="HEX")
    p.add_argument("--ro-sha256", metavar="SHA256")
    p.add_argument("--ro-remove", action="store_true")
    p.add_argument("--gateway-config", metavar="PATH")
    p.add_argument("--gateway-unit", metavar="UNIT")
    p.add_argument("--gateway-healthz", metavar="URL")
    p.add_argument("--rb-staged", metavar="PATH")
    p.add_argument("--rb-sha256", metavar="SHA256")
    args = p.parse_args(argv)
    try:
        if args.cmd == "apply":
            apply(args)
        elif args.cmd in ("sc-facts", "apply-stream-ceiling", "rb-facts", "apply-router-backend"):
            if not re.match(r"^/[A-Za-z0-9._/-]+$", args.gateway_config or "") or \
                    not re.match(r"^[A-Za-z0-9@._-]+$", args.gateway_unit or "") or \
                    not re.match(r"^http://(127\.0\.0\.1|\[::1\]|localhost):[0-9]+/[A-Za-z0-9._/-]*$",
                                 args.gateway_healthz or ""):
                raise Refused("--gateway-config (absolute path), --gateway-unit and --gateway-healthz (loopback) "
                              "are required")
            if args.cmd == "sc-facts":
                sc_facts(args)
            elif args.cmd == "apply-stream-ceiling":
                apply_stream_ceiling(args)
            elif args.cmd == "rb-facts":
                rb_facts(args)
            else:
                if not args.rb_staged or not LOWER_HEX64.match(args.rb_sha256 or ""):
                    raise Refused("--rb-staged and --rb-sha256 are required")
                apply_router_backend(args)
        elif args.cmd == "ro-facts":
            ro_facts(args)
        elif args.cmd == "apply-reference-operators":
            if args.ro_remove:
                if args.ro_hex or args.ro_sha256:
                    raise Refused("--ro-remove takes no --ro-hex or --ro-sha256")
            elif not re.match(r"^(?:[0-9a-f]{2})+$", args.ro_hex or "") or not LOWER_HEX64.match(args.ro_sha256 or ""):
                raise Refused("--ro-hex and --ro-sha256 (or --ro-remove) are required")
            apply_reference_operators(args)
        elif args.cmd == "vq-facts":
            vq_facts(args)
        elif args.cmd == "apply-vision-qualification":
            if not args.vq_staged or not LOWER_HEX64.match(args.vq_sha256 or ""):
                raise Refused("--vq-staged and --vq-sha256 are required")
            apply_vision_qualification(args)
        elif args.cmd in ("buc-facts", "apply-buyer-ux-conformance"):
            if not args.buc_path or not re.match(r"^/[A-Za-z0-9._/-]+$", args.buc_path):
                raise Refused("--buc-path must be an absolute plain path")
            if args.cmd == "buc-facts":
                buc_facts(args)
            elif not args.buc_staged or not LOWER_HEX64.match(args.buc_sha256 or ""):
                raise Refused("--buc-staged and --buc-sha256 are required")
            else:
                apply_buyer_ux_conformance(args)
        elif not args.ci_corpus:
            raise Refused("--ci-corpus is required")
        elif args.cmd == "ci-facts":
            ci_facts(args)
        elif not args.ci_staged or not re.match(r"^[0-9a-f]{64}$", args.ci_sha256 or ""):
            raise Refused("--ci-staged and --ci-sha256 are required")
        else:
            apply_compute_integrity(args)
    except Refused as exc:
        sys.stderr.write("pearl-cli-config: REFUSED: %s\n" % exc)
        sys.exit(3)
    except Exception as exc:
        # Exception text could quote config or environment; print the type only.
        sys.stderr.write("pearl-cli-config: FAILED: %s\n" % type(exc).__name__)
        sys.exit(1)


if __name__ == "__main__":
    main(sys.argv[1:])
