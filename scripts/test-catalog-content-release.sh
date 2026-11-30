#!/usr/bin/env bash
# Hermetic tests for scripts/catalog-content-release.sh (#1688 C4-C7).
#
# No Pearl, no canary Mac, no root. A throwaway git repo holds the reviewed
# tooling + committed release; a fake ssh runs Pearl commands locally with the
# Pearl paths rewritten into a temp root (like test-autotune-activate.sh); a
# Python coordinator stub serves the loopback buyer/provider/canary-status HTTP
# surfaces, reloads on SIGHUP and writes a fake journal; fake journalctl,
# systemctl, systemd-run, launchctl and lsof close the loop. catalog-release.py
# is a stub here (signed fixtures cannot be mutated) that asserts every
# argument/path the lane hands content-gate and delegates buyer-serving-set to
# the real script; its real content-gate is covered by
# scripts/tests/test_catalog_content_gate.py.
#
# Cases: preflight GO; NO_GO for wrong lane, closure miss (content-gate), dry-load failure,
# coverage loss (and GO with a logged override), config content drift (bytes,
# mtime-preserved bytes, missing applied-config record), working tree vs commit
# mismatch, evidence (e) buyer-serving set (new Tier-2 pin, listed ->
# recommendable, serving hash changed, each NO_GO while a connected provider
# serves the model and owed (GO, deploy logs it, re-checked under the lease)
# while none does; a dropped exclusion of a pinned model is GO; live release
# with no reviewed commit), missing canary evidence; deploy happy path (row hash changed
# -> autotune --apply first); refusal under the lease when the live-binary
# dry-load flips to failure or the staged bytes differ from the commit;
# rollback on evidence (a), (b) (+ no applied-config record from this HUP), (c)
# (+ retention of an adopted release), (d) (a rejection of a catalog admissible
# before the HUP fails even at an unchanged rate; a chronically inadmissible
# catalog passes); rollback re-HUP rejected -> controlled restart; restart
# failure -> runbook exit 5; an interrupt while the publish is in flight still
# rolls back (state read through the lease); a lease runner lost after
# activation -> exit 6, no rollback; a held renewal/deploy lock -> refusal.
#
# #1693 pricing releases (the stub coordinator checks real parity of the live
# yaml rate_card against the served card on every boot/HUP, counts billing
# snapshots and writes rate_table_sha256 / signed_rate_card_sha256 /
# autotune_release_id / billing_snapshot_id): preflight GO with the pricing
# verdict and price table; commit block mismatch, dry-load parity mismatch,
# foreign recovery state, installed-writer hash mismatch, pricing keys in the
# overlay, a pre-#1693 coordinator record, an unacknowledged move seen only in
# the request log and a present journal -> NO_GO with nothing changed; deploy
# without / with a wrong ack -> refused; happy path (yaml spliced 0640, record
# digests, journal finalized, gateway converged; not converged -> alert only);
# yaml moved under the lock -> refused pre-mutation; HUP rejected, billing txn
# failure (half-applied HUP) and evidence (a) failure -> yaml + current +
# window rolled back together with a prior record; interrupt during the
# publish -> journal-driven rollback; lease lost -> no rollback, journal kept,
# --recover-pricing-txn restores; a name pinned by --preflight-verdict keeps
# the ack valid when a new name appears.
# Every lease-mode Pearl mutation runs through the lease runner (the fake ssh
# rewrites the scripts the runner decodes, like any other remote command).
set -euo pipefail
# GNU mv has -T (no-target-directory); BSD/macOS mv lacks it, where -h
# (do not follow a symlinked target) is the equivalent for the swap.
if mv --version >/dev/null 2>&1; then export AA_MV_TF="mv -Tf"; else export AA_MV_TF="mv -hf"; fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
T="$(mktemp -d)"
T="$(cd "$T" && pwd -P)"
STUB_PID=""
LOCK_PID=""
cleanup() {
  [ -z "$STUB_PID" ] || { kill "$STUB_PID" 2>/dev/null; wait "$STUB_PID" 2>/dev/null; } || true
  [ -z "$LOCK_PID" ] || { kill "$LOCK_PID" 2>/dev/null; wait "$LOCK_PID" 2>/dev/null; } || true
  pkill -f "$T/" >/dev/null 2>&1 || true
  rm -rf "$T"
}
trap cleanup EXIT
fail() {
  printf '[test-catalog-content-release] FAIL: %s\n' "$*" >&2
  [ ! -s "${CCR_TEST_CTL:-/nonexistent}/dryload.stderr" ] || { echo "--- dry-load stub stderr:" >&2; tail -n 20 "$CCR_TEST_CTL/dryload.stderr" >&2; }
  exit 1
}

# #1705: the dry-load validation root carries the live row-continuity list.
grep -qF 'install -m 0640 "$root/.row-continuity-target" "$scratch/check/.row-continuity-target"' "$(dirname "$0")/catalog-content-release.sh" ||
  fail "dry-load must carry the live .row-continuity-target into the validation root"
note() { printf '[test-catalog-content-release] %s\n' "$*"; }

export CCR_UID; CCR_UID="$(id -u)"
free_port() { python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1]);s.close()'; }
export BUYER_PORT PROVIDER_PORT CANARY_PORT
BUYER_PORT="$(free_port)"; PROVIDER_PORT="$(free_port)"; CANARY_PORT="$(free_port)"
OPKEY="op-key-0123456789abcdefghijklmnopqrstuvwxyz"
CANARY_ID="canary-provider-1"

# ---------------------------------------------------------------------------
# Fake tools.
# ---------------------------------------------------------------------------
mkdir -p "$T/bin"
cat >"$T/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -u
while [ $# -gt 0 ]; do
  case "$1" in -o|-i|-p) shift 2 ;; -*) shift ;; *) break ;; esac
done
host="$1"; shift
cmd="$*"
if [ "$host" = canary.test ]; then
  printf '%s\n' "${cmd%%$'\n'*}" >>"$CCR_TEST_CTL/canary-ssh.log"
  export HOME="$CCR_CANARY_HOME"
  case "$cmd" in
    "python3 -"*) sed -e "s#/usr/sbin/lsof#lsof#g" | bash -c "$cmd" ;;
    *) exec bash -c "$cmd" ;;
  esac
  exit $?
fi
cmd="$(printf '%s\n' "$cmd" | pearl-rw)"
# The pricing helper reads its Pearl paths from the environment.
export MACPROVIDER_ROOT="$CCR_FAKE/opt/macprovider" MACPROVIDER_ETC_ROOT="$CCR_FAKE/etc/macprovider" \
  MACPROVIDER_RUN_ROOT="$CCR_FAKE/run/macprovider" MACPROVIDER_UPDATER_STATE_ROOT="$CCR_FAKE/var/lib/macprovider-pearl-updater" \
  MACPROVIDER_GLOBAL_DEPLOY_LOCK_FILE="$CCR_FAKE/run/lock/macprovider-pearl-updater.lock" \
  MACPROVIDER_DEPLOY_LOCK_FILE="$CCR_FAKE/opt/macprovider/.coordinator-deploy.lock" \
  MACPROVIDER_COORDINATOR_URL="http://127.0.0.1:$BUYER_PORT" MACPROVIDER_REQUIRED_UID="$CCR_UID" \
  MACPROVIDER_COORDINATOR_HEALTHZ_URL="http://127.0.0.1:$PROVIDER_PORT/healthz" \
  MACPROVIDER_BOOT_ID_FILE="$CCR_FAKE/boot_id"
case "$cmd" in
  "bash -s"*) pearl-rw | bash -c "$cmd" ;;
  # Pearl runs GNU tar: AppleDouble ._<name> members land as regular files
  # (a macOS bsdtar extract would fold them back into xattrs and hide them).
  "tar -xf - -C "*)
    dest="$(printf '%s' "${cmd#tar -xf - -C }" | tr -d "'")"
    exec python3 -c 'import sys, tarfile; tarfile.open(fileobj=sys.stdin.buffer, mode="r|").extractall(sys.argv[1], filter="tar")' "$dest" ;;
  # The lock validator's Pearl paths live in its body (not sha-pinned).
  "cat >"*pearl_autotune_deploy_lock.py*) pearl-rw | bash -c "$cmd" ;;
  *) exec bash -c "$cmd" ;;
esac
SSH
# Pearl paths -> the temp root, for commands, scripts, and (via the lease
# runner's decode steps) every script and argument sent through the lease.
cat >"$T/bin/pearl-rw" <<'RW'
#!/usr/bin/env bash
exec sed -E \
      -e "s#/opt/macprovider/#$CCR_FAKE/opt/macprovider/#g" \
      -e "s#/etc/macprovider/#$CCR_FAKE/etc/macprovider/#g" \
      -e "s#/etc/systemd/system/#$CCR_FAKE/etc/systemd/system/#g" \
      -e "s#/usr/local/#$CCR_FAKE/usr/local/#g" \
      -e "s#\"/opt\"#\"$CCR_FAKE/opt\"#g" \
      -e "s#/run/lock/#$CCR_FAKE/run/lock/#g" \
      -e "s#/var/lib/macprovider-pearl-updater/#$CCR_FAKE/var/lib/macprovider-pearl-updater/#g" \
      -e "s#install -d -o macprovider -g macprovider -m 0750 /var/lib/macprovider#mkdir -p $CCR_FAKE/var/lib/macprovider#g" \
      -e "s#/var/lib/macprovider/#$CCR_FAKE/var/lib/macprovider/#g" \
      -e "s#/run/macprovider/#$CCR_FAKE/run/macprovider/#g" \
      -e "s#os\\.fchown\\(fd, 0, 0\\)#pass#g" \
      -e "s#/tmp/macprovider-content-#$CCR_RTMP/macprovider-content-#g" \
      -e "s#/proc/\\\$pid/environ#$CCR_FAKE/proc-environ#g" \
      -e "s#127\\.0\\.0\\.1:8443#127.0.0.1:$BUYER_PORT#g" \
      -e "s#127\\.0\\.0\\.1:8444#127.0.0.1:$PROVIDER_PORT#g" \
      -e "s#\"\\\$window\" (plan|apply|restore|coverage) #\"\$window\" \\1 --required-uid $CCR_UID --group $CCR_GID #g" \
      -e "s#chown (-R )?root:[a-z]+#:#g" \
      -e "s#mv -Tf#$AA_MV_TF#g" \
      -e "s#/tmp/macprovider-activation-lease\\.#$CCR_FAKE/tmp/macprovider-activation-lease.#g" \
      -e "s#base64 -d >\"\\\$work/cmd\"#base64 -d | pearl-rw >\"\\\$work/cmd\"#g" \
      -e "s#\\| base64 -d\\)\"; fi#| base64 -d | pearl-rw)\"; fi#g" \
      -e "s#st_uid != 0#st_uid != $CCR_UID#g" \
      -e "s#st_gid != 0#st_gid != $CCR_GID#g"
RW
cat >"$T/bin/rsync" <<'RSYNC'
#!/usr/bin/env bash
set -eu
args=("$@"); n=${#args[@]}
src="${args[$((n-2))]}"; dst="${args[$((n-1))]}"; dst="${dst#*:}"
dst="$(printf '%s' "$dst" | sed "s#/opt/macprovider/#$CCR_FAKE/opt/macprovider/#")"
mkdir -p "$dst"; cp -R "$src"/. "$dst"
# Simulate the staged bytes changing after preflight (not the reviewed commit's).
if [ -e "$CCR_TEST_CTL/tamper-upload" ]; then printf ' ' >>"$dst/demand-rank.json"; fi
RSYNC
# `date +%s` is how the lane reads Pearl's clock (T_HUP is its first call):
# journal-before-hup plants one catalog_incompatible event just before it.
cat >"$T/bin/date" <<'DATE'
#!/usr/bin/env bash
if [ "${1:-}" = "+%s" ] && [ -e "${CCR_TEST_CTL:-/nonexistent}/journal-before-hup" ]; then
  rm -f "$CCR_TEST_CTL/journal-before-hup"
  # Answer the clock read ourselves so the planted event is provably before T_HUP.
  exec python3 - <<'PY'
import json, os, time
t = int(time.time())
ctl = os.environ["CCR_TEST_CTL"]
rid, sha = open(os.path.join(ctl, "incompat-key")).read().split() if os.path.exists(os.path.join(ctl, "incompat-key")) else ("chronic-release", "cd" * 32)
line = {"level": "warn", "catalog_release_id": rid, "catalog_candidate_sha256": sha,
        "message": "provider catalog release is incompatible with coordinator"}
with open(os.path.join(os.environ["CCR_FAKE"], "journal.log"), "a") as fh:
    fh.write("%.6f pearl coordinator[1]: %s\n" % (t - 0.5, json.dumps(line, sort_keys=True)))
print(t)
PY
fi
exec /bin/date "$@"
DATE
cat >"$T/bin/flock" <<'FLOCK'
#!/usr/bin/env python3
import fcntl, os, subprocess, sys
args = sys.argv[1:]
mode = fcntl.LOCK_EX
while args and args[0].startswith("-"):
    flag = args.pop(0)
    if flag in ("-n", "--nonblock"):
        mode |= fcntl.LOCK_NB
target, cmd = args[0], args[1:]
fd = int(target) if target.isdigit() and not cmd else os.open(target, os.O_RDONLY | os.O_CREAT, 0o600)
try:
    fcntl.flock(fd, mode)
except BlockingIOError:
    sys.exit(1)
sys.exit(subprocess.call(cmd) if cmd else 0)
FLOCK
cat >"$T/bin/sha256sum" <<'SHA'
#!/bin/sh
exec shasum -a 256 "$@"
SHA
printf '#!/bin/sh\nexit 0\n' >"$T/bin/logger"
cat >"$T/bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
case "$*" in
  *"-p MainPID"*)
    [ ! -e "$CCR_TEST_CTL/coord-stopped" ] || { echo 0; exit 0; }
    # The publish is the only caller with a staged .incoming-* release.
    if [ -e "$CCR_TEST_CTL/publish-slow" ] && ls -d "$CCR_FAKE"/opt/macprovider/autotune/releases/.incoming-* >/dev/null 2>&1; then
      rm -f "$CCR_TEST_CTL/publish-slow"; touch "$CCR_TEST_CTL/publish-started"; sleep 3
    fi
    cat "$CCR_FAKE/coordinator.pid" ;;
  *ExecMainStartTimestamp*) printf '@%s\n' "$(cat "$CCR_FAKE/start")" ;;
  *"-p Requires"*) echo "system.slice macprovider-coordinator-deploy-recovery.service" ;;
  *"-p Wants"*) [ -e "$CCR_TEST_CTL/no-closer-want" ] || echo "network-online.target macprovider-coordinator-pricing-close.service" ;;
  *"-p LoadState"*) echo loaded ;;
  *"-p ActiveState"*) if [ -e "$CCR_TEST_CTL/coord-stopped" ]; then echo inactive; else echo active; fi ;;
  restart*)
    [ ! -e "$CCR_TEST_CTL/restart-fails" ] || exit 1
    rm -f "$CCR_TEST_CTL/coord-stopped"
    kill -USR1 "$(cat "$CCR_FAKE/coordinator.pid")"; sleep 1 ;;
  is-active*) exit 0 ;;
  *) echo "fake systemctl: unsupported $*" >&2; exit 1 ;;
esac
SYSTEMCTL
# systemd-run: runs the command locally. As User=macprovider it enforces the
# service user's access to the Pearl paths it is handed (the lock helper dir
# and the pricing candidate dir are root-owned on Pearl): every directory on
# the path below its Pearl root must be group/other-traversable and the file
# group/other-readable, else "permission denied" (#1693 E2 V1). Pearl roots
# are the real /tmp and the harness stand-ins for Pearl's / ($CCR_FAKE) and
# /tmp ($CCR_RTMP); the harness dirs above a stand-in are not Pearl paths
# (on Linux $T is a 0700 mktemp dir under /tmp). service-user-denied denies
# the real /tmp paths only (the candidate), as the service user losing
# access to the whole fake Pearl is not the scenario it models.
cat >"$T/bin/systemd-run" <<'RUN'
#!/usr/bin/env bash
user=""
while [ $# -gt 0 ]; do
  case "$1" in -p) case "$2" in User=*) user="${2#User=}" ;; esac; shift 2 ;; -*) shift ;; *) break ;; esac
done
if [ "$user" = macprovider ]; then
  python3 - "$@" <<'PY' || exit 1
import json, os, stat, sys
denied = os.path.exists(os.path.join(os.environ.get("CCR_TEST_CTL", "/nonexistent"), "service-user-denied"))
roots = [(os.environ[k], False) for k in ("CCR_FAKE", "CCR_RTMP") if os.environ.get(k)] + [("/tmp", True)]
roots.sort(key=lambda r: -len(r[0]))
for arg in sys.argv[1:]:
    match = next((r for r in roots if arg.startswith(r[0] + "/")), None)
    if match is None:
        continue
    cur, real_tmp = match
    for part in arg[len(cur) + 1:].split("/"):
        cur += "/" + part
        if not os.path.exists(cur):
            continue
        mode = os.stat(cur).st_mode
        need = 0o011 if stat.S_ISDIR(mode) else 0o044
        if (denied and real_tmp) or not mode & need:
            print(json.dumps({"ok": False, "errors": ["open %s: permission denied" % arg]}))
            sys.exit(1)
PY
fi
exec "$@"
RUN
cat >"$T/bin/journalctl" <<'JOURNAL'
#!/usr/bin/env python3
import sys
args = sys.argv[1:]
since, until, fmt = 0.0, float("inf"), "short"
for i, a in enumerate(args):
    if a == "--since":
        since = float(args[i + 1].lstrip("@"))
    if a == "--until":
        until = float(args[i + 1].lstrip("@"))
    if a == "-o":
        fmt = args[i + 1]
import os
for line in open(os.path.join(os.environ["CCR_FAKE"], "journal.log"), encoding="utf-8"):
    epoch = float(line.split(" ", 1)[0])
    if epoch < since or epoch > until:
        continue
    sys.stdout.write(line.split(": ", 1)[1] if fmt == "cat" else line)
JOURNAL
cat >"$T/bin/launchctl" <<'LAUNCHCTL'
#!/usr/bin/env python3
import json, os, sys
ctl, fake = os.environ["CCR_TEST_CTL"], os.environ["CCR_FAKE"]
args = sys.argv[1:]
if args[0] == "print":
    print("pid = %s" % open(os.path.join(fake, "coordinator.pid")).read().strip())
elif args[0] == "kickstart":
    with open(os.path.join(ctl, "canary-restarts.log"), "a") as fh:
        fh.write("kickstart\n")
    def come_up():
        state_path = os.path.join(ctl, "canary-state.json")
        state = json.load(open(state_path))
        served = json.load(open(os.path.join(fake, "served.json")))
        state.update(served, session=state["session"] + 1)
        json.dump(state, open(state_path, "w"))
    load = os.path.join(ctl, "canary-load-seconds")
    if os.path.exists(load):
        # A large model: the canary comes up on the new release only after
        # the load, detached so the restart itself returns at once.
        if os.fork() == 0:
            os.setsid()
            null = os.open(os.devnull, os.O_RDWR)
            for fd in (0, 1, 2):
                os.dup2(null, fd)
            import time
            time.sleep(int(open(load).read()))
            come_up()
            os._exit(0)
    elif not os.path.exists(os.path.join(ctl, "canary-stuck")):
        come_up()
sys.exit(0)
LAUNCHCTL
cat >"$T/bin/lsof" <<'LSOF'
#!/usr/bin/env python3
import os, sys
args = sys.argv[1:]
pid = args[args.index("-p") + 1]
if "txt" in args:
    path = os.path.join(os.environ["CCR_CANARY_HOME"], "macprovider", "macprovider-cli")
    info = os.stat(path)
    print("ftxt\nD%s\ni%d\nn%s" % (hex(info.st_dev), info.st_ino, path))
else:
    print(pid)
LSOF
# #1693 failure injection around the pricing journal's verified/finalize steps
# (the helper itself is sha-pinned, so the shim sits in front of python3).
cat >"$T/bin/python3" <<SH
#!/usr/bin/env bash
case " \$* " in
  *"coordinator-pricing-recover phase verified "*)
    [ ! -e "\${CCR_TEST_CTL:-/nonexistent}/fail-verified" ] || { echo "injected: phase verified failed" >&2; exit 1; } ;;
  *"coordinator-pricing-recover finalize candidate "*)
    if [ -e "\${CCR_TEST_CTL:-/nonexistent}/fail-finalize-once" ]; then
      rm -f "\$CCR_TEST_CTL/fail-finalize-once"; echo "injected: finalize candidate failed" >&2; exit 1
    fi ;;
esac
exec "$(command -v python3)" "\$@"
SH
chmod 0755 "$T"/bin/*
export PATH="$T/bin:$PATH"

# Coordinator daemon stub: loopback HTTP + SIGHUP reload + fake journal.
cat >"$T/coordinator-stub.py" <<'STUB'
import hashlib, http.server, json, os, signal, socketserver, sys, threading, time
from datetime import datetime, timezone
fake, ctl = os.environ["CCR_FAKE"], os.environ["CCR_TEST_CTL"]
opkey = os.environ["CCR_OPKEY"]
current = os.path.join(fake, "opt/macprovider/autotune/current")
FEEDS = {"/v1/autotune-candidates": "autotune-candidates.json", "/v1/demand-rank": "demand-rank.json",
         "/v1/rate-card": "rate-card.json", "/v1/continuous-batching-policy": "continuous-batching-policy.json",
         "/v1/catalog-artifacts": "autotune-artifacts.json",
         "/v1/native-mtp-admission": "native-mtp-admission.json",
         "/v1/native-mtp-artifact-manifest": "native-mtp-artifact-manifest.json",
         "/v1/native-mtp-selftest-bank": "native-mtp-selftest-bank.json"}
state = {"hups": 0, "snap": 1}
lock = threading.Lock()
sys.path.insert(0, os.environ["CCR_T"])
import stubparity  # noqa: E402  real yaml<->card parity, shared with the dry-load stub
CONFIG = os.path.join(fake, "opt/macprovider/coordinator.yaml")

def c(name):
    return os.path.exists(os.path.join(ctl, name))

def journal(obj):
    obj.setdefault("time", datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"))
    with open(os.path.join(fake, "journal.log"), "a") as fh:
        fh.write("%.6f pearl coordinator[%d]: %s\n" % (time.time(), os.getpid(), json.dumps(obj, sort_keys=True)))

def sha(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest() if os.path.exists(path) else ""

def parity_ok():  # buyer.ValidateRuntimeRateCardParity: live yaml rows == current card rows
    try:
        return stubparity.yaml_rows(CONFIG) == stubparity.card_rows(os.path.join(current, "rate-card.json"))
    except Exception:
        return False

def applied(source):  # the coordinator's applied-config record (applied_config.go)
    config = os.path.join(fake, "opt/macprovider/coordinator.yaml")
    overlay = os.path.join(fake, "etc/macprovider/coordinator.pearl-overlays.yaml")
    rec = {"schema": "macprovider.coordinator-applied-config.v1", "config_path": "/opt/macprovider/coordinator.yaml",
           "config_sha256": sha(config), "overlay_path": "/etc/macprovider/coordinator.pearl-overlays.yaml",
           "overlay_sha256": sha(overlay), "loaded_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f000Z"),
           "source": source, "version": "stub"}
    if not c("record-legacy"):  # #1693 C3 fields (a pre-#1693 coordinator lacks them)
        rec.update(rate_table_sha256=stubparity.rate_table_sha(stubparity.yaml_rows(config)),
                   signed_rate_card_sha256=hashlib.sha256(state["files"]["rate-card.json"]).hexdigest(),
                   autotune_release_id=state["version"], billing_snapshot_id=state["snap"])
    os.makedirs(os.path.join(fake, "run/macprovider"), exist_ok=True)
    tmp = os.path.join(fake, "run/macprovider/.applied.tmp")
    open(tmp, "w").write(json.dumps(rec) + "\n")
    os.replace(tmp, os.path.join(fake, "run/macprovider/coordinator-applied-config.json"))

def load(keep_rate_card=False):  # keeps the prior candidate bytes (stale serve)
    m = json.load(open(os.path.join(current, "release.json")))
    files = {}
    for name in os.listdir(current):
        files[name] = open(os.path.join(current, name), "rb").read()
    t2 = files["tier2-catalog.json"]
    with lock:
        if keep_rate_card and "files" in state:
            for n in ("autotune-candidates.json", "autotune-candidates.json.sig"):
                files[n] = state["files"][n]
        state.update(version=m["release_id"], policy=m["policy_version"],
                     cand=m["feeds"]["autotune-candidates.json"]["sha256"],
                     signer=m["feeds"]["autotune-candidates.json"]["signer_key_id"],
                     t2id=json.loads(t2)["catalog_id"], t2sha=hashlib.sha256(t2).hexdigest(), files=files)
        served = {k: state[k] for k in ("version", "policy", "cand", "signer")}
    json.dump({"release_id": served["version"], "policy": served["policy"], "digest": served["cand"],
               "signer": served["signer"]}, open(os.path.join(fake, "served.json"), "w"))

def on_hup(*_):
    if c("stop-on-hup"):  # the operator stops the coordinator instead (#1693 E2 V8)
        os.remove(os.path.join(ctl, "stop-on-hup"))
        open(os.path.join(ctl, "coord-stopped"), "w").close()
        return
    target = json.load(open(os.path.join(current, "release.json")))["release_id"]
    reject = open(os.path.join(ctl, "reject-version")).read().strip() if c("reject-version") else ""
    if reject == target:
        journal({"level": "error", "message": "autotune feed reload rejected; keeping prior catalog and served feeds"})
        return
    if not parity_ok():
        journal({"level": "error", "message": "autotune runtime economics reload rejected: rate-card parity"})
        return
    if c("billing-fail-once"):
        os.remove(os.path.join(ctl, "billing-fail-once"))
        journal({"level": "error", "message": "billing config reload rejected; keeping prior billing config"})
        return
    state["snap"] += 1
    state["hups"] += 1
    load(keep_rate_card=c("serve-stale") and state["hups"] == 1)
    t2sha = "00" * 32 if c("tier2-wrong") else state["t2sha"]
    journal({"level": "info", "event": "autotune_feed_sighup_reload", "autotune_catalog_version": state["version"],
             "tier2_catalog_id": state["t2id"], "tier2_sha256": t2sha,
             "message": "autotune signed feed reloaded without restart"})
    rid, sha = open(os.path.join(ctl, "incompat-key")).read().split() if c("incompat-key") else ("chronic-release", "cd" * 32)
    if c("incompat-after-count") and state["hups"] == 1:
        for _ in range(int(open(os.path.join(ctl, "incompat-after-count")).read())):
            journal({"level": "warn", "catalog_release_id": rid, "catalog_candidate_sha256": sha,
                     "message": "provider catalog release is incompatible with coordinator"})
            journal({"level": "warn", "provider_id": "p", "message": "closing provider connection: catalog_incompatible"})
    if not c("applied-record-stale"):
        applied("sighup")
    journal({"level": "info", "message": "tier2/proof_of_weights config reloaded"})

def on_restart(*_):
    # A slow boot: /healthz does not answer, and (like a coordinator before its
    # handler is installed) a SIGHUP would kill the process.
    delay = float(open(os.path.join(ctl, "restart-delay")).read()) if c("restart-delay") else 0
    try:
        if delay:
            state["booting"] = True
            signal.signal(signal.SIGHUP, signal.SIG_DFL)
            time.sleep(delay)
        if not parity_ok():
            journal({"level": "error", "message": "coordinator boot refused: rate-card parity"})
            return
        state["snap"] += 1
        load()
        applied("boot")
        journal({"level": "info", "message": "coordinator started"})
    finally:
        signal.signal(signal.SIGHUP, on_hup)
        state["booting"] = False

def canary():
    return json.load(open(os.path.join(ctl, "canary-state.json")))

def pool():
    cs = canary()
    entries = [{"provider_id": os.environ["CCR_CANARY_ID"], "catalog_release_id": cs["release_id"],
                "catalog_candidate_sha256": cs["digest"], "hash_status": "hash_verified", "routing_eligible": True,
                "model_id": os.environ["CCR_CANARY_KEY"], "model_hash": "cc" * 32}]
    if c("poolz-extra.json"):
        entries += json.load(open(os.path.join(ctl, "poolz-extra.json")))
    # A provider that connects after the preflight's two /poolz reads (the (e)
    # owed check and coverage): seen first by the deploy's reads under the lease.
    state["poolz_reads"] = state.get("poolz_reads", 0) + 1
    if c("poolz-late.json") and state["poolz_reads"] >= 3:
        entries += json.load(open(os.path.join(ctl, "poolz-late.json")))
    if c("poolz-unavailable-after-hup") and state["hups"] >= 1:
        entries.append({"provider_id": "p2", "catalog_release_id": state["version"], "catalog_candidate_sha256": state["cand"],
                        "hash_status": "catalog_unavailable"})
    return {"pool": entries}

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def send(self, code, body, ctype="application/json"):
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def authed(self):
        return self.headers.get("Authorization") == "Bearer " + opkey
    def do_GET(self):
        port = self.server.server_address[1]
        path, _, query = self.path.partition("?")
        if port == int(os.environ["CANARY_PORT"]):
            cs = canary()
            body = {"provider_id": os.environ["CCR_CANARY_ID"], "network_state": "buyer_serving", "model_loaded": True,
                    "model": os.environ["CCR_CANARY_KEY"],
                    "coordinator": {"connected": True, "session": "sess-%d" % cs["session"]},
                    "catalog": {"state": "live_verified", "release_id": cs["release_id"], "digest": cs["digest"],
                                "signer_key_id": cs["signer"], "policy_version": cs["policy"], "row_identity": "ab" * 32,
                                "source": "baked" if c("canary-baked") else "coordinator",
                                "catalog_key": os.environ["CCR_CANARY_KEY"], "model_id": "org/model"}}
            return self.send(200, json.dumps(body).encode())
        if port == int(os.environ["PROVIDER_PORT"]) and path == "/poolz":
            if not self.authed():
                return self.send(401, b"{}")
            return self.send(200, json.dumps(pool()).encode())
        if path == "/healthz":
            return self.send(503 if state.get("booting") else 200, b"{}")
        with lock:
            files = dict(state["files"]); version = state["version"]
        if path == "/gateway/v1/rate-card":  # the gateway's (cached) public card
            body = state.get("boot_card") if c("gateway-stale") else files.get("rate-card.json")
            return self.send(200, body or b"{}", "application/json")
        if path == "/v1/autotune-release":
            return self.send(200, json.dumps({"status": "live_verified", "release_id": version}).encode())
        if path == "/v1/pool/check":
            if not self.authed():
                return self.send(401, b"{}")
            cs = canary()
            return self.send(200, json.dumps({
                "provider_id": os.environ["CCR_CANARY_ID"], "assigned_id": "sess-%d" % cs["session"], "buyer_serving": True,
                "catalog_evidence_source": "provider_reported", "catalog_admission_mode": "current",
                "catalog_release_id": cs["release_id"], "catalog_policy_version": cs["policy"],
                "catalog_candidate_sha256": cs["digest"], "catalog_signer_key_id": cs["signer"],
                "catalog_row_identity": "ab" * 32}).encode())
        base, sig = (path[:-4], ".sig") if path.endswith(".sig") else (path, "")
        name = FEEDS.get(base)
        if name and name + sig in files:
            return self.send(200, files[name + sig], "application/octet-stream")
        self.send(404, b"{}")

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

load()
state["boot_card"] = state["files"]["rate-card.json"]
applied("boot")
for p in (os.environ["BUYER_PORT"], os.environ["PROVIDER_PORT"], os.environ["CANARY_PORT"]):
    threading.Thread(target=S(("127.0.0.1", int(p)), H).serve_forever, daemon=True).start()
signal.signal(signal.SIGHUP, on_hup)
signal.signal(signal.SIGUSR1, on_restart)
open(os.path.join(fake, "coordinator.pid"), "w").write(str(os.getpid()))
while True:
    time.sleep(0.2)
STUB

# ---------------------------------------------------------------------------
# The reviewed repository (tooling + committed release) at one commit.
# ---------------------------------------------------------------------------
R="$T/repo"
mkdir -p "$R/scripts/lib" "$R/ops/pearl-updater" "$R/phase3-binary/catalog/autotune" "$R/phase3-binary/dist/static"
cp "$root/scripts/catalog-content-release.sh" "$root/scripts/pearl_autotune_deploy_lock.py" \
   "$root/scripts/catalog-verifier-bundle.txt" "$root/scripts/autotune_window.py" \
   "$root/scripts/openrouter_pricing_engine.py" "$root/scripts/cb_release_baselines.py" \
   "$root/scripts/native_mtp_admission_sidecar.py" "$root/scripts/native_mtp_revocation_slots.py" \
   "$root/scripts/buyer_ux_conformance.py" "$root/scripts/sign-catalog.go" "$R/scripts/"
cp "$root/scripts/native_mtp_binding_bundle.py" "$R/scripts/"
# A macOS checkout tags files with extended attributes (com.apple.provenance);
# bsdtar would ship them as AppleDouble ._<name> members, which Pearl's GNU tar
# (emulated by the fake ssh) extracts as extra files beside the reviewed tools.
if command -v xattr >/dev/null 2>&1; then
  xattr -w com.example.ccr-test 1 "$R/scripts/autotune_window.py" "$R/scripts/sign-catalog.go"
fi
cp "$root/scripts/lib/autotune-activate.sh" "$root/scripts/lib/catalog-canary-token.sh" \
   "$root/scripts/lib/catalog-window-override.sh" "$root/scripts/lib/coordinator-config-guard.sh" "$R/scripts/lib/"
cp "$root/ops/pearl-updater/catalog-canary-proof.py" "$R/ops/pearl-updater/"
mkdir -p "$R/phase4-coordinator/dist/systemd"
cp "$root/phase4-coordinator/dist/coordinator-pricing-recover" "$R/phase4-coordinator/dist/"
cat >"$R/scripts/catalog-release.py" <<'CR'
#!/usr/bin/env python3
"""Test stub for catalog-release.py: verdicts are driven by $CCR_TEST_CTL files.

content-gate asserts every argument/path the lane passes (the preflight call
and the under-lock call) and logs which one it validated; buyer-serving-set is
the real script's."""
import collections, hashlib, json, os, pathlib, runpy, subprocess, sys

# The pricing-lane pieces the lane (and its on-host stage) call by name.
_REAL = runpy.run_path(os.environ["CCR_REAL_CR"])
for _name in ("PRICING_RESOLVABLE_NAME", "release_model_names", "names_sha256",
              "pricing_acknowledged_object", "pricing_canonical_bytes", "CatalogError",
              "pricing_move_is_own_row", "_yaml_block_value"):
    globals()[_name] = _REAL[_name]

def main():
    ctl = pathlib.Path(os.environ["CCR_TEST_CTL"])
    cmd, args = sys.argv[1], sys.argv[2:]
    def arg(name):
        return args[args.index(name) + 1] if name in args else None
    def refuse(why):
        print("stub content-gate: " + why, file=sys.stderr)
        sys.exit(1)
    def sha(path):
        return hashlib.sha256(open(path, "rb").read()).hexdigest()
    here = os.path.dirname(os.path.abspath(__file__))
    def tier2_root_error(path):
        # The REAL trust-root resolution, from where this copy of the verifier
        # sits (its default is <here>/../phase4-coordinator/dist/coordinator.yaml,
        # absent beside a shipped bundle on Pearl).
        load = _REAL["load_tier2_trusted_public_key"]
        load.__globals__["COORDINATOR_YAML_PATH"] = pathlib.Path(here, "..", "phase4-coordinator", "dist", "coordinator.yaml")
        try:
            load(None, pathlib.Path(path) if path else None)
        except _REAL["CatalogError"] as exc:
            return "verify-directory: %s" % exc
        return None
    def commit_yaml_sha():
        return hashlib.sha256(subprocess.run(["git", "-C", os.environ["CCR_R"], "show", os.environ["CCR_EXPECT_COMMIT"] + ":phase4-coordinator/dist/coordinator.yaml"],
                                             capture_output=True, check=True).stdout).hexdigest()
    if cmd == "verify-directory":
        # #1693 E2: the REAL trust-root resolution on every call, flag or not
        # (a shipped bundle has no default coordinator.yaml beside it).
        why = tier2_root_error(arg("--tier2-coordinator-config"))
        with open(ctl / "verify-directory-calls.log", "a") as fh:
            fh.write("%s %s %s\n" % (arg("--directory"), arg("--tier2-coordinator-config"), "error" if why else "ok"))
        if why:
            print("catalog-release: ERROR: " + why, file=sys.stderr)
            sys.exit(1)
        sys.exit(1 if (ctl / "verify-fail").exists() else 0)
    if cmd == "check-tier2-binding":
        if (ctl / "closure-fail").exists():
            print("catalog-release: ERROR: serving closure: 1 recommendable rate-carded model(s) have no matching Tier-2", file=sys.stderr)
            sys.exit(1)
        sys.exit(0)
    if cmd in ("buyer-serving-set", "splice-coordinator-rate-card", "extract-coordinator-rate-card-block", "pricing-effective-diff",
               "pricing-only-check"):
        sys.argv[0] = os.environ["CCR_REAL_CR"]
        runpy.run_path(os.environ["CCR_REAL_CR"], run_name="__main__")
    def check_index(path, want_path, stage):
        # The Tier-2 content index must be the one tier2-content-index built
        # from the reviewed commit, at the expected location for each phase.
        if path is None or os.path.normpath(path) != os.path.normpath(want_path):
            refuse("%s --tier2-content-index must be %r, got %r" % (stage, want_path, path))
        if not (ctl / "t2index.sha").exists() or sha(path) != (ctl / "t2index.sha").read_text():
            refuse("%s Tier-2 content index bytes are not the reviewed commit's" % stage)
        with open(ctl / "t2index-calls.log", "a") as fh:
            fh.write(stage + "\n")
    if cmd == "tier2-content-index":
        if arg("--rev") != os.environ["CCR_EXPECT_COMMIT"] or not arg("--repo") or not arg("--ledger"):
            refuse("tier2-content-index must walk the reviewed commit: %r" % args)
        if sha(arg("--ledger")) != os.environ["CCR_EXPECT_LEDGER_SHA"]:
            refuse("tier2-content-index --ledger is not the commit's ledger")
        body = json.dumps({"stub-index": arg("--rev")}, sort_keys=True)
        (ctl / "t2index.sha").write_text(hashlib.sha256(body.encode()).hexdigest())
        sys.stdout.write(body)
        sys.exit(0)
    if cmd == "compare-live":
        check_index(arg("--tier2-content-index"),
                    os.path.join(os.path.dirname(arg("--ledger") or "."), "tier2-content-index.json"), "compare-live")
        live = json.loads((pathlib.Path(arg("--live")) / "release.json").read_text())
        rel = json.loads((pathlib.Path(arg("--incoming")) / "release.json").read_text())
        if (ctl / "compare-regression").exists():
            print(json.dumps({"verdict": "regression", "reasons": ["stub"], "live_release_id": live["release_id"],
                              "incoming_release_id": rel["release_id"]}))
            sys.exit(3)
        matched = (ctl / "compare-match").read_text().strip() if (ctl / "compare-match").exists() else live["release_id"]
        print(json.dumps({"verdict": "descends", "reasons": ["stub"], "matched_ledger_release": matched,
                          "live_release_id": live["release_id"], "incoming_release_id": rel["release_id"]}))
        sys.exit(0)
    if cmd == "content-gate":
        release, live_dir, ledger, commit = arg("--release"), arg("--live"), arg("--ledger"), arg("--commit")
        if not release or not live_dir:
            refuse("--release and --live are required")
        rel = json.loads((pathlib.Path(release) / "release.json").read_text())
        live = json.loads((pathlib.Path(live_dir) / "release.json").read_text())
        if rel["release_id"] != os.environ["CCR_EXPECT_REL_ID"]:
            refuse("--release is %s, not the reviewed release" % rel["release_id"])
        if live["release_id"] != os.environ["CCR_EXPECT_LIVE_ID"]:
            refuse("--live is %s, not the live release" % live["release_id"])
        if commit is not None:
            if ledger is not None or commit != os.environ["CCR_EXPECT_COMMIT"]:
                refuse("preflight call must pass exactly the reviewed --commit")
            if os.path.basename(release) != "release" or os.path.basename(live_dir) != "live":
                refuse("preflight call must judge the assembled release against the fetched live release")
            stage = "preflight"
            check_index(arg("--tier2-content-index"), os.path.join(os.path.dirname(release), "gate", "tier2-content-index.json"), stage)
            want_root = os.path.join(os.path.dirname(release), "gate", "tier2-trust-root.yaml")
        else:
            catalog = os.path.normpath(os.path.join(here, "..", "phase3-binary", "catalog", "autotune"))
            want_live = os.path.join(os.environ["CCR_FAKE"], "opt/macprovider/autotune/current")
            releases = os.path.join(os.environ["CCR_FAKE"], "opt/macprovider/autotune/releases")
            if ledger is None or os.path.normpath(ledger) != os.path.join(catalog, "release-ledger.json"):
                refuse("under-lock --ledger must be the shipped commit ledger, got %r" % ledger)
            if sha(ledger) != os.environ["CCR_EXPECT_LEDGER_SHA"]:
                refuse("under-lock ledger bytes are not the commit's")
            exclusions = os.path.join(catalog, "not-buyer-serving.json")
            if not os.path.isfile(exclusions) or sha(exclusions) != os.environ["CCR_EXPECT_EXCL_SHA"]:
                refuse("under-lock exclusions beside the verifier are not the commit's")
            if live_dir != want_live:
                refuse("under-lock --live must be the live current, got %r" % live_dir)
            if os.path.dirname(release) != releases or not os.path.basename(release).startswith(".incoming-"):
                refuse("under-lock --release must be the staged incoming dir, got %r" % release)
            stage = "under-lock"
            check_index(arg("--tier2-content-index"), os.path.join(here, "..", "tier2-content-index.json"), stage)
            want_root = os.path.join(here, "..", "tier2-trust-root.yaml")
        # #1693 E2 V1: verify-directory's Tier-2 trust root, resolved for real.
        why = tier2_root_error(arg("--tier2-coordinator-config"))
        if why:
            print(json.dumps({"ok": False, "lane": "invalid-release", "reasons": [why], "release_id": rel["release_id"],
                              "live_release_id": live["release_id"], "changed": {}, "pricing": {}, "commit_block_sha256": None,
                              "pricing_diff_sha256": None}))
            sys.exit(3)
        root_arg = arg("--tier2-coordinator-config")
        if os.path.realpath(root_arg) != os.path.realpath(want_root) or sha(root_arg) != commit_yaml_sha():
            refuse("%s --tier2-coordinator-config must be the commit's coordinator.yaml at %r, got %r" % (stage, want_root, root_arg))
        with open(ctl / "gate-calls.log", "a") as fh:
            fh.write(stage + " ok\n")
        lane = (ctl / "lane").read_text().strip() if (ctl / "lane").exists() else "catalog-content"
        ok = lane == "catalog-content" and not (ctl / "closure-fail").exists()
        reasons = [] if ok else ["stub: lane " + lane] if lane != "catalog-content" else ["serving closure: 1 recommendable rate-carded model(s) have no matching Tier-2 pin"]
        # #1693: the REAL pricing scope and commit-block binding.
        by_lane = collections.defaultdict(list)
        repo = pathlib.Path(__file__).resolve().parents[1]
        if commit is not None:
            ack = subprocess.run(["git", "-C", str(repo), "show", commit + ":phase3-binary/catalog/autotune/acknowledged-pricing-moves.json"],
                                 capture_output=True).stdout or None
        else:
            ack = open(arg("--acknowledged-moves"), "rb").read() if arg("--acknowledged-moves") else None
        diff = open(arg("--pricing-diff"), "rb").read() if arg("--pricing-diff") else None
        pricing = _REAL["_content_gate_pricing"](pathlib.Path(release), pathlib.Path(live_dir), by_lane, ack, diff, arg("--pricing-diff-sha256"))
        block = None
        if any(pricing.values()):
            if stage == "under-lock" and (ack is None or diff is None):
                refuse("under-lock pricing gate must bind --acknowledged-moves and --pricing-diff")
            if commit is not None:
                block, why = _REAL["content_gate_commit_block"](pathlib.Path(release), commit, repo)
                by_lane["unverified-commit"].extend(why)
        for name in ("unverified-commit", "invalid-release", "pricing-globals", "pricing-unacked-move"):
            if by_lane[name] and ok:
                ok, lane, reasons = False, name, list(by_lane[name])
        print(json.dumps({"ok": ok, "lane": lane, "reasons": reasons,
                          "release_id": rel["release_id"], "live_release_id": live["release_id"], "changed": {},
                          "pricing": pricing, "commit_block_sha256": block,
                          "pricing_diff_sha256": arg("--pricing-diff-sha256") if diff is not None else None}))
        sys.exit(0 if ok else 3)
    sys.exit(0)

if __name__ == "__main__":
    main()
CR
cp "$root/phase3-binary/catalog/autotune/"{release.json,trusted-keys.json,tier2-catalog.json,release-ledger.json,not-buyer-serving.json,acknowledged-pricing-moves.json} "$R/phase3-binary/catalog/autotune/"
# #1693: the tracked coordinator yaml (its rate_card block is what a pricing
# release installs), the pricing helper/units and the guard-bearing writers
# the L2 preflight hashes against their Pearl-installed copies.
cp "$root/phase4-coordinator/dist/coordinator.yaml" "$root/phase4-coordinator/dist/coordinator-deploy-recover.sh" "$R/phase4-coordinator/dist/"
# #1693 E2 V1: the request_log is wherever storage.db_path says (the tracked
# template's coordinator.db, here inside the fake Pearl), never a fixed name.
python3 - "$R/phase4-coordinator/dist/coordinator.yaml" "$T/env/fake/var/lib/macprovider/coordinator.db" <<'PY'
import sys
p, db = sys.argv[1:]
s = open(p).read()
old = '  db_path: "/var/lib/macprovider/coordinator.db"\n'
assert s.count(old) == 1, "tracked storage.db_path moved"
open(p, "w").write(s.replace(old, '  db_path: "%s"\n' % db))
PY
REQUEST_LOG="$T/env/fake/var/lib/macprovider/coordinator.db"
export CCR_R="$R"
cp "$root/phase4-coordinator/dist/systemd/macprovider-coordinator-deploy-recovery.service" \
   "$root/phase4-coordinator/dist/systemd/macprovider-coordinator-deploy-guard.conf" \
   "$root/phase4-coordinator/dist/systemd/macprovider-coordinator-pricing-close.service" "$R/phase4-coordinator/dist/systemd/"
cp "$root/scripts/pricing-lane-installed-writers.txt" "$R/scripts/"
cp "$root/scripts/lib/coordinator_config_guard.py" "$R/scripts/lib/"
cp "$root/ops/pearl-updater/macprovider-pearl-update" "$root/ops/pearl-updater/macprovider-tier2-enforcement-watchdog" "$R/ops/pearl-updater/"
cp "$root/phase3-binary/dist/static/"*.json "$root/phase3-binary/dist/static/"*.sig "$R/phase3-binary/dist/static/"

# The canary serves the first recommendable row; fixtures edit around it.
CANARY_KEY="$(python3 -c 'import json,sys;r=json.load(open(sys.argv[1]))["rows"];print(next(k for k,v in r.items() if v["runtime_status"]=="recommendable"))' "$R/phase3-binary/dist/static/autotune-candidates.json")"
export CCR_CANARY_KEY="$CANARY_KEY" CCR_CANARY_ID="$CANARY_ID" CCR_OPKEY="$OPKEY"

# retarget <dir> <release_id> <candidate-mutation>: new release id + candidate
# bytes, with release.json bound to the new candidate digest.
retarget() {
  python3 - "$1" "$2" "$3" "$CANARY_KEY" <<'PY'
import hashlib, json, pathlib, sys
d, rid, mutation, key = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
cand_path = d / "autotune-candidates.json" if (d / "autotune-candidates.json").exists() else d / "../../dist/static/autotune-candidates.json"
cand = json.loads(cand_path.read_bytes())
cand["version"] = rid
if mutation == "row-hash":
    cand["rows"][key]["model_sha256"] = "ef" * 32
raw = (json.dumps(cand, indent=2, sort_keys=True) + "\n").encode()
cand_path.write_bytes(raw)
m = json.loads((d / "release.json").read_bytes())
m["release_id"] = rid
m["feeds"]["autotune-candidates.json"]["sha256"] = hashlib.sha256(raw).hexdigest()
(d / "release.json").write_text(json.dumps(m, indent=2, sort_keys=True) + "\n")
PY
}
# History: the reviewed commit that produced the LIVE release (its
# not-buyer-serving.json is what evidence (e) judges live with), then the new one.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
retarget "$R/phase3-binary/catalog/autotune" test-live-v1 none
git -C "$R" init -q
git -C "$R" add -A
git -C "$R" commit -qm "live catalog content"
LIVE_COMMIT="$(git -C "$R" rev-parse HEAD)"
retarget "$R/phase3-binary/catalog/autotune" test-new-v1 row-hash
git -C "$R" add -A
git -C "$R" commit -qm "reviewed catalog content"
COMMIT="$(git -C "$R" rev-parse HEAD)"
git -C "$R" update-ref refs/remotes/origin/main "$COMMIT"
export CCR_REAL_CR="$root/scripts/catalog-release.py" CCR_EXPECT_COMMIT="$COMMIT" \
  CCR_EXPECT_REL_ID=test-new-v1 CCR_EXPECT_LIVE_ID=test-live-v1
CCR_EXPECT_LEDGER_SHA="$(shasum -a 256 "$R/phase3-binary/catalog/autotune/release-ledger.json" | cut -d' ' -f1)"
CCR_EXPECT_EXCL_SHA="$(shasum -a 256 "$R/phase3-binary/catalog/autotune/not-buyer-serving.json" | cut -d' ' -f1)"
export CCR_EXPECT_LEDGER_SHA CCR_EXPECT_EXCL_SHA
# A later origin/main commit that re-commits the live release with the given
# not-buyer-serving.json (the newest such commit is what (e) must use).
recommit_live_exclusions() { # <not-buyer-serving.json>
  local idx="$T/live-index" blob_rel blob_ex tree c
  rm -f "$idx"
  GIT_INDEX_FILE="$idx" git -C "$R" read-tree refs/remotes/origin/main
  blob_rel="$(git -C "$R" show "$LIVE_COMMIT:phase3-binary/catalog/autotune/release.json" | git -C "$R" hash-object -w --stdin)"
  blob_ex="$(git -C "$R" hash-object -w "$1")"
  GIT_INDEX_FILE="$idx" git -C "$R" update-index --cacheinfo "100644,$blob_rel,phase3-binary/catalog/autotune/release.json"
  GIT_INDEX_FILE="$idx" git -C "$R" update-index --cacheinfo "100644,$blob_ex,phase3-binary/catalog/autotune/not-buyer-serving.json"
  tree="$(GIT_INDEX_FILE="$idx" git -C "$R" write-tree)"
  c="$(git -C "$R" commit-tree "$tree" -p refs/remotes/origin/main -m "live catalog re-committed")"
  git -C "$R" update-ref refs/remotes/origin/main "$c"
}
NEW_CAND="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["feeds"]["autotune-candidates.json"]["sha256"])' "$R/phase3-binary/catalog/autotune/release.json")"

# #1693: yaml <-> card parity shared by the coordinator stub and the dry-load stub.
export CCR_T="$T"
cat >"$T/stubparity.py" <<'PY'
import hashlib, json, os, runpy
_cr = runpy.run_path(os.environ["CCR_REAL_CR"])
rate_row_for = _cr["rate_row_for"]
block_span = _cr["coordinator_rate_card_block_span"]
def yaml_rows(path):
    return _cr["coordinator_credit_rows"](open(path, encoding="utf-8").read())
def card_rows(path):
    return _cr["pricing_credit_rows"](json.load(open(path))["rows"])
def rate_table_sha(rows):
    return hashlib.sha256(json.dumps(rows, sort_keys=True).encode()).hexdigest()
PY
# Pricing commits on top of COMMIT (same release id, rate-card rows changed):
#   PRICE_COMMIT   qwen3-32b completion C -> C + 10000 (card + tracked yaml)
#   BADBLOCK_COMMIT the card changes but the tracked yaml block does not
#   MOVE_COMMIT    adds row foo-model (its own key needs no acknowledgement)
price_commit() { # <label> <mode>
  python3 - "$R" "$2" <<'PY'
import hashlib, json, pathlib, sys
r, mode = pathlib.Path(sys.argv[1]), sys.argv[2]
card_p = r / "phase3-binary/dist/static/rate-card.json"
yaml_p = r / "phase4-coordinator/dist/coordinator.yaml"
card = json.loads(card_p.read_bytes())
yaml = yaml_p.read_text()
if mode in ("price", "badblock"):
    # Bump whatever the committed card charges, so a later reprice of the
    # row does not break the fixture.
    old = card["rows"]["qwen3-32b"]["completion_rate_per_mtok"]
    card["rows"]["qwen3-32b"]["completion_rate_per_mtok"] = old + 10000
    if mode == "price":
        head, sep, tail = yaml.partition("\n    qwen3-32b:")
        assert sep and f"completion_credits_per_mtok: {old}" in tail
        yaml = head + sep + tail.replace(f"completion_credits_per_mtok: {old}", f"completion_credits_per_mtok: {old + 10000}", 1)
elif mode == "move":
    row = dict(card["rows"]["default"], prompt_rate_per_mtok=70000, prompt_cache_hit_rate_per_mtok=17500, completion_rate_per_mtok=140000)
    card["rows"]["foo-model"] = row
    # The `default:` key line may carry a provenance comment.
    head, sep, tail = yaml.partition("\n    default:")
    assert sep
    yaml = (head + "\n    foo-model:\n      prompt_credits_per_mtok: 70000\n"
            "      prompt_cache_hit_credits_per_mtok: 17500\n      completion_credits_per_mtok: 140000" + sep + tail)
    # SPEC-023-R019 rule 2 (v0.18.1): an added row capturing exactly its own
    # key from `default` needs no acknowledgement (no self-ack entry here).
    ack_p = r / "phase3-binary/catalog/autotune/acknowledged-pricing-moves.json"
    ack = json.loads(ack_p.read_bytes())
    ack["moves"] = []
    ack_p.write_text(json.dumps(ack, indent=2) + "\n")
import os, runpy
card["version"] = runpy.run_path(os.environ["CCR_REAL_CR"])["rate_card_projection_hash"](card)
raw = (json.dumps(card, indent=2, sort_keys=True) + "\n").encode()
card_p.write_bytes(raw)
yaml_p.write_text(yaml)
m_p = r / "phase3-binary/catalog/autotune/release.json"
m = json.loads(m_p.read_bytes())
if "rate-card.json" in m.get("feeds", {}):
    m["feeds"]["rate-card.json"]["sha256"] = hashlib.sha256(raw).hexdigest()
    m_p.write_text(json.dumps(m, indent=2, sort_keys=True) + "\n")
PY
  git -C "$R" add -A
  git -C "$R" commit -qm "$1"
  git -C "$R" rev-parse HEAD
}
PRICE_COMMIT="$(price_commit "pricing correction" price)"
git -C "$R" reset -q --hard "$COMMIT"
BADBLOCK_COMMIT="$(price_commit "card without the yaml block" badblock)"
git -C "$R" reset -q --hard "$COMMIT"
MOVE_COMMIT="$(price_commit "added row" move)"
git -C "$R" reset -q --hard "$LIVE_COMMIT"
# Pricing-only: the live content re-stamped to test-new-v1 with only credit
# rates moved (COMMIT's candidate row-hash change makes PRICE_COMMIT a full
# content release, which keeps the canary gates).
retarget "$R/phase3-binary/catalog/autotune" test-new-v1 none
PRICE_ONLY_COMMIT="$(price_commit "pricing only" price)"
git -C "$R" reset -q --hard "$COMMIT"

# ---------------------------------------------------------------------------
# One fresh fake Pearl + canary per case.
# ---------------------------------------------------------------------------
# SPEC-023 §12.5: a Pearl serving a native-MTP-bound release carries the six
# autotune.native_mtp_* keys, edited in place (docs/runbooks/native-mtp-enablement.md).
native_live_yaml() { # <yaml>: in place, when the committed release binds native-MTP
  if python3 -c 'import json,sys; sys.exit(0 if "native-mtp-admission.json" in json.load(open(sys.argv[1]))["feeds"] else 1)' \
    "$root/phase3-binary/catalog/autotune/release.json"; then
    python3 - "$1" <<'PY'
import sys
path = sys.argv[1]
lines = open(path).read().splitlines()
anchor = next(i for i, line in enumerate(lines) if line.startswith("  catalog_artifacts_sig_path:"))
current = "/opt/macprovider/autotune/current/"
native = [
    "  native_mtp_admission_path: " + current + "native-mtp-admission.json",
    "  native_mtp_admission_sig_path: " + current + "native-mtp-admission.json.sig",
    "  native_mtp_artifact_manifest_path: " + current + "native-mtp-artifact-manifest.json",
    "  native_mtp_selftest_bank_path: " + current + "native-mtp-selftest-bank.json",
    "  native_mtp_selftest_bank_sig_path: " + current + "native-mtp-selftest-bank.json.sig",
    "  native_mtp_revocations_dir: /opt/macprovider/native-mtp-revocations/current",
]
open(path, "w").write("\n".join(lines[:anchor + 1] + native + lines[anchor + 1:]) + "\n")
PY
  fi
}
setup_env() {
  [ -z "$STUB_PID" ] || { kill "$STUB_PID" 2>/dev/null || true; wait "$STUB_PID" 2>/dev/null || true; STUB_PID=""; }
  local E="$T/env"
  rm -rf "$E"; mkdir -p "$E"
  export CCR_FAKE="$E/fake" CCR_TEST_CTL="$E/ctl" CCR_RTMP="$E/rtmp" CCR_CANARY_HOME="$E/canary"
  mkdir -p "$CCR_FAKE/run/lock" "$CCR_FAKE/var/lib" "$CCR_FAKE/etc/macprovider" "$CCR_FAKE/tmp" "$CCR_TEST_CTL" "$CCR_RTMP"
  chmod 0755 "$CCR_RTMP"
  export CCR_GID; CCR_GID="$(python3 -c 'import os,sys;print(os.stat(sys.argv[1]).st_gid)' "$CCR_FAKE")"
  local A="$CCR_FAKE/opt/macprovider/autotune" rel
  mkdir -p "$A/releases"
  chmod 0755 "$CCR_FAKE/opt" "$CCR_FAKE/opt/macprovider"
  for rel in test-old-v1 test-prev-v1 test-live-v1; do
    mkdir -p "$A/releases/$rel-0000000000000000"
    cp "$root/phase3-binary/catalog/autotune/"{release.json,trusted-keys.json,tier2-catalog.json} "$A/releases/$rel-0000000000000000/"
    cp "$root/phase3-binary/dist/static/"*.json "$root/phase3-binary/dist/static/"*.sig "$A/releases/$rel-0000000000000000/"
    retarget "$A/releases/$rel-0000000000000000" "$rel" none
  done
  ln -s releases/test-live-v1-0000000000000000 "$A/current"
  printf 'releases/test-prev-v1-0000000000000000\n' >"$A/.previous-target"
  # CCR_WINDOW_TWO=1: a retained window of two entries.
  [ "${CCR_WINDOW_TWO:-0}" != 1 ] || printf 'releases/test-old-v1-0000000000000000\n' >>"$A/.previous-target"
  # The live base yaml is the tracked yaml the live release was cut with: its
  # rate_card is in parity with the live card (the stub checks it on every HUP).
  git -C "$R" show "$LIVE_COMMIT:phase4-coordinator/dist/coordinator.yaml" >"$CCR_FAKE/opt/macprovider/coordinator.yaml"
  native_live_yaml "$CCR_FAKE/opt/macprovider/coordinator.yaml"
  chmod 0640 "$CCR_FAKE/opt/macprovider/coordinator.yaml"
  touch -t 202001010000 "$CCR_FAKE/opt/macprovider/coordinator.yaml"
  printf 'PATH=/usr/bin\0OPERATOR_KEY=%s\0' "$OPKEY" >"$CCR_FAKE/proc-environ"
  echo boot-1 >"$CCR_FAKE/boot_id"
  # #1693: the Pearl-installed pricing helper/units and guard-bearing writers
  # (the commit's bytes), and a request log with served model names.
  local line installed repo_path
  while IFS= read -r line; do
    installed="${line%%=*}"; repo_path="${line#*=}"
    mkdir -p "$CCR_FAKE$(dirname "$installed")"; cp "$R/$repo_path" "$CCR_FAKE$installed"
  done <<LIST
/opt/macprovider/coordinator-pricing-recover=phase4-coordinator/dist/coordinator-pricing-recover
/etc/systemd/system/macprovider-coordinator-deploy-recovery.service=phase4-coordinator/dist/systemd/macprovider-coordinator-deploy-recovery.service
/etc/systemd/system/macprovider-coordinator.service.d/10-deploy-transaction-guard.conf=phase4-coordinator/dist/systemd/macprovider-coordinator-deploy-guard.conf
/etc/systemd/system/macprovider-coordinator-pricing-close.service=phase4-coordinator/dist/systemd/macprovider-coordinator-pricing-close.service
LIST
  while read -r installed repo_path; do
    case "$installed" in ''|'#'*) continue ;; esac
    mkdir -p "$CCR_FAKE$(dirname "$installed")"; cp "$R/$repo_path" "$CCR_FAKE$installed"
  done <"$R/scripts/pricing-lane-installed-writers.txt"
  chmod 0755 "$CCR_FAKE/opt/macprovider"
  mkdir -p "$CCR_FAKE/var/lib/macprovider" "$CCR_FAKE/var/lib/macprovider-pearl-updater"
  python3 - "$REQUEST_LOG" <<'PY'
import datetime, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE request_log (id INTEGER PRIMARY KEY, ts_utc TEXT NOT NULL, model TEXT NOT NULL)")
now = datetime.datetime.now(datetime.timezone.utc)
recent = (now - datetime.timedelta(days=2)).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
old = (now - datetime.timedelta(days=45)).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
for ts, model in ((recent, "qwen3-32b"), (recent, "mlx-community/Qwen3-32B-4bit"), (recent, "weird name\x01with control"),
                  (old, "ancient-model")):
    con.execute("INSERT INTO request_log (ts_utc, model) VALUES (?, ?)", (ts, model))
con.commit()
PY
  printf '%s\n' "$(( $(date +%s) - 100 ))" >"$CCR_FAKE/start"
  : >"$CCR_FAKE/journal.log"
  # Offline dry-load: the live binary's --validate-autotune-release verdict.
  cat >"$CCR_FAKE/opt/macprovider/coordinator" <<'COORD'
#!/usr/bin/env python3
import hashlib, json, os, sys
args = sys.argv[1:]
d = args[args.index("--validate-autotune-release") + 1]
prev = open(args[args.index("--previous-target") + 1]).read().split()
m = json.load(open(os.path.join(d, "release.json")))
t2 = open(os.path.join(d, "tier2-catalog.json"), "rb").read()
ctl = os.environ["CCR_TEST_CTL"]
sys.stderr = open(os.path.join(ctl, "dryload.stderr"), "a")  # surfaced by fail()
with open(os.path.join(ctl, "dryload-calls"), "a") as fh:
    fh.write("call\n")
calls = len(open(os.path.join(ctl, "dryload-calls")).read().split())
fail_from = os.path.join(ctl, "dryload-fail-from")
bad = os.path.exists(os.path.join(ctl, "dryload-fail")) or (os.path.exists(fail_from) and calls >= int(open(fail_from).read()))
def sha(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()
config_sha = sha(args[args.index("--config") + 1])
overlay_sha = sha(args[args.index("--config-overlay") + 1]) if "--config-overlay" in args else ""
# #1693 C2: parity of the decoded config's rate_card against the release card,
# --expect-base-equivalent and --resolve-model-names, and the verdict digests.
sys.path.insert(0, os.environ["CCR_T"])
import stubparity
errors = []
config_path = args[args.index("--config") + 1]
cand_rows = stubparity.yaml_rows(config_path)
card_rows = stubparity.card_rows(os.path.join(d, "rate-card.json"))
if os.path.exists(os.path.join(ctl, "dryload-parity-skew")):
    card_rows = dict(card_rows, default=dict(card_rows["default"], completion_rate_per_mtok=1))
if cand_rows != card_rows:
    errors.append("runtime economics: rate-card parity mismatch")
resolutions = []
if "--expect-base-equivalent" in args:
    live_path = args[args.index("--expect-base-equivalent") + 1]
    lb, cb = open(live_path, "rb").read(), open(config_path, "rb").read()
    (ls_, le), (cs, ce) = stubparity.block_span(lb, "live"), stubparity.block_span(cb, "cand")
    if lb[:ls_] + lb[le:] != cb[:cs] + cb[ce:]:
        errors.append("base_not_equivalent: (outside rewards.rate_card)")
    if "--resolve-model-names" in args:
        live_rows = stubparity.yaml_rows(live_path)
        def resolved(rows, n):
            k = stubparity.rate_row_for(rows, n)
            return {"row_key": k, "prompt_credits_per_mtok": rows[k]["prompt_rate_per_mtok"],
                    "prompt_cache_hit_credits_per_mtok": rows[k]["prompt_cache_hit_rate_per_mtok"],
                    "completion_credits_per_mtok": rows[k]["completion_rate_per_mtok"]}
        for n in json.load(open(args[args.index("--resolve-model-names") + 1])):
            o, nw = resolved(live_rows, n), resolved(cand_rows, n)
            # The binary resolves a name outside the Python key grammar to a
            # different price than the Python diff can see (same row key).
            if os.path.exists(os.path.join(ctl, "dryload-resolve-skew")):
                nw = dict(nw, completion_credits_per_mtok=nw["completion_credits_per_mtok"] + 1)
            resolutions.append({"name": n, "old": o, "new": nw})
bad = bad or bool(errors)
# admitted: current + every retained entry, as the ws admission map keeps them.
sroot = os.path.dirname(args[args.index("--previous-target") + 1])
def ident(rel_dir):
    r = json.load(open(os.path.join(rel_dir, "release.json")))
    return r["release_id"], r["feeds"]["autotune-candidates.json"]["sha256"].lower()
admitted = [dict(zip(("release_id", "candidates_sha256"), ident(d)), source="current")]
previous_loaded = [dict(zip(("release_id", "candidates_sha256"), ident(os.path.join(sroot, p)))) for p in prev]
for p in prev:
    rid, sha = ident(os.path.join(sroot, p))
    if all(a["candidates_sha256"] != sha for a in admitted):
        admitted.append({"release_id": rid, "candidates_sha256": sha, "source": "retained"})
if os.path.exists(os.path.join(ctl, "dryload-omit-retained")):
    previous_loaded = previous_loaded[:-1]
if os.path.exists(os.path.join(ctl, "dryload-extra-restamp")):
    restamp = {"release_id": previous_loaded[0]["release_id"], "candidates_sha256": "f" * 64}
    previous_loaded.append(restamp)
    admitted.append(dict(restamp, source="restamp"))
print(json.dumps({"ok": not bad, "release_id": m["release_id"], "candidates_sha256": m["feeds"]["autotune-candidates.json"]["sha256"],
                  "tier2_catalog_id": json.loads(t2)["catalog_id"], "tier2_sha256": hashlib.sha256(t2).hexdigest(),
                  "config_sha256": config_sha, "overlay_sha256": overlay_sha,
                  "previous_loaded": previous_loaded, "admitted": [] if bad else admitted,
                  "rate_table_sha256": stubparity.rate_table_sha(cand_rows), "signed_rate_card_sha256": hashlib.sha256(open(os.path.join(d, "rate-card.json"), "rb").read()).hexdigest(),
                  "model_resolutions": resolutions,
                  "errors": (errors or ["tier2: stub reject"]) if bad else [], "notes": []}))
sys.exit(1 if bad else 0)
COORD
  chmod 0755 "$CCR_FAKE/opt/macprovider/coordinator"
  # Canary Mac home.
  local H="$CCR_CANARY_HOME"
  mkdir -p "$H/.config/macprovider" "$H/Library/LaunchAgents" "$H/macprovider/catalog-release"
  printf '%s\n' "$CANARY_ID" >"$H/.config/macprovider/provider_id"
  printf 'port: %s\n' "$CANARY_PORT" >"$H/.config/macprovider/config.yaml"
  printf '#!/bin/sh\necho "$*" >> "$CCR_TEST_CTL/canary-cli.log"\n' >"$H/macprovider/macprovider-cli"
  chmod 0755 "$H/macprovider/macprovider-cli"
  for f in release.json trusted-keys.json tier2-catalog.json rate-card.json rate-card.json.sig autotune-candidates.json autotune-candidates.json.sig demand-rank.json demand-rank.json.sig continuous-batching-policy.json continuous-batching-policy.json.sig; do
    printf 'x\n' >"$H/macprovider/catalog-release/$f"
  done
  python3 - "$H" <<'PY'
import os, plistlib, sys
h = sys.argv[1]
plistlib.dump({"Label": "live.malibu.provider", "ProgramArguments": [os.path.join(h, "macprovider/macprovider-cli"), "serve", "--config", os.path.join(h, ".config/macprovider/config.yaml")]},
              open(os.path.join(h, "Library/LaunchAgents/live.malibu.provider.plist"), "wb"))
PY
  mkdir -p "$E/keys"; printf 'k\n' >"$E/keys/canary"; chmod 0600 "$E/keys/canary"
  python3 "$T/coordinator-stub.py" >"$E/stub.log" 2>&1 &
  STUB_PID=$!
  for _ in $(seq 1 100); do [ -s "$CCR_FAKE/coordinator.pid" ] && [ -s "$CCR_FAKE/served.json" ] && break; sleep 0.1; done
  python3 -c 'import json,sys;s=json.load(open(sys.argv[1]));s["session"]=1;json.dump(s,open(sys.argv[2],"w"))' "$CCR_FAKE/served.json" "$CCR_TEST_CTL/canary-state.json"
  export PEARL_SSH=pearl CATALOG_CANARY_PROVIDER_ID="$CANARY_ID" CATALOG_CANARY_SSH_TARGET=canary.test \
    CATALOG_CANARY_SSH_KEY="$E/keys/canary" CATALOG_CANARY_AUTH_TOKEN="$OPKEY" \
    CATALOG_CANARY_AUTH_TOKEN_KEYCHAIN_SERVICE="" \
    CATALOG_EVIDENCE_WATCH_SECONDS=2 CATALOG_EVIDENCE_POLL_SECONDS=1 CATALOG_CANARY_RECOVERY_SECONDS=3 \
    CATALOG_EVIDENCE_SETTLE_SECONDS=3 CATALOG_COORDINATOR_READY_SECONDS=20 \
    CATALOG_CANARY_FEED_MAX_AGE_SECONDS=0
  unset CATALOG_WINDOW_OVERRIDE_REASON
  A_ROOT="$A"
}

run() { # <mode>; rc in RC, stdout in $T/out, stderr in $T/err
  RC=0
  (cd "$R" && bash scripts/catalog-content-release.sh "--$1" --commit "$COMMIT") >"$T/out" 2>"$T/err" || RC=$?
}
verdict_check() { # <check> -> prints true/false for its ok
  python3 -c 'import json,sys;v=json.loads(open(sys.argv[1]).readline());print(str(next(c["ok"] for c in v["checks"] if c["name"]==sys.argv[2])).lower())' "$T/out" "$1"
}
expect_no_go() { # <label> <check>
  run preflight
  [ "$RC" -eq 3 ] || fail "$1: preflight must be NO_GO (rc=$RC): $(tail -n 5 "$T/err")"
  [ "$(verdict_check "$2")" = false ] || fail "$1: check $2 must fail: $(cat "$T/out")"
  [ "$(readlink "$A_ROOT/current")" = releases/test-live-v1-0000000000000000 ] || fail "$1: preflight mutated current"
  note "ok: NO_GO $1 ($2)"
}
live_unchanged() { # <label>
  [ "$(readlink "$A_ROOT/current")" = releases/test-live-v1-0000000000000000 ] || fail "$1: current not restored: $(readlink "$A_ROOT/current")"
}
window_is() { # <label> <expected, space-separated>
  local got; got="$(tr '\n' ' ' <"$A_ROOT/.previous-target" | sed 's/ $//')"
  [ "$got" = "$2" ] || fail "$1: window is '$got', expected '$2'"
}
NEW_DIR_GLOB="test-new-v1-"

# ---------------------------------------------------------------------------
# Preflight.
# ---------------------------------------------------------------------------
setup_env
run preflight
[ "$RC" -eq 0 ] || fail "preflight GO expected (rc=$RC): $(cat "$T/out") $(tail -n 20 "$T/err")"
[ "$(wc -l <"$T/out" | tr -d ' ')" = 1 ] || fail "preflight must print exactly one JSON line"
python3 - "$T/out" <<'PY' || fail "preflight GO verdict shape: $(cat "$T/out")"
import json, sys
v = json.loads(open(sys.argv[1]).read())
names = [c["name"] for c in v["checks"]]
want = {"commit", "tooling_matches_commit", "release_assembled", "canary_config", "pearl_reachable", "pearl_locks_free",
        "rollback_preconditions", "content_gate", "buyer_serving_e2e", "coordinator_dry_load",
        "window_coverage", "config_applied", "canary_token_operator_key", "canary_reachable"}
assert v["go"] is True and want <= set(names), (v["go"], sorted(want - set(names)))
assert all(c["ok"] for c in v["checks"])
assert "serving_closure" not in names  # content-gate owns the closure check
PY
grep -qF "$OPKEY" "$T/out" "$T/err" && fail "preflight printed the operator bearer"
[ -z "$(ls "$CCR_RTMP")" ] || fail "preflight left its Pearl scratch dir"
note "ok: preflight GO"

setup_env; printf 'pricing\n' >"$CCR_TEST_CTL/lane"; expect_no_go "wrong lane" content_gate
setup_env; touch "$CCR_TEST_CTL/closure-fail"; expect_no_go "closure miss" content_gate
grep -q 'serving closure' "$T/out" || fail "a closure miss must be reported by content_gate: $(cat "$T/out")"
setup_env; touch "$CCR_TEST_CTL/dryload-fail"; expect_no_go "dry-load failure" coordinator_dry_load
setup_env; touch "$CCR_TEST_CTL/dryload-extra-restamp"
run preflight
[ "$RC" -eq 0 ] && [ "$(verdict_check coordinator_dry_load)" = true ] ||
  fail "an authenticated compatible restamp after the retained window must be accepted (rc=$RC): $(cat "$T/out")"
note "ok: dry-load accepts an authenticated compatible suffix after the retained window"
setup_env; touch "$CCR_TEST_CTL/dryload-omit-retained"; expect_no_go "dry-load missing retained entry" coordinator_dry_load
setup_env
printf '[{"provider_id":"p9","catalog_release_id":"ghost-release","catalog_candidate_sha256":"%s","hash_status":"hash_verified"}]\n' \
  "$(printf 'ee%.0s' $(seq 1 32))" >"$CCR_TEST_CTL/poolz-extra.json"
expect_no_go "coverage loss" window_coverage
export CATALOG_WINDOW_OVERRIDE_REASON="ghost provider retired per ops ticket"
run preflight
[ "$RC" -eq 0 ] && [ "$(verdict_check window_coverage)" = true ] || fail "coverage override must turn coverage GO (rc=$RC): $(cat "$T/out")"
note "ok: coverage loss GO with a logged override"

# #1688: a deploy that activates under a window coverage override must append
# one durable JSON audit line to Pearl's catalog-window-overrides.jsonl,
# through the same shared scripts/lib/catalog-window-override.sh contract
# deploy-pearl-vps.sh and renew-autotune-static-feed.sh use.
run deploy
[ "$RC" -eq 0 ] || fail "deploy with a logged coverage override must succeed (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 20 "$T/err")"
OVERRIDE_LOG="$CCR_FAKE/var/lib/macprovider/catalog-window-overrides.jsonl"
[ -f "$OVERRIDE_LOG" ] || fail "deploy with override must append to catalog-window-overrides.jsonl"
[ "$(wc -l <"$OVERRIDE_LOG" | tr -d ' ')" = 1 ] || fail "override log must be exactly one line: $(cat "$OVERRIDE_LOG")"
override_mode="$(stat -c '%a' "$OVERRIDE_LOG" 2>/dev/null || stat -f '%Lp' "$OVERRIDE_LOG")"
[ "$override_mode" = 600 ] || fail "override log must be 0600, got $override_mode"
python3 - "$OVERRIDE_LOG" <<'PY' || fail "override record shape: $(cat "$OVERRIDE_LOG")"
import json, sys
rec = json.loads(open(sys.argv[1]).readline())
assert set(rec) == {"kind", "reason", "uncovered", "incoming", "live", "commit", "ts"}, sorted(rec)
assert rec["kind"] == "content_lane_window_coverage", rec
assert rec["reason"] == "ghost provider retired per ops ticket", rec
assert isinstance(rec["uncovered"], list) and rec["uncovered"], rec
assert rec["incoming"].startswith("releases/test-new-v1-"), rec
assert set(rec["live"]) == {"target", "release_id"} and rec["live"]["release_id"] == "test-live-v1", rec
assert rec["commit"], rec
PY
note "ok: deploy with override appends catalog-window-overrides.jsonl"

setup_env; printf '# pending edit\n' >>"$CCR_FAKE/opt/macprovider/coordinator.yaml"; expect_no_go "yaml content drift" config_applied
setup_env
printf '# pending edit, old mtime kept\n' >>"$CCR_FAKE/opt/macprovider/coordinator.yaml"
touch -t 202001010000 "$CCR_FAKE/opt/macprovider/coordinator.yaml"
expect_no_go "yaml drift with a preserved mtime" config_applied
setup_env; printf 'tier2: {}\n' >"$CCR_FAKE/etc/macprovider/coordinator.pearl-overlays.yaml"; expect_no_go "overlay appeared after the last apply" config_applied
setup_env; rm -f "$CCR_FAKE/run/macprovider/coordinator-applied-config.json"; expect_no_go "applied-config record missing" config_applied
grep -q 'applied identity unknown' "$T/out" || fail "a missing applied-config record must say the applied identity is unknown"
setup_env
grep -v 'catalog_artifacts' "$CCR_FAKE/opt/macprovider/coordinator.yaml" >"$T/unbound-config.yaml"
cat "$T/unbound-config.yaml" >"$CCR_FAKE/opt/macprovider/coordinator.yaml"
expect_no_go "bound release under a config without the artifact-feed pair" artifact_feed_config
if grep -q native_mtp_admission_path "$CCR_FAKE/opt/macprovider/coordinator.yaml"; then
  setup_env
  grep -v 'native_mtp_' "$CCR_FAKE/opt/macprovider/coordinator.yaml" >"$T/native-unbound-config.yaml"
  cat "$T/native-unbound-config.yaml" >"$CCR_FAKE/opt/macprovider/coordinator.yaml"
  expect_no_go "native-MTP-bound release under a config without the native_mtp_* keys" artifact_feed_config
fi
setup_env
printf 'autotune:\n  catalog_artifacts_path: /elsewhere/autotune-artifacts.json\n' >"$CCR_FAKE/etc/macprovider/coordinator.pearl-overlays.yaml"
expect_no_go "overlay redirects the artifact feed" artifact_feed_config
setup_env
printf '# local edit\n' >>"$R/scripts/lib/catalog-canary-token.sh"
expect_no_go "working tree vs commit" tooling_matches_commit
git -C "$R" checkout -q -- scripts/lib/catalog-canary-token.sh
setup_env
python3 - "$A_ROOT/releases/test-live-v1-0000000000000000/tier2-catalog.json" "$R/phase3-binary/dist/static/autotune-candidates.json" <<'PY'
import json, sys
t2 = json.load(open(sys.argv[1]))
rows = json.load(open(sys.argv[2]))["rows"]
serving = {(r["model_id"].lower(), str(r.get("model_sha256", "")).lower()) for r in rows.values() if r["runtime_status"] == "recommendable"}
drop = next(m for m in t2["models"] if (m["model_id"].lower(), m["sha256"].lower()) in serving)
t2["models"].remove(drop)
json.dump(t2, open(sys.argv[1], "w"), indent=2)
print(json.dumps([{"provider_id": "p7", "model_id": "other/model", "model_hash": drop["sha256"]}]),
      file=open(sys.argv[1] + ".serving.json", "w"))
PY
E2E_SERVING_POOL="$A_ROOT/releases/test-live-v1-0000000000000000/tier2-catalog.json.serving.json"
# SPEC-023-R017 5(e) v0.22.26: no connected provider serves the new model, so
# (e) is owed after activation, not a preflight NO_GO.
run preflight
[ "$RC" -eq 0 ] && [ "$(verdict_check buyer_serving_e2e)" = true ] ||
  fail "(e) with no provider serving the new model must be owed, not NO_GO (rc=$RC): $(cat "$T/out")"
python3 - "$T/out" <<'PY' || fail "(e) owed must be listed in the verdict: $(cat "$T/out")"
import json, sys
v = json.loads(open(sys.argv[1]).readline())
owed = v["buyer_serving_e2e_owed"]
assert len(owed) == 1 and set(owed[0]) == {"model_id", "sha256"}, owed
assert "OWED (e)" in next(c["detail"] for c in v["checks"] if c["name"] == "buyer_serving_e2e")
PY
note "ok: GO with (e) owed when no connected provider serves the new model"
run deploy
[ "$RC" -eq 0 ] || fail "deploy with (e) owed must activate (rc=$RC): $(tail -n 20 "$T/out") $(tail -n 20 "$T/err")"
grep -q '(e) OWED: ' "$T/out" || fail "deploy with (e) owed must log the owed models: $(tail -n 5 "$T/out")"
grep -q 'evidence (e) under the lease: still owed' "$T/out" "$T/err" || fail "deploy must re-check (e) under the lease"
note "ok: deploy activates and logs (e) OWED"
setup_env
python3 - "$A_ROOT/releases/test-live-v1-0000000000000000/tier2-catalog.json" "$R/phase3-binary/dist/static/autotune-candidates.json" <<'PY'
import json, sys
t2 = json.load(open(sys.argv[1]))
rows = json.load(open(sys.argv[2]))["rows"]
serving = {(r["model_id"].lower(), str(r.get("model_sha256", "")).lower()) for r in rows.values() if r["runtime_status"] == "recommendable"}
drop = next(m for m in t2["models"] if (m["model_id"].lower(), m["sha256"].lower()) in serving)
t2["models"].remove(drop)
json.dump(t2, open(sys.argv[1], "w"), indent=2)
print(json.dumps([{"provider_id": "p7", "model_id": "other/model", "model_hash": drop["sha256"]}]),
      file=open(sys.argv[1] + ".serving.json", "w"))
PY
cp "$E2E_SERVING_POOL" "$CCR_TEST_CTL/poolz-late.json"
run deploy
[ "$RC" -ne 0 ] && [ "$RC" -ne 3 ] || fail "a provider serving the owed model by the lease must stop the deploy (rc=$RC)"
grep -q 'connected provider(s) now serve a newly buyer-serving model' "$T/out" "$T/err" ||
  fail "the lease re-check must name the serving provider count: $(tail -n 5 "$T/err")"
live_unchanged "(e) due under the lease"
note "ok: deploy refuses when a provider serves the owed model by the lease"
setup_env
python3 - "$A_ROOT/releases/test-live-v1-0000000000000000/tier2-catalog.json" "$R/phase3-binary/dist/static/autotune-candidates.json" <<'PY'
import json, sys
t2 = json.load(open(sys.argv[1]))
rows = json.load(open(sys.argv[2]))["rows"]
serving = {(r["model_id"].lower(), str(r.get("model_sha256", "")).lower()) for r in rows.values() if r["runtime_status"] == "recommendable"}
drop = next(m for m in t2["models"] if (m["model_id"].lower(), m["sha256"].lower()) in serving)
t2["models"].remove(drop)
json.dump(t2, open(sys.argv[1], "w"), indent=2)
print(json.dumps([{"provider_id": "p7", "model_id": "other/model", "model_hash": drop["sha256"]}]),
      file=open(sys.argv[1] + ".serving.json", "w"))
PY
cp "$E2E_SERVING_POOL" "$CCR_TEST_CTL/poolz-extra.json"
expect_no_go "new buyer-serving Tier-2 pin served by a connected provider (e)" buyer_serving_e2e
grep -q 'already serve them' "$T/out" || fail "(e) due must say a provider serves it: $(cat "$T/out")"
python3 - "$E2E_SERVING_POOL" "$R/phase3-binary/dist/static/autotune-candidates.json" >"$CCR_TEST_CTL/poolz-extra.json" <<'PY'
import json, sys
sha = json.load(open(sys.argv[1]))[0]["model_hash"]
rows = json.load(open(sys.argv[2]))["rows"]
key = next(k for k, r in rows.items() if str(r.get("model_sha256", "")).lower() == sha.lower())
print(json.dumps([{"provider_id": "p8", "model_id": "", "model_admission_catalog_model_key": key}]))
PY
expect_no_go "new buyer-serving model bound by its candidate key (e)" buyer_serving_e2e
printf '[{"provider_id":"p9","model_hash":"%s"}]\n' "$(printf 'dd%.0s' $(seq 1 32))" >"$CCR_TEST_CTL/poolz-extra.json"
expect_no_go "malformed /poolz row without model_id (e)" buyer_serving_e2e
grep -q '/poolz is malformed' "$T/out" || fail "a malformed /poolz row must fail closed: $(cat "$T/out")"
printf '[{"provider_id":"p9","model_id":""}]\n' >"$CCR_TEST_CTL/poolz-extra.json"
expect_no_go "/poolz row with no serving identity (e)" buyer_serving_e2e
# A serving model other than the canary's row (the canary row's hash changes).
read -r SERVING_KEY SERVING_MODEL <<EOF_SERVING
$(python3 - "$R/phase3-binary/dist/static/autotune-candidates.json" "$R/phase3-binary/catalog/autotune/tier2-catalog.json" "$CANARY_KEY" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1]))["rows"]
pins = {m["model_id"].lower(): m["sha256"] for m in json.load(open(sys.argv[2]))["models"]}
k = next(k for k, v in sorted(rows.items()) if k != sys.argv[3] and v["runtime_status"] == "recommendable"
         and pins.get(v["model_id"].lower()) == v.get("model_sha256"))
print(k, rows[k]["model_id"])
PY
)
EOF_SERVING
LIVE_REL_DIR() { printf '%s' "$A_ROOT/releases/test-live-v1-0000000000000000"; }
setup_env
python3 - "$(LIVE_REL_DIR)/autotune-candidates.json" "$SERVING_KEY" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["rows"][sys.argv[2]]["runtime_status"] = "listed"
open(sys.argv[1], "w").write(json.dumps(c, indent=2, sort_keys=True) + "\n")
PY
printf '[{"provider_id":"p7","model_id":"%s"}]\n' "$SERVING_MODEL" >"$CCR_TEST_CTL/poolz-extra.json"
expect_no_go "listed -> recommendable (e)" buyer_serving_e2e
grep -q "$SERVING_MODEL (added)" "$T/out" || fail "listed -> recommendable must name the added model: $(cat "$T/out")"
setup_env
python3 - "$(LIVE_REL_DIR)" "$SERVING_KEY" "$SERVING_MODEL" <<'PY'
import json, sys
d, key, model = sys.argv[1:]
c = json.load(open(d + "/autotune-candidates.json")); c["rows"][key]["model_sha256"] = "aa" * 32
open(d + "/autotune-candidates.json", "w").write(json.dumps(c, indent=2, sort_keys=True) + "\n")
t2 = json.load(open(d + "/tier2-catalog.json"))
for m in t2["models"]:
    if m["model_id"].lower() == model.lower():
        m["sha256"] = "aa" * 32
json.dump(t2, open(d + "/tier2-catalog.json", "w"), indent=2)
PY
printf '[{"provider_id":"p7","model_id":"x/y","model_hash":"%s"}]\n' "$(printf 'aa%.0s' $(seq 1 32))" >"$CCR_TEST_CTL/poolz-extra.json"
expect_no_go "serving model hash changed (e)" buyer_serving_e2e
grep -q "$SERVING_MODEL (sha changed)" "$T/out" || fail "a re-hashed serving model must be named: $(cat "$T/out")"
setup_env
python3 - "$SERVING_MODEL" >"$T/live-exclusions.json" <<'PY'
import json, sys
print(json.dumps({"schema_version": "macprovider.not-buyer-serving.v1", "models": [{"model_id": sys.argv[1], "reason": "test"}]}))
PY
recommit_live_exclusions "$T/live-exclusions.json"
# Exclusions add no routing predicate (catalog-release.py buyer_serving_set):
# a model the live release pins was serving despite its exclusion, so dropping
# the exclusion makes nothing newly buyer-serving.
run preflight
[ "$RC" -eq 0 ] && [ "$(verdict_check buyer_serving_e2e)" = true ] ||
  fail "a dropped exclusion of a pinned model must not count as newly buyer-serving (rc=$RC): $(cat "$T/out")"
note "ok: GO when a live exclusion of a pinned model is dropped (e)"
git -C "$R" update-ref refs/remotes/origin/main "$COMMIT"
setup_env; touch "$CCR_TEST_CTL/compare-regression"; expect_no_go "live release matches no reviewed commit (e)" buyer_serving_e2e
# A native-binding bundle release never commits its release.json: its live
# exclusions come from the first origin/main commit whose ledger records it.
setup_env; printf 'test-bundle-v1\n' >"$CCR_TEST_CTL/compare-match"
expect_no_go "bundle release with no committed ledger row (e)" buyer_serving_e2e
python3 - "$R/phase3-binary/catalog/autotune/release-ledger.json" >"$T/bundle-ledger.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["releases"]["test-bundle-v1"] = {"stub": True}
print(json.dumps(d, indent=2, sort_keys=True))
PY
rm -f "$T/live-index"
GIT_INDEX_FILE="$T/live-index" git -C "$R" read-tree refs/remotes/origin/main
GIT_INDEX_FILE="$T/live-index" git -C "$R" update-index --cacheinfo \
  "100644,$(git -C "$R" hash-object -w "$T/bundle-ledger.json"),phase3-binary/catalog/autotune/release-ledger.json"
BUNDLE_ROW_COMMIT="$(git -C "$R" commit-tree "$(GIT_INDEX_FILE="$T/live-index" git -C "$R" write-tree)" -p refs/remotes/origin/main -m "record bundle row")"
git -C "$R" update-ref refs/remotes/origin/main "$BUNDLE_ROW_COMMIT"
run preflight
if [ "$(verdict_check buyer_serving_e2e)" != true ] || ! grep -q "live exclusions from ${BUNDLE_ROW_COMMIT:0:12}" "$T/out"; then
  fail "a bundle release recorded only in the ledger must take that commit's exclusions (rc=$RC): $(cat "$T/out")"
fi
note "ok: bundle release live exclusions come from its first committed ledger row (e)"
rm -f "$CCR_TEST_CTL/compare-match"
git -C "$R" update-ref refs/remotes/origin/main "$COMMIT"

# ---------------------------------------------------------------------------
# Deploy.
# ---------------------------------------------------------------------------
setup_env
unset CATALOG_CANARY_PROVIDER_ID
run deploy
[ "$RC" -eq 3 ] || fail "deploy without canary evidence must refuse with NO_GO (rc=$RC)"
live_unchanged "no canary"
[ -z "$(ls "$A_ROOT/releases" | grep "$NEW_DIR_GLOB" || true)" ] || fail "no-canary refusal staged a release"
note "ok: deploy refused without canary evidence"

setup_env
run deploy
[ "$RC" -eq 0 ] || fail "deploy happy path (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 20 "$T/err")"
new_target="$(readlink "$A_ROOT/current")"
case "$new_target" in releases/test-new-v1-[0-9a-f]*) ;; *) fail "current not activated: $new_target" ;; esac
window_is "happy path" "releases/test-live-v1-0000000000000000 releases/test-prev-v1-0000000000000000"
grep -q '"autotune_catalog_version": "test-new-v1"' "$CCR_FAKE/journal.log" || fail "coordinator never reloaded test-new-v1"
grep -q 'autotune --recommend --apply --drain' "$CCR_TEST_CTL/canary-cli.log" || fail "changed canary row must run autotune --recommend --apply first"
grep -q "\"release_id\": \"test-new-v1\"" "$CCR_TEST_CTL/canary-state.json" || fail "canary not restarted onto test-new-v1"
grep -qF "$OPKEY" "$T/out" "$T/err" && fail "deploy printed the operator bearer"
grep -q '^\[catalog-content\] DONE' "$T/out" || fail "deploy did not report DONE"
[ "$(sort -u "$CCR_TEST_CTL/gate-calls.log" | tr '\n' ' ')" = "preflight ok under-lock ok " ] ||
  fail "content-gate must be called (and validated) in preflight and under the lock: $(cat "$CCR_TEST_CTL/gate-calls.log" 2>/dev/null)"
[ "$(sort -u "$CCR_TEST_CTL/t2index-calls.log" | tr '\n' ' ')" = "compare-live preflight under-lock " ] ||
  fail "the Tier-2 content index must reach compare-live, preflight and under-lock content-gate: $(cat "$CCR_TEST_CTL/t2index-calls.log" 2>/dev/null)"
[ "$(wc -l <"$CCR_TEST_CTL/dryload-calls" | tr -d ' ')" = 3 ] ||
  fail "the live-binary validator must run in preflight, under the lease, and in the publish's under-lock coverage: $(wc -l <"$CCR_TEST_CTL/dryload-calls")"
[ -z "$(ls "$CCR_FAKE/tmp")" ] || fail "the lease runner must remove its work dir when the lease is released"
[ ! -e "$CCR_FAKE/run/lock/macprovider-pearl-updater.lock" ] || python3 - "$CCR_FAKE/run/lock/macprovider-pearl-updater.lock" <<'PY' || fail "deploy did not release the lease"
import fcntl, os, sys
fd = os.open(sys.argv[1], os.O_RDONLY)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
PY
note "ok: deploy happy path (row hash changed -> --apply, canary on new release)"

rollback_case() { # <label> <ctl file> <expected step> [<expected window>]
  setup_env
  touch "$CCR_TEST_CTL/$2"
  run deploy
  [ "$RC" -eq 4 ] || fail "$1: expected rollback exit 4 (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 10 "$T/err")"
  live_unchanged "$1"
  grep -q "EVIDENCE ($3) FAILED" "$T/out" || fail "$1: evidence ($3) did not fail: $(tail -n 20 "$T/out")"
  window_is "$1" "${4:-releases/test-prev-v1-0000000000000000}"
  grep -q '"autotune_catalog_version": "test-live-v1"' "$CCR_FAKE/journal.log" || fail "$1: rollback re-HUP did not reload the live release"
  note "ok: rollback on evidence ($3) $1"
}
# Under the lease, before any mutation: a dry-load that flips to failure, and
# staged bytes that are not the reviewed commit's, both refuse.
setup_env
printf '2\n' >"$CCR_TEST_CTL/dryload-fail-from"
run deploy
[ "$RC" -eq 1 ] || fail "dry-load failing under the lease must refuse (rc=$RC): $(tail -n 20 "$T/out") $(tail -n 5 "$T/err")"
grep -q 'coordinator dry-load under the lease refused' "$T/err" || fail "under-lease dry-load refusal must say why: $(tail -n 5 "$T/err")"
live_unchanged "under-lease dry-load failure"
[ -z "$(ls -a "$A_ROOT/releases" | grep -e "$NEW_DIR_GLOB" -e '^\.incoming-' || true)" ] || fail "under-lease dry-load refusal staged a release"
note "ok: deploy refuses when the live-binary dry-load fails under the lease"
setup_env
touch "$CCR_TEST_CTL/tamper-upload"
run deploy
[ "$RC" -eq 1 ] || fail "staged bytes differing from the commit must refuse (rc=$RC): $(tail -n 20 "$T/out")"
grep -q 'staged release bytes differ from the reviewed commit' "$T/err" || fail "byte-proof refusal must say why: $(tail -n 5 "$T/err")"
live_unchanged "tampered upload"
[ -z "$(ls "$A_ROOT/releases" | grep "$NEW_DIR_GLOB" || true)" ] || fail "tampered upload was published"
note "ok: deploy refuses staged bytes that are not the reviewed commit's"

rollback_case "served bytes stale" serve-stale a
rollback_case "tier2 digest mismatch in journal" tier2-wrong b
rollback_case "no applied-config record from this HUP" applied-record-stale b
# (c) canary failure: the canary itself adopted the release, so the failed
# release stays retained; the canary is restarted onto the prior release.
setup_env
touch "$CCR_TEST_CTL/canary-baked"
run deploy
[ "$RC" -eq 4 ] || fail "canary: expected rollback exit 4 (rc=$RC): $(tail -n 30 "$T/out")"
live_unchanged "canary"
grep -q "EVIDENCE (c) FAILED" "$T/out" || fail "canary: evidence (c) did not fail"
retained="$(ls "$A_ROOT/releases" | grep "^$NEW_DIR_GLOB" | head -n 1)"
window_is "canary rollback retains the adopted release" "releases/$retained releases/test-prev-v1-0000000000000000"
grep -q 'keeping releases/test-new-v1' "$T/out" || fail "canary: adopted release not retained"
grep -q '"release_id": "test-live-v1"' "$CCR_TEST_CTL/canary-state.json" || fail "canary not restarted onto the prior release"
note "ok: rollback on evidence (c) retains the adopted release and restarts the canary onto the prior release"
# The same with a retained window of two entries: the rollback reads every
# retained identity (a multi-line window must not break the remote read).
CCR_WINDOW_TWO=1 setup_env
touch "$CCR_TEST_CTL/canary-baked"
run deploy
[ "$RC" -eq 4 ] || fail "canary, two-entry window: expected rollback exit 4 (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 10 "$T/err")"
live_unchanged "canary, two-entry window"
grep -q 'syntax error' "$T/out" "$T/err" && fail "canary, two-entry window: the retained-window read hit a shell syntax error: $(grep 'syntax error' "$T/out" "$T/err")"
grep -q 'cannot read retained release identities' "$T/out" && fail "canary, two-entry window: retained identities were not read: $(tail -n 20 "$T/out")"
retained="$(ls "$A_ROOT/releases" | grep "^$NEW_DIR_GLOB" | head -n 1)"
window_is "canary rollback, two-entry window" "releases/$retained releases/test-prev-v1-0000000000000000 releases/test-old-v1-0000000000000000"
note "ok: rollback on evidence (c) with a two-entry retained window reads every retained identity"
# A canary whose model loads for longer than the lease's idle bound: the
# default (c) deadline (1800 s) waits for it, the lease bound covers that
# wait, and the heartbeat keeps the idle lease channel, so the activation
# completes (no false rollback, no LEASE LOST).
setup_env
printf '8\n' >"$CCR_TEST_CTL/canary-load-seconds"
RC=0
(cd "$R" && unset CATALOG_CANARY_RECOVERY_SECONDS && AA_LEASE_IDLE_SECONDS=3 AA_LEASE_HEARTBEAT_SECONDS=1 \
  bash scripts/catalog-content-release.sh --deploy --commit "$COMMIT") >"$T/out" 2>"$T/err" || RC=$?
[ "$RC" -eq 0 ] || fail "slow canary load: deploy must succeed (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 10 "$T/err")"
grep -q 'evidence (c): waiting up to 1800s for the canary' "$T/out" || fail "slow canary load: the default (c) deadline must be 1800s: $(grep 'evidence (c)' "$T/out")"
grep -q 'holding the Pearl deploy lease (updater + coordinator-deploy locks) for up to 3400s' "$T/out" "$T/err" ||
  fail "slow canary load: the lease bound must cover the (c) deadline: $(grep 'holding the Pearl' "$T/out" "$T/err")"
grep -q 'evidence (c): canary .* admitted on test-new-v1' "$T/out" || fail "slow canary load: canary not admitted: $(tail -n 10 "$T/out")"
case "$(readlink "$A_ROOT/current")" in releases/test-new-v1-*) ;; *) fail "slow canary load: current not activated" ;; esac
note "ok: a canary model load longer than the lease idle bound completes under the default deadline and lease"
# (d): a catalog that was admissible before the HUP (the live release, in the
# validated admitted set) rejected after it fails, even at the same rate as
# before; a chronically inadmissible catalog is logged and passes.
live_key() { python3 -c 'import json,sys;m=json.load(open(sys.argv[1]));print(m["release_id"], m["feeds"]["autotune-candidates.json"]["sha256"])' "$A_ROOT/releases/test-live-v1-0000000000000000/release.json"; }
setup_env
live_key >"$CCR_TEST_CTL/incompat-key"; printf '1\n' >"$CCR_TEST_CTL/incompat-after-count"
run deploy
[ "$RC" -eq 4 ] && grep -q "EVIDENCE (d) FAILED" "$T/out" && grep -q 'catalog_incompatible after the HUP for catalog(s) admissible before it: test-live-v1/' "$T/out" ||
  fail "a rejection of an admissible catalog must fail (d) (rc=$RC): $(tail -n 20 "$T/out")"
live_unchanged "admissible key rejected"
window_is "admissible key rejected" "releases/test-prev-v1-0000000000000000"
note "ok: rollback on evidence (d) for a rejection of a catalog admissible before the HUP"
setup_env
live_key >"$CCR_TEST_CTL/incompat-key"; touch "$CCR_TEST_CTL/journal-before-hup"; printf '1\n' >"$CCR_TEST_CTL/incompat-after-count"
run deploy
[ "$RC" -eq 4 ] && grep -q "EVIDENCE (d) FAILED" "$T/out" && grep -q 'admissible before it: test-live-v1/' "$T/out" ||
  fail "one rejection of an admissible catalog before and one after the HUP must fail (d) (rc=$RC): $(tail -n 20 "$T/out")"
live_unchanged "admissible key same rate"
note "ok: rollback on evidence (d) for an admissible catalog rejected at an unchanged rate"
setup_env
touch "$CCR_TEST_CTL/journal-before-hup"; printf '1\n' >"$CCR_TEST_CTL/incompat-after-count"
run deploy
[ "$RC" -eq 0 ] || fail "a chronically inadmissible catalog must not fail (d) (rc=$RC): $(tail -n 20 "$T/out")"
grep -q 'diagnostic only, not a failure: catalog_incompatible chronic (already inadmissible before the HUP): chronic-release/' "$T/out" ||
  fail "a chronic rejection must be logged for diagnostics: $(tail -n 20 "$T/out")"
note "ok: a chronically inadmissible catalog passes (d) and is logged"
rollback_case "catalog-unavailable increase" poolz-unavailable-after-hup d

# Rollback re-HUP rejected -> alert + controlled restart.
setup_env
touch "$CCR_TEST_CTL/serve-stale"; printf 'test-live-v1\n' >"$CCR_TEST_CTL/reject-version"
run deploy
[ "$RC" -eq 4 ] || fail "rollback-HUP-rejected: expected 4 after a successful controlled restart (rc=$RC): $(tail -n 30 "$T/out")"
grep -q 'ALERT: the rollback re-HUP was rejected' "$T/out" || fail "rollback-HUP-rejected: no alert"
grep -q 'coordinator started' "$CCR_FAKE/journal.log" || fail "rollback-HUP-rejected: coordinator not restarted"
live_unchanged "rollback-HUP-rejected"
note "ok: rollback re-HUP rejected -> controlled coordinator restart"

setup_env
touch "$CCR_TEST_CTL/serve-stale" "$CCR_TEST_CTL/restart-fails"; printf 'test-live-v1\n' >"$CCR_TEST_CTL/reject-version"
run deploy
[ "$RC" -eq 5 ] || fail "restart failure must exit 5 (rc=$RC): $(tail -n 20 "$T/out")"
grep -qF 'catalog-release-decision-tree.md §rollback-failed' "$T/out" || fail "restart failure must name the runbook procedure"
note "ok: failed controlled restart -> exit 5 with the named runbook procedure"

# Interrupted (TERM) while the publish is in flight on Pearl, i.e. before the
# controller marks the release activated: the state is read through the lease
# once the publish finishes, and the activation is rolled back.
setup_env
touch "$CCR_TEST_CTL/publish-slow"
(cd "$R" && exec bash scripts/catalog-content-release.sh --deploy --commit "$COMMIT") >"$T/out" 2>"$T/err" &
deploy_pid=$!
for _ in $(seq 1 300); do [ -e "$CCR_TEST_CTL/publish-started" ] && break; kill -0 "$deploy_pid" 2>/dev/null || break; sleep 0.1; done
[ -e "$CCR_TEST_CTL/publish-started" ] || fail "interrupt: the publish never started: $(tail -n 20 "$T/out") $(tail -n 5 "$T/err")"
kill -TERM "$deploy_pid"
RC=0; wait "$deploy_pid" || RC=$?
[ "$RC" -eq 71 ] || fail "interrupt during the publish must exit 71 after rolling back (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 5 "$T/err")"
grep -q 'reading Pearl state through the lease' "$T/out" || fail "interrupt: Pearl state was not read through the lease: $(tail -n 20 "$T/out")"
grep -q 'rolled back to releases/test-live-v1-0000000000000000' "$T/out" || fail "interrupt: the in-flight activation was not rolled back: $(tail -n 20 "$T/out")"
live_unchanged "interrupt during publish"
window_is "interrupt during publish" "releases/test-prev-v1-0000000000000000"
note "ok: an interrupt while the publish is in flight reads Pearl state through the lease and rolls back"

# The lease runner dies after activation (during evidence (c)): state unknown;
# no rollback from a separate session; exit 6 naming the runbook procedure.
setup_env
touch "$CCR_TEST_CTL/canary-stuck"
(cd "$R" && exec bash scripts/catalog-content-release.sh --deploy --commit "$COMMIT") >"$T/out" 2>"$T/err" &
deploy_pid=$!
for _ in $(seq 1 300); do [ -e "$CCR_TEST_CTL/canary-restarts.log" ] && break; kill -0 "$deploy_pid" 2>/dev/null || break; sleep 0.1; done
[ -e "$CCR_TEST_CTL/canary-restarts.log" ] || fail "lease-lost: evidence (c) never started: $(tail -n 20 "$T/out")"
pkill -9 -f "$CCR_FAKE/tmp/macprovider-activation-lease" || fail "lease-lost: no lease runner to kill"
RC=0; wait "$deploy_pid" || RC=$?
[ "$RC" -eq 6 ] || fail "a lost lease after activation must exit 6 (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 5 "$T/err")"
grep -qF 'catalog-release-decision-tree.md §lease-lost' "$T/out" || fail "lease-lost must name the runbook procedure: $(tail -n 10 "$T/out")"
grep -q 'ROLLBACK' "$T/out" && fail "lease-lost must not roll back from a separate session: $(tail -n 20 "$T/out")"
case "$(readlink "$A_ROOT/current")" in releases/test-new-v1-*) ;; *) fail "lease-lost: current must be left as found: $(readlink "$A_ROOT/current")" ;; esac
note "ok: lease lost after activation -> exit 6 with the runbook procedure, no rollback"

# A renewal (or coordinator deploy / Pearl update) holding the Pearl lock.
setup_env
flock "$CCR_FAKE/run/lock/macprovider-pearl-updater.lock" sleep 30 &
LOCK_PID=$!
sleep 0.5
run deploy
[ "$RC" -eq 3 ] && grep -q 'pearl_locks_free' "$T/out" || fail "a held renewal lock must refuse the deploy (rc=$RC): $(cat "$T/out")"
live_unchanged "held lock"
kill "$LOCK_PID" 2>/dev/null || true; wait "$LOCK_PID" 2>/dev/null || true; LOCK_PID=""
note "ok: deploy refused while a renewal/deploy holds the Pearl lock"

# ---------------------------------------------------------------------------
# #1693 pricing releases.
# ---------------------------------------------------------------------------
YAML="$T/env/fake/opt/macprovider/coordinator.yaml"
git -C "$R" show "$LIVE_COMMIT:phase4-coordinator/dist/coordinator.yaml" >"$T/prior-coordinator.yaml"
native_live_yaml "$T/prior-coordinator.yaml"
PRIOR_YAML_SHA="$(shasum -a 256 "$T/prior-coordinator.yaml" | cut -d' ' -f1)"
runc() { # <commit> <lane args...>; rc in RC
  local c="$1"; shift
  git -C "$R" update-ref refs/remotes/origin/main "$c"
  RC=0
  (cd "$R" && CCR_EXPECT_COMMIT="$c" bash scripts/catalog-content-release.sh "$@" --commit "$c") >"$T/out" 2>"$T/err" || RC=$?
}
pricing_field() { # <field>: from the preflight verdict line in $T/out
  python3 -c 'import json,sys;v=json.loads([l for l in open(sys.argv[1]) if l.startswith("{")][-1]);print((v.get("pricing") or {}).get(sys.argv[2], ""))' "$T/out" "$1"
}
prior_pair() { # <label>: yaml, current, window are exactly the prior pair; no journal
  [ "$(shasum -a 256 "$YAML" | cut -d' ' -f1)" = "$PRIOR_YAML_SHA" ] || fail "$1: coordinator.yaml is not the prior bytes"
  live_unchanged "$1"
  window_is "$1" "releases/test-prev-v1-0000000000000000"
  [ ! -e "$CCR_FAKE/opt/macprovider/.pricing-txn" ] || fail "$1: the pricing journal was left behind"
}
record_is() { # <label> <yaml sha> <card file>: the applied-config record's digests
  python3 - "$CCR_FAKE/run/macprovider/coordinator-applied-config.json" "$2" "$3" <<'PY' || fail "$1: applied-config record digests: $(cat "$CCR_FAKE/run/macprovider/coordinator-applied-config.json")"
import hashlib, json, sys
r = json.load(open(sys.argv[1]))
assert r["config_sha256"] == sys.argv[2], r["config_sha256"]
assert r["signed_rate_card_sha256"] == hashlib.sha256(open(sys.argv[3], "rb").read()).hexdigest()
PY
}
LIVE_CARD() { printf '%s' "$A_ROOT/releases/test-live-v1-0000000000000000/rate-card.json"; }
export CATALOG_GATEWAY_CONVERGENCE_SECONDS=3

# Preflight GO: pricing verdict, price table, pinned names, nothing changed.
setup_env
export CATALOG_GATEWAY_RATE_CARD_URL="http://127.0.0.1:$BUYER_PORT/gateway/v1/rate-card"
runc "$PRICE_COMMIT" --preflight
[ "$RC" -eq 0 ] || fail "pricing preflight GO expected (rc=$RC): $(cat "$T/out") $(tail -n 20 "$T/err")"
[ "$(wc -l <"$T/out" | tr -d ' ')" = 1 ] || fail "pricing preflight must print exactly one JSON line"
python3 - "$T/out" <<'PY' || fail "pricing preflight verdict shape: $(cat "$T/out")"
import json, re, sys
v = json.loads(open(sys.argv[1]).read())
names = {c["name"] for c in v["checks"]}
assert {"pricing_txn_absent", "pricing_release", "pricing_host_state", "pricing_effective_diff", "pricing_gate"} <= names, names
p = v["pricing"]
for k in ("pricing_diff_sha256", "candidate_config_sha256", "commit_block_sha256", "expected_rate_table_sha256",
          "expected_signed_rate_card_sha256", "prior_rate_table_sha256", "prior_signed_rate_card_sha256", "pinned_names_sha256"):
    assert re.fullmatch(r"[0-9a-f]{64}", p[k] or ""), k
assert isinstance(p["prior_billing_snapshot_id"], int) and p["prior_billing_snapshot_id"] > 0
assert "ancient-model" not in p["pinned_names"] and "qwen3-32b" in p["pinned_names"], p["pinned_names"]
moved = {m["model"] for m in p["models"]}
assert "qwen3-32b" in moved and "mlx-community/Qwen3-32B-4bit" in moved, moved
assert "weird name\\x01with control" in p["unresolved_names"], p["unresolved_names"]
assert all(r["old"]["row_key"] == r["new"]["row_key"] for r in p["model_resolutions"])
assert [r["name"] for r in p["model_resolutions"]] == p["unresolved_names"], p["model_resolutions"]
PY
grep -q 'acknowledge with --pricing-diff-sha256' "$T/err" || fail "pricing preflight must show the price table: $(tail -n 20 "$T/err")"
QWEN32_RATES="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["rows"]["qwen3-32b"]; p, h, c = r["prompt_rate_per_mtok"], r["prompt_cache_hit_rate_per_mtok"], r["completion_rate_per_mtok"]; print(f"{p} / {h} / {c} -> {p} / {h} / {c + 10000}")' "$root/phase3-binary/dist/static/rate-card.json")"
grep -qF "qwen3-32b: $QWEN32_RATES" "$T/err" || fail "price table must show the qwen3-32b change"
PDIFF="$(pricing_field pricing_diff_sha256)"
cp "$T/out" "$T/pricing-verdict.json"
prior_pair "pricing preflight"
[ -z "$(ls "$CCR_RTMP")" ] || fail "pricing preflight left its Pearl scratch dir"
note "ok: pricing preflight GO (verdict digests, pinned names, price table, nothing changed)"

# Deploy without the acknowledgement / with a wrong one: refused, nothing changed.
runc "$PRICE_COMMIT" --deploy
[ "$RC" -eq 3 ] && grep -q "re-run with --pricing-diff-sha256 $PDIFF" "$T/out" || fail "a pricing deploy without the ack must refuse (rc=$RC): $(tail -n 5 "$T/out")"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$(printf 'ab%.0s' $(seq 1 32))"
[ "$RC" -eq 3 ] && grep -q 'does not match this preflight' "$T/out" || fail "a wrong ack must refuse (rc=$RC)"
prior_pair "missing/mismatched ack"
note "ok: pricing deploy refuses without the acknowledged diff digest"

# The acknowledged digest covers the names the live binary resolves: when only
# a Go-resolved name's price differs, the digest moves, the table shows its
# old/new rates, and the earlier acknowledgement no longer deploys.
setup_env; touch "$CCR_TEST_CTL/dryload-resolve-skew"
runc "$PRICE_COMMIT" --preflight
[ "$RC" -eq 0 ] || fail "pricing preflight with a Go-resolved price change (rc=$RC): $(tail -n 20 "$T/err")"
SKEW_PDIFF="$(pricing_field pricing_diff_sha256)"
[ -n "$SKEW_PDIFF" ] && [ "$SKEW_PDIFF" != "$PDIFF" ] || fail "a Go-resolved price change must change the acknowledged digest ($SKEW_PDIFF vs $PDIFF)"
DEFAULT_SKEW="$(python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["rows"]["default"]; p, h, c = r["prompt_rate_per_mtok"], r["prompt_cache_hit_rate_per_mtok"], r["completion_rate_per_mtok"]; print(f"{p} / {h} / {c} -> {p} / {h} / {c + 1}")' "$root/phase3-binary/dist/static/rate-card.json")"
grep -qF "weird name\x01with control (resolved by the live binary): $DEFAULT_SKEW" "$T/err" || fail "price table must show the Go-resolved name's old/new rates: $(tail -n 20 "$T/err")"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 3 ] && grep -q 'does not match this preflight' "$T/out" || fail "the pre-skew ack must not deploy a Go-resolved price change (rc=$RC)"
prior_pair "Go-resolved price change"
note "ok: the acknowledged digest covers Go-resolved names"

# Happy path.
setup_env
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 0 ] || fail "pricing deploy (rc=$RC): $(tail -n 40 "$T/out") $(tail -n 20 "$T/err")"
git -C "$R" show "$PRICE_COMMIT:phase4-coordinator/dist/coordinator.yaml" >"$T/cand-coordinator.yaml"
native_live_yaml "$T/cand-coordinator.yaml"
CAND_SHA="$(shasum -a 256 "$T/cand-coordinator.yaml" | cut -d' ' -f1)"
[ "$(shasum -a 256 "$YAML" | cut -d' ' -f1)" = "$CAND_SHA" ] || fail "the live yaml must be the prior yaml with the commit's rate_card block"
[ "$(stat -c '%a' "$YAML" 2>/dev/null || stat -f '%Lp' "$YAML")" = 640 ] || fail "the installed yaml must keep 0640"
case "$(readlink "$A_ROOT/current")" in releases/test-new-v1-*) ;; *) fail "pricing deploy did not activate the release" ;; esac
record_is "pricing happy path" "$CAND_SHA" "$A_ROOT/$(readlink "$A_ROOT/current")/rate-card.json"
[ ! -e "$CCR_FAKE/opt/macprovider/.pricing-txn" ] || fail "a verified pricing journal must be finalized"
grep -q 'gateway convergence: .* serves the release rate card' "$T/out" || fail "gateway convergence must be checked: $(tail -n 5 "$T/out")"
grep -q 'journal phase verified' "$T/out" || fail "the journal must pass through verified: $(grep -c journal "$T/out")"
grep -qx "commit=$PRICE_COMMIT" "$CCR_FAKE/opt/macprovider/.pricing-runtime-floor" || fail "the first pricing release must write the pricing runtime floor naming its commit"
note "ok: pricing deploy splices the yaml 0640, verifies record digests, finalizes the journal, sets the runtime floor"

# Gateway not converged: alert only, still exit 0.
setup_env
touch "$CCR_TEST_CTL/gateway-stale"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 0 ] && grep -q 'ALERT (informational, not rolled back)' "$T/out" || fail "an unconverged gateway must alert only (rc=$RC): $(tail -n 10 "$T/out")"
case "$(readlink "$A_ROOT/current")" in releases/test-new-v1-*) ;; *) fail "gateway alert must not roll back" ;; esac
note "ok: gateway not converged -> alert only"

# Pricing-only (only credit rates of existing rows moved): GO and deployed with
# the canary unconfigured; the canary is never contacted and evidence (c) is
# skipped. A pricing release with other content drift still needs the canary.
no_canary_env() { export CATALOG_CANARY_PROVIDER_ID="" CATALOG_CANARY_SSH_TARGET=""; }
setup_env; no_canary_env
runc "$PRICE_ONLY_COMMIT" --preflight
[ "$RC" -eq 0 ] || fail "pricing-only preflight GO expected with the canary unset (rc=$RC): $(cat "$T/out") $(tail -n 20 "$T/err")"
python3 - "$T/out" <<'PY' || fail "pricing-only verdict shape: $(cat "$T/out")"
import json, sys
v = json.loads(open(sys.argv[1]).read())
c = {x["name"]: x for x in v["checks"]}
assert v["go"] is True and v["pricing_only"] is True, (v["go"], v["pricing_only"])
assert c["pricing_only"]["ok"], c["pricing_only"]
for name in ("canary_config", "canary_token_operator_key", "canary_reachable"):
    assert c[name]["ok"] and c[name]["detail"] == "not required: pricing-only release", c[name]
assert c["window_coverage"]["ok"], c["window_coverage"]
assert [x["name"] for x in v["checks"]].count("canary_config") == 1
PY
PODIFF="$(pricing_field pricing_diff_sha256)"
runc "$PRICE_ONLY_COMMIT" --deploy --pricing-diff-sha256 "$PODIFF"
[ "$RC" -eq 0 ] || fail "pricing-only deploy with the canary unset (rc=$RC): $(tail -n 40 "$T/out") $(tail -n 20 "$T/err")"
grep -q 'evidence (c): skipped, pricing-only release' "$T/out" || fail "pricing-only deploy must skip evidence (c): $(grep evidence "$T/out")"
case "$(readlink "$A_ROOT/current")" in releases/test-new-v1-*) ;; *) fail "pricing-only deploy did not activate the release" ;; esac
[ ! -e "$CCR_TEST_CTL/canary-ssh.log" ] && [ ! -e "$CCR_TEST_CTL/canary-cli.log" ] ||
  fail "a pricing-only release must not touch the canary: $(cat "$CCR_TEST_CTL/canary-ssh.log" "$CCR_TEST_CTL/canary-cli.log" 2>/dev/null)"
[ ! -e "$CCR_FAKE/opt/macprovider/.pricing-txn" ] || fail "pricing-only deploy must finalize the journal"
note "ok: pricing-only release: preflight GO and deploy with the canary unset, evidence (c) skipped, canary untouched"

setup_env; no_canary_env
runc "$PRICE_COMMIT" --preflight
[ "$RC" -eq 3 ] || fail "a pricing release with other content drift must need the canary (rc=$RC): $(cat "$T/out")"
[ "$(verdict_check canary_config)" = false ] || fail "canary_config must fail for a non-pricing-only release: $(cat "$T/out")"
python3 -c 'import json,sys;v=json.loads(open(sys.argv[1]).read());assert v["pricing_only"] is False and not any(c["name"]=="pricing_only" for c in v["checks"])' "$T/out" ||
  fail "a pricing release with other content drift must not be pricing-only: $(cat "$T/out")"
prior_pair "non-pricing-only pricing release without the canary"
note "ok: a pricing release with other content drift keeps the canary gates"

# Marking the journal verified fails: the run does NOT succeed, the journal
# stays in `verifying` (no in-lane rollback), and --recover-pricing-txn rolls
# the unverified transaction back.
pricing_journal_phase() { python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["phase"])' "$CCR_FAKE/opt/macprovider/.pricing-txn/txn.json"; }
setup_env
touch "$CCR_TEST_CTL/fail-verified"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 5 ] && grep -q 'could not be marked verified' "$T/out" || fail "a failed verified mark must not report success (rc=$RC): $(tail -n 20 "$T/out") $(tail -n 5 "$T/err")"
grep -q 'DONE:' "$T/out" && fail "a failed verified mark must not log DONE"
grep -q 'ROLLBACK' "$T/out" && fail "a failed verified mark must keep the journal for recovery, not roll back in-lane"
[ "$(pricing_journal_phase)" = verifying ] || fail "the journal must stay in verifying (got $(pricing_journal_phase))"
rm -f "$CCR_TEST_CTL/fail-verified"
RC=0; (cd "$R" && bash scripts/catalog-content-release.sh --recover-pricing-txn) >"$T/out" 2>"$T/err" || RC=$?
[ "$RC" -eq 0 ] || fail "--recover-pricing-txn must roll an unverified journal back (rc=$RC): $(tail -n 20 "$T/out") $(tail -n 10 "$T/err")"
prior_pair "recover after a failed verified mark"
record_is "recover after a failed verified mark" "$PRIOR_YAML_SHA" "$(LIVE_CARD)"
note "ok: verified mark fails -> exit 5, journal kept in verifying, recovery rolls back"

# Finalize fails after a durable `verified`: exit 0 with an ALERT, the price
# stays live, and --recover-pricing-txn finalizes the candidate (no rollback).
setup_env
touch "$CCR_TEST_CTL/fail-finalize-once"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 0 ] && grep -q 'ALERT: the pricing journal is verified but could not be finalized' "$T/out" || fail "a finalize failure after verified must exit 0 with an ALERT (rc=$RC): $(tail -n 20 "$T/out")"
grep -q 'ROLLBACK' "$T/out" && fail "a verified price must never be rolled back"
[ "$(pricing_journal_phase)" = verified ] || fail "the journal must stay verified (got $(pricing_journal_phase))"
[ "$(shasum -a 256 "$YAML" | cut -d' ' -f1)" = "$CAND_SHA" ] || fail "the candidate yaml must stay live after a finalize failure"
[ -f "$CCR_FAKE/opt/macprovider/.pricing-txn/tier2-trust-root.yaml" ] || fail "begin must pin the gate's Tier-2 trust root in the journal"
rm -f "$CCR_TEST_CTL/verify-directory-calls.log"
RC=0; (cd "$R" && bash scripts/catalog-content-release.sh --recover-pricing-txn) >"$T/out" 2>"$T/err" || RC=$?
[ "$RC" -eq 0 ] || fail "--recover-pricing-txn must finalize a verified journal (rc=$RC): $(tail -n 20 "$T/out") $(tail -n 10 "$T/err")"
[ ! -e "$CCR_FAKE/opt/macprovider/.pricing-txn" ] || fail "recovery must finalize the verified journal"
# #1693 E2 V4: the terminal verify-directory ran on Pearl from the shipped
# bundle with the journal's pinned trust root (the default path is absent there).
grep -q "/opt/macprovider/.pricing-txn/tier2-trust-root.yaml ok\$" "$CCR_TEST_CTL/verify-directory-calls.log" ||
  fail "--recover-pricing-txn must verify the verified side with the journal's Tier-2 trust root: $(cat "$CCR_TEST_CTL/verify-directory-calls.log" 2>/dev/null)"
[ "$(shasum -a 256 "$YAML" | cut -d' ' -f1)" = "$CAND_SHA" ] || fail "recovery must not roll back a verified journal"
case "$(readlink "$A_ROOT/current")" in releases/test-new-v1-*) ;; *) fail "recovery must keep the verified release current" ;; esac
note "ok: finalize fails after verified -> exit 0 + ALERT, recovery finalizes the candidate"

# A verified journal begun without a pinned trust root (pre-fix helper): the
# recovery uses the operator checkout's HEAD coordinator.yaml, shipped beside
# the verifier and sha-pinned, never the verifier's absent default.
setup_env
touch "$CCR_TEST_CTL/fail-finalize-once"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 0 ] && [ "$(pricing_journal_phase)" = verified ] || fail "setup: a verified journal must be kept (rc=$RC)"
python3 - "$CCR_FAKE/opt/macprovider/.pricing-txn/txn.json" <<'PY2'
import json, sys
t = json.load(open(sys.argv[1])); del t["tier2_trust_root_sha256"]; json.dump(t, open(sys.argv[1], "w"))
PY2
rm -f "$CCR_FAKE/opt/macprovider/.pricing-txn/tier2-trust-root.yaml" "$CCR_TEST_CTL/verify-directory-calls.log"
RC=0; (cd "$R" && bash scripts/catalog-content-release.sh --recover-pricing-txn) >"$T/out" 2>"$T/err" || RC=$?
[ "$RC" -eq 0 ] && [ ! -e "$CCR_FAKE/opt/macprovider/.pricing-txn" ] || fail "--recover-pricing-txn must finalize an unpinned verified journal with the shipped trust root (rc=$RC): $(tail -n 10 "$T/err")"
grep -q "/tier2-trust-root.yaml ok\$" "$CCR_TEST_CTL/verify-directory-calls.log" && ! grep -q "/.pricing-txn/" "$CCR_TEST_CTL/verify-directory-calls.log" ||
  fail "an unpinned journal must verify with the shipped trust root: $(cat "$CCR_TEST_CTL/verify-directory-calls.log" 2>/dev/null)"
note "ok: an unpinned verified journal is finalized with the operator's sha-pinned trust root"

# NO_GO before any mutation.
pricing_no_go() { # <label> <check> <commit>
  runc "${3:-$PRICE_COMMIT}" --preflight
  [ "$RC" -eq 3 ] || fail "$1: pricing preflight must be NO_GO (rc=$RC): $(tail -n 5 "$T/err")"
  [ "$(verdict_check "$2")" = false ] || fail "$1: check $2 must fail: $(cat "$T/out")"
  prior_pair "$1"
  note "ok: pricing NO_GO $1 ($2)"
}
setup_env; mkdir -p "$CCR_FAKE/opt/macprovider/.coordinator-deploy-rollback"; pricing_no_go "foreign deploy recovery state" pricing_host_state
grep -q 'coordinator deploy rollback snapshot present' "$T/out" || fail "foreign state must be named"
setup_env; printf '#!/bin/sh\n# pre-guard copy\n' >"$CCR_FAKE/usr/local/sbin/macprovider-pearl-update"; pricing_no_go "installed writer hash mismatch" pricing_host_state
grep -q 'macprovider-pearl-update is sha' "$T/out" || fail "a pre-guard installed writer must be named"
setup_env; rm -f "$CCR_FAKE/opt/macprovider/coordinator-pricing-recover"; pricing_no_go "recovery helper not installed" pricing_host_state
setup_env; touch "$CCR_TEST_CTL/no-closer-want"; pricing_no_go "closer not wanted by the coordinator" pricing_host_state
setup_env; printf 'rewards:\n  global_multiplier: 1.0\n' >"$CCR_FAKE/etc/macprovider/coordinator.pearl-overlays.yaml"
kill -USR1 "$(cat "$CCR_FAKE/coordinator.pid")"; sleep 1
pricing_no_go "pricing keys in the overlay" pricing_host_state
setup_env; touch "$CCR_TEST_CTL/record-legacy"; kill -USR1 "$(cat "$CCR_FAKE/coordinator.pid")"; sleep 1
pricing_no_go "pre-#1693 coordinator record" pricing_host_state
grep -q '"detail": "pricing needs the #1693 enabling runtime release' "$T/out" || fail "a legacy record must lead with the enabling release hint: $(cat "$T/out")"
setup_env; pricing_no_go "commit block does not bind the card" content_gate "$BADBLOCK_COMMIT"
setup_env; touch "$CCR_TEST_CTL/dryload-parity-skew"; pricing_no_go "dry-load parity mismatch" coordinator_dry_load
# An added row capturing only its own key (default -> the row) is GO with no
# acknowledgement; the same move seen through a request_log name that
# normalizes onto it still needs one.
setup_env
runc "$MOVE_COMMIT" --preflight
[ "$RC" -eq 0 ] || fail "an added row capturing only its own key must be GO without an acknowledgement (rc=$RC): $(cat "$T/out")"
grep -q 'foo-model: .* (row default -> foo-model)' "$T/err" || fail "the added row's own key must still be shown in the price table: $(tail -n 20 "$T/err")"
python3 - "$REQUEST_LOG" <<'PY'
import datetime, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("INSERT INTO request_log (ts_utc, model) VALUES (?, ?)",
            (datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"), "mlx-community/Foo-Model-4bit"))
con.commit()
PY
pricing_no_go "unacknowledged move seen only in the request log" pricing_effective_diff "$MOVE_COMMIT"
grep -q 'mlx-community/Foo-Model-4bit' "$T/out" || fail "the unacknowledged request-log name must be named"

# Yaml moved under the lock (after the lease checks, before the publish).
setup_env
cat >>"$T/bin/rsync" <<'RSYNC'
if [ -e "$CCR_TEST_CTL/tamper-yaml" ]; then printf '# edited under the lock\n' >>"$CCR_FAKE/opt/macprovider/coordinator.yaml"; fi
RSYNC
touch "$CCR_TEST_CTL/tamper-yaml"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 1 ] && grep -q 'coordinator config changed since the lease dry-load; not mutating' "$T/err" || fail "a yaml moved under the lock must refuse (rc=$RC): $(tail -n 10 "$T/err")"
live_unchanged "yaml moved under lock"
[ ! -e "$CCR_FAKE/opt/macprovider/.pricing-txn" ] || fail "a refused publish must not leave a journal"
grep -q '# edited under the lock' "$YAML" || fail "the refused publish must not rewrite the yaml"
note "ok: yaml moved under the lock -> refused before any mutation"

# Rollbacks restore yaml + current + window together; the record is the prior.
pricing_rollback_case() { # <label> <ctl file> <expected evidence step>
  setup_env
  [ -z "$2" ] || { case "$2" in *=*) printf '%s\n' "${2#*=}" >"$CCR_TEST_CTL/${2%%=*}" ;; *) touch "$CCR_TEST_CTL/$2" ;; esac; }
  runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
  [ "$RC" -eq 4 ] || fail "$1: expected rollback exit 4 (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 10 "$T/err")"
  grep -q "EVIDENCE ($3) FAILED" "$T/out" || fail "$1: evidence ($3) did not fail: $(tail -n 20 "$T/out")"
  prior_pair "$1"
  record_is "$1" "$PRIOR_YAML_SHA" "$(LIVE_CARD)"
  grep -q 'pricing journal rolled back and finalized' "$T/out" || fail "$1: the journal must be rolled back and finalized"
  note "ok: pricing rollback on $1"
}
pricing_rollback_case "HUP rejected" reject-version=test-new-v1 a
pricing_rollback_case "billing txn failure (half-applied HUP)" billing-fail-once a
pricing_rollback_case "served bytes stale (a)" serve-stale a

# Interrupt while the publish is in flight: journal-driven rollback.
setup_env
touch "$CCR_TEST_CTL/publish-slow"
git -C "$R" update-ref refs/remotes/origin/main "$PRICE_COMMIT"
(cd "$R" && CCR_EXPECT_COMMIT="$PRICE_COMMIT" exec bash scripts/catalog-content-release.sh --deploy --commit "$PRICE_COMMIT" --pricing-diff-sha256 "$PDIFF") >"$T/out" 2>"$T/err" &
deploy_pid=$!
for _ in $(seq 1 600); do [ -e "$CCR_TEST_CTL/publish-started" ] && break; kill -0 "$deploy_pid" 2>/dev/null || break; sleep 0.1; done
[ -e "$CCR_TEST_CTL/publish-started" ] || fail "pricing interrupt: the publish never started: $(tail -n 20 "$T/out")"
kill -TERM "$deploy_pid"
RC=0; wait "$deploy_pid" || RC=$?
[ "$RC" -eq 71 ] || fail "pricing interrupt must exit 71 after rolling back (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 5 "$T/err")"
prior_pair "pricing interrupt during publish"
note "ok: an interrupt during a pricing publish rolls yaml, current and window back from the journal"

# Lease lost after activation: no rollback, journal kept; every writer (this
# lane included) refuses; --recover-pricing-txn restores and finalizes.
setup_env
touch "$CCR_TEST_CTL/canary-stuck"
git -C "$R" update-ref refs/remotes/origin/main "$PRICE_COMMIT"
(cd "$R" && CCR_EXPECT_COMMIT="$PRICE_COMMIT" exec bash scripts/catalog-content-release.sh --deploy --commit "$PRICE_COMMIT" --pricing-diff-sha256 "$PDIFF") >"$T/out" 2>"$T/err" &
deploy_pid=$!
for _ in $(seq 1 600); do [ -e "$CCR_TEST_CTL/canary-restarts.log" ] && break; kill -0 "$deploy_pid" 2>/dev/null || break; sleep 0.1; done
[ -e "$CCR_TEST_CTL/canary-restarts.log" ] || fail "pricing lease-lost: evidence (c) never started: $(tail -n 20 "$T/out")"
pkill -9 -f "$CCR_FAKE/tmp/macprovider-activation-lease" || fail "pricing lease-lost: no lease runner to kill"
RC=0; wait "$deploy_pid" || RC=$?
[ "$RC" -eq 6 ] || fail "pricing lease lost must exit 6 (rc=$RC): $(tail -n 20 "$T/out")"
grep -q 'ROLLBACK' "$T/out" && fail "pricing lease-lost must not roll back from a separate session"
grep -q -- '--recover-pricing-txn' "$T/out" || fail "pricing lease-lost must name --recover-pricing-txn"
[ -d "$CCR_FAKE/opt/macprovider/.pricing-txn" ] || fail "pricing lease-lost must keep the journal"
rm -f "$CCR_TEST_CTL/canary-stuck"
run preflight
[ "$RC" -eq 3 ] && [ "$(verdict_check pricing_txn_absent)" = false ] || fail "any release must be NO_GO while a pricing journal exists (rc=$RC)"
RC=0; (cd "$R" && bash scripts/catalog-content-release.sh --recover-pricing-txn) >"$T/out" 2>"$T/err" || RC=$?
[ "$RC" -eq 0 ] || fail "--recover-pricing-txn must restore and finalize (rc=$RC): $(tail -n 20 "$T/out") $(tail -n 10 "$T/err")"
prior_pair "recover after lease loss"
record_is "recover after lease loss" "$PRIOR_YAML_SHA" "$(LIVE_CARD)"
RC=0; (cd "$R" && bash scripts/catalog-content-release.sh --recover-pricing-txn) >"$T/out" 2>"$T/err" || RC=$?
[ "$RC" -eq 0 ] && grep -q 'no pricing transaction journal' "$T/out" || fail "--recover-pricing-txn with no journal must be a no-op (rc=$RC)"
note "ok: lease lost -> journal kept, every writer refuses, --recover-pricing-txn restores the prior pair"

# A name pinned by the saved preflight verdict: a new request-log name after
# preflight does not invalidate the acknowledgement (no new move).
setup_env
python3 - "$REQUEST_LOG" <<'PY'
import datetime, sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("INSERT INTO request_log (ts_utc, model) VALUES (?, ?)",
            (datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ"), "brand-new-model"))
con.commit()
PY
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 3 ] || fail "without the saved verdict a newly seen name re-pins and changes the digest (rc=$RC)"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF" --preflight-verdict "$T/pricing-verdict.json"
[ "$RC" -eq 0 ] || fail "the saved verdict's pinned names must keep the ack valid (rc=$RC): $(tail -n 30 "$T/out")"
grep -q 'reusing the .* model names pinned by the saved preflight verdict' "$T/out" || fail "the pinned names must be reused"
note "ok: --preflight-verdict pins the name set; a new name without a move keeps the ack valid"
git -C "$R" update-ref refs/remotes/origin/main "$COMMIT"

# ---------------------------------------------------------------------------
# #1693 E2 (fake-Pearl) regressions, each under the real condition.
# ---------------------------------------------------------------------------
# V1 bug 1: the under-lock content gate verifies with the SAME Tier-2 trust
# root as the preflight (the commit's coordinator.yaml, shipped + sha-pinned);
# a verifier copy on Pearl has no repository coordinator.yaml beside it.
setup_env
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 0 ] || fail "E2 V1: pricing deploy under the real trust-root resolution (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 10 "$T/err")"
[ "$(grep -c 'under-lock ok' "$CCR_TEST_CTL/gate-calls.log")" = 1 ] || fail "E2 V1: the under-lock gate must have passed once"
# V1 bug 2: the candidate was read by the service user without widening the
# helper dir, and its dedicated dir is cleaned up.
ls -d /tmp/macprovider-pricing-candidate.* >/dev/null 2>&1 && fail "E2 V1: the pricing candidate dir must be removed after the run"
note "ok: E2 V1 pricing deploy: trust root beside the verifier, service-readable candidate outside the 0700 helper dir"
setup_env
cat >>"$T/bin/rsync" <<'RSYNC'
if [ -e "$CCR_TEST_CTL/tamper-trust-root" ]; then for f in /tmp/macprovider-autotune-lock.*/tier2-trust-root.yaml; do printf '# swapped\n' >>"$f"; done; fi
RSYNC
touch "$CCR_TEST_CTL/tamper-trust-root"
run deploy
[ "$RC" -eq 1 ] && grep -q 'the Tier-2 trust root beside the verifier is not the preflight one; not mutating' "$T/err" ||
  fail "E2 V1: a Tier-2 trust root swapped under the lock must refuse pre-mutation (rc=$RC): $(tail -n 10 "$T/err")"
live_unchanged "trust root swapped under the lock"
note "ok: E2 V1 a trust root that differs from the preflight's refuses under the lock"
setup_env; touch "$CCR_TEST_CTL/service-user-denied"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 1 ] && grep -q 'the coordinator service user cannot read the pricing candidate' "$T/err" ||
  fail "E2 V1: an unreadable candidate must refuse pre-mutation (rc=$RC): $(tail -n 10 "$T/err")"
prior_pair "unreadable pricing candidate"
note "ok: E2 V1 a candidate the service user cannot read refuses before any mutation"

# V1 bug 6: the request_log is found from the effective storage.db_path.
setup_env
mv "$REQUEST_LOG" "$CCR_FAKE/opt/macprovider/relative-request-log.db"
printf 'storage:\n  db_path: "relative-request-log.db"\n' >"$CCR_FAKE/etc/macprovider/coordinator.pearl-overlays.yaml"
kill -USR1 "$(cat "$CCR_FAKE/coordinator.pid")"; sleep 1
runc "$PRICE_COMMIT" --preflight
[ "$RC" -eq 0 ] || fail "E2 V1: an overlay storage.db_path relative to the working dir must be read (rc=$RC): $(cat "$T/out")"
note "ok: E2 V1 request_log from the overlay's relative storage.db_path"
setup_env; rm -f "$REQUEST_LOG"
pricing_no_go "request_log database absent" pricing_effective_diff
grep -q 'storage.db_path' "$T/out" || fail "E2 V1: a missing request_log must name storage.db_path: $(cat "$T/out")"

# V10 bug 8/9: a pre-#1693 recovery unit (no pricing pre-start) is NO_GO, and
# the operator hint leads the (long) detail.
setup_env
printf '[Unit]\nDescription=Recover interrupted Mac Provider coordinator deploy\nBefore=macprovider-coordinator.service\n\n[Service]\nType=oneshot\nExecStart=/opt/macprovider/coordinator-deploy-recover --pre-start\n' \
  >"$CCR_FAKE/etc/systemd/system/macprovider-coordinator-deploy-recovery.service"
rm -f "$CCR_FAKE/opt/macprovider/coordinator-config-guard.sh" "$CCR_FAKE/etc/systemd/system/macprovider-coordinator-pricing-close.service"
pricing_no_go "pre-#1693 recovery unit (pricing pre-start missing)" pricing_host_state
grep -q '"detail": "pricing recovery DISABLED: the recovery unit lacks the coordinator-pricing-recover --pre-start line' "$T/out" ||
  fail "E2 V10: the disabled-recovery hint must lead the detail: $(cat "$T/out")"
grep -q 'macprovider-coordinator-pricing-close.service is missing' "$T/out" || fail "E2 V10: the full problem list must survive (not cut at 600 chars): $(cat "$T/out")"

# Enabling rollout step 4: --host-check proves pricing readiness read-only.
setup_env
runc "$PRICE_COMMIT" --host-check
[ "$RC" -eq 0 ] && [ "$(verdict_check pricing_host_state)" = true ] || fail "--host-check on a pricing-ready host must pass (rc=$RC): $(cat "$T/out") $(tail -n 5 "$T/err")"
[ "$(wc -l <"$T/out" | tr -d ' ')" = 1 ] || fail "--host-check prints exactly one JSON verdict"
prior_pair "--host-check"
setup_env; touch "$CCR_TEST_CTL/record-legacy"; kill -USR1 "$(cat "$CCR_FAKE/coordinator.pid")"; sleep 1
runc "$PRICE_COMMIT" --host-check
[ "$RC" -eq 3 ] && [ "$(verdict_check pricing_host_state)" = false ] || fail "--host-check against a pre-#1693 coordinator must fail (rc=$RC): $(cat "$T/out")"
note "ok: --host-check exercises pricing_host_state read-only (ready -> 0, pre-#1693 coordinator -> 3)"

# V8 bugs 3/5: the operator stops the coordinator instead of letting it apply
# the HUP; the rollback does not signal a stopped coordinator, restarts it,
# waits for a slow boot (longer than CATALOG_EVIDENCE_SETTLE_SECONDS) and proves
# the prior pair from the boot record: exit 4, never "state mismatch".
setup_env; touch "$CCR_TEST_CTL/stop-on-hup"; printf '6\n' >"$CCR_TEST_CTL/restart-delay"
runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 4 ] || fail "E2 V8: stop mid-verify must roll back completely after a slow restart (rc=$RC): $(tail -n 30 "$T/out") $(tail -n 10 "$T/err")"
grep -q 'rollback: coordinator not ready; SIGHUP not sent' "$T/out" || fail "E2 V8: the rollback must not signal a stopped coordinator: $(tail -n 30 "$T/out")"
grep -q 'state mismatch' "$T/out" "$T/err" && fail "E2 V8: a stopped/booting coordinator must never be diagnosed as a state mismatch"
grep -q 'pricing journal rolled back and finalized' "$T/out" || fail "E2 V8: the journal must be finalized after the boot proof"
prior_pair "stop mid-verify + slow restart"
kill -0 "$STUB_PID" 2>/dev/null || fail "E2 V8: the coordinator died"
note "ok: E2 V8 stop mid-verify: no SIGHUP to a stopped coordinator, the slow restart is waited for, exit 4"

# E2 V8 run3: the controlled restart boots longer than the lane's readiness
# budget (the coordinator's startup ledger scan grows with the day's traffic).
# The lane exits 5, but the journal it leaves is handed to the pricing closer
# (restored-unverified with a restore stamp, prior pair on disk), never
# `rolling-back`: the restart's boot record closes it without an operator.
setup_env; touch "$CCR_TEST_CTL/stop-on-hup"; printf '12\n' >"$CCR_TEST_CTL/restart-delay"
CATALOG_COORDINATOR_READY_SECONDS=2 runc "$PRICE_COMMIT" --deploy --pricing-diff-sha256 "$PDIFF"
[ "$RC" -eq 5 ] || fail "E2 V8 run3: a restart slower than the readiness budget must exit 5 (rc=$RC): $(tail -n 30 "$T/out")"
[ "$(python3 -c 'import json,sys;t=json.load(open(sys.argv[1]));print(t["phase"], bool((t.get("restore") or {}).get("nonce")))' "$CCR_FAKE/opt/macprovider/.pricing-txn/txn.json")" = "restored-unverified True" ] ||
  fail "E2 V8 run3: the lane must hand the journal to the pricing closer (restored-unverified + restore stamp): $(cat "$CCR_FAKE/opt/macprovider/.pricing-txn/txn.json")"
[ "$(shasum -a 256 "$YAML" | cut -d' ' -f1)" = "$PRIOR_YAML_SHA" ] || fail "E2 V8 run3: coordinator.yaml is not the prior bytes"
live_unchanged "E2 V8 run3"
for _ in $(seq 1 200); do grep -q 'coordinator started' "$CCR_FAKE/journal.log" && break; sleep 0.1; done
RC=0; (cd "$R" && bash scripts/catalog-content-release.sh --recover-pricing-txn) >"$T/out" 2>"$T/err" || RC=$?
[ "$RC" -eq 0 ] || fail "E2 V8 run3: the handed-over journal must close from the restart's boot record (rc=$RC): $(tail -n 20 "$T/out") $(tail -n 10 "$T/err")"
prior_pair "E2 V8 run3 handed-over journal"
git -C "$R" update-ref refs/remotes/origin/main "$COMMIT"
note "ok: E2 V8 run3: a restart slower than the budget leaves a closer-owned restored-unverified journal, closed by the boot record"

# V8 bug 3: --recover-pricing-txn against a coordinator still booting (its
# SIGHUP handler not yet installed) waits for /healthz, never kills it.
setup_env
touch "$CCR_TEST_CTL/canary-stuck"
git -C "$R" update-ref refs/remotes/origin/main "$PRICE_COMMIT"
(cd "$R" && CCR_EXPECT_COMMIT="$PRICE_COMMIT" exec bash scripts/catalog-content-release.sh --deploy --commit "$PRICE_COMMIT" --pricing-diff-sha256 "$PDIFF") >"$T/out" 2>"$T/err" &
deploy_pid=$!
for _ in $(seq 1 600); do [ -e "$CCR_TEST_CTL/canary-restarts.log" ] && break; kill -0 "$deploy_pid" 2>/dev/null || break; sleep 0.1; done
pkill -9 -f "$CCR_FAKE/tmp/macprovider-activation-lease" || fail "E2 V8 recover: no lease runner to kill"
RC=0; wait "$deploy_pid" || RC=$?
[ "$RC" -eq 6 ] || fail "E2 V8 recover: lease lost must exit 6 (rc=$RC)"
rm -f "$CCR_TEST_CTL/canary-stuck"
printf '4\n' >"$CCR_TEST_CTL/restart-delay"
kill -USR1 "$STUB_PID"; sleep 0.5
RC=0; (cd "$R" && bash scripts/catalog-content-release.sh --recover-pricing-txn) >"$T/out" 2>"$T/err" || RC=$?
kill -0 "$STUB_PID" 2>/dev/null || fail "E2 V8 recover: the booting coordinator was SIGHUPed to death"
[ "$RC" -eq 0 ] || fail "E2 V8 recover: recovery must wait for readiness, then re-HUP and finalize (rc=$RC): $(tail -n 20 "$T/out") $(tail -n 10 "$T/err")"
prior_pair "recover against a booting coordinator"
git -C "$R" update-ref refs/remotes/origin/main "$COMMIT"
note "ok: E2 V8 --recover-pricing-txn waits for a booting coordinator instead of killing it"

printf '[test-catalog-content-release] ok: preflight, deploy, evidence rollback (a-d), HUP-rejected restart, interrupt/lease-lost, lease refusal, pricing lane (#1693)\n'
