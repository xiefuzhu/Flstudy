// 真实 PostgreSQL 17 集成测试：覆盖配对、双账号隔离、SSE 实时通知、游标/幂等、连续离线修改、
// 并发答题、推迟额度与去重、04:00 预生成与并发兜底、代码审查追加卡、追赶建议、设备撤销、日志脱敏与重启持久化。
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';

import { createAccount, issuePairingCode, revokeDevice } from '../src/auth.mjs';
import { createMockModel, ModelError } from '../src/learning_ai.mjs';
import { api, makeClock, openEvents, sh, startPostgres, startServer } from './helpers.mjs';

const SERVER_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

function samplePlanJson(totalDays = 20) {
  return JSON.stringify({
    title: 'Android 客户端架构成长计划（测试）',
    days: Array.from({ length: totalDays }, (_, i) => ({
      day: i + 1,
      phase: '阶段一',
      title: `Day ${i + 1} 核心任务`,
      description: `完成 Day ${i + 1} 的设计与编码`,
      acceptance: `Day ${i + 1} 单元测试通过`,
      todos: [
        { id: `d${i + 1}-t1`, title: '阅读资料', minutes: 15, category: 'doc' },
        { id: `d${i + 1}-t2`, title: '独立编码', minutes: 30, category: 'code' },
        { id: `d${i + 1}-t3`, title: '闪卡学习与抽背', minutes: 15, category: 'flashcard' },
      ],
    })),
  });
}

async function seedPlan(base, token, { startDayKey = 20261201, acceptedDays = [] } = {}) {
  const ops = [
    {
      op_id: `op-pv-${Math.random().toString(36).slice(2)}`,
      entity: 'plan_version',
      record_id: 'v1',
      kind: 'upsert',
      base_version: 0,
      payload: { title: '测试路线', markdown: '# test', parsed_json: samplePlanJson(20), created_at: Date.now() },
    },
    {
      op_id: `op-ps-${Math.random().toString(36).slice(2)}`,
      entity: 'plan_state',
      record_id: 'current',
      kind: 'upsert',
      base_version: 0,
      payload: { version_id: 'v1', start_day_key: startDayKey, updated_at: Date.now() },
    },
    ...acceptedDays.map((d) => ({
      op_id: `op-acc-${d}-${Math.random().toString(36).slice(2)}`,
      entity: 'acceptance',
      record_id: `v1:day-${d}`,
      kind: 'upsert',
      base_version: 0,
      payload: { version_id: 'v1', day: d, summary: `Day ${d} 已验收`, accepted_at: Date.now() },
    })),
  ];
  const r = await api(base, 'POST', '/v1/sync/push', { token, body: { ops } });
  assert.equal(r.status, 200);
  assert.ok(r.body.results.every((x) => x.status === 'ok'));
}

test('完整后端集成：双账号隔离、实时同步、冲突、并发答题、推迟、每日出卡、代码审查、撤销与持久化', async (t) => {
  const pgInst = await startPostgres();
  // 初始用系统当前时间，以便 scripts/device.mjs 签发的 10 分钟配对码未过期；配对完成后再切固定日期
  const clock = makeClock(new Date());
  let srv = await startServer({ url: pgInst.url, model: createMockModel(), now: clock, scheduler: false, autoDailyCards: true });

  t.after(async () => {
    await srv?.close().catch(() => {});
    await pgInst.stop().catch(() => {});
    pgInst.cleanup();
  });

  let meDev1;
  let meDev2;
  let friendDev;
  let usedPairCode;

  await t.test('健康检查、CLI 管理脚本与一次性配对码', async () => {
    const h = await api(srv.base, 'GET', '/healthz');
    assert.equal(h.status, 200);
    assert.equal(h.body.status, 'ready');
    assert.deepEqual(h.body.migrations, ['001_learning.sql', '002_library_sync.sql', '004_shares.sql', '005_library_activity.sql', '006_library_blob_gc.sql', '007_library_staging.sql']);

    // 通过管理脚本创建双账号并签发配对码
    const env = { ...process.env, DATABASE_URL: pgInst.url };
    const r1 = spawnSync(process.execPath, ['scripts/device.mjs', 'create-account', 'me', '本人'], { cwd: SERVER_ROOT, env, encoding: 'utf8' });
    assert.equal(r1.status, 0, r1.stderr);
    const r2 = spawnSync(process.execPath, ['scripts/device.mjs', 'create-account', 'friend', '朋友'], { cwd: SERVER_ROOT, env, encoding: 'utf8' });
    assert.equal(r2.status, 0, r2.stderr);

    const pc = spawnSync(process.execPath, ['scripts/device.mjs', 'pair-code', 'me', '10'], { cwd: SERVER_ROOT, env, encoding: 'utf8' });
    assert.equal(pc.status, 0, pc.stderr);
    const m = /配对码：([A-Z0-9]{8})/.exec(pc.stdout);
    assert.ok(m, `未输出配对码: ${pc.stdout}`);
    usedPairCode = m[1];

    // 首次配对成功
    const p1 = await api(srv.base, 'POST', '/v1/pair', { body: { code: usedPairCode, device_name: 'Android 手机' } });
    assert.equal(p1.status, 200);
    assert.equal(p1.body.account.id, 'me');
    meDev1 = p1.body;

    // 同一配对码二次使用被拒绝
    const reuse = await api(srv.base, 'POST', '/v1/pair', { body: { code: usedPairCode, device_name: '盗用设备' } });
    assert.equal(reuse.status, 401);

    // 过期配对码被拒绝
    const expired = await issuePairingCode(srv.app.pool, 'me', -1, clock());
    const expRes = await api(srv.base, 'POST', '/v1/pair', { body: { code: expired.code, device_name: '过期设备' } });
    assert.equal(expRes.status, 401);

    // 再绑定同账号第 2 台设备 & 另一账号设备
    const c2 = await issuePairingCode(srv.app.pool, 'me', 10, clock());
    meDev2 = (await api(srv.base, 'POST', '/v1/pair', { body: { code: c2.code, device_name: 'Windows 电脑' } })).body;
    const cf = await issuePairingCode(srv.app.pool, 'friend', 10, clock());
    friendDev = (await api(srv.base, 'POST', '/v1/pair', { body: { code: cf.code, device_name: '朋友手机' } })).body;

    // 切换到固定业务时间，验证后续学习日、推迟与定时出卡逻辑
    clock.set(sh(2026, 12, 18, 9, 0, 0));

    // 未携带令牌或错误令牌被拒绝
    assert.equal((await api(srv.base, 'GET', '/v1/me')).status, 401);
    assert.equal((await api(srv.base, 'GET', '/v1/me', { token: 'invalid-token' })).status, 401);
    const me = await api(srv.base, 'GET', '/v1/me', { token: meDev1.token });
    assert.equal(me.status, 200);
    assert.equal(me.body.day_key, 20261218);

    // 管理脚本 list 正常工作
    const listOut = spawnSync(process.execPath, ['scripts/device.mjs', 'list'], { cwd: SERVER_ROOT, env, encoding: 'utf8' });
    assert.equal(listOut.status, 0, listOut.stderr);
    assert.match(listOut.stdout, /me/);
    assert.match(listOut.stdout, /friend/);
  });

  await t.test('双账号隔离、SSE 实时通知、幂等与连续离线修改', async () => {
    const sseMe2 = openEvents(srv.base, meDev2.token);
    const sseFriend = openEvents(srv.base, friendDev.token);
    try {
      assert.ok(await sseMe2.wait((e) => e.event === 'hello'));
      assert.ok(await sseFriend.wait((e) => e.event === 'hello'));

      // 设备 1 连续两次离线修改同一 Todo（chain: true）
      const push1 = await api(srv.base, 'POST', '/v1/sync/push', {
        token: meDev1.token,
        body: {
          ops: [
            { op_id: 'op-t1', entity: 'todo_state', record_id: 'v1:d1-t1', kind: 'upsert', base_version: 0, payload: { done: 1, updated_at: 100 } },
            { op_id: 'op-t2', entity: 'todo_state', record_id: 'v1:d1-t1', kind: 'upsert', base_version: 0, chain: true, payload: { done: 0, updated_at: 200 } },
          ],
        },
      });
      assert.equal(push1.status, 200);
      assert.deepEqual(
        push1.body.results.map((r) => [r.status, r.version]),
        [['ok', 1], ['ok', 2]],
      );

      // 幂等重试：同一 op_id 返回相同版本，不推进游标
      const dup = await api(srv.base, 'POST', '/v1/sync/push', {
        token: meDev1.token,
        body: {
          ops: [
            { op_id: 'op-t1', entity: 'todo_state', record_id: 'v1:d1-t1', kind: 'upsert', base_version: 0, payload: { done: 1, updated_at: 100 } },
          ],
        },
      });
      assert.equal(dup.body.results[0].status, 'ok');
      assert.equal(dup.body.results[0].duplicate, true);
      assert.equal(dup.body.results[0].version, 1);

      // 同账号设备 2 收到 SSE 通知并拉取到最新版本
      const ev = await sseMe2.wait((e) => e.event === 'change');
      assert.ok(ev, '同账号在线设备应收到 change 通知');
      const pulled = await api(srv.base, 'GET', '/v1/sync/pull?since=0', { token: meDev2.token });
      assert.equal(pulled.body.changes.length, 1);
      assert.equal(pulled.body.changes[0].version, 2);
      assert.equal(pulled.body.changes[0].data.done, 0);

      // 另一账号既没收到通知，也拉不到 me 的记录，且使用相同 record_id 互不影响
      await new Promise((r) => setTimeout(r, 150));
      assert.equal(sseFriend.events.filter((e) => e.event === 'change').length, 0);
      const friendPull0 = await api(srv.base, 'GET', '/v1/sync/pull?since=0', { token: friendDev.token });
      assert.equal(friendPull0.body.changes.length, 0);

      const friendPush = await api(srv.base, 'POST', '/v1/sync/push', {
        token: friendDev.token,
        body: {
          ops: [
            { op_id: 'op-t1', entity: 'todo_state', record_id: 'v1:d1-t1', kind: 'upsert', base_version: 0, payload: { done: 1, updated_at: 999 } },
          ],
        },
      });
      assert.equal(friendPush.body.results[0].status, 'ok');
      assert.equal(friendPush.body.results[0].version, 1);

      // 同账号设备 2 基于旧版本修改触发冲突，后续 chain 被阻塞
      const conflict = await api(srv.base, 'POST', '/v1/sync/push', {
        token: meDev2.token,
        body: {
          ops: [
            { op_id: 'op-c1', entity: 'todo_state', record_id: 'v1:d1-t1', kind: 'upsert', base_version: 1, payload: { done: 1, updated_at: 300 } },
            { op_id: 'op-c2', entity: 'todo_state', record_id: 'v1:d1-t1', kind: 'upsert', base_version: 1, chain: true, payload: { done: 0, updated_at: 400 } },
          ],
        },
      });
      assert.equal(conflict.body.results[0].status, 'conflict');
      assert.equal(conflict.body.results[0].records[0].version, 2);
      assert.equal(conflict.body.results[1].blocked, true);
    } finally {
      await sseMe2.close();
      await sseFriend.close();
    }
  });

  await t.test('并发离线答题：均保留历史，排程只推进一次', async () => {
    // 两台设备均基于 state base_version=0 提交对 card-1 的答题
    const rA = await api(srv.base, 'POST', '/v1/sync/push', {
      token: meDev1.token,
      body: {
        ops: [
          {
            op_id: 'rev-a',
            entity: 'review_log',
            record_id: 'log-a',
            kind: 'review',
            base_version: 0,
            payload: {
              card_id: 'card-1',
              rating: 'good',
              reviewed_at: clock().getTime(),
              state: { card_id: 'card-1', status: 'review', due_at_ms: clock().getTime() + 86400000, reps: 1 },
            },
          },
        ],
      },
    });
    assert.equal(rA.body.results[0].status, 'ok');
    assert.equal(rA.body.results[0].state_version, 1);

    const rB = await api(srv.base, 'POST', '/v1/sync/push', {
      token: meDev2.token,
      body: {
        ops: [
          {
            op_id: 'rev-b',
            entity: 'review_log',
            record_id: 'log-b',
            kind: 'review',
            base_version: 0,
            payload: {
              card_id: 'card-1',
              rating: 'forgot',
              reviewed_at: clock().getTime() + 1000,
              state: { card_id: 'card-1', status: 'relearning', due_at_ms: clock().getTime() + 60000, reps: 0 },
            },
          },
        ],
      },
    });
    assert.equal(rB.body.results[0].status, 'superseded');
    const stateRec = rB.body.results[0].records.find((x) => x.entity === 'review_state');
    const logRec = rB.body.results[0].records.find((x) => x.entity === 'review_log');
    assert.equal(stateRec.version, 1);
    assert.equal(stateRec.data.status, 'review'); // 先到的排程保留
    assert.equal(logRec.data.schedule_applied, 0); // 后到的历史注明未推进排程
  });

  await t.test('每日新卡 04:00 预生成、并发兜底、推迟顺延/撤销与额度校验', async () => {
    // 两个账号都导入测试大纲（开始日 20261201，今天 20261218，me 已验收前 15 天 -> 计划 Day 18、实际 Day 16、落后 2 天）
    const accepted15 = Array.from({ length: 15 }, (_, i) => i + 1);
    await seedPlan(srv.base, meDev1.token, { startDayKey: 20261201, acceptedDays: accepted15 });
    await seedPlan(srv.base, friendDev.token, { startDayKey: 20261218, acceptedDays: [] });

    // 两端并发触发当天新卡兜底，只入库一批 10 张
    const [b1, b2] = await Promise.all([
      api(srv.base, 'POST', '/v1/daily-cards/ensure', { token: meDev1.token }),
      api(srv.base, 'POST', '/v1/daily-cards/ensure', { token: meDev2.token }),
    ]);
    assert.equal(b1.status, 200);
    assert.equal(b2.status, 200);
    // 等待另一方完成后查状态应为 ready 且恰好 10 张
    const bReady = await api(srv.base, 'POST', '/v1/daily-cards/ensure', { token: meDev1.token });
    assert.equal(bReady.body.status, 'ready');
    assert.equal(bReady.body.card_ids.length, 10);

    // 另一账号仍未生成，互不干扰
    const fb = await api(srv.base, 'POST', '/v1/daily-cards/ensure', { token: friendDev.token });
    assert.equal(fb.body.status, 'ready');
    assert.equal(fb.body.card_ids.length, 10);

    // 追赶建议：落后 2 天，AI 获得计划/实际/推迟上下文且不自动验收
    const catchup = await api(srv.base, 'POST', '/v1/assistant', {
      token: meDev1.token,
      body: { kind: 'catchup', question: '今天怎么追进度？' },
    });
    assert.equal(catchup.status, 200);
    assert.match(catchup.body.text, /计划 Day 18/);
    assert.match(catchup.body.text, /实际 Day 16/);
    assert.match(catchup.body.text, /落后 2 天/);

    // 推迟过去的学习日被拒绝
    const pastPp = await api(srv.base, 'POST', '/v1/sync/push', {
      token: meDev1.token,
      body: { ops: [{ op_id: 'pp-past', entity: 'postpone', record_id: 'pp-20261217', kind: 'upsert', base_version: 0, payload: { day_key: 20261217 } }] },
    });
    assert.equal(pastPp.body.results[0].status, 'rejected');

    // 同账号两台设备推迟当天（20261218）：第 1 次生效并把已生成的批次顺延至 20261219，第 2 次去重
    const pp1 = await api(srv.base, 'POST', '/v1/sync/push', {
      token: meDev1.token,
      body: { ops: [{ op_id: 'pp-today-1', entity: 'postpone', record_id: 'pp-20261218', kind: 'upsert', base_version: 0, payload: { day_key: 20261218 } }] },
    });
    assert.equal(pp1.body.results[0].status, 'ok');
    const pp2 = await api(srv.base, 'POST', '/v1/sync/push', {
      token: meDev2.token,
      body: { ops: [{ op_id: 'pp-today-2', entity: 'postpone', record_id: 'pp-20261218', kind: 'upsert', base_version: 0, payload: { day_key: 20261218 } }] },
    });
    assert.equal(pp2.body.results[0].status, 'ok');
    assert.equal(pp2.body.results[0].deduplicated, true);

    // 推迟当天 ensureDailyBatch 返回 skipped
    const skipBatch = await api(srv.base, 'POST', '/v1/daily-cards/ensure', { token: meDev1.token });
    assert.equal(skipBatch.body.status, 'skipped');

    // 当天 03:59:59 换日前（即 2026-12-19 03:59:59 上海时间仍属学习日 20261218）撤销推迟：成功且批次移回当天
    clock.set(sh(2026, 12, 19, 3, 59, 59));
    const undoOk = await api(srv.base, 'POST', '/v1/sync/push', {
      token: meDev1.token,
      body: { ops: [{ op_id: 'pp-undo-1', entity: 'postpone', record_id: 'pp-20261218', kind: 'delete', base_version: 1 }] },
    });
    assert.equal(undoOk.body.results[0].status, 'ok');
    const restored = await api(srv.base, 'POST', '/v1/daily-cards/ensure', { token: meDev1.token });
    assert.equal(restored.body.status, 'ready');

    // 连续在 3 个不同学习日推迟，到第 4 个学习日推迟时被拒绝；且跨 04:00 后不能撤销前一天推迟
    for (const [idx, day] of [
      [1, 19],
      [2, 20],
      [3, 21],
    ]) {
      clock.set(sh(2026, 12, day, 10, 0, 0));
      const dk = 20261200 + day;
      const r = await api(srv.base, 'POST', '/v1/sync/push', {
        token: meDev1.token,
        body: { ops: [{ op_id: `pp-d-${idx}`, entity: 'postpone', record_id: `pp-${dk}`, kind: 'upsert', base_version: 0, payload: { day_key: dk } }] },
      });
      assert.equal(r.body.results[0].status, 'ok');
    }
    // 过 04:00 后（学习日 20261222）撤销 20261221 被拒绝
    clock.set(sh(2026, 12, 22, 4, 0, 0));
    const undoLate = await api(srv.base, 'POST', '/v1/sync/push', {
      token: meDev1.token,
      body: { ops: [{ op_id: 'pp-undo-late', entity: 'postpone', record_id: 'pp-20261221', kind: 'delete', base_version: 1 }] },
    });
    assert.equal(undoLate.body.results[0].status, 'rejected');

    // 第 4 次推迟被拒绝
    const pp4 = await api(srv.base, 'POST', '/v1/sync/push', {
      token: meDev1.token,
      body: { ops: [{ op_id: 'pp-d-4', entity: 'postpone', record_id: 'pp-20261222', kind: 'upsert', base_version: 0, payload: { day_key: 20261222 } }] },
    });
    assert.equal(pp4.body.results[0].status, 'rejected');
    assert.match(pp4.body.results[0].message, /额度/);
  });

  await t.test('04:00 定时任务预生成双账号新卡、代码审查追加卡与日志脱敏', async () => {
    // 换一个带定时任务的服务实例，时钟定位到 2026-12-23 04:00:05
    await srv.close();
    clock.set(sh(2026, 12, 23, 4, 0, 5));
    srv = await startServer({ url: pgInst.url, model: createMockModel(), now: clock, scheduler: true, autoDailyCards: true, dailyCheckIntervalMs: 60000 });
    await srv.app.daily.first;

    const batches = await srv.app.pool.query('SELECT account_id, status, jsonb_array_length(card_ids) AS n FROM daily_batches WHERE day_key=20261223 ORDER BY account_id');
    assert.deepEqual(batches.rows, [
      { account_id: 'friend', status: 'ready', n: 10 },
      { account_id: 'me', status: 'ready', n: 10 },
    ]);

    // 代码审查：提交秘密代码片段，追加针对性卡片（source=code_review），不计入每日 10 张；幂等
    const secretSnippet = 'fun secretAlgorithm_DO_NOT_LOG() { return 42 }';
    const subPush = await api(srv.base, 'POST', '/v1/sync/push', {
      token: meDev1.token,
      body: {
        ops: [
          {
            op_id: 'sub-1',
            entity: 'code_submission',
            record_id: 'sub-20261223-1',
            kind: 'upsert',
            base_version: 0,
            payload: { day: 16, language: 'kotlin', code: secretSnippet, status: 'submitted', created_at: clock().getTime() },
          },
        ],
      },
    });
    assert.equal(subPush.body.results[0].status, 'ok');

    const cr1 = await api(srv.base, 'POST', '/v1/code-review', {
      token: meDev1.token,
      body: { submission_id: 'sub-20261223-1', language: 'kotlin', code: secretSnippet },
    });
    assert.equal(cr1.status, 200);
    assert.ok(cr1.body.review.length > 0);
    assert.equal(cr1.body.card_ids.length, 2);

    // 同一 submission_id 重复提交幂等返回相同结果
    const cr2 = await api(srv.base, 'POST', '/v1/code-review', {
      token: meDev1.token,
      body: { submission_id: 'sub-20261223-1', language: 'kotlin', code: secretSnippet },
    });
    assert.deepEqual(cr2.body, cr1.body);

    // 核对追加卡 source='code_review'，独立于当天 10 张每日新卡
    const dailyCards = await srv.app.pool.query(
      "SELECT data->>'source' AS src, COUNT(*)::int AS n FROM records WHERE account_id='me' AND entity='card' AND (data->>'batch_day_key')::int=20261223 GROUP BY src ORDER BY src",
    );
    assert.deepEqual(dailyCards.rows, [
      { src: 'code_review', n: 2 },
      { src: 'daily', n: 10 },
    ]);

    // 日志脱敏：不得出现配对码、设备令牌或代码正文
    const logBlob = JSON.stringify(srv.logs);
    assert.equal(logBlob.includes(usedPairCode), false);
    assert.equal(logBlob.includes(meDev1.token), false);
    assert.equal(logBlob.includes(secretSnippet), false);
  });

  await t.test('撤销设备立即断开 SSE 并拒绝后续请求，其余设备继续同步', async () => {
    const sse2 = openEvents(srv.base, meDev2.token);
    assert.ok(await sse2.wait((e) => e.event === 'hello'));
    assert.equal(await revokeDevice(srv.app.pool, meDev2.device_id), true);

    const revEv = await sse2.wait((e) => e.event === 'revoked');
    assert.ok(revEv, '被撤销设备的 SSE 应收到 revoked 并断开');
    await sse2.done;
    assert.equal(sse2.closed, true);

    assert.equal((await api(srv.base, 'GET', '/v1/me', { token: meDev2.token })).status, 401);
    assert.equal((await api(srv.base, 'GET', '/v1/me', { token: meDev1.token })).status, 200);
  });

  await t.test('预生成失败后首次联网可重试恢复', async () => {
    await srv.close();
    let failOnce = true;
    const flakyModel = {
      name: 'flaky',
      async complete(req) {
        if (failOnce) throw new ModelError('模拟超时', 'timeout');
        return createMockModel().complete(req);
      },
    };
    clock.set(sh(2026, 12, 24, 4, 0, 5));
    srv = await startServer({ url: pgInst.url, model: flakyModel, now: clock, scheduler: true, autoDailyCards: true, dailyCheckIntervalMs: 60000 });
    await srv.app.daily.first;

    // 预生成失败
    const failed = await srv.app.pool.query("SELECT status FROM daily_batches WHERE account_id='me' AND day_key=20261224");
    assert.equal(failed.rows[0].status, 'failed');

    // 模型恢复后客户端首次联网触发兜底，成功出卡
    failOnce = false;
    const retried = await api(srv.base, 'POST', '/v1/daily-cards/ensure', { token: meDev1.token });
    assert.equal(retried.status, 200);
    assert.equal(retried.body.status, 'ready');
    assert.equal(retried.body.card_ids.length, 10);
  });

  await t.test('默认关闭云端自动生成闪卡：不启动定时任务且 ensure 返回 skipped/disabled', async () => {
    await srv.close();
    clock.set(sh(2026, 12, 25, 4, 0, 5));
    srv = await startServer({ url: pgInst.url, model: createMockModel(), now: clock, scheduler: true, dailyCheckIntervalMs: 60000 });
    assert.equal(srv.app.daily, null);

    const res = await api(srv.base, 'POST', '/v1/daily-cards/ensure', { token: meDev1.token });
    assert.equal(res.status, 200);
    assert.equal(res.body.status, 'skipped');
    assert.equal(res.body.error, 'disabled');
    assert.deepEqual(res.body.card_ids, []);

    const batches = await srv.app.pool.query('SELECT * FROM daily_batches WHERE day_key=20261225');
    assert.equal(batches.rows.length, 0);
  });

  await t.test('PostgreSQL 重启后数据保留 & 逻辑备份恢复', async () => {
    const before = await api(srv.base, 'GET', '/v1/sync/pull?since=0&limit=1000', { token: meDev1.token });
    const countBefore = before.body.changes.length;
    assert.ok(countBefore >= 30);

    // 导出一份纯数据快照（表级 JSON）模拟备份，同时关闭服务与数据库并重启同一数据目录验证持久化
    const client = new pg.Client(pgInst.url);
    await client.connect();
    const tables = ['accounts', 'devices', 'records', 'applied_ops', 'daily_batches'];
    const dump = {};
    for (const tb of tables) dump[tb] = (await client.query(`SELECT * FROM ${tb}`)).rows;
    await client.end();

    const dir = pgInst.databaseDir;
    await srv.close();
    srv = null;
    await pgInst.stop();

    const pg2 = await startPostgres({ dir });
    try {
      srv = await startServer({ url: pg2.url, model: createMockModel(), now: clock, scheduler: false });
      const after = await api(srv.base, 'GET', '/v1/sync/pull?since=0&limit=1000', { token: meDev1.token });
      assert.equal(after.status, 200);
      assert.equal(after.body.changes.length, countBefore);

      // 另起一个干净 PostgreSQL 实例，执行迁移并恢复备份数据，核对记录一致
      const pgRestore = await startPostgres();
      try {
        const srvR = await startServer({ url: pgRestore.url, model: createMockModel(), now: clock, scheduler: false });
        try {
          const rc = new pg.Client(pgRestore.url);
          await rc.connect();
          for (const a of dump.accounts) {
            await rc.query('INSERT INTO accounts(id, name, seq, created_at) VALUES ($1,$2,$3,$4)', [a.id, a.name, a.seq, a.created_at]);
          }
          for (const d of dump.devices) {
            await rc.query('INSERT INTO devices(id, account_id, name, token_hash, created_at, last_seen_at, revoked_at) VALUES ($1,$2,$3,$4,$5,$6,$7)', [
              d.id,
              d.account_id,
              d.name,
              d.token_hash,
              d.created_at,
              d.last_seen_at,
              d.revoked_at,
            ]);
          }
          for (const r of dump.records) {
            await rc.query(
              'INSERT INTO records(account_id, entity, record_id, data, version, deleted, seq, updated_at, updated_by) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)',
              [r.account_id, r.entity, r.record_id, r.data == null ? null : JSON.stringify(r.data), r.version, r.deleted, r.seq, r.updated_at, r.updated_by],
            );
          }
          await rc.end();
          const restoredPull = await api(srvR.base, 'GET', '/v1/sync/pull?since=0&limit=1000', { token: meDev1.token });
          assert.equal(restoredPull.status, 200);
          assert.equal(restoredPull.body.changes.length, countBefore);
        } finally {
          await srvR.close();
        }
      } finally {
        await pgRestore.stop();
        pgRestore.cleanup();
      }
    } finally {
      if (srv) {
        await srv.close();
        srv = null;
      }
      await pg2.stop();
    }
  });
});
