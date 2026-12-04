CREATE TABLE app_sessions (
  token_digest bytea PRIMARY KEY CHECK (octet_length(token_digest) = 32),
  role text NOT NULL CHECK (role IN ('reader', 'writer')),
  expires_at timestamptz NOT NULL,
  revoked_at timestamptz
);

CREATE FUNCTION guard_session_update() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION 'session IDs cannot be recycled';
  END IF;
  IF NEW.token_digest IS DISTINCT FROM OLD.token_digest
    OR NEW.role IS DISTINCT FROM OLD.role
    OR NEW.expires_at IS DISTINCT FROM OLD.expires_at
    OR OLD.revoked_at IS NOT NULL OR NEW.revoked_at IS NULL THEN
    RAISE EXCEPTION 'only initial revocation is permitted';
  END IF;
  RETURN NEW;
END;
$$;

CREATE TRIGGER immutable_sessions BEFORE UPDATE OR DELETE ON app_sessions
  FOR EACH ROW EXECUTE FUNCTION guard_session_update();

CREATE TABLE positives (
  id bigserial PRIMARY KEY,
  value bigint NOT NULL CHECK (value > 0),
  created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

-- One row per (session digest, Idempotency-Key); committed with its positives row.
CREATE TABLE idempotency_keys (
  principal bytea NOT NULL CHECK (octet_length(principal) = 32),
  key text NOT NULL CHECK (key ~ '^[A-Za-z0-9_-]{1,64}$'),
  value bigint NOT NULL CHECK (value > 0),
  expires_at timestamptz NOT NULL,
  PRIMARY KEY (principal, key)
);
CREATE INDEX idempotency_keys_expires_at ON idempotency_keys (expires_at);

GRANT SELECT ON app_sessions TO app;
GRANT INSERT ON positives TO app;
GRANT USAGE, SELECT ON SEQUENCE positives_id_seq TO app;
GRANT SELECT, INSERT, DELETE ON idempotency_keys TO app;
-- Row locks (FOR UPDATE SKIP LOCKED) in the expiry purge need UPDATE on some column.
GRANT UPDATE (expires_at) ON idempotency_keys TO app;
