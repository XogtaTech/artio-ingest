-- What tok-schemagen -partitions 2 of artio-custody 1.7.0 prints, without its comments.
CREATE TABLE pan_index (
    token_id   bigint      GENERATED ALWAYS AS IDENTITY,
    pan_hmac   bytea       NOT NULL,
    token      bytea       NOT NULL,
    batch_id   bigint      NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT pan_index_pan_hmac_len  CHECK (octet_length(pan_hmac) = 12),
    CONSTRAINT pan_index_token_len     CHECK (octet_length(token) = 8),
    CONSTRAINT pan_index_token_nonzero CHECK (token <> '\x0000000000000000'::bytea),
    CONSTRAINT pan_index_pan_hmac_uniq UNIQUE (pan_hmac)
) PARTITION BY RANGE (pan_hmac);
CREATE TABLE pan_index_p000 PARTITION OF pan_index FOR VALUES FROM (MINVALUE) TO ('\x800000000000000000000000'::bytea);
CREATE TABLE pan_index_p001 PARTITION OF pan_index FOR VALUES FROM ('\x800000000000000000000000'::bytea) TO (MAXVALUE);
CREATE INDEX pan_index_token_idx ON pan_index (token);
CREATE INDEX pan_index_token_id_idx ON pan_index (token_id);
CREATE TABLE vault (
    token      bytea       NOT NULL,
    pan_ct     bytea       NOT NULL,
    dek_version int        NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT vault_token_len  CHECK (octet_length(token) = 8),
    CONSTRAINT vault_pan_ct_len CHECK (octet_length(pan_ct) = 26),
    CONSTRAINT vault_pkey PRIMARY KEY (token)
) PARTITION BY RANGE (token);
CREATE TABLE vault_p000 PARTITION OF vault FOR VALUES FROM (MINVALUE) TO ('\x8000000000000000'::bytea);
CREATE TABLE vault_p001 PARTITION OF vault FOR VALUES FROM ('\x8000000000000000'::bytea) TO (MAXVALUE);
CREATE TABLE delta_watermark (
    id           boolean     NOT NULL DEFAULT true,
    token_id     bigint      NOT NULL,
    compacted_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT delta_watermark_single_row CHECK (id),
    CONSTRAINT delta_watermark_pkey PRIMARY KEY (id)
);
INSERT INTO delta_watermark (token_id) VALUES (0);
DROP TABLE IF EXISTS reveal_grant_window;
CREATE TABLE IF NOT EXISTS reveal_grant_span (
    grant_id text   PRIMARY KEY,
    slot_len bigint NOT NULL CHECK (slot_len > 0)
);
CREATE TABLE IF NOT EXISTS reveal_grant_slot (
    grant_id text   NOT NULL,
    slot_len bigint NOT NULL CHECK (slot_len > 0),
    slot     bigint NOT NULL,
    used     bigint NOT NULL DEFAULT 0 CHECK (used >= 0),
    clear    bigint NOT NULL DEFAULT 0 CHECK (clear >= 0),
    exported bigint NOT NULL DEFAULT 0 CHECK (exported >= 0),
    failed   bigint NOT NULL DEFAULT 0 CHECK (failed >= 0),
    PRIMARY KEY (grant_id, slot_len, slot)
);
CREATE TABLE IF NOT EXISTS reveal_grant_rate (
    grant_id text             PRIMARY KEY,
    tokens   double precision NOT NULL,
    last     timestamptz      NOT NULL
);
CREATE TABLE IF NOT EXISTS reveal_run_count (
    run_key text        PRIMARY KEY,
    n       bigint      NOT NULL CHECK (n >= 0),
    expires timestamptz NOT NULL
);
CREATE INDEX IF NOT EXISTS reveal_run_count_expires_idx ON reveal_run_count (expires);
CREATE TABLE IF NOT EXISTS export_approval (
    id            text        PRIMARY KEY,
    approver      text        NOT NULL,
    requester     text        NOT NULL,
    recipient_fp  text        NOT NULL,
    tokens_sha256 text        NOT NULL,
    row_count     bigint      NOT NULL CHECK (row_count > 0),
    created_at    timestamptz NOT NULL,
    expires_at    timestamptz NOT NULL,
    used_at       timestamptz
);
CREATE INDEX IF NOT EXISTS export_approval_expires_idx ON export_approval (expires_at);
-- Which vault this is
CREATE TABLE IF NOT EXISTS custody_vault (
    only_row   boolean     PRIMARY KEY DEFAULT true CHECK (only_row),
    vault_id   uuid        NOT NULL DEFAULT gen_random_uuid(),
    created_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO custody_vault (only_row) VALUES (true) ON CONFLICT DO NOTHING;
CREATE TABLE IF NOT EXISTS index_key_check (
    generation  oid         PRIMARY KEY,
    check_hmac  bytea       NOT NULL CHECK (octet_length(check_hmac) = 12),
    recorded_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS key_version (
    kind        text        NOT NULL CHECK (kind IN ('k_index', 'dek')),
    version     integer     NOT NULL CHECK (version > 0),
    check_value bytea       NOT NULL CHECK (octet_length(check_value) IN (12, 16)),
    used        boolean     NOT NULL DEFAULT false,
    retired     boolean     NOT NULL DEFAULT false,
    recorded_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (kind, version)
);
