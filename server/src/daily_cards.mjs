// 每日新卡：上海时间 04:00 为每个账号预生成当天 10 张；客户端当天首次联网时兜底。
// daily_batches 以 (account_id, day_key) 为主键，先认领再生成，多端并发触发时每个学习日只入库一批。
import { getRecord, listRecords, withTx, writeRecord } from './db.mjs';
import { generateDailyCards } from './learning_ai.mjs';
import { mapLimited } from './task_scheduler.mjs';
import { addLearningDays, computeProgress, isLearningDayKey, learningDayKey, readPauseIntervals } from './learning_day.mjs';

export const DAILY_NEW_CARDS = 10;
export const DAILY_DECK_ID = 'ai-daily';
export const REVIEW_DECK_ID = 'ai-code-review';
const STALE_MS = 5 * 60 * 1000;

async function readLearningTask(db, accountId, todayKey) {
  const state = await getRecord(db, accountId, 'plan_state', 'current');
  const instanceId = !state?.deleted ? (state?.data?.instance_id ?? null) : null;
  const postponeDayKeys = (await listRecords(db, accountId, 'postpone'))
    .filter((r) => (r.data?.instance_id ?? null) === instanceId).map((r) => Number(r.data?.day_key));
  const ctx = { todayKey, plan: null, progress: null, currentTask: null, postponeDayKeys, ownership: null };
  if (state && !state.deleted && state.data?.version_id) {
    const legacyId = `legacy-${state.data.version_id}`;
    const instance = instanceId === null ? null : await getRecord(db, accountId, 'plan_state', instanceId);
    if (instanceId !== null && (!instance || instance.deleted || instance.data?.version_id !== state.data.version_id)) return ctx;
    const startDayKey = Number(instance ? instance.data.start_day_key : state.data.start_day_key);
    const pauses = readPauseIntervals(instance?.data?.pauses_json);
    if (!isLearningDayKey(startDayKey) || !pauses) return ctx;
    const pv = await getRecord(db, accountId, 'plan_version', state.data.version_id);
    if (pv && !pv.deleted && pv.data?.parsed_json) {
      let plan;
      try {
        plan = JSON.parse(pv.data.parsed_json);
      } catch {
        return ctx;
      }
      if (!Array.isArray(plan?.days)) return ctx;
      const accepted = new Set(
        (await listRecords(db, accountId, 'acceptance'))
          .filter((r) => r.data?.version_id === state.data.version_id &&
            ((r.data.instance_id ?? null) === (instanceId ?? legacyId) ||
             ((instanceId == null || instanceId === legacyId) && r.data.instance_id == null)))
          .map((r) => Number(r.data.day)),
      );
      const progress = computeProgress({
        totalDays: plan.days.length,
        startDayKey,
        todayKey,
        postponeDayKeys,
        acceptedDays: accepted,
        pauses,
      });
      const day = progress.actualDay ?? Math.max(1, progress.plannedDay);
      const t = plan.days[day - 1];
      ctx.plan = { title: plan.title, totalDays: plan.days.length };
      ctx.progress = progress;
      if (t?.day === day && Array.isArray(t.todos)) {
        // 旧路线可能没有 taskId，按客户端导入器的规则补出任务标识。
        const id = t.taskId || `${state.data.version_id}-d${day}`;
        ctx.currentTask = { id, day, phase: t.phase, title: t.title, description: t.description, acceptance: t.acceptance, todos: t.todos.map((x) => x.title) };
        if (!progress.paused && progress.actualDay !== null) {
          ctx.ownership = {
            ...(instance ? { instance_id: instanceId, instance_revision: instance.version } : {}),
            route_version_id: state.data.version_id,
            route_revision: pv.version,
            plan_state_version: state.version,
            task_id: id,
          };
        }
      }
    }
  }
  return ctx;
}

/** 读取账号的路线、进度、推迟记录、已有闪卡和薄弱点，作为 AI 上下文。 */
export async function buildLearningContext(db, accountId, now) {
  const { ownership, ...ctx } = await readLearningTask(db, accountId, learningDayKey(now));
  return { ...ctx, ...(await readCardContext(db, accountId)) };
}

async function readCardContext(db, accountId) {
  // 只读上下文实际所需的题面，避免每次问答加载整个卡库。
  const recent = await db.query(
    `SELECT data->>'front' AS front FROM records WHERE account_id=$1 AND entity='card'
     AND NOT deleted AND data->>'front' <> '' ORDER BY seq DESC LIMIT 300`, [accountId],
  );
  const existingFronts = recent.rows.map((row) => row.front);
  const forgot = await db.query(
    `SELECT c.data->>'front' AS front FROM (
       SELECT data->>'card_id' AS id, seq FROM records WHERE account_id=$1 AND entity='review_log'
       AND NOT deleted AND data->>'rating' IN ('forgot','fuzzy') ORDER BY seq DESC LIMIT 50
     ) r JOIN records c ON c.account_id=$1 AND c.entity='card' AND c.record_id=r.id AND NOT c.deleted
     ORDER BY r.seq DESC`, [accountId],
  );
  const weakPoints = [...new Set(forgot.rows.map((r) => r.front).filter(Boolean))].slice(0, 10);
  return { existingFronts, weakPoints };
}

async function claim(tx, accountId, dayKey, trigger) {
  const ins = await tx.query(
    `INSERT INTO daily_batches(account_id, day_key, status, attempts, trigger) VALUES ($1, $2, 'generating', 1, $3)
     ON CONFLICT DO NOTHING RETURNING attempts`,
    [accountId, dayKey, trigger],
  );
  if (ins.rowCount > 0) return ins.rows[0].attempts;
  const re = await tx.query(
    `UPDATE daily_batches SET status='generating', attempts=attempts+1, trigger=$3, error=NULL, updated_at=now()
     WHERE account_id=$1 AND day_key=$2 AND (status='failed' OR (status='generating' AND updated_at < now() - $4 * interval '1 millisecond'))
     RETURNING attempts`,
    [accountId, dayKey, trigger, STALE_MS],
  );
  return re.rows[0]?.attempts ?? null;
}

async function batchStatus(pool, accountId, dayKey) {
  const r = await pool.query('SELECT status, card_ids, error, attempts FROM daily_batches WHERE account_id=$1 AND day_key=$2', [
    accountId,
    dayKey,
  ]);
  const row = r.rows[0];
  return row
    ? { day_key: dayKey, status: row.status, card_ids: row.card_ids, error: row.error, attempts: row.attempts }
    : { day_key: dayKey, status: 'missing', card_ids: [] };
}

async function finish(db, accountId, dayKey, attempt, status, error) {
  const r = await db.query(
    `UPDATE daily_batches SET status=$4, error=$5, updated_at=now()
     WHERE account_id=$1 AND day_key=$2 AND attempts=$3 AND status='generating'`,
    [accountId, dayKey, attempt, status, error],
  );
  return r.rowCount > 0;
}

/**
 * 确保账号当天的新卡批次存在。返回批次状态：ready / skipped（推迟当天）/ failed（可重试）/ generating。
 */
export async function ensureDailyBatch({ pool, model, accountId, now = () => new Date(), trigger = 'client', retries = 2, onChange, log }) {
  // 兼容传入请求开始时刻的旧调用者；发布时仍需计入经过的时间，避免跨 04:00 发布。
  const started = performance.now();
  const clock = typeof now === 'function' ? now : () => new Date(now.getTime() + (performance.now() - started));
  const requestedAt = typeof now === 'function' ? clock() : now;
  const dayKey = learningDayKey(requestedAt);
  const pending = await withTx(pool, async (tx) => {
    await tx.query('SELECT 1 FROM accounts WHERE id=$1 FOR UPDATE', [accountId]);
    let attempt = await claim(tx, accountId, dayKey, trigger);
    // 只重新开放未实际出卡的推迟日；已顺延的批次仍消耗当天的出卡机会。
    const skippedWithoutCards = `account_id=$1 AND day_key=$2 AND status='skipped' AND error='postponed' AND card_ids='[]'::jsonb`;
    if (attempt === null && !(await tx.query(`SELECT 1 FROM daily_batches WHERE ${skippedWithoutCards}`, [accountId, dayKey])).rowCount) return null;
    const ctx = await readLearningTask(tx, accountId, dayKey);
    if (attempt === null && ctx.ownership?.instance_id && !ctx.postponeDayKeys.includes(dayKey)) {
      await tx.query(`UPDATE daily_batches SET status='failed' WHERE ${skippedWithoutCards}`, [accountId, dayKey]);
      attempt = await claim(tx, accountId, dayKey, trigger);
    }
    if (attempt === null) return null;
    if (ctx.postponeDayKeys.includes(dayKey)) {
      await finish(tx, accountId, dayKey, attempt, 'skipped', 'postponed');
      return null;
    }
    if (!ctx.ownership || learningDayKey(clock()) !== dayKey) {
      const reason = ctx.ownership ? 'day_changed' : ctx.progress?.paused ? 'paused' : 'no_plan';
      await finish(tx, accountId, dayKey, attempt, 'failed', reason);
      return null;
    }
    return { attempt, ctx };
  });
  if (!pending) return batchStatus(pool, accountId, dayKey);
  const { attempt, ctx } = pending;
  let published = false;
  try {
    const { weakPoints, existingFronts } = await readCardContext(pool, accountId);
    const cards = await generateDailyCards(
      model,
      {
        day_key: dayKey,
        count: DAILY_NEW_CARDS,
        plan: ctx.plan,
        current_task: ctx.currentTask,
        progress: ctx.progress,
        weak_points: weakPoints,
        existing_fronts: existingFronts,
      },
      { retries },
    );
    published = await withTx(pool, async (tx) => {
      // 与 applyOps（包括推迟及撤销）保持相同的加锁顺序。
      await tx.query('SELECT 1 FROM accounts WHERE id=$1 FOR UPDATE', [accountId]);
      const st = await tx.query('SELECT status, attempts FROM daily_batches WHERE account_id=$1 AND day_key=$2 FOR UPDATE', [accountId, dayKey]);
      if (st.rows[0]?.status !== 'generating' || st.rows[0].attempts !== attempt) return false;
      const current = await readLearningTask(tx, accountId, dayKey);
      if (learningDayKey(clock()) !== dayKey) {
        await finish(tx, accountId, dayKey, attempt, 'failed', 'day_changed');
        return false;
      }
      if (current.postponeDayKeys.includes(dayKey)) {
        await finish(tx, accountId, dayKey, attempt, 'skipped', 'postponed');
        return false;
      }
      if (Object.entries(ctx.ownership).some(([key, value]) => current.ownership?.[key] !== value)) {
        await finish(tx, accountId, dayKey, attempt, 'failed', 'context_changed');
        return false;
      }
      await ensureDeck(tx, accountId, DAILY_DECK_ID, 'AI 每日新卡');
      const ids = [];
      for (let i = 0; i < cards.length; i++) {
        const id = `daily-${dayKey}-${i + 1}`;
        ids.push(id);
        await writeRecord(tx, {
          accountId,
          entity: 'card',
          recordId: id,
          data: {
            deck_id: DAILY_DECK_ID,
            front: cards[i].front,
            back: cards[i].back,
            tags_json: JSON.stringify(cards[i].tags),
            sort_order: i,
            source: 'daily',
            batch_day_key: dayKey,
            created_at: requestedAt.getTime(),
          },
        });
      }
      await writeRecord(tx, {
        accountId,
        entity: 'card_batch',
        recordId: `batch-${dayKey}`,
        data: { ...ctx.ownership, day_key: dayKey, card_ids_json: JSON.stringify(ids), status: 'ready', created_at: requestedAt.getTime() },
      });
      await tx.query(
        `UPDATE daily_batches SET status='ready', card_ids=$3, error=NULL, updated_at=now() WHERE account_id=$1 AND day_key=$2`,
        [accountId, dayKey, JSON.stringify(ids)],
      );
      return true;
    });
  } catch (e) {
    if (await finish(pool, accountId, dayKey, attempt, 'failed', String(e.code ?? 'error'))) {
      log?.({ msg: 'daily_batch_failed', account: accountId, day_key: dayKey, trigger, error: String(e.code ?? e.message) });
    }
  }
  if (published) {
    onChange?.(accountId);
    log?.({ msg: 'daily_batch_ready', account: accountId, day_key: dayKey, trigger });
  }
  return batchStatus(pool, accountId, dayKey);
}

export async function ensureDeck(tx, accountId, id, name) {
  const d = await getRecord(tx, accountId, 'deck', id);
  if (!d || d.deleted) {
    await writeRecord(tx, { accountId, entity: 'deck', recordId: id, data: { name, description: '', sort_order: -1, created_at: Date.now() } });
  }
}

async function moveBatchRecords(tx, accountId, ids, fromDay, toDay, extra = {}) {
  for (const id of ids) {
    const card = await getRecord(tx, accountId, 'card', id);
    if (card && !card.deleted) {
      await writeRecord(tx, { accountId, entity: 'card', recordId: id, data: { ...card.data, batch_day_key: toDay } });
    }
  }
  const b = await getRecord(tx, accountId, 'card_batch', `batch-${fromDay}`);
  const data = b && !b.deleted ? { ...b.data } : {};
  if (b && !b.deleted) await writeRecord(tx, { accountId, entity: 'card_batch', recordId: `batch-${fromDay}`, data: b.data, deleted: true });
  delete data.carried_from;
  await writeRecord(tx, {
    accountId,
    entity: 'card_batch',
    recordId: `batch-${toDay}`,
    data: { created_at: Date.now(), ...data, day_key: toDay, card_ids_json: JSON.stringify(ids), status: 'ready', ...extra },
  });
}

/**
 * 推迟当天时，若当天新卡已预生成，把整批顺延到下一学习日（路线整体后移一天，当天不再出新卡）。
 * 必须在事务内调用。
 */
export async function carryDailyBatch(tx, accountId, fromDay, instanceId = null) {
  const toDay = addLearningDays(fromDay, 1);
  const src = await tx.query(
    "SELECT card_ids FROM daily_batches WHERE account_id=$1 AND day_key=$2 AND status='ready' FOR UPDATE",
    [accountId, fromDay],
  );
  if (src.rowCount === 0) return false;
  const batch = await getRecord(tx, accountId, 'card_batch', `batch-${fromDay}`);
  if ((batch?.data?.instance_id ?? null) !== instanceId) return false;
  const dst = await tx.query('SELECT 1 FROM daily_batches WHERE account_id=$1 AND day_key=$2', [accountId, toDay]);
  if (dst.rowCount > 0) return false;
  const ids = src.rows[0].card_ids;
  await moveBatchRecords(tx, accountId, ids, fromDay, toDay, { carried_from: fromDay });
  await tx.query("UPDATE daily_batches SET status='skipped', error='postponed', updated_at=now() WHERE account_id=$1 AND day_key=$2", [
    accountId,
    fromDay,
  ]);
  await tx.query(
    `INSERT INTO daily_batches(account_id, day_key, status, card_ids, attempts, trigger) VALUES ($1, $2, 'ready', $3, 0, 'carried')`,
    [accountId, toDay, JSON.stringify(ids)],
  );
  return true;
}

/** 撤销推迟（当天换日前）：把顺延到下一学习日的批次移回当天。必须在事务内调用。 */
export async function uncarryDailyBatch(tx, accountId, day, instanceId = null) {
  const next = addLearningDays(day, 1);
  const r = await tx.query(
    "SELECT card_ids FROM daily_batches WHERE account_id=$1 AND day_key=$2 AND trigger='carried' AND status='ready' FOR UPDATE",
    [accountId, next],
  );
  if (r.rowCount === 0) {
    // 若推迟时没有正式批次，撤销后重新开放认领，不复用旧尝试号。
    await tx.query(
      `UPDATE daily_batches SET status='failed', error=NULL, updated_at=now()
       WHERE account_id=$1 AND day_key=$2 AND status='skipped' AND card_ids='[]'::jsonb`,
      [accountId, day],
    );
    return false;
  }
  const batch = await getRecord(tx, accountId, 'card_batch', `batch-${next}`);
  if (batch?.data?.carried_from !== day || (batch.data?.instance_id ?? null) !== instanceId) return false;
  const ids = r.rows[0].card_ids;
  await moveBatchRecords(tx, accountId, ids, next, day);
  await tx.query('DELETE FROM daily_batches WHERE account_id=$1 AND day_key=$2', [accountId, next]);
  await tx.query(
    "UPDATE daily_batches SET status='ready', error=NULL, card_ids=$3, updated_at=now() WHERE account_id=$1 AND day_key=$2",
    [accountId, day, JSON.stringify(ids)],
  );
  return true;
}

/** 在首次检查和换日后补齐缺失批次。失败按分钟指数退避，上限 30 分钟。 */
export function startDailyScheduler({
  pool, model, intervalMs, now = () => new Date(), retries, onChange, log,
  concurrency = 3, run = ensureDailyBatch,
}) {
  let stopped = false;
  let running;
  const check = async () => {
    const dayKey = learningDayKey(now());
    const r = await pool.query(
      `SELECT a.id FROM accounts a LEFT JOIN daily_batches b ON b.account_id=a.id AND b.day_key=$1
       WHERE b.account_id IS NULL
          OR (b.status='generating' AND b.updated_at < now() - $2 * interval '1 millisecond')
          OR (b.status='failed' AND b.updated_at < now() - least(30, power(2, least(5, b.attempts - 1))) * interval '1 minute')
       ORDER BY b.updated_at NULLS FIRST, a.id`,
      [dayKey, STALE_MS],
    );
    await mapLimited(r.rows, concurrency, async ({ id }) => {
      if (stopped || learningDayKey(now()) !== dayKey) return;
      try {
        await run({ pool, model, accountId: id, now, trigger: 'schedule', retries, onChange, log });
      } catch (error) {
        log?.({ msg: 'daily_account_failed', account: id, error: error.code ?? 'unknown' });
      }
    });
  };
  const tick = () => {
    if (stopped) return;
    running ??= check().catch((error) => log?.({ msg: 'daily_scheduler_error', error: error.code ?? 'unknown' }))
      .finally(() => { running = undefined; });
    return running;
  };
  const timer = setInterval(tick, intervalMs);
  timer.unref?.();
  const first = tick();
  return {
    tick, first,
    stop() {
      stopped = true;
      clearInterval(timer);
      return running;
    },
  };
}
