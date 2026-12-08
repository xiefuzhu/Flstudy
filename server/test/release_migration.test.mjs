import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { cp, mkdtemp, readFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import test from 'node:test';
import pg from 'pg';

import { createAccount, issuePairingCode } from '../src/auth.mjs';
import { api, startPostgres, startServer } from './helpers.mjs';

test('旧 PostgreSQL 升级后校验原记录，并从数据库和文件卷副本恢复文档', async (t) => {
  const temp = await mkdtemp(path.join(tmpdir(), 'flstudy-release-backup-'));
  const database = await startPostgres();
  let restored;
  let app;
  t.after(async () => {
    await app?.close();
    await restored?.stop();
    await database.stop();
    database.cleanup();
    await rm(temp, { recursive: true, force: true });
  });
  const legacy = new pg.Client(database.url);
  await legacy.connect();
  try {
    await legacy.query(await readFile(new URL('../migrations/001_learning.sql', import.meta.url), 'utf8'));
    await legacy.query(`CREATE TABLE schema_migrations (name TEXT PRIMARY KEY, applied_at TIMESTAMPTZ NOT NULL DEFAULT now());
      INSERT INTO schema_migrations(name) VALUES ('001_learning.sql');
      INSERT INTO accounts(id,name,seq) VALUES ('restore','备份演练',1);
      INSERT INTO records(account_id,entity,record_id,data,version,seq)
      VALUES ('restore','review_state','old-card','{"due_at_ms":1800000000000}',1,1);`);
  } finally {
    await legacy.end();
  }
  const volume = path.join(temp, 'volume');
  app = await startServer({ url: database.url, libraryDir: volume });
  const migrations = (await api(app.base, 'GET', '/healthz')).body.migrations;
  assert.ok(migrations.includes('001_learning.sql') && migrations.includes('006_library_blob_gc.sql'));
  const original = await app.app.pool.query("SELECT data,version,seq FROM records WHERE record_id='old-card'");
  assert.deepEqual(original.rows, [{ data: { due_at_ms: 1800000000000 }, version: 1, seq: 1 }]);
  await createAccount(app.app.pool, 'other', '对照账号');
  const pairing = await issuePairingCode(app.app.pool, 'restore', 10, new Date());
  const { token } = (await api(app.base, 'POST', '/v1/pair', { body: { code: pairing.code, device_name: '备份验证' } })).body;
  const uploads = [
    ['guide', 'guide.md', Buffer.from('# 备份演练\n![附件](picture.png)')],
    ['picture', 'picture.png', Buffer.from([137, 80, 78, 71, 13, 10])],
  ];
  const files = [];
  for (const [id, filename, bytes] of uploads) {
    const sha256 = createHash('sha256').update(bytes).digest('hex');
    const put = await fetch(`${app.base}/v1/library/blob/${sha256}`, { method: 'PUT', headers: { authorization: `Bearer ${token}` }, body: bytes });
    assert.equal(put.status, 200);
    await put.arrayBuffer();
    files.push({ id, path: filename, size: bytes.length, sha256 });
  }
  const commit = await api(app.base, 'POST', '/v1/library/commit', { token, body: {
    op_id: 'backup-library', library_id: 'backup-library', base_version: 0, name: '备份验证库', upserts: files, deletes: [],
  } });
  assert.equal(commit.status, 200);
  await app.close();
  app = null;
  await database.stop();
  const copiedDatabase = path.join(temp, 'database-copy');
  const copiedVolume = path.join(temp, 'volume-copy');
  await cp(database.databaseDir, copiedDatabase, { recursive: true });
  await cp(volume, copiedVolume, { recursive: true });
  restored = await startPostgres({ dir: copiedDatabase });
  app = await startServer({ url: restored.url, libraryDir: copiedVolume });
  const manifest = await api(app.base, 'GET', '/v1/library/manifest?library_id=backup-library', { token });
  assert.deepEqual(manifest.body.files, files);
  for (const [index, file] of files.entries()) {
    const download = await fetch(`${app.base}/v1/library/blob/${file.sha256}`, { headers: { authorization: `Bearer ${token}` } });
    assert.equal(download.status, 200);
    assert.deepEqual(Buffer.from(await download.arrayBuffer()), uploads[index][2]);
  }
  const records = await api(app.base, 'GET', '/v1/sync/pull', { token });
  assert.equal(records.body.changes[0].data.due_at_ms, 1800000000000);
  assert.deepEqual((await api(app.base, 'GET', '/healthz')).body.migrations, migrations);
});
