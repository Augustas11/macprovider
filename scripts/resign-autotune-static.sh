#!/usr/bin/env bash
# Sign the generated SPEC-023 feed bytes and their release.json manifest with a
# trusted Ed25519 release key.

set -euo pipefail

# FROZEN (2026-12-11): the signed autotune catalog, the coordinator and its
# rewards.rate_card now live in MalibuAI/malibu-core, which is the single
# owner of catalog releases. This repo no longer carries
# phase4-coordinator/dist/coordinator.yaml, so a release shipped from here
# could not keep the coordinator's rate rows in step and would fork the
# release ledger. Cut and ship catalog releases from malibu-core instead.
case "${1:-}" in
  --help|-h)
    printf '%s: frozen; catalog releases ship from MalibuAI/malibu-core\n' "$(basename "$0")"
    exit 0
    ;;
  *)
    printf '%s: frozen; catalog releases ship from MalibuAI/malibu-core\n' "$(basename "$0")" >&2
    exit 1
    ;;
esac

# Direct signing must preserve the same qualified baseline as publication.
export MACPROVIDER_REQUIRED_CB_BASELINE="${MACPROVIDER_REQUIRED_CB_BASELINE:=studio-qwen3.6-a3b-v1}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
STATIC_DIR="$REPO_ROOT/phase3-binary/dist/static"
CATALOG_DIR="$REPO_ROOT/phase3-binary/catalog/autotune"
TRUSTED_KEYS="$CATALOG_DIR/trusted-keys.json"
KEY_ID="${AUTOTUNE_STATIC_KEY_ID:-streamvc-autotune-static-v4}"
KEY_VERSION="${KEY_ID##*-}"
DEFAULT_KEY_PATH="$HOME/.config/macprovider/keys/autotune-static-${KEY_VERSION}.private.base64"
KEY_PATH="${AUTOTUNE_STATIC_PRIVATE_KEY_PATH:-${AUTOTUNE_STATIC_V4_PRIVATE_KEY_PATH:-$DEFAULT_KEY_PATH}}"
TMP_DIR=""

fatal() {
  printf '[resign-autotune-static] ERROR: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

[ -f "$TRUSTED_KEYS" ] || fatal "missing trusted keyring: $TRUSTED_KEYS"
[ -f "$KEY_PATH" ] || fatal "private key not found at $KEY_PATH"
command -v swift >/dev/null 2>&1 || fatal "swift is required"
command -v python3 >/dev/null 2>&1 || fatal "python3 is required"

key_mode="$(stat -f '%A' "$KEY_PATH" 2>/dev/null || stat -c '%a' "$KEY_PATH" 2>/dev/null || echo '')"
case "$key_mode" in
  600|400) ;;
  *) fatal "private key $KEY_PATH has permissions $key_mode; expected 0600 or 0400" ;;
esac

public_b64="$(python3 - "$TRUSTED_KEYS" "$KEY_ID" <<'PY'
import json, pathlib, sys
data = json.loads(pathlib.Path(sys.argv[1]).read_text())
row = data.get("keys", {}).get(sys.argv[2])
if not isinstance(row, dict) or row.get("status") not in {"active", "bridge"}:
    raise SystemExit(f"unknown, retired, or malformed signing key: {sys.argv[2]}")
print(row["public_key_base64"])
PY
)" || fatal "key ID $KEY_ID is not authorized by the trusted keyring"

# SPEC-023 §3.7.8: the artifact feed is NEVER activated implicitly. This script
# runs `generate` twice (once to materialize the bytes it signs, once to rebind
# release.json to the fresh sidecars), so both invocations must be handed the
# same artifact-feed inputs or the second would disagree with the first.
#
#   AUTOTUNE_ACTIVATE_ARTIFACT_FEED=1     cut the FIRST artifact-bound release
#   AUTOTUNE_PREVIOUS_RELEASE_DIR=<dir>   previous signed artifact-bound release,
#                                         required for every cut after activation
#
# With neither set on a pre-activation repo this stays exactly the four-feed
# resign it has always been, even with autotune-artifacts-source.json committed.
GENERATE_ARGS=(generate --signer-key-id "$KEY_ID")
case "${AUTOTUNE_ACTIVATE_ARTIFACT_FEED:-0}" in
  1|true|yes) GENERATE_ARGS+=(--activate-artifact-feed) ;;
  0|false|no|"") ;;
  *) fatal "AUTOTUNE_ACTIVATE_ARTIFACT_FEED must be 1/0 (got ${AUTOTUNE_ACTIVATE_ARTIFACT_FEED})" ;;
esac
if [ -n "${AUTOTUNE_PREVIOUS_RELEASE_DIR:-}" ]; then
  [ -d "$AUTOTUNE_PREVIOUS_RELEASE_DIR" ] ||
    fatal "AUTOTUNE_PREVIOUS_RELEASE_DIR is not a directory: $AUTOTUNE_PREVIOUS_RELEASE_DIR"
  GENERATE_ARGS+=(--previous-release-dir "$AUTOTUNE_PREVIOUS_RELEASE_DIR")
fi

# Materialize canonical feed bytes before signing. Supplying the intended
# signer avoids trusting or parsing stale sidecars while repairing a release.
python3 "$REPO_ROOT/scripts/catalog-release.py" "${GENERATE_ARGS[@]}"

# Artifact-feed presence must AGREE across the catalog directory, dist/static,
# release.json, and the release ledger. `generate` writes both copies or neither,
# so a static body or sidecar that survives a run publishing no feed is a
# leftover that release.json and the ledger do not account for. Signing it would
# stage a signed feed alongside the release that nothing binds; refuse instead.
if [ ! -f "$CATALOG_DIR/autotune-artifacts.json" ]; then
  if [ -e "$STATIC_DIR/autotune-artifacts.json" ] || [ -e "$STATIC_DIR/autotune-artifacts.json.sig" ]; then
    fatal "this release publishes no artifact feed, but $STATIC_DIR/autotune-artifacts.json(.sig) exists; remove the stale static file or cut the activation release with AUTOTUNE_ACTIVATE_ARTIFACT_FEED=1"
  fi
fi

private_b64="$(tr -d '[:space:]' < "$KEY_PATH")"
[ -n "$private_b64" ] || fatal "private key file is empty"

# The private key is passed to the Swift signer as a FILE PATH, never as bytes in
# the child process environment (process env is a leakage surface even on the
# signing host). The Swift snippet reads and base64-decodes the file itself.
derived_public_b64="$(KEY_FILE="$KEY_PATH" swift -e '
import CryptoKit
import Foundation
let env = ProcessInfo.processInfo.environment
guard let path = env["KEY_FILE"],
      let text = try? String(contentsOfFile: path, encoding: .utf8),
      let raw = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw) else { exit(1) }
print(key.publicKey.rawRepresentation.base64EncodedString())
')" || fatal "private key is not a raw 32-byte Ed25519 key"

[ "$derived_public_b64" = "$public_b64" ] ||
  fatal "private key does not derive the trusted public key for $KEY_ID"

TMP_DIR="$(umask 077 && mktemp -d -t macprovider-autotune-sign.XXXXXXXX)" ||
  fatal "mktemp -d failed"

sign_one() {
  local json_path="$1"
  local output_path="$2"
  [ -f "$json_path" ] || fatal "missing input JSON: $json_path"

  local signature_b64
  signature_b64="$(KEY_FILE="$KEY_PATH" INPUT_PATH="$json_path" swift -e '
import CryptoKit
import Foundation
let env = ProcessInfo.processInfo.environment
guard let keyPath = env["KEY_FILE"],
      let keyText = try? String(contentsOfFile: keyPath, encoding: .utf8),
      let raw = Data(base64Encoded: keyText.trimmingCharacters(in: .whitespacesAndNewlines)),
      let path = env["INPUT_PATH"],
      let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: raw),
      let bytes = try? Data(contentsOf: URL(fileURLWithPath: path)),
      let signature = try? key.signature(for: bytes) else { exit(1) }
print(signature.base64EncodedString())
')" || fatal "signing failed for $json_path"

  printf '{"key_id":"%s","alg":"ed25519","signature":"%s"}\n' \
    "$KEY_ID" "$signature_b64" > "$output_path"
}

verify_one() {
  local json_path="$1"
  local sidecar_path="$2"
  PUBLIC_B64="$public_b64" INPUT_PATH="$json_path" SIDECAR_PATH="$sidecar_path" swift -e '
import CryptoKit
import Foundation
struct Sidecar: Decodable { let key_id: String; let alg: String; let signature: String }
let env = ProcessInfo.processInfo.environment
guard let publicRaw = env["PUBLIC_B64"].flatMap({ Data(base64Encoded: $0) }),
      let input = env["INPUT_PATH"].flatMap({ try? Data(contentsOf: URL(fileURLWithPath: $0)) }),
      let sidecarData = env["SIDECAR_PATH"].flatMap({ try? Data(contentsOf: URL(fileURLWithPath: $0)) }),
      let sidecar = try? JSONDecoder().decode(Sidecar.self, from: sidecarData),
      sidecar.alg == "ed25519",
      let signature = Data(base64Encoded: sidecar.signature),
      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: publicRaw),
      publicKey.isValidSignature(signature, for: input) else { exit(1) }
' || fatal "post-sign verification failed for $json_path"
}

candidate_json="$STATIC_DIR/autotune-candidates.json"
demand_json="$STATIC_DIR/demand-rank.json"
rate_card_json="$STATIC_DIR/rate-card.json"
cb_policy_json="$STATIC_DIR/continuous-batching-policy.json"
# SPEC-023 §3.7.2: the artifact feed is signed by the SAME static-feed key as the
# candidate catalog for the release, and catalog-release.py checks that equality
# before binding it in release.json. Present only once a release has been
# generated from autotune-artifacts-source.json.
artifacts_json="$STATIC_DIR/autotune-artifacts.json"
candidate_sig="$TMP_DIR/autotune-candidates.json.sig"
demand_sig="$TMP_DIR/demand-rank.json.sig"
rate_card_sig="$TMP_DIR/rate-card.json.sig"
cb_policy_sig="$TMP_DIR/continuous-batching-policy.json.sig"
artifacts_sig="$TMP_DIR/autotune-artifacts.json.sig"
# SPEC-023 §12.5: the native-MTP admission sidecar and the self-test challenge
# bank it pins are signed by the same release key (the sidecar names this key
# as signer and challenge-bank signer; catalog-release.py verifies both).
native_mtp_json="$STATIC_DIR/native-mtp-admission.json"
native_mtp_bank_json="$STATIC_DIR/native-mtp-selftest-bank.json"
native_mtp_sig="$TMP_DIR/native-mtp-admission.json.sig"
native_mtp_bank_sig="$TMP_DIR/native-mtp-selftest-bank.json.sig"

sign_one "$candidate_json" "$candidate_sig"
sign_one "$demand_json" "$demand_sig"
sign_one "$rate_card_json" "$rate_card_sig"
sign_one "$cb_policy_json" "$cb_policy_sig"
verify_one "$candidate_json" "$candidate_sig"
verify_one "$demand_json" "$demand_sig"
verify_one "$rate_card_json" "$rate_card_sig"
verify_one "$cb_policy_json" "$cb_policy_sig"
if [ -f "$artifacts_json" ]; then
  sign_one "$artifacts_json" "$artifacts_sig"
  verify_one "$artifacts_json" "$artifacts_sig"
fi
if [ -f "$native_mtp_json" ]; then
  [ -f "$native_mtp_bank_json" ] || fatal "native-mtp-admission.json is generated but the challenge bank is missing"
  sign_one "$native_mtp_json" "$native_mtp_sig"
  verify_one "$native_mtp_json" "$native_mtp_sig"
  sign_one "$native_mtp_bank_json" "$native_mtp_bank_sig"
  verify_one "$native_mtp_bank_json" "$native_mtp_bank_sig"
fi

# All signatures are verified before any generated sidecar is replaced.
install -m 0644 "$candidate_sig" "$STATIC_DIR/autotune-candidates.json.sig.new"
install -m 0644 "$demand_sig" "$STATIC_DIR/demand-rank.json.sig.new"
install -m 0644 "$rate_card_sig" "$STATIC_DIR/rate-card.json.sig.new"
install -m 0644 "$cb_policy_sig" "$STATIC_DIR/continuous-batching-policy.json.sig.new"
mv "$STATIC_DIR/autotune-candidates.json.sig.new" "$STATIC_DIR/autotune-candidates.json.sig"
mv "$STATIC_DIR/demand-rank.json.sig.new" "$STATIC_DIR/demand-rank.json.sig"
mv "$STATIC_DIR/rate-card.json.sig.new" "$STATIC_DIR/rate-card.json.sig"
mv "$STATIC_DIR/continuous-batching-policy.json.sig.new" "$STATIC_DIR/continuous-batching-policy.json.sig"
if [ -f "$artifacts_json" ]; then
  install -m 0644 "$artifacts_sig" "$STATIC_DIR/autotune-artifacts.json.sig.new"
  mv "$STATIC_DIR/autotune-artifacts.json.sig.new" "$STATIC_DIR/autotune-artifacts.json.sig"
fi
if [ -f "$native_mtp_json" ]; then
  install -m 0644 "$native_mtp_sig" "$STATIC_DIR/native-mtp-admission.json.sig.new"
  install -m 0644 "$native_mtp_bank_sig" "$STATIC_DIR/native-mtp-selftest-bank.json.sig.new"
  mv "$STATIC_DIR/native-mtp-admission.json.sig.new" "$STATIC_DIR/native-mtp-admission.json.sig"
  mv "$STATIC_DIR/native-mtp-selftest-bank.json.sig.new" "$STATIC_DIR/native-mtp-selftest-bank.json.sig"
fi

# Regenerating the SAME release_id is idempotent: the state machine excludes this
# release's own ledger row from the rebinding history, so the post-sign rebind
# neither demands a previous release nor rejects its own bindings.
python3 "$REPO_ROOT/scripts/catalog-release.py" "${GENERATE_ARGS[@]}"

# SPEC-023 §3.8: one signature over the final release.json, which binds every
# feed digest above. Signed after the rebind so it covers the exact bytes
# published; the per-feed sidecars stay until pre-manifest CLIs are gone.
manifest_json="$CATALOG_DIR/release.json"
manifest_sig="$TMP_DIR/release.json.sig"
sign_one "$manifest_json" "$manifest_sig"
verify_one "$manifest_json" "$manifest_sig"
install -m 0644 "$manifest_sig" "$CATALOG_DIR/release.json.sig.new"
mv "$CATALOG_DIR/release.json.sig.new" "$CATALOG_DIR/release.json.sig"
python3 "$REPO_ROOT/scripts/catalog-release.py" verify
printf '[resign-autotune-static] Signed and verified release with key_id=%s\n' "$KEY_ID"
