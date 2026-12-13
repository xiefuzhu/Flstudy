import '../../core/learning_database.dart';
import '../../core/learning_day.dart';
import 'models.dart';
import 'review_scheduler.dart';

/// 今日闪卡统计。
class TodayCardStats {
  const TodayCardStats({
    required this.dayKey,
    required this.batchReady,
    required this.newTotal,
    required this.newLearned,
    required this.extraTotal,
    required this.extraLearned,
    required this.oldDue,
    this.manualNew = 0,
    this.studiedToday = 0,
  });

  final int dayKey;

  /// 今日新卡批次已入库。
  final bool batchReady;

  /// 今日每日新卡（目标 10 张）。
  final int newTotal;
  final int newLearned;

  /// 代码审查追加卡（单独计数，不计入每日 10 张）。
  final int extraTotal;
  final int extraLearned;

  /// 到期旧卡（含学习中卡片）。
  final int oldDue;

  /// 尚未初次学习的手动/AI 自建新卡（可立即复习，不影响每日 10 张验收判定）。
  final int manualNew;

  /// 今日已背卡片数（当日学习日内已完成的新背与旧卡复习，按卡片去重）。
  final int studiedToday;

  /// 今日剩余待背卡片数（每日新卡未完成 + 追加卡未完成 + 自建待学 + 到期旧卡）。
  int get remainingToday {
    final dailyRem = batchReady ? (newTotal - newLearned).clamp(0, newTotal) : 0;
    final extraRem = (extraTotal - extraLearned).clamp(0, extraTotal);
    return dailyRem + extraRem + manualNew + oldDue;
  }

  /// 今日应背卡片总计（今日已背 + 今日剩余待背）；空白未出卡且未推迟时回退默认每日目标。
  int totalToday({required bool postponedToday}) {
    final total = studiedToday + remainingToday;
    if (total == 0 && !postponedToday && !batchReady) return kDailyNewCards;
    return total;
  }

  /// 「闪卡学习与抽背」类 Todo 是否自动完成：当天新卡学完且到期旧卡清零。
  /// 推迟当天不生成新卡，只要求旧卡清零；批次未到时不判定完成。
  bool flashcardTodoDone({required bool postponedToday}) {
    final newDone = batchReady ? newLearned >= newTotal : postponedToday;
    return newDone && oldDue == 0;
  }
}

class ReviewOutcome {
  const ReviewOutcome({required this.decision, required this.duplicate});

  /// 重复提交（同一操作标记）时为 null。
  final SchedulerDecision? decision;
  final bool duplicate;
}

/// 复习仓库：今日统计、复习队列与答题事务。
class ReviewRepository {
  ReviewRepository(this.db, {this.scheduler = const ReviewScheduler(), DateTime Function()? now})
      : _now = now ?? DateTime.now;

  final LearningDatabase db;
  final ReviewScheduler scheduler;
  final DateTime Function() _now;

  DateTime get now => _now();

  CardReviewState? state(String cardId) {
    final r = db.getRecord('review_state', cardId);
    return r == null ? null : CardReviewState.fromRow(r);
  }

  ({CardReviewState? state, int version}) snapshot(String cardId) => (
    state: state(cardId),
    version: db.serverVersionOf('review_state', cardId),
  );

  /// 预览指定卡片在三种档位（忘记 / 模糊 / 熟悉）下的 FSRS 排程结果。
  Map<Rating, SchedulerDecision> previewRatings(String cardId) =>
      scheduler.previewRatings(cardId: cardId, currentState: state(cardId), now: _now());

  /// 今日统计，参照旧 `getTodayProgress()`，按上海学习日计算。
  TodayCardStats todayStats() {
    final t = _now();
    final key = learningDayKey(t);
    final nowMs = t.millisecondsSinceEpoch;
    final batch = db.getRecord('card_batch', batchId(key));
    final daily = db.queryRecords('card', where: "source='daily' AND batch_day_key=?", args: [key]);
    final extra = db.queryRecords('card', where: "source='code_review' AND batch_day_key=?", args: [key]);
    final todayIds = {for (final c in [...daily, ...extra]) c['id'] as String};
    int learned(List<Map<String, Object?>> cards) => cards.where((c) {
          final s = state(c['id'] as String);
          return s != null && s.learningRemaining == 0 && s.totalReviews > 0;
        }).length;
    var oldDue = 0;
    for (final r in db.db.select(
      'SELECT s.id, s.due_at_ms, s.learning_remaining FROM review_state s JOIN card c ON c.id=s.id '
      'WHERE s.deleted=0 AND c.deleted=0 AND (s.learning_remaining>0 OR s.due_at_ms<=?)',
      [nowMs],
    )) {
      if (!todayIds.contains(r['id'])) oldDue++;
    }
    final manualNew = db.db.select(
      "SELECT COUNT(*) AS n FROM card c LEFT JOIN review_state s ON s.id=c.id AND s.deleted=0 "
      "WHERE c.deleted=0 AND s.id IS NULL AND c.source='manual'",
    ).first['n'] as int;
    final dayStartMs = learningDayStart(t).millisecondsSinceEpoch;
    final dayEndMs = learningDayStart(t).add(const Duration(days: 1)).millisecondsSinceEpoch;
    final studiedToday = db.db.select(
      'SELECT COUNT(DISTINCT l.card_id) AS n '
      'FROM review_log l '
      'JOIN card c ON c.id=l.card_id AND c.deleted=0 '
      'JOIN review_state s ON s.id=l.card_id AND s.deleted=0 '
      'WHERE l.deleted=0 AND l.is_practice=0 '
      'AND l.reviewed_at_ms>=? AND l.reviewed_at_ms<? '
      'AND s.learning_remaining=0 AND s.due_at_ms>?',
      [dayStartMs, dayEndMs, nowMs],
    ).first['n'] as int;
    return TodayCardStats(
      dayKey: key,
      batchReady: batch != null,
      newTotal: daily.length,
      newLearned: learned(daily),
      extraTotal: extra.length,
      extraLearned: learned(extra),
      oldDue: oldDue,
      manualNew: manualNew,
      studiedToday: studiedToday,
    );
  }

  static String batchId(int dayKey) => 'batch-$dayKey';

  /// 构建复习队列：学习/重学中 → 到期旧卡 → 今日每日新卡 → 今日追加卡 → 待学习自建新卡。
  /// [deckId] 不为空时只取该卡组；[includeDeckNew] 为 true 时附带该卡组所有从未学过的卡片（含旧库迁入）。
  List<String> buildQueue({String? deckId, bool includeDeckNew = false}) {
    final t = _now();
    final key = learningDayKey(t);
    final nowMs = t.millisecondsSinceEpoch;
    final deckFilter = deckId == null ? '' : ' AND c.deck_id=?';
    final args = <Object?>[nowMs, ?deckId];
    final learning = <String>[];
    final due = <String>[];
    for (final r in db.db.select(
      'SELECT s.id, s.learning_remaining FROM review_state s JOIN card c ON c.id=s.id '
      'WHERE s.deleted=0 AND c.deleted=0 AND (s.learning_remaining>0 OR s.due_at_ms<=?)$deckFilter '
      'ORDER BY s.due_at_ms, s.id',
      args,
    )) {
      ((r['learning_remaining'] as int) > 0 ? learning : due).add(r['id'] as String);
    }
    final fresh = <String>[];
    final newWhere = includeDeckNew && deckId != null
        ? 'c.deck_id=?'
        : "((c.source IN ('daily','code_review') AND c.batch_day_key=?) OR c.source='manual')"
            "${deckId == null ? '' : ' AND c.deck_id=?'}";
    final newArgs = includeDeckNew && deckId != null ? [deckId] : [key, ?deckId];
    for (final r in db.db.select(
      'SELECT c.id FROM card c LEFT JOIN review_state s ON s.id=c.id AND s.deleted=0 '
      "WHERE c.deleted=0 AND s.id IS NULL AND $newWhere "
      "ORDER BY CASE c.source WHEN 'daily' THEN 0 WHEN 'code_review' THEN 1 ELSE 2 END, c.sort_order, c.created_at",
      newArgs,
    )) {
      fresh.add(r['id'] as String);
    }
    return [...learning, ...due, ...fresh];
  }

  String startSession({String scope = 'all', String? deckId}) {
    final id = newId('rs');
    final t = _now();
    db.upsertRecord('review_session', {
      'id': id,
      'scope_type': scope,
      'deck_id': deckId,
      'logical_day_key': learningDayKey(t),
      'status': 'active',
      'started_at_ms': t.millisecondsSinceEpoch,
    });
    return id;
  }

  void finishSession(String id) {
    final r = db.getRecord('review_session', id);
    if (r == null) return;
    db.upsertRecord('review_session', {...r, 'status': 'completed'});
  }

  /// 答题：一个事务内写排程状态、复习历史和待同步操作。同一 [actionToken] 重复提交只计一次。
  ReviewOutcome submitRating({
    required String sessionId,
    required String cardId,
    required String actionToken,
    required Rating rating,
    ({CardReviewState? state, int version})? displayed,
  }) {
    return db.transaction(() {
      final dup = db.db.select('SELECT 1 FROM review_log WHERE action_token=?', [actionToken]);
      if (dup.isNotEmpty) return const ReviewOutcome(decision: null, duplicate: true);
      final t = _now();
      final current = snapshot(cardId);
      final source = displayed ?? current;
      // 同一设备收到先前答题的回执只更新版本，排程内容相同则仍可正常作答。
      final stale = displayed != null && !_sameSchedule(source.state, current.state);
      final decision = scheduler.applyRating(cardId: cardId, currentState: source.state, rating: rating, now: t);
      final stateRow = decision.nextState.toRow();
      if (!stale) db.upsertRecord('review_state', {'id': cardId, ...stateRow}, enqueue: false);
      final logId = newId('rl');
      final log = <String, Object?>{
        'session_id': sessionId,
        'card_id': cardId,
        'action_token': actionToken,
        'rating': rating.name,
        'phase': phaseDbValue(decision.phaseBefore),
        'prev_streak': decision.prevStreak,
        'new_streak': decision.newStreak,
        'prev_learning_remaining': decision.prevLearningRemaining,
        'new_learning_remaining': decision.newLearningRemaining,
        'scheduled_due_at_ms': decision.scheduledDueAtMs,
        'is_practice': 0,
        'reviewed_at_ms': t.millisecondsSinceEpoch,
        'schedule_applied': stale ? 0 : 1,
        'fsrs_state_before': decision.fsrsStateBefore.code,
        'fsrs_stability_before': decision.prevStability,
        'fsrs_difficulty_before': decision.prevDifficulty,
        'fsrs_stability_after': decision.nextStability,
        'fsrs_difficulty_after': decision.nextDifficulty,
        'fsrs_elapsed_days': decision.elapsedDays,
        'fsrs_scheduled_days': decision.scheduledDays,
      };
      db.upsertRecord('review_log', {'id': logId, ...log}, enqueue: stale);
      if (stale) return const ReviewOutcome(decision: null, duplicate: false);
      db.enqueueOp(entity: 'review_log', recordId: logId, kind: 'review', payload: {...log, 'state': stateRow});
      return ReviewOutcome(decision: decision, duplicate: false);
    });
  }

  bool _sameSchedule(CardReviewState? a, CardReviewState? b) {
    if (a == null || b == null) return a == b;
    final right = b.toRow();
    return a.toRow().entries.every((entry) => right[entry.key] == entry.value);
  }

  List<Map<String, Object?>> history({String? cardId, int limit = 200}) => db.queryRecords(
        'review_log',
        where: cardId == null ? '1=1' : 'card_id=?',
        args: [?cardId],
        orderBy: 'reviewed_at_ms DESC LIMIT $limit',
      );

  /// 按学习日统计答题次数（成长页）。
  Map<int, int> reviewsPerDay({int days = 14}) {
    final out = <int, int>{};
    final since = _now().subtract(Duration(days: days)).millisecondsSinceEpoch;
    for (final r in db.queryRecords('review_log', where: 'reviewed_at_ms>=?', args: [since])) {
      final k = learningDayKey(DateTime.fromMillisecondsSinceEpoch(r['reviewed_at_ms'] as int));
      out[k] = (out[k] ?? 0) + 1;
    }
    return out;
  }
}

String phaseDbValue(ReviewPhase p) => switch (p) {
      ReviewPhase.newCard => 'new',
      ReviewPhase.learning => 'learning',
      ReviewPhase.review => 'review',
      ReviewPhase.relearning => 'relearning',
    };
