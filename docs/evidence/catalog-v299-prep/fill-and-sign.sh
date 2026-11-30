#!/usr/bin/env bash
# Fill the two open v299 inputs, apply the staged changes to the catalog
# sources, restamp, and sign with streamvc-autotune-static-v4.
#
#   docs/evidence/catalog-v299-prep/fill-and-sign.sh <ac26-evidence-id> <cli-1.8.304-metallib-sha256>
#   docs/evidence/catalog-v299-prep/fill-and-sign.sh --glm-only
#
# --glm-only signs the GLM changes alone (sampled profile, no GLM slot ceiling) and adds no
# Inkling CB entry: the AC-26 leg (a) proof on 1.8.304 failed
# (docs/evidence/inkling2-ac26-1.8.304-2026-12-01/). Default release ID then ends in
# -glm53-sampled-uncapped-v299.
#
# Run from the repo root of a clean checkout of catalog/v299-prep rebased on
# origin/main, after published-2026-11-30-openrouter-reprice is live and after
# the AC-26 proof on CLI 1.8.304.
# It signs locally and stops; it commits nothing and deploys nothing. Commit
# the result, then go live through scripts/ops/catalog-activate.sh (AGENTS.md
# rule 8). Optional env: RELEASE_ID, GENERATED_AT, AUTOTUNE_PREVIOUS_RELEASE_DIR
# (default: the latest signed release on main, assembled from this checkout).
set -euo pipefail

GLM_ONLY=0
if [ "${1:-}" = --glm-only ]; then
  GLM_ONLY=1 AC26_ID="" METALLIB=""
else
  AC26_ID="${1:?usage: fill-and-sign.sh <ac26-evidence-id> <metallib-sha256> | --glm-only}"
  METALLIB="${2:?usage: fill-and-sign.sh <ac26-evidence-id> <metallib-sha256> | --glm-only}"
fi
CLI_VERSION="1.8.304"
REPO_ROOT="$(git rev-parse --show-toplevel)"
PREP="$REPO_ROOT/docs/evidence/catalog-v299-prep"
CATALOG="$REPO_ROOT/phase3-binary/catalog/autotune"
if [ "$GLM_ONLY" = 1 ]; then
  RELEASE_ID="${RELEASE_ID:-published-$(date -u +%Y-%m-%d)-glm53-sampled-uncapped-v299}"
else
  RELEASE_ID="${RELEASE_ID:-published-$(date -u +%Y-%m-%d)-glm53-sampled-inkling-cb-v299}"
fi
GENERATED_AT="${GENERATED_AT:-$(date -u +%Y-%m-%dT%H:00:00Z)}"
WORK="$(mktemp -d -t catalog-v299.XXXXXXXX)"
trap 'rm -rf "$WORK"' EXIT

cd "$REPO_ROOT"
[ -z "$(git status --porcelain)" ] || { echo "tree not clean" >&2; exit 1; }
if [ "$GLM_ONLY" = 0 ]; then
  [[ "$AC26_ID" =~ (^|[-_.])ac26([-_.]|$) ]] || { echo "evidence id needs an 'ac26' token" >&2; exit 1; }
  [[ "$METALLIB" =~ ^[0-9a-f]{64}$ ]] || { echo "metallib must be 64 lowercase hex" >&2; exit 1; }
fi

# 0. The previous release is the latest signed release committed here (the
#    2026-11-30 OpenRouter reprice once rebased; live by then).
if [ -z "${AUTOTUNE_PREVIOUS_RELEASE_DIR:-}" ]; then
  mkdir "$WORK/previous"
  cp phase3-binary/dist/static/*.json phase3-binary/dist/static/*.sig "$WORK/previous/"
  for f in release.json trusted-keys.json tier2-catalog.json; do
    [ -f "$WORK/previous/$f" ] || cp "$CATALOG/$f" "$WORK/previous/"
  done
  export AUTOTUNE_PREVIOUS_RELEASE_DIR="$WORK/previous"
fi

# 1. CLI 1.8.304 binary identity from its signed pearl-release.json.
#    Only the Inkling entries carry it; --glm-only skips it.
if [ "$GLM_ONLY" = 0 ]; then
  gh release download "v$CLI_VERSION" -R Augustas11/macprovider -D "$WORK" \
    -p pearl-release.json -p pearl-release.json.sig
  python3 scripts/provider-code-identity.py --emit-approved-identity \
    --pearl-release-json "$WORK/pearl-release.json" >/dev/null
fi

# 2. Inkling CB entries (both hardware classes) and the GLM sampled profile.
python3 - "$PREP/inkling-cb-entries.template.json" "$CATALOG" "$WORK/pearl-release.json" \
  "$AC26_ID" "$METALLIB" "$CLI_VERSION" "$GLM_ONLY" <<'PY'
import hashlib, json, pathlib, sys
template, catalog, pearl, ac26, metallib, version, glm_only = sys.argv[1:]
catalog = pathlib.Path(catalog)
glm_only = glm_only == "1"
ident = None if glm_only else json.loads(pathlib.Path(pearl).read_text())["provider_code_identity"]
entries = []
if not glm_only:
    if ident["binary_version"] != version:
        raise SystemExit(f"pearl-release.json is {ident['binary_version']}, expected {version}")
    (cdhash,) = [s["code_cdhash"] for s in ident["slices"] if s["arch"] == "arm64"]
    inkling = "thinkingmachines/inkling-2-mini"
    entries = json.loads(pathlib.Path(template).read_text())["entries"]
    for e in entries:
        e["metallib_sha256"] = metallib
        p = e["provenance"]
        p.update(evidence_id=ac26, studio_campaign_sha256=hashlib.sha256(ac26.encode()).hexdigest(),
                 provider_cli_version=version, package_manifest_sha256=ident["binary_sha256"],
                 live_executable_cdhash=cdhash)
        left = [v for v in json.dumps(e).split('"') if v.startswith(("FILL_", "DERIVED_"))]
        if left:
            raise SystemExit(f"unfilled placeholders: {left}")
cb_path = catalog / "continuous-batching-policy-source.json"
cb = json.loads(cb_path.read_text())
if not glm_only:
    cb["entries"] = [e for e in cb["entries"] if e["model_key"] != inkling] + entries
# GLM: no signed slot ceiling; 4 was the widest width measured, not a loss.
# The on-device CB self-check grants rows only with exact output and a gain.
for e in cb["entries"]:
    if e["model_key"] in {"zai-org/glm-5.3-flash", "zai-org/glm-5.3-flash-uncensored"}:
        e.pop("max_served_slots", None)
cb_path.write_text(json.dumps(cb, indent=2, sort_keys=True) + "\n")

# GLM-5.3-Flash back to the sampled profile it served under v277 (#2144).
# The uncensored row is a native-mtp-variants copy; variants re-expand it.
tuple_path = catalog / "native-mtp-admission-tuple.json"
tuples = json.loads(tuple_path.read_text())
changed = 0
for t in tuples:
    if t["entry"]["model_key"] in {"zai-org/glm-5.3-flash", "zai-org/glm-5.3-flash-uncensored"}:
        t["entry"]["request_feature_profile"] = "native_mtp_sampled_text_v1"
        changed += 1
if changed != 2:
    raise SystemExit(f"expected 2 GLM tuples, found {changed}")
tuple_path.write_text(json.dumps(tuples, indent=2, sort_keys=True) + "\n")
PY

# 3. Expand variants, restamp, sign against the live previous release, verify.
python3 scripts/catalog-release.py native-mtp-variants
python3 scripts/catalog-release.py restamp --release-id "$RELEASE_ID" --generated-at "$GENERATED_AT"
AUTOTUNE_STATIC_KEY_ID=streamvc-autotune-static-v4 scripts/resign-autotune-static.sh
python3 scripts/catalog-release.py verify --previous-release-dir "$AUTOTUNE_PREVIOUS_RELEASE_DIR"
# The tests read AUTOTUNE_PREVIOUS_RELEASE_DIR themselves; this run must not leak it into them.
env -u AUTOTUNE_PREVIOUS_RELEASE_DIR PYTHONDONTWRITEBYTECODE=1 python3 -m unittest scripts.tests.test_native_mtp_admission_sidecar \
  scripts.tests.test_native_mtp_rehearsal_release
git status --short
echo "signed $RELEASE_ID; commit, then scripts/ops/catalog-activate.sh status / next / next --run"
