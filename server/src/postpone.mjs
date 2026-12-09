// 推迟操作以服务端时间为准，按实例校验额度与学习日唯一性；V1 记录保留原账号级作用域。
import { getRecord, writeRecord } from './db.mjs';
import { carryDailyBatch, uncarryDailyBatch } from './daily_cards.mjs';
import { addLearningDays, learningDayKey, MAX_POSTPONE_DAYS } from './learning_day.mjs';

const serverCopy = (entity, id, cur) => ({
  entity,
  id,
  version: cur?.version ?? 0,
  deleted: cur ? cur.deleted : true,
  data: cur?.data ?? null,
});

/**
 * 处理 postpone 记录的写入或撤销。返回同步结果对象。
 * - 只能推迟当前学习日；已过去的学习日不能补点，也不能预先推迟。
 * - 同一学习日多台设备推迟只记一次（同一记录 ID 去重）。
 * - 连续推迟达到上限（连续 3 天）时拒绝，中间按日历中断一天即重置连续额度。
 * - 撤销只在该学习日换日前有效。
 */
export async function applyPostpone(client, { accountId, deviceId, op, now }) {
  const id = op.record_id;
  const m = /^pp-(\d{8})(?::((?:instance|legacy)-[\w-]+))?$/.exec(id);
  if (!m) return { status: 'rejected', message: '推迟记录 ID 无效' };
  const dayKey = Number(m[1]);
  const instanceId = m[2] ?? null;
  const today = learningDayKey(now);
  const cur = await getRecord(client, accountId, 'postpone', id, { forUpdate: true });

  if (op.kind === 'delete') {
    if (dayKey !== today) {
      return { status: 'rejected', message: '只能在当天 04:00 换日前撤销推迟', records: [serverCopy('postpone', id, cur)] };
    }
    if (!cur || cur.deleted) return { status: 'ok', version: cur?.version ?? 0 };
    const w = await writeRecord(client, { accountId, entity: 'postpone', recordId: id, data: cur.data, deleted: true, deviceId });
    await uncarryDailyBatch(client, accountId, dayKey, instanceId);
    return { status: 'ok', version: w.version, wrote: true };
  }

  if (Number(op.payload?.day_key) !== dayKey || (op.payload?.instance_id ?? null) !== instanceId) {
    return { status: 'rejected', message: '推迟日期或实例与记录不一致', records: [serverCopy('postpone', id, cur)] };
  }
  if (dayKey !== today) {
    return { status: 'rejected', message: '只能推迟当前学习日', records: [serverCopy('postpone', id, cur)] };
  }
  if (cur && !cur.deleted) return { status: 'ok', version: cur.version, deduplicated: true };
  const instance = instanceId && await getRecord(client, accountId, 'plan_state', instanceId);
  const start = instance?.data?.start_day_key ?? null;
  if (instanceId && (!instance || instance.deleted || !start || start > dayKey)) {
    return { status: 'rejected', message: '推迟所属路线不存在或尚未开始', records: [serverCopy('postpone', id, cur)] };
  }
  const prevKeys = [];
  for (let i = 1; i <= MAX_POSTPONE_DAYS; i++) {
    const k = addLearningDays(dayKey, -i);
    if (start == null || k >= start) prevKeys.push(k);
  }
  let streakBefore = 0;
  if (prevKeys.length === MAX_POSTPONE_DAYS) {
    const used = await client.query(
      `SELECT substring(record_id FROM 4 FOR 8)::int AS dk FROM records WHERE account_id=$1 AND entity='postpone' AND NOT deleted
         AND record_id <> $2 AND (data->>'instance_id') IS NOT DISTINCT FROM $3::text
         AND substring(record_id FROM 4 FOR 8)::int = ANY($4::int[])`,
      [accountId, id, instanceId, prevKeys],
    );
    const hit = new Set(used.rows.map((r) => r.dk));
    for (const k of prevKeys) {
      if (hit.has(k)) streakBefore++;
      else break;
    }
  }
  if (streakBefore >= MAX_POSTPONE_DAYS) {
    return { status: 'rejected', message: '连续推迟额度已用完（最多连续 3 天）', records: [serverCopy('postpone', id, cur)] };
  }
  const w = await writeRecord(client, {
    accountId,
    entity: 'postpone',
    recordId: id,
    data: { day_key: dayKey, created_at: op.payload?.created_at ?? now.getTime(), ...(instanceId && { instance_id: instanceId }) },
    deviceId,
  });
  // 推迟当天不出新卡：已预生成的批次顺延到下一学习日
  await carryDailyBatch(client, accountId, dayKey, instanceId);
  return { status: 'ok', version: w.version, wrote: true };
}
