/// 闪卡数据模型（支持 FSRS-5 间隔记忆排程，兼容历史 mc00Flash 数据结构）。
library;

import 'dart:convert';

/// 兼容旧版学习中剩余计数常量（旧备份导入时仍会引用）。
const int kDailyLearningReps = 4;

/// 每天准备的新卡数量（工作台产品规则）。
const int kDailyNewCards = 10;

/// AI 每日新卡所在卡组。
const String kDailyDeckId = 'ai-daily';

/// 代码审查追加卡所在卡组。
const String kReviewDeckId = 'ai-code-review';

/// 闪卡三档自评：忘记 / 模糊 / 熟悉（分别对应 FSRS 的 Again / Hard / Good）。
enum Rating {
  forgot,
  fuzzy,
  familiar;

  /// FSRS 评分值（1=Again, 2=Hard, 3=Good）。
  int get fsrsGrade => switch (this) {
        Rating.forgot => 1,
        Rating.fuzzy => 2,
        Rating.familiar => 3,
      };

  /// 中文展示名称。
  String get label => switch (this) {
        Rating.forgot => '忘记',
        Rating.fuzzy => '模糊',
        Rating.familiar => '熟悉',
      };

  /// 解析存储或历史日志中的评分值（兼容旧版 `remembered`）。
  static Rating? tryParse(String? raw) => switch (raw) {
        'forgot' => Rating.forgot,
        'fuzzy' => Rating.fuzzy,
        'familiar' || 'remembered' => Rating.familiar,
        _ => null,
      };
}

/// FSRS 卡片生命周期状态。
enum FsrsState {
  newCard(0),
  learning(1),
  review(2),
  relearning(3);

  const FsrsState(this.code);
  final int code;

  static FsrsState fromCode(int? code) => switch (code) {
        1 => FsrsState.learning,
        2 => FsrsState.review,
        3 => FsrsState.relearning,
        _ => FsrsState.newCard,
      };
}

enum ReviewPhase { newCard, learning, review, relearning }

class CardReviewState {
  const CardReviewState({
    required this.cardId,
    required this.streak,
    required this.intervalDays,
    required this.dueAtMs,
    required this.learningRemaining,
    required this.learningDayKey,
    required this.lastReviewedAtMs,
    required this.totalReviews,
    required this.lapseCount,
    this.fsrsState,
    this.fsrsStability,
    this.fsrsDifficulty,
    this.fsrsStep = 0,
    this.fsrsReps = 0,
    this.fsrsElapsedDays = 0,
    this.fsrsScheduledDays = 0,
  });

  final String cardId;
  final int streak;
  final int intervalDays;
  final int dueAtMs;
  final int learningRemaining;
  final int? learningDayKey;
  final int lastReviewedAtMs;
  final int totalReviews;
  final int lapseCount;

  /// FSRS 状态编码：0=New, 1=Learning, 2=Review, 3=Relearning；为 null 表示旧版数据尚未迁移。
  final int? fsrsState;

  /// FSRS 记忆稳定性 S（天）。
  final double? fsrsStability;

  /// FSRS 卡片难度 D（[1, 10]）。
  final double? fsrsDifficulty;

  /// 当前学习/重学步骤索引。
  final int fsrsStep;

  /// FSRS 累计复习次数。
  final int fsrsReps;

  /// 上次复习距当次复习经过的天数。
  final double fsrsElapsedDays;

  /// 本次排程的间隔天数。
  final double fsrsScheduledDays;

  bool get hasFsrsData => fsrsState != null && fsrsStability != null && fsrsDifficulty != null;

  FsrsState get effectiveFsrsState {
    if (fsrsState != null) return FsrsState.fromCode(fsrsState);
    if (learningRemaining > 0) {
      return lapseCount > 0 ? FsrsState.relearning : FsrsState.learning;
    }
    return totalReviews > 0 ? FsrsState.review : FsrsState.newCard;
  }

  CardReviewState copyWith({
    String? cardId,
    int? streak,
    int? intervalDays,
    int? dueAtMs,
    int? learningRemaining,
    int? learningDayKey,
    bool clearLearningDayKey = false,
    int? lastReviewedAtMs,
    int? totalReviews,
    int? lapseCount,
    int? fsrsState,
    double? fsrsStability,
    double? fsrsDifficulty,
    int? fsrsStep,
    int? fsrsReps,
    double? fsrsElapsedDays,
    double? fsrsScheduledDays,
  }) =>
      CardReviewState(
        cardId: cardId ?? this.cardId,
        streak: streak ?? this.streak,
        intervalDays: intervalDays ?? this.intervalDays,
        dueAtMs: dueAtMs ?? this.dueAtMs,
        learningRemaining: learningRemaining ?? this.learningRemaining,
        learningDayKey: clearLearningDayKey ? null : (learningDayKey ?? this.learningDayKey),
        lastReviewedAtMs: lastReviewedAtMs ?? this.lastReviewedAtMs,
        totalReviews: totalReviews ?? this.totalReviews,
        lapseCount: lapseCount ?? this.lapseCount,
        fsrsState: fsrsState ?? this.fsrsState,
        fsrsStability: fsrsStability ?? this.fsrsStability,
        fsrsDifficulty: fsrsDifficulty ?? this.fsrsDifficulty,
        fsrsStep: fsrsStep ?? this.fsrsStep,
        fsrsReps: fsrsReps ?? this.fsrsReps,
        fsrsElapsedDays: fsrsElapsedDays ?? this.fsrsElapsedDays,
        fsrsScheduledDays: fsrsScheduledDays ?? this.fsrsScheduledDays,
      );

  /// 同步/本地表行（不含 id）。
  Map<String, Object?> toRow() => {
        'streak': streak,
        'interval_days': intervalDays,
        'due_at_ms': dueAtMs,
        'learning_remaining': learningRemaining,
        'learning_day_key': learningDayKey,
        'last_reviewed_at_ms': lastReviewedAtMs,
        'total_reviews': totalReviews,
        'lapse_count': lapseCount,
        if (fsrsState != null) 'fsrs_state': fsrsState,
        if (fsrsStability != null) 'fsrs_stability': fsrsStability,
        if (fsrsDifficulty != null) 'fsrs_difficulty': fsrsDifficulty,
        if (fsrsState != null) 'fsrs_step': fsrsStep,
        if (fsrsState != null) 'fsrs_reps': fsrsReps,
        if (fsrsState != null) 'fsrs_elapsed_days': fsrsElapsedDays,
        if (fsrsState != null) 'fsrs_scheduled_days': fsrsScheduledDays,
      };

  factory CardReviewState.fromRow(Map<String, Object?> r) => CardReviewState(
        cardId: r['id'] as String,
        streak: (r['streak'] as num?)?.toInt() ?? 0,
        intervalDays: (r['interval_days'] as num?)?.toInt() ?? 0,
        dueAtMs: (r['due_at_ms'] as num?)?.toInt() ?? 0,
        learningRemaining: (r['learning_remaining'] as num?)?.toInt() ?? 0,
        learningDayKey: (r['learning_day_key'] as num?)?.toInt(),
        lastReviewedAtMs: (r['last_reviewed_at_ms'] as num?)?.toInt() ?? 0,
        totalReviews: (r['total_reviews'] as num?)?.toInt() ?? 0,
        lapseCount: (r['lapse_count'] as num?)?.toInt() ?? 0,
        fsrsState: (r['fsrs_state'] as num?)?.toInt(),
        fsrsStability: (r['fsrs_stability'] as num?)?.toDouble(),
        fsrsDifficulty: (r['fsrs_difficulty'] as num?)?.toDouble(),
        fsrsStep: (r['fsrs_step'] as num?)?.toInt() ?? 0,
        fsrsReps: (r['fsrs_reps'] as num?)?.toInt() ?? 0,
        fsrsElapsedDays: (r['fsrs_elapsed_days'] as num?)?.toDouble() ?? 0,
        fsrsScheduledDays: (r['fsrs_scheduled_days'] as num?)?.toDouble() ?? 0,
      );

  @override
  bool operator ==(Object other) =>
      other is CardReviewState &&
      other.cardId == cardId &&
      other.streak == streak &&
      other.intervalDays == intervalDays &&
      other.dueAtMs == dueAtMs &&
      other.learningRemaining == learningRemaining &&
      other.learningDayKey == learningDayKey &&
      other.lastReviewedAtMs == lastReviewedAtMs &&
      other.totalReviews == totalReviews &&
      other.lapseCount == lapseCount &&
      other.fsrsState == fsrsState &&
      other.fsrsStability == fsrsStability &&
      other.fsrsDifficulty == fsrsDifficulty &&
      other.fsrsStep == fsrsStep &&
      other.fsrsReps == fsrsReps &&
      other.fsrsElapsedDays == fsrsElapsedDays &&
      other.fsrsScheduledDays == fsrsScheduledDays;

  @override
  int get hashCode => Object.hash(
        cardId,
        streak,
        intervalDays,
        dueAtMs,
        learningRemaining,
        learningDayKey,
        lastReviewedAtMs,
        totalReviews,
        lapseCount,
        fsrsState,
        fsrsStability,
        fsrsDifficulty,
        fsrsStep,
        fsrsReps,
        fsrsElapsedDays,
        fsrsScheduledDays,
      );

  @override
  String toString() => 'CardReviewState(${toRow()})';
}

class SchedulerDecision {
  const SchedulerDecision({
    required this.phaseBefore,
    required this.nextState,
    required this.prevStreak,
    required this.newStreak,
    required this.prevLearningRemaining,
    required this.newLearningRemaining,
    required this.scheduledDueAtMs,
    required this.reinsertInSession,
    required this.fsrsStateBefore,
    required this.prevStability,
    required this.prevDifficulty,
    required this.nextStability,
    required this.nextDifficulty,
    required this.elapsedDays,
    required this.scheduledDays,
    required this.interval,
  });

  final ReviewPhase phaseBefore;
  final CardReviewState nextState;
  final int prevStreak;
  final int newStreak;
  final int prevLearningRemaining;
  final int newLearningRemaining;
  final int? scheduledDueAtMs;
  final bool reinsertInSession;
  final FsrsState fsrsStateBefore;
  final double? prevStability;
  final double? prevDifficulty;
  final double nextStability;
  final double nextDifficulty;
  final double elapsedDays;
  final double scheduledDays;
  final Duration interval;
}

class Flashcard {
  const Flashcard({
    required this.id,
    required this.deckId,
    required this.front,
    required this.back,
    required this.tags,
    required this.sortOrder,
    required this.source,
    required this.batchDayKey,
    required this.createdAt,
  });

  final String id;
  final String deckId;
  final String front;
  final String back;
  final List<String> tags;
  final int sortOrder;

  /// `manual`、`import`、`daily`（每日新卡）、`code_review`（代码审查追加卡）。
  final String source;
  final int? batchDayKey;
  final int createdAt;

  bool sameContent(Flashcard other) =>
      id == other.id && deckId == other.deckId && front == other.front && back == other.back &&
      source == other.source && batchDayKey == other.batchDayKey && createdAt == other.createdAt &&
      tags.length == other.tags.length && tags.indexed.every((e) => other.tags[e.$1] == e.$2);

  factory Flashcard.fromRow(Map<String, Object?> r) => Flashcard(
        id: r['id'] as String,
        deckId: r['deck_id'] as String? ?? '',
        front: r['front'] as String? ?? '',
        back: r['back'] as String? ?? '',
        tags: decodeTags(r['tags_json'] as String?),
        sortOrder: r['sort_order'] as int? ?? 0,
        source: r['source'] as String? ?? 'manual',
        batchDayKey: r['batch_day_key'] as int?,
        createdAt: r['created_at'] as int? ?? 0,
      );
}

class Deck {
  const Deck({required this.id, required this.name, required this.description, required this.sortOrder});
  final String id;
  final String name;
  final String description;
  final int sortOrder;

  factory Deck.fromRow(Map<String, Object?> r) => Deck(
        id: r['id'] as String,
        name: r['name'] as String? ?? '',
        description: r['description'] as String? ?? '',
        sortOrder: r['sort_order'] as int? ?? 0,
      );
}

/// 解析 `tagsJson`（JSON 字符串数组），格式错误时返回空列表。
List<String> decodeTags(String? json) {
  if (json == null || json.trim().isEmpty) return const [];
  try {
    final v = jsonDecode(json);
    return v is List ? [for (final t in v) if (t is String) t] : const [];
  } on FormatException {
    return const [];
  }
}

/// 格式化下次复习间隔，供三档评分按钮实时预览。
String formatIntervalPreview(Duration interval, {required bool reinsertInSession}) {
  if (reinsertInSession) {
    final mins = interval.inMinutes;
    if (mins <= 1) return '1 分钟 · 本轮重学';
    if (mins < 60) return '$mins 分钟 · 本轮巩固';
    return '本轮巩固';
  }
  final days = interval.inDays;
  if (days <= 1) return '1 天后';
  if (days < 30) return '$days 天后';
  if (days < 365) {
    final months = days / 30.0;
    return months >= 10 ? '${months.round()} 个月后' : '${months.toStringAsFixed(1).replaceAll(RegExp(r'\.0$'), '')} 个月后';
  }
  final years = days / 365.0;
  return '${years.toStringAsFixed(1).replaceAll(RegExp(r'\.0$'), '')} 年后';
}
