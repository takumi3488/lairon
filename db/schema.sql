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

GRANT SELECT ON app_sessions TO app;
GRANT INSERT ON positives TO app;
GRANT USAGE, SELECT ON SEQUENCE positives_id_seq TO app;
