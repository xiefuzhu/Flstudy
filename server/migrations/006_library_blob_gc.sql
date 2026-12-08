-- NULL 代表旧版没有记录上传是否已提交，清理时保留这些内容。
ALTER TABLE library_blobs ADD COLUMN upload_pending BOOLEAN;
ALTER TABLE library_blobs ALTER COLUMN upload_pending SET DEFAULT FALSE;

CREATE TABLE library_blob_gc (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  sha256 TEXT NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  PRIMARY KEY (account_id, sha256)
);

CREATE INDEX library_files_blob ON library_files(account_id, sha256);
CREATE INDEX libraries_trash_expiry ON libraries(expires_at, account_id) WHERE trashed_at IS NOT NULL;
