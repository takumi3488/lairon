-- Development-only bearer tokens are 64 repeated ASCII characters: a=writer,
-- b=reader, c=expired, d=revoked, e=WebSocket writer, g=HTTP recovery writer.
INSERT INTO app_sessions (token_digest, role, expires_at, revoked_at) VALUES
  (decode('ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb', 'hex'), 'writer', clock_timestamp() + interval '1 day', NULL),
  (decode('a0fab1377f49a759b57f63318262ebe89fabfc990e8e93ceac2984561482b9d4', 'hex'), 'reader', clock_timestamp() + interval '1 day', NULL),
  (decode('52b6419d27bd7f547cee3b92f8c17a908b8a49601ecbec161e5030de1dfe9e0a', 'hex'), 'writer', clock_timestamp() - interval '1 day', NULL),
  (decode('d91323a5298f3b9f814db29efaa271f24fbdccedfdd062491b8abc8e07b7fb69', 'hex'), 'writer', clock_timestamp() + interval '1 day', clock_timestamp()),
  (decode('add5b41fc5a881fc87ef4640581ed5ff7fe5eab39640b3a3e6e8b90f0aa71730', 'hex'), 'writer', clock_timestamp() + interval '1 day', NULL),
  (decode('4e52b0a8d918b923a15f50e49b43cd4f99cf19eb581bd84dcc2f0b288e55da04', 'hex'), 'writer', clock_timestamp() + interval '1 day', NULL);
