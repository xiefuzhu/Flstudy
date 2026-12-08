// 推迟操作的服务端校验：以服务端时间为准，按账号校验累计额度和学习日唯一性。
import { getRecord, writeRecord } from './db.mjs';
import { carryDailyBatch, uncarryDailyBatch } from './daily_cards.mjs';
import { learningDayKey, MAX_POSTPONE_DAYS } from './learning_day.mjs';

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
 * - 累计超出额度时拒绝，客户端以服务端结果为准。
 * - 撤销只在该学习日换日前有效。
 */
export async function applyPostpone(client, { accountId, deviceId, op, now }) {
  const id = op.record_id;
  const m = /^pp-(\d{8})$/.exec(id);
  if (!m) return { status: 'rejected', message: '推迟记录 ID 无效' };
  const dayKey = Number(m[1]);
  const today = learningDayKey(now);
  const cur = await getRecord(client, accountId, 'postpone', id, { forUpdate: true });

  if (op.kind === 'delete') {
    if (dayKey !== today) {
      return { status: 'rejected', message: '只能在当天 04:00 换日前撤销推迟', records: [serverCopy('postpone', id, cur)] };
    }
    if (!cur || cur.deleted) return { status: 'ok', version: cur?.version ?? 0 };
    const w = await writeRecord(client, { accountId, entity: 'postpone', recordId: id, data: cur.data, deleted: true, deviceId });
    await uncarryDailyBatch(client, accountId, dayKey);
    return { status: 'ok', version: w.version, wrote: true };
  }

  if (Number(op.payload?.day_key) !== dayKey) return { status: 'rejected', message: '推迟日期与记录不一致' };
  if (dayKey !== today) {
    return { status: 'rejected', message: '只能推迟当前学习日', records: [serverCopy('postpone', id, cur)] };
  }
  if (cur && !cur.deleted) return { status: 'ok', version: cur.version, deduplicated: true };
  const used = await client.query(
    "SELECT COUNT(*)::int AS n FROM records WHERE account_id=$1 AND entity='postpone' AND NOT deleted AND record_id <> $2",
    [accountId, id],
  );
  if (used.rows[0].n >= MAX_POSTPONE_DAYS) {
    return { status: 'rejected', message: '推迟额度已用完（168 天内最多 3 天）', records: [serverCopy('postpone', id, cur)] };
  }
  const w = await writeRecord(client, {
    accountId,
    entity: 'postpone',
    recordId: id,
    data: { day_key: dayKey, created_at: op.payload?.created_at ?? now.getTime() },
    deviceId,
  });
  // 推迟当天不出新卡：已预生成的批次顺延到下一学习日
  await carryDailyBatch(client, accountId, dayKey);
  return { status: 'ok', version: w.version, wrote: true };
}
