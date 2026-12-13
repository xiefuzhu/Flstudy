import assert from 'node:assert/strict';
import path from 'node:path';
import test from 'node:test';

import { createAccount, issuePairingCode, pairDevice, sha256 } from '../src/auth.mjs';
import { createMockModel } from '../src/learning_ai.mjs';
import { api, openEvents, sh, startPostgres, startServer } from './helpers.mjs';

test('10 个账号各 3 台设备并行同步、实时通知、文档校验与版本竞争', { timeout: 90000 }, async (t) => {
  const pg = await startPostgres();
  const connections = [];
  let server;
  t.after(async () => {
    try {
      await Promise.all(connections.map((events) => events.close()));
      await server?.close();
    } finally {
      await pg.stop();
      pg.cleanup();
    }
  });
  const now = () => sh(2026, 12, 18, 7);
  server = await startServer({
    url: pg.url, now, model: createMockModel(), libraryDir: path.join(path.dirname(pg.databaseDir), 'blobs'),
  });
  const { app: { pool }, base } = server;
  const accounts = Array.from({ length: 10 }, (_, i) => 'account-' + i);
  await Promise.all(accounts.map((account) => createAccount(pool, account, account)));
  const devices = await Promise.all(accounts.flatMap((account, i) => [0, 1, 2].map(async (slot) => {
    const { code } = await issuePairingCode(pool, account, 10, now());
    const { token } = await pairDevice(pool, code, 'device-' + slot, now());
    const events = openEvents(base, token);
    connections.push(events);
    assert.ok(await events.wait((event) => event.event === 'hello', 10000));
    const content = Buffer.alloc(128 * 1024 + slot, i * 3 + slot);
    const file = { id: 'doc', path: '测试.md', size: content.length, sha256: sha256(content) };
    return {
      account, slot, events, content, file, library: 'library-' + slot,
      post: (url, body) => api(base, 'POST', '/v1/' + url, { token, body }),
      get: (url) => api(base, 'GET', '/v1/' + url, { token }),
      blob: (sha, method = 'GET', body, headers) => fetch(base + '/v1/library/blob/' + sha, {
        method, body, headers: { authorization: 'Bearer ' + token, ...headers },
      }),
    };
  })));
  assert.equal((await api(base, 'GET', '/healthz')).body.sse_connections, 30);

  // 不同账号刻意复用相同记录、库和操作 ID。只给第一个账号写入一个标记，其他账号不应收到该通知。
  const write = (d, id) => d.post('sync/push', { ops: [{
    op_id: id, entity: 'todo_state', kind: 'upsert', record_id: id, base_version: 0,
    payload: { done: 1, owner: d.account, slot: d.slot },
  }] });
  const waitChange = (d, kind, seq) => d.events.wait((event) =>
    event.event === 'change' && event.data.kind === kind && event.data.seq === seq, 10000);
  assert.equal((await write(devices[0], 'marker')).status, 200);
  await Promise.all(devices.slice(0, 3).map(async (d) => assert.ok(await waitChange(d, 'learning', 1))));
  const head = (d) => d.account === accounts[0] ? 4 : 3;
  await Promise.all(devices.map(async (d) => {
    const [writeResult, upload] = await Promise.all([
      write(d, 'todo-' + d.slot), d.blob(d.file.sha256, 'PUT', d.content),
    ]);
    assert.equal(writeResult.body.results[0].status, 'ok');
    assert.equal(upload.status, 200);
    assert.deepEqual(await upload.json(), { sha256: d.file.sha256, size: d.file.size });
    assert.ok(await waitChange(d, 'learning', head(d)));
    const { body } = await d.get('sync/pull?since=0');
    assert.equal(body.changes.length, head(d));
    assert.ok(body.changes.every((row) => row.data.owner === d.account));
    assert.deepEqual(body.changes.filter((row) => row.id !== 'marker').map((row) => row.data.slot).sort(), [0, 1, 2]);
  }));

  await Promise.all(devices.map(async (d, i) => {
    const result = await d.post('library/commit', {
      library_id: d.library, op_id: 'commit-' + d.slot, name: d.library, base_version: 0, upserts: [d.file], deletes: [],
    });
    assert.equal(result.status, 200);
    assert.ok(await waitChange(d, 'library', head(d) + 3));
    const other = devices[i - d.slot + (d.slot + 1) % 3];
    const manifest = await d.get('library/manifest?library_id=' + other.library);
    assert.deepEqual(manifest.body.files, [other.file]);
    const download = await d.blob(other.file.sha256);
    assert.equal(download.status, 200);
    assert.equal(sha256(Buffer.from(await download.arrayBuffer())), other.file.sha256);
    const tail = await d.blob(other.file.sha256, 'GET', undefined, { range: 'bytes=65536-' });
    assert.equal(tail.status, 206);
    assert.equal(sha256(Buffer.from(await tail.arrayBuffer())), sha256(other.content.subarray(65536)));
    const foreign = await d.blob(devices[(i + 3) % devices.length].file.sha256, 'HEAD');
    assert.equal(foreign.status, 404);
    const kinds = d.events.events.filter((e) => e.event === 'change').map((e) => e.data.kind);
    assert.equal(kinds.filter((kind) => kind === 'learning').length, head(d));
    assert.equal(kinds.filter((kind) => kind === 'library').length, 3);
  }));

  const race = await Promise.all(devices.map((d) => d.post('library/commit', {
    library_id: 'library-0', op_id: 'race-' + d.slot, name: d.library, base_version: 1, upserts: [d.file], deletes: [],
  })));
  for (let i = 0; i < race.length; i += 3) {
    const results = race.slice(i, i + 3);
    assert.deepEqual(results.map((r) => r.status).sort(), [200, 409, 409]);
    assert.ok(results.filter((r) => r.status === 409).every((r) => r.body.code === 'version_conflict'));
  }
});
