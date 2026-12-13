import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/features/flashcards/deck_repository.dart';
import 'package:flstudy/features/flashcards/models.dart';
import 'package:flstudy/features/flashcards/review_controller.dart';
import 'package:flstudy/features/flashcards/review_page.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('删除队中及当前卡片时清空预览，旧展示令牌不能评分下一张', () {
    final db = LearningDatabase.inMemory();
    final container = ProviderContainer(overrides: [learningDatabaseProvider.overrideWithValue(db)]);
    addTearDown(() {
      container.dispose();
      db.close();
    });
    final decks = container.read(deckRepositoryProvider);
    decks.createDeck('单元测试', id: 'deck');
    for (var i = 1; i <= 3; i++) {
      decks.saveCard(id: 'card-$i', deckId: 'deck', front: '题目 $i', back: '答案 $i');
    }
    final ctl = container.read(reviewControllerProvider.notifier);
    ReviewSessionState current() => container.read(reviewControllerProvider);
    ctl.start(deckId: 'deck', includeDeckNew: true);
    final first = current().currentActionToken;
    ctl.submit(Rating.familiar, token: first);
    expect(current().completedCount, 0);
    ctl.reveal();
    decks.deleteCards(['card-2']);
    ctl.submit(Rating.familiar, token: first);
    expect(current().currentCard!.id, 'card-3');
    expect(current().currentState, isNull);
    ctl.reveal();
    ctl.submit(Rating.familiar, token: first);
    expect(current().completedCount, 1);
    decks.deleteCards(['card-3']);
    ctl.submit(Rating.familiar, token: current().currentActionToken);
    expect(current().finished, isTrue);
    expect(current().currentCard, isNull);
    expect(current().previews, isEmpty);
    expect(db.queryRecords('review_log'), hasLength(1));
  });

  test('查询超过 80 张的牌组时可继续分页并限定搜索条件', () {
    final db = LearningDatabase.inMemory();
    addTearDown(db.close);
    final decks = DeckRepository(db);
    decks.createDeck('测试', id: 'deck');
    for (var i = 1; i <= 85; i++) {
      decks.saveCard(id: 'card-$i', deckId: 'deck', front: '题目 $i', back: '答案 $i');
    }
    final last = decks.cards(deckId: 'deck', limit: 40, offset: 80);
    expect(last, hasLength(5));
    expect(last.last.id, 'card-85');
    expect(decks.cards(query: '题目 85', limit: 40).single.id, 'card-85');
  });

  testWidgets('FSRS 闪卡支持正反面反复翻转、三档评分与本地同步入队', (tester) async {
    final db = LearningDatabase.inMemory();
    final fixedNow = DateTime.utc(2026, 12, 9, 2, 0); // 上海 10:00
    addTearDown(db.close);

    final decks = DeckRepository(db, now: () => fixedNow);
    decks.createDeck('核心面试', id: 'd1');
    decks.saveCard(id: 'c1', deckId: 'd1', front: '什么是 FSRS？', back: '基于记忆稳定性与难度的自由间隔重复排程算法');
    decks.saveCard(id: 'c2', deckId: 'd1', front: 'HashMap 扩容倍数？', back: '2 倍，保持容量为 2 的幂');

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          learningDatabaseProvider.overrideWithValue(db),
          learningClockProvider.overrideWithValue(() => fixedNow),
          credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
        ],
        child: const FluentApp(
          home: ReviewPage(deckId: 'd1', includeDeckNew: true),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 1. 初始在正面：显示问题与翻转按钮，三档未解锁
    expect(find.text('什么是 FSRS？'), findsOneWidget);
    expect(find.text('翻转查看答案'), findsOneWidget);
    expect(find.byKey(const ValueKey('rate-familiar')), findsNothing);

    // 2. 点击卡片翻转到背面：展示答案与三档评分及 FSRS 间隔预览
    await tester.tap(find.byKey(const ValueKey('flashcard-flip-surface')));
    await tester.pumpAndSettle();
    expect(find.text('基于记忆稳定性与难度的自由间隔重复排程算法'), findsOneWidget);
    expect(find.byKey(const ValueKey('rate-forgot')), findsOneWidget);
    expect(find.byKey(const ValueKey('rate-fuzzy')), findsOneWidget);
    expect(find.byKey(const ValueKey('rate-familiar')), findsOneWidget);
    expect(find.text('1 分钟 · 本轮重学'), findsOneWidget);
    expect(find.text('10 分钟 · 本轮巩固'), findsOneWidget);
    expect(find.text('3 天后'), findsOneWidget);

    // 3. 再次点击卡片可翻回正面看原题，再点击可翻回背面，三档按钮保持可用
    await tester.tap(find.byKey(const ValueKey('flashcard-flip-surface')));
    await tester.pumpAndSettle();
    expect(find.text('点击翻转'), findsOneWidget);
    expect(find.byKey(const ValueKey('rate-familiar')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('flashcard-flip-surface')));
    await tester.pumpAndSettle();
    expect(find.text('点击翻回正面'), findsOneWidget);

    // 4. 第 1 张点「模糊」：插回本轮队列继续巩固，切到第 2 张且回到正面
    await tester.tap(find.byKey(const ValueKey('rate-fuzzy')));
    await tester.tap(find.byKey(const ValueKey('rate-fuzzy')));
    expect(db.getRecord('review_state', 'c2'), isNull);
    await tester.pumpAndSettle();
    expect(find.text('HashMap 扩容倍数？'), findsOneWidget);
    expect(find.text('翻转查看答案'), findsOneWidget);

    // 5. 第 2 张翻面并点「熟悉」毕业，重新回到第 1 张进行本轮巩固
    await tester.tap(find.byKey(const ValueKey('flashcard-flip-surface')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rate-familiar')));
    await tester.pumpAndSettle();
    expect(find.text('什么是 FSRS？'), findsOneWidget);

    // 6. 第 1 张巩固后点「熟悉」毕业，本轮完成并展示三档统计
    await tester.tap(find.byKey(const ValueKey('flashcard-flip-surface')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('rate-familiar')));
    await tester.pumpAndSettle();
    expect(find.text('本轮复习完成'), findsOneWidget);
    expect(find.textContaining('熟悉 2 / 模糊 1 / 忘记 0'), findsOneWidget);

    // 7. 校验本地 FSRS 状态已落盘且全部入队等待云端同步
    final st1 = CardReviewState.fromRow(db.getRecord('review_state', 'c1')!);
    expect(st1.hasFsrsData, isTrue);
    expect(st1.fsrsState, FsrsState.review.code);
    expect(db.outbox().where((o) => o.kind == 'review').length, 3);
  });
}
