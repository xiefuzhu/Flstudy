// 不依赖数据库的单元测试：学习日换日、进度计算、模型输出校验、超时与重试。
import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';

import { addLearningDays, computeProgress, learningDayKey, learningDaysBetween, learningDayStartOfKey } from '../src/learning_day.mjs';
import { createOpenAiModel, generateDailyCards, ModelError, reviewCode, validateCards } from '../src/learning_ai.mjs';
import { sh } from './helpers.mjs';

test('学习日：上海时间 03:59:59 与 04:00:00 两侧（与客户端 learning_day_test 同一组向量）', () => {
  assert.equal(learningDayKey(sh(2026, 12, 8, 3, 59, 59)), 20261207);
  assert.equal(learningDayKey(sh(2026, 12, 8, 4, 0, 0)), 20261208);
  assert.equal(learningDayKey(sh(2027, 1, 1, 3, 59, 59)), 20261231);
  assert.equal(learningDayKey(sh(2027, 1, 1, 4, 0, 0)), 20270101);
  // 与服务器所在时区无关：同一时刻用 UTC 毫秒表示
  assert.equal(learningDayKey(Date.UTC(2026, 11, 7, 20, 0, 0)), 20261208);
  assert.equal(learningDayStartOfKey(20261208).toISOString(), '2026-12-07T20:00:00.000Z');
  assert.equal(addLearningDays(20261231, 1), 20270101);
  assert.equal(addLearningDays(20240301, -1), 20240229);
  assert.equal(learningDaysBetween(20261208, 20261226), 18);
});

test('进度：计划 Day 18、实际 Day 16 时落后 2 天；推迟 1 天后计划 Day 与落后天数各减 1', () => {
  const accepted = new Set(Array.from({ length: 15 }, (_, i) => i + 1));
  const p = computeProgress({ totalDays: 168, startDayKey: 20261201, todayKey: 20261218, postponeDayKeys: [], acceptedDays: accepted });
  assert.equal(p.plannedDay, 18);
  assert.equal(p.actualDay, 16);
  assert.equal(p.behindDays, 2);
  const q = computeProgress({ totalDays: 168, startDayKey: 20261201, todayKey: 20261218, postponeDayKeys: [20261218], acceptedDays: accepted });
  assert.equal(q.plannedDay, 17);
  assert.equal(q.behindDays, 1);
  assert.equal(q.postponesRemaining, 2);
  assert.equal(q.postponedToday, true);

  // 非连续 3 次推迟不耗尽连续额度，连续 3 天推迟后第 4 天额度为 0，间隔 1 天后恢复为 3
  const nonConsec = computeProgress({ totalDays: 168, startDayKey: 20261201, todayKey: 20261220, postponeDayKeys: [20261205, 20261209, 20261212], acceptedDays: accepted });
  assert.equal(nonConsec.postponesUsed, 3);
  assert.equal(nonConsec.consecutivePostpones, 0);
  assert.equal(nonConsec.postponesRemaining, 3);

  const consec3 = computeProgress({ totalDays: 168, startDayKey: 20261201, todayKey: 20261220, postponeDayKeys: [20261217, 20261218, 20261219], acceptedDays: accepted });
  assert.equal(consec3.consecutivePostpones, 3);
  assert.equal(consec3.postponesRemaining, 0);

  const resetDay = computeProgress({ totalDays: 168, startDayKey: 20261201, todayKey: 20261221, postponeDayKeys: [20261217, 20261218, 20261219], acceptedDays: accepted });
  assert.equal(resetDay.consecutivePostpones, 0);
  assert.equal(resetDay.postponesRemaining, 3);
});

test('卡片校验：丢弃无效项、去重（含已有卡片）、限制数量', () => {
  const out = validateCards(
    [
      { front: 'Q1', back: 'A1' },
      { front: ' q1 ', back: '重复' },
      { front: '已有问题！', back: 'x' },
      { front: '', back: '空' },
      { front: 'Q2' },
      { front: 'Q3', back: 'A3', tags: ['t', 1] },
      { front: 'Q4', back: 'A4' },
    ],
    { existingFronts: ['已有问题'], max: 2 },
  );
  assert.deepEqual(out, [
    { front: 'Q1', back: 'A1', tags: [] },
    { front: 'Q3', back: 'A3', tags: ['t'] },
  ]);
  assert.throws(() => validateCards(null), ModelError);
});

function scripted(outputs) {
  const calls = [];
  return {
    calls,
    model: {
      name: 'scripted',
      async complete(req) {
        calls.push(req);
        const o = outputs[Math.min(calls.length - 1, outputs.length - 1)];
        if (o instanceof Error) throw o;
        return o;
      },
    },
  };
}

const tenCards = JSON.stringify({ cards: Array.from({ length: 10 }, (_, i) => ({ front: `Q${i}`, back: `A${i}` })) });

test('每日新卡：无效输出与超时按配置重试，最终得到 10 张', async () => {
  const s = scripted(['不是 JSON', new ModelError('模型请求超时', 'timeout'), tenCards]);
  const cards = await generateDailyCards(s.model, { count: 10, existing_fronts: [] }, { retries: 2 });
  assert.equal(cards.length, 10);
  assert.equal(s.calls.length, 3);
});

test('每日新卡：重试用尽仍不足 10 张时报错', async () => {
  const s = scripted([JSON.stringify({ cards: [{ front: 'Q', back: 'A' }] })]);
  await assert.rejects(generateDailyCards(s.model, { count: 10, existing_fronts: [] }, { retries: 1 }), (e) => e.code === 'invalid_output');
  assert.equal(s.calls.length, 2);
});

test('代码审查：缺少审查意见视为无效输出', async () => {
  const s = scripted([JSON.stringify({ cards: [] }), JSON.stringify({ review: '良好', cards: [{ front: 'Q', back: 'A' }] })]);
  const r = await reviewCode(s.model, { code: 'x', existing_fronts: [] }, { retries: 1 });
  assert.equal(r.review, '良好');
  assert.equal(r.cards.length, 1);
});

test('OpenAI 兼容客户端：超时、HTTP 错误、无效返回、未配置密钥', async () => {
  let mode = 'hang';
  const server = http.createServer((req, res) => {
    res.setHeader('connection', 'close');
    if (mode === 'hang') {
      // 超过客户端超时后才响应，避免退出时残留挂起连接
      setTimeout(() => res.end('{}'), 400);
      return;
    }
    if (mode === '500') {
      res.writeHead(500);
      return res.end('boom');
    }
    if (mode === 'bad') {
      res.writeHead(200, { 'content-type': 'application/json' });
      return res.end(JSON.stringify({ choices: [] }));
    }
    let body = '';
    req.on('data', (c) => (body += c));
    req.on('end', () => {
      const j = JSON.parse(body);
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ choices: [{ message: { content: `ok:${j.model}:${req.headers.authorization ? 'auth' : ''}` } }] }));
    });
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const baseUrl = `http://127.0.0.1:${server.address().port}`;
  try {
    const m = createOpenAiModel({ baseUrl, apiKey: 'k', model: 'm1', timeoutMs: 150 });
    await assert.rejects(m.complete({ system: 's', user: 'u' }), (e) => e.code === 'timeout');
    mode = '500';
    await assert.rejects(m.complete({ system: 's', user: 'u' }), (e) => e.code === 'http');
    mode = 'bad';
    await assert.rejects(m.complete({ system: 's', user: 'u' }), (e) => e.code === 'invalid_output');
    mode = 'ok';
    assert.equal(await m.complete({ system: 's', user: 'u' }), 'ok:m1:auth');
    const none = createOpenAiModel({ baseUrl, apiKey: '', model: 'm1', timeoutMs: 150 });
    await assert.rejects(none.complete({ system: 's', user: 'u' }), (e) => e.code === 'not_configured');
  } finally {
    await new Promise((r) => setTimeout(r, 500));
    await new Promise((r) => server.close(r));
  }
});
