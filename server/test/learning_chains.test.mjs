import test from 'node:test';
import assert from 'node:assert/strict';

import { createPool, migrate, getRecord } from '../src/db.mjs';
import { applyOps } from '../src/sync.mjs';
import { startPostgres } from './helpers.mjs';

test('学习数据多设备写入与离线重放', async (t) => {
  const pg = await startPostgres();
  const pool = createPool(pg.url);
  t.after(async () => {
    await pool.end();
    await pg.stop();
    pg.cleanup();
  });

  await migrate(pool);
  const accountId = 'demo';
  await pool.query('INSERT INTO accounts(id, name) VALUES ($1,$1)', [accountId]);
  const push = (ops) => applyOps(pool, { accountId, ops });
  const read = (entity, id) => getRecord(pool, accountId, entity, id);

  await t.test('同批及跨批的过期答题只保留历史，丢响应重试不改变排程', async () => {
    const answer = (id, base = 0, predecessor = null) => ({
      op_id: id, record_id: id, entity: 'review_log', kind: 'review', base_version: base,
      payload: { card_id: 'card', state: { mark: id } }, predecessor_id: predecessor,
    });
    await push([answer('winner')]);
    const stale = [answer('a'), { ...answer('b'), chain: true }, answer('c', 1, 'b')];
    const result = await push(stale);
    assert.deepEqual(result.map((r) => r.status), ['superseded', 'superseded', 'superseded']);
    assert.ok((await push(stale)).every((r) => r.duplicate && r.status === 'superseded'));
    const [last] = await push([answer('d', 1, 'c')]);
    assert.equal(last.status, 'superseded');
    for (const id of ['a', 'b', 'c', 'd']) {
      assert.equal((await read('review_log', id)).data.schedule_applied, 0);
    }
    assert.equal((await read('review_state', 'card')).data.mark, 'winner');
    assert.equal((await read('review_log', 'winner')).data.schedule_applied, 1);
    const [next] = await push([answer('new', 0, 'winner')]);
    assert.equal(next.state_version, 2);
  });

  await t.test('连续路线修订按组提交，指针冲突时整组回滚，重试幂等', async () => {
    const instance = 'instance-demo';
    const state = (version_id) => ({ version_id, start_day_key: 20261218, pauses_json: '[]' });
    const current = (version) => ({ ...state(version), instance_id: instance });
    const op = (id, payload, base = 0, entity = 'plan_state') => ({
      entity, op_id: id + payload.version_id, kind: 'upsert', record_id: id, payload, base_version: base,
    });
    await push([op(instance, state('A')), op('current', current('A'))]);
    const revision = (prev, version, base, pointerBase = base) => [
      op(version, { version_id: version }, 0, 'plan_version'),
      op('revision-' + instance + '-' + version, { ...current(version), revision_from: prev }),
      op(instance, state(version), base),
      op('current', current(version), pointerBase),
    ].map((o) => ({ ...o, group_id: 'revision-' + version }));

    const conflicts = await push(revision('A', 'B', 1, 0));
    assert.ok(conflicts.every((r) => r.status === 'conflict'));
    assert.equal(conflicts[0].records[0].deleted, true);
    assert.equal(conflicts.at(-1).records[0].data.version_id, 'A');
    assert.equal(await read('plan_version', 'B'), null);
    assert.equal(await read('plan_state', 'revision-' + instance + '-B'), null);
    assert.equal((await read('plan_state', instance)).data.version_id, 'A');
    for (const batch of [revision('A', 'B', 1), revision('B', 'C', 2)]) {
      assert.ok((await push(batch)).every((r) => r.status === 'ok'));
      assert.ok((await push(batch)).every((r) => r.duplicate));
    }
    for (const id of [instance, 'current']) {
      const row = await read('plan_state', id);
      assert.equal(row.data.version_id, 'C');
      assert.equal(row.version, 3);
    }
  });
});
