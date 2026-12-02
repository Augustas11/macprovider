-- Issue #2563 / SPEC-033 §5.7 (SPEC-033-R004), SPEC-049-R033, SPEC-049-R035.
--
-- Malibu.app opts into CDHash-bound Apple App Attest keys
-- (com.apple.developer.devicecheck.app-attest-opt-in = [CDhash]). When
-- Malibu.app upgrades to a new signed release (new CDHash), Apple's Secure
-- Enclave refuses generateAssertion on the previous key with
-- CryptoTokenKit Code=-3 / AKSError=-536362989 (kAKSReturnPolicyInvalid).
--
-- Convert provider_app_attest_verifications from one-row-per-provider to an
-- append-only history per provider while keeping app_attest_key_id globally
-- UNIQUE across all rows (current and historical). A key ID recorded for one
-- provider can never be reused for another provider, and app_attest_recorder
-- keeps exact SELECT and INSERT least-privilege (no update or delete).
--
-- GENERATED ALWAYS AS IDENTITY uses the table owner's privilege for sequence
-- nextval in PostgreSQL 10+, so app_attest_recorder needs no sequence grants.

ALTER TABLE provider_app_attest_verifications
    ADD COLUMN IF NOT EXISTS id BIGINT GENERATED ALWAYS AS IDENTITY NOT NULL;

ALTER TABLE provider_app_attest_verifications
    DROP CONSTRAINT IF EXISTS provider_app_attest_verifications_pkey;

ALTER TABLE provider_app_attest_verifications
    ADD CONSTRAINT provider_app_attest_verifications_pkey PRIMARY KEY (id);

CREATE INDEX IF NOT EXISTS idx_provider_app_attest_verifications_provider_latest
    ON provider_app_attest_verifications (provider_id, id DESC);
