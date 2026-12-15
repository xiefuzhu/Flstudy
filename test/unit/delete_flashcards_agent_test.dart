import 'dart:convert';
import 'dart:io';

import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/features/ai/agent_tools.dart';
import 'package:flstudy/features/ai/client/openai_client.dart';
import 'package:flstudy/features/flashcards/models.dart';
import 'package:flstudy/features/flashcards/review_controller.dart';
import 'package:flstudy/features/learning/learning_repository.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:flstudy/features/settings/settings_model.dart';
import 'package:flstudy/features/settings/settings_store.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 一个独立的「账号」：各自的数据库、Provider 容器与 Ref。
class _Account {
  _Account(this.container, this.ref, this.learnDb);
  final ProviderContainer container;
  final Ref ref;
  final LearningDatabase learnDb;
}

_Account _newAccount() {
  final tmp = Directory.systemTemp.createTempSync('flstudy_delete_cards_');
  addTearDown(() => tmp.deleteSync(recursive: true));
  final docDb = AppDatabase.inMemory();
  final learnDb = LearningDatabase.inMemory();
  final settingsStore = SettingsStore(p.join(tmp.path, 'settings.json'));
  settingsStore.save(AppSettings.defaultSettings());
  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(docDb),
      learningDatabaseProvider.overrideWithValue(learnDb),
      settingsStoreProvider.overrideWithValue(settingsStore),
    ],
  );
  addTearDown(() {
    container.dispose();
    docDb.close();
    learnDb.close();
  });
  late Ref ref;
  container.read(Provider<void>((r) => ref = r));
  return _Account(container, ref, learnDb);
}

void main() {
  late _Account acc;

  setUp(() => acc = _newAccount());

  Future<ToolExecutionResult> run(Object? cardIds, {String id = 'tc'}) => LearningAgentToolkit.execute(
        ref: acc.ref,
        sessionId: 'del',
        call: ToolCallSpec(id: id, name: 'delete_flashcards', arguments: jsonEncode({'card_ids': cardIds})),
      );

  int deleteOps(LearningDatabase db, String cardId) => db.db.select(
        "SELECT COUNT(*) AS n FROM sync_outbox WHERE entity='card' AND record_id=? AND kind='delete'",
        [cardId],
      ).first['n'] as int;

  test('delete_flashcards 注册为 Agent 工具', () {
    final names = [
      for (final t in LearningAgentToolkit.toolDefinitions) (t['function'] as Map)['name'],
    ];
    expect(names, contains('delete_flashcards'));
  });

  test('生成确认卡片，确认后软删除并登记 delete 同步操作，忽略未知 ID', () async {
    final repo = acc.container.read(deckRepositoryProvider);
    final deck = repo.createDeck('算法');
    final a = repo.saveCard(deckId: deck.id, front: 'Q1', back: 'A1', tags: ['t1']);
    final b = repo.saveCard(deckId: deck.id, front: 'Q2', back: 'A2');
    final keep = repo.saveCard(deckId: deck.id, front: 'Q3', back: 'A3');

    final res = await run([a.id, b.id, a.id, 'card-missing']);
    expect(res.payload['status'], 'pending_user_confirmation');
    expect(res.payload['to_delete_count'], 2);
    expect(res.payload['missing_ids'], ['card-missing']);
    final pending = res.pendingAction!;
    expect(pending.previewLabel, '待删除闪卡');
    expect(pending.previewMarkdown, allOf(contains(a.id), contains('A1'), contains('t1')));
    expect(pending.description, contains('本机学习库'), reason: '未绑定账号时不应声称会同步');

    // 未确认前不删除
    expect(repo.cards(deckId: deck.id).length, 3);
    expect(deleteOps(acc.learnDb, a.id), 0);

    pending.execute(acc.ref);
    expect(repo.cards(deckId: deck.id).map((c) => c.id), [keep.id]);
    expect(repo.card(a.id), isNull);
    expect(acc.learnDb.getRecord('card', a.id, includeDeleted: true)?['deleted'], 1);
    expect(deleteOps(acc.learnDb, a.id), 1);
    expect(deleteOps(acc.learnDb, b.id), 1);
    expect(deleteOps(acc.learnDb, keep.id), 0);
  });

  test('ID 按原值精确匹配，带首尾空格的不同 ID 不会误删', () async {
    final repo = acc.container.read(deckRepositoryProvider);
    final deck = repo.createDeck('导入');
    final plain = repo.saveCard(id: 'card-1', deckId: deck.id, front: 'Q', back: 'A');
    final spaced = repo.saveCard(id: ' card-1 ', deckId: deck.id, front: 'Q', back: 'B');

    final res = await run([spaced.id]);
    expect(res.payload['to_delete_count'], 1);
    res.pendingAction!.execute(acc.ref);
    expect(repo.card(plain.id), isNotNull);
    expect(repo.card(spaced.id), isNull);
  });

  test('确认前任一卡片变化（编辑正反面/标签/卡组或被删除）时整批拒绝', () async {
    final repo = acc.container.read(deckRepositoryProvider);
    final deck = repo.createDeck('DL');
    final other = repo.createDeck('其他');

    final mutations = <String, void Function(String id)>{
      '正面': (id) => repo.saveCard(id: id, deckId: deck.id, front: 'Q 改', back: 'A'),
      '背面': (id) => repo.saveCard(id: id, deckId: deck.id, front: 'Q', back: 'A 改'),
      '标签': (id) => repo.saveCard(id: id, deckId: deck.id, front: 'Q', back: 'A', tags: ['x']),
      '卡组': (id) => repo.saveCard(id: id, deckId: other.id, front: 'Q', back: 'A'),
      '已删除': (id) => repo.deleteCards([id]),
    };
    for (final MapEntry(key: label, value: mutate) in mutations.entries) {
      final a = repo.saveCard(deckId: deck.id, front: 'Q-$label', back: 'A');
      final b = repo.saveCard(deckId: deck.id, front: 'Q', back: 'A');
      final pending = (await run([a.id, b.id], id: label)).pendingAction!;
      // 改动排在后面的卡：若实现退化为逐张校验逐张删除，前面的卡会被误删。
      mutate(b.id);
      expect(() => pending.execute(acc.ref), throwsA(isA<LearningRuleException>()), reason: label);
      expect(repo.card(a.id), isNotNull, reason: '$label：其余卡片应保留');
      expect(deleteOps(acc.learnDb, a.id), 0, reason: '$label：其余卡片不应登记删除');
    }
  });

  test('确认前切换账号（两个账号存在相同 ID）时拒绝执行，两边数据均不变', () async {
    final other = _newAccount();
    final repoA = acc.container.read(deckRepositoryProvider);
    final repoB = other.container.read(deckRepositoryProvider);
    repoA.createDeck('同名', id: 'deck-same');
    repoB.createDeck('同名', id: 'deck-same');
    repoA.saveCard(id: 'card-same', deckId: 'deck-same', front: 'Q', back: 'A');
    // 让 B 账号的卡片快照与 A 完全一致（含 created_at），确保只有账号身份校验能拦住。
    other.learnDb.upsertRecord('card', {...acc.learnDb.getRecord('card', 'card-same')!});
    expect(repoB.card('card-same')!.sameContent(repoA.card('card-same')!), isTrue);

    final pending = (await run(['card-same'])).pendingAction!;
    expect(
      () => pending.execute(other.ref),
      throwsA(isA<LearningRuleException>().having((e) => e.message, 'message', contains('账号已切换'))),
    );
    expect(repoA.card('card-same'), isNotNull);
    expect(repoB.card('card-same'), isNotNull);
    expect(deleteOps(acc.learnDb, 'card-same'), 0);
    expect(deleteOps(other.learnDb, 'card-same'), 0);
  });

  test('恰好 50 张（含重复去重后 50 张）可生成确认卡片，51 张拒绝', () async {
    final repo = acc.container.read(deckRepositoryProvider);
    final deck = repo.createDeck('批量');
    final ids = [for (var i = 0; i < 51; i++) repo.saveCard(deckId: deck.id, front: 'Q$i', back: 'A$i').id];

    final exact = await run(ids.take(50).toList());
    expect(exact.payload['status'], 'pending_user_confirmation');
    expect(exact.payload['to_delete_count'], 50);

    final deduped = await run([...ids.take(50), ids.first, ids[1]]);
    expect(deduped.payload['status'], 'pending_user_confirmation');
    expect(deduped.payload['to_delete_count'], 50);

    final tooMany = await run(ids);
    expect(tooMany.payload['status'], 'error');
    expect(tooMany.event?.isError, isTrue);
  });

  test('复习进行中删除当前卡片：自动切到下一张；全部删除则结束本轮', () async {
    final repo = acc.container.read(deckRepositoryProvider);
    final deck = repo.createDeck('复习');
    for (var i = 0; i < 3; i++) {
      repo.saveCard(deckId: deck.id, front: 'Q$i', back: 'A$i');
    }
    final review = acc.container.read(reviewControllerProvider.notifier);
    review.start(deckId: deck.id, includeDeckNew: true);
    var st = acc.container.read(reviewControllerProvider);
    expect(st.queue.length, 3);
    final current = st.currentCard!.id;

    (await run([current])).pendingAction!.execute(acc.ref);
    st = acc.container.read(reviewControllerProvider);
    expect(st.queue, isNot(contains(current)));
    expect(st.queue.length, 2);
    expect(st.currentCard?.id, st.queue.first);
    expect(st.finished, isFalse);

    (await run(List<String>.of(st.queue), id: 'all')).pendingAction!.execute(acc.ref);
    st = acc.container.read(reviewControllerProvider);
    expect(st.finished, isTrue);
    expect(st.currentCard, isNull);
  });

  test('复习中队首后一张已被同步删除时，删除当前卡会跳过失效卡，评分不卡死', () async {
    final repo = acc.container.read(deckRepositoryProvider);
    final deck = repo.createDeck('同步');
    for (var i = 0; i < 3; i++) {
      repo.saveCard(deckId: deck.id, front: 'Q$i', back: 'A$i');
    }
    final review = acc.container.read(reviewControllerProvider.notifier);
    review.start(deckId: deck.id, includeDeckNew: true);
    var st = acc.container.read(reviewControllerProvider);
    final [a, b, c] = st.queue;

    // 模拟另一设备删除 B 后同步到本机（不经过 ReviewController）
    repo.deleteCards([b]);
    (await run([a])).pendingAction!.execute(acc.ref);

    st = acc.container.read(reviewControllerProvider);
    expect(st.queue, [c]);
    expect(st.currentCard?.id, c);
    review.reveal();
    review.submit(Rating.familiar, token: acc.container.read(reviewControllerProvider).currentActionToken);
    expect(acc.container.read(reviewControllerProvider).completedCount, 1);
  });

  test('参数非法时返回错误', () async {
    expect((await run(<String>[])).payload['status'], 'error');
    expect((await run('not-a-list')).payload['status'], 'error');
    expect((await run(['   '])).payload['status'], 'error');
    expect((await run(['card-nope'])).payload['status'], 'error');
  });
}
