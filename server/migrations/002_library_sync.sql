-- 知识库清单、不可变的增量日志与账号私有 blob 所有权。
CREATE TABLE library_blobs (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  sha256 TEXT NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  size BIGINT NOT NULL CHECK (size >= 0),
  PRIMARY KEY (account_id, sha256)
);

CREATE TABLE libraries (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  library_id TEXT NOT NULL,
  name TEXT NOT NULL,
  version BIGINT NOT NULL CHECK (version > 0),
  trashed_at TIMESTAMPTZ,
  expires_at TIMESTAMPTZ,
  PRIMARY KEY (account_id, library_id),
  CHECK ((trashed_at IS NULL) = (expires_at IS NULL))
);

CREATE TABLE library_files (
  account_id TEXT NOT NULL,
  library_id TEXT NOT NULL,
  id TEXT NOT NULL,
  path TEXT NOT NULL,
  path_key TEXT NOT NULL,
  sha256 TEXT NOT NULL,
  PRIMARY KEY (account_id, library_id, id),
  UNIQUE (account_id, library_id, path_key),
  FOREIGN KEY (account_id, library_id) REFERENCES libraries(account_id, library_id) ON DELETE CASCADE,
  FOREIGN KEY (account_id, sha256) REFERENCES library_blobs(account_id, sha256) DEFERRABLE INITIALLY DEFERRED
);

CREATE TABLE library_changes (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  seq BIGINT NOT NULL,
  change JSONB NOT NULL,
  PRIMARY KEY (account_id, seq)
);

CREATE TABLE library_ops (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  op_id TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  result JSONB NOT NULL,
  PRIMARY KEY (account_id, op_id)
);
