import assert from 'node:assert/strict';
import path from 'node:path';
import test from 'node:test';
import { setTimeout as sleep } from 'node:timers/promises';

import { createAccount, issuePairingCode, pairDevice, sha256 } from '../src/auth.mjs';
import { loadConfig } from '../src/config.mjs';
import { startDailyScheduler } from '../src/daily_cards.mjs';
import { createMockModel } from '../src/learning_ai.mjs';
import { AccountScheduler, mapLimited } from '../src/task_scheduler.mjs';
import { api, openEvents, sh, startPostgres, startServer } from './helpers.mjs';

test('并发参数与账号轮转：单账号限流、异常释放、交互任务优先、满队列拒绝', async () => {
  const config = loadConfig({ WORKER_THREADS: '1', DB_POOL_MAX: '3', AI_PER_ACCOUNT: '3', MODEL_RETRIES: '0' });
  assert.equal(config.workerThreads, 1);
  assert.equal(config.dbPoolMax, 3);
  assert.equal(config.aiPerAccount, 3);
  assert.equal(config.modelRetries, 0);
  for (const value of ['0', '1.5', '-2', '10000', '3x']) assert.throws(() => loadConfig({ FILE_CHECK_CONCURRENCY: value }));
  const scheduler = new AccountScheduler(2, 1, 3);
  let release;
  const gate = new Promise((resolve) => { release = resolve; });
  const order = [];
  const blocked = scheduler.run('a', () => gate);
  const background = scheduler.run('a', () => order.push('background'), { background: true });
  const interactive = scheduler.run('a', () => order.push('interactive'));
  await scheduler.run('b', () => order.push('other'));
  assert.deepEqual(order, ['other']);
  const failing = scheduler.run('a', () => { throw new Error('test'); });
  await assert.rejects(scheduler.run('a', () => {}), { code: 'queue_full' });
  release();
  await Promise.all([blocked, background, interactive, assert.rejects(failing, /test/u)]);
  assert.deepEqual(order, ['other', 'interactive', 'background']);
  assert.equal(scheduler.stats().queued, 0);
  assert.equal(scheduler.stats().running, 0);
  await assert.rejects(mapLimited([1, 2, 3], 2, async (n) => {
    if (n === 1) throw new Error('stop');
  }), /stop/u);
});

test('分片暂存、跨片复核、原子发布、过期重放与增量提交', { timeout: 90000 }, async (t) => {
  const pg = await startPostgres();
  let server;
  let events;
  t.after(async () => {
    try {
      await events?.close();
      await server?.close();
    } finally {
      await pg.stop();
      pg.cleanup();
    }
  });
  const now = () => sh(2026, 12, 18, 5);
  const mock = createMockModel();
  let reviews = 0;
  let running = 0;
  let peak = 0;
  const model = {
    name: 'delayed',
    async complete(req) {
      if (req.user.includes('"task":"code_review"')) reviews++;
      running++;
      peak = Math.max(peak, running);
      await sleep(60);
      running--;
      return mock.complete(req);
    },
  };
  server = await startServer({
    url: pg.url, now, model, libraryDir: path.join(path.dirname(pg.databaseDir), 'blobs'),
  });
  const { app: { pool }, base } = server;
  const accounts = ['one', 'two', 'three', 'four'];
  const devices = await Promise.all(accounts.map(async (id) => {
    await createAccount(pool, id, id);
    const { code } = await issuePairingCode(pool, id, 10, now());
    return pairDevice(pool, code, id, now());
  }));
  const token = devices[0].token;
  const post = (route, body, device = token) => api(base, 'POST', '/v1/' + route, { body, token: device });
  const get = (route) => api(base, 'GET', '/v1/' + route, { token });
  assert.equal((await get('me')).body.capabilities.staged_library_commit, true);
  events = openEvents(base, token);
  assert.ok(await events.wait((event) => event.event === 'hello'));

  const content = [0, 23, 65537, 262144].map((size) => Buffer.alloc(size, 7));
  const files = content.map((file) => ({ sha256: sha256(file), size: file.length }));
  async function upload(i) {
    const response = await fetch(base + '/v1/library/blob/' + files[i].sha256, {
      method: 'PUT', headers: { authorization: 'Bearer ' + token }, body: content[i],
    });
    assert.equal(response.status, 200);
    assert.deepEqual(await response.json(), files[i]);
  }
  const library = 'library';
  const stage = (body) => post('library/stage', body);
  const publish = (body) => post('library/publish', body);
  const manifest = () => get('library/manifest?library_id=' + library);
  const request = (id, version) => ({
    library_id: library, op_id: id, base_version: version, name: '测试', deletes: [], upserts: [],
  });
  const row = (i, contentIndex = i % files.length) => ({ id: 'file-' + i, path: 'notes/' + i + '.md', ...files[contentIndex] });
  const incomplete = { ...request('missing', 0), part_count: 2 };
  const firstPart = { ...incomplete, part_index: 0, upserts: [row(1)] };
  assert.equal((await stage(firstPart)).status, 200);
  assert.equal((await stage({ ...firstPart, upserts: [row(2)] })).body.code, 'op_id_reused');
  assert.equal((await publish(incomplete)).body.code, 'missing_parts');
  assert.equal((await stage({ ...firstPart, part_index: 1, upserts: [{ ...row(2), path: 'notes/1.md' }] })).status, 200);
  assert.equal((await publish(incomplete)).body.code, 'path_conflict');
  assert.equal((await manifest()).status, 404);
  const missing = { ...request('absent', 0), part_count: 1, part_index: 0, upserts: [row(0)] };
  await stage(missing);
  assert.deepEqual((await publish(missing)).body.missing, [files[0].sha256]);
  assert.equal((await post('library/publish', missing, devices[1].token)).body.code, 'missing_parts');
  await Promise.all(content.map((_, index) => upload(index)));
  let version = 0;
  for (const count of [100, 2001, 10000]) {
    const commit = { ...request('create-' + count, version), upserts: Array.from({ length: count }, (_, i) => row(i)) };
    if (count <= 2000) {
      assert.equal((await post('library/commit', commit)).body.version, ++version);
    } else {
      const part_count = Math.ceil(count / 1000);
      const header = { library_id: library, op_id: commit.op_id, base_version: version, part_count };
      const parts = Array.from({ length: part_count }, (_, part_index) => ({
        ...commit, part_count, part_index, upserts: commit.upserts.slice(1000 * part_index, 1000 * (part_index + 1)),
      }));
      await Promise.all(parts.reverse().map(async (part) => assert.equal((await stage(part)).status, 200)));
      assert.equal((await manifest()).body.version, version);
      const result = await publish(header);
      assert.equal(result.status, 200);
      assert.equal(result.body.version, ++version);
      assert.equal((await stage(parts[0])).status, 200);
      assert.deepEqual(await publish(header), result);
      assert.equal((await publish({ ...header, library_id: 'different' })).body.code, 'op_id_reused');
    }
    const full = (await manifest()).body;
    assert.equal(full.files.length, count);
    const changed = { ...request('delta-' + count, version), upserts: [row(0, 3)] };
    assert.equal((await post('library/commit', changed)).body.version, ++version);
    const updated = (await manifest()).body;
    assert.equal(updated.files.length, count);
    assert.equal(updated.files.find((f) => f.id === 'file-0').sha256, files[3].sha256);
    assert.ok(await events.wait((e) => e.event === 'change' && e.data.kind === 'library' && e.data.seq === version));
  }
  assert.equal((await pool.query("SELECT count(*) AS n FROM library_staging WHERE op_id LIKE 'create-%'")).rows[0].n, 0);
  const health = (await api(base, 'GET', '/healthz')).body;
  assert.ok(health.workers.threads >= 1);
  assert.equal(health.queues.transfers.queued, 0);

  await t.test('并发出卡重试失败和超时认领，重复代码审查合并', async () => {
    const op = (entity, id, payload) => ({ op_id: id, entity, record_id: id, payload, kind: 'upsert', base_version: 0 });
    await Promise.all(devices.map(async (d) => {
      const result = await post('sync/push', { ops: [
        op('plan_version', 'route', { parsed_json: JSON.stringify({ title: 'sample', days: [{ day: 1, title: 'task', todos: [] }] }) }),
        op('plan_state', 'current', { start_day_key: 20261218, version_id: 'route' }),
      ] }, d.token);
      assert.ok(result.body.results.every((item) => item.status === 'ok'));
    }));
    await pool.query(`INSERT INTO daily_batches(account_id, day_key, status, attempts, updated_at)
      SELECT id, 20261218, CASE WHEN id='one' THEN 'failed' ELSE 'generating' END, 1, now()-interval '1 hour' FROM accounts`);
    const daily = startDailyScheduler({ pool, model, now, retries: 0, intervalMs: 60000 });
    try {
      await daily.first;
      await daily.tick();
    } finally {
      await daily.stop();
    }
    assert.equal(peak, 3);
    const batches = await pool.query("SELECT attempts, jsonb_array_length(card_ids) AS n FROM daily_batches WHERE status='ready'");
    assert.equal(batches.rowCount, accounts.length);
    assert.ok(batches.rows.every((row) => row.attempts === 2 && row.n === 10));
    const body = { submission_id: 'submission', code: 'test' };
    const results = await Promise.all(Array.from({ length: 6 }, () => post('code-review', body)));
    assert.equal(results[0].status, 200);
    for (const result of results) assert.deepEqual(result, results[0]);
    assert.equal(reviews, 1);
    assert.equal((await pool.query("SELECT count(*) AS n FROM records WHERE entity='card' AND data->>'source'='code_review'")).rows[0].n, 2);
  });
});
