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
    this.revealed = false,
    this.currentActionToken = '',
    this.completedCount = 0,
    this.rememberedCount = 0,
    this.forgotCount = 0,
    this.finished = false,
  });

  final String? sessionId;
  final String? deckId;
  final List<String> queue;
  final Flashcard? currentCard;
  final CardReviewState? currentState;
  final bool revealed;
  final String currentActionToken;
  final int completedCount;
  final int rememberedCount;
  final int forgotCount;
  final bool finished;

  int get remainingCount => queue.length;

  ReviewSessionState copyWith({
    String? sessionId,
    String? deckId,
    List<String>? queue,
    Flashcard? currentCard,
    bool clearCurrentCard = false,
    CardReviewState? currentState,
    bool clearCurrentState = false,
    bool? revealed,
    String? currentActionToken,
    int? completedCount,
    int? rememberedCount,
    int? forgotCount,
    bool? finished,
  }) =>
      ReviewSessionState(
        sessionId: sessionId ?? this.sessionId,
        deckId: deckId ?? this.deckId,
        queue: queue ?? this.queue,
        currentCard: clearCurrentCard ? null : (currentCard ?? this.currentCard),
        currentState: clearCurrentState ? null : (currentState ?? this.currentState),
        revealed: revealed ?? this.revealed,
        currentActionToken: currentActionToken ?? this.currentActionToken,
        completedCount: completedCount ?? this.completedCount,
        rememberedCount: rememberedCount ?? this.rememberedCount,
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
      revealed: false,
      currentActionToken: newId('act'),
    );
  }

  void reveal() {
    if (!state.revealed && state.currentCard != null) {
      state = state.copyWith(revealed: true);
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
      // 学习中卡片按旧版逻辑插回队列稍后位置继续巩固
      final insertPos = nextQueue.length <= 2 ? nextQueue.length : 2;
      nextQueue.insert(insertPos, card.id);
    }

    final completed = state.completedCount + 1;
    final remembered = state.rememberedCount + (rating == Rating.remembered ? 1 : 0);
    final forgot = state.forgotCount + (rating == Rating.forgot ? 1 : 0);

    if (nextQueue.isEmpty) {
      reviewRepo.finishSession(sid);
      state = state.copyWith(
        queue: const [],
        clearCurrentCard: true,
        clearCurrentState: true,
        revealed: false,
        completedCount: completed,
        rememberedCount: remembered,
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
      revealed: false,
      currentActionToken: newId('act'),
      completedCount: completed,
      rememberedCount: remembered,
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
