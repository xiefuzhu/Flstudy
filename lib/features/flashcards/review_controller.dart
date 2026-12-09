import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/learning_database.dart';
import 'models.dart';

class ReviewSessionState {
  const ReviewSessionState({
    this.sessionId,
    this.deckId,
    this.queue = const [],
    this.currentCard,
    this.currentState,
    this.previews = const {},
    this.isFlipped = false,
    this.hasRevealed = false,
    this.currentActionToken = '',
    this.lastRating,
    this.completedCount = 0,
    this.familiarCount = 0,
    this.fuzzyCount = 0,
    this.forgotCount = 0,
    this.finished = false,
  });

  final String? sessionId;
  final String? deckId;
  final List<String> queue;
  final Flashcard? currentCard;
  final CardReviewState? currentState;
  final Map<Rating, SchedulerDecision> previews;

  /// 当前卡片是否翻转到背面（可反复来回翻转）。
  final bool isFlipped;

  /// 当前卡片是否至少翻看过一次背面（翻回正面后仍保持三档评分可用）。
  final bool hasRevealed;
  final String currentActionToken;

  /// 上一次提交的评分，用于切卡过渡动画方向。
  final Rating? lastRating;
  final int completedCount;
  final int familiarCount;
  final int fuzzyCount;
  final int forgotCount;
  final bool finished;

  /// 兼容旧名：当前是否处于背面展示态。
  bool get revealed => isFlipped;

  int get remainingCount => queue.length;

  ReviewSessionState copyWith({
    String? sessionId,
    String? deckId,
    List<String>? queue,
    Flashcard? currentCard,
    bool clearCurrentCard = false,
    CardReviewState? currentState,
    bool clearCurrentState = false,
    Map<Rating, SchedulerDecision>? previews,
    bool? isFlipped,
    bool? hasRevealed,
    String? currentActionToken,
    Rating? lastRating,
    bool clearLastRating = false,
    int? completedCount,
    int? familiarCount,
    int? fuzzyCount,
    int? forgotCount,
    bool? finished,
  }) =>
      ReviewSessionState(
        sessionId: sessionId ?? this.sessionId,
        deckId: deckId ?? this.deckId,
        queue: queue ?? this.queue,
        currentCard: clearCurrentCard ? null : (currentCard ?? this.currentCard),
        currentState: clearCurrentState ? null : (currentState ?? this.currentState),
        previews: previews ?? this.previews,
        isFlipped: isFlipped ?? this.isFlipped,
        hasRevealed: hasRevealed ?? this.hasRevealed,
        currentActionToken: currentActionToken ?? this.currentActionToken,
        lastRating: clearLastRating ? null : (lastRating ?? this.lastRating),
        completedCount: completedCount ?? this.completedCount,
        familiarCount: familiarCount ?? this.familiarCount,
        fuzzyCount: fuzzyCount ?? this.fuzzyCount,
        forgotCount: forgotCount ?? this.forgotCount,
        finished: finished ?? this.finished,
      );
}

final reviewControllerProvider = NotifierProvider<ReviewController, ReviewSessionState>(ReviewController.new);

class ReviewController extends Notifier<ReviewSessionState> {
  @override
  ReviewSessionState build() => const ReviewSessionState();

  void start({String? deckId, bool includeDeckNew = false}) {
    final reviewRepo = ref.read(reviewRepositoryProvider);
    final deckRepo = ref.read(deckRepositoryProvider);
    final queue = reviewRepo.buildQueue(deckId: deckId, includeDeckNew: includeDeckNew);
    if (queue.isEmpty) {
      state = ReviewSessionState(deckId: deckId, finished: true);
      return;
    }
    final sessionId = reviewRepo.startSession(scope: deckId == null ? 'all' : 'deck', deckId: deckId);
    final firstId = queue.first;
    state = ReviewSessionState(
      sessionId: sessionId,
      deckId: deckId,
      queue: queue,
      currentCard: deckRepo.card(firstId),
      currentState: reviewRepo.state(firstId),
      previews: reviewRepo.previewRatings(firstId),
      isFlipped: false,
      hasRevealed: false,
      currentActionToken: newId('act'),
    );
  }

  /// 在正反面之间自由翻转。首次翻到背面时解锁三档评分按钮。
  void toggleFlip() {
    if (state.currentCard == null || state.finished) return;
    final nextFlipped = !state.isFlipped;
    state = state.copyWith(
      isFlipped: nextFlipped,
      hasRevealed: state.hasRevealed || nextFlipped,
    );
  }

  /// 翻到背面查看答案。
  void reveal() {
    if (!state.isFlipped && state.currentCard != null && !state.finished) {
      state = state.copyWith(isFlipped: true, hasRevealed: true);
    }
  }

  void submit(Rating rating) {
    final sid = state.sessionId;
    final card = state.currentCard;
    if (sid == null || card == null || state.queue.isEmpty) return;

    final reviewRepo = ref.read(reviewRepositoryProvider);
    final deckRepo = ref.read(deckRepositoryProvider);
    final outcome = reviewRepo.submitRating(
      sessionId: sid,
      cardId: card.id,
      actionToken: state.currentActionToken,
      rating: rating,
    );
    if (outcome.duplicate || outcome.decision == null) return;

    final nextQueue = List<String>.of(state.queue)..removeAt(0);
    if (outcome.decision!.reinsertInSession) {
      // 忘记更早重现（2张后），模糊/未毕业巩固稍晚重现（3-4张后）
      final gap = switch (rating) {
        Rating.forgot => 2,
        Rating.fuzzy => 4,
        Rating.familiar => 3,
      };
      final insertPos = math.min(nextQueue.length, gap);
      nextQueue.insert(insertPos, card.id);
    }

    final completed = state.completedCount + 1;
    final familiar = state.familiarCount + (rating == Rating.familiar ? 1 : 0);
    final fuzzy = state.fuzzyCount + (rating == Rating.fuzzy ? 1 : 0);
    final forgot = state.forgotCount + (rating == Rating.forgot ? 1 : 0);

    if (nextQueue.isEmpty) {
      reviewRepo.finishSession(sid);
      state = state.copyWith(
        queue: const [],
        clearCurrentCard: true,
        clearCurrentState: true,
        previews: const {},
        isFlipped: false,
        hasRevealed: false,
        lastRating: rating,
        completedCount: completed,
        familiarCount: familiar,
        fuzzyCount: fuzzy,
        forgotCount: forgot,
        finished: true,
      );
      return;
    }

    final nextId = nextQueue.first;
    state = state.copyWith(
      queue: nextQueue,
      currentCard: deckRepo.card(nextId),
      currentState: reviewRepo.state(nextId),
      previews: reviewRepo.previewRatings(nextId),
      isFlipped: false,
      hasRevealed: false,
      currentActionToken: newId('act'),
      lastRating: rating,
      completedCount: completed,
      familiarCount: familiar,
      fuzzyCount: fuzzy,
      forgotCount: forgot,
      finished: false,
    );
  }

  void endSession() {
    final sid = state.sessionId;
    if (sid != null && !state.finished) {
      ref.read(reviewRepositoryProvider).finishSession(sid);
    }
    state = const ReviewSessionState();
  }
}
