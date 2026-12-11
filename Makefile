# Root Makefile — pure-Swift macOS tooling & verification entry points.

.PHONY: test test-dist \
        test-dist-catalog test-dist-python test-dist-python1 test-dist-python2 \
        test-dist-release test-dist-ops test-dist-deploy \
        test-byom-e2e test-byom-discovery-journey test-openai-wire test-local-chat-app-core \
        check-exceptions verify-autotune-catalog pr-fast golden-affected

test: test-dist

# Golden-path proofs live in malibu-core (golden/registry.json). This maps the
# current diff through each path's external_owner_files["malibu-apple"] and runs
# only the affected Go proofs there. Fails closed if malibu-core is missing.
MALIBU_CORE_DIR ?= ../malibu-core
golden-affected:
	@test -f "$(MALIBU_CORE_DIR)/scripts/golden/run_affected.py" || { \
		echo "FAIL golden-affected: malibu-core checkout not found at $(MALIBU_CORE_DIR)/ (set MALIBU_CORE_DIR)." >&2; exit 1; }
	python3 "$(MALIBU_CORE_DIR)/scripts/golden/run_affected.py" --repo malibu-apple --repo-root "$(CURDIR)"

# Opt-in Studio acceptance. The script requires a verified host, exclusive
# provider window and isolated no-join provider PID; it is not part of CI.
test-local-chat-app-core:
	bash scripts/test-local-chat-app-core.sh

# BYOM CLI onboarding process E2E. This is MANUAL macOS release evidence, not
# part of `make test` / required PR coverage: it builds the Swift macprovider-cli
# and drives the provider-visible offer/status/catalog-economics/withdraw path
# against a hermetic loopback fake coordinator. Run on macOS before promoting a
# BYOM-affecting provider CLI/app release. See test/e2e/byom/README.md.
test-byom-e2e:
	test/e2e/byom/run-cli-onboarding-e2e.py

test-openai-wire:
	bash scripts/test-openai-wire-compat.sh

# Hermetic JOURNEY-PROVIDER-BYOM-DISCOVERY gate (#1453 slice 1). Runs the
# ten-step discovery-journey driver, then capture. While SPEC-046-R001..R008
# are pending, it also builds and preflights an unsigned payload. After signed
# promotion it validates the landed envelope instead of attempting a second
# promotion. Signing stays an operator step. See
# docs/runbooks/byom-journey-evidence.md.
test-byom-discovery-journey:
	bash scripts/test-byom-discovery-journey.sh

verify-autotune-catalog:
	python3 scripts/catalog-release.py verify

# Release, catalog, python, ops, and installer/watchdog tooling tests.
TEST_DIST_SHARDS := catalog python1 python2 release ops deploy
PYTHON_TEST_SHARDS := 2

test-dist: $(addprefix test-dist-,$(TEST_DIST_SHARDS))

# Pre-push fast checks (scripts/git-hooks/pre-push), about 10 s, no build.
# The CI suites that failed most PR runs on cheap drift (13 of 19 red runs,
# 2026-11-22..24): a stale decode-path digest, the native-MTP lab-flag guard,
# the mlx-swift-lm pin-bump test, the native-MTP admission sidecar and its
# committed projection manifest, the DSV4 CB/DSpark harness test. Same commands
# CI runs (test-dist-catalog, test-dist-python*); never a Swift or Go build.
pr-fast:
	python3 scripts/decode_path_digest.py --check
	PYTHONDONTWRITEBYTECODE=1 python3 -m unittest \
		scripts.tests.test_native_mtp_lab_flag_guard \
		scripts.tests.test_bump_mlx_swift_lm_pin \
		scripts.tests.test_native_mtp_admission_sidecar \
		scripts.tests.test_dsv4_cb_dspark_harness \
		scripts.tests.test_lab_2465_quality_eos

# Catalog and autotune release verification.
test-dist-catalog:
	python3 scripts/decode_path_digest.py --check
	bash -n scripts/catalog-content-release.sh
	bash -n scripts/lib/catalog-canary-token.sh
	bash phase3-binary/dist/test/check_baked_static_feed_sync.test.sh
	bash scripts/test-catalog-release.sh
	python3 scripts/catalog-pricing-preflight.py
	bash scripts/test-autotune-gate-matrix.sh
	python3 scripts/check-catalog-swift-fixtures.py

# Every scripts/tests/test_*.py module, split into two shards CI runs in
# parallel. scripts/ci-python-test-shard.py runs the same discovery as
# `unittest discover -s scripts/tests -t . -p 'test_*.py'` and assigns each
# module to a shard by a stable hash of its name, so a new module needs no
# wiring. Plus the ops Python suites and the check that no test file is left
# unwired. `make test-dist-python` runs both shards.
test-dist-python: test-dist-python1 test-dist-python2

test-dist-python1:
	python3 scripts/check-test-wiring.py
	PYTHONDONTWRITEBYTECODE=1 python3 scripts/ci-python-test-shard.py --shard 1 --total $(PYTHON_TEST_SHARDS)

test-dist-python2:
	PYTHONDONTWRITEBYTECODE=1 python3 scripts/ci-python-test-shard.py --shard 2 --total $(PYTHON_TEST_SHARDS)
	PYTHONDONTWRITEBYTECODE=1 python3 test/e2e/aead-rekey-oneshot/test_aead_rekey_oneshot.py

# Release, discovery, signed-journey workflow, alarm, Tier-2 and ops tooling.
test-dist-release:
	bash scripts/test-openai-wire-compat.sh
	node --test phase3-binary/app/Tests/MalibuTests/payout-signer-chain.test.mjs
	node --test scripts/tests/test_malibu_qwen_system.mjs
	bash scripts/test-production-exceptions.sh
	bash test/e2e-1690/tools/no-credential-argv.test.sh
	bash scripts/test-coordinator-advertised-version-test.sh
	bash scripts/test-cli-se-entitlements.sh
	bash scripts/test-hardened-runtime.sh
	bash scripts/test-malibu-independent-release.sh
	bash scripts/test-release-tag-target.sh
	bash scripts/test-live-coordinator-release-gate.sh
	bash scripts/test-release-security-posture.sh
	bash scripts/test-h1-undercredit-probe.sh
	bash scripts/test-malibu-bootstrap-bridge.sh
	bash scripts/test-recover-malibu-publication.sh
	bash scripts/test-acceptance-candidate-security.sh
	bash scripts/test-swift-package-lock.sh
	bash scripts/test-signed-provider-prebeta-journey-workflow.sh
	bash scripts/test-signed-byom-discovery-journey-workflow.sh
	bash scripts/test-signed-network-model-admission-journey-workflow.sh
	bash scripts/test-signed-buyer-paid-path-journey-workflow.sh
	bash scripts/test-signed-buyer-crash-recovery-journey-workflow.sh
	bash scripts/test-signed-buyer-enforce-journey-workflow.sh
	bash scripts/test-signed-local-consumer-endpoint-journey-workflow.sh
	bash scripts/test-signed-trusted-pool-creator-mvp-journey-workflow.sh
	bash scripts/test-signed-trusted-pool-layer2-journey-workflow.sh
	bash scripts/test-signed-trusted-pool-external-runtime-journey-workflow.sh
	bash scripts/test-signed-privacy-class-beta-journey-workflow.sh
	bash scripts/test-signed-pool-promotion-transition-workflow.sh
	bash scripts/test-signed-journey-export.sh
	bash scripts/test-spec043-production-release-key-provision.sh
	bash scripts/test-acceptance-candidate-metadata.sh
	bash scripts/test-acceptance-promotion.sh
	bash scripts/test-release-toolchain.sh
	bash scripts/test-release-publication-provenance.sh
	bash scripts/test-compatibility-set-manifest.sh
	bash scripts/test-compatibility-artifact-index.sh
	bash scripts/test-agent-onboarding-skill.sh
	bash scripts/test-agent-onboarding-publication.sh
	bash scripts/test-release-discovery-head.sh
	bash scripts/test-release-discovery-transport.sh
	bash scripts/test-select-public-discovery-transport.sh
	bash scripts/test-resolve-discovery-renewal-target.sh
	bash scripts/test-select-discovery-renewal-base.sh
	bash scripts/test-renew-release-discovery-head.sh
	bash scripts/test-ops-alarm.sh
	bash -n scripts/renew-autotune-static-feed.sh
	bash scripts/test-renew-autotune-static-feed.sh
	bash scripts/test-autotune-activate.sh
	bash scripts/test-autotune-install-helpers.sh
	bash -n scripts/lib/autotune-activate.sh
	bash scripts/test-tier2-provider-artifact.sh
	bash scripts/test-tier2-provider-release.sh
	bash scripts/test-mlx-metallib-kernels.sh
	bash scripts/test-tier2-attestation-safety.sh
	bash scripts/test-tier2-behavioral-safety.sh
	bash scripts/test-tier2-encrypted-leg-safety.sh
	bash scripts/test-tier2-live-verifier.sh
	node --test test/e2e/canary-buyer/probe.test.mjs test/e2e/canary-buyer/safety.test.mjs
	bash test/e2e/canary-buyer/run-canary.test.sh

# scripts/ops entry-point suites (ops guard, live lock, runbook commands, the
# release/catalog/Pearl entry points, canary swap, runner reserve, Studio lab
# window and handoff, hotfix push). Split from release: test-entrypoints.sh
# alone runs about nine minutes.
test-dist-ops:
	bash scripts/ops/test-ops-guard.sh
	bash scripts/ops/test-live-lock.sh
	bash scripts/ops/test-runbook-commands.sh
	bash scripts/ops/test-entrypoints.sh
	bash scripts/ops/test-canary-swap.sh
	bash scripts/ops/test-runner-reserve.sh
	bash scripts/ops/test-studio-lab-window-controller.sh
	bash scripts/ops/test-window-preflight.sh
	PYTHONDONTWRITEBYTECODE=1 python3 scripts/ops/test-studio-lab-handoff.py
	bash scripts/ops/test-hotfix-push.sh

# macOS installer and watchdog suites.
test-dist-deploy:
	bash scripts/test-install-sh-consumer-health-alarm.sh
	bash scripts/test-install-sh-parity-grace.sh
	bash phase3-binary/dist/test/install_python3_clt_guard.test.sh
	bash phase3-binary/dist/test/install_1286_fresh_mac_e2e.test.sh
	bash phase3-binary/dist/test/install_config_path_escape.test.sh
	bash phase3-binary/dist/test/install_stapler_validate.test.sh
	bash scripts/test-install-config-token-preserve.sh
	bash scripts/test-install-provider-id-preserve.sh
	bash scripts/test-install-launchd-enable.sh
	bash scripts/test-install-version-pin.sh
	bash scripts/test-publish-release-mirror.sh
	bash scripts/test-install-amfi-retry.sh
	bash scripts/test-install-autotune-recommend-config.sh
	bash phase3-binary/dist/test/install_referral_handoff.test.sh
	bash phase3-binary/dist/test/install_fresh_evidence.test.sh
	bash phase3-binary/dist/test/install_recommend_retry.test.sh
	bash phase3-binary/dist/test/install_upgrade_evidence_rollback.test.sh
	bash phase3-binary/dist/test/install_recovery_bootout_settle.test.sh
	bash phase3-binary/dist/test/install_launchd_migration.test.sh
	bash phase3-binary/dist/test/install_dangling_launchd_repair.test.sh
	bash phase3-binary/dist/test/install_lifecycle_state.test.sh
	bash phase3-binary/dist/test/install_transaction_lock.test.sh
	bash phase3-binary/dist/test/install_coordinator_admission.test.sh
	bash phase3-binary/dist/test/provider_upgrade_transaction.test.sh
	bash phase3-binary/dist/test/install_bundled_repair.test.sh
	bash phase3-binary/dist/test/install_headless_fleet.test.sh
	bash phase3-binary/dist/test/install_split_engine.test.sh
	bash phase3-binary/dist/test/install_port_validation.test.sh
	bash phase3-binary/dist/test/install_coordinator_url.test.sh
	bash phase3-binary/dist/test/install_prefix.test.sh
	bash phase3-binary/dist/test/uninstall_path_safety.test.sh
	bash phase3-binary/dist/test/uninstall_residue.test.sh
	bash scripts/test-watchdog-inline-drift.sh
	bash phase3-binary/dist/test/watchdog_health_scope.test.sh
	bash phase3-binary/dist/test/watchdog_rollback_paths.test.sh
	bash phase3-binary/dist/test/watchdog_supervisor_beacon.test.sh
	bash phase3-binary/dist/test/watchdog_unloaded_bootstrap.test.sh
	bash phase3-binary/dist/test/install_recovery_bootstrap_retry.test.sh
	bash phase3-binary/dist/test/repair_1189_reproduction.test.sh
	bash ops/macprovider-watchdog/Scripts/test-ac-19-20-watchdog-recovery.sh

check-exceptions:
	python3 scripts/check-production-exceptions.py validate
	python3 scripts/check-production-exceptions.py report
