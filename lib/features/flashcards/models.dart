/// 闪卡数据模型（移植自 mc00Flash，按 flDoc 写法改为普通 Dart 类）。
library;

import 'dart:convert';

/// 同一学习日内需要「记住」的次数，达到后进入间隔复习。
const int kDailyLearningReps = 4;

/// 毕业后的复习间隔阶梯（天），上限 30 天。
const List<int> kRememberIntervals = <int>[1, 3, 7, 14, 30];

/// 每天准备的新卡数量（工作台产品规则，取代旧应用的 `daily_new_cards_per_deck`）。
const int kDailyNewCards = 10;

/// AI 每日新卡所在卡组。
const String kDailyDeckId = 'ai-daily';

/// 代码审查追加卡所在卡组。
const String kReviewDeckId = 'ai-code-review';

enum Rating { remembered, forgot }

enum ReviewPhase { newCard, learning, review }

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
      };

  factory CardReviewState.fromRow(Map<String, Object?> r) => CardReviewState(
        cardId: r['id'] as String,
        streak: r['streak'] as int? ?? 0,
        intervalDays: r['interval_days'] as int? ?? 0,
        dueAtMs: r['due_at_ms'] as int? ?? 0,
        learningRemaining: r['learning_remaining'] as int? ?? 0,
        learningDayKey: r['learning_day_key'] as int?,
        lastReviewedAtMs: r['last_reviewed_at_ms'] as int? ?? 0,
        totalReviews: r['total_reviews'] as int? ?? 0,
        lapseCount: r['lapse_count'] as int? ?? 0,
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
      other.lapseCount == lapseCount;

  @override
  int get hashCode => Object.hash(cardId, streak, intervalDays, dueAtMs, learningRemaining, learningDayKey,
      lastReviewedAtMs, totalReviews, lapseCount);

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
  });

  final ReviewPhase phaseBefore;
  final CardReviewState nextState;
  final int prevStreak;
  final int newStreak;
  final int prevLearningRemaining;
  final int newLearningRemaining;
  final int? scheduledDueAtMs;
  final bool reinsertInSession;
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
