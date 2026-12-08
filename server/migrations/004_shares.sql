-- 待接收邀请保留发送时的清单和路线内容，已接收结果供其他设备重取。
CREATE TABLE share_invites (
  id TEXT PRIMARY KEY,
  sender_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  recipient_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  op_id TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  snapshot JSONB NOT NULL,
  created_at TIMESTAMPTZ NOT NULL,
  received_seq BIGINT NOT NULL,
  accepted_at TIMESTAMPTZ,
  result JSONB,
  UNIQUE (sender_id, op_id),
  UNIQUE (id, sender_id),
  CHECK (sender_id <> recipient_id),
  CHECK ((accepted_at IS NULL) = (result IS NULL))
);
CREATE INDEX share_invites_inbox ON share_invites(recipient_id, received_seq DESC);

-- 有效邀请持有原账号的 blob 引用，即使原清单已经更新或删除。
CREATE TABLE share_blob_pins (
  invite_id TEXT NOT NULL,
  sender_id TEXT NOT NULL,
  sha256 TEXT NOT NULL,
  PRIMARY KEY (invite_id, sha256),
  FOREIGN KEY (invite_id, sender_id) REFERENCES share_invites(id, sender_id) ON DELETE CASCADE,
  FOREIGN KEY (sender_id, sha256) REFERENCES library_blobs(account_id, sha256) DEFERRABLE INITIALLY DEFERRED
);
CREATE INDEX share_blob_pins_blob ON share_blob_pins(sender_id, sha256);
