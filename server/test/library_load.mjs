// 独立压力验证，按需运行 node --test --test-reporter=tap test/library_load.mjs。
// 数据只写入临时 PostgreSQL 和临时资料目录，模拟客户端与服务端处于同一 Node 进程。
import assert from 'node:assert/strict';
import path from 'node:path';
import { monitorEventLoopDelay, performance } from 'node:perf_hooks';
import test from 'node:test';
import { setTimeout as sleep } from 'node:timers/promises';

import { createAccount, issuePairingCode, pairDevice, sha256 } from '../src/auth.mjs';
import { loadConfig } from '../src/config.mjs';
import { createApp } from '../src/index.mjs';
import { mapLimited } from '../src/task_scheduler.mjs';
import { api, startPostgres } from './helpers.mjs';

const MiB = 1024 ** 2;
const round = (x) => Number(x.toFixed(2));

async function fixture(t, serial = false) {
  const pg = await startPostgres();
  let app;
  t.after(async () => {
    try {
      await app?.close();
    } finally {
      await pg.stop();
      pg.cleanup();
    }
  });
  const config = loadConfig({
    DATABASE_URL: pg.url,
    LIBRARY_STORAGE_DIR: path.join(path.dirname(pg.databaseDir), 'library'),
    ...(serial ? {
      WORKER_THREADS: '1', FILE_CHECK_CONCURRENCY: '1', BLOB_TRANSFER_CONCURRENCY: '1', BLOB_PER_ACCOUNT: '1',
    } : {}),
  });
  app = await createApp({ config, scheduler: false, log: () => {} });
  await new Promise((resolve) => app.server.listen(0, '127.0.0.1', resolve));
  const base = 'http://127.0.0.1:' + app.server.address().port;
  await createAccount(app.pool, 'load', '测试');
  const { code } = await issuePairingCode(app.pool, 'load', 10);
  const { token } = await pairDevice(app.pool, code, '压测');
  const headers = { authorization: 'Bearer ' + token };
  const route = base + '/v1/library/blob/';
  return {
    post: async (name, body) => {
      const result = await api(base, 'POST', '/v1/library/' + name, { token, body });
      assert.equal(result.status, 200, name + ': ' + result.body?.code);
      return result.body;
    },
    manifest: async (id) => {
      const result = await api(base, 'GET', '/v1/library/manifest?library_id=' + id, { token });
      assert.equal(result.status, 200);
      return result.body;
    },
    upload: async (i, size) => {
      const content = Buffer.alloc(size, i % 256);
      content.writeUInt32BE(i);
      const digest = sha256(content);
      const response = await fetch(route + digest, { method: 'PUT', headers, body: content });
      assert.equal(response.status, 200);
      assert.deepEqual(await response.json(), { size, sha256: digest });
      return { id: 'f' + i, path: 'pages/' + i + '.md', size, sha256: digest };
    },
    download: async (file) => {
      const response = await fetch(route + file.sha256, { headers });
      assert.equal(response.status, 200);
      const content = Buffer.from(await response.arrayBuffer());
      assert.equal(content.length, file.size);
      assert.equal(sha256(content), file.sha256);
    },
  };
}

async function measure(t, name, action) {
  const delay = monitorEventLoopDelay({ resolution: 1 });
  const startRss = process.memoryUsage.rss();
  let peak = startRss;
  const sample = setInterval(() => { peak = Math.max(peak, process.memoryUsage.rss()); }, 10);
  delay.enable();
  const start = performance.now();
  try {
    const { bytes, files } = await action();
    const seconds = (performance.now() - start) / 1000;
    t.diagnostic(JSON.stringify({
      name, files, seconds: round(seconds), filesPerSecond: round(files / seconds),
      transferredMiB: round(bytes / MiB), MiBPerSecond: round(bytes / MiB / seconds),
      startRssMiB: round(startRss / MiB), peakRssMiB: round(peak / MiB),
      loopDelayP99Ms: round(delay.percentile(99) / 1e6), loopDelayMaxMs: round(delay.max / 1e6),
    }));
  } finally {
    clearInterval(sample);
    delay.disable();
  }
}

test('临时资料库实传并校验独立文件', { timeout: 600000 }, async (t) => {
  const client = await fixture(t);
  let offset = 0;
  for (const count of [100, 2001, 10000]) {
    await measure(t, '首次发布并增量更新 ' + count, async () => {
      const ids = Array.from({ length: count }, (_, i) => offset + i);
      const files = await mapLimited(ids, 6, (id) =>
        client.upload(id, [64, 512, 1024, 3072, 8192, 16384, 65537][id % 7]));
      assert.equal(new Set(files.map((file) => file.sha256)).size, count);
      const library_id = 'batch-' + count;
      const op = { library_id, op_id: 'first-' + count, base_version: 0, name: library_id, deletes: [] };
      if (count < 2000) {
        assert.equal((await client.post('commit', { ...op, upserts: files })).version, 1);
      } else {
        const part_count = Math.ceil(count / 1000);
        await mapLimited(Array.from({ length: part_count }, (_, i) => i), 3, (part_index) =>
          client.post('stage', { ...op, part_index, part_count, upserts: files.slice(part_index * 1000, (part_index + 1) * 1000) }));
        assert.equal((await client.post('publish', { ...op, part_count })).version, 1);
      }
      const first = await client.manifest(library_id);
      assert.equal(first.version, 1);
      const expected = new Map(files.map((file) => [file.id, file]));
      assert.equal(first.files.length, count);
      await mapLimited(first.files, 8, async (file) => {
        assert.deepEqual(file, expected.get(file.id));
        expected.delete(file.id);
        await client.download(file);
      });
      assert.equal(expected.size, 0);
      offset += count;
      const changed = await client.upload(offset++, 100001);
      changed.id = files[0].id;
      changed.path = files[0].path;
      assert.equal((await client.post('commit', {
        ...op, op_id: 'delta-' + count, base_version: 1, upserts: [changed],
      })).version, 2);
      const latest = await client.manifest(library_id);
      assert.equal(latest.version, 2);
      assert.equal(latest.files.length, count);
      const actual = latest.files.find((file) => file.id === changed.id);
      assert.deepEqual(actual, changed);
      await client.download(actual);
      return { files: count, bytes: 2 * (files.reduce((sum, file) => sum + file.size, 0) + changed.size) };
    });
  }
});

for (const profile of ['serial', 'parallel']) {
  test(profile + ' 同机模拟每次请求 10ms 延迟', { timeout: 90000 }, async (t) => {
    const serial = profile === 'serial';
    const client = await fixture(t, serial);
    const warmup = await mapLimited([1, 2, 3, 4], serial ? 1 : 4, (id) => client.upload(id, 65537));
    await mapLimited(warmup, serial ? 1 : 4, client.download);
    await measure(t, profile, async () => {
      const ids = Array.from({ length: 120 }, (_, i) => 100 + i);
      const files = await mapLimited(ids, serial ? 1 : 6, async (id) => {
        await sleep(10);
        return client.upload(id, [8192, 131072, 262144][id % 3]);
      });
      await mapLimited(files, serial ? 1 : 8, async (file) => {
        await sleep(10);
        await client.download(file);
      });
      return { files: files.length, bytes: 2 * files.reduce((sum, file) => sum + file.size, 0) };
    });
  });
}
