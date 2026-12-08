import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdir, mkdtemp, readdir, rename, rm, rmdir, stat } from 'node:fs/promises';
import http from 'node:http';
import path from 'node:path';
import { Readable, Writable } from 'node:stream';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

import { createAccount, issuePairingCode, pairDevice } from '../src/auth.mjs';
import { loadConfig } from '../src/config.mjs';
import { createPool, migrate } from '../src/db.mjs';
import { createApp } from '../src/index.mjs';
import { createLibrarySync, isLibraryPath, parseRange } from '../src/library_sync.mjs';
import { createShares } from '../src/share.mjs';
import { openEvents, startPostgres } from './helpers.mjs';

const digest = (s) => createHash('sha256').update(s).digest('hex');

test('知识库路径和 Range 校验', () => {
  for (const p of ['a.md', '中文/资料 1.png', '.hidden/config.json']) assert.equal(isLibraryPath(p), true, p);
  for (const p of ['', '/a', 'a/', '.', '..', 'a//b', 'a/../b', 'a/./b', 'A:\\B', 'A:/B', 'a\\b', 'a\0b', 'a\nb',
    'a/b.', 'a/b ', 'NUL', 'a/con .png', 'a/LPT².md', 'a:b', 'a/<b>', 'a/\ud800', 'a'.repeat(256)]) {
    assert.equal(isLibraryPath(p), false, JSON.stringify(p));
  }
  assert.deepEqual(parseRange('bytes=1-2', 4), { start: 1, end: 2 });
  assert.deepEqual(parseRange('bytes=2-', 4), { start: 2, end: 3 });
  assert.deepEqual(parseRange('bytes=-2', 4), { start: 2, end: 3 });
  assert.deepEqual(parseRange('bytes=0-99999999999999999999999', 4), { start: 0, end: 3 });
  assert.deepEqual(parseRange('bytes=-99999999999999999999999', 4), { start: 0, end: 3 });
  for (const h of ['bytes=-0', 'bytes=4-', 'bytes=3-2', 'bytes=0-1,2-3', 'bytes=-', 'items=0-1']) {
    assert.equal(parseRange(h, 4), null, h);
  }
  assert.equal(parseRange('bytes=0-0', 0), null);
  assert.equal(loadConfig({ LIBRARY_MAX_BLOB_BYTES: '12' }).libraryMaxBlobBytes, 12);
  assert.throws(() => loadConfig({ LIBRARY_MAX_BLOB_BYTES: '-1' }));
});

test('知识库 HTTP 与 PostgreSQL：鉴权、上传、原子清单、游标、冲突及回收站', async (t) => {
  const db = await startPostgres();
  let app;
  let events;
  let storage;
  t.after(async () => {
    try {
      await events?.close();
      await app?.close();
    } finally {
      await db.stop();
      db.cleanup();
      if (storage) await rm(storage, { recursive: true, force: true });
    }
  });
  storage = await mkdtemp(fileURLToPath(new URL('../.library-sync-test-', import.meta.url)));
  let clock = new Date('2027-01-01T00:00:00Z');
  const config = { ...loadConfig({}), databaseUrl: db.url, libraryDir: storage, libraryMaxBlobBytes: 8 };
  const pool = createPool(db.url);
  app = await createApp({ config, pool, now: () => clock, log: () => {}, scheduler: false });
  await new Promise((r) => app.server.listen(0, '127.0.0.1', r));
  const server = `http://127.0.0.1:${app.server.address().port}`;
  const a = await device('alpha');
  const b = await device('beta');
  async function device(id) {
    await createAccount(pool, id, id);
    const { code } = await issuePairingCode(pool, id, 10, clock);
    return (await pairDevice(pool, code, 'test', clock)).token;
  }
  events = openEvents(server, a);
  assert.ok(await events.wait((e) => e.event === 'hello'));
  const fetchApi = (route, { method = 'GET', token = a, body, headers } = {}) => fetch(`${server}/v1/library/${route}`, {
    method, headers: { ...(token ? { authorization: `Bearer ${token}` } : {}), ...headers }, body,
  });
  const post = async (route, body, token) => {
    const r = await fetchApi(route, { method: 'POST', token, body: JSON.stringify(body), headers: { 'content-type': 'application/json' } });
    return { status: r.status, body: await r.json() };
  };
  const pull = async (since, limit) => (await fetchApi(`pull?since=${since}${limit ? `&limit=${limit}` : ''}`)).json();
  const manifest = async (token = a) => fetchApi('manifest?library_id=reading', { token });
  const blob = `blob/${digest('abcdef')}`;
  const put = (body, route = blob, token = a) => fetchApi(route, { method: 'PUT', body, token });
  const head = (token) => fetchApi(blob, { method: 'HEAD', token });
  const file = { id: 'doc-1', path: 'notes/一.md', sha256: digest('abcdef'), size: 6 };
  const initial = { op_id: 'first', library_id: 'reading', base_version: 0, name: '读书', upserts: [file], deletes: [] };

  assert.equal((await put('abcdef', blob, null)).status, 401);
  assert.equal((await fetchApi(blob, { token: null })).status, 401);
  assert.equal((await fetchApi('blob/' + 'A'.repeat(64))).status, 400);
  assert.equal((await head()).status, 404);
  assert.equal((await post('commit', initial, null)).status, 401);
  assert.equal((await fetchApi('pull', { token: null })).status, 401);
  assert.equal((await manifest(null)).status, 401);
  assert.equal((await post('commit', { ...initial, library_id: '../escape' })).status, 400);
  assert.equal((await post('commit', { ...initial, upserts: [{ ...file, path: '../escape' }] })).status, 400);
  assert.equal((await post('commit', initial)).body.code, 'missing_blob');
  assert.equal((await manifest()).status, 404);
  assert.equal((await put('bad')).status, 422);
  assert.equal((await put('123456789')).status, 413);
  // 不带 Content-Length 的分块上传也必须在超限时中止，不发布残缺文件。
  const chunkedStatus = await new Promise((resolve, reject) => {
    const req = http.request(`${server}/v1/library/${blob}`, { method: 'PUT', headers: { authorization: `Bearer ${a}` } }, (res) => {
      res.resume();
      resolve(res.statusCode);
    });
    req.on('error', reject);
    req.write('12345');
    req.end('6789');
  });
  assert.equal(chunkedStatus, 413);
  assert.equal((await head()).status, 404);
  for (const r of await Promise.all([put('abcdef'), put('abcdef')])) {
    assert.equal(r.status, 200);
    assert.deepEqual(await r.json(), { sha256: file.sha256, size: 6 });
  }
  const empty = `blob/${digest('')}`;
  assert.equal((await put('', empty)).status, 200);
  assert.equal((await fetchApi(empty, { headers: { range: 'bytes=0-0' } })).headers.get('content-range'), 'bytes */0');
  const owned = await head();
  assert.equal(owned.status, 200);
  assert.equal(owned.headers.get('content-length'), '6');
  assert.equal(await owned.text(), '');
  assert.equal((await head(b)).status, 404);
  assert.equal((await fetchApi(blob, { token: b, headers: { range: 'bytes=0-3' } })).status, 404);
  assert.equal((await post('commit', initial, b)).body.code, 'missing_blob');
  const partial = await fetchApi(blob, { headers: { range: 'bytes=2-4', 'if-range': `"${file.sha256}"` } });
  assert.equal(partial.status, 206);
  assert.equal(partial.headers.get('etag'), `"${file.sha256}"`);
  assert.equal(partial.headers.get('content-range'), 'bytes 2-4/6');
  assert.equal(await partial.text(), 'cde');
  const full = await fetchApi(blob, { headers: { range: 'bytes=1-', 'if-range': '"stale"' } });
  assert.equal(full.status, 200);
  assert.equal(await full.text(), 'abcdef');
  const badRange = await fetchApi(blob, { headers: { range: 'bytes=9-10' } });
  assert.equal(badRange.status, 416);
  assert.equal(badRange.headers.get('content-range'), 'bytes */6');
  assert.ok((await readdir(path.join(storage, digest('alpha')))).every((p) => !p.startsWith('.upload-')));

  assert.equal((await post('commit', { ...initial, upserts: [{ ...file, size: 5 }] })).body.code, 'size_mismatch');
  const [first, duplicate] = await Promise.all([post('commit', initial), post('commit', initial)]);
  assert.deepEqual(duplicate, first);
  assert.equal(first.body.version, 1);
  assert.ok(await events.wait((e) => e.event === 'change' && e.data.seq === first.body.seq));
  assert.deepEqual((await (await manifest()).json()).files, [file]);
  assert.equal((await manifest(b)).status, 404);
  assert.equal((await post('commit', { ...initial, name: '不应重写' })).body.code, 'op_id_reused');
  const stale = await post('commit', { ...initial, op_id: 'stale', upserts: [], deletes: [file.id] });
  assert.equal(stale.status, 409);
  assert.equal(stale.body.code, 'version_conflict');
  assert.equal(stale.body.current.version, 1);
  assert.deepEqual((await (await manifest()).json()).files, [file]);
  const renamed = { ...file, path: 'notes/改名.md' };
  const secondOp = { ...initial, op_id: 'rename', base_version: 1, upserts: [renamed] };
  for (const p of ['NOTES', 'NOTES/一.md', 'notes/一.md/child']) {
    const result = await post('commit', { ...secondOp, upserts: [{ ...file, id: 'other', path: p }] });
    assert.equal(result.body.code, 'path_conflict', p);
  }
  const second = await post('commit', secondOp);
  assert.equal(second.body.version, 2);
  assert.deepEqual((await (await manifest()).json()).files, [renamed]);
  assert.equal((await fetchApi(blob)).status, 200);
  assert.equal((await put('abcdef', blob, b)).status, 200);
  assert.equal((await post('commit', initial, b)).body.version, 1);
  assert.deepEqual((await (await manifest(b)).json()).files, [file]);

  const p1 = await pull(0, 1);
  assert.equal(p1.more, true);
  assert.equal(p1.cursor, first.body.seq);
  assert.deepEqual(p1.changes[0].upserts, [file]);
  const p2 = await pull(p1.cursor, 1);
  assert.equal(p2.more, false);
  assert.equal(p2.changes[0].base_version, 1);
  assert.deepEqual(p2.changes[0].upserts, [renamed]);
  const beta = await (await fetchApi('pull', { token: b })).json();
  assert.equal(beta.changes.length, 1);
  assert.deepEqual(beta.changes[0].upserts, [file]);
  // 学习协议写入使用同一账号头部，但不能在知识库流产生变化。
  await pool.query('UPDATE accounts SET seq=seq+1 WHERE id=$1', ['alpha']);
  assert.deepEqual(await pull(p2.cursor), { cursor: p2.cursor + 1, more: false, changes: [] });
  assert.deepEqual(await (await fetch(`${server}/v1/sync/pull?since=0`, {
    headers: { authorization: `Bearer ${a}` },
  })).json(), { cursor: 0, more: false, changes: [], head: p2.cursor + 1 });

  const trashOp = { op_id: 'trash', library_id: 'reading', base_version: 2 };
  const trashed = await post('trash', trashOp);
  assert.equal(trashed.body.deleted, true);
  assert.equal(trashed.body.expires_at, '2027-01-31T00:00:00.000Z');
  assert.deepEqual(await post('trash', trashOp), trashed);
  assert.deepEqual((await (await manifest()).json()).files, []);
  assert.equal((await post('commit', { ...secondOp, op_id: 'while-trashed', base_version: 3 })).body.code, 'state_conflict');
  assert.equal((await pull(second.body.seq)).changes[0].kind, 'trash');
  const restored = await post('restore', { ...trashOp, op_id: 'restore', base_version: 3 });
  assert.equal(restored.body.version, 4);
  assert.equal(restored.body.deleted, false);
  assert.equal((await pull(trashed.body.seq)).changes[0].kind, 'restore');
  assert.deepEqual((await (await manifest()).json()).files, [renamed]);
  const removed = await post('commit', { ...secondOp, op_id: 'delete-file', base_version: 4, upserts: [], deletes: [file.id] });
  assert.equal(removed.body.version, 5);
  assert.deepEqual((await pull(restored.body.seq)).changes[0].deletes, [file.id]);
  assert.deepEqual((await (await manifest()).json()).files, []);
  const trashedAgain = await post('trash', { ...trashOp, op_id: 'trash-again', base_version: 5 });
  clock = new Date(trashedAgain.body.expires_at);
  assert.equal((await post('restore', { ...trashOp, op_id: 'too-late', base_version: 6 })).status, 410);
  const gc = createLibrarySync({ pool, directory: storage, now: () => clock, onChange: () => {} });
  assert.deepEqual(await gc.collectExpiredTrash(), { releasedFiles: 0, removedBlobs: 0 });
  assert.equal((await head()).status, 200, '普通清单删除不属于回收站释放');
});

test('回收站 GC 按账号保留引用与待提交上传，失败后重跑', async (t) => {
  const db = await startPostgres();
  const pool = createPool(db.url);
  let storage;
  t.after(async () => {
    try {
      await pool.end();
    } finally {
      await db.stop();
      db.cleanup();
      if (storage) await rm(storage, { recursive: true, force: true });
    }
  });
  storage = await mkdtemp(fileURLToPath(new URL('../.library-gc-test-', import.meta.url)));
  await migrate(pool);
  const day = 86400000;
  const start = new Date('2027-01-01T00:00:00Z').getTime();
  let clock = start;
  const options = { pool, directory: storage, maxBlobBytes: 1024 * 1024, now: () => new Date(clock), onChange: () => {} };
  const library = createLibrarySync(options);
  const shares = createShares(options);
  await createAccount(pool, 'alpha', '甲');
  await createAccount(pool, 'beta', '乙');
  const blobRoute = (sha) => `/v1/library/blob/${sha}`;
  const blobPath = (sha, account = 'alpha') => path.join(storage, digest(account), sha);
  async function upload(content, id, account = 'alpha') {
    const sha = digest(content);
    const req = Object.assign(Readable.from([content]), { method: 'PUT', headers: {}, complete: true });
    await library.blob(req, null, blobRoute(sha), account);
    return { id, path: `${id}.md`, sha256: sha, size: content.length };
  }
  const commit = (id, files, version = 0) => library.operation('alpha', 'commit', {
    op_id: `${id}-commit-${version}`, library_id: id, base_version: version, name: id, upserts: files, deletes: [],
  });
  const trash = (id, version = 1) => library.operation('alpha', 'trash', {
    op_id: `${id}-trash`, library_id: id, base_version: version,
  });

  const content = Buffer.alloc(256 * 1024, 42);
  const released = await upload(content, 'released');
  const shared = await upload(Buffer.from('分享正文'), 'shared');
  const recoverable = await upload(Buffer.from('可恢复'), 'recoverable');
  const active = await upload(Buffer.from('仍在使用'), 'active');
  const pending = await upload(Buffer.from('待提交'), 'pending');
  const legacy = await upload(Buffer.from('旧版上传状态未知'), 'legacy');
  const unattached = await upload(Buffer.from('没有关联过清单'), 'unattached');
  const files = [released, shared, recoverable, active, pending, legacy];
  await commit('expired', files);
  await commit('recoverable', [recoverable]);
  await commit('active', [active]);
  await upload(Buffer.from('待提交'), pending.id);
  await pool.query('UPDATE library_blobs SET upload_pending=NULL WHERE account_id=$1 AND sha256=$2', ['alpha', legacy.sha256]);
  await upload(content, released.id, 'beta');
  const selection = { recipient_id: 'beta', library_id: 'expired', file_ids: [shared.id] };
  const { preview_token } = await shares.preview('alpha', selection);
  const { invite_id } = await shares.invite('alpha', { ...selection, op_id: 'invite', preview_token });
  const tombstone = await trash('expired');
  clock = start + day;
  await trash('recoverable');
  const historyBefore = await library.pull('alpha', new URLSearchParams());
  clock = Date.parse(tombstone.expires_at) - 1;
  assert.deepEqual(await library.collectExpiredTrash(), { releasedFiles: 0, removedBlobs: 0 });
  clock++;

  // 同摘要的新上传仍在写临时文件，到期清理完成后再发布。
  const uploading = Promise.withResolvers();
  const finishUpload = Promise.withResolvers();
  const uploadRequest = Object.assign(Readable.from((async function* () {
    yield content.subarray(0, 65536);
    uploading.resolve();
    await finishUpload.promise;
    yield content.subarray(65536);
  })()), { method: 'PUT', headers: {}, complete: true });
  const newUpload = library.blob(uploadRequest, null, blobRoute(released.sha256), 'alpha');

  // 下载已经打开文件，暂停写入直到两次并行清理结束，检查剩余内容仍读得出。
  const chunks = [];
  const reading = Promise.withResolvers();
  const resume = Promise.withResolvers();
  const response = new Writable({ write(chunk, encoding, callback) {
    chunks.push(chunk);
    reading.resolve();
    resume.promise.then(() => callback());
  } });
  response.writeHead = (status) => assert.equal(status, 200);
  const download = library.blob({ method: 'GET', headers: {} }, response, blobRoute(released.sha256), 'alpha');
  try {
    await Promise.all([Promise.race([reading.promise, download]), Promise.race([uploading.promise, newUpload])]);
    const results = await Promise.all([library.collectExpiredTrash(), createLibrarySync(options).collectExpiredTrash()]);
    assert.equal(results.reduce((sum, r) => sum + r.releasedFiles, 0), files.length);
    assert.equal(results.reduce((sum, r) => sum + r.removedBlobs, 0), 1);
    await assert.rejects(stat(blobPath(released.sha256)), { code: 'ENOENT' });
    await assert.rejects(library.blob({ method: 'HEAD', headers: {} }, null, blobRoute(released.sha256), 'alpha'), { code: 'blob_not_found' });
  } finally {
    resume.resolve();
    finishUpload.resolve();
    await Promise.all([download, newUpload]);
  }
  assert.deepEqual(Buffer.concat(chunks), content);
  assert.equal((await stat(blobPath(released.sha256))).size, content.length);
  assert.equal((await stat(blobPath(released.sha256, 'beta'))).size, content.length);
  for (const file of [shared, recoverable, active, pending, legacy, unattached]) {
    assert.equal((await stat(blobPath(file.sha256))).size, file.size);
  }
  const manifest = await library.manifest('alpha', 'expired');
  assert.deepEqual(manifest, { library_id: 'expired', version: tombstone.version, name: 'expired',
    deleted: true, trashed_at: tombstone.trashed_at, expires_at: tombstone.expires_at, files: [] });
  assert.deepEqual(await library.pull('alpha', new URLSearchParams()), historyBefore);
  assert.deepEqual(historyBefore.changes.find((change) => change.library_id === 'expired' && change.kind === 'commit').upserts, files);
  await assert.rejects(library.operation('alpha', 'restore', { op_id: 'expired-restore', library_id: 'expired', base_version: 2 }), { code: 'trash_expired' });
  await library.operation('alpha', 'restore', { op_id: 'recoverable-restore', library_id: 'recoverable', base_version: 2 });
  assert.deepEqual((await library.manifest('alpha', 'recoverable')).files, [recoverable]);

  // 邀请接收后解除 pin。让源路径暂时无法 unlink，验证重跑可完成清理，接收方的独立副本仍可读。
  const accepted = await shares.accept('beta', { invite_id });
  const filename = blobPath(shared.sha256);
  const backup = `${filename}.test-backup`;
  await rename(filename, backup);
  await mkdir(filename);
  await assert.rejects(library.collectExpiredTrash(), AggregateError);
  assert.equal((await stat(filename)).isDirectory(), true);
  await rmdir(filename);
  await rename(backup, filename);
  assert.deepEqual(await createLibrarySync(options).collectExpiredTrash(), { releasedFiles: 0, removedBlobs: 1 });
  await assert.rejects(stat(filename), { code: 'ENOENT' });
  assert.equal((await stat(blobPath(shared.sha256, 'beta'))).size, shared.size);
  assert.equal((await library.manifest('beta', accepted.libraries[0].library_id)).files[0].sha256, shared.sha256);
  assert.deepEqual(await library.collectExpiredTrash(), { releasedFiles: 0, removedBlobs: 0 });
});
