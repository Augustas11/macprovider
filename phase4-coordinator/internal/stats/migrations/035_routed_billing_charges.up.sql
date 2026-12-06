-- SPEC-017 v0.2.4 / SPEC-005 §2.1d (Related: #2688)
-- Mirror append-only routed_billing_charges from coordinator SQLite and extend
-- stats_overview_current with cumulative routed counters folded into totals.

ALTER TABLE IF EXISTS stats_overview_current
    ADD COLUMN IF NOT EXISTS routed_tokens_in  BIGINT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS routed_tokens_out BIGINT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS routed_requests   BIGINT NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS routed_billing_charges (
    sqlite_charge_id  BIGINT PRIMARY KEY,
    hold_id           TEXT NOT NULL UNIQUE,
    request_id        TEXT NOT NULL UNIQUE,
    model             TEXT NOT NULL,
    normalized_model  TEXT NOT NULL,
    funding           TEXT NOT NULL CHECK (funding IN ('prepaid','allowance')),
    day               TEXT NOT NULL,
    prompt_tokens     BIGINT NOT NULL CHECK (prompt_tokens >= 0),
    completion_tokens BIGINT NOT NULL CHECK (completion_tokens >= 0),
    gross_credits     BIGINT NOT NULL CHECK (gross_credits >= 0),
    settle_reason     TEXT NOT NULL,
    charged_at        TIMESTAMPTZ NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_routed_billing_charges_charged_at
    ON routed_billing_charges (charged_at);

CREATE OR REPLACE FUNCTION stats_billing_mirror_upsert_routed_charge(
    p_sqlite_charge_id BIGINT,
    p_hold_id          TEXT,
    p_request_id       TEXT,
    p_model            TEXT,
    p_normalized_model TEXT,
    p_funding          TEXT,
    p_day              TEXT,
    p_prompt_tokens    BIGINT,
    p_completion_tokens BIGINT,
    p_gross_credits    BIGINT,
    p_settle_reason    TEXT,
    p_charged_at       TIMESTAMPTZ
)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $$
    INSERT INTO routed_billing_charges (
        sqlite_charge_id, hold_id, request_id, model, normalized_model,
        funding, day, prompt_tokens, completion_tokens,
        gross_credits, settle_reason, charged_at
    ) VALUES (
        p_sqlite_charge_id, p_hold_id, p_request_id, p_model, p_normalized_model,
        p_funding, p_day, p_prompt_tokens, p_completion_tokens,
        p_gross_credits, p_settle_reason, p_charged_at
    )
    ON CONFLICT (request_id) DO NOTHING;
$$;

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'stats_rollup') THEN
        GRANT SELECT ON routed_billing_charges TO stats_rollup;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'provider_portal') THEN
        REVOKE ALL ON routed_billing_charges FROM provider_portal;
    END IF;
    REVOKE ALL ON FUNCTION stats_billing_mirror_upsert_routed_charge(BIGINT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, BIGINT, BIGINT, BIGINT, TEXT, TIMESTAMPTZ) FROM PUBLIC;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'stats_billing_mirror_writer') THEN
        REVOKE ALL ON routed_billing_charges FROM stats_billing_mirror_writer;
        GRANT EXECUTE ON FUNCTION stats_billing_mirror_upsert_routed_charge(BIGINT, TEXT, TEXT, TEXT, TEXT, TEXT, TEXT, BIGINT, BIGINT, BIGINT, TEXT, TIMESTAMPTZ) TO stats_billing_mirror_writer;
    END IF;
END
$$;
