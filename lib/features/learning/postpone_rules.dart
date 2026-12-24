import '../../core/learning_day.dart';

/// 当前路线连续最多推迟天数（只要中间按日历中断一天未推迟，连续额度即重置）。
const int kMaxPostponeDays = 3;

/// 每日训练预算（分钟），超出只统计不拦截。
const int kDailyBudgetMinutes = 60;

typedef PauseInterval = ({int start, int? end});

/// 路线进度由开始日、今天、暂停区间、推迟和验收记录推导。
class LearningProgress {
  const LearningProgress({
    required this.totalDays,
    required this.startDayKey,
    required this.todayKey,
    required this.elapsedDays,
    required this.plannedDay,
    required this.actualDay,
    required this.postponeDays,
    required this.postponedToday,
    required this.finished,
    this.paused = false,
    this.pausedDays = 0,
    this.advanceDays = 0,
  });

  final int totalDays;
  final int startDayKey;
  final int todayKey;

  /// 从开始日起经过的学习日数（开始日当天为 1，未开始为 0 或负数）。
  final int elapsedDays;

  /// 计划 Day = 经过的学习日 − 已生效推迟天数 + 累计手动提前天数，限定在 0..totalDays。
  final int plannedDay;

  /// 实际任务：计划范围内最早未验收的核心任务。null 表示到期任务都已验收（今日完成或全部完成）。
  final int? actualDay;

  /// 截至今天已生效的推迟学习日（升序）。
  final List<int> postponeDays;
  final bool postponedToday;
  final bool paused;
  final int pausedDays;

  /// 通过设置手动「开启下一天」累计提前的天数。
  final int advanceDays;

  /// 路线中的学习日已全部验收。
  final bool finished;

  bool get notStarted => elapsedDays <= 0;

  int get postponesUsed => postponeDays.length;

  /// 截至当前学习日已连续推迟的天数（若昨日未推迟且今日未推迟则为 0）。
  int get consecutivePostpones {
    final set = postponeDays.toSet();
    var streak = postponedToday ? 1 : 0;
    var cursor = addLearningDays(todayKey, -1);
    while (set.contains(cursor)) {
      streak++;
      cursor = addLearningDays(cursor, -1);
    }
    return streak;
  }

  /// 当前连续周期内剩余可推迟天数。
  int get postponesRemaining => (kMaxPostponeDays - consecutivePostpones).clamp(0, kMaxPostponeDays);

  /// 落后天数 = 计划 Day − 实际任务的 Day。
  int get behindDays => actualDay == null ? 0 : (plannedDay - actualDay!).clamp(0, totalDays);

  /// 首页显示的 Day：有待学任务时显示实际任务，否则显示计划 Day（已完成状态）。
  int get displayDay => actualDay ?? plannedDay.clamp(1, totalDays);

  /// 今日到期任务都已验收（不能提前学下一课）。
  bool get todayDone => !notStarted && plannedDay > 0 && actualDay == null;

  bool canStudy(int day) => !paused && !notStarted && day > 0 && day <= plannedDay;

  String get statusLabel {
    if (paused) return '路线已暂停';
    if (notStarted) return '路线尚未开始';
    if (finished) return '学习路线已全部完成';
    if (postponedToday) return '今日已推迟';
    if (todayDone) return '今日任务已验收';
    return '学习中';
  }

  /// 计划第 [day] 天对应的学习日（按目前已生效的推迟、暂停和手动提前推算，此后不变动时成立）。
  int dayKeyOfPlanDay(int day) => addLearningDays(startDayKey, day - 1 + postponesUsed + pausedDays - advanceDays);

  /// 路线结束学习日，随推迟顺延。
  int get endDayKey => dayKeyOfPlanDay(totalDays);

  /// 距计划第 [day] 天还有多少个学习日（今天为 0）。
  int daysUntilPlanDay(int day) => learningDaysBetween(todayKey, dayKeyOfPlanDay(day));

  /// 当前是否可以「推迟一天」。
  PostponeCheck checkPostpone() {
    if (paused) return const PostponeCheck.denied('请先恢复路线');
    if (notStarted) return const PostponeCheck.denied('路线尚未开始');
    if (finished) return const PostponeCheck.denied('路线已全部完成');
    if (postponedToday) return const PostponeCheck.denied('今天已经推迟');
    if (consecutivePostpones >= kMaxPostponeDays) return const PostponeCheck.denied('连续推迟已达 3 天上限');
    if (todayKey > endDayKey) return const PostponeCheck.denied('已超出路线周期');
    return const PostponeCheck.allowed();
  }

  /// 能否验收第 [day] 天：只能验收实际任务，不能提前学后续课程。
  bool canAccept(int day) => !paused && !notStarted && actualDay == day;

  /// 当前是否允许在设置中手动「开启下一天」（提前学习）。
  /// 前置条件：路线活跃未暂停、今日未推迟、当前到期任务已全部验收，且仍有后续课程。
  AdvanceNextDayCheck checkAdvanceNextDay() {
    if (paused) return const AdvanceNextDayCheck.denied('路线已暂停，请先恢复路线');
    if (notStarted) return const AdvanceNextDayCheck.denied('路线尚未开始');
    if (finished || plannedDay >= totalDays) return const AdvanceNextDayCheck.denied('学习路线已全部完成');
    if (postponedToday) return const AdvanceNextDayCheck.denied('今日已推迟，请先撤销今日推迟');
    if (!todayDone) {
      return AdvanceNextDayCheck.denied(
        actualDay == null ? '当前暂无可验收的到期任务' : '请先完成并验收当前任务（Day $actualDay）',
      );
    }
    return AdvanceNextDayCheck.allowed(nextDay: plannedDay + 1);
  }
}

class PostponeCheck {
  const PostponeCheck.allowed() : allowed = true, reason = null;
  const PostponeCheck.denied(this.reason) : allowed = false;
  final bool allowed;
  final String? reason;
}

class AdvanceNextDayCheck {
  const AdvanceNextDayCheck.allowed({required this.nextDay}) : allowed = true, reason = null;
  const AdvanceNextDayCheck.denied(this.reason) : allowed = false, nextDay = null;
  final bool allowed;
  final int? nextDay;
  final String? reason;
}

/// 计算路线进度。
///
/// [postponeDayKeys] 为未撤销的推迟学习日；晚于今天的记录不计入（不能预先推迟）。
/// [acceptedDays] 为当前路线实例中已验收的 Day 编号。暂停区间按跨过的 04:00 次数顺延。
/// [advanceDays] 为当前路线实例通过设置手动提前开启的累计天数。
LearningProgress computeProgress({
  required int totalDays,
  required int startDayKey,
  required int todayKey,
  required Iterable<int> postponeDayKeys,
  required Set<int> acceptedDays,
  List<PauseInterval> pauses = const [],
  int advanceDays = 0,
}) {
  var lastEnd = startDayKey;
  var pausedDays = 0;
  var paused = false;
  for (final pause in [...pauses]..sort((a, b) => a.start.compareTo(b.start))) {
    if (pause.start > todayKey) break;
    if (pause.end == null) paused = true;
    final start = pause.start > lastEnd ? pause.start : lastEnd;
    final end = pause.end == null || pause.end! > todayKey ? todayKey : pause.end!;
    if (end <= start) continue;
    pausedDays += learningDaysBetween(start, end);
    lastEnd = end;
  }
  final elapsed = learningDaysBetween(startDayKey, todayKey) + 1 - pausedDays;
  final safeAdvance = advanceDays < 0 ? 0 : advanceDays;
  final postpones = [
    for (final k in postponeDayKeys.toSet())
      if (k >= startDayKey && k <= todayKey) k,
  ]..sort();
  final planned = elapsed <= 0 ? 0 : (elapsed - postpones.length + safeAdvance).clamp(0, totalDays);
  int? actual;
  for (var d = 1; d <= planned; d++) {
    if (!acceptedDays.contains(d)) {
      actual = d;
      break;
    }
  }
  final finished = [for (var d = 1; d <= totalDays; d++) d].every(acceptedDays.contains);
  return LearningProgress(
    totalDays: totalDays,
    startDayKey: startDayKey,
    todayKey: todayKey,
    elapsedDays: elapsed,
    plannedDay: planned,
    actualDay: elapsed <= 0 ? null : actual,
    postponeDays: postpones,
    postponedToday: postpones.contains(todayKey),
    finished: finished,
    paused: paused,
    pausedDays: pausedDays,
    advanceDays: safeAdvance,
  );
}

/// 推迟撤销规则：只能撤销今天（换日前）的推迟，已过去的学习日不能补点或撤销。
bool canUndoPostpone({required int postponeDayKey, required int todayKey}) => postponeDayKey == todayKey;
