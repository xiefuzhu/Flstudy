/// 学习日换日规则：所有端统一按上海时间（固定 UTC+8，中国不实行夏令时）04:00 切换学习日。
///
/// 不依赖设备时区和时区数据库：任何时刻先转成 UTC，再加固定 8 小时偏移，减去 4 小时换日点，
/// 得到的日历日期就是学习日。路线推进、卡组统计、复习排程、推迟和每日出卡共用本文件。
library;

/// 上海时间相对 UTC 的固定偏移。
const Duration kShanghaiOffset = Duration(hours: 8);

/// 学习日换日钟点（上海时间）。
const int kLearningDayRolloverHour = 4;

const Duration _shift = Duration(hours: 8 - kLearningDayRolloverHour);

/// 学习日键 `yyyymmdd`，例如 20261208。
int learningDayKey(DateTime instant) {
  final s = instant.toUtc().add(_shift);
  return s.year * 10000 + s.month * 100 + s.day;
}

/// 学习日键对应的起点（上海时间当天 04:00）的 UTC 时刻。
DateTime learningDayStartOfKey(int dayKey) {
  final y = dayKey ~/ 10000;
  final m = (dayKey ~/ 100) % 100;
  final d = dayKey % 100;
  return DateTime.utc(y, m, d).subtract(_shift);
}

/// [instant] 所在学习日的起点（UTC 时刻）。
DateTime learningDayStart(DateTime instant) => learningDayStartOfKey(learningDayKey(instant));

/// 学习日键加减天数。
int addLearningDays(int dayKey, int days) {
  final y = dayKey ~/ 10000;
  final m = (dayKey ~/ 100) % 100;
  final d = dayKey % 100;
  final t = DateTime.utc(y, m, d + days);
  return t.year * 10000 + t.month * 100 + t.day;
}

/// 从 [fromKey] 到 [toKey] 经过的学习日天数（toKey 在后为正）。
int learningDaysBetween(int fromKey, int toKey) {
  DateTime toDate(int k) => DateTime.utc(k ~/ 10000, (k ~/ 100) % 100, k % 100);
  return toDate(toKey).difference(toDate(fromKey)).inDays;
}

/// 从 [instant] 所在学习日起点往后 [days] 个学习日的起点毫秒时间戳（复习到期时间）。
int learningDueAtMs(DateTime instant, int days) =>
    learningDayStart(instant).add(Duration(days: days)).millisecondsSinceEpoch;

/// 把学习日键格式化为 `M月d日`。
String formatLearningDay(int dayKey) => '${(dayKey ~/ 100) % 100}月${dayKey % 100}日';

/// 把学习日键格式化为 `YYYY-MM-DD`。
String formatDayKey(int dayKey) {
  final y = dayKey ~/ 10000;
  final m = ((dayKey ~/ 100) % 100).toString().padLeft(2, '0');
  final d = (dayKey % 100).toString().padLeft(2, '0');
  return '$y-$m-$d';
}
