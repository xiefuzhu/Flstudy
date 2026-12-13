-- 仅暂存清单数据。全部片段在发布前重新校验，不可被其他设备提前读取。
CREATE TABLE library_staging (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  op_id TEXT NOT NULL,
  part_index INTEGER NOT NULL CHECK (part_index >= 0),
  part_count INTEGER NOT NULL CHECK (part_count BETWEEN 1 AND 64 AND part_index < part_count),
  fingerprint TEXT NOT NULL,
  payload JSONB NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, op_id, part_index)
);
CREATE INDEX library_staging_expiry ON library_staging(updated_at);
ALTER TABLE library_ops ADD COLUMN stage_fingerprints TEXT[];
