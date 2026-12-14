import 'dart:convert';

import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/core/learning_day.dart';
import 'package:flstudy/features/flashcards/backup_import.dart';
import 'package:flstudy/features/flashcards/deck_repository.dart';
import 'package:flstudy/features/flashcards/models.dart';
import 'package:flstudy/features/flashcards/review_repository.dart';
import 'package:flstudy/features/flashcards/review_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

DateTime sh(int y, int m, int d, [int h = 0, int min = 0]) =>
    DateTime.utc(y, m, d, h, min).subtract(const Duration(hours: 8));

Map<String, Object?> backupDoc({String front = 'ArrayList?', List<Map<String, Object?>>? extraLogs}) => {
      'format': 'mc00flash-backup',
      'version': 1,
      'exportedAtMs': 1765000000000,
      'deviceUtcOffsetMinutes': -300,
      'decks': [
        {'id': 'd1', 'name': 'Java', 'description': '', 'sortOrder': 0, 'createdAtMs': 1, 'updatedAtMs': 2},
      ],
      'cards': [
        {
          'id': 'c1', 'deckId': 'd1', 'front': front, 'back': '动态数组', 'tagsJson': '["集合","0012"]',
          'frontNorm': 'arraylist?', 'sortOrder': 0, 'createdAtMs': 3, 'updatedAtMs': 4,
        },
        {
          'id': 'c2', 'deckId': 'd1', 'front': 'HashMap', 'back': '哈希表', 'tagsJson': '[]',
          'frontNorm': 'hashmap', 'sortOrder': 1, 'createdAtMs': 3, 'updatedAtMs': 4,
        },
      ],
      'reviewStates': [
        {
          'cardId': 'c1', 'streak': 2, 'intervalDays': 3, 'dueAtMs': 1765000000000, 'learningRemaining': 0,
          'learningDayKey': null, 'lastReviewedAtMs': 1764700000000, 'totalReviews': 6, 'lapseCount': 0,
        },
        {
          // 纽约设备（UTC-5）按本地 04:00 计算：三次答题都在 12-07 学习日，剩 1 次
          'cardId': 'c2', 'streak': 0, 'intervalDays': 0, 'dueAtMs': 1765000000000, 'learningRemaining': 1,
          'learningDayKey': 20261207, 'lastReviewedAtMs': DateTime.utc(2026, 12, 8, 8, 30).millisecondsSinceEpoch,
          'totalReviews': 3, 'lapseCount': 0,
        },
      ],
      'sessions': [
        {
          'id': 's1', 'scopeType': 'deck', 'deckId': 'd1', 'queueJson': '[]', 'stepSequence': 0, 'isRevealed': 0,
          'status': 'active', 'logicalDayKey': 20261207, 'startedAtMs': 5, 'updatedAtMs': 6,
        },
      ],
      'logs': [
        for (final (i, at) in [
          DateTime.utc(2026, 12, 7, 19, 30), // 上海 12-08 03:30 → 学习日 12-07
          DateTime.utc(2026, 12, 7, 23, 0), // 上海 12-08 07:00 → 学习日 12-08
          DateTime.utc(2026, 12, 8, 8, 30), // 上海 12-08 16:30 → 学习日 12-08
        ].indexed)
          {
            'id': 'l$i', 'sessionId': 's1', 'cardId': 'c2', 'actionToken': 'tok-$i', 'rating': 'remembered',
            'phase': i == 0 ? 'new' : 'learning', 'prevStreak': 0, 'newStreak': 0, 'prevLearningRemaining': 4 - i,
            'newLearningRemaining': 3 - i, 'scheduledDueAtMs': null, 'isPractice': false,
            'reviewedAtMs': at.millisecondsSinceEpoch,
          },
        ...?extraLogs,
      ],
    };

void main() {
  group('FSRS-5 排程器', () {
    const scheduler = ReviewScheduler();

    test('新卡三档评分：熟悉直接毕业，模糊/忘记进入本轮巩固并区分初始稳定性', () {
      final t0 = sh(2026, 12, 8, 10);
      final previews = scheduler.previewRatings(cardId: 'c1', currentState: null, now: t0);

      final forgot = previews[Rating.forgot]!;
      final fuzzy = previews[Rating.fuzzy]!;
      final familiar = previews[Rating.familiar]!;

      // 忘记：进入 Learning step 0（1分钟后本轮重学）
      expect(forgot.phaseBefore, ReviewPhase.newCard);
      expect(forgot.reinsertInSession, isTrue);
      expect(forgot.interval, const Duration(minutes: 1));
      expect(forgot.nextState.fsrsState, FsrsState.learning.code);
      expect(forgot.nextState.fsrsStep, 0);
      expect(forgot.nextState.learningRemaining, 2);

      // 模糊：进入 Learning step 1（10分钟后本轮巩固 1 次）
      expect(fuzzy.reinsertInSession, isTrue);
      expect(fuzzy.interval, const Duration(minutes: 10));
      expect(fuzzy.nextState.fsrsState, FsrsState.learning.code);
      expect(fuzzy.nextState.fsrsStep, 1);
      expect(fuzzy.nextState.learningRemaining, 1);

      // 熟悉：直接毕业进入 Review（约 3 天后，对齐上海 04:00）
      expect(familiar.reinsertInSession, isFalse);
      expect(familiar.nextState.fsrsState, FsrsState.review.code);
      expect(familiar.nextState.learningRemaining, 0);
      expect(familiar.nextState.intervalDays, 3);
      expect(familiar.nextState.dueAtMs, learningDueAtMs(t0, 3));

      // 稳定性单调递增：忘记 < 模糊 < 熟悉；难度单调递减：忘记 > 模糊 > 熟悉
      expect(forgot.nextStability, lessThan(fuzzy.nextStability));
      expect(fuzzy.nextStability, lessThan(familiar.nextStability));
      expect(forgot.nextDifficulty, greaterThan(fuzzy.nextDifficulty));
      expect(fuzzy.nextDifficulty, greaterThan(familiar.nextDifficulty));
    });

    test('学习中巩固路径：新卡模糊后点熟悉一次毕业；新卡忘记后需两次熟悉毕业', () {
      var t = sh(2026, 12, 8, 10);

      // 路径 A：新卡 -> 模糊 -> 熟悉（毕业）
      var d = scheduler.applyRating(cardId: 'c1', currentState: null, rating: Rating.fuzzy, now: t);
      expect(d.reinsertInSession, isTrue);
      t = t.add(const Duration(minutes: 10));
      d = scheduler.applyRating(cardId: 'c1', currentState: d.nextState, rating: Rating.familiar, now: t);
      expect(d.reinsertInSession, isFalse);
      expect(d.nextState.fsrsState, FsrsState.review.code);
      expect(d.nextState.intervalDays, greaterThanOrEqualTo(1));

      // 路径 B：新卡 -> 忘记 -> 熟悉(进入step1) -> 熟悉(毕业)
      var st = scheduler.applyRating(cardId: 'c2', currentState: null, rating: Rating.forgot, now: t).nextState;
      t = t.add(const Duration(minutes: 2));
      d = scheduler.applyRating(cardId: 'c2', currentState: st, rating: Rating.familiar, now: t);
      expect(d.reinsertInSession, isTrue);
      expect(d.nextState.fsrsStep, 1);
      t = t.add(const Duration(minutes: 10));
      d = scheduler.applyRating(cardId: 'c2', currentState: d.nextState, rating: Rating.familiar, now: t);
      expect(d.reinsertInSession, isFalse);
      expect(d.nextState.fsrsState, FsrsState.review.code);
    });

    test('间隔复习阶段：熟悉间隔大于模糊且持续增长，忘记计入遗忘并进入重学', () {
      var t = sh(2026, 12, 8, 10);
      // 初始毕业（约 3 天）
      var st = scheduler.applyRating(cardId: 'c1', currentState: null, rating: Rating.familiar, now: t).nextState;
      final firstDays = st.intervalDays;

      // 到期后复习预览：熟悉间隔 > 模糊间隔
      t = DateTime.fromMillisecondsSinceEpoch(st.dueAtMs, isUtc: true).add(const Duration(hours: 4));
      final p = scheduler.previewRatings(cardId: 'c1', currentState: st, now: t);
      expect(p[Rating.familiar]!.nextState.intervalDays, greaterThan(p[Rating.fuzzy]!.nextState.intervalDays));
      expect(p[Rating.familiar]!.nextState.intervalDays, greaterThan(firstDays));

      // 点熟悉推进到更长间隔
      st = p[Rating.familiar]!.nextState;
      expect(st.streak, 2);
      final sBeforeForget = st.fsrsStability!;
      final dBeforeForget = st.fsrsDifficulty!;

      // 下一次到期却忘记：lapseCount+1、稳定性下降、难度升高、进入 relearning
      t = DateTime.fromMillisecondsSinceEpoch(st.dueAtMs, isUtc: true).add(const Duration(hours: 6));
      final forgot = scheduler.applyRating(cardId: 'c1', currentState: st, rating: Rating.forgot, now: t);
      expect(forgot.phaseBefore, ReviewPhase.review);
      expect(forgot.reinsertInSession, isTrue);
      expect(forgot.nextState.fsrsState, FsrsState.relearning.code);
      expect(forgot.nextState.lapseCount, 1);
      expect(forgot.nextState.streak, 0);
      expect(forgot.nextStability, lessThan(sBeforeForget));
      expect(forgot.nextDifficulty, greaterThan(dBeforeForget));

      // 重学巩固点熟悉后回到 review
      t = t.add(const Duration(minutes: 6));
      final recovered = scheduler.applyRating(cardId: 'c1', currentState: forgot.nextState, rating: Rating.familiar, now: t);
      expect(recovered.phaseBefore, ReviewPhase.relearning);
      expect(recovered.reinsertInSession, isFalse);
      expect(recovered.nextState.fsrsState, FsrsState.review.code);
      expect(recovered.nextState.intervalDays, greaterThanOrEqualTo(1));
    });

    test('旧版无 FSRS 字段状态可无损平滑迁移并继续排程', () {
      final t = sh(2026, 12, 15, 10);
      final legacy = CardReviewState(
        cardId: 'legacy-1',
        streak: 3,
        intervalDays: 7,
        dueAtMs: sh(2026, 12, 15, 4).millisecondsSinceEpoch,
        learningRemaining: 0,
        learningDayKey: null,
        lastReviewedAtMs: sh(2026, 12, 8, 10).millisecondsSinceEpoch,
        totalReviews: 7,
        lapseCount: 1,
      );
      expect(legacy.hasFsrsData, isFalse);
      final d = scheduler.applyRating(cardId: 'legacy-1', currentState: legacy, rating: Rating.familiar, now: t);
      expect(d.nextState.hasFsrsData, isTrue);
      expect(d.nextState.fsrsState, FsrsState.review.code);
      expect(d.nextState.intervalDays, greaterThan(7));
      expect(d.nextState.totalReviews, 8);
    });

    test('间隔预览文案格式化清晰', () {
      expect(formatIntervalPreview(const Duration(minutes: 1), reinsertInSession: true), '1 分钟 · 本轮重学');
      expect(formatIntervalPreview(const Duration(minutes: 10), reinsertInSession: true), '10 分钟 · 本轮巩固');
      expect(formatIntervalPreview(const Duration(days: 1), reinsertInSession: false), '1 天后');
      expect(formatIntervalPreview(const Duration(days: 12), reinsertInSession: false), '12 天后');
      expect(formatIntervalPreview(const Duration(days: 45), reinsertInSession: false), '1.5 个月后');
    });
  });

  group('复习仓库', () {
    late LearningDatabase db;
    late DateTime now;
    late DeckRepository decks;
    late ReviewRepository reviews;

    setUp(() {
      db = LearningDatabase.inMemory();
      now = sh(2026, 12, 8, 9);
      decks = DeckRepository(db, now: () => now);
      reviews = ReviewRepository(db, now: () => now);
      decks.ensureDeck(kDailyDeckId, 'AI 每日新卡');
    });
    tearDown(() => db.close());

    test('答题幂等：同一操作标记重复提交只计一次，本地落盘并登记含 FSRS 字段的同步操作', () {
      final c = decks.saveCard(deckId: kDailyDeckId, front: 'Q', back: 'A', source: 'daily', batchDayKey: 20261208);
      final sid = reviews.startSession();
      final r1 = reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: 't1', rating: Rating.fuzzy);
      final r2 = reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: 't1', rating: Rating.fuzzy);
      expect(r1.duplicate, isFalse);
      expect(r2.duplicate, isTrue);
      final st = reviews.state(c.id)!;
      expect(st.hasFsrsData, isTrue);
      expect(st.fsrsState, FsrsState.learning.code);
      expect(st.learningRemaining, 1);
      expect(reviews.history(cardId: c.id).length, 1);

      final ops = db.outbox().where((o) => o.kind == 'review').toList();
      expect(ops.length, 1);
      expect(ops.single.payload['card_id'], c.id);
      expect(ops.single.payload['rating'], 'fuzzy');
      final syncState = ops.single.payload['state'] as Map;
      expect(syncState['fsrs_state'], FsrsState.learning.code);
      expect(syncState['fsrs_stability'], isNotNull);
      expect(syncState['fsrs_difficulty'], isNotNull);
    });

    test('今日统计与闪卡 Todo 自动勾选：新卡学完且到期旧卡清零', () {
      db.upsertRecord('card_batch', {
        'id': ReviewRepository.batchId(20261208), 'day_key': 20261208, 'card_ids_json': '[]',
        'status': 'ready', 'created_at': 0,
      });
      final daily = [
        for (var i = 0; i < 2; i++)
          decks.saveCard(deckId: kDailyDeckId, front: 'Q$i', back: 'A', source: 'daily', batchDayKey: 20261208),
      ];
      decks.saveCard(deckId: kReviewDeckId, front: 'X', back: 'Y', source: 'code_review', batchDayKey: 20261208);
      final old = decks.saveCard(deckId: 'd', front: 'old', back: 'o');
      db.upsertRecord('review_state', {
        'id': old.id, ...CardReviewState(
          cardId: old.id, streak: 1, intervalDays: 1, dueAtMs: sh(2026, 12, 8, 4).millisecondsSinceEpoch,
          learningRemaining: 0, learningDayKey: null, lastReviewedAtMs: sh(2026, 12, 7, 10).millisecondsSinceEpoch,
          totalReviews: 4, lapseCount: 0,
        ).toRow(),
      });
      var st = reviews.todayStats();
      expect([st.batchReady, st.newTotal, st.newLearned, st.extraTotal, st.oldDue], [true, 2, 0, 1, 1]);
      expect(st.flashcardTodoDone(postponedToday: false), isFalse);
      expect(reviews.buildQueue().first, old.id);

      final sid = reviews.startSession();
      reviews.submitRating(sessionId: sid, cardId: old.id, actionToken: 'o1', rating: Rating.familiar);
      for (final c in daily) {
        reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: '${c.id}-0', rating: Rating.familiar);
      }
      st = reviews.todayStats();
      expect(st.newLearned, 2);
      expect(st.oldDue, 0);
      expect(st.studiedToday, 3);
      expect(st.totalToday(postponedToday: false), 4);
      expect(st.flashcardTodoDone(postponedToday: false), isTrue);
    });

    test('今日已背统计涵盖新背与旧卡复习，按卡片去重并在学习步骤完成前不提前计入', () {
      // 无批次且无卡片时：总计为 0，且无到期旧卡时闪卡 Todo 自动视为完成
      var st = reviews.todayStats();
      expect(st.studiedToday, 0);
      expect(st.totalToday(postponedToday: false), 0);
      expect(st.totalToday(postponedToday: true), 0);
      expect(st.flashcardTodoDone(postponedToday: false), isTrue);

      // 创建 1 张手动新卡 + 1 张到期旧卡（无每日批次）
      final manual = decks.saveCard(deckId: 'd', front: 'M1', back: 'A1');
      final old = decks.saveCard(deckId: 'd', front: 'O1', back: 'A2');
      db.upsertRecord('review_state', {
        'id': old.id,
        ...CardReviewState(
          cardId: old.id,
          streak: 1,
          intervalDays: 1,
          dueAtMs: sh(2026, 12, 8, 4).millisecondsSinceEpoch,
          learningRemaining: 0,
          learningDayKey: null,
          lastReviewedAtMs: sh(2026, 12, 7, 10).millisecondsSinceEpoch,
          totalReviews: 2,
          lapseCount: 0,
        ).toRow(),
      });
      st = reviews.todayStats();
      expect(st.studiedToday, 0);
      expect(st.totalToday(postponedToday: false), 2);
      expect(st.flashcardTodoDone(postponedToday: false), isFalse);

      // 手动新卡首次选「模糊」仍在学习中，不提前计入今日已背
      final sid = reviews.startSession();
      reviews.submitRating(sessionId: sid, cardId: manual.id, actionToken: 'm-fuzzy', rating: Rating.fuzzy);
      st = reviews.todayStats();
      expect(st.studiedToday, 0);
      expect(st.totalToday(postponedToday: false), 2);
      expect(st.flashcardTodoDone(postponedToday: false), isFalse);

      // 再次选「熟悉」完成学习步骤后，同一张卡只计 1 张
      reviews.submitRating(sessionId: sid, cardId: manual.id, actionToken: 'm-ok', rating: Rating.familiar);
      st = reviews.todayStats();
      expect(st.studiedToday, 1);
      expect(st.totalToday(postponedToday: false), 2);

      // 复习完到期旧卡后，今日已背增至 2 / 2（即便推迟当天也正常计入）
      reviews.submitRating(sessionId: sid, cardId: old.id, actionToken: 'o-ok', rating: Rating.familiar);
      st = reviews.todayStats();
      expect(st.studiedToday, 2);
      expect(st.oldDue, 0);
      expect(st.totalToday(postponedToday: false), 2);
      expect(st.totalToday(postponedToday: true), 2);
      expect(st.flashcardTodoDone(postponedToday: false), isTrue);

      // 跨到次日 04:00 新学习日后，昨日记录不计入新一天今日已背
      now = sh(2026, 12, 9, 4, 0);
      expect(reviews.todayStats().studiedToday, 0);
    });

    test('手动新建闪卡立即可进入今日复习队列，无需等待半夜出卡', () {
      decks.createDeck('随手记', id: 'd-manual');
      final m = decks.saveCard(deckId: 'd-manual', front: 'Kotlin 协程挂起与阻塞区别？', back: '挂起不占用线程，阻塞会占用线程');
      final statsBefore = reviews.todayStats();
      expect(statsBefore.manualNew, 1);
      // 未生成今日 AI 批次时，全局 buildQueue 也立刻包含手动新建卡
      final q = reviews.buildQueue();
      expect(q, contains(m.id));
      // 熟悉毕业后不再计入待学自建卡
      final sid = reviews.startSession();
      reviews.submitRating(sessionId: sid, cardId: m.id, actionToken: 'm1', rating: Rating.familiar);
      expect(reviews.todayStats().manualNew, 0);
      expect(reviews.buildQueue(), isNot(contains(m.id)));
    });

    test('复习排程按上海学习日：03:59 与 04:00 两侧', () {
      final c = decks.saveCard(deckId: 'd', front: 'Q', back: 'A');
      final sid = reviews.startSession();
      now = sh(2026, 12, 9, 3, 59);
      reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: 'a', rating: Rating.forgot);
      expect(reviews.state(c.id)!.learningDayKey, 20261208);
      now = sh(2026, 12, 9, 4, 0);
      reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: 'b', rating: Rating.fuzzy);
      expect(reviews.state(c.id)!.learningDayKey, 20261209);
    });
  });

  group('旧库备份导入', () {
    late LearningDatabase db;
    setUp(() => db = LearningDatabase.inMemory());
    tearDown(() => db.close());

    test('预览数量、导入后逐条核对排程与历史，非东八区备份按上海学习日重算', () {
      final plan = planBackupImport(db, jsonEncode(backupDoc()));
      expect(plan.counts, {'decks': 1, 'cards': 2, 'reviewStates': 2, 'sessions': 1, 'logs': 3});
      expect(plan.newRecords, 9);
      expect(plan.recomputedLearningKeys, 1);
      final res = commitBackupImport(db, plan);
      expect(res.inserted, 9);

      final c1 = db.getRecord('card', 'c1')!;
      expect(c1['tags_json'], '["集合","0012"]');
      expect(decodeTags(c1['tags_json'] as String), ['集合', '0012']);
      expect(db.getRecord('review_state', 'c1')!['due_at_ms'], 1765000000000);
      final c2 = db.getRecord('review_state', 'c2')!;
      expect(c2['learning_day_key'], 20261208);
      expect(c2['learning_remaining'], 2);
      expect(c2['due_at_ms'], 1765000000000);
      expect(db.getRecord('review_log', 'l1')!['action_token'], 'tok-1');
      expect(db.getRecord('review_session', 's1')!['status'], 'imported');
      // 导入的记录全部登记为待同步
      expect(db.outbox().length, 9);
      // 后续答题按 FSRS 排程并自动迁移旧状态
      final repo = ReviewRepository(db, now: () => sh(2026, 12, 8, 20));
      repo.submitRating(sessionId: 's1', cardId: 'c2', actionToken: 'n1', rating: Rating.familiar);
      final migrated = repo.state('c2')!;
      expect(migrated.hasFsrsData, isTrue);
      expect(migrated.learningRemaining, 1);
    });

    test('重复导入跳过，同 ID 不同内容登记冲突并保留本机数据', () {
      commitBackupImport(db, planBackupImport(db, jsonEncode(backupDoc())));
      final again = planBackupImport(db, jsonEncode(backupDoc()));
      expect(again.newRecords, 0);
      expect(again.duplicates, 9);
      final changed = planBackupImport(db, jsonEncode(backupDoc(front: 'ArrayList（改）')));
      expect(changed.conflicts.single.id, 'c1');
      final r = commitBackupImport(db, changed);
      expect(r.conflicts, 1);
      expect(db.getRecord('card', 'c1')!['front'], 'ArrayList?');
      expect(db.conflicts().single['source'], 'import');
    });

    test('格式错误：非 JSON、版本不符、悬空引用、重复 ID', () {
      expect(() => planBackupImport(db, '{oops'), throwsA(isA<BackupFormatException>()));
      expect(() => planBackupImport(db, jsonEncode({...backupDoc(), 'version': 9})),
          throwsA(isA<BackupFormatException>()));
      final bad = jsonDecode(jsonEncode(backupDoc())) as Map<String, dynamic>;
      (bad['cards'] as List).add({...(bad['cards'] as List).first as Map, 'deckId': 'nope'});
      try {
        planBackupImport(db, jsonEncode(bad));
        fail('应失败');
      } on BackupFormatException catch (e) {
        expect(e.errors.join('\n'), contains('重复 ID：c1'));
        expect(e.errors.join('\n'), contains('不存在的卡组：nope'));
      }
    });

    test('事务中途失败整体回滚', () {
      final plan = planBackupImport(db, jsonEncode(backupDoc()));
      // 本机已有同 actionToken、不同 ID 的历史，插入时触发唯一约束
      db.db.execute("INSERT INTO review_log(id, action_token, server_version, deleted) VALUES('other', 'tok-2', 0, 0)");
      expect(() => commitBackupImport(db, plan), throwsA(anything));
      expect(db.getRecord('deck', 'd1'), isNull);
      expect(db.getRecord('card', 'c1'), isNull);
      expect(db.outboxCount(), 0);
      expect(learningDayKey(sh(2026, 12, 8, 4)), 20261208);
    });
  });
}
