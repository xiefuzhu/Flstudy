import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';

import { ensureDailyBatch } from '../src/daily_cards.mjs';
import { createPool, getRecord } from '../src/db.mjs';
import { createMockModel, ModelError } from '../src/learning_ai.mjs';
import { applyOps } from '../src/sync.mjs';
import { startPostgres } from './helpers.mjs';

const DAY = 20261218;
const NEXT = 20261219;
const TODAY = new Date('2026-12-18T04:00:00+08:00');
const mock = createMockModel();

function deferred() {
  let resolve;
  const promise = new Promise((r) => { resolve = r; });
  return { promise, resolve };
}

function gatedModel() {
  const entered = deferred();
  const resume = deferred();
  return {
    entered: entered.promise,
    resume: resume.resolve,
    async complete(req) {
      entered.resolve(JSON.parse(req.user.slice(req.user.indexOf('{'))));
      const error = await resume.promise;
      if (error) throw error;
      return mock.complete(req);
    },
  };
}

function route(id, title = id) {
  return {
    parsed_json: JSON.stringify({
      title,
      days: [1, 2].map((day) => ({
        day, taskId: `${id}-task-${day}`, phase: '测试', title: `${title} Day ${day}`,
        description: '测试任务', acceptance: '测试通过', todos: [{ title: '运行测试' }],
      })),
    }),
  };
}

const ownership = (data) => ({
  route_version_id: data.route_version_id, route_revision: data.route_revision,
  plan_state_version: data.plan_state_version, task_id: data.task_id,
});

test('每日批次在临时 PostgreSQL 中按认领号和当前学习资格发布', { timeout: 30000 }, async (t) => {
  const pg = await startPostgres();
  const pool = createPool(pg.url);
  t.after(async () => {
    await pool.end();
    await pg.stop();
    pg.cleanup();
  });
  await pool.query(await readFile(new URL('../migrations/001_learning.sql', import.meta.url), 'utf8'));

  async function fixture(accountId, startDay = DAY) {
    await pool.query('INSERT INTO accounts(id, name) VALUES ($1, $1)', [accountId]);
    let opNumber = 0;
    let now = TODAY;
    let notified = 0;
    const apply = async (entity, record_id, payload, base_version = 0, kind = 'upsert') => {
      const [result] = await applyOps(pool, {
        accountId, now: () => now,
        ops: [{ op_id: `op-${++opNumber}`, entity, record_id, kind, base_version, payload }],
      });
      assert.equal(result.status, 'ok');
    };
    await apply('plan_version', 'a', route('a'));
    await apply('plan_version', 'b', route('b'));
    await apply('plan_state', 'current', { version_id: 'a', start_day_key: startDay });
    return {
      apply,
      setNow: (value) => { now = value; },
      notifications: () => notified,
      ensure: (model = mock) => ensureDailyBatch({
        pool, accountId, model, now: () => now, retries: 0, onChange: () => { notified++; },
      }),
      batch: (day = DAY) => getRecord(pool, accountId, 'card_batch', `batch-${day}`),
      cards: async () => (await pool.query("SELECT data FROM records WHERE account_id=$1 AND entity='card' AND NOT deleted", [accountId])).rows,
      expire: () => pool.query("UPDATE daily_batches SET updated_at=now()-interval '6 minutes' WHERE account_id=$1 AND day_key=$2", [accountId, DAY]),
      postpone: () => apply('postpone', `pp-${DAY}`, { day_key: DAY }),
      undo: () => apply('postpone', `pp-${DAY}`, null, 1, 'delete'),
    };
  }

  await t.test('生成中切路线：丢弃旧结果，新路线重试，ready 后不再出第二批', async () => {
    const f = await fixture('switch');
    const blocked = gatedModel();
    const old = f.ensure(blocked);
    assert.equal((await blocked.entered).current_task.id, 'a-task-1');
    await f.apply('plan_state', 'current', { version_id: 'b', start_day_key: DAY }, 1);
    blocked.resume();
    assert.equal((await old).error, 'context_changed');
    assert.equal(await f.batch(), null);
    assert.equal((await f.cards()).length, 0);
    assert.equal(f.notifications(), 0);

    const ready = await f.ensure();
    assert.equal(ready.status, 'ready');
    assert.equal(ready.attempts, 2);
    assert.equal(ready.card_ids.length, 10);
    assert.deepEqual(ownership((await f.batch()).data), {
      route_version_id: 'b', route_revision: 1, plan_state_version: 2, task_id: 'b-task-1',
    });
    await f.apply('plan_state', 'current', { version_id: 'a', start_day_key: DAY }, 2);
    assert.deepEqual(await f.ensure(), ready);
    assert.equal((await f.cards()).length, 10);
    assert.equal(f.notifications(), 1);
  });

  await t.test('切走再切回同一任务，仍拒绝旧 plan_state 版本的结果', async () => {
    const f = await fixture('switch-back');
    const blocked = gatedModel();
    const old = f.ensure(blocked);
    await blocked.entered;
    await f.apply('plan_state', 'current', { version_id: 'b', start_day_key: DAY }, 1);
    await f.apply('plan_state', 'current', { version_id: 'a', start_day_key: DAY }, 2);
    blocked.resume();
    assert.equal((await old).error, 'context_changed');
    assert.equal(await f.batch(), null);
    assert.equal((await f.ensure()).status, 'ready');
    assert.equal((await f.batch()).data.plan_state_version, 3);
  });

  await t.test('当前路线内容修订和任务变化分别使在途批次失效', async () => {
    const f = await fixture('revision', 20261217);
    const revised = gatedModel();
    const first = f.ensure(revised);
    await revised.entered;
    await f.apply('plan_version', 'a', route('a', '修订'), 1);
    revised.resume();
    assert.equal((await first).error, 'context_changed');

    const accepted = gatedModel();
    const second = f.ensure(accepted);
    assert.equal((await accepted.entered).current_task.id, 'a-task-1');
    await f.apply('acceptance', 'a:day-1', { version_id: 'a', day: 1 });
    accepted.resume();
    assert.equal((await second).error, 'context_changed');
    assert.equal(await f.batch(), null);
    assert.equal((await f.ensure()).status, 'ready');
    assert.deepEqual(ownership((await f.batch()).data), {
      route_version_id: 'a', route_revision: 2, plan_state_version: 1, task_id: 'a-task-2',
    });
  });

  await t.test('预览、未开始和已无可学习任务都不调用模型', async () => {
    const f = await fixture('ineligible', NEXT);
    let calls = 0;
    const model = { complete: (req) => { calls++; return mock.complete(req); } };
    assert.equal((await f.ensure(model)).error, 'no_plan');
    await f.apply('plan_state', 'current', null, 1, 'delete');
    assert.equal((await f.ensure(model)).error, 'no_plan');
    await f.apply('plan_state', 'current', { version_id: 'a', start_day_key: 20261217 }, 2);
    for (const day of [1, 2]) await f.apply('acceptance', `a:day-${day}`, { version_id: 'a', day });
    assert.equal((await f.ensure(model)).error, 'no_plan');
    assert.equal(calls, 0);
    assert.equal(await f.batch(), null);
  });

  await t.test('推迟中止发布，撤销可重试；正式批次顺延和撤销都不换归属', async () => {
    const f = await fixture('postpone');
    const blocked = gatedModel();
    const old = f.ensure(blocked);
    await blocked.entered;
    await f.postpone();
    blocked.resume();
    assert.equal((await old).status, 'skipped');
    assert.equal(await f.batch(), null);
    assert.equal((await f.ensure()).attempts, 1);
    await f.undo();
    assert.equal((await f.ensure()).attempts, 2);
    const source = (await f.batch()).data;

    await f.apply('plan_state', 'current', { version_id: 'b', start_day_key: DAY }, 1);
    await f.postpone();
    const carried = (await f.batch(NEXT)).data;
    assert.equal(carried.carried_from, DAY);
    assert.equal(carried.day_key, NEXT);
    assert.equal(carried.card_ids_json, source.card_ids_json);
    assert.deepEqual(ownership(carried), ownership(source));
    await f.apply('postpone', `pp-${DAY}`, null, 3, 'delete');
    const restored = (await f.batch()).data;
    assert.equal(restored.carried_from, undefined);
    assert.deepEqual(restored, source);
    assert.equal((await f.ensure()).status, 'ready');
  });

  for (const lateError of [false, true]) {
    await t.test(`过期尝试迟到${lateError ? '失败' : '成功'}不覆盖新认领`, async () => {
      const f = await fixture(`stale-${lateError}`);
      const first = gatedModel();
      const old = f.ensure(first);
      await first.entered;
      await f.expire();
      const second = gatedModel();
      const fresh = f.ensure(second);
      await second.entered;
      first.resume(lateError ? new ModelError('模拟超时', 'timeout') : null);
      const inFlight = await old;
      assert.equal(inFlight.status, 'generating');
      assert.equal(inFlight.attempts, 2);
      assert.equal(await f.batch(), null);
      assert.equal(f.notifications(), 0);
      second.resume();
      assert.equal((await fresh).status, 'ready');
      assert.equal(f.notifications(), 1);
    });
  }

  await t.test('生成过程中跨 04:00 不发布到上一学习日', async () => {
    const f = await fixture('rollover');
    const blocked = gatedModel();
    const old = f.ensure(blocked);
    await blocked.entered;
    f.setNow(new Date('2026-12-19T04:00:00+08:00'));
    blocked.resume();
    assert.equal((await old).error, 'day_changed');
    assert.equal(await f.batch(), null);
    assert.equal((await f.ensure()).day_key, NEXT);
    assert.ok(await f.batch(NEXT));
  });
});
