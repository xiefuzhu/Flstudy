// 学习日换日规则（与客户端 lib/core/learning_day.dart 一致）：
// 固定 UTC+8（上海，不实行夏令时），每天 04:00 切换学习日，不依赖服务器系统时区。

const SHIFT_MS = (8 - 4) * 3600 * 1000;
const DAY_MS = 24 * 3600 * 1000;

/** 学习日键 yyyymmdd。 */
export function learningDayKey(date) {
  const ms = date instanceof Date ? date.getTime() : Number(date);
  const s = new Date(ms + SHIFT_MS);
  return s.getUTCFullYear() * 10000 + (s.getUTCMonth() + 1) * 100 + s.getUTCDate();
}

/** 学习日键对应的起点（上海时间 04:00）。 */
export function learningDayStartOfKey(key) {
  const y = Math.floor(key / 10000);
  const m = Math.floor(key / 100) % 100;
  const d = key % 100;
  return new Date(Date.UTC(y, m - 1, d) - SHIFT_MS);
}

export function addLearningDays(key, days) {
  const t = new Date(learningDayStartOfKey(key).getTime() + SHIFT_MS + days * DAY_MS);
  return t.getUTCFullYear() * 10000 + (t.getUTCMonth() + 1) * 100 + t.getUTCDate();
}

export function learningDaysBetween(fromKey, toKey) {
  return Math.round((learningDayStartOfKey(toKey) - learningDayStartOfKey(fromKey)) / DAY_MS);
}

/**
 * 路线进度（与客户端 postpone_rules.dart 的 computeProgress 一致）。
 * @param {{totalDays:number,startDayKey:number,todayKey:number,postponeDayKeys:number[],acceptedDays:Set<number>}} p
 */
export function computeProgress({ totalDays, startDayKey, todayKey, postponeDayKeys, acceptedDays }) {
  const elapsed = learningDaysBetween(startDayKey, todayKey) + 1;
  const postpones = [...new Set(postponeDayKeys)].filter((k) => k >= startDayKey && k <= todayKey).sort((a, b) => a - b);
  const planned = Math.max(0, Math.min(totalDays, elapsed - postpones.length));
  let actual = null;
  for (let d = 1; d <= planned; d++) {
    if (!acceptedDays.has(d)) {
      actual = d;
      break;
    }
  }
  return {
    elapsedDays: elapsed,
    plannedDay: planned,
    actualDay: elapsed <= 0 ? null : actual,
    behindDays: actual == null ? 0 : planned - actual,
    postponesUsed: postpones.length,
    postponesRemaining: Math.max(0, MAX_POSTPONE_DAYS - postpones.length),
    postponedToday: postpones.includes(todayKey),
  };
}

export const MAX_POSTPONE_DAYS = 3;
