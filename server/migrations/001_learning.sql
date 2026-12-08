-- 学习工作台同步服务 001：账号、设备、配对码、通用记录与变更游标、幂等结果、每日出卡批次。

CREATE TABLE IF NOT EXISTS accounts (
  id          TEXT PRIMARY KEY,
  name        TEXT NOT NULL,
  -- 账号内单调递增的变更游标；写入时锁定本行，保证提交顺序与游标顺序一致
  seq         BIGINT NOT NULL DEFAULT 0,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS devices (
  id            TEXT PRIMARY KEY,
  account_id    TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  name          TEXT NOT NULL DEFAULT '',
  token_hash    TEXT NOT NULL UNIQUE,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_seen_at  TIMESTAMPTZ,
  revoked_at    TIMESTAMPTZ
);
CREATE INDEX IF NOT EXISTS idx_devices_account ON devices(account_id);

CREATE TABLE IF NOT EXISTS pairing_codes (
  code_hash   TEXT PRIMARY KEY,
  account_id  TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  expires_at  TIMESTAMPTZ NOT NULL,
  used_at     TIMESTAMPTZ,
  device_id   TEXT
);

-- 通用学习记录：按账号隔离，(account_id, entity, record_id) 唯一
CREATE TABLE IF NOT EXISTS records (
  account_id  TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  entity      TEXT NOT NULL,
  record_id   TEXT NOT NULL,
  data        JSONB,
  version     INTEGER NOT NULL,
  deleted     BOOLEAN NOT NULL DEFAULT false,
  seq         BIGINT NOT NULL,
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_by  TEXT,
  PRIMARY KEY (account_id, entity, record_id)
);
CREATE INDEX IF NOT EXISTS idx_records_seq ON records(account_id, seq);

-- 幂等结果：同一操作 ID 重试时直接返回首次结果
CREATE TABLE IF NOT EXISTS applied_ops (
  account_id  TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  op_id       TEXT NOT NULL,
  result      JSONB NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, op_id)
);

-- 每日出卡批次：每个账号每个学习日只有一批
CREATE TABLE IF NOT EXISTS daily_batches (
  account_id  TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  day_key     INTEGER NOT NULL,
  status      TEXT NOT NULL CHECK (status IN ('generating', 'ready', 'failed', 'skipped')),
  card_ids    JSONB NOT NULL DEFAULT '[]'::jsonb,
  error       TEXT,
  attempts    INTEGER NOT NULL DEFAULT 0,
  trigger     TEXT,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, day_key)
);
