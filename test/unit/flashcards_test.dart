import 'dart:convert';
import 'dart:io';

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
  test('排程器与旧 DefaultReviewScheduler 对同一组输入输出一致（设备 +08:00 下生成的对照向量）', () {
    final golden = jsonDecode(File('test/fixtures/flashcards/scheduler_golden.json').readAsStringSync()) as Map;
    const s = ReviewScheduler();
    var steps = 0;
    for (final c in golden['cases'] as List) {
      CardReviewState? st;
      for (final step in c['steps'] as List) {
        final now = DateTime.fromMillisecondsSinceEpoch(step['nowMs'] as int, isUtc: true);
        final rating = step['rating'] == 'remembered' ? Rating.remembered : Rating.forgot;
        final d = s.applyRating(cardId: c['cardId'] as String, currentState: st, rating: rating, now: now);
        st = d.nextState;
        final exp = step['state'] as Map;
        final where = '${c['cardId']} @ ${step['nowMs']}';
        expect(phaseDbValue(d.phaseBefore), step['phase'], reason: where);
        expect(d.newStreak, step['newStreak'], reason: where);
        expect(d.newLearningRemaining, step['newLearningRemaining'], reason: where);
        expect(d.scheduledDueAtMs, step['scheduledDueAtMs'], reason: where);
        expect(d.reinsertInSession, step['reinsert'], reason: where);
        expect(st.toRow(), {
          'streak': exp['streak'],
          'interval_days': exp['intervalDays'],
          'due_at_ms': exp['dueAtMs'],
          'learning_remaining': exp['learningRemaining'],
          'learning_day_key': exp['learningDayKey'],
          'last_reviewed_at_ms': exp['lastReviewedAtMs'],
          'total_reviews': exp['totalReviews'],
          'lapse_count': exp['lapseCount'],
        }, reason: where);
        steps++;
      }
    }
    expect(steps, 1000);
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

    test('答题幂等：同一操作标记重复提交只计一次，并登记一条答题同步操作', () {
      final c = decks.saveCard(deckId: kDailyDeckId, front: 'Q', back: 'A', source: 'daily', batchDayKey: 20261208);
      final sid = reviews.startSession();
      final r1 = reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: 't1', rating: Rating.remembered);
      final r2 = reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: 't1', rating: Rating.remembered);
      expect(r1.duplicate, isFalse);
      expect(r2.duplicate, isTrue);
      expect(reviews.state(c.id)!.learningRemaining, 3);
      expect(reviews.history(cardId: c.id).length, 1);
      final ops = db.outbox().where((o) => o.kind == 'review').toList();
      expect(ops.length, 1);
      expect(ops.single.payload['card_id'], c.id);
      expect((ops.single.payload['state'] as Map)['learning_remaining'], 3);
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
          learningRemaining: 0, learningDayKey: null, lastReviewedAtMs: 0, totalReviews: 4, lapseCount: 0,
        ).toRow(),
      });
      var st = reviews.todayStats();
      expect([st.batchReady, st.newTotal, st.newLearned, st.extraTotal, st.oldDue], [true, 2, 0, 1, 1]);
      expect(st.flashcardTodoDone(postponedToday: false), isFalse);
      expect(reviews.buildQueue().first, old.id);

      final sid = reviews.startSession();
      reviews.submitRating(sessionId: sid, cardId: old.id, actionToken: 'o1', rating: Rating.remembered);
      for (final c in daily) {
        for (var i = 0; i < 4; i++) {
          reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: '${c.id}-$i', rating: Rating.remembered);
        }
      }
      st = reviews.todayStats();
      expect(st.newLearned, 2);
      expect(st.oldDue, 0);
      expect(st.flashcardTodoDone(postponedToday: false), isTrue);
    });

    test('复习排程按上海学习日：03:59 与 04:00 两侧', () {
      final c = decks.saveCard(deckId: 'd', front: 'Q', back: 'A');
      final sid = reviews.startSession();
      now = sh(2026, 12, 9, 3, 59);
      reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: 'a', rating: Rating.remembered);
      expect(reviews.state(c.id)!.learningDayKey, 20261208);
      now = sh(2026, 12, 9, 4, 0);
      reviews.submitRating(sessionId: sid, cardId: c.id, actionToken: 'b', rating: Rating.remembered);
      // 跨换日点：回到 4 次后再记一次
      expect(reviews.state(c.id)!.learningRemaining, 3);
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
      // 后续答题按上海学习日排程
      final repo = ReviewRepository(db, now: () => sh(2026, 12, 8, 20));
      repo.submitRating(sessionId: 's1', cardId: 'c2', actionToken: 'n1', rating: Rating.remembered);
      expect(repo.state('c2')!.learningRemaining, 1);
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
