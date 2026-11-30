-- The MCP servers this install borrows tools from.
--
-- A definition is install-wide, not per conversation, so it lives here beside
-- the settings rather than in config.yml (ADR 0017). The name is the primary
-- key on purpose: it is the tool namespace (`mcp__<server>__<tool>`), so two
-- rows claiming the same name would be two servers claiming the same tools.
--
-- The tool catalog is stored because a session must offer tools without
-- starting a process (ADR 0020): `catalog` is what the server published the
-- last time it was asked and `catalog_at` says when that was. Whether that
-- question was ever asked is told apart by `test_status`: NULL means never
-- tested (finish the setup), 'ok' means the last test answered, 'failed' means
-- it did not and `test_message` says why.
--
-- `personas` is a JSON array of persona slugs; empty means every persona, which
-- is what makes the common case need no configuration at all (ADR 0018).
-- `trust` decides whether a call runs straight away or asks first (ADR 0016).
CREATE TABLE mcp_servers(
  name         TEXT PRIMARY KEY,
  transport    TEXT NOT NULL DEFAULT 'stdio',
  command      TEXT,
  args         TEXT NOT NULL DEFAULT '[]',
  env          TEXT NOT NULL DEFAULT '{}',
  url          TEXT,
  headers      TEXT NOT NULL DEFAULT '{}',
  trust        INTEGER NOT NULL DEFAULT 0,
  personas     TEXT NOT NULL DEFAULT '[]',
  enabled      INTEGER NOT NULL DEFAULT 1,
  timeout      INTEGER NOT NULL DEFAULT 60,
  catalog      TEXT NOT NULL DEFAULT '[]',
  catalog_at   TEXT,
  test_status  TEXT,
  tested_at    TEXT,
  test_message TEXT,
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL
);
