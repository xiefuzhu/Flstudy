// 每日新卡：上海时间 04:00 为每个账号预生成当天 10 张；客户端当天首次联网时兜底。
// daily_batches 以 (account_id, day_key) 为主键，先认领再生成，多端并发触发时每个学习日只入库一批。
import { getRecord, listRecords, withTx, writeRecord } from './db.mjs';
import { generateDailyCards } from './learning_ai.mjs';
import { addLearningDays, computeProgress, learningDayKey } from './learning_day.mjs';

export const DAILY_NEW_CARDS = 10;
export const DAILY_DECK_ID = 'ai-daily';
export const REVIEW_DECK_ID = 'ai-code-review';
const STALE_MS = 5 * 60 * 1000;

/** 读取账号的路线、进度、推迟记录、已有闪卡和薄弱点，作为 AI 上下文。 */
export async function buildLearningContext(db, accountId, now) {
  const todayKey = learningDayKey(now);
  const state = await getRecord(db, accountId, 'plan_state', 'current');
  const postponeDayKeys = (await listRecords(db, accountId, 'postpone')).map((r) => Number(r.data?.day_key));
  const ctx = { todayKey, plan: null, progress: null, currentTask: null, postponeDayKeys };
  if (state && !state.deleted && state.data?.version_id) {
    const pv = await getRecord(db, accountId, 'plan_version', state.data.version_id);
    if (pv && !pv.deleted && pv.data?.parsed_json) {
      const plan = JSON.parse(pv.data.parsed_json);
      const accepted = new Set(
        (await listRecords(db, accountId, 'acceptance'))
          .filter((r) => r.data?.version_id === state.data.version_id)
          .map((r) => Number(r.data.day)),
      );
      const progress = computeProgress({
        totalDays: plan.days.length,
        startDayKey: Number(state.data.start_day_key),
        todayKey,
        postponeDayKeys,
        acceptedDays: accepted,
      });
      const day = progress.actualDay ?? Math.max(1, progress.plannedDay);
      const t = plan.days[day - 1];
      ctx.plan = { title: plan.title, totalDays: plan.days.length };
      ctx.progress = progress;
      ctx.currentTask = t
        ? { day: t.day, phase: t.phase, title: t.title, description: t.description, acceptance: t.acceptance, todos: t.todos.map((x) => x.title) }
        : null;
    }
  }
  const cards = await listRecords(db, accountId, 'card');
  const fronts = new Map(cards.map((c) => [c.record_id, c.data?.front]));
  ctx.existingFronts = cards.map((c) => c.data?.front).filter(Boolean).slice(-300);
  const forgot = await db.query(
    `SELECT data->>'card_id' AS card_id FROM records
     WHERE account_id=$1 AND entity='review_log' AND data->>'rating'='forgot' ORDER BY seq DESC LIMIT 50`,
    [accountId],
  );
  ctx.weakPoints = [...new Set(forgot.rows.map((r) => fronts.get(r.card_id)).filter(Boolean))].slice(0, 10);
  return ctx;
}

async function claim(pool, accountId, dayKey, trigger) {
  const ins = await pool.query(
    `INSERT INTO daily_batches(account_id, day_key, status, attempts, trigger) VALUES ($1, $2, 'generating', 1, $3)
     ON CONFLICT DO NOTHING RETURNING status`,
    [accountId, dayKey, trigger],
  );
  if (ins.rowCount > 0) return { claimed: true };
  const re = await pool.query(
    `UPDATE daily_batches SET status='generating', attempts=attempts+1, trigger=$3, error=NULL, updated_at=now()
     WHERE account_id=$1 AND day_key=$2 AND (status='failed' OR (status='generating' AND updated_at < now() - $4 * interval '1 millisecond'))
     RETURNING status`,
    [accountId, dayKey, trigger, STALE_MS],
  );
  if (re.rowCount > 0) return { claimed: true };
  return { claimed: false };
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

async function finish(pool, accountId, dayKey, status, error = null) {
  await pool.query('UPDATE daily_batches SET status=$3, error=$4, updated_at=now() WHERE account_id=$1 AND day_key=$2', [
    accountId,
    dayKey,
    status,
    error,
  ]);
}

/**
 * 确保账号当天的新卡批次存在。返回批次状态：ready / skipped（推迟当天）/ failed（可重试）/ generating。
 */
export async function ensureDailyBatch({ pool, model, accountId, now = new Date(), trigger = 'client', retries = 2, onChange, log }) {
  const dayKey = learningDayKey(now);
  const c = await claim(pool, accountId, dayKey, trigger);
  if (!c.claimed) return batchStatus(pool, accountId, dayKey);
  try {
    const ctx = await buildLearningContext(pool, accountId, now);
    if (ctx.postponeDayKeys.includes(dayKey)) {
      await finish(pool, accountId, dayKey, 'skipped', 'postponed');
      return batchStatus(pool, accountId, dayKey);
    }
    if (!ctx.currentTask) {
      await finish(pool, accountId, dayKey, 'failed', 'no_plan');
      return batchStatus(pool, accountId, dayKey);
    }
    const cards = await generateDailyCards(
      model,
      {
        day_key: dayKey,
        count: DAILY_NEW_CARDS,
        plan: ctx.plan,
        current_task: ctx.currentTask,
        progress: ctx.progress,
        weak_points: ctx.weakPoints,
        existing_fronts: ctx.existingFronts,
      },
      { retries },
    );
    await withTx(pool, async (tx) => {
      const st = await tx.query('SELECT status FROM daily_batches WHERE account_id=$1 AND day_key=$2 FOR UPDATE', [accountId, dayKey]);
      if (st.rows[0]?.status !== 'generating') throw new Error('批次状态已变化');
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
            created_at: now.getTime(),
          },
        });
      }
      await writeRecord(tx, {
        accountId,
        entity: 'card_batch',
        recordId: `batch-${dayKey}`,
        data: { day_key: dayKey, card_ids_json: JSON.stringify(ids), status: 'ready', created_at: now.getTime() },
      });
      await tx.query(
        `UPDATE daily_batches SET status='ready', card_ids=$3, error=NULL, updated_at=now() WHERE account_id=$1 AND day_key=$2`,
        [accountId, dayKey, JSON.stringify(ids)],
      );
    });
    onChange?.(accountId);
    log?.({ msg: 'daily_batch_ready', account: accountId, day_key: dayKey, trigger });
  } catch (e) {
    await finish(pool, accountId, dayKey, 'failed', String(e.code ?? 'error'));
    log?.({ msg: 'daily_batch_failed', account: accountId, day_key: dayKey, trigger, error: String(e.code ?? e.message) });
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
  if (b && !b.deleted) await writeRecord(tx, { accountId, entity: 'card_batch', recordId: `batch-${fromDay}`, data: b.data, deleted: true });
  await writeRecord(tx, {
    accountId,
    entity: 'card_batch',
    recordId: `batch-${toDay}`,
    data: { day_key: toDay, card_ids_json: JSON.stringify(ids), status: 'ready', created_at: Date.now(), ...extra },
  });
}

/**
 * 推迟当天时，若当天新卡已预生成，把整批顺延到下一学习日（路线整体后移一天，当天不再出新卡）。
 * 必须在事务内调用。
 */
export async function carryDailyBatch(tx, accountId, fromDay) {
  const toDay = addLearningDays(fromDay, 1);
  const src = await tx.query(
    "SELECT card_ids FROM daily_batches WHERE account_id=$1 AND day_key=$2 AND status='ready' FOR UPDATE",
    [accountId, fromDay],
  );
  if (src.rowCount === 0) return false;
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
export async function uncarryDailyBatch(tx, accountId, day) {
  const next = addLearningDays(day, 1);
  const r = await tx.query(
    "SELECT card_ids FROM daily_batches WHERE account_id=$1 AND day_key=$2 AND trigger='carried' AND status='ready' FOR UPDATE",
    [accountId, next],
  );
  if (r.rowCount === 0) return false;
  const ids = r.rows[0].card_ids;
  await moveBatchRecords(tx, accountId, ids, next, day);
  await tx.query('DELETE FROM daily_batches WHERE account_id=$1 AND day_key=$2', [accountId, next]);
  await tx.query(
    "UPDATE daily_batches SET status='ready', error=NULL, card_ids=$3, updated_at=now() WHERE account_id=$1 AND day_key=$2",
    [accountId, day, JSON.stringify(ids)],
  );
  return true;
}

/** 定时检查：04:00 换日后的第一次检查为每个账号预生成当天新卡。返回停止函数。 */
export function startDailyScheduler({ pool, model, intervalMs, now = () => new Date(), retries, onChange, log }) {
  let running = false;
  const tick = async () => {
    if (running) return;
    running = true;
    try {
      const t = now();
      const dayKey = learningDayKey(t);
      const r = await pool.query(
        `SELECT a.id FROM accounts a LEFT JOIN daily_batches b ON b.account_id=a.id AND b.day_key=$1 WHERE b.account_id IS NULL`,
        [dayKey],
      );
      for (const row of r.rows) {
        await ensureDailyBatch({ pool, model, accountId: row.id, now: t, trigger: 'schedule', retries, onChange, log });
      }
    } catch (e) {
      log?.({ msg: 'daily_scheduler_error', error: e.message });
    } finally {
      running = false;
    }
  };
  const timer = setInterval(tick, intervalMs);
  timer.unref?.();
  const first = tick();
  return { stop: () => clearInterval(timer), tick, first };
}
