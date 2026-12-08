// 学习助手模型调用：OpenAI 兼容接口或内置模拟模型；输出做结构校验、去重，超时与无效输出按配置重试。

export class ModelError extends Error {
  constructor(message, code = 'model_error') {
    super(message);
    this.code = code;
  }
}

/** OpenAI 兼容 Chat Completions 客户端。返回 complete({system, user, json}) => Promise<string>。 */
export function createOpenAiModel({ baseUrl, apiKey, model, timeoutMs }) {
  return {
    name: `openai:${model}`,
    async complete({ system, user, json = false }) {
      if (!apiKey) throw new ModelError('服务端未配置模型密钥', 'not_configured');
      let res;
      try {
        res = await fetch(`${baseUrl}/chat/completions`, {
          method: 'POST',
          headers: { 'content-type': 'application/json', authorization: `Bearer ${apiKey}` },
          body: JSON.stringify({
            model,
            temperature: 0.4,
            messages: [
              { role: 'system', content: system },
              { role: 'user', content: user },
            ],
            ...(json ? { response_format: { type: 'json_object' } } : {}),
          }),
          signal: AbortSignal.timeout(timeoutMs),
        });
      } catch (e) {
        if (e.name === 'TimeoutError' || e.name === 'AbortError') throw new ModelError('模型请求超时', 'timeout');
        throw new ModelError(`模型请求失败: ${e.message}`, 'network');
      }
      if (!res.ok) throw new ModelError(`模型接口返回 ${res.status}`, 'http');
      const body = await res.json();
      const text = body?.choices?.[0]?.message?.content;
      if (typeof text !== 'string') throw new ModelError('模型返回格式无效', 'invalid_output');
      return text;
    },
  };
}

/** 内置模拟模型：按请求标记返回确定性内容，用于开发、测试和未配置模型时的演示。 */
export function createMockModel() {
  return {
    name: 'mock',
    async complete({ user }) {
      const req = JSON.parse(user.slice(user.indexOf('{')));
      if (req.task === 'daily_cards') {
        const topic = req.current_task?.title ?? '今日任务';
        return JSON.stringify({
          cards: Array.from({ length: req.count }, (_, i) => ({
            front: `【${req.day_key}】${topic}：要点 ${i + 1}`,
            back: `围绕「${topic}」的第 ${i + 1} 个知识点（模拟模型生成）。`,
            tags: ['每日新卡'],
          })),
        });
      }
      if (req.task === 'code_review') {
        const lines = String(req.code ?? '').split('\n').length;
        return JSON.stringify({
          review: `已审查 ${lines} 行 ${req.language ?? ''} 代码（模拟模型）：结构清晰，建议补充边界条件和单元测试。`,
          cards: [
            { front: `${req.task_title ?? '本次练习'}：如何处理边界条件？`, back: '列出空输入、极值和异常路径，并为每种情况写测试。', tags: ['代码审查'] },
            { front: `${req.task_title ?? '本次练习'}：这段代码可以如何测试？`, back: '为核心方法编写单元测试，覆盖正常与异常输入。', tags: ['代码审查'] },
          ],
        });
      }
      const p = req.progress ?? {};
      if (req.kind === 'catchup') {
        return `当前计划 Day ${p.plannedDay ?? '-'}，实际 Day ${p.actualDay ?? '-'}，落后 ${p.behindDays ?? 0} 天，剩余推迟 ${p.postponesRemaining ?? '-'} 次。建议先完成当前任务的核心编码和验收，资料阅读压缩到 10 分钟内（模拟模型）。`;
      }
      return `关于「${req.question ?? req.current_task?.title ?? ''}」：先回顾核心概念，再动手写最小示例（模拟模型）。`;
    },
  };
}

const norm = (s) => String(s ?? '').toLowerCase().replace(/[\s\p{P}]/gu, '');

function parseJson(text) {
  const t = String(text).trim().replace(/^```(?:json)?/i, '').replace(/```$/, '').trim();
  try {
    return JSON.parse(t);
  } catch {
    throw new ModelError('模型输出不是有效 JSON', 'invalid_output');
  }
}

/** 校验并去重卡片数组。 */
export function validateCards(raw, { existingFronts = [], max = 10 } = {}) {
  if (!Array.isArray(raw)) throw new ModelError('模型输出缺少 cards 数组', 'invalid_output');
  const seen = new Set(existingFronts.map(norm));
  const out = [];
  for (const c of raw) {
    if (!c || typeof c.front !== 'string' || typeof c.back !== 'string') continue;
    const front = c.front.trim().slice(0, 500);
    const back = c.back.trim().slice(0, 2000);
    if (!front || !back) continue;
    const k = norm(front);
    if (seen.has(k)) continue;
    seen.add(k);
    const tags = Array.isArray(c.tags) ? c.tags.filter((t) => typeof t === 'string').slice(0, 5) : [];
    out.push({ front, back, tags });
    if (out.length >= max) break;
  }
  return out;
}

async function withRetries(retries, fn) {
  let last;
  for (let i = 0; i <= retries; i++) {
    try {
      return await fn(i);
    } catch (e) {
      last = e;
      if (e.code === 'not_configured') break;
    }
  }
  throw last;
}

const SYSTEM = '你是 Android 客户端架构成长计划的学习助手。只围绕原大纲当前任务给出内容，不提前讲后续课程。用简体中文回答。';

/** 依据当前任务、实际进度、薄弱点和已有闪卡生成当天新卡，必须得到 count 张有效且不重复的卡片。 */
export async function generateDailyCards(model, ctx, { retries = 2 } = {}) {
  return withRetries(retries, async () => {
    const text = await model.complete({
      system: `${SYSTEM} 输出 JSON：{"cards":[{"front":"问题","back":"答案","tags":["标签"]}]}`,
      user: `生成闪卡，要求紧扣当前任务、照顾薄弱点、避免与已有卡片重复。\n${JSON.stringify({ task: 'daily_cards', ...ctx })}`,
      json: true,
    });
    const cards = validateCards(parseJson(text)?.cards, { existingFronts: ctx.existing_fronts, max: ctx.count });
    if (cards.length < ctx.count) throw new ModelError(`有效新卡只有 ${cards.length} 张`, 'invalid_output');
    return cards;
  });
}

/** 审查主动提交的代码，并按发现的问题追加针对性复习卡（不计入每日 10 张）。 */
export async function reviewCode(model, ctx, { retries = 2 } = {}) {
  return withRetries(retries, async () => {
    const text = await model.complete({
      system: `${SYSTEM} 你负责代码审查。输出 JSON：{"review":"审查意见","cards":[{"front":"","back":"","tags":[]}]}，cards 1 至 5 张。`,
      user: `审查以下独立编码作业。\n${JSON.stringify({ task: 'code_review', ...ctx })}`,
      json: true,
    });
    const j = parseJson(text);
    if (typeof j?.review !== 'string' || !j.review.trim()) throw new ModelError('缺少审查意见', 'invalid_output');
    const cards = validateCards(j.cards, { existingFronts: ctx.existing_fronts, max: 5 });
    return { review: j.review.trim(), cards };
  });
}

/** 概念解释、最小提示和追赶建议。追赶建议的上下文包含计划进度、实际进度、推迟记录和剩余额度。 */
export async function assist(model, ctx, { retries = 1 } = {}) {
  return withRetries(retries, async () => {
    const guide = {
      hint: '只给最小提示，不直接给出完整答案。',
      explain: '解释概念，配一个最小示例。',
      catchup: '依据计划进度、实际进度和推迟记录给出追赶建议。课程验收、推迟由用户自己操作，不要替用户决定。',
    }[ctx.kind] ?? '';
    const text = await model.complete({ system: `${SYSTEM} ${guide}`, user: `学习助手请求\n${JSON.stringify(ctx)}` });
    const t = String(text).trim();
    if (!t) throw new ModelError('模型返回空内容', 'invalid_output');
    return t;
  });
}
