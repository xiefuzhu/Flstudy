CREATE TABLE library_activity (
  account_id TEXT NOT NULL REFERENCES accounts(id) ON DELETE CASCADE,
  op_id TEXT NOT NULL,
  seq BIGINT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('reading_position', 'chat_message')),
  payload JSONB NOT NULL,
  PRIMARY KEY (account_id, op_id),
  UNIQUE (account_id, seq)
);
