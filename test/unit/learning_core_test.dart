import 'dart:io';

import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/core/learning_day.dart';
import 'package:flstudy/features/learning/learning_repository.dart';
import 'package:flstudy/features/learning/plan_import.dart';
import 'package:flstudy/features/learning/postpone_rules.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

final samplePlan = File('test/fixtures/sample_plan.md').readAsStringSync();

/// 上海时间 → UTC 时刻。
DateTime sh(int y, int m, int d, [int h = 0, int min = 0, int s = 0]) =>
    DateTime.utc(y, m, d, h, min, s).subtract(const Duration(hours: 8));

void main() {
  group('learning_day 固定 +08:00、04:00 换日', () {
    test('03:59:59 与 04:00:00 两侧', () {
      expect(learningDayKey(sh(2026, 12, 8, 3, 59, 59)), 20261207);
      expect(learningDayKey(sh(2026, 12, 8, 4)), 20261208);
      expect(learningDayStart(sh(2026, 12, 8, 3, 59, 59)), sh(2026, 12, 7, 4));
      expect(learningDayStartOfKey(20261208).toUtc(), DateTime.utc(2026, 12, 7, 20));
    });

    test('与设备时区无关：同一时刻用不同表示得到相同学习日', () {
      final instant = DateTime.utc(2026, 3, 1, 19, 59, 59); // 上海 03-02 03:59:59
      expect(learningDayKey(instant), 20260301);
      expect(learningDayKey(instant.toLocal()), 20260301);
      expect(learningDayKey(DateTime.fromMillisecondsSinceEpoch(instant.millisecondsSinceEpoch)), 20260301);
    });

    test('跨月和闰年的日键运算', () {
      expect(addLearningDays(20240228, 1), 20240229);
      expect(addLearningDays(20241231, 1), 20250101);
      expect(learningDaysBetween(20261201, 20261218), 17);
      expect(learningDueAtMs(sh(2026, 12, 8, 10), 3), sh(2026, 12, 11, 4).millisecondsSinceEpoch);
    });
  });

  group('路线导入', () {
    test('样例路线导入为 168 个连续学习日', () {
      final plan = parsePlanMarkdown(samplePlan);
      expect(plan.totalDays, 168);
      expect(plan.isSample, isTrue);
      expect(plan.title, 'Android 客户端架构成长计划');
      final d1 = plan.dayAt(1)!;
      expect(d1.title, '实现 Java 图像任务管理器');
      expect(d1.phase, '第一阶段 · Java 工程基础');
      expect([for (final t in d1.todos) t.minutes], [5, 10, 10, 25, 10]);
      expect(d1.todos[1].category, TodoCategory.flashcard);
      expect(d1.codingMinutes, 35);
      expect(plan.algorithmDays.length, 48);
      expect(plan.interviewDays.length, 6);
      expect(plan.dayAt(168)!.interview, '综合项目面试');
    });

    test('版本标识按内容生成且稳定', () {
      final lf = samplePlan.replaceAll('\r\n', '\n');
      final a = parsePlanMarkdown(lf);
      final b = parsePlanMarkdown(lf.replaceAll('\n', '\r\n'));
      expect(a.id, b.id);
      expect(a.dayAt(5)!.taskId, b.dayAt(5)!.taskId);
      expect(parsePlanMarkdown('$samplePlan\n<!-- x -->').id, isNot(a.id));
    });

    test('校验错误：编号不连续、缺验收、未知类别、天数不符', () {
      const md = '''
# 测试
## 阶段一
### Day 1 · A
描述
验收：通过
- 写代码 | 10 | 编码
### Day 3 · B
描述
- 背卡 | 10 | 未知类别
''';
      try {
        parsePlanMarkdown(md, expectedDays: kPlanTotalDays);
        fail('应抛出异常');
      } on PlanImportException catch (e) {
        final all = e.errors.join('\n');
        expect(all, contains('不连续'));
        expect(all, contains('Day 3 缺少验收条件'));
        expect(all, contains('未知 Todo 类别'));
        expect(all, contains('应为 168'));
      }
      expect(parsePlanMarkdown(md.replaceAll('Day 3', 'Day 2').replaceAll('未知类别', '闪卡').replaceAll('描述\n- 背', '描述\n验收：好\n- 背')).totalDays, 2);
    });

    for (final days in [7, 30, 168]) {
      test('普通 $days 天路线可导入、推进和完成', () {
        final db = LearningDatabase.inMemory();
        addTearDown(db.close);
        var now = sh(2026, 12, 1, 9);
        final repo = LearningRepository(db, now: () => now);
        final md = StringBuffer('# 自定义路线\n## 第一阶段\n');
        for (var day = 1; day <= days; day++) {
          md.writeln('### Day $day · 核心任务\n练习描述\n验收：完成练习\n- 练习 | 20 | 编码');
        }
        final plan = repo.importPlan(md.toString());
        final start = repo.todayKey;
        repo.selectPlan(plan.id, start);
        expect(plan.totalDays, days);
        expect(repo.progress()!.endDayKey, addLearningDays(start, days - 1));
        for (final day in plan.days) {
          expect(repo.progress()!.actualDay, day.day);
          repo.setTodo(plan.id, day.day, day.todos.single.id, true);
          repo.accept(versionId: plan.id, day: day.day, summary: '通过验收', allTodosDone: true);
          now = now.add(const Duration(days: 1));
        }
        expect(repo.acceptedDays(plan.id), hasLength(days));
        expect(repo.progress()!.finished, isTrue);
      });
    }
  });

  group('进度与推迟规则', () {
    LearningProgress prog({int today = 18, List<int> pp = const [], Set<int>? accepted}) => computeProgress(
          totalDays: 168,
          startDayKey: 20261201,
          todayKey: addLearningDays(20261201, today - 1),
          postponeDayKeys: [for (final d in pp) addLearningDays(20261201, d - 1)],
          acceptedDays: accepted ?? {for (var d = 1; d <= 15; d++) d},
        );

    test('计划 Day 18、实际 Day 16 时落后 2 天', () {
      final pr = prog();
      expect(pr.plannedDay, 18);
      expect(pr.actualDay, 16);
      expect(pr.behindDays, 2);
      expect(pr.displayDay, 16);
      expect(pr.canAccept(16), isTrue);
      expect(pr.canAccept(17), isFalse);
    });

    test('验收后推进；当天已验收不能提前学下一课', () {
      expect(prog(accepted: {for (var d = 1; d <= 16; d++) d}).actualDay, 17);
      final done = prog(accepted: {for (var d = 1; d <= 18; d++) d});
      expect(done.todayDone, isTrue);
      expect(done.actualDay, isNull);
      expect(done.canAccept(19), isFalse);
    });

    test('推迟一天：计划 Day 与落后各减 1，面试和结束日期顺延', () {
      final before = prog();
      final after = prog(pp: [18]);
      expect(after.postponedToday, isTrue);
      expect(after.plannedDay, 17);
      expect(after.behindDays, 1);
      expect(after.daysUntilPlanDay(28), before.daysUntilPlanDay(28) + 1);
      expect(after.endDayKey, addLearningDays(before.endDayKey, 1));
      expect(after.postponesRemaining, 2);
      expect(after.checkPostpone().allowed, isFalse); // 今天已推迟
    });

    test('非连续推迟不耗尽额度；连续 3 天后第 4 天拒绝，中断 1 天后恢复；未来日期不计入', () {
      final nonConsec = prog(today: 20, pp: [5, 9, 12, 25]);
      expect(nonConsec.postponesUsed, 3);
      expect(nonConsec.consecutivePostpones, 0);
      expect(nonConsec.postponesRemaining, 3);
      expect(nonConsec.checkPostpone().allowed, isTrue);

      final consec3 = prog(today: 20, pp: [17, 18, 19, 25]);
      expect(consec3.postponesUsed, 3);
      expect(consec3.consecutivePostpones, 3);
      expect(consec3.postponesRemaining, 0);
      expect(consec3.checkPostpone().allowed, isFalse);
      expect(consec3.checkPostpone().reason, '连续推迟已达 3 天上限');

      final resetNextDay = prog(today: 21, pp: [17, 18, 19]);
      expect(resetNextDay.postponesUsed, 3);
      expect(resetNextDay.consecutivePostpones, 0);
      expect(resetNextDay.postponesRemaining, 3);
      expect(resetNextDay.checkPostpone().allowed, isTrue);
    });

    test('撤销只在当天有效', () {
      expect(canUndoPostpone(postponeDayKey: 20261205, todayKey: 20261205), isTrue);
      expect(canUndoPostpone(postponeDayKey: 20261204, todayKey: 20261205), isFalse);
    });

    test('手动开启下一天（提前学）：必须当日完整验收、未推迟未暂停，且不影响真实开始日', () {
      // 未完整验收（落后 2 天）不可开启下一天
      final behind = prog();
      expect(behind.checkAdvanceNextDay().allowed, isFalse);
      expect(behind.checkAdvanceNextDay().reason, contains('Day 16'));

      // 完整验收 Day 1..18 后，不自动开启 Day 19，但允许手动开启
      final done18 = prog(accepted: {for (var d = 1; d <= 18; d++) d});
      expect(done18.todayDone, isTrue);
      expect(done18.actualDay, isNull);
      expect(done18.checkAdvanceNextDay().allowed, isTrue);
      expect(done18.checkAdvanceNextDay().nextDay, 19);

      // 今日已推迟时不允许开启下一天
      final postponed = prog(pp: [18], accepted: {for (var d = 1; d <= 17; d++) d});
      expect(postponed.postponedToday, isTrue);
      expect(postponed.checkAdvanceNextDay().allowed, isFalse);
      expect(postponed.checkAdvanceNextDay().reason, contains('撤销今日推迟'));

      // 暂停时不允许开启下一天
      final paused = computeProgress(
        totalDays: 168,
        startDayKey: 20261201,
        todayKey: addLearningDays(20261201, 17),
        postponeDayKeys: const [],
        acceptedDays: {for (var d = 1; d <= 18; d++) d},
        pauses: const [(start: 20261218, end: null)],
      );
      expect(paused.checkAdvanceNextDay().allowed, isFalse);

      // 手动提前 1 天后：当日计划变为 Day 19、实际任务变为 Day 19、结束日与面试日同步提前 1 天
      final advanced = computeProgress(
        totalDays: 168,
        startDayKey: 20261201,
        todayKey: addLearningDays(20261201, 17),
        postponeDayKeys: const [],
        acceptedDays: {for (var d = 1; d <= 18; d++) d},
        advanceDays: 1,
      );
      expect(advanced.startDayKey, 20261201);
      expect(advanced.plannedDay, 19);
      expect(advanced.actualDay, 19);
      expect(advanced.todayDone, isFalse);
      expect(advanced.endDayKey, addLearningDays(done18.endDayKey, -1));
      expect(advanced.daysUntilPlanDay(28), done18.daysUntilPlanDay(28) - 1);
      // Day 19 尚未验收，再次检查不可开启下一天
      expect(advanced.checkAdvanceNextDay().allowed, isFalse);

      // 次日（04:00 换日）自然顺推至 Day 20，不会要求每天重新手动开启
      final nextDay = computeProgress(
        totalDays: 168,
        startDayKey: 20261201,
        todayKey: addLearningDays(20261201, 18),
        postponeDayKeys: const [],
        acceptedDays: {for (var d = 1; d <= 19; d++) d},
        advanceDays: 1,
      );
      expect(nextDay.plannedDay, 20);
      expect(nextDay.actualDay, 20);
      expect(nextDay.behindDays, 0);
    });
  });

  group('学习仓库', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('learning_repo_'));
    tearDown(() {
      try {
        tmp.deleteSync(recursive: true);
      } catch (_) {}
    });

    test('导入、勾选、验收、推迟、撤销与重启恢复', () {
      var now = sh(2026, 12, 3, 10); // 开始日 12-01，今天是 Day 3
      final path = p.join(tmp.path, 'learning.db');
      var db = LearningDatabase.open(path);
      var repo = LearningRepository(db, now: () => now);
      final plan = repo.importPlan(samplePlan);
      expect(repo.importPlan(samplePlan).id, plan.id); // 重复导入复用
      repo.selectPlan(plan.id, 20261201);
      expect(repo.progress()!.actualDay, 1);
      expect(repo.progress()!.behindDays, 2);

      expect(() => repo.setTodo(plan.id, 4, plan.dayAt(4)!.todos.first.id, true), throwsA(isA<LearningRuleException>()));
      for (final t in plan.dayAt(1)!.todos) {
        repo.setTodo(plan.id, 1, t.id, true);
      }
      repo.setTodo(plan.id, 1, plan.dayAt(1)!.todos.first.id, false);
      repo.setTodo(plan.id, 1, plan.dayAt(1)!.todos.first.id, true);
      expect(repo.todoStates(plan.id, 1).values.every((v) => v), isTrue);
      expect(() => repo.accept(versionId: plan.id, day: 2, summary: 'x', allTodosDone: true),
          throwsA(isA<LearningRuleException>()));
      expect(() => repo.accept(versionId: plan.id, day: 1, summary: ' ', allTodosDone: true),
          throwsA(isA<LearningRuleException>()));
      repo.accept(versionId: plan.id, day: 1, summary: '完成 ImageTask', allTodosDone: true);
      expect(repo.progress()!.actualDay, 2);

      repo.postponeToday();
      expect(repo.progress()!.plannedDay, 2);
      expect(() => repo.postponeToday(), throwsA(isA<LearningRuleException>()));
      repo.undoPostpone();
      expect(repo.progress()!.postponesRemaining, 3);
      repo.postponeToday();

      // 待同步队列：同一记录未发送的修改合并
      final todoOps = db.outbox().where((o) => o.entity == 'todo_state').toList();
      expect(todoOps.length, plan.dayAt(1)!.todos.length);

      db.close();
      db = LearningDatabase.open(path);
      repo = LearningRepository(db, now: () => now);
      expect(repo.progress()!.postponedToday, isTrue);
      expect(repo.progress()!.actualDay, 2);

      // 换日后不能撤销昨天的推迟
      now = sh(2026, 12, 4, 4);
      expect(() => repo.undoPostpone(), throwsA(isA<LearningRuleException>()));
      expect(repo.progress()!.postponesUsed, 1);
      db.close();
    });

    test('事务中途失败整体回滚', () {
      final db = LearningDatabase.inMemory();
      expect(
        () => db.transaction(() {
          db.upsertRecord('deck', {'id': 'd1', 'name': 'A', 'description': '', 'sort_order': 0, 'created_at': 1});
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(db.getRecord('deck', 'd1'), isNull);
      expect(db.outboxCount(), 0);
      db.close();
    });

    test('手动开启下一天：验收前拒绝、验收后不自动开启、手动开启并支持重启与暂停保留', () {
      var now = sh(2026, 12, 1, 10);
      final path = p.join(tmp.path, 'advance.db');
      var db = LearningDatabase.open(path);
      var repo = LearningRepository(db, now: () => now);
      final plan = repo.importPlan(samplePlan);
      repo.selectPlan(plan.id, 20261201);

      // Day 1 尚未验收，拒绝开启下一天
      expect(() => repo.advanceNextDay(), throwsA(isA<LearningRuleException>()));

      // 验收 Day 1 后，不自动开启 Day 2
      repo.accept(versionId: plan.id, day: 1, summary: '完成 Day 1', allTodosDone: true);
      expect(repo.progress()!.todayDone, isTrue);
      expect(repo.progress()!.plannedDay, 1);
      expect(repo.progress()!.actualDay, isNull);
      expect(() => repo.setTodo(plan.id, 2, plan.dayAt(2)!.todos.first.id, true), throwsA(isA<LearningRuleException>()));

      // 手动开启 Day 2 后可正常学习与验收，且验收完 Day 2 仍不自动开启 Day 3
      expect(repo.advanceNextDay(), 2);
      expect(repo.progress()!.plannedDay, 2);
      expect(repo.progress()!.actualDay, 2);
      expect(repo.progress()!.advanceDays, 1);
      repo.setTodo(plan.id, 2, plan.dayAt(2)!.todos.first.id, true);
      expect(() => repo.advanceNextDay(), throwsA(isA<LearningRuleException>()));
      repo.accept(versionId: plan.id, day: 2, summary: '完成 Day 2', allTodosDone: true);
      expect(repo.progress()!.todayDone, isTrue);
      expect(repo.progress()!.plannedDay, 2);

      // 暂停、恢复、重启数据库后 advanceDays 依然保留
      repo.setPaused(true);
      expect(() => repo.advanceNextDay(), throwsA(isA<LearningRuleException>()));
      repo.setPaused(false);
      expect(repo.selection()!.advanceDays, 1);

      db.close();
      db = LearningDatabase.open(path);
      repo = LearningRepository(db, now: () => now);
      expect(repo.selection()!.advanceDays, 1);
      expect(repo.progress()!.plannedDay, 2);
      expect(repo.advanceNextDay(), 3);
      expect(repo.progress()!.actualDay, 3);
      expect(repo.selection()!.advanceDays, 2);
      db.close();
    });
  });
}
