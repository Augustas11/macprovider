#!/usr/bin/env python3
"""Validate structured SPEC authority and conformance manifests.

This checker deliberately treats Markdown as human-readable documentation only.
It validates exact files, IDs, structured references, mappings, lifecycle
states, and evidence records from JSON manifests. It does not infer normative
meaning from rendered prose.
"""

from __future__ import annotations

import argparse
import ast
import base64
import functools
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from datetime import date, datetime, timezone
from pathlib import Path
from pathlib import PurePosixPath
from typing import Any
from urllib.parse import urlsplit


AUTHORITY_SCHEMA_PATH = "../schemas/spec-authority-v1.schema.json"
CONFORMANCE_SCHEMA_PATH = "../schemas/spec-conformance-v1.schema.json"
JOURNEY_RESULT_SCHEMA_ID = "https://github.com/Augustas11/macprovider/schemas/journey-result-v1.schema.json"
JOURNEY_RESULT_ENVELOPE_SCHEMA = "macprovider.journey-result-envelope.v1"
POOL_PROMOTION_TRANSITION_ENVELOPE_SCHEMA = "macprovider.pool-promotion-transition-envelope.v1"
JOURNEY_RESULT_PAYLOAD_SCHEMA = "macprovider.journey-result.v1"
JOURNEY_RESULT_SIGNING_ALGORITHM = "ecdsa-p256-sha256"
JOURNEY_RESULT_SIGNING_KEY_ID = "macprovider-acceptance-p256-v1"
JOURNEY_RESULT_SIGNING_DOMAIN = b"macprovider.journey-result.v1\n"
JOURNEY_RESULT_PUBLIC_KEY_PATH = "security/acceptance-candidate-signing-public.pem"
JOURNEY_RESULT_PUBLIC_KEY_SHA256 = "849e9c9bc53db1fb8e28d3b46ab431089b12cb50b398c5317ced682d39bdbd38"
SPEC016_PAYOUT_JOURNEY_ID = "JOURNEY-SPEC-016-PAYOUT-ADDRESS-REGISTRATION"
SPEC016_PAYOUT_SPEC_ID = "SPEC-016"
SPEC016_PAYOUT_REQUIREMENT_ID = "SPEC-016-R002"
SPEC016_PAYOUT_EXECUTION_MODE = "candidate-derived-handler-only-conformance-harness"
SPEC016_PAYOUT_STEP_IDS = {f"step-{index:02d}" for index in range(1, 12)}
PROVIDER_PREBETA_JOURNEY_ID = "JOURNEY-PROVIDER-PREBETA-ADMISSION"
PROVIDER_PREBETA_EXECUTION_MODE = "physical-provider-prebeta-admission"
PROVIDER_PREBETA_ARTIFACT_ID = "redacted-provider-prebeta-admission"
PROVIDER_PREBETA_EVIDENCE_SCHEMA = "macprovider.provider-prebeta-admission-evidence.v1"
PROVIDER_PREBETA_STEP_ID_ORDER = (
    "step-01-private-prebeta-authorization",
    "step-02-install-launch-identity",
    "step-03-provider-registration-admission",
    "step-04-catalog-autotune-readiness",
    "step-05-hardware-evidence-verifier",
    "step-06-provider-runtime-routing",
    "step-07-buyer-serving-smoke",
    "step-08-redaction-and-correlation",
)
PROVIDER_PREBETA_STEP_IDS = set(PROVIDER_PREBETA_STEP_ID_ORDER)
PROVIDER_PREBETA_STRICT_SPEC032_REQUIREMENT_IDS = {
    "SPEC-032-R001",
    "SPEC-032-R002",
    "SPEC-032-R003",
}
PROVIDER_PREBETA_STRICT_SPEC032_STEP_ID_ORDER = (
    "r001-over-ceiling",
    "r001-uncatalogued",
    "r001-clears",
    "r002-expired",
    "r002-tuple-mismatch",
    "r002-missing-tuple",
    "r003-sandbox-and-failclosed-reload",
    "r003-recovery-sweep",
)
PROVIDER_PREBETA_STRICT_SPEC032_STEP_REQUIREMENTS = {
    "r001-over-ceiling": "SPEC-032-R001",
    "r001-uncatalogued": "SPEC-032-R001",
    "r001-clears": "SPEC-032-R001",
    "r002-expired": "SPEC-032-R002",
    "r002-tuple-mismatch": "SPEC-032-R002",
    "r002-missing-tuple": "SPEC-032-R002",
    "r003-sandbox-and-failclosed-reload": "SPEC-032-R003",
    "r003-recovery-sweep": "SPEC-032-R003",
}
PROVIDER_PREBETA_STRICT_SPEC032_STEP_REASONS = {
    "r001-over-ceiling": "autotune_model_cap_exceeded",
    "r001-uncatalogued": "autotune_model_uncatalogued",
    "r002-expired": "autotune_evidence_stale_or_mismatched",
    "r002-tuple-mismatch": "autotune_evidence_stale_or_mismatched",
    "r002-missing-tuple": "autotune_evidence_stale_or_mismatched",
    "r003-sandbox-and-failclosed-reload": "autotune_evidence_required",
    "r003-recovery-sweep": "autotune_evidence_required",
}
PROVIDER_PREBETA_STRICT_SPEC032_SNAP_FIELDS = {
    "routing_eligible",
    "serving_capable",
}
PROVIDER_PREBETA_STRICT_SPEC032_FORBIDDEN_REASON_FRAGMENTS = {
    "bench_gate",
    "min_sustained_tps",
    "max_4k_ttft_ms",
}
BUYER_PAID_PATH_JOURNEY_ID = "JOURNEY-BUYER-PAID-PATH"
BUYER_PAID_PATH_EXECUTION_MODE = "isolated-candidate-paid-path"
BUYER_PAID_PATH_STEP_ID_ORDER = (
    "step-01-capture-config",
    "step-02-nonstream-chat",
    "step-03-quota-settlement",
    "step-04-ledger-credit",
    "step-05-receipt-ingest",
    "step-06-streaming-chat",
    "step-07-failure-refund",
    "step-08-disclosure",
    "step-09-receipt-retrieval",
    "step-10-redaction",
    "step-11-restore-config",
)
BUYER_PAID_PATH_STEP_IDS = set(BUYER_PAID_PATH_STEP_ID_ORDER)
BUYER_PAID_PATH_PROMOTABLE_REQUIREMENT_IDS = {
    "SPEC-005-R001",
    "SPEC-005-R002",
    "SPEC-006-R001",
    "SPEC-006-R002",
    "SPEC-006-R003",
    "SPEC-015-R001",
    "SPEC-022-R001",
    "SPEC-022-R002",
    "SPEC-022-R003",
    "SPEC-022-R004",
    "SPEC-022-R005",
    "SPEC-022-R010",
}
BUYER_PAID_PATH_CONDITIONAL_REQUIREMENT_IDS = {"SPEC-022-R006"}
BUYER_CRASH_RECOVERY_JOURNEY_ID = "JOURNEY-BUYER-CRASH-RECOVERY"
BUYER_CRASH_RECOVERY_EXECUTION_MODE = "isolated-candidate-crash-recovery"
BUYER_CRASH_RECOVERY_STEP_ID_ORDER = (
    "step-01-capture-config",
    "step-02-stop-coordinator",
    "step-03-plant-identity-fallback",
    "step-04-plant-orphan-credit",
    "step-05-startup-scan-recover",
    "step-06-orphan-quarantine",
    "step-07-idempotent-rescan",
    "step-08-no-payout",
)
BUYER_CRASH_RECOVERY_STEP_IDS = set(BUYER_CRASH_RECOVERY_STEP_ID_ORDER)
BUYER_CRASH_RECOVERY_PROMOTABLE_REQUIREMENT_IDS = {"SPEC-005-R003"}
BUYER_ENFORCE_JOURNEY_ID = "JOURNEY-BUYER-ENFORCE"
BUYER_ENFORCE_EXECUTION_MODE = "isolated-candidate-enforce"
BUYER_ENFORCE_STEP_ID_ORDER = (
    "step-01-capture-config",
    "step-02-verified-debit",
    "step-03-payout-exclusion",
    "step-04-missing-receipt-quarantine",
    "step-05-policy-pinning",
    "step-06-audit",
    "step-07-restore-config",
)
BUYER_ENFORCE_STEP_IDS = set(BUYER_ENFORCE_STEP_ID_ORDER)
BUYER_ENFORCE_PROMOTABLE_REQUIREMENT_IDS = {
    "SPEC-022-R007",
    "SPEC-022-R008",
    "SPEC-022-R009",
    "SPEC-022-R011",
}
TRUSTED_POOL_LAYER2_JOURNEY_ID = "JOURNEY-TRUSTED-POOL-LAYER2-MVP"
# SPEC-049-R023 keeps every SPEC-049 requirement non-conformant until a staged
# canary and three-lane audits are recorded as well, so a signed privacy-class
# beta result is evidence-only. Its closed contract lives in
# scripts/privacy_class_beta_journey_evidence.py.
PRIVACY_CLASS_BETA_JOURNEY_ID = "JOURNEY-PRIVACY-CLASS-BETA"
# SPEC-048 native-MTP journeys; contract in scripts/native_mtp_journey_evidence.py.
NATIVE_MTP_JOURNEY_IDS = ("JOURNEY-NATIVE-MTP-SERVING", "JOURNEY-NATIVE-MTP-RELEASE")
PRIVACY_CLASS_BETA_V2_JOURNEY_ID = "JOURNEY-PRIVACY-CLASS-BETA-V2"
PRIVACY_CLASS_BETA_EVIDENCE_ONLY_JOURNEY_IDS = frozenset({
    PRIVACY_CLASS_BETA_JOURNEY_ID,
    PRIVACY_CLASS_BETA_V2_JOURNEY_ID,
})
TRUSTED_POOL_LAYER2_EXECUTION_MODE = "isolated-candidate-trusted-pool-layer2-mvp"
TRUSTED_POOL_LAYER2_ARTIFACT_ID = "redacted-trusted-pool-layer2"
TRUSTED_POOL_LAYER2_STEP_ID_ORDER = (
    "step-01-capture-pool-context",
    "step-02-successful-pooled-request",
    "step-03-fail-closed-unsatisfied-pool",
    "step-04-settlement-and-logs",
    "step-05-redaction",
)
TRUSTED_POOL_LAYER2_STEP_IDS = set(TRUSTED_POOL_LAYER2_STEP_ID_ORDER)
TRUSTED_POOL_LAYER2_EVIDENCE_REQUIREMENT_IDS = {
    "SPEC-042-R002",
    "SPEC-042-R005",
    "SPEC-042-R006",
    "SPEC-042-R010",
}
TRUSTED_POOL_LAYER2_FORBIDDEN_OVERCLAIM_RE = re.compile(
    r"(?i)\b("
    r"privacy\s+pool(s)?|"
    r"unlinkab(le|ility)|"
    r"coordinator[- ]?blind(ness)?|"
    r"provider[- ]?operator[- ]?blind(ness)?|"
    r"operator[- ]?blind(ness)?"
    r")\b"
)
TRUSTED_POOL_CREATOR_MVP_JOURNEY_ID = "JOURNEY-TRUSTED-POOL-CREATOR-MVP"
TRUSTED_POOL_CREATOR_MVP_EXECUTION_MODE = "isolated-candidate-trusted-pool-creator-mvp"
TRUSTED_POOL_CREATOR_MVP_ARTIFACT_ID = "redacted-trusted-pool-creator-mvp"
TRUSTED_POOL_CREATOR_MVP_STEP_ID_ORDER = (
    "step-01-creator-approval",
    "step-01b-admin-surface-properties",
    "step-02-root-issuer-registration",
    "step-03-manifest-create-accepted",
    "step-04-negative-manifest-cases",
    "step-05-provider-membership",
    "step-06-buyer-authorization",
    "step-07-promise-surfaces",
    "step-08-activation-gate",
    "step-09-successful-pooled-request",
    "step-10-settlement-and-logs",
    "step-11-fail-closed-routing",
    "step-12-restart-reconstruction",
    "step-13-emergency-pause-and-rollback",
    "step-14-redaction-and-artifacts",
)
TRUSTED_POOL_CREATOR_MVP_STEP_IDS = set(TRUSTED_POOL_CREATOR_MVP_STEP_ID_ORDER)
TRUSTED_POOL_CREATOR_MVP_EVIDENCE_REQUIREMENT_IDS = {
    f"SPEC-043-R{index:03d}" for index in range(1, 13)
}
TRUSTED_POOL_EXTERNAL_RUNTIME_JOURNEY_ID = "JOURNEY-TRUSTED-POOL-EXTERNAL-RUNTIME"
TRUSTED_POOL_EXTERNAL_RUNTIME_EXECUTION_MODE = "production-operator-internal-pool"
TRUSTED_POOL_EXTERNAL_RUNTIME_ARTIFACT_ID = "redacted-trusted-pool-external-runtime"
# Step ids are the normative list in journeys/JOURNEY-TRUSTED-POOL-EXTERNAL-RUNTIME.md.
TRUSTED_POOL_EXTERNAL_RUNTIME_STEP_ID_ORDER = (
    "step-01-preconditions",
    "step-02-pool-policy",
    "step-03-nonstream-request",
    "step-04-stream-request",
    "step-05-route-snapshots",
    "step-06-receipts-and-attempts",
    "step-07-ledger-and-finality",
    "step-08-gateway-debit",
    "step-09-negative-controls",
    "step-10-gateway-holds",
    "step-11-redaction",
)
TRUSTED_POOL_EXTERNAL_RUNTIME_STEP_IDS = set(TRUSTED_POOL_EXTERNAL_RUNTIME_STEP_ID_ORDER)
TRUSTED_POOL_EXTERNAL_RUNTIME_PROMOTABLE_REQUIREMENT_IDS = {
    "SPEC-022-R012",
    "SPEC-042-R013",
    "SPEC-042-R014",
}
TRUSTED_POOL_EXTERNAL_RUNTIME_FIXED_OBSERVATIONS = {
    "settlement_mode": "enforce",
    "enforce_activated": True,
    "enforce_scope": "pool",
    "production_coordinator": True,
    "launch_environment": "candidate",
    "payout_ready_mutated": False,
    "raw_prompt_output_redacted": True,
    "bearer_tokens_redacted": True,
}
TRUSTED_POOL_EXTERNAL_RUNTIME_OBSERVATION_KEYS = set(TRUSTED_POOL_EXTERNAL_RUNTIME_FIXED_OBSERVATIONS) | {
    "buyer_visible_usage_equals_debit",
}
TRUSTED_POOL_EXTERNAL_RUNTIME_CANDIDATE_IDENTITY_KEYS = {
    "coordinator_version",
    "accepted_id",
    "member_cli_sha256",
    "llama_server_build",
    "gguf_sha256",
    "gguf_artifact_id",
    "model_id",
    "pool_id",
    "buyer_account_fingerprint",
    "manifest_version",
    "manifest_core_digest",
    "runtime_source",
    "fingerprint_salt",
}
TRUSTED_POOL_MODEL_JOURNEY_ID = "JOURNEY-TRUSTED-POOL-MODEL"
TRUSTED_POOL_MODEL_EXECUTION_MODE = TRUSTED_POOL_EXTERNAL_RUNTIME_EXECUTION_MODE
TRUSTED_POOL_MODEL_ARTIFACT_ID = "redacted-trusted-pool-model"
# Step ids are the normative list in journeys/JOURNEY-TRUSTED-POOL-MODEL.md.
TRUSTED_POOL_MODEL_STEP_ID_ORDER = (
    "step-01-preconditions",
    "step-02-pricing-bounds-and-owner-authority",
    "step-03-pool-genesis-with-entries",
    "step-04-non-creator-members",
    "step-05-proposal-bundles",
    "step-06-offer-binding",
    "step-07-pool-models-disclosure",
    "step-08-native-entry-paid",
    "step-09-attested-member-paid",
    "step-10-refusals",
    "step-11-window-rotation-no-gap",
    "step-12-price-change-in-flight",
    "step-13-current-generation-revocation",
    "step-14-pause-resume-rollback",
    "step-15-restart-ordering",
    "step-16-redaction",
)
TRUSTED_POOL_MODEL_STEP_IDS = set(TRUSTED_POOL_MODEL_STEP_ID_ORDER)
# SPEC-047-R011 is not promotable here: its promotion also needs the
# coordinator-owned model_admission_probe_evidence.v1 record, which does not
# exist yet. The journey still records the unmatched-offer bind it observes.
TRUSTED_POOL_MODEL_PROMOTABLE_REQUIREMENT_IDS = {
    "SPEC-005-R015",
    "SPEC-006-R018",
    "SPEC-022-R013",
    "SPEC-042-R015",
    "SPEC-042-R016",
}
TRUSTED_POOL_MODEL_FIXED_OBSERVATIONS = {
    "settlement_mode": "enforce",
    "enforce_activated": True,
    "enforce_scope": "pool",
    "production_coordinator": True,
    "launch_environment": "candidate",
    "payout_ready_mutated": False,
    "raw_prompt_output_redacted": True,
    "bearer_tokens_redacted": True,
    "native_entry_served": True,
    "attested_member_served": True,
    "global_route_absent": True,
    "current_generation_revocation": True,
}
TRUSTED_POOL_MODEL_OBSERVATION_KEYS = set(TRUSTED_POOL_MODEL_FIXED_OBSERVATIONS) | {
    "buyer_visible_usage_equals_debit",
}
TRUSTED_POOL_MODEL_CANDIDATE_IDENTITY_KEYS = {
    "coordinator_version",
    "accepted_id",
    "native_member_cli_sha256",
    "gguf_member_cli_sha256",
    "llama_server_build",
    "pool_id",
    "native_pool_model_id",
    "native_artifact_hash",
    "gguf_pool_model_id",
    "gguf_artifact_hash",
    "manifest_version",
    "manifest_core_digest",
    "pricing_bounds_sha256",
    "fingerprint_salt",
}
# SPEC-042 §4: a journey that relies on R015/R016 promotes only after the
# R013 external-runtime prerequisite (fail-closed set and signed journey) is
# conformant.
TRUSTED_POOL_MODEL_PROMOTION_PREREQUISITES = {
    "SPEC-042-R015": ("SPEC-042-R013",),
    "SPEC-042-R016": ("SPEC-042-R013",),
}


def trusted_pool_model_prerequisite_error(conformance: Any, requirement_id: str) -> str | None:
    """The SPEC-042 §4 prerequisite gate for JOURNEY-TRUSTED-POOL-MODEL."""
    prerequisites = TRUSTED_POOL_MODEL_PROMOTION_PREREQUISITES.get(requirement_id, ())
    rows = {}
    if isinstance(conformance, dict) and isinstance(conformance.get("requirements"), list):
        rows = {row.get("requirement_id"): row for row in conformance["requirements"] if isinstance(row, dict)}
    missing = [item for item in prerequisites if rows.get(item, {}).get("state") != "conformant"]
    if missing:
        return (f"{requirement_id} cannot be promoted from {TRUSTED_POOL_MODEL_JOURNEY_ID} until "
                f"{', '.join(missing)} is conformant (SPEC-042 §4 prerequisite)")
    return None


TRUSTED_POOL_MODEL_SHA256_IDENTITY_KEYS = (
    "native_member_cli_sha256",
    "gguf_member_cli_sha256",
    "native_artifact_hash",
    "gguf_artifact_hash",
    "manifest_core_digest",
    "pricing_bounds_sha256",
    "fingerprint_salt",
)
LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID = "JOURNEY-LOCAL-CONSUMER-ENDPOINT"
LOCAL_CONSUMER_ENDPOINT_EVIDENCE_CONTROL_IMPLEMENTATION_MAPPINGS = frozenset(
    {
        "scripts/build-local-consumer-endpoint-journey-result.py:def build_payload",
        ".github/workflows/signed-journey.yml:"
        "printf 'evidence_sha=%s\\n' \"$GITHUB_SHA\" >> \"$GITHUB_OUTPUT\"",
        ".github/workflows/signed-journey.yml:"
        'python3 scripts/preflight-signed-journey-promotion.py --source-sha "$SOURCE_SHA" '
        '--evidence-sha "$EVIDENCE_SHA" --requirement-ids "$REQUIREMENT_IDS" '
        "--journey-id JOURNEY-LOCAL-CONSUMER-ENDPOINT",
    }
)
LOCAL_CONSUMER_ENDPOINT_EXECUTION_MODE = "staging-or-production-local-consumer-endpoint"
LOCAL_CONSUMER_ENDPOINT_ARTIFACT_ID = "redacted-local-consumer-endpoint"
LOCAL_CONSUMER_ENDPOINT_ALLOWED_GATEWAY_ORIGINS = {
    "production": {"https://api.malibu.tech"},
    "staging": {"https://api-staging.malibu.tech", "https://staging-api.malibu.tech"},
}
LOCAL_CONSUMER_ENDPOINT_ALLOWED_GATEWAY_ORIGIN_SHA256 = {
    gateway_kind: {hashlib.sha256(origin.encode("utf-8")).hexdigest() for origin in origins}
    for gateway_kind, origins in LOCAL_CONSUMER_ENDPOINT_ALLOWED_GATEWAY_ORIGINS.items()
}
LOCAL_CONSUMER_ENDPOINT_EVIDENCE_SCHEMA = "macprovider.local-consumer-endpoint-evidence.v1"
LOCAL_CONSUMER_ENDPOINT_EVIDENCE_SCHEMA_V2 = "macprovider.local-consumer-endpoint-evidence.v2"
LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_SCHEMA = "macprovider.trusted-metadata-transport-matrix.v1"
LOCAL_CONSUMER_ENDPOINT_SUPPORT_ARTIFACT_IDS = (
    "cli_binary",
    "ledger_capture",
    "log_capture",
    "rate_card_capture",
    "status_capture",
)
LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_ARTIFACT_ID = "trusted_metadata_transport_matrix"
LOCAL_CONSUMER_ENDPOINT_BASE_SUPPORT_ARTIFACT_IDS = set(LOCAL_CONSUMER_ENDPOINT_SUPPORT_ARTIFACT_IDS)
LOCAL_CONSUMER_ENDPOINT_SUPPORT_ARTIFACT_IDS = LOCAL_CONSUMER_ENDPOINT_SUPPORT_ARTIFACT_IDS + (
    LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_ARTIFACT_ID,
)
LOCAL_CONSUMER_ENDPOINT_SUPPORT_ARTIFACT_ROLES = {
    "cli_binary": "cli-binary",
    "ledger_capture": "redacted-ledger-capture",
    "log_capture": "redacted-log-capture",
    "rate_card_capture": "redacted-rate-card-capture",
    "status_capture": "redacted-status-capture",
    LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_ARTIFACT_ID: "trusted-metadata-transport-matrix",
}
LOCAL_CONSUMER_ENDPOINT_SEMANTIC_SUPPORT_ARTIFACT_IDS = {
    "ledger_capture",
    "log_capture",
    "rate_card_capture",
    "status_capture",
}
LOCAL_CONSUMER_ENDPOINT_SUPPORT_REPORT_SCHEMAS = {
    "ledger_capture": "macprovider.local-consumer-ledger-redacted.v1",
    "log_capture": "macprovider.local-consumer-log-redacted.v1",
    "rate_card_capture": "macprovider.local-consumer-rate-card-redacted.v1",
    "status_capture": "macprovider.local-consumer-status-redacted.v1",
}
LOCAL_CONSUMER_ENDPOINT_SUPPORT_DECIMAL_RE = re.compile(r"^(?:0|[1-9][0-9]*)$")
LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_REQUIREMENT_IDS = {
    "SPEC-045-R003",
    "SPEC-045-R004",
    "SPEC-045-R008",
}
LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_SCENARIO_IDS = (
    "valid_pinned_peer_with_sni",
    "streaming_valid_pinned_peer_with_sni",
    "connected_peer_in_validated_set",
    "streaming_connected_peer_in_validated_set",
    "untrusted_root_rejected",
    "streaming_untrusted_root_rejected",
    "expired_certificate_rejected",
    "streaming_expired_certificate_rejected",
    "invalid_chain_rejected",
    "streaming_invalid_chain_rejected",
    "hostname_mismatch_rejected",
    "streaming_hostname_mismatch_rejected",
    "dns_reresolved_per_connection",
    "environment_proxy_ignored",
    "streaming_environment_proxy_ignored",
    "redirect_not_followed",
    "streaming_redirect_not_followed",
    "zero_credential_bytes",
    "slow_drip_absolute_timeout",
)
LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_SOURCE_FILES = (
    "phase3-binary/Sources/macprovider-cli/ConsumeCommand.swift",
    "phase3-binary/Sources/macprovider-cli/ConsumeTrustedPricing.swift",
    "phase3-binary/Tests/macprovider-cliTests/ConsumeTrustedMetadataTransportMatrixTests.swift",
)
LOCAL_CONSUMER_ENDPOINT_SAFE_METADATA_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:@/+~-]{0,127}$")
LOCAL_CONSUMER_ENDPOINT_SAFE_LOCAL_METADATA_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$")
LOCAL_CONSUMER_ENDPOINT_OPERATOR_ROLES = {"release-operator"}
LOCAL_CONSUMER_ENDPOINT_HARDWARE_PROFILES = {"ci-staging-runner", "local-macos-redacted"}
LOCAL_CONSUMER_ENDPOINT_CANDIDATE_IDENTITY_VERSION_RE = re.compile(r"^v?[0-9]+[.][0-9]+[.][0-9]+(?:-(?:test|dev[0-9]*|alpha[0-9]*|beta[0-9]*|rc[0-9]*))?$")
LOCAL_CONSUMER_ENDPOINT_CANDIDATE_IDENTITY_MODEL_ID_RE = re.compile(
    r"^(?:"
    r"model-test|"
    r"mlx-community/(?:Llama-3[.]2-3B-Instruct-4bit|Qwen3-8B-4bit)|"
    r"gpt-[0-9]+(?:[-.](?:mini|nano|turbo|preview|latest|instruct|realtime|audio|search|chat|transcribe|tts|[0-9]{4}(?:-[0-9]{2}(?:-[0-9]{2})?)?)){0,6}|"
    r"o[1-9](?:[-.](?:mini|pro|preview|latest|reasoning|[0-9]{4}(?:-[0-9]{2}(?:-[0-9]{2})?)?)){0,6}"
    r")$"
)
LOCAL_CONSUMER_ENDPOINT_CANDIDATE_IDENTITY_SDK_NAMES = {
    "openai-dotnet",
    "openai-go",
    "openai-java",
    "openai-js",
    "openai-node",
    "openai-python",
    "openai-ruby",
}
# The shapes credential *material* takes, independent of the field carrying it.
# This is the single source of truth for token-shaped detection on the signed
# journey surfaces: the local-consumer metadata scanner below composes it with its
# own credential-bearing field-name fragments, and
# `scripts/byom_journey_evidence.py` compiles the same fragments, so the BYOM
# redaction scanner can never drift narrower than this one.
CREDENTIAL_SHAPE_PATTERN_FRAGMENTS: tuple[str, ...] = (
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----",
    r"\bbearer\s+(?!redacted\b)[A-Za-z0-9._~+/=-]{20,}",
    r"\bghp_[A-Za-z0-9_]{20,}\b",
    r"\bgithub_pat_[A-Za-z0-9_]{20,}\b",
    r"\bsk-(?:proj-)?[A-Za-z0-9_-]{20,}\b",
    r"\bxox[baprs]-[A-Za-z0-9-]{20,}\b",
    r"\bAKIA[0-9A-Z]{16}\b",
    r"\bmp_[A-Za-z0-9_-]{16,}\b",
)
LOCAL_CONSUMER_ENDPOINT_FORBIDDEN_FIELD_NAME_FRAGMENTS: tuple[str, ...] = (
    r"\bauthorization\s*[:=]",
    r"\blocal[_-]?token\s*[:=]",
    r"\bapi[_-]?key\s*[:=]",
    r"\bx-api-key\s*[:=]",
    r"\bbuyer[_-]?credential\s*[:=]",
    r"\bupstream[_-]?credential\s*[:=]",
    r"\braw[_ -]?prompt\s*[:=]",
    r"\braw[_ -]?completion\s*[:=]",
)
LOCAL_CONSUMER_ENDPOINT_FORBIDDEN_METADATA_RE = re.compile(
    "(?i)("
    + "|".join(LOCAL_CONSUMER_ENDPOINT_FORBIDDEN_FIELD_NAME_FRAGMENTS + CREDENTIAL_SHAPE_PATTERN_FRAGMENTS)
    + ")"
)
LOCAL_CONSUMER_ENDPOINT_STEP_ID_ORDER = (
    "step-01-capture-local-endpoint",
    "step-02-openai-sdk-local-client",
    "step-03-permitted-chat-completion",
    "step-04-over-budget-denial",
    "step-05-restart-held-reservation",
    "step-06-recovery-release-held-reservation",
    "step-07-redaction-status-logs",
    "step-08-restore-local-state",
)
LOCAL_CONSUMER_ENDPOINT_STEP_IDS = set(LOCAL_CONSUMER_ENDPOINT_STEP_ID_ORDER)
LOCAL_CONSUMER_ENDPOINT_EVIDENCE_REQUIREMENT_IDS = {
    "SPEC-045-R001",
    "SPEC-045-R002",
    "SPEC-045-R003",
    "SPEC-045-R004",
    "SPEC-045-R005",
    "SPEC-045-R006",
    "SPEC-045-R007",
    "SPEC-045-R008",
}
PROVIDER_BYOM_DISCOVERY_JOURNEY_ID = "JOURNEY-PROVIDER-BYOM-DISCOVERY"
PROVIDER_BYOM_DISCOVERY_EXECUTION_MODE = "local-provider-discovery"
PROVIDER_BYOM_DISCOVERY_ARTIFACT_ID = "redacted-provider-byom-discovery"
PROVIDER_BYOM_DISCOVERY_EVIDENCE_SCHEMA = "macprovider.provider-byom-discovery-evidence.v1"
PROVIDER_BYOM_DISCOVERY_EVIDENCE_PREFIX = "journeys/evidence/provider-byom-discovery-"
# Step ids are the normative list in journeys/JOURNEY-PROVIDER-BYOM-DISCOVERY.md
# ("Required Steps"); they are not invented here.
PROVIDER_BYOM_DISCOVERY_STEP_ID_ORDER = (
    "step-01-discover-mlx-cache",
    "step-02-discover-loopback-runtime",
    "step-03-discover-opaque-endpoint",
    "step-04-reject-non-loopback",
    "step-05-handle-adapter-failure",
    "step-06-evaluate-candidate",
    "step-07-no-production-mutation",
    "step-08-redaction-review",
    "step-09-state-boundary",
    "step-10-local-state-ladder",
)
PROVIDER_BYOM_DISCOVERY_STEP_IDS = set(PROVIDER_BYOM_DISCOVERY_STEP_ID_ORDER)
PROVIDER_BYOM_DISCOVERY_PROMOTABLE_REQUIREMENT_IDS = {
    f"SPEC-046-R{index:03d}" for index in range(1, 9)
}
# SPEC-046-R008 is the release-evidence requirement the whole journey proves, so
# it is admissible on every step; the other ids are the requirement subjects each
# step actually exercises (SPEC-046 §3 requirement headings).
PROVIDER_BYOM_DISCOVERY_STEP_REQUIREMENT_IDS = {
    "step-01-discover-mlx-cache": {"SPEC-046-R001", "SPEC-046-R002", "SPEC-046-R003"},
    "step-02-discover-loopback-runtime": {"SPEC-046-R001", "SPEC-046-R002", "SPEC-046-R003"},
    "step-03-discover-opaque-endpoint": {"SPEC-046-R002", "SPEC-046-R003", "SPEC-046-R004"},
    "step-04-reject-non-loopback": {"SPEC-046-R002", "SPEC-046-R007"},
    "step-05-handle-adapter-failure": {"SPEC-046-R002", "SPEC-046-R004"},
    "step-06-evaluate-candidate": {"SPEC-046-R001", "SPEC-046-R005"},
    "step-07-no-production-mutation": {"SPEC-046-R006"},
    "step-08-redaction-review": {"SPEC-046-R007"},
    "step-09-state-boundary": {"SPEC-046-R003"},
    "step-10-local-state-ladder": {"SPEC-046-R003"},
}
PROVIDER_BYOM_DISCOVERY_TRUE_OBSERVATIONS = {
    "adapter_failure_warned",
    "candidate_evaluated",
    "loopback_runtime_discovered",
    "local_state_ladder_verified",
    "mlx_cache_discovered",
    "non_loopback_rejected",
    "opaque_endpoint_candidate_discovered",
    "redacted_artifacts_reviewed",
    "state_boundary_preserved",
}
PROVIDER_BYOM_DISCOVERY_FALSE_OBSERVATIONS = {
    "buyer_traffic_sent",
    "provider_credit_created",
    "raw_completion_logged",
    "raw_prompt_logged",
    "runtime_installed",
    "weights_downloaded",
}
NETWORK_MODEL_ADMISSION_JOURNEY_ID = "JOURNEY-NETWORK-MODEL-ADMISSION"
NETWORK_MODEL_ADMISSION_EXECUTION_MODE = "provider-byom-network-admission"
NETWORK_MODEL_ADMISSION_ARTIFACT_ID = "redacted-network-model-admission"
NETWORK_MODEL_ADMISSION_EVIDENCE_SCHEMA = "macprovider.network-model-admission-evidence.v1"
NETWORK_MODEL_ADMISSION_EVIDENCE_PREFIX = "journeys/evidence/network-model-admission-"
# Step ids are the normative list in journeys/JOURNEY-NETWORK-MODEL-ADMISSION.md
# ("Required Steps"); they are not invented here.
NETWORK_MODEL_ADMISSION_STEP_ID_ORDER = (
    "step-01-offer-dry-run",
    "step-02-submit-signed-offer",
    "step-03-reject-opaque-endpoint",
    "step-04-sandbox-probe-only",
    "step-05-network-visible-unpriced",
    "step-06-catalog-matched-not-settlement",
    "step-07-revocation-on-drift",
    "step-08-withdrawal",
    "step-09-settlement-capable-case",
    "step-10-admission-status-presentation",
    "step-11-transition-validity",
    "step-12-redaction-review",
)
NETWORK_MODEL_ADMISSION_STEP_IDS = set(NETWORK_MODEL_ADMISSION_STEP_ID_ORDER)
NETWORK_MODEL_ADMISSION_PROMOTABLE_REQUIREMENT_IDS = {
    f"SPEC-047-R{index:03d}" for index in range(1, 9)
}
# SPEC-047-R008 is the release-evidence requirement the whole journey proves, so
# it is admissible on every step; the other ids are the requirement subjects each
# step actually exercises (SPEC-047 §3 requirement headings).
NETWORK_MODEL_ADMISSION_STEP_REQUIREMENT_IDS = {
    "step-01-offer-dry-run": {"SPEC-047-R002"},
    "step-02-submit-signed-offer": {"SPEC-047-R002", "SPEC-047-R007"},
    "step-03-reject-opaque-endpoint": {"SPEC-047-R003", "SPEC-047-R007"},
    "step-04-sandbox-probe-only": {"SPEC-047-R001", "SPEC-047-R003", "SPEC-047-R005", "SPEC-047-R007"},
    "step-05-network-visible-unpriced": {"SPEC-047-R004", "SPEC-047-R005"},
    "step-06-catalog-matched-not-settlement": {"SPEC-047-R003", "SPEC-047-R004"},
    "step-07-revocation-on-drift": {"SPEC-047-R006"},
    "step-08-withdrawal": {"SPEC-047-R006"},
    "step-09-settlement-capable-case": {"SPEC-047-R003", "SPEC-047-R005"},
    "step-10-admission-status-presentation": {"SPEC-047-R002", "SPEC-047-R004"},
    "step-11-transition-validity": {"SPEC-047-R001", "SPEC-047-R006"},
    "step-12-redaction-review": {"SPEC-047-R007"},
}
NETWORK_MODEL_ADMISSION_TRUE_OBSERVATIONS = {
    "catalog_matched_not_settlement_verified",
    "default_buyer_invisibility_verified",
    "dry_run_did_not_submit",
    "network_visible_unpriced_disclosed",
    "earning_path_disclosure_verified",
    "provider_signature_verified",
    "rejected_opaque_endpoint_verified",
    "revocation_on_drift_verified",
    "sandbox_probe_only_blocked_from_paid_routing",
    "synthetic_probe_used_provider_channel",
    "settlement_capable_case_verified",
    "transition_matrix_enforced",
    "withdrawn_reoffer_required_fresh_evidence",
    "revoked_reoffer_required_fresh_evidence",
    "withdrawal_verified",
}
NETWORK_MODEL_ADMISSION_FALSE_OBSERVATIONS = {
    "non_settlement_state_created_provider_credit",
    "provider_price_treated_as_catalog_rate",
    "raw_completion_logged",
    "raw_prompt_logged",
    "secret_field_persisted",
}
# SPEC-047-R003 forbids any settlement, ledger, payout, or request-log row for a
# non-settlement BYOM lifecycle. These are the coordinator tables read directly
# for the #1248 money-path assertion; every count must be exactly zero.
NETWORK_MODEL_ADMISSION_MONEY_PATH_TABLES = (
    "ledger_operator_credits",
    "ledger_payout_ready",
    "ledger_quarantine_resolutions",
    "ledger_request_credits",
    "payout_attempts",
    "request_log",
    "settlement_attempt_outputs",
    "settlement_receipt_verdicts",
    "settlement_route_snapshots",
    "spec022_payable_request_credits",
)
# Both BYOM journeys may be executed against the hermetic loopback harness or a
# physical provider Mac; the run class is recorded in environment.class.
BYOM_JOURNEY_ENVIRONMENT_CLASSES = ("hermetic-loopback", "physical-provider")
SIGNED_JOURNEY_RESULT_REQUIRED_KEYS = {
    "schema_version",
    "journey_id",
    "requirement_ids",
    "repository",
    "captured_at",
    "expires_at",
    "operator",
    "environment",
    "artifacts",
    "result",
    "steps",
    "redaction",
}
SIGNED_JOURNEY_RESULT_ALLOWED_KEYS = SIGNED_JOURNEY_RESULT_REQUIRED_KEYS | {
    "spec_id",
    "run_id",
    "execution_mode",
    "harness",
    "config_before",
    "config_after",
    "restoration",
    "observations",
    "eip712",
    "candidate",
    "candidate_identity",
    "evidence_repository",
    "pool_rejection_timing",
    "signer",
}

TRUSTED_OPENSSL_CANDIDATES = (
    "/usr/bin/openssl",
    "/opt/homebrew/opt/openssl@3/bin/openssl",
    "/opt/homebrew/bin/openssl",
    "/usr/local/bin/openssl",
)


def _trusted_openssl_paths() -> set[Path]:
    trusted: set[Path] = set()
    for candidate in TRUSTED_OPENSSL_CANDIDATES:
        try:
            resolved = Path(candidate).resolve(strict=True)
        except OSError:
            continue
        if resolved.is_file() and os.access(resolved, os.X_OK):
            trusted.add(resolved)
    return trusted
SPEC_ID_RE = re.compile(r"^SPEC-\d{3}$")
SPEC_PATH_RE = re.compile(r"^specs/SPEC-\d{3}-[a-z0-9-]+\.md$")
REQUIREMENT_ID_RE = re.compile(r"^(SPEC-\d{3})-R\d{3}$")
DOMAIN_RE = re.compile(r"^[a-z0-9]+(?:-[a-z0-9]+)*$")
OWNER_RE = re.compile(r"^@[A-Za-z0-9-]+$")
ISSUE_RE = re.compile(r"^https://github\.com/(?:Augustas11/macprovider|MalibuAI/malibu-apple)/issues/\d+$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")
ARTIFACT_RE = re.compile(r"^(?:commit:[0-9a-f]{40}|sha256:[0-9a-f]{64})$")
SHA256_RE = re.compile(r"^sha256:([0-9a-f]{64})$")
SHA256_HEX_RE = re.compile(r"^[0-9a-f]{64}$")
JOURNEY_RE = re.compile(r"^JOURNEY-[A-Z0-9]+(?:-[A-Z0-9]+)*$")
DATETIME_Z_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$")
TITLE_RE = re.compile(r"^#\s+(SPEC-\d{3})\s*[—–:-]\s*(.+)$")
VERSION_RE = re.compile(r"^Version\s*:\s*(\S+)", re.IGNORECASE)
STATUS_VERSION_RE = re.compile(r"^Status\b.*?\b(v?\d+\.\d+(?:\.\d+)?)", re.IGNORECASE)

LIFECYCLE_STATES = {
    "draft",
    "normative",
    "implemented-unverified",
    "physically-verified",
    "deprecated",
}
LIFECYCLE_RANK = {
    "draft": 0,
    "normative": 1,
    "implemented-unverified": 2,
    "physically-verified": 3,
}
IMPLEMENTATION_STATES = {
    "pending-reconciliation",
    "partial",
    "implemented",
    "not-applicable",
}
PRODUCTION_STATES = {
    "pending-verification",
    "not-deployed",
    "partially-deployed",
    "physically-verified",
    "not-applicable",
}
AUTHORITY_STATES = {"declared", "pending-reconciliation", "deprecated"}
CONFORMANCE_STATES = {
    "pending",
    "blocked",
    "conformant",
    "nonconformant",
    "not-applicable",
}
VERDICTS = {
    "CODE_BUG",
    "SPEC_BUG",
    "DECISION_REQUIRED",
    "DUPLICATE_AUTHORITY",
    "UNKNOWN",
}
REQUIREMENT_MIGRATION_STATES = {"pending", "complete"}


@dataclass
class ValidationResult:
    errors: list[str] = field(default_factory=list)

    def error(self, location: str, message: str) -> None:
        self.errors.append(f"{location}: {message}")


class DuplicateJSONKeyError(ValueError):
    pass


def _unique_json_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    value: dict[str, Any] = {}
    for key, item in pairs:
        if key in value:
            raise DuplicateJSONKeyError(key)
        value[key] = item
    return value


def _load_json(path: Path, result: ValidationResult) -> Any | None:
    try:
        return json.loads(
            path.read_text(encoding="utf-8"),
            object_pairs_hook=_unique_json_object,
        )
    except DuplicateJSONKeyError as exc:
        result.error(str(path), f"duplicate JSON object key {exc.args[0]!r}")
    except UnicodeDecodeError as exc:
        result.error(str(path), f"invalid UTF-8: {exc}")
    except json.JSONDecodeError as exc:
        result.error(str(path), f"invalid JSON: {exc}")
    except OSError as exc:
        result.error(str(path), f"cannot read: {exc}")
    return None


def resolve_trusted_openssl(path: str | None = None) -> str:
    trusted_paths = _trusted_openssl_paths()
    if path:
        openssl = Path(path)
        if not openssl.is_absolute():
            raise ValueError("OpenSSL path must be absolute")
        try:
            resolved = openssl.resolve(strict=True)
        except OSError:
            raise ValueError(f"OpenSSL binary is absent or unsafe: {openssl}")
        if resolved not in trusted_paths:
            raise ValueError("OpenSSL path is not in the trusted allowlist")
        return str(resolved)

    candidates = list(TRUSTED_OPENSSL_CANDIDATES)
    for value in candidates:
        openssl = Path(value)
        try:
            resolved = openssl.resolve(strict=True)
        except OSError:
            continue
        if resolved.is_file() and os.access(resolved, os.X_OK):
            return str(resolved)
    raise ValueError("could not resolve trusted OpenSSL binary")


def verify_pinned_public_ecdsa_sha256(
    public_key_bytes: bytes,
    expected_public_key_sha256: str,
    message_bytes: bytes,
    signature_bytes: bytes,
    *,
    trusted_binary: str | None = None,
    timeout_seconds: int = 20,
) -> bool:
    """Verify exact public bytes under a pinned P-256 public PEM.

    This verification-only boundary rejects private-key envelopes before any
    filesystem or process use. The public-key digest is checked before the
    trusted binary is resolved, so an untrusted key cannot trigger a verifier.
    """
    if not all(isinstance(value, bytes) for value in (public_key_bytes, message_bytes, signature_bytes)):
        return False
    if not isinstance(expected_public_key_sha256, str) or SHA256_HEX_RE.fullmatch(expected_public_key_sha256) is None:
        return False
    if not 1 <= len(public_key_bytes) <= 4096 or not 1 <= len(message_bytes) <= 1 << 20 or not 64 <= len(signature_bytes) <= 80:
        return False
    if hashlib.sha256(public_key_bytes).hexdigest() != expected_public_key_sha256:
        return False
    if b"PRIVATE KEY" in public_key_bytes:
        return False
    try:
        pem = public_key_bytes.decode("ascii")
    except UnicodeDecodeError:
        return False
    lines = pem.splitlines()
    if len(lines) < 3 or lines[0] != "-----BEGIN PUBLIC KEY-----" or lines[-1] != "-----END PUBLIC KEY-----":
        return False
    try:
        subject_public_key_info = base64.b64decode("".join(lines[1:-1]).encode("ascii"), validate=True)
    except (UnicodeEncodeError, ValueError):
        return False
    # SubjectPublicKeyInfo must identify id-ecPublicKey with prime256v1.
    if b"\x06\x07\x2a\x86\x48\xce\x3d\x02\x01" not in subject_public_key_info or b"\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07" not in subject_public_key_info:
        return False
    if not isinstance(timeout_seconds, int) or isinstance(timeout_seconds, bool) or not 1 <= timeout_seconds <= 20:
        return False
    try:
        verification_binary = resolve_trusted_openssl(trusted_binary)
    except ValueError:
        return False
    try:
        with tempfile.TemporaryDirectory(prefix="public-signature-verify.") as directory:
            tmp = Path(directory)
            public_key_path = tmp / "public.pem"
            message_path = tmp / "message"
            signature_path = tmp / "signature.der"
            public_key_path.write_bytes(public_key_bytes)
            message_path.write_bytes(message_bytes)
            signature_path.write_bytes(signature_bytes)
            completed = subprocess.run(
                [
                    verification_binary,
                    "dgst",
                    "-sha256",
                    "-verify",
                    str(public_key_path),
                    "-signature",
                    str(signature_path),
                    str(message_path),
                ],
                cwd=tmp,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
                env={"PATH": "/usr/bin:/bin", "LANG": "C", "LC_ALL": "C"},
                timeout=timeout_seconds,
            )
    except (OSError, subprocess.TimeoutExpired):
        return False
    return completed.returncode == 0


def _expect_object(value: Any, location: str, result: ValidationResult) -> bool:
    if isinstance(value, dict):
        return True
    result.error(location, f"expected object, got {type(value).__name__}")
    return False


def _expect_keys(
    value: dict[str, Any],
    required: set[str],
    allowed: set[str],
    location: str,
    result: ValidationResult,
) -> None:
    for key in sorted(required - value.keys()):
        result.error(location, f"missing required field {key!r}")
    for key in sorted(value.keys() - allowed):
        result.error(location, f"unexpected field {key!r}")


def _string(value: Any, pattern: re.Pattern[str] | None, location: str, result: ValidationResult) -> str | None:
    if not isinstance(value, str) or not value:
        result.error(location, "must be a non-empty string")
        return None
    if pattern is not None and not pattern.fullmatch(value):
        result.error(location, f"invalid value {value!r}")
        return None
    return value


def _bool_value(value: Any, location: str, result: ValidationResult) -> bool | None:
    if isinstance(value, bool):
        return value
    result.error(location, "must be a boolean")
    return None


def _nullable_string(value: Any, pattern: re.Pattern[str], location: str, result: ValidationResult) -> str | None:
    if value is None:
        return None
    return _string(value, pattern, location, result)


def _string_list(value: Any, location: str, result: ValidationResult, pattern: re.Pattern[str] | None = None) -> list[str]:
    if not isinstance(value, list):
        result.error(location, f"field {location.rsplit('.', 1)[-1]!r} must be an array")
        return []
    output: list[str] = []
    seen: set[str] = set()
    for index, item in enumerate(value):
        text = _string(item, pattern, f"{location}[{index}]", result)
        if text is None:
            continue
        if text in seen:
            result.error(f"{location}[{index}]", f"duplicate value {text!r}")
        seen.add(text)
        output.append(text)
    return output


def _date(value: Any, location: str, result: ValidationResult) -> date | None:
    if not isinstance(value, str):
        result.error(location, "must be an ISO date string")
        return None
    try:
        return date.fromisoformat(value)
    except ValueError:
        result.error(location, f"invalid ISO date {value!r}")
        return None


def _datetime_z(value: Any, location: str, result: ValidationResult) -> datetime | None:
    if not isinstance(value, str) or not DATETIME_Z_RE.fullmatch(value):
        result.error(location, "must be an ISO UTC timestamp like 2026-08-04T12:34:56Z")
        return None
    parsed = datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)
    if parsed > datetime.now(timezone.utc):
        result.error(location, f"timestamp is in the future: {value}")
    return parsed


def _validate_baseline(value: Any, location: str, result: ValidationResult) -> None:
    if not _expect_object(value, location, result):
        return
    _expect_keys(value, {"commit", "captured_at"}, {"commit", "captured_at"}, location, result)
    _string(value.get("commit"), COMMIT_RE, f"{location}.commit", result)
    _date(value.get("captured_at"), f"{location}.captured_at", result)


def _validate_gap(value: Any, location: str, result: ValidationResult) -> None:
    if not _expect_object(value, location, result):
        return
    allowed = {"verdict", "owner", "issue", "rationale"}
    _expect_keys(value, {"verdict", "owner", "issue"}, allowed, location, result)
    verdict = value.get("verdict")
    if verdict not in VERDICTS:
        result.error(f"{location}.verdict", f"invalid verdict {verdict!r}")
    _string(value.get("owner"), OWNER_RE, f"{location}.owner", result)
    _string(value.get("issue"), ISSUE_RE, f"{location}.issue", result)
    if "rationale" in value:
        _string(value.get("rationale"), None, f"{location}.rationale", result)


def _repository_path(root: Path, relative: str, location: str, result: ValidationResult) -> Path | None:
    try:
        candidate = (root / relative).resolve()
        candidate.relative_to(root.resolve())
    except (OSError, ValueError) as exc:
        result.error(location, f"invalid repository path {relative!r}: {exc}")
        return None
    return candidate


def _mapping_file(value: str) -> str:
    if "::" in value:
        return value.split("::", 1)[0]
    if ":" in value:
        return value.split(":", 1)[0]
    return value


def _mapping_selector(value: str) -> str | None:
    if "::" in value:
        return value.split("::", 1)[1]
    if ":" in value:
        return value.split(":", 1)[1]
    return None


def _normalized_mapping_file(root: Path, value: str) -> str:
    try:
        return str((root / _mapping_file(value)).resolve().relative_to(root.resolve()))
    except (OSError, ValueError):
        return _mapping_file(value)


def _is_split_repo_external_path(root: Path, relative: str) -> bool:
    """Return True for migrated Go/server paths excluded from the pure-Swift split."""
    if relative.startswith((
        "phase4-coordinator/",
        "phase5-gateway/",
        "phase7-verify/",
        "relayblind/",
        "frontdoor/",
        "golden/",
        "test/integration/",
        "test/network-harness/",
        "ops/pearl/",
        "ops/pearl-updater/",
        "scripts/golden/",
    )):
        return True
    if relative.startswith(("scripts/", "docs/", ".github/", "ops/", "test/")) and not (root / relative).exists():
        return True
    return False


def _validate_mapping_paths(root: Path, mappings: list[str], location: str, result: ValidationResult, *, split_repo: bool = False) -> None:
    for index, mapping in enumerate(mappings):
        file_part = _mapping_file(mapping)
        selector = _mapping_selector(mapping)
        if not selector:
            result.error(f"{location}[{index}]", "mapping selector is required")
        path = _repository_path(root, file_part, f"{location}[{index}]", result)
        if path is None:
            continue
        if split_repo and _is_split_repo_external_path(root, file_part):
            continue
        if not path.exists():
            result.error(f"{location}[{index}]", f"mapping path does not exist: {file_part!r}")
        elif path.is_dir():
            result.error(f"{location}[{index}]", f"mapping path must be a file: {file_part!r}")
        elif selector:
            try:
                text = path.read_text(encoding="utf-8")
            except UnicodeDecodeError as exc:
                result.error(f"{location}[{index}]", f"mapped file is not UTF-8 text: {exc}")
            else:
                if _mapping_selector_resolves(text, selector, file_part) is None:
                    result.error(f"{location}[{index}]", f"mapping selector {selector!r} does not resolve in {file_part!r}")


def _validate_evidence(root: Path, value: Any, location: str, result: ValidationResult, *, split_repo: bool = False) -> None:
    if not _expect_object(value, location, result):
        return
    required = {"artifact", "source", "captured_at", "expires_at"}
    _expect_keys(value, required, required, location, result)
    artifact = _string(value.get("artifact"), ARTIFACT_RE, f"{location}.artifact", result)
    source = value.get("source")
    if source is not None:
        _string(source, None, f"{location}.source", result)
    captured_at = _date(value.get("captured_at"), f"{location}.captured_at", result)
    expires_at = _date(value.get("expires_at"), f"{location}.expires_at", result)
    if captured_at and expires_at and expires_at < captured_at:
        result.error(location, "evidence expires before it is captured")
    if captured_at and captured_at > date.today():
        result.error(location, f"evidence captured_at is in the future: {captured_at.isoformat()}")
    # Calendar expiry no longer invalidates evidence; mapped-fragment staleness
    # (_commit_mapping_selector_matches_current) is the freshness check.
    if artifact and artifact.startswith("commit:") and not split_repo:
        commit = artifact.split(":", 1)[1]
        if subprocess.run(
            ["git", "cat-file", "-e", f"{commit}^{{commit}}"],
            cwd=root,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        ).returncode != 0:
            result.error(f"{location}.artifact", f"commit evidence is not reachable: {commit}")
    match = SHA256_RE.fullmatch(artifact or "")
    if match and not isinstance(source, str):
        result.error(f"{location}.source", "sha256 evidence requires a non-empty source path")
    if match and isinstance(source, str):
        if split_repo and _is_split_repo_external_path(root, source):
            return
        path = _repository_path(root, source, f"{location}.source", result)
        if path is not None:
            try:
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
            except OSError as exc:
                result.error(f"{location}.source", f"cannot read evidence source: {exc}")
            else:
                if digest != match.group(1):
                    result.error(f"{location}.artifact", "sha256 artifact does not match source bytes")


def _source_under_journey_evidence(root: Path, source: str) -> bool:
    try:
        resolved = (root / source).resolve()
        resolved.relative_to((root / "journeys" / "evidence").resolve())
    except (OSError, ValueError):
        return False
    return True


def _validate_direct_local_consumer_evidence_source(root: Path, source: str, location: str, result: ValidationResult) -> Path | None:
    path = PurePosixPath(source)
    if path.is_absolute() or "\\" in source or ".." in path.parts:
        result.error(location, "must be a direct relative local-consumer endpoint evidence path")
        return None
    if path.parent.as_posix() != "journeys/evidence":
        result.error(location, "must be directly under journeys/evidence")
        return None
    if not path.name.startswith("local-consumer-endpoint-") or not path.name.endswith(".redacted.json"):
        result.error(location, "must match journeys/evidence/local-consumer-endpoint-*.redacted.json")
        return None
    candidate = root / path
    try:
        candidate.relative_to(root)
    except ValueError:
        result.error(location, "must stay within the repository")
        return None
    component_path = root
    for component in path.parts:
        component_path = component_path / component
        if component_path.is_symlink():
            result.error(location, "must not traverse a symlink")
            return None
    return _repository_path(root, source, location, result)


def _validate_local_consumer_local_metadata(value: Any, location: str, result: ValidationResult) -> None:
    if not isinstance(value, str) or not LOCAL_CONSUMER_ENDPOINT_SAFE_LOCAL_METADATA_RE.fullmatch(value):
        result.error(location, "has invalid local metadata format")
        return
    if "@" in value or "/" in value or "\\" in value or "~" in value or value.lower().endswith(".local"):
        result.error(location, "must not contain operator-local identifiers")
        return
    if LOCAL_CONSUMER_ENDPOINT_FORBIDDEN_METADATA_RE.search(value):
        result.error(location, "must not contain secret-like or transcript-like metadata")
        return
    if location.endswith(".operator.role") or location.endswith(".review.reviewer_role"):
        if value not in LOCAL_CONSUMER_ENDPOINT_OPERATOR_ROLES:
            result.error(location, f"must equal one of {sorted(LOCAL_CONSUMER_ENDPOINT_OPERATOR_ROLES)}")
    if location.endswith(".environment.hardware_profile"):
        if value not in LOCAL_CONSUMER_ENDPOINT_HARDWARE_PROFILES:
            result.error(location, f"must equal one of {sorted(LOCAL_CONSUMER_ENDPOINT_HARDWARE_PROFILES)}")


def _validate_local_consumer_safe_metadata(value: Any, location: str, result: ValidationResult) -> None:
    if not isinstance(value, str) or not LOCAL_CONSUMER_ENDPOINT_SAFE_METADATA_RE.fullmatch(value):
        result.error(location, "has invalid metadata format")
        return
    if LOCAL_CONSUMER_ENDPOINT_FORBIDDEN_METADATA_RE.search(value):
        result.error(location, "must not contain secret-like or transcript-like metadata")


def _local_consumer_expected_support_artifact_ids(requirement_ids: list[str]) -> set[str]:
    if any(requirement_id in LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_REQUIREMENT_IDS for requirement_id in requirement_ids):
        return set(LOCAL_CONSUMER_ENDPOINT_SUPPORT_ARTIFACT_IDS)
    return set(LOCAL_CONSUMER_ENDPOINT_BASE_SUPPORT_ARTIFACT_IDS)


def local_consumer_endpoint_canonical_report_bytes(value: dict[str, Any]) -> bytes:
    return (json.dumps(value, indent=2, sort_keys=False) + "\n").encode("utf-8")


def _local_consumer_support_error(errors: list[str], location: str, message: str) -> None:
    errors.append(f"{location}: {message}")


def _local_consumer_support_expect_keys(
    value: Any,
    required: set[str],
    location: str,
    errors: list[str],
) -> bool:
    if not isinstance(value, dict):
        _local_consumer_support_error(errors, location, "must be an object")
        return False
    missing = required - set(value)
    extra = set(value) - required
    if missing:
        _local_consumer_support_error(errors, location, f"missing keys: {sorted(missing)}")
    if extra:
        _local_consumer_support_error(errors, location, f"has unexpected keys: {sorted(extra)}")
    return not missing and not extra


def _local_consumer_support_decimal(value: Any, location: str, errors: list[str], *, positive: bool = False) -> int | None:
    if not isinstance(value, str) or LOCAL_CONSUMER_ENDPOINT_SUPPORT_DECIMAL_RE.fullmatch(value) is None:
        _local_consumer_support_error(errors, location, "must be a non-negative micro-USD decimal string")
        return None
    parsed = int(value)
    if positive and parsed <= 0:
        _local_consumer_support_error(errors, location, "must be greater than zero")
        return None
    return parsed


def _local_consumer_support_zero_int(value: Any, location: str, errors: list[str]) -> None:
    if not isinstance(value, int) or isinstance(value, bool) or value != 0:
        _local_consumer_support_error(errors, location, "must equal integer 0")


def _local_consumer_validate_support_common(
    artifact_id: str,
    value: Any,
    source_sha: str,
    run_id: str,
    location: str,
    errors: list[str],
    specific_keys: set[str],
) -> bool:
    required = {"schema_version", "repository", "run_id"} | specific_keys
    if not _local_consumer_support_expect_keys(value, required, location, errors):
        return False
    expected_schema = LOCAL_CONSUMER_ENDPOINT_SUPPORT_REPORT_SCHEMAS[artifact_id]
    if value.get("schema_version") != expected_schema:
        _local_consumer_support_error(errors, f"{location}.schema_version", f"must equal {expected_schema!r}")
    repository = value.get("repository")
    if _local_consumer_support_expect_keys(repository, {"name", "commit"}, f"{location}.repository", errors):
        if repository.get("name") != "Augustas11/macprovider":
            _local_consumer_support_error(errors, f"{location}.repository.name", "must equal 'Augustas11/macprovider'")
        if repository.get("commit") != source_sha:
            _local_consumer_support_error(errors, f"{location}.repository.commit", "must match source repository.commit")
    if value.get("run_id") != run_id:
        _local_consumer_support_error(errors, f"{location}.run_id", "must match source run_id")
    return True


def validate_local_consumer_endpoint_support_report(
    artifact_id: str,
    value: Any,
    *,
    source_sha: str,
    run_id: str,
    candidate_identity: dict[str, Any] | None = None,
    observations: dict[str, Any] | None = None,
    location: str,
) -> list[str]:
    errors: list[str] = []
    if artifact_id == "ledger_capture":
        if not _local_consumer_validate_support_common(
            artifact_id,
            value,
            source_sha,
            run_id,
            location,
            errors,
            {"summary", "recovery_transitions", "final_state"},
        ):
            return errors
        summary = value.get("summary")
        if _local_consumer_support_expect_keys(summary, {"settled_micro_usd", "released_micro_usd", "held_micro_usd", "reserved_micro_usd"}, f"{location}.summary", errors):
            _local_consumer_support_decimal(summary.get("settled_micro_usd"), f"{location}.summary.settled_micro_usd", errors, positive=True)
            _local_consumer_support_decimal(summary.get("released_micro_usd"), f"{location}.summary.released_micro_usd", errors, positive=True)
            held = _local_consumer_support_decimal(summary.get("held_micro_usd"), f"{location}.summary.held_micro_usd", errors)
            reserved = _local_consumer_support_decimal(summary.get("reserved_micro_usd"), f"{location}.summary.reserved_micro_usd", errors)
            if held not in (None, 0):
                _local_consumer_support_error(errors, f"{location}.summary.held_micro_usd", "must equal '0' after release")
            if reserved not in (None, 0):
                _local_consumer_support_error(errors, f"{location}.summary.reserved_micro_usd", "must equal '0' after shutdown")
        transitions = value.get("recovery_transitions")
        if not isinstance(transitions, list) or len(transitions) != 2:
            _local_consumer_support_error(errors, f"{location}.recovery_transitions", "must contain held and released recovery transitions")
        else:
            expected = [("held", "restart_recovery"), ("released", "operator_release_held")]
            estimates: list[int] = []
            for index, (transition, (state, reason)) in enumerate(zip(transitions, expected, strict=True)):
                loc = f"{location}.recovery_transitions[{index}]"
                if _local_consumer_support_expect_keys(transition, {"state", "reason", "admission_estimate_micro_usd"}, loc, errors):
                    if transition.get("state") != state:
                        _local_consumer_support_error(errors, f"{loc}.state", f"must equal {state!r}")
                    if transition.get("reason") != reason:
                        _local_consumer_support_error(errors, f"{loc}.reason", f"must equal {reason!r}")
                    estimate = _local_consumer_support_decimal(
                        transition.get("admission_estimate_micro_usd"),
                        f"{loc}.admission_estimate_micro_usd",
                        errors,
                        positive=True,
                    )
                    if estimate is not None:
                        estimates.append(estimate)
            if len(estimates) == 2 and estimates[0] != estimates[1]:
                _local_consumer_support_error(errors, f"{location}.recovery_transitions", "held and released estimates must match")
        final_state = value.get("final_state")
        if _local_consumer_support_expect_keys(final_state, {"held_reservation_count", "reserved_reservation_count"}, f"{location}.final_state", errors):
            _local_consumer_support_zero_int(final_state.get("held_reservation_count"), f"{location}.final_state.held_reservation_count", errors)
            _local_consumer_support_zero_int(final_state.get("reserved_reservation_count"), f"{location}.final_state.reserved_reservation_count", errors)
    elif artifact_id == "log_capture":
        if not _local_consumer_validate_support_common(artifact_id, value, source_sha, run_id, location, errors, {"events", "redaction"}):
            return errors
        event_fields = {
            "endpoint_started",
            "sdk_permitted",
            "budget_denial",
            "upstream_contact_changed_after_permitted",
            "upstream_contact_unchanged_after_denial",
            "crash_with_active_reservation",
            "restart_recovery_observed",
            "recovery_release_observed",
            "graceful_stop",
        }
        events = value.get("events")
        if _local_consumer_support_expect_keys(events, event_fields, f"{location}.events", errors):
            for field_name in sorted(event_fields):
                if events.get(field_name) is not True:
                    _local_consumer_support_error(errors, f"{location}.events.{field_name}", "must be true")
        redaction = value.get("redaction")
        redaction_fields = {
            "bearer_tokens_redacted": True,
            "local_token_logged": False,
            "raw_completion_logged": False,
            "raw_prompt_logged": False,
            "upstream_credential_logged": False,
        }
        if _local_consumer_support_expect_keys(redaction, set(redaction_fields), f"{location}.redaction", errors):
            for field_name, expected in redaction_fields.items():
                if redaction.get(field_name) is not expected:
                    _local_consumer_support_error(errors, f"{location}.redaction.{field_name}", f"must be {str(expected).lower()}")
                if observations is not None and observations.get(field_name) is not expected:
                    _local_consumer_support_error(errors, f"{location}.redaction.{field_name}", "must match source observations")
    elif artifact_id == "rate_card_capture":
        if not _local_consumer_validate_support_common(
            artifact_id,
            value,
            source_sha,
            run_id,
            location,
            errors,
            {"pricing_trust_state", "gateway_kind", "model_id", "budget_configured_micro_usd", "max_admission_micro_usd", "interrupted_admission_estimate_micro_usd"},
        ):
            return errors
        if value.get("pricing_trust_state") != "trusted":
            _local_consumer_support_error(errors, f"{location}.pricing_trust_state", "must equal 'trusted'")
        if candidate_identity is not None:
            if value.get("gateway_kind") != candidate_identity.get("gateway_kind"):
                _local_consumer_support_error(errors, f"{location}.gateway_kind", "must match candidate_identity.gateway_kind")
            if value.get("model_id") != candidate_identity.get("model_id"):
                _local_consumer_support_error(errors, f"{location}.model_id", "must match candidate_identity.model_id")
        budget = _local_consumer_support_decimal(value.get("budget_configured_micro_usd"), f"{location}.budget_configured_micro_usd", errors, positive=True)
        maximum = _local_consumer_support_decimal(value.get("max_admission_micro_usd"), f"{location}.max_admission_micro_usd", errors, positive=True)
        interrupted = _local_consumer_support_decimal(
            value.get("interrupted_admission_estimate_micro_usd"),
            f"{location}.interrupted_admission_estimate_micro_usd",
            errors,
            positive=True,
        )
        if budget is not None and maximum is not None and maximum > budget:
            _local_consumer_support_error(errors, f"{location}.max_admission_micro_usd", "must not exceed configured budget")
        if maximum is not None and interrupted is not None and interrupted > maximum:
            _local_consumer_support_error(errors, f"{location}.interrupted_admission_estimate_micro_usd", "must not exceed max admission")
    elif artifact_id == "status_capture":
        if not _local_consumer_validate_support_common(
            artifact_id,
            value,
            source_sha,
            run_id,
            location,
            errors,
            {"observations", "restart_state", "final_state"},
        ):
            return errors
        status_observation_fields = {
            "local_base_url_configured",
            "openai_sdk_used",
            "generated_local_token_used_as_api_key",
            "permitted_chat_completion_observed",
            "over_budget_denial_observed",
            "held_reservation_survived_restart",
            "recovery_release_observed",
            "upstream_contact_observed",
        }
        support_observations = value.get("observations")
        if _local_consumer_support_expect_keys(support_observations, status_observation_fields, f"{location}.observations", errors):
            for field_name in sorted(status_observation_fields):
                if support_observations.get(field_name) is not True:
                    _local_consumer_support_error(errors, f"{location}.observations.{field_name}", "must be true")
            if observations is not None:
                for field_name in sorted(status_observation_fields - {"upstream_contact_observed"}):
                    if observations.get(field_name) is not True:
                        _local_consumer_support_error(errors, f"{location}.observations.{field_name}", "must match source observations")
        restart_state = value.get("restart_state")
        restart_fields = {"bound_url", "pricing_trust_state", "budget_held_micro_usd", "budget_used_micro_usd"}
        if _local_consumer_support_expect_keys(restart_state, restart_fields, f"{location}.restart_state", errors):
            bound_url = restart_state.get("bound_url")
            valid_bound_url = False
            if isinstance(bound_url, str):
                try:
                    parsed_bound_url = urlsplit(bound_url)
                    valid_bound_url = (
                        parsed_bound_url.scheme == "http"
                        and parsed_bound_url.hostname in {"127.0.0.1", "localhost", "::1"}
                        and parsed_bound_url.port is not None
                        and parsed_bound_url.port > 0
                        and parsed_bound_url.username is None
                        and parsed_bound_url.password is None
                        and parsed_bound_url.path in {"", "/"}
                        and not parsed_bound_url.query
                        and not parsed_bound_url.fragment
                    )
                except ValueError:
                    valid_bound_url = False
            if not valid_bound_url:
                _local_consumer_support_error(errors, f"{location}.restart_state.bound_url", "must be an HTTP loopback URL")
            if restart_state.get("pricing_trust_state") != "trusted":
                _local_consumer_support_error(errors, f"{location}.restart_state.pricing_trust_state", "must equal 'trusted'")
            _local_consumer_support_decimal(restart_state.get("budget_held_micro_usd"), f"{location}.restart_state.budget_held_micro_usd", errors, positive=True)
            _local_consumer_support_decimal(restart_state.get("budget_used_micro_usd"), f"{location}.restart_state.budget_used_micro_usd", errors, positive=True)
        final_state = value.get("final_state")
        final_fields = {"listener_count", "status_exit", "budget_held_micro_usd", "budget_reserved_micro_usd"}
        if _local_consumer_support_expect_keys(final_state, final_fields, f"{location}.final_state", errors):
            _local_consumer_support_zero_int(final_state.get("listener_count"), f"{location}.final_state.listener_count", errors)
            if final_state.get("status_exit") != 4:
                _local_consumer_support_error(errors, f"{location}.final_state.status_exit", "must equal 4 after endpoint shutdown")
            for field_name in ("budget_held_micro_usd", "budget_reserved_micro_usd"):
                amount = _local_consumer_support_decimal(final_state.get(field_name), f"{location}.final_state.{field_name}", errors)
                if amount not in (None, 0):
                    _local_consumer_support_error(errors, f"{location}.final_state.{field_name}", "must equal '0'")
    else:
        _local_consumer_support_error(errors, location, f"unsupported semantic support artifact {artifact_id!r}")
    return errors


def _validate_local_consumer_support_artifacts_reviewed(
    value: Any,
    location: str,
    result: ValidationResult,
    expected_ids: set[str] | None = None,
) -> None:
    if not isinstance(value, list):
        result.error(location, "must be an array")
        return
    if any(not isinstance(item, str) for item in value):
        result.error(location, "must contain only strings")
        return
    if len(set(value)) != len(value):
        result.error(location, "must not contain duplicate artifact ids")
        return
    expected = sorted(expected_ids or set(LOCAL_CONSUMER_ENDPOINT_SUPPORT_ARTIFACT_IDS))
    if sorted(value) != expected:
        result.error(location, f"must equal {expected}")


def _validate_local_consumer_candidate_identity_metadata(value: Any, location: str, result: ValidationResult, *, field: str) -> None:
    before = len(result.errors)
    _validate_local_consumer_safe_metadata(value, location, result)
    if len(result.errors) != before or not isinstance(value, str):
        return
    if field in {"cli_version", "sdk_version"} and LOCAL_CONSUMER_ENDPOINT_CANDIDATE_IDENTITY_VERSION_RE.fullmatch(value) is None:
        result.error(location, "has invalid version format")
    elif field == "sdk_name" and value not in LOCAL_CONSUMER_ENDPOINT_CANDIDATE_IDENTITY_SDK_NAMES:
        result.error(location, "must be a known OpenAI SDK name")
    elif field == "model_id" and LOCAL_CONSUMER_ENDPOINT_CANDIDATE_IDENTITY_MODEL_ID_RE.fullmatch(value) is None:
        result.error(location, "has invalid model id format")


def _canonical_json_sha256(value: Any) -> str:
    return hashlib.sha256(_canonical_json_bytes(value)).hexdigest()


def _canonical_json_bytes(value: Any) -> bytes:
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")


def _reachable_commit(root: Path, commit: str) -> bool:
    return subprocess.run(
        ["git", "cat-file", "-e", f"{commit}^{{commit}}"],
        cwd=root,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ).returncode == 0


def _artifact_bytes_at_commit(root: Path, commit: str, source: str) -> bytes | None:
    completed = subprocess.run(
        ["git", "show", f"{commit}:{source}"],
        cwd=root,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        check=False,
    )
    if completed.returncode != 0:
        return None
    return completed.stdout


def _looks_like_signed_journey_result(root: Path, source: str) -> bool:
    path = _repository_path(root, source, source, ValidationResult())
    if path is None:
        return False
    probe = _load_json(path, ValidationResult())
    return isinstance(probe, dict) and probe.get("schema_version") == JOURNEY_RESULT_ENVELOPE_SCHEMA


def _looks_like_pool_promotion_transition(root: Path, source: str) -> bool:
    path = _repository_path(root, source, source, ValidationResult())
    if path is None:
        return False
    probe = _load_json(path, ValidationResult())
    return isinstance(probe, dict) and probe.get("schema_version") == POOL_PROMOTION_TRANSITION_ENVELOPE_SCHEMA


def _signed_journey_result_journey_id(root: Path, source: str) -> str | None:
    path = _repository_path(root, source, source, ValidationResult())
    if path is None:
        return None
    envelope = _load_json(path, ValidationResult())
    if not isinstance(envelope, dict):
        return None
    signed = envelope.get("signed")
    if not isinstance(signed, dict):
        return None
    journey_id = signed.get("journey_id")
    return journey_id if isinstance(journey_id, str) else None


def _creator_mvp_consumed_authorization(
    root: Path,
    source: str,
    trusted_public_key_sha256: str,
    openssl_bin: str,
) -> bool:
    path = _repository_path(root, source, source, ValidationResult())
    if path is None:
        return False
    envelope = _load_json(path, ValidationResult())
    if not isinstance(envelope, dict):
        return False
    try:
        from pool_promotion_transition import creator_mvp_consumed_authorization
    except ImportError:  # pragma: no cover
        from scripts.pool_promotion_transition import creator_mvp_consumed_authorization
    return creator_mvp_consumed_authorization(
        root,
        envelope,
        openssl_bin=openssl_bin,
        trusted_journey_result_public_key_sha256=trusted_public_key_sha256,
    )


def _verify_journey_result_signature(
    root: Path,
    signed: dict[str, Any],
    signature: dict[str, Any],
    trusted_public_key_sha256: str,
    openssl_bin: str,
    location: str,
    result: ValidationResult,
) -> bool:
    if signature.get("algorithm") != JOURNEY_RESULT_SIGNING_ALGORITHM:
        result.error(f"{location}.algorithm", f"must equal {JOURNEY_RESULT_SIGNING_ALGORITHM!r}")
    if signature.get("key_id") != JOURNEY_RESULT_SIGNING_KEY_ID:
        result.error(f"{location}.key_id", f"must equal {JOURNEY_RESULT_SIGNING_KEY_ID!r}")
    encoded = signature.get("signature")
    if not isinstance(encoded, str) or not encoded:
        result.error(f"{location}.signature", "must be a non-empty base64 DER ECDSA signature")
        return False
    try:
        signature_bytes = base64.b64decode(encoded.encode("ascii"), validate=True)
    except (UnicodeEncodeError, ValueError) as exc:
        result.error(f"{location}.signature", f"invalid base64: {exc}")
        return False
    if base64.b64encode(signature_bytes).decode("ascii") != encoded:
        result.error(f"{location}.signature", "must use canonical base64 encoding")
        return False
    if not 64 <= len(signature_bytes) <= 80:
        result.error(f"{location}.signature", "invalid P-256 DER signature length")
        return False
    public_key = root / JOURNEY_RESULT_PUBLIC_KEY_PATH
    if not public_key.exists():
        result.error(location, f"trusted public key missing: {JOURNEY_RESULT_PUBLIC_KEY_PATH}")
        return False
    try:
        public_key_bytes = public_key.read_bytes()
    except OSError as exc:
        result.error(location, f"cannot read trusted public key: {exc}")
        return False
    public_key_sha256 = hashlib.sha256(public_key_bytes).hexdigest()
    if public_key_sha256 != trusted_public_key_sha256:
        result.error(location, "trusted public key does not match pinned journey-result trust anchor")
        return False
    if not verify_pinned_public_ecdsa_sha256(
        public_key_bytes,
        trusted_public_key_sha256,
        JOURNEY_RESULT_SIGNING_DOMAIN + _canonical_json_bytes(signed),
        signature_bytes,
        trusted_binary=openssl_bin,
    ):
        result.error(f"{location}.signature", "cryptographic verification failed")
        return False
    return True


def _require_false(mapping: dict[str, Any], field: str, location: str, result: ValidationResult) -> None:
    value = _bool_value(mapping.get(field), f"{location}.{field}", result)
    if value is not None and value is not False:
        result.error(f"{location}.{field}", "must be false for SPEC-016 contract-only payout evidence")


def _require_sha_field(mapping: dict[str, Any], field: str, location: str, result: ValidationResult) -> None:
    _string(mapping.get(field), SHA256_HEX_RE, f"{location}.{field}", result)


def _validate_spec016_payout_artifact(root: Path, artifact: dict[str, Any], location: str, result: ValidationResult) -> None:
    source = artifact.get("source")
    if not isinstance(source, str):
        return
    if source.endswith(".candidate.json"):
        result.error(f"{location}.source", "SPEC-016 payout journey-result cannot promote candidate-only artifact files")
        return
    artifact_path = _repository_path(root, source, f"{location}.source", result)
    if artifact_path is None:
        return
    payload = _load_json(artifact_path, ValidationResult())
    if not isinstance(payload, dict):
        return
    if payload.get("schema_version") == "macprovider.journey-result-candidate.v1" or payload.get("promotion_ready") is False:
        result.error(f"{location}.source", "SPEC-016 payout journey-result cannot promote candidate-only artifact content")


def _provider_prebeta_normalized_redaction(value: Any, location: str, result: ValidationResult) -> dict[str, bool] | None:
    if not _expect_object(value, location, result):
        return None
    required = ("secrets_redacted", "operator_identity_redacted", "local_account_names_redacted")
    output: dict[str, bool] = {}
    for key in required:
        if value.get(key) is not True:
            result.error(f"{location}.{key}", "must be true")
        else:
            output[key] = True
    for key, item in value.items():
        if key.endswith("_redacted") and item is not True:
            result.error(f"{location}.{key}", "must be true")
    return output


def _provider_prebeta_normalized_environment(value: Any, location: str, result: ValidationResult) -> dict[str, Any] | None:
    if not _expect_object(value, location, result):
        return None
    base_fields = {"class", "hardware_profile", "candidate"}
    provider_fields = {
        "binary_version",
        "compatibility_set",
        "operating_system",
        "production_equivalent_conditions",
    }
    evidence_only_fields = {
        "coordinator_identity",
        "production_target",
    }
    _expect_keys(value, base_fields, base_fields | provider_fields | evidence_only_fields, location, result)
    output: dict[str, Any] = {}
    for field in ("class", "hardware_profile", "candidate"):
        text = _string(value.get(field), None, f"{location}.{field}", result)
        if text is not None:
            output[field] = text
    for field in ("binary_version", "compatibility_set", "operating_system"):
        if field in value:
            text = _string(value.get(field), None, f"{location}.{field}", result)
            if text is not None:
                output[field] = text
    for field in evidence_only_fields:
        if field in value:
            _string(value.get(field), None, f"{location}.{field}", result)
    production_equivalent = value.get("production_equivalent_conditions")
    if production_equivalent is not None and _expect_object(
        production_equivalent,
        f"{location}.production_equivalent_conditions",
        result,
    ):
        string_fields = {
            "provider_service",
            "network_state_before",
            "network_state_after",
            "thermal_state",
            "memory_pressure",
        }
        bool_fields = {
            "coordinator_connected_before",
            "coordinator_connected_after",
            "model_loaded_before",
            "model_loaded_after",
            "thermally_throttled",
        }
        _expect_keys(
            production_equivalent,
            string_fields | bool_fields,
            string_fields | bool_fields,
            f"{location}.production_equivalent_conditions",
            result,
        )
        normalized_production_equivalent: dict[str, Any] = {}
        for field in sorted(string_fields):
            text = _string(
                production_equivalent.get(field),
                None,
                f"{location}.production_equivalent_conditions.{field}",
                result,
            )
            if text is not None:
                normalized_production_equivalent[field] = text
        for field in sorted(bool_fields):
            value_bool = _bool_value(
                production_equivalent.get(field),
                f"{location}.production_equivalent_conditions.{field}",
                result,
            )
            if value_bool is not None:
                normalized_production_equivalent[field] = value_bool
        output["production_equivalent_conditions"] = normalized_production_equivalent
    return output


def _provider_prebeta_step_order(requirement_ids: list[str], location: str, result: ValidationResult) -> tuple[str, ...]:
    selected = set(requirement_ids)
    if selected & PROVIDER_PREBETA_STRICT_SPEC032_REQUIREMENT_IDS:
        if not selected <= PROVIDER_PREBETA_STRICT_SPEC032_REQUIREMENT_IDS:
            result.error(location, "SPEC-032 strict matrix requirements must not be mixed with other provider-prebeta requirements")
            return ()
        return tuple(
            step_id
            for step_id in PROVIDER_PREBETA_STRICT_SPEC032_STEP_ID_ORDER
            if PROVIDER_PREBETA_STRICT_SPEC032_STEP_REQUIREMENTS[step_id] in selected
        )
    return PROVIDER_PREBETA_STEP_ID_ORDER


def _provider_prebeta_validate_spec032_step_details(
    step: dict[str, Any],
    step_id: str,
    location: str,
    result: ValidationResult,
) -> None:
    expected_requirement = PROVIDER_PREBETA_STRICT_SPEC032_STEP_REQUIREMENTS[step_id]
    if step.get("requirement") != expected_requirement:
        result.error(f"{location}.requirement", f"must equal {expected_requirement!r}")
    _string(step.get("subject_fingerprint"), SHA256_HEX_RE, f"{location}.subject_fingerprint", result)
    _string(step.get("control_fingerprint"), SHA256_HEX_RE, f"{location}.control_fingerprint", result)
    for field in ("subject_before", "subject_after", "control_after"):
        snap = step.get(field)
        if not _expect_object(snap, f"{location}.{field}", result):
            continue
        for snap_field in sorted(PROVIDER_PREBETA_STRICT_SPEC032_SNAP_FIELDS):
            _bool_value(snap.get(snap_field), f"{location}.{field}.{snap_field}", result)
    control_after = step.get("control_after")
    if isinstance(control_after, dict):
        if control_after.get("routing_eligible") is not True or control_after.get("serving_capable") is not True:
            result.error(f"{location}.control_after", "must remain routing-eligible and serving-capable")
    subject_after = step.get("subject_after")
    if isinstance(subject_after, dict):
        if step_id == "r001-clears":
            if subject_after.get("routing_eligible") is not True or subject_after.get("serving_capable") is not True:
                result.error(f"{location}.subject_after", "must be routing-eligible and serving-capable after the clear step")
        elif subject_after.get("routing_eligible") is not False or subject_after.get("serving_capable") is not False:
            result.error(f"{location}.subject_after", "must be route-excluded or sandboxed")
        if PROVIDER_PREBETA_STRICT_SPEC032_STEP_REQUIREMENTS[step_id] == "SPEC-032-R003":
            if subject_after.get("admission_sandboxed") is not True:
                result.error(f"{location}.subject_after.admission_sandboxed", "must be true for R003")
            if step.get("durable_provider_credentials_minted") is not False:
                result.error(f"{location}.durable_provider_credentials_minted", "must be false for R003")
            if step_id == "r003-sandbox-and-failclosed-reload" and step.get("fail_closed_reload_observed") is not True:
                result.error(f"{location}.fail_closed_reload_observed", "must be true for R003 reload")
    expected_reason = PROVIDER_PREBETA_STRICT_SPEC032_STEP_REASONS.get(step_id)
    if expected_reason is not None:
        reason = _string(step.get("non_admission_reason"), None, f"{location}.non_admission_reason", result)
        if reason and any(fragment in reason.lower() for fragment in PROVIDER_PREBETA_STRICT_SPEC032_FORBIDDEN_REASON_FRAGMENTS):
            result.error(f"{location}.non_admission_reason", "must not cite advisory bench_gate values")
        if reason and reason != expected_reason:
            result.error(f"{location}.non_admission_reason", f"must equal {expected_reason!r}")


def _provider_prebeta_normalized_steps(
    value: Any,
    expected_order: tuple[str, ...],
    location: str,
    result: ValidationResult,
    *,
    output_order: tuple[str, ...] | None = None,
    require_strict_details: bool = False,
) -> list[dict[str, Any]]:
    if not isinstance(value, list):
        result.error(location, "field 'steps' must be an array")
        return []
    expected_ids = set(expected_order)
    by_id: dict[str, dict[str, Any]] = {}
    for index, item in enumerate(value):
        loc = f"{location}[{index}]"
        if not _expect_object(item, loc, result):
            continue
        step_id = _string(item.get("id"), None, f"{loc}.id", result)
        if step_id is None:
            continue
        if step_id in by_id:
            result.error(f"{loc}.id", f"duplicate provider-prebeta physical step {step_id!r}")
            continue
        if step_id not in expected_ids:
            result.error(f"{loc}.id", f"unexpected provider-prebeta physical step {step_id!r}")
        if item.get("status") != "pass":
            result.error(f"{loc}.status", "must equal 'pass'")
        assertion = _string(item.get("assertion"), None, f"{loc}.assertion", result)
        artifacts = item.get("artifacts", [PROVIDER_PREBETA_ARTIFACT_ID])
        artifact_ids = _string_list(artifacts, f"{loc}.artifacts", result)
        if artifact_ids != [PROVIDER_PREBETA_ARTIFACT_ID]:
            result.error(f"{loc}.artifacts", f"must reference {PROVIDER_PREBETA_ARTIFACT_ID!r}")
        if require_strict_details and step_id in PROVIDER_PREBETA_STRICT_SPEC032_STEP_REQUIREMENTS:
            _provider_prebeta_validate_spec032_step_details(item, step_id, loc, result)
        by_id[step_id] = {
            "id": step_id,
            "status": "pass",
            "assertion": assertion,
            "artifacts": [PROVIDER_PREBETA_ARTIFACT_ID],
        }
    missing_steps = expected_ids - by_id.keys()
    if missing_steps:
        result.error(location, f"missing provider-prebeta physical steps: {sorted(missing_steps)}")
    if len(by_id) != len(expected_ids):
        result.error(location, f"must contain exactly {len(expected_ids)} provider-prebeta physical steps")
    selected_order = output_order or expected_order
    return [by_id[step_id] for step_id in selected_order if step_id in by_id]


def _provider_prebeta_compare_signed_source(source_value: Any, signed_value: Any, location: str, result: ValidationResult) -> None:
    if signed_value != source_value:
        result.error(location, "must match provider-prebeta redacted evidence source")


def _validate_provider_prebeta_artifact(
    root: Path,
    artifact: dict[str, Any],
    signed: dict[str, Any],
    location: str,
    result: ValidationResult,
) -> None:
    if artifact.get("id") != PROVIDER_PREBETA_ARTIFACT_ID:
        result.error(f"{location}.id", f"must equal {PROVIDER_PREBETA_ARTIFACT_ID!r}")
    source = artifact.get("source")
    if not isinstance(source, str):
        return
    if not source.startswith("journeys/evidence/provider-prebeta-admission-") or not source.endswith(".redacted.json"):
        result.error(f"{location}.source", "provider-prebeta journey-result artifact must be a provider-prebeta redacted evidence file")
        return
    artifact_path = _repository_path(root, source, f"{location}.source", result)
    if artifact_path is None:
        return
    payload = _load_json(artifact_path, ValidationResult())
    if not isinstance(payload, dict):
        result.error(f"{location}.source", "provider-prebeta redacted evidence must be a JSON object")
        return
    if payload.get("schema_version") != PROVIDER_PREBETA_EVIDENCE_SCHEMA:
        result.error(f"{location}.source.schema_version", f"must equal {PROVIDER_PREBETA_EVIDENCE_SCHEMA!r}")
    if payload.get("journey_id") != PROVIDER_PREBETA_JOURNEY_ID:
        result.error(f"{location}.source.journey_id", f"must equal {PROVIDER_PREBETA_JOURNEY_ID!r}")
    payload_requirement_ids = _string_list(payload.get("requirement_ids"), f"{location}.source.requirement_ids", result, REQUIREMENT_ID_RE)
    signed_requirement_ids = _string_list(signed.get("requirement_ids"), f"{location}.signed.requirement_ids", result, REQUIREMENT_ID_RE)
    overclaimed = [item for item in signed_requirement_ids if item not in payload_requirement_ids]
    if overclaimed:
        result.error(f"{location}.source.requirement_ids", f"must cover every signed requirement ID: {overclaimed}")
    source_step_order = _provider_prebeta_step_order(payload_requirement_ids, f"{location}.source.requirement_ids", result)
    signed_step_order = _provider_prebeta_step_order(signed_requirement_ids, f"{location}.signed.requirement_ids", result)
    repository = payload.get("repository")
    signed_repository = signed.get("repository")
    if _expect_object(repository, f"{location}.source.repository", result) and isinstance(signed_repository, dict):
        _expect_keys(repository, {"name", "commit"}, {"name", "commit", "git_describe"}, f"{location}.source.repository", result)
        if "git_describe" in repository:
            _string(repository.get("git_describe"), None, f"{location}.source.repository.git_describe", result)
        if repository.get("name") != signed_repository.get("name"):
            result.error(f"{location}.source.repository.name", "must match signed.repository.name")
        if repository.get("commit") != signed_repository.get("commit"):
            result.error(f"{location}.source.repository.commit", "must match signed.repository.commit")
    if payload.get("captured_at") != signed.get("captured_at"):
        result.error(f"{location}.source.captured_at", "must match signed.captured_at")
    if payload.get("expires_at") != signed.get("expires_at"):
        result.error(f"{location}.source.expires_at", "must match signed.expires_at")
    _provider_prebeta_compare_signed_source(payload.get("run_id"), signed.get("run_id"), f"{location}.source.run_id", result)
    _provider_prebeta_compare_signed_source(payload.get("operator"), signed.get("operator"), f"{location}.source.operator", result)
    source_environment = _provider_prebeta_normalized_environment(payload.get("environment"), f"{location}.source.environment", result)
    signed_environment = _provider_prebeta_normalized_environment(signed.get("environment"), f"{location}.signed.environment", result)
    _provider_prebeta_compare_signed_source(source_environment, signed_environment, f"{location}.source.environment", result)
    for field_name in ("result",):
        _provider_prebeta_compare_signed_source(
            payload.get(field_name),
            signed.get(field_name),
            f"{location}.source.{field_name}",
            result,
        )
    source_result = payload.get("result")
    if _expect_object(source_result, f"{location}.source.result", result):
        if source_result.get("status") != "pass":
            result.error(f"{location}.source.result.status", "must equal 'pass'")
        if source_result.get("class") == "dry-run" or source_result.get("promote") is False:
            result.error(f"{location}.source.result", "dry-run provider-prebeta evidence cannot be promoted")
    source_steps = _provider_prebeta_normalized_steps(
        payload.get("steps"),
        source_step_order,
        f"{location}.source.steps",
        result,
        output_order=signed_step_order,
        require_strict_details=True,
    )
    signed_steps = _provider_prebeta_normalized_steps(signed.get("steps"), signed_step_order, f"{location}.signed.steps", result)
    _provider_prebeta_compare_signed_source(source_steps, signed_steps, f"{location}.source.steps", result)
    source_redaction = _provider_prebeta_normalized_redaction(payload.get("redaction"), f"{location}.source.redaction", result)
    signed_redaction = {
        "secrets_redacted": signed.get("redaction", {}).get("secrets_redacted") if isinstance(signed.get("redaction"), dict) else None,
        "operator_identity_redacted": signed.get("redaction", {}).get("operator_identity_redacted") if isinstance(signed.get("redaction"), dict) else None,
        "local_account_names_redacted": signed.get("redaction", {}).get("local_account_names_redacted") if isinstance(signed.get("redaction"), dict) else None,
    }
    _provider_prebeta_compare_signed_source(source_redaction, signed_redaction, f"{location}.source.redaction", result)


def _validate_provider_prebeta_journey_result(
    root: Path,
    signed: dict[str, Any],
    journeys: list[str],
    artifacts: list[Any],
    steps: list[Any],
    location: str,
    result: ValidationResult,
) -> None:
    if signed.get("journey_id") != PROVIDER_PREBETA_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {PROVIDER_PREBETA_JOURNEY_ID!r}")
    if journeys != [PROVIDER_PREBETA_JOURNEY_ID]:
        result.error(location, f"provider-prebeta requirement journeys must equal [{PROVIDER_PREBETA_JOURNEY_ID!r}]")
    if signed.get("execution_mode") != PROVIDER_PREBETA_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {PROVIDER_PREBETA_EXECUTION_MODE!r}")
    environment = signed.get("environment")
    if isinstance(environment, dict) and environment.get("class") != PROVIDER_PREBETA_EXECUTION_MODE:
        result.error(f"{location}.signed.environment.class", f"must equal {PROVIDER_PREBETA_EXECUTION_MODE!r}")
    requirement_ids = _string_list(signed.get("requirement_ids"), f"{location}.signed.requirement_ids", result, REQUIREMENT_ID_RE)
    expected_step_order = _provider_prebeta_step_order(requirement_ids, f"{location}.signed.requirement_ids", result)
    expected_step_ids = set(expected_step_order)

    observed_step_ids: set[str] = set()
    valid_step_count = 0
    for index, step in enumerate(steps):
        if not isinstance(step, dict) or not isinstance(step.get("id"), str):
            continue
        valid_step_count += 1
        step_id = step["id"]
        if step_id in observed_step_ids:
            result.error(f"{location}.signed.steps[{index}].id", f"duplicate provider-prebeta physical step {step_id!r}")
        observed_step_ids.add(step_id)
    missing_steps = expected_step_ids - observed_step_ids
    unexpected_steps = observed_step_ids - expected_step_ids
    if missing_steps:
        result.error(f"{location}.signed.steps", f"missing provider-prebeta physical steps: {sorted(missing_steps)}")
    if unexpected_steps:
        result.error(f"{location}.signed.steps", f"unexpected provider-prebeta physical steps: {sorted(unexpected_steps)}")
    if valid_step_count != len(expected_step_ids):
        result.error(f"{location}.signed.steps", f"must contain exactly {len(expected_step_ids)} provider-prebeta physical steps")

    valid_artifacts = [artifact for artifact in artifacts if isinstance(artifact, dict)]
    if len(valid_artifacts) != 1:
        result.error(f"{location}.signed.artifacts", "provider-prebeta journey-result must contain exactly one redacted evidence artifact")
    for index, artifact in enumerate(artifacts):
        if isinstance(artifact, dict):
            _validate_provider_prebeta_artifact(root, artifact, signed, f"{location}.signed.artifacts[{index}]", result)


def _validate_buyer_paid_path_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    steps: list[Any],
    location: str,
    result: ValidationResult,
) -> None:
    if signed.get("journey_id") != BUYER_PAID_PATH_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {BUYER_PAID_PATH_JOURNEY_ID!r}")
    if BUYER_PAID_PATH_JOURNEY_ID not in journeys:
        result.error(location, f"paid-path requirement journeys must include {BUYER_PAID_PATH_JOURNEY_ID!r}")
    if signed.get("execution_mode") != BUYER_PAID_PATH_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {BUYER_PAID_PATH_EXECUTION_MODE!r}")

    observations = signed.get("observations")
    if _expect_object(observations, f"{location}.signed.observations", result):
        required_obs = {
            "settlement_mode",
            "enforce_activated",
            "payout_ready_mutated",
            "production_side_effects",
            "buyer_receipt_retrieval_exposed",
            "isolated_environment",
            "raw_prompt_output_redacted",
            "bearer_tokens_redacted",
        }
        _expect_keys(observations, required_obs, required_obs, f"{location}.signed.observations", result)
        if observations.get("settlement_mode") != "observe":
            result.error(f"{location}.signed.observations.settlement_mode", "must equal 'observe'")
        for field_name in (
            "enforce_activated",
            "payout_ready_mutated",
            "production_side_effects",
        ):
            if observations.get(field_name) is not False:
                result.error(f"{location}.signed.observations.{field_name}", "must be false")
        for field_name in (
            "isolated_environment",
            "raw_prompt_output_redacted",
            "bearer_tokens_redacted",
        ):
            if observations.get(field_name) is not True:
                result.error(f"{location}.signed.observations.{field_name}", "must be true")
        retrieval_exposed = observations.get("buyer_receipt_retrieval_exposed")
        if not isinstance(retrieval_exposed, bool):
            result.error(f"{location}.signed.observations.buyer_receipt_retrieval_exposed", "must be a boolean")
    else:
        retrieval_exposed = False

    identity = signed.get("candidate_identity")
    if _expect_object(identity, f"{location}.signed.candidate_identity", result):
        required_identity = {
            "gateway_base_url_sha256",
            "coordinator_config_sha256",
            "rate_card_sha256",
            "rate_card_version",
            "rate_card_matched_key",
            "signed_catalog_id",
            "signed_catalog_key_id",
            "autotune_catalog_version",
            "autotune_catalog_sha256",
            "verified_model_sha256",
        }
        _expect_keys(identity, required_identity, required_identity, f"{location}.signed.candidate_identity", result)
        for field_name in (
            "gateway_base_url_sha256",
            "coordinator_config_sha256",
            "rate_card_sha256",
            "autotune_catalog_sha256",
            "verified_model_sha256",
        ):
            value = identity.get(field_name)
            if not isinstance(value, str) or not SHA256_HEX_RE.fullmatch(value):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a 64-char hex fingerprint")
        for field_name in (
            "rate_card_version",
            "rate_card_matched_key",
            "signed_catalog_id",
            "signed_catalog_key_id",
            "autotune_catalog_version",
        ):
            if not isinstance(identity.get(field_name), str) or not identity.get(field_name):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a non-empty string")

    signed_requirement_ids = signed.get("requirement_ids")
    if not isinstance(signed_requirement_ids, list) or not all(isinstance(item, str) for item in signed_requirement_ids):
        result.error(f"{location}.signed.requirement_ids", "must be an array of requirement IDs")
        signed_requirement_ids = []
    allowed = set(BUYER_PAID_PATH_PROMOTABLE_REQUIREMENT_IDS)
    if retrieval_exposed is True:
        allowed |= BUYER_PAID_PATH_CONDITIONAL_REQUIREMENT_IDS
    unexpected = [item for item in signed_requirement_ids if item not in allowed]
    if unexpected:
        result.error(
            f"{location}.signed.requirement_ids",
            "paid-path journey-result cannot promote "
            + ", ".join(sorted(unexpected)),
        )
    if requirement_id not in allowed:
        result.error(
            f"{location}.signed.requirement_ids",
            f"paid-path journey-result cannot promote {requirement_id}",
        )
    elif requirement_id not in signed_requirement_ids:
        result.error(
            f"{location}.signed.requirement_ids",
            f"must include the requirement being promoted: {requirement_id}",
        )

    observed_step_ids: set[str] = set()
    valid_step_count = 0
    for index, step in enumerate(steps):
        if not isinstance(step, dict) or not isinstance(step.get("id"), str):
            continue
        valid_step_count += 1
        step_id = step["id"]
        if step_id in observed_step_ids:
            result.error(f"{location}.signed.steps[{index}].id", f"duplicate paid-path physical step {step_id!r}")
        observed_step_ids.add(step_id)
    missing_steps = BUYER_PAID_PATH_STEP_IDS - observed_step_ids
    unexpected_steps = observed_step_ids - BUYER_PAID_PATH_STEP_IDS
    if missing_steps:
        result.error(f"{location}.signed.steps", f"missing paid-path physical steps: {sorted(missing_steps)}")
    if unexpected_steps:
        result.error(f"{location}.signed.steps", f"unexpected paid-path physical steps: {sorted(unexpected_steps)}")
    if valid_step_count != len(BUYER_PAID_PATH_STEP_IDS):
        result.error(
            f"{location}.signed.steps",
            f"must contain exactly {len(BUYER_PAID_PATH_STEP_IDS)} paid-path physical steps",
        )


def _validate_named_journey_steps(
    steps: list[Any],
    expected_ids: set[str],
    location: str,
    result: ValidationResult,
    label: str,
) -> None:
    observed_step_ids: set[str] = set()
    valid_step_count = 0
    for index, step in enumerate(steps):
        if not isinstance(step, dict) or not isinstance(step.get("id"), str):
            continue
        valid_step_count += 1
        step_id = step["id"]
        if step_id in observed_step_ids:
            result.error(f"{location}.signed.steps[{index}].id", f"duplicate {label} physical step {step_id!r}")
        observed_step_ids.add(step_id)
    missing_steps = expected_ids - observed_step_ids
    unexpected_steps = observed_step_ids - expected_ids
    if missing_steps:
        result.error(f"{location}.signed.steps", f"missing {label} physical steps: {sorted(missing_steps)}")
    if unexpected_steps:
        result.error(f"{location}.signed.steps", f"unexpected {label} physical steps: {sorted(unexpected_steps)}")
    if valid_step_count != len(expected_ids):
        result.error(
            f"{location}.signed.steps",
            f"must contain exactly {len(expected_ids)} {label} physical steps",
        )


def _validate_buyer_crash_recovery_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    steps: list[Any],
    location: str,
    result: ValidationResult,
) -> None:
    if signed.get("journey_id") != BUYER_CRASH_RECOVERY_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {BUYER_CRASH_RECOVERY_JOURNEY_ID!r}")
    if BUYER_CRASH_RECOVERY_JOURNEY_ID not in journeys:
        result.error(location, f"crash-recovery requirement journeys must include {BUYER_CRASH_RECOVERY_JOURNEY_ID!r}")
    if signed.get("execution_mode") != BUYER_CRASH_RECOVERY_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {BUYER_CRASH_RECOVERY_EXECUTION_MODE!r}")
    observations = signed.get("observations")
    if _expect_object(observations, f"{location}.signed.observations", result):
        required_obs = {
            "settlement_mode",
            "job_enabled",
            "payout_ready_mutated",
            "production_side_effects",
            "isolated_environment",
            "identity_fallback_recovered",
            "orphan_quarantined",
            "idempotent_rescan",
            "recovery_source",
            "production_pearl",
        }
        for field_name in required_obs:
            if field_name not in observations:
                result.error(f"{location}.signed.observations.{field_name}", "is required")
        if observations.get("settlement_mode") != "observe":
            result.error(f"{location}.signed.observations.settlement_mode", "must equal 'observe'")
        if observations.get("job_enabled") is not False:
            result.error(f"{location}.signed.observations.job_enabled", "must be false")
        if observations.get("payout_ready_mutated") is not False:
            result.error(f"{location}.signed.observations.payout_ready_mutated", "must be false")
        if observations.get("production_side_effects") is not False:
            result.error(f"{location}.signed.observations.production_side_effects", "must be false")
        if observations.get("production_pearl") is not False:
            result.error(f"{location}.signed.observations.production_pearl", "must be false")
        if observations.get("isolated_environment") is not True:
            result.error(f"{location}.signed.observations.isolated_environment", "must be true")
        if observations.get("identity_fallback_recovered") is not True:
            result.error(f"{location}.signed.observations.identity_fallback_recovered", "must be true")
        if observations.get("orphan_quarantined") is not True:
            result.error(f"{location}.signed.observations.orphan_quarantined", "must be true")
        if observations.get("idempotent_rescan") is not True:
            result.error(f"{location}.signed.observations.idempotent_rescan", "must be true")
        if observations.get("recovery_source") != "startup_scan":
            result.error(f"{location}.signed.observations.recovery_source", "must equal 'startup_scan'")
    signed_requirement_ids = signed.get("requirement_ids")
    if not isinstance(signed_requirement_ids, list) or requirement_id not in signed_requirement_ids:
        result.error(f"{location}.signed.requirement_ids", f"must include the requirement being promoted: {requirement_id}")
    unexpected = [
        item
        for item in (signed_requirement_ids or [])
        if isinstance(item, str) and item not in BUYER_CRASH_RECOVERY_PROMOTABLE_REQUIREMENT_IDS
    ]
    if unexpected:
        result.error(
            f"{location}.signed.requirement_ids",
            "crash-recovery journey-result cannot promote " + ", ".join(sorted(unexpected)),
        )
    if requirement_id not in BUYER_CRASH_RECOVERY_PROMOTABLE_REQUIREMENT_IDS:
        result.error(f"{location}.signed.requirement_ids", f"crash-recovery journey-result cannot promote {requirement_id}")
    _validate_named_journey_steps(steps, BUYER_CRASH_RECOVERY_STEP_IDS, location, result, "crash-recovery")


def _validate_buyer_enforce_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    steps: list[Any],
    location: str,
    result: ValidationResult,
) -> None:
    if signed.get("journey_id") != BUYER_ENFORCE_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {BUYER_ENFORCE_JOURNEY_ID!r}")
    if BUYER_ENFORCE_JOURNEY_ID not in journeys:
        result.error(location, f"enforce requirement journeys must include {BUYER_ENFORCE_JOURNEY_ID!r}")
    if signed.get("execution_mode") != BUYER_ENFORCE_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {BUYER_ENFORCE_EXECUTION_MODE!r}")
    observations = signed.get("observations")
    if _expect_object(observations, f"{location}.signed.observations", result):
        required_obs = {
            "settlement_mode_start",
            "enforce_activated",
            "job_enabled",
            "payout_ready_mutated",
            "production_side_effects",
            "production_pearl",
            "isolated_environment",
            "raw_prompt_output_redacted",
        }
        for field_name in required_obs:
            if field_name not in observations:
                result.error(f"{location}.signed.observations.{field_name}", "is required")
        if observations.get("settlement_mode_start") != "enforce":
            result.error(f"{location}.signed.observations.settlement_mode_start", "must equal 'enforce'")
        if observations.get("enforce_activated") is not True:
            result.error(f"{location}.signed.observations.enforce_activated", "must be true")
        if observations.get("job_enabled") is not False:
            result.error(f"{location}.signed.observations.job_enabled", "must be false")
        for field_name in ("payout_ready_mutated", "production_side_effects", "production_pearl"):
            if observations.get(field_name) is not False:
                result.error(f"{location}.signed.observations.{field_name}", "must be false")
        for field_name in ("isolated_environment", "raw_prompt_output_redacted"):
            if observations.get(field_name) is not True:
                result.error(f"{location}.signed.observations.{field_name}", "must be true")
    signed_requirement_ids = signed.get("requirement_ids")
    if not isinstance(signed_requirement_ids, list) or requirement_id not in signed_requirement_ids:
        result.error(f"{location}.signed.requirement_ids", f"must include the requirement being promoted: {requirement_id}")
    unexpected = [
        item
        for item in (signed_requirement_ids or [])
        if isinstance(item, str) and item not in BUYER_ENFORCE_PROMOTABLE_REQUIREMENT_IDS
    ]
    if unexpected:
        result.error(
            f"{location}.signed.requirement_ids",
            "enforce journey-result cannot promote " + ", ".join(sorted(unexpected)),
        )
    if requirement_id not in BUYER_ENFORCE_PROMOTABLE_REQUIREMENT_IDS:
        result.error(f"{location}.signed.requirement_ids", f"enforce journey-result cannot promote {requirement_id}")
    _validate_named_journey_steps(steps, BUYER_ENFORCE_STEP_IDS, location, result, "enforce")


def _validate_trusted_pool_external_runtime_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    artifacts: list[Any],
    steps: list[Any],
    location: str,
    result: ValidationResult,
) -> None:
    label = "trusted-pool external-runtime"
    if signed.get("journey_id") != TRUSTED_POOL_EXTERNAL_RUNTIME_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {TRUSTED_POOL_EXTERNAL_RUNTIME_JOURNEY_ID!r}")
    if TRUSTED_POOL_EXTERNAL_RUNTIME_JOURNEY_ID not in journeys:
        result.error(location, f"{label} requirement journeys must include {TRUSTED_POOL_EXTERNAL_RUNTIME_JOURNEY_ID!r}")
    if signed.get("execution_mode") != TRUSTED_POOL_EXTERNAL_RUNTIME_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {TRUSTED_POOL_EXTERNAL_RUNTIME_EXECUTION_MODE!r}")
    environment = signed.get("environment")
    if isinstance(environment, dict) and environment.get("class") != TRUSTED_POOL_EXTERNAL_RUNTIME_EXECUTION_MODE:
        result.error(f"{location}.signed.environment.class", f"must equal {TRUSTED_POOL_EXTERNAL_RUNTIME_EXECUTION_MODE!r}")

    observations = signed.get("observations")
    if _expect_object(observations, f"{location}.signed.observations", result):
        _expect_keys(
            observations,
            TRUSTED_POOL_EXTERNAL_RUNTIME_OBSERVATION_KEYS,
            TRUSTED_POOL_EXTERNAL_RUNTIME_OBSERVATION_KEYS,
            f"{location}.signed.observations",
            result,
        )
        for field_name, expected in TRUSTED_POOL_EXTERNAL_RUNTIME_FIXED_OBSERVATIONS.items():
            value = observations.get(field_name)
            if value != expected or type(value) is not type(expected):
                result.error(f"{location}.signed.observations.{field_name}", f"must equal {expected!r}")
        if not isinstance(observations.get("buyer_visible_usage_equals_debit"), bool):
            result.error(f"{location}.signed.observations.buyer_visible_usage_equals_debit", "must be a boolean")

    identity = signed.get("candidate_identity")
    if _expect_object(identity, f"{location}.signed.candidate_identity", result):
        _expect_keys(
            identity,
            TRUSTED_POOL_EXTERNAL_RUNTIME_CANDIDATE_IDENTITY_KEYS,
            TRUSTED_POOL_EXTERNAL_RUNTIME_CANDIDATE_IDENTITY_KEYS,
            f"{location}.signed.candidate_identity",
            result,
        )
        for field_name in ("member_cli_sha256", "gguf_sha256", "manifest_core_digest", "fingerprint_salt", "buyer_account_fingerprint"):
            value = identity.get(field_name)
            if not isinstance(value, str) or not SHA256_HEX_RE.fullmatch(value):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a 64-char hex fingerprint")
        for field_name in ("coordinator_version", "accepted_id", "llama_server_build", "gguf_artifact_id", "model_id", "pool_id"):
            if not isinstance(identity.get(field_name), str) or not identity.get(field_name):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a non-empty string")
        if identity.get("runtime_source") != "llamacpp_loopback":
            result.error(f"{location}.signed.candidate_identity.runtime_source", "must equal 'llamacpp_loopback'")
        version = identity.get("manifest_version")
        if isinstance(version, bool) or not isinstance(version, int) or version < 1:
            result.error(f"{location}.signed.candidate_identity.manifest_version", "must be a positive integer")

    for index, artifact in enumerate(artifacts):
        if isinstance(artifact, dict) and artifact.get("id") != TRUSTED_POOL_EXTERNAL_RUNTIME_ARTIFACT_ID:
            result.error(f"{location}.signed.artifacts[{index}].id", f"must equal {TRUSTED_POOL_EXTERNAL_RUNTIME_ARTIFACT_ID!r}")
    if len([artifact for artifact in artifacts if isinstance(artifact, dict)]) != 1:
        result.error(f"{location}.signed.artifacts", f"{label} journey-result must contain exactly one redacted evidence artifact")
    for index, step in enumerate(steps):
        if isinstance(step, dict) and step.get("artifacts") != [TRUSTED_POOL_EXTERNAL_RUNTIME_ARTIFACT_ID]:
            result.error(
                f"{location}.signed.steps[{index}].artifacts",
                f"must equal [{TRUSTED_POOL_EXTERNAL_RUNTIME_ARTIFACT_ID!r}]",
            )

    signed_requirement_ids = signed.get("requirement_ids")
    if not isinstance(signed_requirement_ids, list) or requirement_id not in signed_requirement_ids:
        result.error(f"{location}.signed.requirement_ids", f"must include the requirement being promoted: {requirement_id}")
    unexpected = [
        item
        for item in (signed_requirement_ids if isinstance(signed_requirement_ids, list) else [])
        if not isinstance(item, str) or item not in TRUSTED_POOL_EXTERNAL_RUNTIME_PROMOTABLE_REQUIREMENT_IDS
    ]
    if unexpected:
        result.error(
            f"{location}.signed.requirement_ids",
            f"{label} journey-result cannot promote " + ", ".join(sorted(str(item) for item in unexpected)),
        )
    if requirement_id not in TRUSTED_POOL_EXTERNAL_RUNTIME_PROMOTABLE_REQUIREMENT_IDS:
        result.error(f"{location}.signed.requirement_ids", f"{label} journey-result cannot promote {requirement_id}")
    _validate_named_journey_steps(steps, TRUSTED_POOL_EXTERNAL_RUNTIME_STEP_IDS, location, result, label)
    ordered_step_ids = [step.get("id") for step in steps if isinstance(step, dict)]
    if ordered_step_ids != list(TRUSTED_POOL_EXTERNAL_RUNTIME_STEP_ID_ORDER):
        result.error(
            f"{location}.signed.steps",
            f"{label} physical steps must be ordered as {list(TRUSTED_POOL_EXTERNAL_RUNTIME_STEP_ID_ORDER)}",
        )


def _revalidate_trusted_pool_model_evidence(
    root: Path, artifacts: list[Any], location: str, result: ValidationResult, requirement_id: str | None = None
) -> None:
    """Promotion-time revalidation: the committed redacted evidence a signed
    trusted-pool model result names must still pass the journey's full
    semantic validator (closed schema, cross-record joins, derived result)."""
    import contextlib
    import importlib.util
    import io

    for index, artifact in enumerate(artifacts):
        if not isinstance(artifact, dict) or not isinstance(artifact.get("source"), str):
            continue
        path = root / artifact["source"]
        if path.is_symlink() or not path.is_file():
            result.error(f"{location}.signed.artifacts[{index}].source", "redacted evidence must be committed")
            continue
        payload = path.read_bytes()
        if hashlib.sha256(payload).hexdigest() != artifact.get("sha256"):
            result.error(f"{location}.signed.artifacts[{index}].sha256", "must equal the committed redacted evidence")
            continue
        builder_path = Path(__file__).resolve().with_name("build-trusted-pool-model-journey-result.py")
        spec = importlib.util.spec_from_file_location("trusted_pool_model_builder_for_governance", builder_path)
        if spec is None or spec.loader is None:
            result.error(location, "trusted-pool model evidence validator is unavailable")
            continue
        stderr = io.StringIO()
        scripts_dir = str(builder_path.parent)
        inserted = scripts_dir not in sys.path
        if inserted:
            sys.path.insert(0, scripts_dir)
        try:
            with contextlib.redirect_stderr(stderr):
                builder = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(builder)
                builder.validate_committed_evidence(payload, requirement_id)
        except SystemExit:
            result.error(f"{location}.signed.artifacts[{index}]", "redacted evidence fails the journey validator: " + stderr.getvalue().strip())
        finally:
            if inserted:
                sys.path.remove(scripts_dir)


def _validate_trusted_pool_model_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    artifacts: list[Any],
    steps: list[Any],
    location: str,
    result: ValidationResult,
    *,
    root: Path | None = None,
) -> None:
    label = "trusted-pool model"
    if signed.get("journey_id") != TRUSTED_POOL_MODEL_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {TRUSTED_POOL_MODEL_JOURNEY_ID!r}")
    if TRUSTED_POOL_MODEL_JOURNEY_ID not in journeys:
        result.error(location, f"{label} requirement journeys must include {TRUSTED_POOL_MODEL_JOURNEY_ID!r}")
    if signed.get("execution_mode") != TRUSTED_POOL_MODEL_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {TRUSTED_POOL_MODEL_EXECUTION_MODE!r}")
    environment = signed.get("environment")
    if isinstance(environment, dict) and environment.get("class") != TRUSTED_POOL_MODEL_EXECUTION_MODE:
        result.error(f"{location}.signed.environment.class", f"must equal {TRUSTED_POOL_MODEL_EXECUTION_MODE!r}")

    observations = signed.get("observations")
    if _expect_object(observations, f"{location}.signed.observations", result):
        _expect_keys(
            observations,
            TRUSTED_POOL_MODEL_OBSERVATION_KEYS,
            TRUSTED_POOL_MODEL_OBSERVATION_KEYS,
            f"{location}.signed.observations",
            result,
        )
        for field_name, expected in TRUSTED_POOL_MODEL_FIXED_OBSERVATIONS.items():
            value = observations.get(field_name)
            if value != expected or type(value) is not type(expected):
                result.error(f"{location}.signed.observations.{field_name}", f"must equal {expected!r}")
        if not isinstance(observations.get("buyer_visible_usage_equals_debit"), bool):
            result.error(f"{location}.signed.observations.buyer_visible_usage_equals_debit", "must be a boolean")

    identity = signed.get("candidate_identity")
    if _expect_object(identity, f"{location}.signed.candidate_identity", result):
        _expect_keys(
            identity,
            TRUSTED_POOL_MODEL_CANDIDATE_IDENTITY_KEYS,
            TRUSTED_POOL_MODEL_CANDIDATE_IDENTITY_KEYS,
            f"{location}.signed.candidate_identity",
            result,
        )
        for field_name in TRUSTED_POOL_MODEL_SHA256_IDENTITY_KEYS:
            value = identity.get(field_name)
            if not isinstance(value, str) or not SHA256_HEX_RE.fullmatch(value):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a 64-char hex fingerprint")
        for field_name in ("coordinator_version", "accepted_id", "llama_server_build", "pool_id"):
            if not isinstance(identity.get(field_name), str) or not identity.get(field_name):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a non-empty string")
        pool_id = identity.get("pool_id")
        for field_name in ("native_pool_model_id", "gguf_pool_model_id"):
            value = identity.get(field_name)
            if not isinstance(value, str) or not isinstance(pool_id, str) or not value.startswith(f"pool/{pool_id}/"):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a pool/<pool_id>/<slug> id of the journey pool")
        version = identity.get("manifest_version")
        if isinstance(version, bool) or not isinstance(version, int) or version < 1:
            result.error(f"{location}.signed.candidate_identity.manifest_version", "must be a positive integer")

    for index, artifact in enumerate(artifacts):
        if isinstance(artifact, dict) and artifact.get("id") != TRUSTED_POOL_MODEL_ARTIFACT_ID:
            result.error(f"{location}.signed.artifacts[{index}].id", f"must equal {TRUSTED_POOL_MODEL_ARTIFACT_ID!r}")
    if len([artifact for artifact in artifacts if isinstance(artifact, dict)]) != 1:
        result.error(f"{location}.signed.artifacts", f"{label} journey-result must contain exactly one redacted evidence artifact")
    for index, step in enumerate(steps):
        if isinstance(step, dict) and step.get("artifacts") != [TRUSTED_POOL_MODEL_ARTIFACT_ID]:
            result.error(f"{location}.signed.steps[{index}].artifacts", f"must equal [{TRUSTED_POOL_MODEL_ARTIFACT_ID!r}]")

    signed_requirement_ids = signed.get("requirement_ids")
    if not isinstance(signed_requirement_ids, list) or requirement_id not in signed_requirement_ids:
        result.error(f"{location}.signed.requirement_ids", f"must include the requirement being promoted: {requirement_id}")
    unexpected = [
        item
        for item in (signed_requirement_ids if isinstance(signed_requirement_ids, list) else [])
        if not isinstance(item, str) or item not in TRUSTED_POOL_MODEL_PROMOTABLE_REQUIREMENT_IDS
    ]
    if unexpected:
        result.error(
            f"{location}.signed.requirement_ids",
            f"{label} journey-result cannot promote " + ", ".join(sorted(str(item) for item in unexpected)),
        )
    if requirement_id not in TRUSTED_POOL_MODEL_PROMOTABLE_REQUIREMENT_IDS:
        result.error(f"{location}.signed.requirement_ids", f"{label} journey-result cannot promote {requirement_id}")
    _validate_named_journey_steps(steps, TRUSTED_POOL_MODEL_STEP_IDS, location, result, label)
    ordered_step_ids = [step.get("id") for step in steps if isinstance(step, dict)]
    if ordered_step_ids != list(TRUSTED_POOL_MODEL_STEP_ID_ORDER):
        result.error(
            f"{location}.signed.steps",
            f"{label} physical steps must be ordered as {list(TRUSTED_POOL_MODEL_STEP_ID_ORDER)}",
        )
    if root is not None:
        _revalidate_trusted_pool_model_evidence(root, artifacts, location, result, requirement_id)


def _validate_trusted_pool_layer2_no_overclaim_text(value: Any, location: str, result: ValidationResult) -> None:
    if isinstance(value, str) and TRUSTED_POOL_LAYER2_FORBIDDEN_OVERCLAIM_RE.search(value):
        result.error(location, "must not claim Privacy Pool unlinkability, coordinator blindness, or provider/operator blindness")


def _validate_trusted_pool_layer2_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    artifacts: list[Any],
    steps: list[Any],
    location: str,
    result: ValidationResult,
) -> None:
    if signed.get("journey_id") != TRUSTED_POOL_LAYER2_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {TRUSTED_POOL_LAYER2_JOURNEY_ID!r}")
    if TRUSTED_POOL_LAYER2_JOURNEY_ID not in journeys:
        result.error(location, f"trusted-pool Layer 2 requirement journeys must include {TRUSTED_POOL_LAYER2_JOURNEY_ID!r}")
    if signed.get("execution_mode") != TRUSTED_POOL_LAYER2_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {TRUSTED_POOL_LAYER2_EXECUTION_MODE!r}")

    run_result = signed.get("result")
    if isinstance(run_result, dict):
        _validate_trusted_pool_layer2_no_overclaim_text(
            run_result.get("summary"),
            f"{location}.signed.result.summary",
            result,
        )

    valid_artifacts = [artifact for artifact in artifacts if isinstance(artifact, dict)]
    if len(valid_artifacts) != 1:
        result.error(f"{location}.signed.artifacts", "trusted-pool Layer 2 journey-result must contain exactly one redacted evidence artifact")
    for index, artifact in enumerate(artifacts):
        if not isinstance(artifact, dict):
            continue
        artifact_id = artifact.get("id")
        source = artifact.get("source")
        if artifact_id != TRUSTED_POOL_LAYER2_ARTIFACT_ID:
            result.error(f"{location}.signed.artifacts[{index}].id", f"must equal {TRUSTED_POOL_LAYER2_ARTIFACT_ID!r}")
        if not isinstance(source, str) or not source.startswith("journeys/evidence/trusted-pool-layer2-") or not source.endswith(".redacted.json"):
            result.error(
                f"{location}.signed.artifacts[{index}].source",
                "must match journeys/evidence/trusted-pool-layer2-*.redacted.json",
            )

    for index, step in enumerate(steps):
        if not isinstance(step, dict):
            continue
        _validate_trusted_pool_layer2_no_overclaim_text(
            step.get("assertion"),
            f"{location}.signed.steps[{index}].assertion",
            result,
        )
        if step.get("artifacts") != [TRUSTED_POOL_LAYER2_ARTIFACT_ID]:
            result.error(
                f"{location}.signed.steps[{index}].artifacts",
                f"must equal [{TRUSTED_POOL_LAYER2_ARTIFACT_ID!r}]",
            )

    observations = signed.get("observations")
    if _expect_object(observations, f"{location}.signed.observations", result):
        true_fields = {
            "isolated_environment",
            "raw_prompt_output_redacted",
            "successful_pooled_request",
            "pool_required_fail_closed",
            "pool_id_bound_to_route_snapshot",
            "pool_selection_authorized",
            "tenant_isolation_fail_closed_after_generation_bump",
        }
        false_fields = {
            "production_side_effects",
            "global_fallback_observed",
            "unauthorized_pool_oracle_observed",
            "coordinator_plaintext_privacy_claimed",
            "provider_operator_blindness_claimed",
            "payout_ready_mutated",
        }
        required_obs = true_fields | false_fields
        _expect_keys(
            observations,
            required_obs,
            required_obs,
            f"{location}.signed.observations",
            result,
        )
        for field_name in sorted(required_obs):
            if field_name not in observations:
                result.error(f"{location}.signed.observations.{field_name}", "is required")
        for field_name in sorted(true_fields):
            if observations.get(field_name) is not True:
                result.error(f"{location}.signed.observations.{field_name}", "must be true")
        for field_name in sorted(false_fields):
            if observations.get(field_name) is not False:
                result.error(f"{location}.signed.observations.{field_name}", "must be false")

    identity = signed.get("candidate_identity")
    if _expect_object(identity, f"{location}.signed.candidate_identity", result):
        fingerprint_fields = {
            "manifest_core_digest",
            "route_snapshot_digest",
            "gateway_config_sha256",
            "coordinator_config_sha256",
            "provider_identity_fingerprint",
            "buyer_credential_fingerprint",
        }
        string_fields = {"pool_id", "manifest_version", "pool_generation"}
        required_identity = fingerprint_fields | string_fields
        _expect_keys(identity, required_identity, required_identity, f"{location}.signed.candidate_identity", result)
        for field_name in sorted(fingerprint_fields):
            value = identity.get(field_name)
            if not isinstance(value, str) or not SHA256_HEX_RE.fullmatch(value):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a 64-char hex fingerprint")
        for field_name in sorted(string_fields):
            if not isinstance(identity.get(field_name), str) or not identity.get(field_name):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a non-empty string")

    signed_requirement_ids = signed.get("requirement_ids")
    if not isinstance(signed_requirement_ids, list) or requirement_id not in signed_requirement_ids:
        result.error(f"{location}.signed.requirement_ids", f"must include the requirement being promoted: {requirement_id}")
    unexpected = [
        item
        for item in (signed_requirement_ids or [])
        if isinstance(item, str) and item not in TRUSTED_POOL_LAYER2_EVIDENCE_REQUIREMENT_IDS
    ]
    if unexpected:
        result.error(
            f"{location}.signed.requirement_ids",
            "trusted-pool Layer 2 journey-result cannot promote " + ", ".join(sorted(unexpected)),
        )
    if requirement_id not in TRUSTED_POOL_LAYER2_EVIDENCE_REQUIREMENT_IDS:
        result.error(f"{location}.signed.requirement_ids", f"trusted-pool Layer 2 journey-result cannot promote {requirement_id}")
    _validate_named_journey_steps(steps, TRUSTED_POOL_LAYER2_STEP_IDS, location, result, "trusted-pool Layer 2")
    ordered_step_ids = [step.get("id") for step in steps if isinstance(step, dict) and isinstance(step.get("id"), str)]
    if ordered_step_ids != list(TRUSTED_POOL_LAYER2_STEP_ID_ORDER):
        result.error(
            f"{location}.signed.steps",
            f"trusted-pool Layer 2 physical steps must be ordered as {list(TRUSTED_POOL_LAYER2_STEP_ID_ORDER)}",
        )


def _validate_trusted_pool_creator_mvp_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    artifacts: list[Any],
    steps: list[Any],
    location: str,
    result: ValidationResult,
) -> None:
    if signed.get("journey_id") != TRUSTED_POOL_CREATOR_MVP_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {TRUSTED_POOL_CREATOR_MVP_JOURNEY_ID!r}")
    if TRUSTED_POOL_CREATOR_MVP_JOURNEY_ID not in journeys:
        result.error(location, f"trusted-pool creator MVP requirement journeys must include {TRUSTED_POOL_CREATOR_MVP_JOURNEY_ID!r}")
    if signed.get("execution_mode") != TRUSTED_POOL_CREATOR_MVP_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {TRUSTED_POOL_CREATOR_MVP_EXECUTION_MODE!r}")
    captured_at = _datetime_z(signed.get("captured_at"), f"{location}.signed.captured_at", result)
    expires_at = _date(signed.get("expires_at"), f"{location}.signed.expires_at", result)
    if captured_at is not None and expires_at is not None and expires_at < captured_at.date():
        result.error(
            f"{location}.signed.expires_at",
            "must not be before the UTC calendar date of captured_at",
        )
    run_id = signed.get("run_id")
    if isinstance(run_id, bool) or not isinstance(run_id, int) or run_id < 1:
        result.error(f"{location}.signed.run_id", "must be a positive integer")

    run_result = signed.get("result")
    if isinstance(run_result, dict):
        _validate_trusted_pool_layer2_no_overclaim_text(
            run_result.get("summary"),
            f"{location}.signed.result.summary",
            result,
        )

    valid_artifacts = [artifact for artifact in artifacts if isinstance(artifact, dict)]
    if len(valid_artifacts) != 1:
        result.error(f"{location}.signed.artifacts", "trusted-pool creator MVP journey-result must contain exactly one redacted evidence artifact")
    for index, artifact in enumerate(artifacts):
        if not isinstance(artifact, dict):
            continue
        artifact_id = artifact.get("id")
        source = artifact.get("source")
        if artifact_id != TRUSTED_POOL_CREATOR_MVP_ARTIFACT_ID:
            result.error(f"{location}.signed.artifacts[{index}].id", f"must equal {TRUSTED_POOL_CREATOR_MVP_ARTIFACT_ID!r}")
        if not isinstance(source, str) or not source.startswith("journeys/evidence/trusted-pool-creator-mvp-") or not source.endswith(".redacted.json"):
            result.error(
                f"{location}.signed.artifacts[{index}].source",
                "must match journeys/evidence/trusted-pool-creator-mvp-*.redacted.json",
            )

    for index, step in enumerate(steps):
        if not isinstance(step, dict):
            continue
        _validate_trusted_pool_layer2_no_overclaim_text(
            step.get("assertion"),
            f"{location}.signed.steps[{index}].assertion",
            result,
        )
        if step.get("artifacts") != [TRUSTED_POOL_CREATOR_MVP_ARTIFACT_ID]:
            result.error(
                f"{location}.signed.steps[{index}].artifacts",
                f"must equal [{TRUSTED_POOL_CREATOR_MVP_ARTIFACT_ID!r}]",
            )

    observations = signed.get("observations")
    if _expect_object(observations, f"{location}.signed.observations", result):
        freeze_fields = {
            "creator_suspension_root_compromise_freeze_verified",
            "descendant_signer_rejection_verified",
        }
        delegation_fields = {
            "delegation_revocation_verified",
        }
        oracle_fields = {
            "pool_existence_oracle_within_threshold",
        }
        true_fields = {
            "approved_creator_record_bound",
            "buyer_authorization_enforced",
            "candidate_manifest_accepted",
            "creator_admin_authorized_only",
            "emergency_pause_exercised",
            "fail_closed_no_global_fallback",
            "isolated_environment",
            "no_duplicate_settlement",
            "no_private_key_upload",
            "no_raw_prompt_output_artifact",
            "raw_prompt_output_redacted",
            "restart_reconstruction_verified",
            "root_registration_replay_checked",
            "settlement_labels_bound",
            "successful_pooled_request",
        }
        false_fields = {
            "coordinator_blind_claimed",
            "global_fallback_observed",
            "payout_ready_mutated",
            "privacy_pool_claimed",
            "production_side_effects",
            "public_announcement_without_reviewed_artifact_observed",
            "unrestricted_creator_admin_observed",
        }
        required_obs = true_fields | false_fields | freeze_fields | delegation_fields | oracle_fields
        _expect_keys(
            observations,
            required_obs,
            required_obs,
            f"{location}.signed.observations",
            result,
        )
        for field_name in sorted(required_obs):
            if field_name not in observations:
                result.error(f"{location}.signed.observations.{field_name}", "is required")
        for field_name in sorted(true_fields):
            if observations.get(field_name) is not True:
                result.error(f"{location}.signed.observations.{field_name}", "must be true")
        for field_name in sorted(false_fields):
            if observations.get(field_name) is not False:
                result.error(f"{location}.signed.observations.{field_name}", "must be false")
        freeze_values = [observations.get(field_name) for field_name in sorted(freeze_fields)]
        if freeze_values not in ([True, True], [False, False]):
            result.error(
                f"{location}.signed.observations",
                "freeze observations must both be true for new captures or both false for the committed pre-freeze candidate envelope",
            )
        delegation_value = observations.get("delegation_revocation_verified")
        if delegation_value not in (True, False):
            result.error(f"{location}.signed.observations.delegation_revocation_verified", "must be true or false")
        oracle_value = observations.get("pool_existence_oracle_within_threshold")
        if oracle_value not in (True, False):
            result.error(f"{location}.signed.observations.pool_existence_oracle_within_threshold", "must be true or false")
        if oracle_value is True:
            timing = signed.get("pool_rejection_timing")
            if _expect_object(timing, f"{location}.signed.pool_rejection_timing", result):
                for field_name in (
                    "floor_ms",
                    "method",
                    "sample_count_per_class",
                    "p95_delta_ms",
                    "p99_delta_ms",
                    "mann_whitney_p_value",
                    "statistical_test",
                ):
                    if field_name not in timing:
                        result.error(f"{location}.signed.pool_rejection_timing.{field_name}", "is required when pool_existence_oracle_within_threshold is true")
                classes = timing.get("classes_covered")
                if not isinstance(classes, list) or not classes:
                    result.error(f"{location}.signed.pool_rejection_timing.classes_covered", "must be a non-empty list when oracle is true")
                else:
                    required_classes = {"unknown", "unauthorized", "disabled"}
                    missing_classes = required_classes - {item for item in classes if isinstance(item, str)}
                    if missing_classes:
                        result.error(
                            f"{location}.signed.pool_rejection_timing.classes_covered",
                            f"must include {sorted(required_classes)} (missing {sorted(missing_classes)})",
                        )
                floor_ms = timing.get("floor_ms")
                if not isinstance(floor_ms, int) or isinstance(floor_ms, bool) or floor_ms < 50:
                    result.error(f"{location}.signed.pool_rejection_timing.floor_ms", "must be an integer >= 50")
                sample_count = timing.get("sample_count_per_class")
                if not isinstance(sample_count, int) or isinstance(sample_count, bool) or sample_count < 8:
                    result.error(f"{location}.signed.pool_rejection_timing.sample_count_per_class", "must be an integer >= 8")
                for field_name in ("p95_delta_ms", "p99_delta_ms", "mann_whitney_p_value"):
                    value = timing.get(field_name)
                    if not isinstance(value, (int, float)) or isinstance(value, bool):
                        result.error(f"{location}.signed.pool_rejection_timing.{field_name}", "must be a number")
                if isinstance(timing.get("p95_delta_ms"), (int, float)) and timing.get("p95_delta_ms") > 15:
                    result.error(f"{location}.signed.pool_rejection_timing.p95_delta_ms", "must be <= 15")
                if isinstance(timing.get("p99_delta_ms"), (int, float)) and timing.get("p99_delta_ms") > 25:
                    result.error(f"{location}.signed.pool_rejection_timing.p99_delta_ms", "must be <= 25")
                if isinstance(timing.get("mann_whitney_p_value"), (int, float)) and timing.get("mann_whitney_p_value") < 0.01:
                    result.error(f"{location}.signed.pool_rejection_timing.mann_whitney_p_value", "must be >= 0.01")
                if not isinstance(timing.get("method"), str) or not timing.get("method"):
                    result.error(f"{location}.signed.pool_rejection_timing.method", "must be a non-empty string")
                if not isinstance(timing.get("statistical_test"), str) or not timing.get("statistical_test"):
                    result.error(f"{location}.signed.pool_rejection_timing.statistical_test", "must be a non-empty string")
        elif "pool_rejection_timing" in signed and signed.get("pool_rejection_timing") is not None:
            result.error(
                f"{location}.signed.pool_rejection_timing",
                "must be omitted when pool_existence_oracle_within_threshold is false",
            )

    identity = signed.get("candidate_identity")
    if _expect_object(identity, f"{location}.signed.candidate_identity", result):
        fingerprint_fields = {
            "buyer_credential_fingerprint",
            "coordinator_config_sha256",
            "creator_account_fingerprint",
            "effective_config_digest",
            "artifact_set_sha256",
            "feature_flag_digest",
            "gateway_config_sha256",
            "governance_file_digest",
            "manifest_core_digest",
            "operation_ids_fingerprint",
            "provider_identity_fingerprint",
            "readiness_observations_fingerprint",
            "reviewed_distribution_artifact_digest",
            "root_issuer_fingerprint",
            "route_snapshot_digest",
        }
        integer_fields = {
            "clock_skew_allowance_seconds",
            "maximum_ttl_seconds",
        }
        string_fields = {
            "approval_record_id",
            "approval_record_version",
            "coordinator_build_id",
            "creator_agreement_id",
            "creator_agreement_expires_at",
            "creator_agreement_grace_ends_at",
            "creator_agreement_version",
            "environment_id",
            "gate_check_id",
            "gateway_build_id",
            "lifecycle_state",
            "manifest_version",
            "pool_generation",
            "pool_id",
            "pricing_schedule_id",
            "pricing_schedule_version",
            "provider_build_id",
            "verifier_challenge",
            "verifier_command",
            "verifier_result",
        }
        required_identity = fingerprint_fields | integer_fields | string_fields
        _expect_keys(identity, required_identity, required_identity, f"{location}.signed.candidate_identity", result)
        for field_name in sorted(fingerprint_fields):
            value = identity.get(field_name)
            if not isinstance(value, str) or not SHA256_HEX_RE.fullmatch(value):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a 64-char hex fingerprint")
        for field_name in sorted(integer_fields):
            value = identity.get(field_name)
            if not isinstance(value, int) or isinstance(value, bool):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be an integer")
        max_ttl = identity.get("maximum_ttl_seconds")
        if isinstance(max_ttl, int) and not isinstance(max_ttl, bool) and (max_ttl <= 0 or max_ttl > 86400):
            result.error(f"{location}.signed.candidate_identity.maximum_ttl_seconds", "must be between 1 and 86400")
        clock_skew = identity.get("clock_skew_allowance_seconds")
        if isinstance(clock_skew, int) and not isinstance(clock_skew, bool) and (clock_skew < 0 or clock_skew > 300):
            result.error(f"{location}.signed.candidate_identity.clock_skew_allowance_seconds", "must be between 0 and 300")
        for field_name in sorted(string_fields):
            if not isinstance(identity.get(field_name), str) or not identity.get(field_name):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a non-empty string")
        for field_name in ("creator_agreement_expires_at", "creator_agreement_grace_ends_at"):
            value = identity.get(field_name)
            if isinstance(value, str) and not DATETIME_Z_RE.fullmatch(value):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a UTC timestamp")
        if identity.get("verifier_result") != "pass":
            result.error(f"{location}.signed.candidate_identity.verifier_result", "must equal 'pass'")

    signed_requirement_ids = signed.get("requirement_ids")
    if not isinstance(signed_requirement_ids, list) or requirement_id not in signed_requirement_ids:
        result.error(f"{location}.signed.requirement_ids", f"must include the requirement being promoted: {requirement_id}")
    unexpected = [
        item
        for item in (signed_requirement_ids or [])
        if isinstance(item, str) and item not in TRUSTED_POOL_CREATOR_MVP_EVIDENCE_REQUIREMENT_IDS
    ]
    if unexpected:
        result.error(
            f"{location}.signed.requirement_ids",
            "trusted-pool creator MVP journey-result cannot promote " + ", ".join(sorted(unexpected)),
        )
    if requirement_id not in TRUSTED_POOL_CREATOR_MVP_EVIDENCE_REQUIREMENT_IDS:
        result.error(f"{location}.signed.requirement_ids", f"trusted-pool creator MVP journey-result cannot promote {requirement_id}")
    _validate_named_journey_steps(steps, TRUSTED_POOL_CREATOR_MVP_STEP_IDS, location, result, "trusted-pool creator MVP")
    ordered_step_ids = [step.get("id") for step in steps if isinstance(step, dict) and isinstance(step.get("id"), str)]
    if ordered_step_ids != list(TRUSTED_POOL_CREATOR_MVP_STEP_ID_ORDER):
        result.error(
            f"{location}.signed.steps",
            f"trusted-pool creator MVP physical steps must be ordered as {list(TRUSTED_POOL_CREATOR_MVP_STEP_ID_ORDER)}",
        )


def _validate_local_consumer_endpoint_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    artifacts: list[Any],
    steps: list[Any],
    location: str,
    result: ValidationResult,
    *,
    root: Path | None = None,
) -> None:
    if signed.get("journey_id") != LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID!r}")
    if LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID not in journeys:
        result.error(location, f"local-consumer endpoint requirement journeys must include {LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID!r}")
    if signed.get("execution_mode") != LOCAL_CONSUMER_ENDPOINT_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {LOCAL_CONSUMER_ENDPOINT_EXECUTION_MODE!r}")

    operator = signed.get("operator")
    if _expect_object(operator, f"{location}.signed.operator", result):
        _expect_keys(operator, {"role", "identity_fingerprint"}, {"role", "identity_fingerprint"}, f"{location}.signed.operator", result)
        _validate_local_consumer_local_metadata(operator.get("role"), f"{location}.signed.operator.role", result)
        _string(operator.get("identity_fingerprint"), SHA256_HEX_RE, f"{location}.signed.operator.identity_fingerprint", result)

    environment = signed.get("environment")
    if _expect_object(environment, f"{location}.signed.environment", result):
        _expect_keys(environment, {"class", "hardware_profile", "candidate"}, {"class", "hardware_profile", "candidate"}, f"{location}.signed.environment", result)
        if environment.get("class") != LOCAL_CONSUMER_ENDPOINT_EXECUTION_MODE:
            result.error(f"{location}.signed.environment.class", f"must equal {LOCAL_CONSUMER_ENDPOINT_EXECUTION_MODE!r}")
        _validate_local_consumer_local_metadata(environment.get("hardware_profile"), f"{location}.signed.environment.hardware_profile", result)
        _validate_local_consumer_safe_metadata(environment.get("candidate"), f"{location}.signed.environment.candidate", result)
        repository = signed.get("repository")
        if isinstance(repository, dict) and isinstance(repository.get("commit"), str) and environment.get("candidate") != f"commit:{repository['commit']}":
            result.error(f"{location}.signed.environment.candidate", "must equal commit:<signed.repository.commit>")

    valid_artifacts = [artifact for artifact in artifacts if isinstance(artifact, dict)]
    if len(valid_artifacts) != 1:
        result.error(f"{location}.signed.artifacts", "local-consumer endpoint journey-result must contain exactly one redacted evidence artifact")
    for index, artifact in enumerate(artifacts):
        if not isinstance(artifact, dict):
            continue
        artifact_id = artifact.get("id")
        source = artifact.get("source")
        if artifact_id != LOCAL_CONSUMER_ENDPOINT_ARTIFACT_ID:
            result.error(f"{location}.signed.artifacts[{index}].id", f"must equal {LOCAL_CONSUMER_ENDPOINT_ARTIFACT_ID!r}")
        if not isinstance(source, str):
            result.error(
                f"{location}.signed.artifacts[{index}].source",
                "must match journeys/evidence/local-consumer-endpoint-*.redacted.json",
            )
            continue
        artifact_path = _validate_direct_local_consumer_evidence_source(root, source, f"{location}.signed.artifacts[{index}].source", result) if root is not None else None
        if root is None and (not source.startswith("journeys/evidence/local-consumer-endpoint-") or not source.endswith(".redacted.json")):
            result.error(
                f"{location}.signed.artifacts[{index}].source",
                "must match journeys/evidence/local-consumer-endpoint-*.redacted.json",
            )
        if root is not None and artifact_id == LOCAL_CONSUMER_ENDPOINT_ARTIFACT_ID and artifact_path is not None:
            _validate_local_consumer_endpoint_source(
                artifact_path,
                artifact,
                signed,
                requirement_id,
                f"{location}.signed.artifacts[{index}]",
                result,
            )

    for index, step in enumerate(steps):
        if not isinstance(step, dict):
            continue
        if "assertion" in step:
            result.error(
                f"{location}.signed.steps[{index}].assertion",
                "local-consumer endpoint signed steps must not contain free-form assertion text",
            )
        if step.get("artifacts") != [LOCAL_CONSUMER_ENDPOINT_ARTIFACT_ID]:
            result.error(
                f"{location}.signed.steps[{index}].artifacts",
                f"must equal [{LOCAL_CONSUMER_ENDPOINT_ARTIFACT_ID!r}]",
            )

    run_result = signed.get("result")
    if isinstance(run_result, dict) and "summary" in run_result:
        result.error(
            f"{location}.signed.result.summary",
            "local-consumer endpoint signed result must not contain free-form summary text",
        )

    observations = signed.get("observations")
    if _expect_object(observations, f"{location}.signed.observations", result):
        true_fields = {
            "bearer_tokens_redacted",
            "generated_local_token_used_as_api_key",
            "held_reservation_survived_restart",
            "local_base_url_configured",
            "openai_sdk_used",
            "over_budget_denial_observed",
            "permitted_chat_completion_observed",
            "raw_prompt_output_redacted",
            "recovery_release_observed",
            "redacted_artifacts_reviewed",
            "staging_or_production_gateway",
        }
        false_fields = {
            "fake_gateway_used",
            "local_token_logged",
            "raw_completion_logged",
            "raw_prompt_logged",
            "upstream_credential_logged",
        }
        required_obs = true_fields | false_fields
        _expect_keys(observations, required_obs, required_obs, f"{location}.signed.observations", result)
        for field_name in sorted(true_fields):
            if observations.get(field_name) is not True:
                result.error(f"{location}.signed.observations.{field_name}", "must be true")
        for field_name in sorted(false_fields):
            if observations.get(field_name) is not False:
                result.error(f"{location}.signed.observations.{field_name}", "must be false")

    identity = signed.get("candidate_identity")
    if _expect_object(identity, f"{location}.signed.candidate_identity", result):
        fingerprint_fields = {
            "buyer_credential_fingerprint",
            "cli_binary_sha256",
            "ledger_sha256",
            "local_endpoint_base_url_sha256",
            "local_token_fingerprint",
            "log_capture_sha256",
            "rate_card_sha256",
            "status_capture_sha256",
            "upstream_gateway_origin_sha256",
        }
        candidate_metadata_fields = {"cli_version", "model_id", "sdk_name", "sdk_version"}
        string_fields = candidate_metadata_fields | {"gateway_kind"}
        required_identity = fingerprint_fields | string_fields
        _expect_keys(identity, required_identity, required_identity, f"{location}.signed.candidate_identity", result)
        for field_name in sorted(fingerprint_fields):
            value = identity.get(field_name)
            if not isinstance(value, str) or not SHA256_HEX_RE.fullmatch(value):
                result.error(f"{location}.signed.candidate_identity.{field_name}", "must be a 64-char hex fingerprint")
        for field_name in sorted(candidate_metadata_fields):
            _validate_local_consumer_candidate_identity_metadata(
                identity.get(field_name),
                f"{location}.signed.candidate_identity.{field_name}",
                result,
                field=field_name,
            )
        _validate_local_consumer_safe_metadata(identity.get("gateway_kind"), f"{location}.signed.candidate_identity.gateway_kind", result)
        gateway_kind = identity.get("gateway_kind")
        if gateway_kind not in {"staging", "production"}:
            result.error(f"{location}.signed.candidate_identity.gateway_kind", "must equal 'staging' or 'production'")
        origin_sha = identity.get("upstream_gateway_origin_sha256")
        if (
            gateway_kind in LOCAL_CONSUMER_ENDPOINT_ALLOWED_GATEWAY_ORIGIN_SHA256
            and isinstance(origin_sha, str)
            and origin_sha not in LOCAL_CONSUMER_ENDPOINT_ALLOWED_GATEWAY_ORIGIN_SHA256[gateway_kind]
        ):
            result.error(
                f"{location}.signed.candidate_identity.upstream_gateway_origin_sha256",
                f"must match one of the {gateway_kind} allowlisted origins",
            )

    signed_requirement_ids = signed.get("requirement_ids")
    if not isinstance(signed_requirement_ids, list) or requirement_id not in signed_requirement_ids:
        result.error(f"{location}.signed.requirement_ids", f"must include the requirement being promoted: {requirement_id}")
    unexpected = [
        item
        for item in (signed_requirement_ids or [])
        if isinstance(item, str) and item not in LOCAL_CONSUMER_ENDPOINT_EVIDENCE_REQUIREMENT_IDS
    ]
    if unexpected:
        result.error(
            f"{location}.signed.requirement_ids",
            "local-consumer endpoint journey-result cannot promote " + ", ".join(sorted(unexpected)),
        )
    if requirement_id not in LOCAL_CONSUMER_ENDPOINT_EVIDENCE_REQUIREMENT_IDS:
        result.error(f"{location}.signed.requirement_ids", f"local-consumer endpoint journey-result cannot promote {requirement_id}")
    _validate_named_journey_steps(steps, LOCAL_CONSUMER_ENDPOINT_STEP_IDS, location, result, "local-consumer endpoint")
    ordered_step_ids = [step.get("id") for step in steps if isinstance(step, dict) and isinstance(step.get("id"), str)]
    if ordered_step_ids != list(LOCAL_CONSUMER_ENDPOINT_STEP_ID_ORDER):
        result.error(
            f"{location}.signed.steps",
            f"local-consumer endpoint physical steps must be ordered as {list(LOCAL_CONSUMER_ENDPOINT_STEP_ID_ORDER)}",
        )


def _validate_local_consumer_evidence_control_mappings(
    root: Path,
    signed: dict[str, Any],
    implementation_mappings: list[str],
    location: str,
    result: ValidationResult,
) -> None:
    evidence_control_mappings = LOCAL_CONSUMER_ENDPOINT_EVIDENCE_CONTROL_IMPLEMENTATION_MAPPINGS.intersection(
        implementation_mappings
    )
    if not evidence_control_mappings:
        return
    evidence_repository = signed.get("evidence_repository")
    evidence_commit = evidence_repository.get("commit") if isinstance(evidence_repository, dict) else None
    if not isinstance(evidence_commit, str):
        result.error(
            f"{location}.signed.evidence_repository",
            "is required when the requirement maps reviewed evidence controls",
        )
        return
    for mapping in sorted(evidence_control_mappings):
        if not _commit_mapping_selector_matches_current(root, evidence_commit, mapping):
            result.error(
                location,
                f"reviewed evidence commit {evidence_commit} does not match current mapped selector "
                f"fragment {_mapping_selector(mapping)!r} in {_mapping_file(mapping)!r}",
            )


def _local_consumer_compare_source(source_value: Any, signed_value: Any, location: str, result: ValidationResult) -> None:
    if source_value != signed_value:
        result.error(location, "must match local-consumer endpoint signed payload")


def _local_consumer_normalized_source_steps(value: Any, location: str, result: ValidationResult) -> list[dict[str, Any]]:
    if not isinstance(value, list):
        result.error(location, "must be an array")
        return []
    by_id: dict[str, dict[str, Any]] = {}
    for index, item in enumerate(value):
        loc = f"{location}[{index}]"
        if not _expect_object(item, loc, result):
            continue
        _expect_keys(item, {"id", "status", "artifacts", "support_artifacts"}, {"id", "status", "artifacts", "support_artifacts"}, loc, result)
        step_id = _string(item.get("id"), None, f"{loc}.id", result)
        if not step_id:
            continue
        if step_id in by_id:
            result.error(f"{loc}.id", f"duplicate local-consumer endpoint physical step {step_id!r}")
        if step_id not in LOCAL_CONSUMER_ENDPOINT_STEP_IDS:
            result.error(f"{loc}.id", f"unexpected local-consumer endpoint physical step {step_id!r}")
        if item.get("status") != "pass":
            result.error(f"{loc}.status", "must equal 'pass'")
        if item.get("artifacts") != [LOCAL_CONSUMER_ENDPOINT_ARTIFACT_ID]:
            result.error(f"{loc}.artifacts", f"must equal [{LOCAL_CONSUMER_ENDPOINT_ARTIFACT_ID!r}]")
        support = item.get("support_artifacts")
        if (
            not isinstance(support, list)
            or not support
            or any(not isinstance(support_id, str) or support_id not in LOCAL_CONSUMER_ENDPOINT_SUPPORT_ARTIFACT_IDS for support_id in support)
        ):
            result.error(f"{loc}.support_artifacts", "must reference known support artifacts")
        by_id[step_id] = {"id": step_id, "status": "pass", "artifacts": [LOCAL_CONSUMER_ENDPOINT_ARTIFACT_ID]}
    missing = [step_id for step_id in LOCAL_CONSUMER_ENDPOINT_STEP_ID_ORDER if step_id not in by_id]
    if missing:
        result.error(location, f"missing local-consumer endpoint physical steps: {missing}")
    return [by_id[step_id] for step_id in LOCAL_CONSUMER_ENDPOINT_STEP_ID_ORDER if step_id in by_id]


def _validate_local_consumer_transport_matrix_report(value: Any, source_sha: str, location: str, result: ValidationResult) -> None:
    if not _expect_object(value, location, result):
        return
    required = {"schema_version", "repository", "transport", "scenarios", "redaction"}
    _expect_keys(value, required, required, location, result)
    if value.get("schema_version") != LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_SCHEMA:
        result.error(f"{location}.schema_version", f"must equal {LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_SCHEMA!r}")
    repository = value.get("repository")
    if _expect_object(repository, f"{location}.repository", result):
        _expect_keys(repository, {"name", "commit"}, {"name", "commit"}, f"{location}.repository", result)
        if repository.get("name") != "Augustas11/macprovider":
            result.error(f"{location}.repository.name", "must equal 'Augustas11/macprovider'")
        if repository.get("commit") != source_sha:
            result.error(f"{location}.repository.commit", "must match source repository.commit")
    transport = value.get("transport")
    if _expect_object(transport, f"{location}.transport", result):
        _expect_keys(
            transport,
            {"production_path", "real_sockets", "connection_api", "source_files"},
            {"production_path", "real_sockets", "connection_api", "source_files"},
            f"{location}.transport",
            result,
        )
        if transport.get("production_path") is not True:
            result.error(f"{location}.transport.production_path", "must be true")
        if transport.get("real_sockets") is not True:
            result.error(f"{location}.transport.real_sockets", "must be true")
        if transport.get("connection_api") != "NWConnection":
            result.error(f"{location}.transport.connection_api", "must equal 'NWConnection'")
        if transport.get("source_files") != list(LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_SOURCE_FILES):
            result.error(
                f"{location}.transport.source_files",
                f"must equal {list(LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_SOURCE_FILES)}",
            )
    scenarios = value.get("scenarios")
    if not isinstance(scenarios, list):
        result.error(f"{location}.scenarios", "must be an array")
    else:
        by_id: dict[str, Any] = {}
        for index, scenario in enumerate(scenarios):
            loc = f"{location}.scenarios[{index}]"
            if not _expect_object(scenario, loc, result):
                continue
            _expect_keys(scenario, {"id", "status"}, {"id", "status"}, loc, result)
            scenario_id = _string(scenario.get("id"), None, f"{loc}.id", result)
            if scenario_id:
                if scenario_id in by_id:
                    result.error(f"{loc}.id", f"duplicate trusted metadata transport scenario {scenario_id!r}")
                by_id[scenario_id] = scenario
            if scenario.get("status") != "pass":
                result.error(f"{loc}.status", "must equal 'pass'")
        missing = [scenario_id for scenario_id in LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_SCENARIO_IDS if scenario_id not in by_id]
        extra = [scenario_id for scenario_id in by_id if scenario_id not in LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_SCENARIO_IDS]
        if missing:
            result.error(f"{location}.scenarios", f"missing scenarios: {missing}")
        if extra:
            result.error(f"{location}.scenarios", f"unexpected scenarios: {extra}")
    redaction = value.get("redaction")
    if _expect_object(redaction, f"{location}.redaction", result):
        redaction_fields = {"payload_bytes_omitted", "sensitive_material_omitted", "transcript_material_omitted"}
        _expect_keys(redaction, redaction_fields, redaction_fields, f"{location}.redaction", result)
        for field_name in sorted(redaction_fields):
            if redaction.get(field_name) is not True:
                result.error(f"{location}.redaction.{field_name}", "must be true")


def _local_consumer_canonical_report_bytes(value: dict[str, Any]) -> bytes:
    return (json.dumps(value, indent=2, sort_keys=False) + "\n").encode("utf-8")


def _validate_local_consumer_endpoint_source(
    artifact_path: Path,
    artifact: dict[str, Any],
    signed: dict[str, Any],
    requirement_id: str,
    location: str,
    result: ValidationResult,
) -> None:
    try:
        source_bytes = artifact_path.read_bytes()
    except OSError as exc:
        result.error(f"{location}.source", f"cannot read artifact source: {exc}")
        return
    expected_sha = artifact.get("sha256")
    if isinstance(expected_sha, str) and hashlib.sha256(source_bytes).hexdigest() != expected_sha:
        result.error(f"{location}.sha256", "does not match artifact source bytes")
    payload = _load_json(artifact_path, result)
    if not isinstance(payload, dict):
        result.error(f"{location}.source", "local-consumer endpoint redacted evidence must be a JSON object")
        return
    required = {
        "schema_version",
        "journey_id",
        "requirement_ids",
        "repository",
        "captured_at",
        "expires_at",
        "operator",
        "environment",
        "result",
        "steps",
        "redaction",
        "observations",
        "candidate_identity",
        "support_artifacts",
        "review",
        "run_id",
    }
    _expect_keys(payload, required, required, f"{location}.source", result)
    if payload.get("schema_version") not in {LOCAL_CONSUMER_ENDPOINT_EVIDENCE_SCHEMA, LOCAL_CONSUMER_ENDPOINT_EVIDENCE_SCHEMA_V2}:
        result.error(
            f"{location}.source.schema_version",
            f"must equal {LOCAL_CONSUMER_ENDPOINT_EVIDENCE_SCHEMA!r} or {LOCAL_CONSUMER_ENDPOINT_EVIDENCE_SCHEMA_V2!r}",
        )
    if payload.get("journey_id") != LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID:
        result.error(f"{location}.source.journey_id", f"must equal {LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID!r}")
    source_requirement_ids = _string_list(payload.get("requirement_ids"), f"{location}.source.requirement_ids", result, REQUIREMENT_ID_RE)
    signed_requirement_ids = _string_list(signed.get("requirement_ids"), f"{location}.signed.requirement_ids", result, REQUIREMENT_ID_RE)
    current_requirement_needs_transport_matrix = requirement_id in LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_REQUIREMENT_IDS
    source_uses_v2 = payload.get("schema_version") == LOCAL_CONSUMER_ENDPOINT_EVIDENCE_SCHEMA_V2
    expected_support_artifact_ids = (
        _local_consumer_expected_support_artifact_ids(source_requirement_ids)
        if source_uses_v2
        else _local_consumer_expected_support_artifact_ids([requirement_id])
    )
    overclaimed = [item for item in signed_requirement_ids if item not in source_requirement_ids]
    if overclaimed:
        result.error(f"{location}.source.requirement_ids", f"must cover every signed requirement ID: {overclaimed}")
    if payload.get("schema_version") == LOCAL_CONSUMER_ENDPOINT_EVIDENCE_SCHEMA and current_requirement_needs_transport_matrix:
        result.error(
            f"{location}.source.schema_version",
            "v1 local-consumer endpoint evidence cannot cover SPEC-045-R003/R004/R008",
        )
    for field_name in ("repository", "captured_at", "expires_at", "operator", "environment", "result", "redaction", "observations", "candidate_identity", "run_id"):
        _local_consumer_compare_source(payload.get(field_name), signed.get(field_name), f"{location}.source.{field_name}", result)
    source_steps = _local_consumer_normalized_source_steps(payload.get("steps"), f"{location}.source.steps", result)
    signed_steps = [
        {"id": step.get("id"), "status": step.get("status"), "artifacts": step.get("artifacts")}
        for step in signed.get("steps", [])
        if isinstance(step, dict)
    ]
    _local_consumer_compare_source(source_steps, signed_steps, f"{location}.source.steps", result)

    identity = payload.get("candidate_identity")
    support = payload.get("support_artifacts")
    if _expect_object(identity, f"{location}.source.candidate_identity", result) and _expect_object(support, f"{location}.source.support_artifacts", result):
        _expect_keys(
            support,
            expected_support_artifact_ids,
            expected_support_artifact_ids,
            f"{location}.source.support_artifacts",
            result,
        )
        expected_hashes = {
            "cli_binary": identity.get("cli_binary_sha256"),
            "ledger_capture": identity.get("ledger_sha256"),
            "log_capture": identity.get("log_capture_sha256"),
            "rate_card_capture": identity.get("rate_card_sha256"),
            "status_capture": identity.get("status_capture_sha256"),
        }
        for support_id in sorted(expected_support_artifact_ids):
            entry = support.get(support_id)
            entry_loc = f"{location}.source.support_artifacts.{support_id}"
            if not _expect_object(entry, entry_loc, result):
                continue
            expected_entry_keys = {"role", "sha256", "bytes"}
            if support_id == LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_ARTIFACT_ID or (
                source_uses_v2 and support_id in LOCAL_CONSUMER_ENDPOINT_SEMANTIC_SUPPORT_ARTIFACT_IDS
            ):
                expected_entry_keys.add("report")
            _expect_keys(entry, expected_entry_keys, expected_entry_keys, entry_loc, result)
            if entry.get("role") != LOCAL_CONSUMER_ENDPOINT_SUPPORT_ARTIFACT_ROLES[support_id]:
                result.error(f"{entry_loc}.role", "has invalid value")
            if support_id in expected_hashes and entry.get("sha256") != expected_hashes[support_id]:
                result.error(f"{entry_loc}.sha256", "must match source candidate_identity")
            if support_id == LOCAL_CONSUMER_ENDPOINT_TRANSPORT_MATRIX_ARTIFACT_ID:
                _validate_local_consumer_transport_matrix_report(
                    entry.get("report"),
                    payload.get("repository", {}).get("commit") if isinstance(payload.get("repository"), dict) else "",
                    f"{entry_loc}.report",
                    result,
                )
                if isinstance(entry.get("report"), dict):
                    report_bytes = _local_consumer_canonical_report_bytes(entry["report"])
                    if entry.get("sha256") != hashlib.sha256(report_bytes).hexdigest():
                        result.error(f"{entry_loc}.sha256", "must match canonical report bytes")
                    if entry.get("bytes") != len(report_bytes):
                        result.error(f"{entry_loc}.bytes", "must match canonical report bytes")
            elif source_uses_v2 and support_id in LOCAL_CONSUMER_ENDPOINT_SEMANTIC_SUPPORT_ARTIFACT_IDS:
                report = entry.get("report")
                for error in validate_local_consumer_endpoint_support_report(
                    support_id,
                    report,
                    source_sha=payload.get("repository", {}).get("commit") if isinstance(payload.get("repository"), dict) else "",
                    run_id=payload.get("run_id") if isinstance(payload.get("run_id"), str) else "",
                    candidate_identity=identity if isinstance(identity, dict) else None,
                    observations=payload.get("observations") if isinstance(payload.get("observations"), dict) else None,
                    location=f"{entry_loc}.report",
                ):
                    result.error(f"{entry_loc}.report", error)
                if isinstance(report, dict):
                    report_bytes = local_consumer_endpoint_canonical_report_bytes(report)
                    if entry.get("sha256") != hashlib.sha256(report_bytes).hexdigest():
                        result.error(f"{entry_loc}.sha256", "must match canonical report bytes")
                    if entry.get("bytes") != len(report_bytes):
                        result.error(f"{entry_loc}.bytes", "must match canonical report bytes")
            byte_count = entry.get("bytes")
            if not isinstance(byte_count, int) or isinstance(byte_count, bool) or byte_count <= 0:
                result.error(f"{entry_loc}.bytes", "must be a positive integer")

    review = payload.get("review")
    if _expect_object(review, f"{location}.source.review", result):
        required_review = {"reviewed_at", "reviewer_role", "support_artifacts_reviewed", "real_gateway_basis", "sdk_client_basis", "redaction_basis"}
        _expect_keys(review, required_review, required_review, f"{location}.source.review", result)
        _string(review.get("reviewed_at"), DATETIME_Z_RE, f"{location}.source.review.reviewed_at", result)
        _validate_local_consumer_local_metadata(review.get("reviewer_role"), f"{location}.source.review.reviewer_role", result)
        _validate_local_consumer_support_artifacts_reviewed(
            review.get("support_artifacts_reviewed"),
            f"{location}.source.review.support_artifacts_reviewed",
            result,
            expected_support_artifact_ids,
        )
        if review.get("real_gateway_basis") != "staging-or-production-gateway":
            result.error(f"{location}.source.review.real_gateway_basis", "must equal 'staging-or-production-gateway'")
        if review.get("sdk_client_basis") != "openai-sdk-local-token-api-key":
            result.error(f"{location}.source.review.sdk_client_basis", "must equal 'openai-sdk-local-token-api-key'")
        if review.get("redaction_basis") != "redacted-support-artifacts-reviewed":
            result.error(f"{location}.source.review.redaction_basis", "must equal 'redacted-support-artifacts-reviewed'")


def _validate_spec016_payout_journey_result(
    root: Path,
    signed: dict[str, Any],
    source: str,
    journeys: list[str],
    artifacts: list[Any],
    steps: list[Any],
    location: str,
    result: ValidationResult,
) -> None:
    if signed.get("journey_id") != SPEC016_PAYOUT_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {SPEC016_PAYOUT_JOURNEY_ID!r}")
    if journeys != [SPEC016_PAYOUT_JOURNEY_ID]:
        result.error(location, f"SPEC-016 payout requirement journeys must equal [{SPEC016_PAYOUT_JOURNEY_ID!r}]")
    if signed.get("spec_id") != SPEC016_PAYOUT_SPEC_ID:
        result.error(f"{location}.signed.spec_id", f"must equal {SPEC016_PAYOUT_SPEC_ID!r}")
    if signed.get("requirement_ids") != [SPEC016_PAYOUT_REQUIREMENT_ID]:
        result.error(f"{location}.signed.requirement_ids", f"must equal [{SPEC016_PAYOUT_REQUIREMENT_ID!r}]")
    if source.endswith(".candidate.json"):
        result.error(location, "SPEC-016 payout journey-result cannot promote candidate-only artifact files")
    _string(signed.get("run_id"), re.compile(r"^spec016-r002-payout-address-[A-Za-z0-9_.:-]+$"), f"{location}.signed.run_id", result)
    if signed.get("execution_mode") != SPEC016_PAYOUT_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {SPEC016_PAYOUT_EXECUTION_MODE!r}")

    harness = signed.get("harness")
    if _expect_object(harness, f"{location}.signed.harness", result):
        allowed_harness = {
            "id",
            "version",
            "execution_mode",
            "isolated_sqlite",
            "real_provider_token_check",
            "real_pause_validation",
            "controlled_dependencies",
            "production_runner_built",
            "external_rpc_client_built",
            "settlement_signer_built",
            "release_promotion_attempted",
        }
        _expect_keys(harness, allowed_harness, allowed_harness, f"{location}.signed.harness", result)
        _string(harness.get("id"), None, f"{location}.signed.harness.id", result)
        _string(harness.get("version"), None, f"{location}.signed.harness.version", result)
        if harness.get("execution_mode") != SPEC016_PAYOUT_EXECUTION_MODE:
            result.error(f"{location}.signed.harness.execution_mode", f"must equal {SPEC016_PAYOUT_EXECUTION_MODE!r}")
        for field_name in (
            "isolated_sqlite",
            "real_provider_token_check",
            "real_pause_validation",
            "controlled_dependencies",
        ):
            value = _bool_value(harness.get(field_name), f"{location}.signed.harness.{field_name}", result)
            if value is not None and value is not True:
                result.error(f"{location}.signed.harness.{field_name}", "must be true")
        for field_name in (
            "production_runner_built",
            "external_rpc_client_built",
            "settlement_signer_built",
            "release_promotion_attempted",
        ):
            _require_false(harness, field_name, f"{location}.signed.harness", result)

    config_before = signed.get("config_before")
    if _expect_object(config_before, f"{location}.signed.config_before", result):
        required_config_before = {"payout_enabled", "runner_started", "external_rpc_started", "settlement_signer_started"}
        _expect_keys(config_before, required_config_before, required_config_before, f"{location}.signed.config_before", result)
        for field_name in sorted(required_config_before):
            _require_false(config_before, field_name, f"{location}.signed.config_before", result)

    config_after = signed.get("config_after")
    if _expect_object(config_after, f"{location}.signed.config_after", result):
        required_config_after = {
            "payout_enabled",
            "runner_started",
            "external_rpc_started",
            "settlement_signer_started",
            "settlement_attempted",
            "production_side_effects",
        }
        _expect_keys(config_after, required_config_after, required_config_after, f"{location}.signed.config_after", result)
        for field_name in sorted(required_config_after):
            _require_false(config_after, field_name, f"{location}.signed.config_after", result)

    restoration = signed.get("restoration")
    if _expect_object(restoration, f"{location}.signed.restoration", result):
        _expect_keys(restoration, {"result"}, {"result"}, f"{location}.signed.restoration", result)
        _string(restoration.get("result"), None, f"{location}.signed.restoration.result", result)

    observations = signed.get("observations")
    if _expect_object(observations, f"{location}.signed.observations", result):
        required_observations = {
            "provider_id_sha256",
            "hot_wallet_sha256",
            "first_address_sha256",
            "eip712_digest_sha256",
            "raw_signature_redacted",
            "provider_token_redacted",
            "private_keys_redacted",
        }
        allowed_observations = required_observations | {"rotated_address_sha256", "cooling_off_hours"}
        _expect_keys(observations, required_observations, allowed_observations, f"{location}.signed.observations", result)
        for field_name in ("provider_id_sha256", "hot_wallet_sha256", "first_address_sha256", "eip712_digest_sha256"):
            _require_sha_field(observations, field_name, f"{location}.signed.observations", result)
        if "rotated_address_sha256" in observations:
            _require_sha_field(observations, "rotated_address_sha256", f"{location}.signed.observations", result)
        if "cooling_off_hours" in observations and not isinstance(observations.get("cooling_off_hours"), int):
            result.error(f"{location}.signed.observations.cooling_off_hours", "must be an integer")
        for field_name in ("raw_signature_redacted", "provider_token_redacted", "private_keys_redacted"):
            value = _bool_value(observations.get(field_name), f"{location}.signed.observations.{field_name}", result)
            if value is not None and value is not True:
                result.error(f"{location}.signed.observations.{field_name}", "must be true")

    eip712 = signed.get("eip712")
    if _expect_object(eip712, f"{location}.signed.eip712", result):
        required_eip712 = {
            "typed_data_artifact_sha256",
            "digest_sha256",
            "signer_address_sha256",
            "verifier",
            "verification_result",
            "raw_signature_access_controlled",
        }
        _expect_keys(eip712, required_eip712, required_eip712, f"{location}.signed.eip712", result)
        for field_name in ("typed_data_artifact_sha256", "digest_sha256", "signer_address_sha256"):
            _require_sha_field(eip712, field_name, f"{location}.signed.eip712", result)
        _string(eip712.get("verifier"), None, f"{location}.signed.eip712.verifier", result)
        if eip712.get("verification_result") != "pass":
            result.error(f"{location}.signed.eip712.verification_result", "must equal 'pass'")
        value = _bool_value(eip712.get("raw_signature_access_controlled"), f"{location}.signed.eip712.raw_signature_access_controlled", result)
        if value is not None and value is not True:
            result.error(f"{location}.signed.eip712.raw_signature_access_controlled", "must be true")

    candidate = signed.get("candidate")
    if _expect_object(candidate, f"{location}.signed.candidate", result):
        allowed_candidate = {
            "coordinator_sha256",
            "malibu_sha256",
            "addresses_go_sha256",
            "eip712_go_sha256",
            "attempts_go_sha256",
            "payout_address_client_sha256",
            "payout_wallet_flow_sha256",
            "payout_signer_resource_sha256",
        }
        _expect_keys(candidate, {"payout_address_client_sha256"}, allowed_candidate, f"{location}.signed.candidate", result)
        coordinator_hash_fields = ("addresses_go_sha256", "eip712_go_sha256", "attempts_go_sha256")
        if "coordinator_sha256" in candidate:
            _require_sha_field(candidate, "coordinator_sha256", f"{location}.signed.candidate", result)
        else:
            for field_name in coordinator_hash_fields:
                _require_sha_field(candidate, field_name, f"{location}.signed.candidate", result)
        _require_sha_field(candidate, "payout_address_client_sha256", f"{location}.signed.candidate", result)
        if "malibu_sha256" in candidate:
            _require_sha_field(candidate, "malibu_sha256", f"{location}.signed.candidate", result)
        else:
            _require_sha_field(candidate, "payout_wallet_flow_sha256", f"{location}.signed.candidate", result)
            _require_sha_field(candidate, "payout_signer_resource_sha256", f"{location}.signed.candidate", result)

    signer = signed.get("signer")
    if _expect_object(signer, f"{location}.signed.signer", result):
        required_signer = {"key_id", "identity_fingerprint", "trust_root_sha256", "verification_result"}
        _expect_keys(signer, required_signer, required_signer, f"{location}.signed.signer", result)
        _string(signer.get("key_id"), None, f"{location}.signed.signer.key_id", result)
        _require_sha_field(signer, "identity_fingerprint", f"{location}.signed.signer", result)
        _require_sha_field(signer, "trust_root_sha256", f"{location}.signed.signer", result)
        if signer.get("verification_result") != "pass":
            result.error(f"{location}.signed.signer.verification_result", "must equal 'pass'")

    observed_step_ids: set[str] = set()
    valid_step_count = 0
    for index, step in enumerate(steps):
        if not isinstance(step, dict) or not isinstance(step.get("id"), str):
            continue
        valid_step_count += 1
        step_id = step["id"]
        if step_id in observed_step_ids:
            result.error(f"{location}.signed.steps[{index}].id", f"duplicate SPEC-016 payout physical step {step_id!r}")
        observed_step_ids.add(step_id)
    missing_steps = SPEC016_PAYOUT_STEP_IDS - observed_step_ids
    unexpected_steps = observed_step_ids - SPEC016_PAYOUT_STEP_IDS
    if missing_steps:
        result.error(f"{location}.signed.steps", f"missing SPEC-016 payout physical steps: {sorted(missing_steps)}")
    if unexpected_steps:
        result.error(f"{location}.signed.steps", f"unexpected SPEC-016 payout physical steps: {sorted(unexpected_steps)}")
    if valid_step_count != len(SPEC016_PAYOUT_STEP_IDS):
        result.error(f"{location}.signed.steps", f"must contain exactly {len(SPEC016_PAYOUT_STEP_IDS)} SPEC-016 payout physical steps")

    for index, artifact in enumerate(artifacts):
        if isinstance(artifact, dict):
            _validate_spec016_payout_artifact(root, artifact, f"{location}.signed.artifacts[{index}]", result)


def _validate_byom_journey_observations(
    signed: dict[str, Any],
    true_fields: set[str],
    false_fields: set[str],
    location: str,
    result: ValidationResult,
) -> dict[str, Any]:
    observations = signed.get("observations")
    if not _expect_object(observations, f"{location}.signed.observations", result):
        return {}
    for field_name in sorted(true_fields):
        if observations.get(field_name) is not True:
            result.error(f"{location}.signed.observations.{field_name}", "must be true")
    for field_name in sorted(false_fields):
        if observations.get(field_name) is not False:
            result.error(f"{location}.signed.observations.{field_name}", "must be false")
    return observations


def _validate_byom_journey_requirement_ids(
    signed: dict[str, Any],
    requirement_id: str,
    promotable: set[str],
    label: str,
    location: str,
    result: ValidationResult,
) -> None:
    signed_requirement_ids = signed.get("requirement_ids")
    if not isinstance(signed_requirement_ids, list) or requirement_id not in signed_requirement_ids:
        result.error(f"{location}.signed.requirement_ids", f"must include the requirement being promoted: {requirement_id}")
    unexpected = [
        item
        for item in (signed_requirement_ids or [])
        if isinstance(item, str) and item not in promotable
    ]
    if unexpected:
        result.error(
            f"{location}.signed.requirement_ids",
            f"{label} journey-result cannot promote " + ", ".join(sorted(unexpected)),
        )
    if requirement_id not in promotable:
        result.error(f"{location}.signed.requirement_ids", f"{label} journey-result cannot promote {requirement_id}")


_BYOM_EVIDENCE_MODULE: Any = None
_PRIVACY_CLASS_BETA_EVIDENCE_MODULE: Any = None


def _privacy_class_beta_evidence_module() -> Any:
    """Load the privacy-class beta evidence contract lazily (it imports this module)."""
    global _PRIVACY_CLASS_BETA_EVIDENCE_MODULE
    if _PRIVACY_CLASS_BETA_EVIDENCE_MODULE is None:
        scripts_dir = str(Path(__file__).resolve().parent)
        inserted = scripts_dir not in sys.path
        if inserted:
            sys.path.insert(0, scripts_dir)
        sys.modules.setdefault("check_spec_governance", sys.modules[__name__])
        try:
            import privacy_class_beta_journey_evidence
        finally:
            if inserted:
                sys.path.remove(scripts_dir)
        _PRIVACY_CLASS_BETA_EVIDENCE_MODULE = privacy_class_beta_journey_evidence
    return _PRIVACY_CLASS_BETA_EVIDENCE_MODULE


def _native_mtp_evidence_module() -> Any:
    """Load the native-MTP journey evidence contract lazily."""
    scripts_dir = str(Path(__file__).resolve().parent)
    inserted = scripts_dir not in sys.path
    if inserted:
        sys.path.insert(0, scripts_dir)
    try:
        import native_mtp_journey_evidence
    finally:
        if inserted:
            sys.path.remove(scripts_dir)
    return native_mtp_journey_evidence


def _byom_evidence_module() -> Any:
    """Load the BYOM evidence contract module lazily.

    `scripts/byom_journey_evidence.py` imports this module for the journey
    constants, so the import has to stay function-local. That module owns the
    shared step, observation, and redaction rules, and governance re-runs exactly
    those rules over the referenced evidence artifact instead of reimplementing
    them.
    """
    global _BYOM_EVIDENCE_MODULE
    if _BYOM_EVIDENCE_MODULE is None:
        scripts_dir = str(Path(__file__).resolve().parent)
        inserted = scripts_dir not in sys.path
        if inserted:
            sys.path.insert(0, scripts_dir)
        # Bind the child module to this exact module object rather than letting it
        # execute a second copy of this file under the bare name.
        sys.modules.setdefault("check_spec_governance", sys.modules[__name__])
        try:
            import byom_journey_evidence
        finally:
            if inserted:
                sys.path.remove(scripts_dir)
        _BYOM_EVIDENCE_MODULE = byom_journey_evidence
    return _BYOM_EVIDENCE_MODULE


def _validate_byom_journey_source(
    root: Path,
    artifact: dict[str, Any],
    signed: dict[str, Any],
    journey_id: str,
    location: str,
    result: ValidationResult,
) -> None:
    """Re-validate the redacted evidence a BYOM signed payload names as its source.

    The builder validates committed evidence deeply, but a hand-authored payload
    can still carry a valid acceptance signature, so promotion must not trust the
    signed projection on its own. This re-opens the hash-bound artifact and re-runs
    the same shared contract -- the redaction scan, `validate_evidence_steps`, and
    `validate_evidence_observations` (money-path zero rows included) -- then
    compares the signed requirement ids and step projection against it. It is the
    BYOM counterpart of `_validate_local_consumer_endpoint_source()`.
    """
    source = artifact.get("source")
    if not isinstance(source, str):
        return
    path = _repository_path(root, source, f"{location}.source", result)
    if path is None:
        return
    module = _byom_evidence_module()
    # The generic signed-result schema tolerates optional fields that nothing
    # here binds to the source evidence; a BYOM payload must carry exactly the
    # builder's closed key set so a hand-signed payload cannot add unbound data.
    extra_keys = sorted(set(signed) - module.BYOM_JOURNEY_RESULT_PAYLOAD_KEYS)
    missing_keys = sorted(module.BYOM_JOURNEY_RESULT_PAYLOAD_KEYS - set(signed))
    if extra_keys or missing_keys:
        result.error(
            f"{location}.source.keys",
            "signed BYOM payload must carry exactly the builder key set"
            f" (extra={extra_keys}, missing={missing_keys})",
        )
        return
    try:
        contract = module.contract_for(journey_id)
        evidence = module.load_json_object(path, "BYOM redacted evidence")
        module.assert_redacted(evidence)
        if evidence.get("schema_version") != contract.evidence_schema:
            module.fail(f"schema_version must equal {contract.evidence_schema!r}")
        if evidence.get("journey_id") != contract.journey_id:
            module.fail(f"journey_id must equal {contract.journey_id!r}")
        if evidence.get("execution_mode") != contract.execution_mode:
            module.fail(f"execution_mode must equal {contract.execution_mode!r}")
        environment = module.require_object(evidence.get("environment"), "environment")
        if environment.get("class") not in BYOM_JOURNEY_ENVIRONMENT_CLASSES:
            module.fail(f"environment.class must be one of {sorted(BYOM_JOURNEY_ENVIRONMENT_CLASSES)}")
        source_steps, covered_ids = module.validate_evidence_steps(contract, evidence.get("steps"))
        source_observations = module.validate_evidence_observations(contract, evidence.get("observations"))
        declared_ids = [
            module.require_string(item, module.REQUIREMENT_RE, "requirement_ids[]")
            for item in module.require_list(evidence.get("requirement_ids"), "requirement_ids")
        ]
        if len(set(declared_ids)) != len(declared_ids) or sorted(declared_ids) != covered_ids:
            module.fail(
                "requirement_ids must equal the union of the evidence step requirement ids: "
                + ", ".join(covered_ids)
            )
    except module.BYOMEvidenceError as exc:
        result.error(f"{location}.source", str(exc))
        return

    signed_requirement_ids = [item for item in (signed.get("requirement_ids") or []) if isinstance(item, str)]
    overclaimed = sorted(set(signed_requirement_ids) - set(covered_ids))
    if overclaimed:
        result.error(
            f"{location}.source.requirement_ids",
            f"must cover every signed requirement ID: {overclaimed}",
        )

    expected_steps = [
        {
            "id": step["id"],
            "status": "pass",
            "assertion": step["assertion"],
            "artifacts": step["artifacts"],
        }
        for step in source_steps
    ]
    signed_steps = [
        {
            "id": step.get("id"),
            "status": step.get("status"),
            "assertion": step.get("assertion"),
            "artifacts": step.get("artifacts"),
        }
        for step in signed.get("steps", [])
        if isinstance(step, dict)
    ]
    if signed_steps != expected_steps:
        result.error(f"{location}.source.steps", "signed steps must match the source evidence steps")

    if signed.get("observations") != source_observations:
        result.error(f"{location}.source.observations", "signed observations must match the source evidence")
    for field_name in ("run_id", "captured_at", "expires_at", "repository", "operator", "environment", "result", "redaction"):
        if signed.get(field_name) != evidence.get(field_name):
            result.error(f"{location}.source.{field_name}", "signed payload must match the source evidence")


def _validate_byom_journey_artifacts(
    artifacts: list[Any],
    primary_artifact_id: str,
    prefix: str,
    journey_id: str,
    signed: dict[str, Any],
    location: str,
    result: ValidationResult,
    *,
    root: Path | None = None,
) -> None:
    # Mirror the sibling journey validators: the BYOM builder emits exactly one
    # hash-bound redacted-evidence artifact with exactly {id, sha256, source}, so a
    # signed payload carrying any other artifact record -- or any extra field on
    # the one record -- is not a builder projection and must not promote.
    if len(artifacts) != 1 or not isinstance(artifacts[0], dict):
        result.error(
            f"{location}.signed.artifacts",
            f"{journey_id} journey-result must contain exactly one redacted evidence artifact",
        )
        return
    artifact = artifacts[0]
    artifact_location = f"{location}.signed.artifacts[0]"
    if set(artifact) != {"id", "sha256", "source"}:
        result.error(artifact_location, "must carry exactly the builder artifact fields id, sha256, source")
        return
    if artifact.get("id") != primary_artifact_id:
        result.error(f"{artifact_location}.id", f"must equal the reviewed artifact {primary_artifact_id!r}")
        return
    source = artifact.get("source")
    if not isinstance(source, str) or not source.startswith(prefix) or not source.endswith(".redacted.json"):
        result.error(f"{artifact_location}.source", f"must match {prefix}*.redacted.json")
        return
    if root is not None:
        _validate_byom_journey_source(root, artifact, signed, journey_id, artifact_location, result)


def _validate_provider_byom_discovery_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    artifacts: list[Any],
    steps: list[Any],
    location: str,
    result: ValidationResult,
    *,
    root: Path | None = None,
) -> None:
    if signed.get("journey_id") != PROVIDER_BYOM_DISCOVERY_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {PROVIDER_BYOM_DISCOVERY_JOURNEY_ID!r}")
    if PROVIDER_BYOM_DISCOVERY_JOURNEY_ID not in journeys:
        result.error(location, f"provider BYOM discovery requirement journeys must include {PROVIDER_BYOM_DISCOVERY_JOURNEY_ID!r}")
    if signed.get("execution_mode") != PROVIDER_BYOM_DISCOVERY_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {PROVIDER_BYOM_DISCOVERY_EXECUTION_MODE!r}")
    environment = signed.get("environment")
    if isinstance(environment, dict) and environment.get("class") not in BYOM_JOURNEY_ENVIRONMENT_CLASSES:
        result.error(
            f"{location}.signed.environment.class",
            f"must be one of {sorted(BYOM_JOURNEY_ENVIRONMENT_CLASSES)}",
        )
    _validate_byom_journey_requirement_ids(
        signed,
        requirement_id,
        set(PROVIDER_BYOM_DISCOVERY_PROMOTABLE_REQUIREMENT_IDS),
        "provider BYOM discovery",
        location,
        result,
    )
    _validate_byom_journey_artifacts(
        artifacts,
        PROVIDER_BYOM_DISCOVERY_ARTIFACT_ID,
        PROVIDER_BYOM_DISCOVERY_EVIDENCE_PREFIX,
        PROVIDER_BYOM_DISCOVERY_JOURNEY_ID,
        signed,
        location,
        result,
        root=root,
    )
    _validate_byom_journey_observations(
        signed,
        PROVIDER_BYOM_DISCOVERY_TRUE_OBSERVATIONS,
        PROVIDER_BYOM_DISCOVERY_FALSE_OBSERVATIONS,
        location,
        result,
    )
    _validate_named_journey_steps(steps, PROVIDER_BYOM_DISCOVERY_STEP_IDS, location, result, "provider BYOM discovery")


def _validate_network_model_admission_journey_result(
    signed: dict[str, Any],
    requirement_id: str,
    journeys: list[str],
    artifacts: list[Any],
    steps: list[Any],
    location: str,
    result: ValidationResult,
    *,
    root: Path | None = None,
) -> None:
    if signed.get("journey_id") != NETWORK_MODEL_ADMISSION_JOURNEY_ID:
        result.error(f"{location}.signed.journey_id", f"must equal {NETWORK_MODEL_ADMISSION_JOURNEY_ID!r}")
    if NETWORK_MODEL_ADMISSION_JOURNEY_ID not in journeys:
        result.error(location, f"network model admission requirement journeys must include {NETWORK_MODEL_ADMISSION_JOURNEY_ID!r}")
    if signed.get("execution_mode") != NETWORK_MODEL_ADMISSION_EXECUTION_MODE:
        result.error(f"{location}.signed.execution_mode", f"must equal {NETWORK_MODEL_ADMISSION_EXECUTION_MODE!r}")
    environment = signed.get("environment")
    if isinstance(environment, dict) and environment.get("class") not in BYOM_JOURNEY_ENVIRONMENT_CLASSES:
        result.error(
            f"{location}.signed.environment.class",
            f"must be one of {sorted(BYOM_JOURNEY_ENVIRONMENT_CLASSES)}",
        )
    _validate_byom_journey_requirement_ids(
        signed,
        requirement_id,
        set(NETWORK_MODEL_ADMISSION_PROMOTABLE_REQUIREMENT_IDS),
        "network model admission",
        location,
        result,
    )
    _validate_byom_journey_artifacts(
        artifacts,
        NETWORK_MODEL_ADMISSION_ARTIFACT_ID,
        NETWORK_MODEL_ADMISSION_EVIDENCE_PREFIX,
        NETWORK_MODEL_ADMISSION_JOURNEY_ID,
        signed,
        location,
        result,
        root=root,
    )
    observations = _validate_byom_journey_observations(
        signed,
        NETWORK_MODEL_ADMISSION_TRUE_OBSERVATIONS,
        NETWORK_MODEL_ADMISSION_FALSE_OBSERVATIONS,
        location,
        result,
    )
    money_path = observations.get("money_path_zero_rows")
    money_path_location = f"{location}.signed.observations.money_path_zero_rows"
    if _expect_object(money_path, money_path_location, result):
        _expect_keys(
            money_path,
            set(NETWORK_MODEL_ADMISSION_MONEY_PATH_TABLES),
            set(NETWORK_MODEL_ADMISSION_MONEY_PATH_TABLES),
            money_path_location,
            result,
        )
        for table in NETWORK_MODEL_ADMISSION_MONEY_PATH_TABLES:
            count = money_path.get(table)
            if count != 0 or isinstance(count, bool):
                result.error(f"{money_path_location}.{table}", "must be the integer 0")
    _validate_named_journey_steps(steps, NETWORK_MODEL_ADMISSION_STEP_IDS, location, result, "network model admission")


def _validate_signed_journey_result(
    root: Path,
    source: str,
    requirement_id: str,
    journeys: list[str],
    evidence_commits: set[str],
    trusted_public_key_sha256: str,
    openssl_bin: str,
    location: str,
    result: ValidationResult,
    *,
    implementation_mappings: list[str] | None = None,
) -> bool:
    before = len(result.errors)
    path = _repository_path(root, source, location, result)
    if path is None:
        return False
    envelope = _load_json(path, result)
    if not _expect_object(envelope, location, result):
        return False
    _expect_keys(envelope, {"schema_version", "signatures", "signed"}, {"schema_version", "signatures", "signed"}, location, result)
    if envelope.get("schema_version") != JOURNEY_RESULT_ENVELOPE_SCHEMA:
        result.error(f"{location}.schema_version", f"must equal {JOURNEY_RESULT_ENVELOPE_SCHEMA!r}")

    signed = envelope.get("signed")
    if not _expect_object(signed, f"{location}.signed", result):
        signed = {}
    signed_digest = _canonical_json_sha256(signed)

    signatures = envelope.get("signatures")
    matching_verified_signature = False
    if not isinstance(signatures, list):
        result.error(f"{location}.signatures", "field 'signatures' must be an array")
        signatures = []
    if not signatures:
        result.error(f"{location}.signatures", "signed journey-result requires at least one signature")
    for index, signature in enumerate(signatures):
        loc = f"{location}.signatures[{index}]"
        if not _expect_object(signature, loc, result):
            continue
        _expect_keys(
            signature,
            {"algorithm", "key_id", "signature", "signed_sha256", "verified_at", "verifier"},
            {"algorithm", "key_id", "signature", "signed_sha256", "verified_at", "verifier"},
            loc,
            result,
        )
        digest = _string(signature.get("signed_sha256"), SHA256_HEX_RE, f"{loc}.signed_sha256", result)
        if digest and digest != signed_digest:
            result.error(f"{loc}.signed_sha256", "does not match canonical signed payload SHA-256")
        _datetime_z(signature.get("verified_at"), f"{loc}.verified_at", result)
        _string(signature.get("verifier"), None, f"{loc}.verifier", result)
        if digest == signed_digest and _verify_journey_result_signature(root, signed, signature, trusted_public_key_sha256, openssl_bin, loc, result):
            matching_verified_signature = True
    if not matching_verified_signature:
        result.error(location, "signed journey-result requires a verified signature over the signed payload")

    _expect_keys(
        signed,
        SIGNED_JOURNEY_RESULT_REQUIRED_KEYS,
        SIGNED_JOURNEY_RESULT_ALLOWED_KEYS,
        f"{location}.signed",
        result,
    )
    if signed.get("schema_version") != JOURNEY_RESULT_PAYLOAD_SCHEMA:
        result.error(f"{location}.signed.schema_version", f"must equal {JOURNEY_RESULT_PAYLOAD_SCHEMA!r}")
    journey_id = _string(signed.get("journey_id"), JOURNEY_RE, f"{location}.signed.journey_id", result)
    if journey_id and journey_id not in journeys:
        result.error(f"{location}.signed.journey_id", f"does not match mapped journeys {journeys}")
    requirement_ids = _string_list(signed.get("requirement_ids"), f"{location}.signed.requirement_ids", result, REQUIREMENT_ID_RE)
    if requirement_id not in requirement_ids:
        result.error(f"{location}.signed.requirement_ids", f"does not cover requirement {requirement_id}")
    _datetime_z(signed.get("captured_at"), f"{location}.signed.captured_at", result)
    # Calendar expiry is recorded, not enforced: mapped-fragment staleness is
    # the freshness check (_commit_mapping_selector_matches_current).
    _date(signed.get("expires_at"), f"{location}.signed.expires_at", result)

    operator = signed.get("operator")
    if _expect_object(operator, f"{location}.signed.operator", result):
        _expect_keys(operator, {"role", "identity_fingerprint"}, {"role", "identity_fingerprint"}, f"{location}.signed.operator", result)
        if journey_id == LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID:
            _validate_local_consumer_local_metadata(operator.get("role"), f"{location}.signed.operator.role", result)
        else:
            _string(operator.get("role"), None, f"{location}.signed.operator.role", result)
        _string(operator.get("identity_fingerprint"), SHA256_HEX_RE, f"{location}.signed.operator.identity_fingerprint", result)

    environment = signed.get("environment")
    if _expect_object(environment, f"{location}.signed.environment", result):
        base_environment_fields = {"class", "hardware_profile", "candidate"}
        provider_prebeta_environment_fields = {
            "binary_version",
            "compatibility_set",
            "operating_system",
            "production_equivalent_conditions",
        }
        _expect_keys(
            environment,
            base_environment_fields,
            base_environment_fields | provider_prebeta_environment_fields,
            f"{location}.signed.environment",
            result,
        )
        _string(environment.get("class"), None, f"{location}.signed.environment.class", result)
        if journey_id == LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID:
            _validate_local_consumer_local_metadata(environment.get("hardware_profile"), f"{location}.signed.environment.hardware_profile", result)
        else:
            _string(environment.get("hardware_profile"), None, f"{location}.signed.environment.hardware_profile", result)
        _string(environment.get("candidate"), None, f"{location}.signed.environment.candidate", result)
        if "binary_version" in environment:
            _string(environment.get("binary_version"), None, f"{location}.signed.environment.binary_version", result)
        if "compatibility_set" in environment:
            _string(environment.get("compatibility_set"), None, f"{location}.signed.environment.compatibility_set", result)
        if "operating_system" in environment:
            _string(environment.get("operating_system"), None, f"{location}.signed.environment.operating_system", result)
        production_equivalent = environment.get("production_equivalent_conditions")
        if production_equivalent is not None and _expect_object(
            production_equivalent,
            f"{location}.signed.environment.production_equivalent_conditions",
            result,
        ):
            string_fields = {
                "provider_service",
                "network_state_before",
                "network_state_after",
                "thermal_state",
                "memory_pressure",
            }
            bool_fields = {
                "coordinator_connected_before",
                "coordinator_connected_after",
                "model_loaded_before",
                "model_loaded_after",
                "thermally_throttled",
            }
            _expect_keys(
                production_equivalent,
                string_fields | bool_fields,
                string_fields | bool_fields,
                f"{location}.signed.environment.production_equivalent_conditions",
                result,
            )
            for field in sorted(string_fields):
                _string(
                    production_equivalent.get(field),
                    None,
                    f"{location}.signed.environment.production_equivalent_conditions.{field}",
                    result,
                )
            for field in sorted(bool_fields):
                _bool_value(
                    production_equivalent.get(field),
                    f"{location}.signed.environment.production_equivalent_conditions.{field}",
                    result,
                )

    repository = signed.get("repository")
    source_commit: str | None = None
    if _expect_object(repository, f"{location}.signed.repository", result):
        _expect_keys(repository, {"name", "commit"}, {"name", "commit"}, f"{location}.signed.repository", result)
        if repository.get("name") != "Augustas11/macprovider":
            result.error(f"{location}.signed.repository.name", "must equal 'Augustas11/macprovider'")
        source_commit = _string(repository.get("commit"), COMMIT_RE, f"{location}.signed.repository.commit", result)
        if source_commit and not _reachable_commit(root, source_commit):
            result.error(f"{location}.signed.repository.commit", f"commit is not reachable: {source_commit}")
        if source_commit and evidence_commits and source_commit not in evidence_commits:
            result.error(f"{location}.signed.repository.commit", "must match this requirement's commit evidence")

    evidence_repository = signed.get("evidence_repository")
    evidence_commit: str | None = None
    if evidence_repository is not None and _expect_object(
        evidence_repository,
        f"{location}.signed.evidence_repository",
        result,
    ):
        _expect_keys(
            evidence_repository,
            {"name", "commit"},
            {"name", "commit"},
            f"{location}.signed.evidence_repository",
            result,
        )
        if evidence_repository.get("name") != "Augustas11/macprovider":
            result.error(
                f"{location}.signed.evidence_repository.name",
                "must equal 'Augustas11/macprovider'",
            )
        evidence_commit = _string(
            evidence_repository.get("commit"),
            COMMIT_RE,
            f"{location}.signed.evidence_repository.commit",
            result,
        )
        if evidence_commit and not _reachable_commit(root, evidence_commit):
            result.error(
                f"{location}.signed.evidence_repository.commit",
                f"commit is not reachable: {evidence_commit}",
            )
        if source_commit and evidence_commit:
            completed = subprocess.run(
                ["git", "merge-base", "--is-ancestor", source_commit, evidence_commit],
                cwd=root,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
            )
            if completed.returncode != 0:
                result.error(
                    f"{location}.signed.evidence_repository.commit",
                    "signed.repository.commit must be an ancestor of the reviewed evidence commit",
                )

    artifact_ids: set[str] = set()
    artifact_records = signed.get("artifacts")
    if not isinstance(artifact_records, list):
        result.error(f"{location}.signed.artifacts", "field 'artifacts' must be an array")
        artifact_records = []
    if not artifact_records:
        result.error(f"{location}.signed.artifacts", "must contain at least one hash-bound artifact")
    for index, artifact in enumerate(artifact_records):
        loc = f"{location}.signed.artifacts[{index}]"
        if not _expect_object(artifact, loc, result):
            continue
        _expect_keys(artifact, {"id", "sha256", "source"}, {"id", "sha256", "source"}, loc, result)
        artifact_id = _string(artifact.get("id"), None, f"{loc}.id", result)
        if artifact_id:
            if artifact_id in artifact_ids:
                result.error(f"{loc}.id", f"duplicate artifact id {artifact_id!r}")
            artifact_ids.add(artifact_id)
        expected_sha = _string(artifact.get("sha256"), SHA256_HEX_RE, f"{loc}.sha256", result)
        artifact_source = _string(artifact.get("source"), None, f"{loc}.source", result)
        if artifact_source:
            source_is_allowed = _source_under_journey_evidence(root, artifact_source)
            if not source_is_allowed:
                result.error(f"{loc}.source", "must be under journeys/evidence/")
            artifact_path = _repository_path(root, artifact_source, f"{loc}.source", result)
            reviewed_artifact_bytes: bytes | None = None
            if evidence_commit and source_is_allowed:
                reviewed_artifact_bytes = _artifact_bytes_at_commit(root, evidence_commit, artifact_source)
                if reviewed_artifact_bytes is None:
                    result.error(
                        f"{loc}.source",
                        "does not exist at signed evidence_repository.commit",
                    )
                elif expected_sha and hashlib.sha256(reviewed_artifact_bytes).hexdigest() != expected_sha:
                    result.error(
                        f"{loc}.sha256",
                        "does not match artifact bytes at signed evidence_repository.commit",
                    )
            if artifact_path is not None:
                try:
                    artifact_bytes = artifact_path.read_bytes()
                except OSError as exc:
                    result.error(f"{loc}.source", f"cannot read artifact source: {exc}")
                else:
                    actual_sha = hashlib.sha256(artifact_bytes).hexdigest()
                    if expected_sha and actual_sha != expected_sha:
                        result.error(f"{loc}.sha256", "does not match artifact source bytes")
                    if reviewed_artifact_bytes is not None and artifact_bytes != reviewed_artifact_bytes:
                        result.error(
                            f"{loc}.source",
                            "does not match artifact bytes at signed evidence_repository.commit",
                        )

    run_result = signed.get("result")
    if _expect_object(run_result, f"{location}.signed.result", result):
        _expect_keys(run_result, {"status"}, {"status", "summary"}, f"{location}.signed.result", result)
        if run_result.get("status") != "pass":
            result.error(f"{location}.signed.result.status", "must equal 'pass'")
        if "summary" in run_result:
            _string(run_result.get("summary"), None, f"{location}.signed.result.summary", result)

    steps = signed.get("steps")
    if not isinstance(steps, list):
        result.error(f"{location}.signed.steps", "field 'steps' must be an array")
        steps = []
    if not steps:
        result.error(f"{location}.signed.steps", "must contain at least one result entry")
    for index, step in enumerate(steps):
        loc = f"{location}.signed.steps[{index}]"
        if not _expect_object(step, loc, result):
            continue
        _expect_keys(step, {"id", "status", "artifacts"}, {"id", "status", "artifacts", "assertion"}, loc, result)
        _string(step.get("id"), None, f"{loc}.id", result)
        if step.get("status") != "pass":
            result.error(f"{loc}.status", "must equal 'pass'")
        step_artifacts = _string_list(step.get("artifacts"), f"{loc}.artifacts", result)
        if not step_artifacts:
            result.error(f"{loc}.artifacts", "must contain at least one artifact reference")
        for artifact_id in step_artifacts:
            if artifact_ids and artifact_id not in artifact_ids:
                result.error(f"{loc}.artifacts", f"unknown artifact reference {artifact_id!r}")
        if "assertion" in step:
            _string(step.get("assertion"), None, f"{loc}.assertion", result)

    redaction = signed.get("redaction")
    if _expect_object(redaction, f"{location}.signed.redaction", result):
        required_redactions = {"secrets_redacted", "operator_identity_redacted", "local_account_names_redacted"}
        _expect_keys(redaction, required_redactions, required_redactions, f"{location}.signed.redaction", result)
        for field_name in sorted(required_redactions):
            if redaction.get(field_name) is not True:
                result.error(f"{location}.signed.redaction.{field_name}", "must be true")

    if journey_id == SPEC016_PAYOUT_JOURNEY_ID or requirement_id == SPEC016_PAYOUT_REQUIREMENT_ID:
        if requirement_id != SPEC016_PAYOUT_REQUIREMENT_ID:
            result.error(f"{location}.signed.requirement_ids", f"SPEC-016 payout journey-result may only promote {SPEC016_PAYOUT_REQUIREMENT_ID}")
        _validate_spec016_payout_journey_result(root, signed, source, journeys, artifact_records, steps, location, result)
    if journey_id == PROVIDER_PREBETA_JOURNEY_ID:
        _validate_provider_prebeta_journey_result(root, signed, [item for item in journeys if isinstance(item, str)], artifact_records, steps, location, result)
    if journey_id == BUYER_PAID_PATH_JOURNEY_ID:
        _validate_buyer_paid_path_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            steps,
            location,
            result,
        )
    if journey_id == BUYER_CRASH_RECOVERY_JOURNEY_ID:
        _validate_buyer_crash_recovery_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            steps,
            location,
            result,
        )
    if journey_id == BUYER_ENFORCE_JOURNEY_ID:
        _validate_buyer_enforce_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            steps,
            location,
            result,
        )
    if journey_id == TRUSTED_POOL_LAYER2_JOURNEY_ID:
        _validate_trusted_pool_layer2_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            artifact_records,
            steps,
            location,
            result,
        )
    if journey_id == TRUSTED_POOL_CREATOR_MVP_JOURNEY_ID:
        _validate_trusted_pool_creator_mvp_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            artifact_records,
            steps,
            location,
            result,
        )
    if journey_id == TRUSTED_POOL_EXTERNAL_RUNTIME_JOURNEY_ID:
        _validate_trusted_pool_external_runtime_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            artifact_records,
            steps,
            location,
            result,
        )
    if journey_id == TRUSTED_POOL_MODEL_JOURNEY_ID:
        _validate_trusted_pool_model_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            artifact_records,
            steps,
            location,
            result,
            root=root,
        )
    if journey_id == LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID:
        _validate_local_consumer_endpoint_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            artifact_records,
            steps,
            location,
            result,
            root=root,
        )
        _validate_local_consumer_evidence_control_mappings(
            root,
            signed,
            implementation_mappings or [],
            location,
            result,
        )

    if journey_id == PROVIDER_BYOM_DISCOVERY_JOURNEY_ID:
        _validate_provider_byom_discovery_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            artifact_records,
            steps,
            location,
            result,
            root=root,
        )
    if journey_id == NETWORK_MODEL_ADMISSION_JOURNEY_ID:
        _validate_network_model_admission_journey_result(
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
            artifact_records,
            steps,
            location,
            result,
            root=root,
        )
    if journey_id in PRIVACY_CLASS_BETA_EVIDENCE_ONLY_JOURNEY_IDS:
        # Re-open the hash-bound evidence and its reviewed bundle, recompute every
        # step and observation, and require the signed payload to equal the
        # builder projection, so a hand-authored payload cannot overclaim.
        for error in _privacy_class_beta_evidence_module().validate_signed_payload(
            root,
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
        ):
            result.error(f"{location}.signed", error)
    if journey_id in NATIVE_MTP_JOURNEY_IDS:
        # Same posture: reopen the committed evidence and its bundle, recompute
        # every digest and observation, and require the builder projection.
        for error in _native_mtp_evidence_module().validate_signed_payload(
            root,
            signed,
            requirement_id,
            [item for item in journeys if isinstance(item, str)],
        ):
            result.error(f"{location}.signed", error)

    return len(result.errors) == before


def _signed_journey_result_satisfies(
    root: Path,
    requirement: dict[str, Any],
    location: str,
    result: ValidationResult,
    trusted_public_key_sha256: str,
    openssl_bin: str,
    emit_errors: bool = True,
) -> bool:
    requirement_id = requirement.get("requirement_id")
    journeys = requirement.get("journeys")
    if not isinstance(requirement_id, str) or not isinstance(journeys, list):
        return False
    evidence_items = requirement.get("evidence", []) if isinstance(requirement.get("evidence"), list) else []
    evidence_commits = {
        evidence.get("artifact", "").split(":", 1)[1]
        for evidence in evidence_items
        if isinstance(evidence, dict)
        and isinstance(evidence.get("artifact"), str)
        and evidence["artifact"].startswith("commit:")
    }
    candidate_errors: list[str] = []
    saw_candidate = False
    for index, evidence in enumerate(evidence_items):
        if not isinstance(evidence, dict):
            continue
        artifact = evidence.get("artifact")
        source = evidence.get("source")
        if (
            isinstance(artifact, str)
            and artifact.startswith("sha256:")
            and isinstance(source, str)
            and _source_under_journey_evidence(root, source)
        ):
            if _looks_like_pool_promotion_transition(root, source):
                saw_candidate = True
                candidate_errors.append(
                    f"{location}.evidence[{index}].source: PoolPromotionTransitionV1 is a sibling production-promotion artifact and cannot satisfy conformant requirements"
                )
                continue
            if not _looks_like_signed_journey_result(root, source):
                continue
            saw_candidate = True
            if _signed_journey_result_journey_id(root, source) == TRUSTED_POOL_LAYER2_JOURNEY_ID:
                candidate_errors.append(
                    f"{location}.evidence[{index}].source: trusted-pool Layer 2 journey-result is evidence-only and cannot satisfy conformant requirements"
                )
                continue
            if _signed_journey_result_journey_id(root, source) in PRIVACY_CLASS_BETA_EVIDENCE_ONLY_JOURNEY_IDS:
                candidate_errors.append(
                    f"{location}.evidence[{index}].source: privacy-class beta journey-result is evidence-only until SPEC-049-R023's staged canary and audits are recorded and cannot satisfy conformant requirements"
                )
                continue
            if _signed_journey_result_journey_id(root, source) == TRUSTED_POOL_CREATOR_MVP_JOURNEY_ID:
                if not _creator_mvp_consumed_authorization(root, source, trusted_public_key_sha256, openssl_bin):
                    candidate_errors.append(
                        f"{location}.evidence[{index}].source: trusted-pool creator MVP journey-result is evidence-only and cannot satisfy conformant requirements"
                    )
                    continue
            candidate_result = ValidationResult()
            if _validate_signed_journey_result(
                root,
                source,
                requirement_id,
                [item for item in journeys if isinstance(item, str)],
                evidence_commits,
                trusted_public_key_sha256,
                openssl_bin,
                f"{location}.evidence[{index}].source",
                candidate_result,
                implementation_mappings=[
                    item for item in requirement.get("implementation", []) if isinstance(item, str)
                ],
            ):
                return True
            candidate_errors.extend(candidate_result.errors)
    if emit_errors:
        if candidate_errors:
            result.errors.extend(candidate_errors)
        elif not saw_candidate:
            result.error(location, "sensitive conformant requirement requires sha256 signed journey-result evidence under journeys/evidence/")
    return False


def _line_bounds(text: str, index: int) -> tuple[int, int]:
    start = text.rfind("\n", 0, index) + 1
    end = text.find("\n", index)
    if end == -1:
        end = len(text)
    return start, end


def _find_brace_block_end(text: str, open_brace: int) -> int | None:
    depth = 0
    index = open_brace
    in_line_comment = False
    in_block_comment = False
    in_string: str | None = None
    while index < len(text):
        character = text[index]
        next_character = text[index + 1] if index + 1 < len(text) else ""
        if in_line_comment:
            if character == "\n":
                in_line_comment = False
            index += 1
            continue
        if in_block_comment:
            if character == "*" and next_character == "/":
                in_block_comment = False
                index += 2
            else:
                index += 1
            continue
        if in_string is not None:
            if character == "\\" and in_string != "`":
                index += 2
                continue
            if character == in_string:
                in_string = None
            index += 1
            continue
        if character == "/" and next_character == "/":
            in_line_comment = True
            index += 2
            continue
        if character == "/" and next_character == "*":
            in_block_comment = True
            index += 2
            continue
        if character in {'"', "'", "`"}:
            in_string = character
            index += 1
            continue
        if character == "{":
            depth += 1
        elif character == "}":
            depth -= 1
            if depth == 0:
                line_end = text.find("\n", index)
                return len(text) if line_end == -1 else line_end
        index += 1
    return None


def _shell_uncommented_line(line: str) -> str:
    index = 0
    in_single = False
    in_double = False
    in_backtick = False
    while index < len(line):
        character = line[index]
        if character == "\\" and not in_single:
            index += 2
            continue
        if in_single:
            if character == "'":
                in_single = False
            index += 1
            continue
        if in_double:
            if character == '"':
                in_double = False
            elif character == "`":
                in_backtick = not in_backtick
            index += 1
            continue
        if in_backtick:
            if character == "`":
                in_backtick = False
            index += 1
            continue
        if character == "'":
            in_single = True
        elif character == '"':
            in_double = True
        elif character == "`":
            in_backtick = True
        elif character == "#":
            return line[:index]
        index += 1
    return line


def _shell_mask_quoted(line: str) -> str:
    chars = list(line)
    index = 0
    in_single = False
    in_double = False
    in_backtick = False
    while index < len(chars):
        character = chars[index]
        if character == "\\" and not in_single:
            if index + 1 < len(chars):
                chars[index] = " "
                chars[index + 1] = " "
            index += 2
            continue
        if in_single:
            if character == "'":
                in_single = False
            chars[index] = " "
            index += 1
            continue
        if in_double:
            if character == '"':
                in_double = False
            chars[index] = " "
            index += 1
            continue
        if in_backtick:
            if character == "`":
                in_backtick = False
            chars[index] = " "
            index += 1
            continue
        if character == "'":
            in_single = True
            chars[index] = " "
        elif character == '"':
            in_double = True
            chars[index] = " "
        elif character == "`":
            in_backtick = True
            chars[index] = " "
        index += 1
    return "".join(chars)


def _shell_heredoc_delimiters(line: str) -> list[tuple[str, bool]]:
    delimiters: list[tuple[str, bool]] = []
    for match in re.finditer(r"<<(-)?\s*(?:'([^']+)'|\"([^\"]+)\"|\\?([A-Za-z_][A-Za-z0-9_]*))", line):
        delimiters.append((match.group(2) or match.group(3) or match.group(4), bool(match.group(1))))
    return delimiters


def _shell_line_continues(line: str) -> bool:
    return _shell_uncommented_line(line).rstrip().endswith("\\")


def _shell_invokes_python(command: str) -> bool:
    active = _shell_uncommented_line(command)
    for segment in re.split(r"(?:^|\$\(|[;|&({])", active):
        words = re.findall(r"[A-Za-z_][A-Za-z0-9_./=-]*", segment)
        index = 0
        while index < len(words) and re.match(r"[A-Za-z_][A-Za-z0-9_]*=", words[index]):
            index += 1
        if index < len(words) and words[index] in {"exec", "command"}:
            index += 1
        if index < len(words) and re.fullmatch(r"(?:python|python3|python3\.[0-9]+)", Path(words[index]).name):
            return True
    return False


def _shell_materializes_script(command: str) -> bool:
    active = _shell_uncommented_line(command)
    if (
        "<<" in active
        and re.search(r"\bwrite_atomic_install_file\b", active)
        and "WATCHDOG_PATH" in active
    ):
        return True
    if ">" not in active or "<<" not in active:
        return False
    targets = [
        match.group(1) or match.group(2) or match.group(3)
        for match in re.finditer(r"(?:^|\s)(?:>|>>)\s*(?:\"([^\"]+)\"|'([^']+)'|([^\s<>&;|]+))", active)
    ]
    material_targets = [
        target
        for target in targets
        if target not in {"/dev/null", "null"}
        and (
            "WATCHDOG_PATH" in target
            or "watchdog" in target.lower()
            or target.endswith((".sh", ".bash", ".zsh"))
        )
    ]
    if not material_targets:
        return False
    for segment in re.split(r"(?:^|[;|&({])", active):
        words = re.findall(r"[A-Za-z_][A-Za-z0-9_./=-]*", segment)
        index = 0
        while index < len(words) and re.match(r"[A-Za-z_][A-Za-z0-9_]*=", words[index]):
            index += 1
        if index < len(words) and words[index] == "cat":
            return True
    return False


def _find_shell_brace_block_end(text: str, open_brace: int) -> int | None:
    line_start = text.rfind("\n", 0, open_brace) + 1
    cursor = line_start
    depth = 0
    heredocs: list[tuple[str, bool]] = []
    while cursor < len(text):
        line_end = text.find("\n", cursor)
        if line_end == -1:
            line_end = len(text)
            line = text[cursor:line_end]
            next_cursor = line_end
        else:
            line = text[cursor:line_end]
            next_cursor = line_end + 1
        if heredocs:
            delimiter, strip_tabs = heredocs[0]
            candidate = line.lstrip("\t") if strip_tabs else line
            if candidate == delimiter:
                heredocs.pop(0)
            cursor = next_cursor
            continue
        active_line = _shell_uncommented_line(line)
        segment_start = max(0, open_brace - cursor) if cursor == line_start else 0
        segment = active_line[segment_start:]
        masked_segment = _shell_mask_quoted(segment)
        for offset, character in enumerate(masked_segment, start=segment_start):
            if character == "{":
                depth += 1
            elif character == "}":
                depth -= 1
                if depth == 0:
                    return line_end
                if depth < 0:
                    return None
        heredocs.extend(_shell_heredoc_delimiters(active_line))
        cursor = next_cursor
    return None


def _line_before(text: str, index: int) -> str:
    return text[text.rfind("\n", 0, index) + 1:index].strip()


def _block_kind_for_open_brace(text: str, open_brace: int, suffix: str) -> str:
    line = _line_before(text, open_brace)
    if suffix == ".swift":
        modifiers = r"(?:(?:private|public|internal|fileprivate|static|mutating|nonisolated|final|lazy|override|open|required|convenience)\s+)*"
        if re.match(rf"{modifiers}(?:struct|enum|actor|class|extension)\b", line):
            return "type"
        if re.match(rf"{modifiers}(?:func|init)\b", line):
            return "function"
    if suffix == ".go":
        if re.match(r"func\s+(?:\([^)]*\)\s*)?[A-Za-z_][A-Za-z0-9_]*\s*\(", line):
            return "function"
        if re.match(r"type\s+[A-Za-z_][A-Za-z0-9_]*\s+(?:struct|interface)\b", line):
            return "type"
    return "block"


def _block_stack_at(text: str, limit: int, suffix: str) -> list[str]:
    stack: list[str] = []
    index = 0
    in_line_comment = False
    in_block_comment = False
    in_string: str | None = None
    while index < limit:
        character = text[index]
        next_character = text[index + 1] if index + 1 < limit else ""
        if in_line_comment:
            if character == "\n":
                in_line_comment = False
            index += 1
            continue
        if in_block_comment:
            if character == "*" and next_character == "/":
                in_block_comment = False
                index += 2
            else:
                index += 1
            continue
        if in_string is not None:
            if character == "\\" and in_string != "`":
                index += 2
                continue
            if character == in_string:
                in_string = None
            index += 1
            continue
        if character == "/" and next_character == "/":
            in_line_comment = True
            index += 2
            continue
        if character == "/" and next_character == "*":
            in_block_comment = True
            index += 2
            continue
        if character in {'"', "'", "`"}:
            in_string = character
            index += 1
            continue
        if character == "{":
            stack.append(_block_kind_for_open_brace(text, index, suffix))
        elif character == "}" and stack:
            stack.pop()
        index += 1
    return stack


_SWIFT_IF_RE = re.compile(r"#if\b")
_SWIFT_ENDIF_RE = re.compile(r"#endif\b")
_SWIFT_IF_FALSE_RE = re.compile(r"#if\s+false\b")


@functools.lru_cache(maxsize=256)
def _inactive_line_starts(text: str, suffix: str) -> frozenset[int]:
    if suffix == ".sh":
        return frozenset()
    inactive: set[int] = set()
    line_start = 0
    index = 0
    n = len(text)
    in_line_comment = False
    in_block_comment = False
    in_string: str | None = None
    swift_inactive_depth = 0
    is_swift = suffix == ".swift"
    while index < n:
        if index == line_start:
            line_end = text.find("\n", index)
            if line_end == -1:
                line_end = n
            if is_swift:
                line_text = text[index:line_end].strip()
                if swift_inactive_depth:
                    inactive.add(line_start)
                    if _SWIFT_IF_RE.match(line_text):
                        swift_inactive_depth += 1
                    elif _SWIFT_ENDIF_RE.match(line_text):
                        swift_inactive_depth -= 1
                elif _SWIFT_IF_FALSE_RE.match(line_text):
                    inactive.add(line_start)
                    swift_inactive_depth = 1
            if in_block_comment or in_string is not None:
                inactive.add(line_start)
        if in_line_comment:
            nl = text.find("\n", index)
            if nl == -1:
                break
            in_line_comment = False
            line_start = nl + 1
            index = nl + 1
            continue
        character = text[index]
        next_character = text[index + 1] if index + 1 < n else ""
        if in_block_comment:
            if character == "*" and next_character == "/":
                in_block_comment = False
                index += 2
            else:
                if character == "\n":
                    line_start = index + 1
                index += 1
            continue
        if in_string is not None:
            if in_string == '"""' and character == '"' and text.startswith('"""', index):
                in_string = None
                index += 3
                continue
            if character == "\\" and in_string in {'"', "'"}:
                index += 2
                continue
            if in_string != '"""' and character == in_string:
                in_string = None
            if character == "\n":
                line_start = index + 1
            index += 1
            continue
        if character == "/" and next_character == "/":
            in_line_comment = True
            index += 2
            continue
        if character == "/" and next_character == "*":
            in_block_comment = True
            index += 2
            continue
        if is_swift and character == '"' and text.startswith('"""', index):
            in_string = '"""'
            index += 3
            continue
        if character in {'"', "'", "`"}:
            in_string = character
            index += 1
            continue
        if character == "\n":
            line_start = index + 1
        index += 1
    return frozenset(inactive)


def _declaration_scope_allows(text: str, cursor: int, suffix: str) -> bool:
    stack = _block_stack_at(text, cursor, suffix)
    if suffix == ".go":
        return not stack or stack == ["type"]
    if suffix == ".swift":
        return not stack or stack == ["type"]
    return True


def _declaration_may_have_brace_body(line: str, suffix: str) -> bool:
    stripped = line.strip()
    if suffix == ".go":
        return bool(re.match(r"(?:func|type)\b", stripped))
    modifiers = r"(?:(?:private|public|internal|fileprivate|static|mutating|nonisolated|final|lazy|override|open|required|convenience)\s+)*"
    return bool(re.match(rf"{modifiers}(?:func|init|struct|enum|actor|class|extension)\b", stripped))


def _find_balanced_initializer_end(text: str, start: int, line_end: int) -> int | None:
    assignment = text.find("=", start, line_end)
    if assignment == -1:
        return None
    pairs = {"[": "]", "(": ")", "{": "}"}
    closers = {value: key for key, value in pairs.items()}
    stack: list[str] = []
    index = assignment + 1
    in_line_comment = False
    in_block_comment = False
    in_string: str | None = None
    while index < len(text):
        character = text[index]
        next_character = text[index + 1] if index + 1 < len(text) else ""
        if in_line_comment:
            if character == "\n":
                in_line_comment = False
            index += 1
            continue
        if in_block_comment:
            if character == "*" and next_character == "/":
                in_block_comment = False
                index += 2
            else:
                index += 1
            continue
        if in_string is not None:
            if character == "\\" and in_string != "`":
                index += 2
                continue
            if character == in_string:
                in_string = None
            index += 1
            continue
        if character == "/" and next_character == "/":
            in_line_comment = True
            index += 2
            continue
        if character == "/" and next_character == "*":
            in_block_comment = True
            index += 2
            continue
        if character in {'"', "'", "`"}:
            in_string = character
            index += 1
            continue
        if character in pairs:
            stack.append(character)
        elif character in closers:
            if stack and stack[-1] == closers[character]:
                stack.pop()
                if not stack:
                    end = text.find("\n", index)
                    return len(text) if end == -1 else end
            elif not stack:
                return None
        elif character == "\n" and not stack:
            return None
        index += 1
    return None


def _extract_indented_block(text: str, line_start: int, line_end: int) -> str:
    line = text[line_start:line_end]
    stripped = line.lstrip(" ")
    if not stripped.startswith(("def ", "async def ", "class ")):
        return line.rstrip()
    indent = len(line) - len(stripped)
    end = line_end
    cursor = line_end + 1 if line_end < len(text) else len(text)
    while cursor < len(text):
        next_end = text.find("\n", cursor)
        if next_end == -1:
            next_end = len(text)
        next_line = text[cursor:next_end]
        if next_line.strip():
            next_indent = len(next_line) - len(next_line.lstrip(" "))
            if next_indent <= indent:
                break
        end = next_end
        cursor = next_end + 1 if next_end < len(text) else len(text)
    return text[line_start:end].rstrip()


def _python_selector_names(selector: str) -> set[str]:
    names: set[str] = set()
    stripped = selector.strip()
    for prefix in ("async def ", "def ", "class "):
        if stripped.startswith(prefix):
            match = re.match(rf"{re.escape(prefix)}([A-Za-z_][A-Za-z0-9_]*)", stripped)
            if match:
                names.add(match.group(1))
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", stripped):
        names.add(stripped)
    return names


def _python_node_source(lines: list[str], node: ast.AST) -> str | None:
    start_lineno = getattr(node, "lineno", None)
    end_lineno = getattr(node, "end_lineno", None)
    if not isinstance(start_lineno, int) or not isinstance(end_lineno, int):
        return None
    decorator_lines = [decorator.lineno for decorator in getattr(node, "decorator_list", [])]
    if decorator_lines:
        start_lineno = min(start_lineno, *decorator_lines)
    return "\n".join(lines[start_lineno - 1:end_lineno]).rstrip()


def _python_assigned_names(node: ast.AST) -> set[str]:
    targets: list[ast.AST] = []
    if isinstance(node, ast.Assign):
        targets = list(node.targets)
    elif isinstance(node, ast.AnnAssign):
        targets = [node.target]
    elif isinstance(node, ast.AugAssign):
        targets = [node.target]
    names: set[str] = set()
    for target in targets:
        if isinstance(target, ast.Name):
            names.add(target.id)
    return names


def _extract_embedded_python_mapping_fragments(text: str, selector: str, *, _depth: int = 0) -> list[str]:
    selector_names = _python_selector_names(selector)
    if not selector_names:
        return []
    stripped_selector = selector.strip()
    if not stripped_selector.startswith(("def ", "async def ", "class ")):
        return []
    python_bodies: list[tuple[int, str]] = []
    generated_shell_bodies: list[str] = []
    logical_command_parts: list[str] = []
    cursor = 0
    heredocs: list[tuple[str, bool, bool, bool, int, list[str]]] = []
    while cursor < len(text):
        line_end = text.find("\n", cursor)
        if line_end == -1:
            line_end = len(text)
        line = text[cursor:line_end]
        next_cursor = line_end + 1 if line_end < len(text) else len(text)
        if heredocs:
            delimiter, strip_tabs, is_python, is_generated_shell, body_start, body_lines = heredocs[0]
            candidate = line.lstrip("\t") if strip_tabs else line
            if candidate == delimiter:
                if is_python:
                    python_bodies.append((body_start, "\n".join(body_lines)))
                elif is_generated_shell:
                    generated_shell_bodies.append("\n".join(body_lines))
                heredocs.pop(0)
            else:
                body_lines.append(line)
            cursor = next_cursor
            continue
        active_line = _shell_uncommented_line(line)
        command_context = "\n".join([*logical_command_parts, active_line])
        command_is_python = _shell_invokes_python(active_line) or _shell_invokes_python(command_context)
        command_is_generated_shell = _shell_materializes_script(active_line) or _shell_materializes_script(command_context)
        for delimiter, strip_tabs in _shell_heredoc_delimiters(active_line):
            heredocs.append((delimiter, strip_tabs, command_is_python, command_is_generated_shell, next_cursor, []))
        if _shell_line_continues(line):
            logical_command_parts.append(active_line.rstrip()[:-1])
        else:
            logical_command_parts = []
        cursor = next_cursor
    fragments: list[str] = []
    for body_start, body in python_bodies:
        cursor = 0
        while cursor < len(body):
            line_end = body.find("\n", cursor)
            if line_end == -1:
                line_end = len(body)
            line = body[cursor:line_end]
            stripped = line.lstrip(" ")
            if stripped.startswith(("def ", "async def ", "class ")):
                match = re.match(r"(?:async\s+def|def|class)\s+([A-Za-z_][A-Za-z0-9_]*)", stripped)
                if match and match.group(1) in selector_names:
                    fragments.append(_extract_indented_block(body, cursor, line_end))
            cursor = line_end + 1
    if _depth < 3:
        for shell_body in generated_shell_bodies:
            fragments.extend(_extract_embedded_python_mapping_fragments(shell_body, selector, _depth=_depth + 1))
    return fragments


def _embedded_python_selector_requires_declaration(selector: str) -> bool:
    return selector.strip().startswith(("def ", "async def ", "class "))


def _extract_python_mapping_fragment(text: str, selector: str) -> str | None:
    selector_names = _python_selector_names(selector)
    if not selector_names:
        return None
    try:
        tree = ast.parse(text)
    except SyntaxError:
        return None
    lines = text.splitlines()
    fragments: list[str] = []
    for node in tree.body:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and node.name in selector_names:
            fragment = _python_node_source(lines, node)
            if fragment is not None:
                fragments.append(fragment)
        if _python_assigned_names(node) & selector_names:
            fragment = _python_node_source(lines, node)
            if fragment is not None:
                fragments.append(fragment)
    if len(fragments) != 1:
        return None
    return fragments[0]


@functools.lru_cache(maxsize=4096)
def _selector_identifier(selector: str) -> str | None:
    stripped = selector.strip()
    for pattern in (
        r"(?:func|type|var|const)\s+(?:\([^)]*\)\s*)?([A-Za-z_][A-Za-z0-9_]*)",
        r"(?:static\s+)?(?:func|let|var|struct|enum|actor|class)\s+([A-Za-z_][A-Za-z0-9_]*)",
        r"([A-Za-z_][A-Za-z0-9_]*)\s+[^=]+",
    ):
        match = re.search(pattern, stripped)
        if match:
            return match.group(1)
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", stripped):
        return stripped
    return None


def _go_build_context(text: str) -> str:
    context: list[str] = []
    cursor = 0
    while cursor < len(text):
        line_end = text.find("\n", cursor)
        if line_end == -1:
            line_end = len(text)
        line = text[cursor:line_end]
        stripped = line.strip()
        if stripped.startswith("package "):
            break
        if stripped.startswith("//go:build ") or stripped.startswith("// +build "):
            context.append(line.rstrip())
        cursor = line_end + 1
    return "\n".join(context)


def _swift_conditional_context_at(text: str, limit: int) -> str:
    inactive_lines = _inactive_line_starts(text, ".swift")
    stack: list[str] = []
    cursor = 0
    while cursor < limit:
        line_end = text.find("\n", cursor)
        if line_end == -1 or line_end > limit:
            line_end = limit
        line = text[cursor:line_end]
        stripped = line.strip()
        if cursor not in inactive_lines and stripped.startswith("#"):
            if re.match(r"#if\b", stripped):
                stack.append(line.rstrip())
            elif re.match(r"#(?:elseif|else)\b", stripped):
                if stack:
                    stack[-1] = line.rstrip()
            elif re.match(r"#endif\b", stripped):
                if stack:
                    stack.pop()
        if line_end >= limit or line_end == len(text):
            break
        cursor = line_end + 1
    return "\n".join(stack)


def _declaration_build_context(text: str, cursor: int, suffix: str) -> str:
    if suffix == ".go":
        return _go_build_context(text)
    if suffix == ".swift":
        return _swift_conditional_context_at(text, cursor)
    return ""


def _fragment_with_context(context: str, fragment: str) -> str:
    if not context:
        return fragment
    return f"{context}\n{fragment}"


def _go_declaration_line_matches(line: str, selector: str) -> bool:
    stripped = line.strip()
    if stripped.startswith(("//", "/*", "*")):
        return False
    selector_stripped = selector.strip()
    if re.match(r"(?:func|type|var|const)\s+", selector_stripped):
        return re.sub(r"\s+", " ", stripped).startswith(re.sub(r"\s+", " ", selector_stripped))
    identifier = _selector_identifier(selector)
    if identifier is None:
        return False
    escaped = re.escape(identifier)
    return any(
        re.match(pattern, stripped)
        for pattern in (
            rf"func\s+(?:\([^)]*\)\s*)?{escaped}\b\s*\(",
            rf"type\s+{escaped}\b",
            rf"(?:var|const)\s+{escaped}\b",
            rf"{escaped}\b\s*=",
            rf"{escaped}\b\s+[^=]+$",
        )
    )


_SWIFT_MODIFIERS = r"(?:(?:private|public|internal|fileprivate|static|mutating|nonisolated|final|lazy|override|open|required|convenience)\s+)*"
_SWIFT_DECL_SELECTOR_RE = re.compile(rf"{_SWIFT_MODIFIERS}(?:func|let|var|struct|enum|actor|class)\s+")
_WHITESPACE_RE = re.compile(r"\s+")


@functools.lru_cache(maxsize=512)
def _swift_selector_matchers(selector: str) -> tuple[str | None, str | None, tuple[re.Pattern[str], ...]]:
    selector_stripped = selector.strip()
    if _SWIFT_DECL_SELECTOR_RE.match(selector_stripped):
        normalized = _WHITESPACE_RE.sub(" ", selector_stripped)
        return normalized, None, ()
    identifier = _selector_identifier(selector)
    if identifier is None:
        return None, None, ()
    escaped = re.escape(identifier)
    patterns = (
        re.compile(rf"{_SWIFT_MODIFIERS}func\s+{escaped}\b\s*\("),
        re.compile(rf"{_SWIFT_MODIFIERS}(?:let|var)\s+{escaped}\b"),
        re.compile(rf"{_SWIFT_MODIFIERS}(?:struct|enum|actor|class)\s+{escaped}\b"),
    )
    return None, identifier, patterns


def _swift_declaration_line_matches(line: str, selector: str) -> bool:
    stripped = line.strip()
    if not stripped or stripped.startswith(("//", "/*", "*")):
        return False
    normalized_prefix, identifier, patterns = _swift_selector_matchers(selector)
    if normalized_prefix is not None:
        return _WHITESPACE_RE.sub(" ", stripped).startswith(normalized_prefix)
    if identifier is None or identifier not in stripped:
        return False
    return any(pattern.match(stripped) for pattern in patterns)


def _extract_declaration_fragment(text: str, selector: str, relative: str) -> str | None:
    suffix = Path(relative).suffix
    matcher = _go_declaration_line_matches if suffix == ".go" else _swift_declaration_line_matches
    inactive_lines = _inactive_line_starts(text, suffix)
    fragments: list[str] = []
    cursor = 0
    while cursor < len(text):
        line_end = text.find("\n", cursor)
        if line_end == -1:
            line_end = len(text)
        line = text[cursor:line_end]
        if cursor not in inactive_lines and matcher(line, selector) and _declaration_scope_allows(text, cursor, suffix):
            context = _declaration_build_context(text, cursor, suffix)
            if _declaration_may_have_brace_body(line, suffix):
                declaration_window_end = min(len(text), line_end + 1024)
                open_brace = text.find("{", cursor, declaration_window_end)
                if open_brace != -1:
                    block_end = _find_brace_block_end(text, open_brace)
                    if block_end is not None:
                        fragments.append(_fragment_with_context(context, text[cursor:block_end].rstrip()))
                        cursor = line_end + 1
                        continue
            balanced_end = _find_balanced_initializer_end(text, cursor, line_end)
            if balanced_end is not None:
                fragments.append(_fragment_with_context(context, text[cursor:balanced_end].rstrip()))
            else:
                fragments.append(_fragment_with_context(context, line.rstrip()))
        cursor = line_end + 1
    if len(fragments) != 1:
        return None
    return fragments[0]


def _shell_selector_name(selector: str) -> str | None:
    stripped = selector.strip()
    for pattern in (
        r"function\s+([A-Za-z_][A-Za-z0-9_]*)",
        r"([A-Za-z_][A-Za-z0-9_]*)\s*\(\s*\)",
    ):
        match = re.fullmatch(pattern, stripped)
        if match:
            return match.group(1)
    if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", stripped):
        return stripped
    return None


def _shell_selector_requires_function(selector: str) -> bool:
    stripped = selector.strip()
    return bool(re.fullmatch(r"function\s+[A-Za-z_][A-Za-z0-9_]*", stripped) or re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*\s*\(\s*\)", stripped))


def _extract_shell_mapping_fragments(text: str, selector: str) -> list[str]:
    name = _shell_selector_name(selector)
    if name is None:
        return []
    inactive_lines = _inactive_line_starts(text, ".sh")
    escaped = re.escape(name)
    fragments: list[str] = []
    cursor = 0
    while cursor < len(text):
        line_end = text.find("\n", cursor)
        if line_end == -1:
            line_end = len(text)
        line = text[cursor:line_end]
        stripped = line.strip()
        if (
            cursor not in inactive_lines
            and not stripped.startswith("#")
            and re.match(rf"(?:function\s+{escaped}\b|{escaped}\s*\(\s*\))", stripped)
        ):
            open_brace = text.find("{", cursor, min(len(text), line_end + 256))
            if open_brace == -1:
                fragments.append(line.rstrip())
            else:
                block_end = _find_shell_brace_block_end(text, open_brace)
                if block_end is not None:
                    fragments.append(text[cursor:block_end].rstrip())
        cursor = line_end + 1
    return fragments


def _extract_shell_mapping_fragment(text: str, selector: str) -> str | None:
    fragments = _extract_shell_mapping_fragments(text, selector)
    if len(fragments) != 1:
        return None
    return fragments[0]


def _extract_text_anchor_fragment(text: str, selector: str) -> str | None:
    index = text.find(selector)
    if index == -1:
        return None
    line_start, line_end = _line_bounds(text, index)
    return text[line_start:line_end].rstrip()


def _extract_mapping_fragment(text: str, selector: str, relative: str) -> str | None:
    suffix = Path(relative).suffix
    if suffix == ".py":
        return _extract_python_mapping_fragment(text, selector)
    if suffix in {".go", ".swift"}:
        return _extract_declaration_fragment(text, selector, relative)
    if suffix == ".sh":
        function_fragments = _extract_shell_mapping_fragments(text, selector)
        if len(function_fragments) == 1:
            return function_fragments[0]
        if function_fragments or _shell_selector_requires_function(selector):
            return None
        embedded_python_fragments = _extract_embedded_python_mapping_fragments(text, selector)
        if len(embedded_python_fragments) == 1:
            return embedded_python_fragments[0]
        if embedded_python_fragments or _embedded_python_selector_requires_declaration(selector):
            return None
        return _extract_text_anchor_fragment(text, selector)
    return _extract_text_anchor_fragment(text, selector)


@functools.lru_cache(maxsize=4096)
def _mapping_selector_resolves(text: str, selector: str, relative: str) -> str | None:
    return _extract_mapping_fragment(text, selector, relative)


def _commit_mapping_selector_matches_current(root: Path, commit: str, mapping: str) -> bool:
    relative = _mapping_file(mapping)
    selector = _mapping_selector(mapping)
    if not selector:
        return False
    try:
        current_path = (root / relative).resolve()
        current_path.relative_to(root.resolve())
    except (OSError, ValueError):
        return False
    completed = subprocess.run(
        ["git", "show", f"{commit}:{relative}"],
        cwd=root,
        capture_output=True,
        check=False,
    )
    if completed.returncode != 0:
        return False
    try:
        committed = completed.stdout.decode("utf-8")
        current = current_path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return False
    committed_fragment = _mapping_selector_resolves(committed, selector, relative)
    current_fragment = _mapping_selector_resolves(current, selector, relative)
    return committed_fragment is not None and committed_fragment == current_fragment


def _validate_evidence_list(root: Path, value: Any, location: str, result: ValidationResult, *, split_repo: bool = False) -> None:
    if not isinstance(value, list):
        result.error(location, "field 'evidence' must be an array")
        return
    for index, item in enumerate(value):
        _validate_evidence(root, item, f"{location}[{index}]", result, split_repo=split_repo)


def _parse_spec_header(path: Path, result: ValidationResult) -> tuple[str, str, str] | None:
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except UnicodeDecodeError as exc:
        result.error(str(path), f"invalid UTF-8: {exc}")
        return None
    except OSError as exc:
        result.error(str(path), f"cannot read: {exc}")
        return None
    if not lines:
        result.error(str(path), "empty SPEC file")
        return None
    title_match = TITLE_RE.match(lines[0].strip())
    if title_match is None:
        result.error(str(path), "first line must be '# SPEC-NNN - Title'")
        return None
    version: str | None = None
    for line in lines[:15]:
        clean = line.replace("*", "").strip()
        match = VERSION_RE.match(clean) or STATUS_VERSION_RE.match(clean)
        if match:
            version = match.group(1).rstrip(".,;")
            break
    if version is None:
        result.error(str(path), "missing version header in first 15 lines")
        return None
    return title_match.group(1), title_match.group(2).strip(), version


def _git_show_json(root: Path, commit: str, relative: str) -> Any | None:
    completed = subprocess.run(
        ["git", "show", f"{commit}:{relative}"],
        cwd=root,
        capture_output=True,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        return None
    try:
        return json.loads(completed.stdout, object_pairs_hook=_unique_json_object)
    except (DuplicateJSONKeyError, json.JSONDecodeError):
        return None


def _validate_base_manifest_immutability(
    root: Path,
    base_ref: str | None,
    authority: dict[str, Any],
    conformance: dict[str, Any],
    result: ValidationResult,
) -> None:
    if not base_ref:
        return
    base_authority = _git_show_json(root, base_ref, "specs/AUTHORITY.json")
    base_conformance = _git_show_json(root, base_ref, "specs/CONFORMANCE.json")
    if not isinstance(base_authority, dict):
        result.error("base-ref", f"cannot load specs/AUTHORITY.json from {base_ref!r}")
        return
    if not isinstance(base_conformance, dict):
        result.error("base-ref", f"cannot load specs/CONFORMANCE.json from {base_ref!r}")
        return

    head_domains = {
        item.get("id"): item
        for item in authority.get("domains", [])
        if isinstance(item, dict) and isinstance(item.get("id"), str)
    }
    for item in base_authority.get("domains", []):
        if not isinstance(item, dict) or not isinstance(item.get("id"), str):
            continue
        domain_id = item["id"]
        head = head_domains.get(domain_id)
        if head is None:
            result.error("specs/AUTHORITY.json", f"authority domain {domain_id!r} removed from structured tombstone ledger")
            continue
        if head.get("owner_spec") != item.get("owner_spec"):
            result.error("specs/AUTHORITY.json", f"authority domain {domain_id!r} owner changed from {item.get('owner_spec')} to {head.get('owner_spec')}")
        if item.get("status") == "deprecated" and head.get("status") != "deprecated":
            result.error("specs/AUTHORITY.json", f"authority domain {domain_id!r} revived from deprecated to {head.get('status')}")

    head_specs = {
        item.get("spec_id"): item
        for item in conformance.get("specs", [])
        if isinstance(item, dict) and isinstance(item.get("spec_id"), str)
    }
    for item in base_conformance.get("specs", []):
        if not isinstance(item, dict) or not isinstance(item.get("spec_id"), str):
            continue
        spec_id = item["spec_id"]
        head = head_specs.get(spec_id)
        if head is None:
            result.error("specs/CONFORMANCE.json", f"SPEC record {spec_id} removed from structured tombstone ledger")
            continue
        if head.get("owner") != item.get("owner"):
            result.error("specs/CONFORMANCE.json", f"SPEC record {spec_id} owner changed from {item.get('owner')} to {head.get('owner')}")
        base_status = item.get("status")
        head_status = head.get("status")
        if base_status == "deprecated" and head_status != "deprecated":
            result.error("specs/CONFORMANCE.json", f"SPEC record {spec_id} revived from deprecated to {head_status}")
        elif isinstance(base_status, str) and isinstance(head_status, str) and head_status != "deprecated":
            base_rank = LIFECYCLE_RANK.get(base_status)
            head_rank = LIFECYCLE_RANK.get(head_status)
            if base_rank is not None and head_rank is not None and head_rank < base_rank:
                result.error("specs/CONFORMANCE.json", f"SPEC record {spec_id} lifecycle regressed from {base_status} to {head_status}")

    head_requirements = {
        item.get("requirement_id"): item
        for item in conformance.get("requirements", [])
        if isinstance(item, dict) and isinstance(item.get("requirement_id"), str)
    }
    for item in base_conformance.get("requirements", []):
        if not isinstance(item, dict) or not isinstance(item.get("requirement_id"), str):
            continue
        requirement_id = item["requirement_id"]
        head = head_requirements.get(requirement_id)
        if head is None:
            result.error("specs/CONFORMANCE.json", f"requirement ID {requirement_id} removed from structured tombstone ledger")
            continue
        if head.get("spec_id") != item.get("spec_id"):
            result.error("specs/CONFORMANCE.json", f"requirement ID {requirement_id} moved from {item.get('spec_id')} to {head.get('spec_id')}")


def _canonical_spec_files(root: Path, result: ValidationResult) -> dict[str, Path]:
    specs: dict[str, Path] = {}
    for path in sorted((root / "specs").glob("SPEC-*.md")):
        header = _parse_spec_header(path, result)
        if header is None:
            continue
        match = re.match(r"SPEC-(\d{3})-", path.name)
        if match is None:
            result.error(str(path), "canonical SPEC filename must start with SPEC-NNN-")
            continue
        spec_id = f"SPEC-{match.group(1)}"
        header_spec_id = header[0]
        if header_spec_id != spec_id:
            result.error(str(path.relative_to(root)), f"header spec ID {header_spec_id} does not match filename {spec_id}")
        if spec_id in specs:
            result.error("specs", f"duplicate canonical SPEC file for {spec_id}")
        specs[spec_id] = path
    return specs


def _validate_authority_schema(authority: Any, result: ValidationResult) -> list[dict[str, Any]]:
    if not _expect_object(authority, "specs/AUTHORITY.json", result):
        return []
    _expect_keys(
        authority,
        {"$schema", "schema_version", "baseline", "domains"},
        {"$schema", "schema_version", "baseline", "domains"},
        "specs/AUTHORITY.json",
        result,
    )
    if authority.get("$schema") != AUTHORITY_SCHEMA_PATH:
        result.error("specs/AUTHORITY.json.$schema", f"must equal {AUTHORITY_SCHEMA_PATH!r}")
    if authority.get("schema_version") != "spec-authority-v1":
        result.error("specs/AUTHORITY.json.schema_version", "must equal 'spec-authority-v1'")
    _validate_baseline(authority.get("baseline"), "specs/AUTHORITY.json.baseline", result)
    domains = authority.get("domains")
    if not isinstance(domains, list):
        result.error("specs/AUTHORITY.json.domains", "field 'domains' must be an array")
        return []
    for index, domain in enumerate(domains):
        loc = f"specs/AUTHORITY.json.domains[{index}]"
        if not _expect_object(domain, loc, result):
            continue
        _expect_keys(
            domain,
            {"id", "owner_spec", "consumers", "status", "requires_signed_journey_result", "owner", "issue"},
            {"id", "owner_spec", "consumers", "status", "requires_signed_journey_result", "owner", "issue"},
            loc,
            result,
        )
        _string(domain.get("id"), DOMAIN_RE, f"{loc}.id", result)
        _string(domain.get("owner_spec"), SPEC_ID_RE, f"{loc}.owner_spec", result)
        _string_list(domain.get("consumers"), f"{loc}.consumers", result, SPEC_ID_RE)
        if domain.get("status") not in AUTHORITY_STATES:
            result.error(f"{loc}.status", f"invalid authority status {domain.get('status')!r}")
        if not isinstance(domain.get("requires_signed_journey_result"), bool):
            result.error(f"{loc}.requires_signed_journey_result", "must be a boolean")
        _string(domain.get("owner"), OWNER_RE, f"{loc}.owner", result)
        _string(domain.get("issue"), ISSUE_RE, f"{loc}.issue", result)
    return [item for item in domains if isinstance(item, dict)]


def _validate_conformance_schema(root: Path, conformance: Any, result: ValidationResult, *, split_repo: bool = False) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    if not _expect_object(conformance, "specs/CONFORMANCE.json", result):
        return [], []
    _expect_keys(
        conformance,
        {"$schema", "schema_version", "baseline", "specs", "requirements"},
        {"$schema", "schema_version", "baseline", "specs", "requirements"},
        "specs/CONFORMANCE.json",
        result,
    )
    if conformance.get("$schema") != CONFORMANCE_SCHEMA_PATH:
        result.error("specs/CONFORMANCE.json.$schema", f"must equal {CONFORMANCE_SCHEMA_PATH!r}")
    if conformance.get("schema_version") != "spec-conformance-v1":
        result.error("specs/CONFORMANCE.json.schema_version", "must equal 'spec-conformance-v1'")
    _validate_baseline(conformance.get("baseline"), "specs/CONFORMANCE.json.baseline", result)

    specs = conformance.get("specs")
    if not isinstance(specs, list):
        result.error("specs/CONFORMANCE.json.specs", "field 'specs' must be an array")
        specs = []
    for index, spec in enumerate(specs):
        loc = f"specs/CONFORMANCE.json.specs[{index}]"
        if not _expect_object(spec, loc, result):
            continue
        _expect_keys(
            spec,
            {
                "spec_id",
                "title",
                "path",
                "status",
                "owner",
                "authority_domains",
                "supersedes",
                "depends_on",
                "implementation_status",
                "production_status",
                "last_reconciled_commit",
                "last_reconciled_at",
                "evidence",
                "requirement_id_migration",
                "gap",
            },
            {
                "spec_id",
                "title",
                "path",
                "status",
                "owner",
                "authority_domains",
                "supersedes",
                "depends_on",
                "superseded_by",
                "deprecation_rationale",
                "implementation_status",
                "production_status",
                "last_reconciled_commit",
                "last_reconciled_at",
                "evidence",
                "requirement_id_migration",
                "gap",
            },
            loc,
            result,
        )
        _string(spec.get("spec_id"), SPEC_ID_RE, f"{loc}.spec_id", result)
        _string(spec.get("title"), None, f"{loc}.title", result)
        _string(spec.get("path"), SPEC_PATH_RE, f"{loc}.path", result)
        if spec.get("status") not in LIFECYCLE_STATES:
            result.error(f"{loc}.status", f"invalid lifecycle state {spec.get('status')!r}")
        _string(spec.get("owner"), OWNER_RE, f"{loc}.owner", result)
        _string_list(spec.get("authority_domains"), f"{loc}.authority_domains", result, DOMAIN_RE)
        _string_list(spec.get("supersedes"), f"{loc}.supersedes", result, SPEC_ID_RE)
        _string_list(spec.get("depends_on"), f"{loc}.depends_on", result, SPEC_ID_RE)
        if "superseded_by" in spec:
            _string_list(spec.get("superseded_by"), f"{loc}.superseded_by", result, SPEC_ID_RE)
        if "deprecation_rationale" in spec:
            _string(spec.get("deprecation_rationale"), None, f"{loc}.deprecation_rationale", result)
        if spec.get("implementation_status") not in IMPLEMENTATION_STATES:
            result.error(f"{loc}.implementation_status", f"invalid implementation status {spec.get('implementation_status')!r}")
        if spec.get("production_status") not in PRODUCTION_STATES:
            result.error(f"{loc}.production_status", f"invalid production status {spec.get('production_status')!r}")
        _nullable_string(spec.get("last_reconciled_commit"), COMMIT_RE, f"{loc}.last_reconciled_commit", result)
        if spec.get("last_reconciled_at") is not None:
            _date(spec.get("last_reconciled_at"), f"{loc}.last_reconciled_at", result)
        _validate_evidence_list(root, spec.get("evidence"), f"{loc}.evidence", result, split_repo=split_repo)
        if spec.get("requirement_id_migration") not in REQUIREMENT_MIGRATION_STATES:
            result.error(f"{loc}.requirement_id_migration", f"invalid migration state {spec.get('requirement_id_migration')!r}")
        if spec.get("requirement_id_migration") == "pending":
            if spec.get("gap") is None:
                result.error(loc, "pending requirement migration requires an owned, issue-linked gap")
            else:
                _validate_gap(spec.get("gap"), f"{loc}.gap", result)
        elif spec.get("gap") is not None:
            _validate_gap(spec.get("gap"), f"{loc}.gap", result)

    requirements = conformance.get("requirements")
    if not isinstance(requirements, list):
        result.error("specs/CONFORMANCE.json.requirements", "field 'requirements' must be an array")
        requirements = []
    for index, requirement in enumerate(requirements):
        loc = f"specs/CONFORMANCE.json.requirements[{index}]"
        if not _expect_object(requirement, loc, result):
            continue
        _expect_keys(
            requirement,
            {"requirement_id", "spec_id", "state", "implementation", "tests", "journeys", "evidence", "gap"},
            {"requirement_id", "spec_id", "state", "implementation", "tests", "journeys", "evidence", "gap"},
            loc,
            result,
        )
        requirement_id = _string(requirement.get("requirement_id"), REQUIREMENT_ID_RE, f"{loc}.requirement_id", result)
        spec_id = _string(requirement.get("spec_id"), SPEC_ID_RE, f"{loc}.spec_id", result)
        if requirement_id and spec_id and not requirement_id.startswith(spec_id + "-"):
            result.error(loc, f"requirement_id {requirement_id!r} does not belong to {spec_id}")
        if requirement.get("state") not in CONFORMANCE_STATES:
            result.error(f"{loc}.state", f"invalid conformance state {requirement.get('state')!r}")
        implementation = _string_list(requirement.get("implementation"), f"{loc}.implementation", result)
        tests = _string_list(requirement.get("tests"), f"{loc}.tests", result)
        journeys = _string_list(requirement.get("journeys"), f"{loc}.journeys", result, JOURNEY_RE)
        if requirement_id == "SPEC-045-R008":
            missing_evidence_controls = sorted(
                LOCAL_CONSUMER_ENDPOINT_EVIDENCE_CONTROL_IMPLEMENTATION_MAPPINGS.difference(implementation)
            )
            if missing_evidence_controls:
                result.error(
                    f"{loc}.implementation",
                    "must include every reviewed local-consumer evidence-control mapping: "
                    + ", ".join(repr(mapping) for mapping in missing_evidence_controls),
                )
        _validate_mapping_paths(root, implementation, f"{loc}.implementation", result, split_repo=split_repo)
        _validate_mapping_paths(root, tests, f"{loc}.tests", result, split_repo=split_repo)
        if not split_repo:
            for journey_index, journey in enumerate(journeys):
                journey_path = root / "journeys" / f"{journey}.md"
                if not journey_path.exists():
                    result.error(f"{loc}.journeys[{journey_index}]", f"journey mapping has no tracked record: {journey_path.relative_to(root)}")
        _validate_evidence_list(root, requirement.get("evidence"), f"{loc}.evidence", result, split_repo=split_repo)
        state = requirement.get("state")
        if state in {"pending", "blocked", "nonconformant"}:
            if requirement.get("gap") is None:
                result.error(loc, f"state {state!r} requires an owned, issue-linked gap")
            else:
                _validate_gap(requirement.get("gap"), f"{loc}.gap", result)
        elif state == "not-applicable":
            gap = requirement.get("gap")
            if gap is None:
                result.error(loc, "state 'not-applicable' requires an owned, issue-linked rationale")
            else:
                _validate_gap(gap, f"{loc}.gap", result)
                if not isinstance(gap, dict) or not isinstance(gap.get("rationale"), str) or not gap.get("rationale").strip():
                    result.error(f"{loc}.gap.rationale", "not-applicable requires a non-empty rationale")
        elif requirement.get("gap") is not None:
            _validate_gap(requirement.get("gap"), f"{loc}.gap", result)
        if state == "conformant" and not (implementation and (tests or journeys) and requirement.get("evidence")):
            result.error(loc, "conformant requirement requires implementation, test or journey, and evidence")
        if state == "conformant":
            commits = [
                evidence.get("artifact", "").split(":", 1)[1]
                for evidence in requirement.get("evidence", [])
                if isinstance(evidence, dict)
                and isinstance(evidence.get("artifact"), str)
                and evidence["artifact"].startswith("commit:")
            ]
            if not commits and not split_repo:
                result.error(loc, "conformant requirement requires commit evidence for mapped implementation and test files")
            evidence_control_mappings = (
                LOCAL_CONSUMER_ENDPOINT_EVIDENCE_CONTROL_IMPLEMENTATION_MAPPINGS
                if LOCAL_CONSUMER_ENDPOINT_JOURNEY_ID in journeys
                else frozenset()
            )
            for mapping in implementation:
                if mapping in evidence_control_mappings:
                    continue
                if split_repo and _is_split_repo_external_path(root, _mapping_file(mapping)):
                    continue
                for commit in commits:
                    mapped_file = _mapping_file(mapping)
                    selector = _mapping_selector(mapping)
                    if not _commit_mapping_selector_matches_current(root, commit, mapping):
                        result.error(loc, f"commit evidence {commit} does not match current mapped selector fragment {selector!r} in {mapped_file!r}")
            for commit in commits:
                for mapping in tests:
                    if split_repo and _is_split_repo_external_path(root, _mapping_file(mapping)):
                        continue
                    mapped_file = _mapping_file(mapping)
                    selector = _mapping_selector(mapping)
                    if not _commit_mapping_selector_matches_current(root, commit, mapping):
                        result.error(loc, f"commit evidence {commit} does not match current mapped selector fragment {selector!r} in {mapped_file!r}")
    return [item for item in specs if isinstance(item, dict)], [item for item in requirements if isinstance(item, dict)]


def validate_repository(
    root: Path,
    base_ref: str | None = None,
    trusted_journey_result_public_key_sha256: str = JOURNEY_RESULT_PUBLIC_KEY_SHA256,
    conformance_override: dict[str, Any] | None = None,
    openssl_bin: str | None = None,
    split_repo: bool = False,
) -> ValidationResult:
    root = root.resolve()
    result = ValidationResult()
    try:
        trusted_openssl = resolve_trusted_openssl(openssl_bin)
    except ValueError as exc:
        result.error("openssl", str(exc))
        return result
    authority = _load_json(root / "specs" / "AUTHORITY.json", result)
    conformance = conformance_override if conformance_override is not None else _load_json(root / "specs" / "CONFORMANCE.json", result)
    if authority is None or conformance is None:
        return result

    domains = _validate_authority_schema(authority, result)
    specs, requirements = _validate_conformance_schema(root, conformance, result, split_repo=split_repo)
    schema_authority = _load_json(root / "schemas" / "spec-authority-v1.schema.json", result)
    schema_conformance = _load_json(root / "schemas" / "spec-conformance-v1.schema.json", result)
    schema_journey_result = _load_json(root / "schemas" / "journey-result-v1.schema.json", result)
    schema_pr = _load_json(root / "schemas" / "spec-pr-governance-v1.schema.json", result)
    if isinstance(schema_authority, dict) and schema_authority.get("$id") != "https://github.com/Augustas11/macprovider/schemas/spec-authority-v1.schema.json":
        result.error("schemas/spec-authority-v1.schema.json.$id", "unexpected schema id")
    if isinstance(schema_conformance, dict) and schema_conformance.get("$id") != "https://github.com/Augustas11/macprovider/schemas/spec-conformance-v1.schema.json":
        result.error("schemas/spec-conformance-v1.schema.json.$id", "unexpected schema id")
    if isinstance(schema_journey_result, dict) and schema_journey_result.get("$id") != JOURNEY_RESULT_SCHEMA_ID:
        result.error("schemas/journey-result-v1.schema.json.$id", "unexpected schema id")
    if isinstance(schema_journey_result, dict):
        schema_signature = schema_journey_result.get("$defs", {}).get("signature", {}).get("properties", {})
        if schema_signature.get("algorithm", {}).get("const") != JOURNEY_RESULT_SIGNING_ALGORITHM:
            result.error("schemas/journey-result-v1.schema.json.$defs.signature.properties.algorithm.const", "does not match validator signing algorithm")
        if schema_signature.get("key_id", {}).get("const") != JOURNEY_RESULT_SIGNING_KEY_ID:
            result.error("schemas/journey-result-v1.schema.json.$defs.signature.properties.key_id.const", "does not match validator signing key id")
    if isinstance(schema_pr, dict) and schema_pr.get("$id") != "https://github.com/Augustas11/macprovider/schemas/spec-pr-governance-v1.schema.json":
        result.error("schemas/spec-pr-governance-v1.schema.json.$id", "unexpected schema id")

    if isinstance(authority.get("baseline"), dict) and isinstance(conformance.get("baseline"), dict):
        if authority["baseline"] != conformance["baseline"]:
            result.error("specs", "baselines must match exactly")
    _validate_base_manifest_immutability(root, base_ref, authority, conformance, result)

    canonical_specs = _canonical_spec_files(root, result)
    spec_records: dict[str, dict[str, Any]] = {}
    for spec in specs:
        spec_id = spec.get("spec_id")
        if not isinstance(spec_id, str):
            continue
        if spec_id in spec_records:
            result.error("specs/CONFORMANCE.json", f"duplicate spec_id {spec_id}")
        spec_records[spec_id] = spec
        path_value = spec.get("path")
        if isinstance(path_value, str):
            path = _repository_path(root, path_value, f"{spec_id}.path", result)
            if path is not None:
                if not path.exists():
                    result.error(f"{spec_id}.path", f"referenced SPEC file does not exist: {path_value}")
                else:
                    header = _parse_spec_header(path, result)
                    if header is not None:
                        # The header is the only version of record; the
                        # manifests carry none, so a version bump edits one line.
                        header_spec_id, title, _version = header
                        if spec_id != header_spec_id:
                            result.error(f"{spec_id}.path", f"header spec ID {header_spec_id} does not match manifest spec_id {spec_id}")
                        if spec.get("title") != title:
                            result.error(f"{spec_id}.title", f"does not match SPEC header title {title!r}")
        if spec.get("status") == "deprecated":
            if spec.get("authority_domains"):
                result.error(spec_id, "deprecated spec must not retain authority domains")
            if not spec.get("superseded_by") and not spec.get("deprecation_rationale"):
                result.error(spec_id, "deprecated spec requires superseded_by or deprecation_rationale")

    for spec_id, path in canonical_specs.items():
        if spec_id not in spec_records:
            result.error("specs/CONFORMANCE.json", f"missing conformance reference for {spec_id} at {path.relative_to(root)}")
    for spec_id in spec_records:
        if spec_id not in canonical_specs:
            result.error("specs/CONFORMANCE.json", f"conformance record {spec_id} has no canonical SPEC file")

    domain_records: dict[str, dict[str, Any]] = {}
    for domain in domains:
        domain_id = domain.get("id")
        owner_spec = domain.get("owner_spec")
        if not isinstance(domain_id, str):
            continue
        if domain_id in domain_records:
            result.error("specs/AUTHORITY.json", f"duplicate authority ownership for {domain_id!r}")
        domain_records[domain_id] = domain
        if isinstance(owner_spec, str) and owner_spec not in spec_records:
            result.error(f"authority domain {domain_id}", f"broken cross-spec reference {owner_spec}")
        for consumer in domain.get("consumers", []) if isinstance(domain.get("consumers"), list) else []:
            if isinstance(consumer, str) and consumer not in spec_records:
                result.error(f"authority domain {domain_id}", f"broken cross-spec reference {consumer}")

    for spec_id, spec in spec_records.items():
        structured_refs: list[str] = []
        for key in ("depends_on", "supersedes", "superseded_by"):
            values = spec.get(key, [])
            if isinstance(values, list):
                structured_refs.extend(item for item in values if isinstance(item, str))
        for reference in sorted(set(structured_refs)):
            if reference not in spec_records:
                result.error(spec_id, f"broken cross-spec reference {reference}")
        for domain_id in spec.get("authority_domains", []) if isinstance(spec.get("authority_domains"), list) else []:
            domain = domain_records.get(domain_id)
            if domain is None:
                result.error(spec_id, f"unknown authority domain {domain_id!r}")
            elif domain.get("status") == "deprecated":
                result.error(spec_id, f"authority domain {domain_id!r} is deprecated and must not be listed as active")
            elif domain.get("owner_spec") != spec_id:
                result.error(spec_id, f"authority domain {domain_id!r} is owned by {domain.get('owner_spec')}")

    active_domain_owners: dict[str, list[str]] = {}
    for spec_id, spec in spec_records.items():
        for domain_id in spec.get("authority_domains", []) if isinstance(spec.get("authority_domains"), list) else []:
            active_domain_owners.setdefault(domain_id, []).append(spec_id)
    for domain_id, domain in domain_records.items():
        if domain.get("status") == "deprecated":
            continue
        owner_spec = domain.get("owner_spec")
        listed_by = active_domain_owners.get(domain_id, [])
        if listed_by != [owner_spec]:
            result.error(
                f"authority domain {domain_id}",
                f"must be listed exactly on owner_spec {owner_spec}; found {listed_by or 'no owner spec listing'}",
            )

    requirements_by_id: dict[str, dict[str, Any]] = {}
    requirements_by_spec: dict[str, list[dict[str, Any]]] = {}
    for requirement in requirements:
        requirement_id = requirement.get("requirement_id")
        spec_id = requirement.get("spec_id")
        if isinstance(requirement_id, str):
            if requirement_id in requirements_by_id:
                result.error("specs/CONFORMANCE.json", f"duplicate requirement ID {requirement_id}")
            requirements_by_id[requirement_id] = requirement
        if isinstance(spec_id, str):
            requirements_by_spec.setdefault(spec_id, []).append(requirement)
            if spec_id not in spec_records:
                result.error(str(requirement_id), f"broken cross-spec reference {spec_id}")

    for spec_id, spec in spec_records.items():
        owned_requirements = requirements_by_spec.get(spec_id, [])
        if spec.get("requirement_id_migration") == "complete" and not owned_requirements:
            result.error(spec_id, "complete requirement migration requires at least one structured requirement")
        if spec.get("status") in {"implemented-unverified", "physically-verified"} and not owned_requirements:
            result.error(spec_id, f"{spec.get('status')} requires at least one owned requirement")
        if spec.get("implementation_status") == "implemented" and not owned_requirements:
            result.error(spec_id, "implementation_status implemented requires at least one owned requirement")
        if spec.get("status") == "implemented-unverified":
            nonconformant = [
                item.get("requirement_id")
                for item in owned_requirements
                if item.get("state") != "conformant"
            ]
            if nonconformant:
                result.error(spec_id, "implemented-unverified requires every owned requirement to be conformant")
        if spec.get("implementation_status") == "implemented":
            nonconformant = [
                item.get("requirement_id")
                for item in owned_requirements
                if item.get("state") != "conformant"
            ]
            if nonconformant:
                result.error(spec_id, "implementation_status implemented requires every owned requirement to be conformant")
        requires_signed_result = any(
            domain_records.get(domain_id, {}).get("requires_signed_journey_result") is True
            for domain_id in spec.get("authority_domains", [])
            if isinstance(domain_id, str)
        )
        if spec.get("production_status") == "physically-verified":
            if not owned_requirements:
                result.error(spec_id, "production_status physically-verified requires at least one owned requirement")
            nonconformant = [
                item.get("requirement_id")
                for item in owned_requirements
                if item.get("state") != "conformant"
            ]
            if nonconformant:
                result.error(spec_id, "production_status physically-verified requires every owned requirement to be conformant")
            if requires_signed_result and not split_repo:
                missing_signed = [
                    item.get("requirement_id")
                    for item in owned_requirements
                    if item.get("state") == "conformant"
                    and not _signed_journey_result_satisfies(
                        root,
                        item,
                        str(item.get("requirement_id")),
                        result,
                        trusted_journey_result_public_key_sha256,
                        trusted_openssl,
                        emit_errors=False,
                    )
                ]
                if missing_signed:
                    result.error(spec_id, "production_status physically-verified requires valid signed journey-result evidence for every owned requirement")
        if spec.get("status") == "physically-verified":
            nonconformant = [
                item.get("requirement_id")
                for item in owned_requirements
                if item.get("state") != "conformant"
            ]
            if nonconformant:
                result.error(spec_id, "physically-verified requires every owned requirement to be conformant")
            if requires_signed_result and not split_repo:
                missing_signed = [
                    item.get("requirement_id")
                    for item in owned_requirements
                    if item.get("state") == "conformant"
                    and not _signed_journey_result_satisfies(
                        root,
                        item,
                        str(item.get("requirement_id")),
                        result,
                        trusted_journey_result_public_key_sha256,
                        trusted_openssl,
                        emit_errors=False,
                    )
                ]
                if missing_signed:
                    result.error(spec_id, "physically-verified requires valid signed journey-result evidence for every owned requirement")

    for requirement_id, requirement in requirements_by_id.items():
        for mapping_key in ("implementation", "tests"):
            for mapping in requirement.get(mapping_key, []) if isinstance(requirement.get(mapping_key), list) else []:
                if isinstance(mapping, str) and SPEC_PATH_RE.match(_normalized_mapping_file(root, mapping)):
                    result.error(requirement_id, f"{mapping_key} mapping must not point at SPEC Markdown as implementation or test evidence")
        for domain_id in spec_records.get(requirement.get("spec_id"), {}).get("authority_domains", []):
            domain = domain_records.get(domain_id, {})
            if (
                not split_repo
                and domain.get("requires_signed_journey_result") is True
                and requirement.get("state") == "conformant"
            ):
                if not requirement.get("journeys"):
                    result.error(requirement_id, "sensitive conformant requirement requires a physical journey mapping")
                if not _signed_journey_result_satisfies(
                    root,
                    requirement,
                    requirement_id,
                    result,
                    trusted_journey_result_public_key_sha256,
                    trusted_openssl,
                ):
                    result.error(requirement_id, "sensitive conformant requirement requires valid signed journey-result evidence")

    return result


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=".", help="repository root")
    parser.add_argument("--base-ref", default=None, help="trusted base ref for structured identity immutability checks")
    parser.add_argument("--openssl-bin", default=None, help="absolute path to trusted OpenSSL")
    parser.add_argument(
        "--split-repo",
        action="store_true",
        help="validate the pure-Swift split repository without migrated Go modules or Pearl server files",
    )
    args = parser.parse_args(argv)
    result = validate_repository(
        Path(args.root),
        args.base_ref,
        openssl_bin=args.openssl_bin,
        split_repo=args.split_repo,
    )
    if result.errors:
        for error in result.errors:
            print(f"error: {error}", file=sys.stderr)
        return 1
    print("SPEC governance validation passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
