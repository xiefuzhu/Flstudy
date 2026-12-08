// 学习工作台同步服务入口：版本化 HTTPS JSON 接口 + SSE 实时变更通知。
import http from 'node:http';
import { randomUUID } from 'node:crypto';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

import { authenticate, AuthError, pairDevice } from './auth.mjs';
import { loadConfig } from './config.mjs';
import { createPool, getRecord, migrate, withTx, writeRecord } from './db.mjs';
import { buildLearningContext, ensureDailyBatch, ensureDeck, REVIEW_DECK_ID, startDailyScheduler } from './daily_cards.mjs';
import { assist, createMockModel, createOpenAiModel, ModelError, reviewCode } from './learning_ai.mjs';
import { learningDayKey } from './learning_day.mjs';
import { createLibraryActivity } from './library_activity.mjs';
import { createLibrarySync, LibraryError } from './library_sync.mjs';
import { createShares, ShareError } from './share.mjs';
import { applyOps, pullChanges, SyncError } from './sync.mjs';

class HttpError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

/** 运行日志：只记录请求标识、服务状态和错误摘要，不含密钥、配对码和代码正文。 */
function defaultLog(entry) {
  process.stdout.write(`${JSON.stringify({ t: new Date().toISOString(), ...entry })}\n`);
}

/** 按账号分发的 SSE 连接表。 */
class EventHub {
  constructor(heartbeatMs) {
    this.byAccount = new Map();
    this.timer = setInterval(() => this.broadcastRaw(': ping\n\n'), heartbeatMs);
    this.timer.unref?.();
  }

  add(conn) {
    if (!this.byAccount.has(conn.accountId)) this.byAccount.set(conn.accountId, new Set());
    this.byAccount.get(conn.accountId).add(conn);
  }

  remove(conn) {
    this.byAccount.get(conn.accountId)?.delete(conn);
  }

  notify(accountId, seq) {
    for (const c of this.byAccount.get(accountId) ?? []) c.res.write(`event: change\ndata: ${JSON.stringify({ seq })}\n\n`);
  }

  closeDevice(deviceId) {
    for (const set of this.byAccount.values()) {
      for (const c of set) {
        if (c.deviceId === deviceId) {
          c.res.write('event: revoked\ndata: {}\n\n');
          c.res.end();
          set.delete(c);
        }
      }
    }
  }

  broadcastRaw(text) {
    for (const set of this.byAccount.values()) for (const c of set) c.res.write(text);
  }

  count() {
    let n = 0;
    for (const s of this.byAccount.values()) n += s.size;
    return n;
  }

  close() {
    clearInterval(this.timer);
    for (const set of this.byAccount.values()) for (const c of set) c.res.end();
    this.byAccount.clear();
  }
}

async function readJson(req, maxBytes) {
  const chunks = [];
  let size = 0;
  for await (const ch of req) {
    size += ch.length;
    if (size > maxBytes) throw new HttpError(413, '请求体过大');
    chunks.push(ch);
  }
  if (size === 0) return {};
  try {
    return JSON.parse(Buffer.concat(chunks).toString('utf8'));
  } catch {
    throw new HttpError(400, '请求体不是有效 JSON');
  }
}

function send(res, status, body) {
  const text = JSON.stringify(body);
  res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' });
  res.end(text);
}

/**
 * 创建服务（不监听端口）。测试可注入 pool、model、now 和日志函数。
 */
export async function createApp({
  config = loadConfig(),
  pool = createPool(config.databaseUrl),
  model,
  now = () => new Date(),
  log = defaultLog,
  scheduler = true,
} = {}) {
  const migrations = await migrate(pool);
  const llm =
    model ?? (config.modelProvider === 'openai' ? createOpenAiModel({ baseUrl: config.modelBaseUrl, apiKey: config.modelApiKey, model: config.modelName, timeoutMs: config.modelTimeoutMs }) : createMockModel());
  const hub = new EventHub(config.sseHeartbeatMs);

  const onChange = async (accountId) => {
    try {
      const r = await pool.query('SELECT seq FROM accounts WHERE id=$1', [accountId]);
      hub.notify(accountId, r.rows[0]?.seq ?? 0);
    } catch (e) {
      log({ msg: 'notify_failed', error: e.message });
    }
  };

  const library = createLibrarySync({ pool, directory: config.libraryDir, maxBlobBytes: config.libraryMaxBlobBytes, now, onChange });
  const shares = createShares({ pool, directory: config.libraryDir, now, onChange });
  const activity = createLibraryActivity({ pool, onChange });

  // 管理脚本撤销设备后通过 NOTIFY 通知本进程关闭实时连接。
  const listener = await pool.connect();
  await listener.query('LISTEN device_revoked');
  listener.on('notification', (n) => {
    if (n.channel === 'device_revoked') hub.closeDevice(n.payload);
  });

  const daily = scheduler
    ? startDailyScheduler({ pool, model: llm, intervalMs: config.dailyCheckIntervalMs, now, retries: config.modelRetries, onChange, log })
    : null;
  let trashCollection;
  function collectTrash() {
    if (trashCollection) return;
    trashCollection = library.collectExpiredTrash()
      .catch((error) => log({ msg: 'library_trash_cleanup_failed', error: error.code ?? error.message }))
      .finally(() => { trashCollection = undefined; });
  }
  const trashTimer = scheduler ? setInterval(collectTrash, 24 * 60 * 60 * 1000) : null;
  trashTimer?.unref?.();
  if (scheduler) collectTrash();

  const routes = {
    'GET /healthz': async () => {
      await pool.query('SELECT 1');
      return { status: 'ready', migrations, model: llm.name, sse_connections: hub.count() };
    },
    'POST /v1/pair': async ({ body }) => {
      const r = await pairDevice(pool, body.code, body.device_name, now());
      return { token: r.token, device_id: r.deviceId, account: r.account };
    },
    'GET /v1/me': async ({ auth }) => {
      const a = await pool.query('SELECT id, name, seq FROM accounts WHERE id=$1', [auth.accountId]);
      return { account: { id: a.rows[0].id, name: a.rows[0].name }, device_id: auth.deviceId, head: a.rows[0].seq, day_key: learningDayKey(now()) };
    },
    'POST /v1/sync/push': async ({ auth, body }) => {
      const results = await applyOps(pool, { accountId: auth.accountId, deviceId: auth.deviceId, ops: body.ops, now, onChange });
      return { results };
    },
    'GET /v1/sync/pull': async ({ auth, url }) =>
      pullChanges(pool, { accountId: auth.accountId, since: url.searchParams.get('since'), limit: url.searchParams.get('limit') }),
    'POST /v1/library/commit': async ({ auth, body }) => library.operation(auth.accountId, 'commit', body),
    'POST /v1/library/trash': async ({ auth, body }) => library.operation(auth.accountId, 'trash', body),
    'POST /v1/library/restore': async ({ auth, body }) => library.operation(auth.accountId, 'restore', body),
    'GET /v1/library/pull': async ({ auth, url }) => library.pull(auth.accountId, url.searchParams),
    'GET /v1/library/manifest': async ({ auth, url }) => library.manifest(auth.accountId, url.searchParams.get('library_id')),
    'POST /v1/library/activity/push': async ({ auth, body }) => activity.push(auth.accountId, body.ops),
    'GET /v1/library/activity/pull': async ({ auth, url }) => activity.pull(auth.accountId, url.searchParams.get('since')),
    'POST /v1/shares/preview': async ({ auth, body }) => shares.preview(auth.accountId, body),
    'POST /v1/shares/invite': async ({ auth, body }) => shares.invite(auth.accountId, body),
    'GET /v1/shares/inbox': async ({ auth, url }) => shares.inbox(auth.accountId, url.searchParams),
    'POST /v1/shares/accept': async ({ auth, body }) => shares.accept(auth.accountId, body),
    'POST /v1/daily-cards/ensure': async ({ auth }) =>
      ensureDailyBatch({ pool, model: llm, accountId: auth.accountId, now: now(), trigger: 'client', retries: config.modelRetries, onChange, log }),
    'POST /v1/code-review': async ({ auth, body }) => codeReview(auth, body),
    'POST /v1/assistant': async ({ auth, body }) => {
      const ctx = await buildLearningContext(pool, auth.accountId, now());
      const kind = ['hint', 'explain', 'catchup'].includes(body.kind) ? body.kind : 'explain';
      const text = await assist(llm, {
        kind,
        question: String(body.question ?? '').slice(0, 4000),
        current_task: ctx.currentTask,
        progress: ctx.progress,
        postpone_day_keys: ctx.postponeDayKeys,
        context: body.context ?? null,
      });
      return { text };
    },
  };

  /** 代码审查：按提交 ID 幂等；追加卡单独计数（source=code_review），不计入每日 10 张。 */
  async function codeReview(auth, body) {
    const submissionId = String(body.submission_id ?? '');
    if (!submissionId || !body.code) throw new HttpError(400, '缺少 submission_id 或 code');
    const opId = `code-review:${submissionId}`;
    const prev = await pool.query('SELECT result FROM applied_ops WHERE account_id=$1 AND op_id=$2', [auth.accountId, opId]);
    if (prev.rowCount > 0) return prev.rows[0].result;
    const t = now();
    const dayKey = learningDayKey(t);
    const ctx = await buildLearningContext(pool, auth.accountId, t);
    const out = await reviewCode(
      llm,
      {
        task_title: body.task_title ?? ctx.currentTask?.title,
        current_task: ctx.currentTask,
        language: String(body.language ?? '').slice(0, 30),
        code: String(body.code).slice(0, 60000),
        existing_fronts: ctx.existingFronts,
      },
      { retries: config.modelRetries },
    );
    const result = await withTx(pool, async (tx) => {
      const again = await tx.query('SELECT result FROM applied_ops WHERE account_id=$1 AND op_id=$2', [auth.accountId, opId]);
      if (again.rowCount > 0) return again.rows[0].result;
      await tx.query('SELECT 1 FROM accounts WHERE id=$1 FOR UPDATE', [auth.accountId]);
      await ensureDeck(tx, auth.accountId, REVIEW_DECK_ID, 'AI 代码审查追加卡');
      const ids = [];
      for (let i = 0; i < out.cards.length; i++) {
        const id = `cr-${submissionId}-${i + 1}`;
        ids.push(id);
        await writeRecord(tx, {
          accountId: auth.accountId,
          entity: 'card',
          recordId: id,
          data: {
            deck_id: REVIEW_DECK_ID,
            front: out.cards[i].front,
            back: out.cards[i].back,
            tags_json: JSON.stringify(out.cards[i].tags),
            sort_order: i,
            source: 'code_review',
            batch_day_key: dayKey,
            created_at: t.getTime(),
          },
        });
      }
      const sub = await getRecord(tx, auth.accountId, 'code_submission', submissionId, { forUpdate: true });
      if (sub && !sub.deleted) {
        await writeRecord(tx, {
          accountId: auth.accountId,
          entity: 'code_submission',
          recordId: submissionId,
          data: { ...sub.data, review_text: out.review, card_ids_json: JSON.stringify(ids), status: 'reviewed' },
        });
      }
      const res = { review: out.review, card_ids: ids, day_key: dayKey };
      await tx.query('INSERT INTO applied_ops(account_id, op_id, result) VALUES ($1, $2, $3)', [auth.accountId, opId, JSON.stringify(res)]);
      return res;
    });
    onChange(auth.accountId);
    return result;
  }

  async function handleEvents(req, res, auth) {
    res.writeHead(200, {
      'content-type': 'text/event-stream; charset=utf-8',
      'cache-control': 'no-store',
      connection: 'keep-alive',
      'x-accel-buffering': 'no',
    });
    const a = await pool.query('SELECT seq FROM accounts WHERE id=$1', [auth.accountId]);
    res.write(`retry: 3000\nevent: hello\ndata: ${JSON.stringify({ seq: a.rows[0]?.seq ?? 0 })}\n\n`);
    const conn = { accountId: auth.accountId, deviceId: auth.deviceId, res };
    hub.add(conn);
    req.on('close', () => hub.remove(conn));
  }

  const server = http.createServer(async (req, res) => {
    const reqId = randomUUID().slice(0, 8);
    const started = Date.now();
    const url = new URL(req.url, 'http://localhost');
    const key = `${req.method} ${url.pathname}`;
    let status = 200;
    try {
      const needsAuth = url.pathname.startsWith('/v1/') && url.pathname !== '/v1/pair';
      const auth = needsAuth ? await authenticate(pool, req.headers.authorization) : null;
      if (key === 'GET /v1/events') {
        await handleEvents(req, res, auth);
        log({ msg: 'sse_open', req: reqId, account: auth.accountId, device: auth.deviceId });
        return;
      }
      if (url.pathname.startsWith('/v1/library/blob/')) {
        const result = await library.blob(req, res, url.pathname, auth.accountId);
        status = result.status;
        if (result.body) send(res, status, result.body);
        return;
      }
      const handler = routes[key];
      if (!handler) throw new HttpError(404, '接口不存在');
      const body = req.method === 'POST' ? await readJson(req, config.maxBodyBytes) : {};
      send(res, 200, await handler({ req, url, body, auth }));
    } catch (e) {
      status = e instanceof AuthError || e instanceof HttpError || e instanceof SyncError || e instanceof LibraryError || e instanceof ShareError
        ? e.status : e instanceof ModelError ? 502 : 500;
      if (key === 'GET /healthz' && status === 500) status = 503;
      if (res.headersSent || res.destroyed) {
        if (!res.destroyed) res.destroy();
      } else {
        if (req.method === 'PUT' && !req.readableEnded) res.setHeader('connection', 'close');
        send(res, status, { error: status >= 500 && !(e instanceof ModelError) ? '服务内部错误' : e.message,
          code: e instanceof LibraryError || !url.pathname.startsWith('/v1/library/') ? e.code : undefined,
          ...(e instanceof LibraryError ? e.details : undefined) });
      }
      if (status >= 500) {
        log({ msg: 'request_error', req: reqId, path: url.pathname,
          error: e.code ?? (url.pathname.startsWith('/v1/library/') ? 'library_error' : e.message) });
      }
    } finally {
      if (key !== 'GET /v1/events') log({ msg: 'request', req: reqId, method: req.method, path: url.pathname, status, ms: Date.now() - started });
    }
  });

  return {
    server,
    pool,
    hub,
    daily,
    async close() {
      daily?.stop();
      if (trashTimer) clearInterval(trashTimer);
      await trashCollection;
      hub.close();
      await new Promise((r) => server.close(() => r()));
      server.closeAllConnections?.();
      listener.release();
      await pool.end();
    },
  };
}

// 直接运行：node src/index.mjs
if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  const config = loadConfig();
  const app = await createApp({ config });
  app.server.listen(config.port, config.host, () => defaultLog({ msg: 'listening', port: config.port }));
  const shutdown = async () => {
    defaultLog({ msg: 'shutting_down' });
    await app.close();
    process.exit(0);
  };
  process.on('SIGTERM', shutdown);
  process.on('SIGINT', shutdown);
}
