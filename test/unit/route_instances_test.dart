import 'dart:io';

import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/core/learning_day.dart';
import 'package:flstudy/features/learning/learning_repository.dart';
import 'package:flstudy/features/learning/plan_import.dart';
import 'package:flstudy/features/learning/route_revision.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

String route(String title) => [
  '# $title\n## 第一阶段',
  for (var day = 1; day <= 7; day++)
    '### Day $day · 核心任务\n说明\n验收：测试通过\n算法：数组\n面试：基础\n- 编码练习 | 20 | 编码',
].join('\n');

void main() {
  test('修订插入学习日后按稳定标识继承，原任务验收仍可读', () {
    final db = LearningDatabase.inMemory();
    addTearDown(db.close);
    final repo = LearningRepository(db, now: () => learningDayStartOfKey(20261205));
    String task(int day, String key, {String acceptance = '测试通过'}) =>
        '### Day $day · 任务 $key\n任务标识：$key\n练习\n验收：$acceptance\n- 实现 | 20 | 编码';
    final first = repo.importPlan(['# 我的路线\n## 第一阶段', task(1, 'alpha'), task(2, 'beta')].join('\n'));
    repo.selectPlan(first.id, 20261203);
    final instance = repo.selection()!;
    final oldTodo = first.days.first.todos.single;
    repo.setTodo(first.id, 1, oldTodo.id, true);
    repo.accept(versionId: first.id, day: 1, summary: '原版验收摘要', allTodosDone: true);
    final next = parsePlanMarkdown(['# 我的路线\n## 第一阶段', task(1, 'intro'), task(2, 'alpha'), task(3, 'beta', acceptance: '增加边界测试')].join('\n'));
    final preview = RouteRevisionPreview(first, next);
    expect(preview.matches, {2: 1, 3: 2});
    expect(preview.changed, {3});
    repo.applyRevision(preview, instance.instanceId, {});
    expect(repo.selection()!.instanceId, instance.instanceId);
    expect(repo.progress()!.actualDay, 1);
    expect(repo.acceptedDays(next.id), {2});
    expect(repo.todoStates(next.id, 2)[next.days[1].todos.single.id], isTrue);
    expect(db.getRecord('acceptance', '${instance.instanceId}:${first.days.first.taskId}')!['summary'], '原版验收摘要');
    expect(repo.routeInstances(next.id).single.instanceId, instance.instanceId);
  });

  test('离线连续修订 A 到 B 到 C，各次修订按依赖顺序成组，基线只按自身回执推进', () {
    final db = LearningDatabase.inMemory();
    addTearDown(db.close);
    final repo = LearningRepository(db, now: () => learningDayStartOfKey(20261205));
    final a = repo.importPlan(route('版本 A'));
    final b = parsePlanMarkdown(route('版本 B'));
    final c = parsePlanMarkdown(route('版本 C'));
    repo.selectPlan(a.id, 20261203);
    final instance = repo.selection()!.instanceId;
    repo.applyRevision(RouteRevisionPreview(a, b), instance, {});
    repo.applyRevision(RouteRevisionPreview(b, c), instance, {});
    final groups = <String>{};
    for (final (index, version) in [a, b, c].indexed) {
      final batch = db.readyBatch();
      if (index == 0) {
        expect(batch.every((op) => op.groupId == null), isTrue);
      } else {
        final group = batch.first.groupId!;
        expect(groups.add(group), isTrue);
        expect(batch.every((op) => op.groupId == group), isTrue);
        expect(batch[batch.length - 3].recordId, 'revision-$instance-${version.id}');
      }
      expect(batch[batch.length - 2].recordId, instance);
      expect(batch.last.recordId, 'current');
      expect(batch.last.payload['version_id'], version.id);
      expect(batch.last.baseVersion, index);
      for (final op in batch) {
        db.acknowledge(op, op.baseVersion + 1);
      }
    }
    expect(db.outboxCount(), 0);
  });

  test('7 天同一版本的两个实例共享任务 ID，但进度和推迟额度独立', () {
    final db = LearningDatabase.inMemory();
    addTearDown(db.close);
    var key = 20261201;
    final repo = LearningRepository(db, now: () => learningDayStartOfKey(key));
    final plan = repo.importPlan(route('七日路线'));
    final other = repo.importPlan(route('另一条路线'));
    repo.selectPlan(plan.id, key);
    final first = repo.selection()!;
    final task = plan.days.first;
    final start = learningDayStartOfKey(key);
    repo.setAlgorithmDone(plan.id, task, done: true, minutes: 5);
    repo.recordInterview(plan.id, task, result: '通过');
    repo.addStudyTime('阅读', 6);
    repo.addCodingSession(
      taskId: task.taskId,
      day: 1,
      start: start,
      end: start.add(const Duration(minutes: 12)),
    );
    repo.addCodeSubmission(
      taskId: task.taskId,
      day: 1,
      language: 'dart',
      code: 'void main() {}',
    );
    repo.postponeToday();
    expect(repo.routeHasProgress(plan.id), isTrue);
    expect(repo.routeHasProgress(other.id), isFalse);
    key = addLearningDays(key, 1);
    for (final day in plan.days) {
      repo.setTodo(plan.id, day.day, day.todos.single.id, true);
      repo.accept(
        versionId: plan.id,
        day: day.day,
        summary: '实例一：${day.day}',
        allTodosDone: true,
      );
      if (day.day < 7) key = addLearningDays(key, 1);
    }
    expect(repo.progress()!.finished, isTrue);

    final secondStart = key;
    repo.selectPlan(plan.id, key, startNew: true);
    final second = repo.selection()!;
    expect(second.instanceId, isNot(first.instanceId));
    expect(repo.progress()!.postponesRemaining, 3);
    expect(repo.acceptedDays(plan.id), isEmpty);
    expect(repo.todoStates(plan.id, 1), isEmpty);
    expect(repo.algorithmRecords(plan.id), isEmpty);
    expect(repo.interviewRecords(plan.id), isEmpty);
    expect(repo.codingSessions(), isEmpty);
    expect(repo.codeSubmissions(), isEmpty);
    expect(repo.studyMinutes(first.startDayKey), 0);
    for (final day in plan.days) {
      repo.setTodo(plan.id, day.day, day.todos.single.id, true);
      repo.accept(
        versionId: plan.id,
        day: day.day,
        summary: '实例二：${day.day}',
        allTodosDone: true,
      );
      if (day.day < 7) key = addLearningDays(key, 1);
    }
    expect(repo.progress()!.finished, isTrue);
    final accepted = db.queryRecords('acceptance');
    expect(accepted, hasLength(14));
    expect(accepted.map((r) => r['task_id']).toSet(), hasLength(7));
    expect(db.queryRecords('todo_state'), hasLength(14));
    expect(
      repo.routeInstances(plan.id).map((i) => i.instanceId),
      unorderedEquals([first.instanceId, second.instanceId]),
    );
    repo.selectPlan(other.id, key);
    repo.selectPlan(plan.id, secondStart, instanceId: first.instanceId);
    expect(repo.selection()!.startDayKey, first.startDayKey);
    expect(repo.acceptances(plan.id).first['summary'], '实例一：1');
    expect(repo.progress()!.postponesUsed, 1);
    expect(repo.progress()!.postponesRemaining, 3);
    expect(repo.codingMinutes(first.startDayKey), 12);
    expect(repo.algorithmMinutes(first.startDayKey), 5);
    expect(repo.studyMinutes(first.startDayKey), 6);
    expect(repo.interviewRecords(plan.id)[1]!['result'], '通过');
    expect(repo.codeSubmissions().single['instance_id'], first.instanceId);
    expect(
      db.getRecord('plan_state', 'current')!['instance_id'],
      first.instanceId,
    );
  });

  test('暂停越过上海 04:00 后继续原进度，保留失活期间的顺延与落后天数', () {
    final db = LearningDatabase.inMemory();
    addTearDown(db.close);
    var now = DateTime.parse('2026-12-03T03:59:59+08:00');
    final repo = LearningRepository(db, now: () => now);
    final a = repo.importPlan(route('路线 A'));
    final b = repo.importPlan(route('路线 B'));
    repo.selectPlan(a.id, 20261201);
    final id = repo.selection()!.instanceId;
    final initial = repo.progress()!;
    expect(initial.plannedDay, 2);
    expect(initial.behindDays, 1);
    repo.setPaused(true);
    now = now.add(const Duration(seconds: 1));
    final paused = repo.progress()!;
    expect(paused.todayKey, 20261203);
    expect(paused.paused, isTrue);
    expect(paused.plannedDay, initial.plannedDay);
    expect(paused.behindDays, initial.behindDays);
    expect(paused.canAccept(1), isFalse);
    expect(
      paused.dayKeyOfPlanDay(4),
      addLearningDays(initial.dayKeyOfPlanDay(4), 1),
    );
    expect(() => repo.postponeToday(), throwsA(isA<LearningRuleException>()));
    repo.setPaused(false);
    expect(repo.progress()!.paused, isFalse);
    expect(repo.progress()!.canAccept(1), isTrue);
    repo.selectPlan(b.id, repo.todayKey);
    now = now.add(const Duration(days: 2));
    repo.selectPlan(a.id, repo.todayKey, instanceId: id);
    expect(repo.progress()!.plannedDay, initial.plannedDay);
    expect(repo.progress()!.behindDays, initial.behindDays);
    expect(repo.progress()!.pausedDays, 3);
    expect(repo.progress()!.postponesRemaining, 3);
    expect(repo.selection()!.pauses, [
      (start: 20261202, end: 20261203),
      (start: 20261203, end: 20261205),
    ]);
  });

  test('原生 V1 SQLite 升级不改记录主键、旧推迟、复习排程、队列或冲突', () {
    final tmp = Directory.systemTemp.createTempSync('route_instances_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final path = '${tmp.path}/learning.db';
    final source = route('历史路线');
    final plan = parsePlanMarkdown(source);
    final day = plan.days.first;
    final todo = day.todos.single.id;
    final old = sqlite3.open(path);
    const v1 = {
      'plan_version': 'title, source_md, parsed_json, is_sample, imported_at',
      'plan_state': 'version_id, start_day_key',
      'todo_state': 'version_id, day, todo_id, done, done_at',
      'acceptance': 'version_id, day, task_id, summary, accepted_at',
      'postpone': 'day_key, created_at',
      'coding_session': 'task_id, day, day_key, started_at, ended_at, minutes',
      'code_submission': 'task_id, day, day_key, language, code, review_text, card_ids_json, status, created_at',
      'algorithm_record':
          'version_id, day, title, done, minutes, note, done_at, day_key',
      'interview_record':
          'version_id, day, topic, result, score, note, held_at',
      'study_time': 'day_key, category, minutes, created_at',
      'card_batch': 'day_key, card_ids_json, status, created_at',
      'review_state': 'streak, interval_days, due_at_ms, learning_remaining, learning_day_key, last_reviewed_at_ms, total_reviews, lapse_count',
    };
    old.execute('''
CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT);
INSERT INTO schema_meta VALUES('schema_version', '1');
CREATE TABLE sync_meta (key TEXT PRIMARY KEY, value TEXT);
INSERT INTO sync_meta VALUES('cursor', '19');
CREATE TABLE sync_outbox (
  seq INTEGER PRIMARY KEY AUTOINCREMENT, op_id TEXT NOT NULL UNIQUE, entity TEXT NOT NULL,
  record_id TEXT NOT NULL, kind TEXT NOT NULL, payload TEXT NOT NULL, state TEXT NOT NULL, created_at INTEGER NOT NULL
);
CREATE TABLE sync_conflict (
  id INTEGER PRIMARY KEY AUTOINCREMENT, entity TEXT NOT NULL, record_id TEXT NOT NULL,
  local_json TEXT, server_json TEXT, server_version INTEGER NOT NULL, message TEXT, source TEXT NOT NULL, created_at INTEGER NOT NULL
);
''');
    for (final table in v1.entries) {
      old.execute(
        'CREATE TABLE ${table.key}(id TEXT PRIMARY KEY, ${table.value}, server_version INTEGER NOT NULL DEFAULT 0, deleted INTEGER NOT NULL DEFAULT 0, updated_at INTEGER)',
      );
    }
    old.execute(
      'INSERT INTO plan_version(id,title,source_md,parsed_json,is_sample,imported_at) VALUES(?,?,?,?,0,1)',
      [plan.id, plan.title, source, plan.parsedJson()],
    );
    old.execute(
      "INSERT INTO plan_state(id,version_id,start_day_key,server_version) VALUES('current',?,20261201,3)",
      [plan.id],
    );
    old.execute(
      'INSERT INTO acceptance(id,version_id,day,task_id,summary,accepted_at,server_version) VALUES(?,?,1,?,\'旧验收\',1,8)',
      [day.taskId, plan.id, day.taskId],
    );
    old.execute(
      'INSERT INTO todo_state(id,version_id,day,todo_id,done,server_version) VALUES(?,?,1,?,1,7)',
      [todo, plan.id, todo],
    );
    old.execute(
      "INSERT INTO coding_session(id,task_id,day,day_key,minutes) VALUES('cs-old',?,1,20261201,9)",
      [day.taskId],
    );
    old.execute(
      "INSERT INTO postpone(id,day_key,created_at,server_version) VALUES('pp-20261202',20261202,1,4)",
    );
    old.execute(
      "INSERT INTO review_state(id,due_at_ms,server_version) VALUES('old-card',123456,9)",
    );
    const payload = '{"done":1}';
    old.execute(
      "INSERT INTO sync_outbox VALUES(1,'queued-v1','todo_state',?,'upsert',?,'inflight',1)",
      [todo, payload],
    );
    old.execute(
      "INSERT INTO sync_conflict VALUES(1,'todo_state',?,?,'{}',7,'旧冲突','sync',1)",
      [todo, payload],
    );
    old.close();

    final db = LearningDatabase.open(path);
    addTearDown(db.close);
    final repo = LearningRepository(
      db,
      now: () => learningDayStartOfKey(20261203),
    );
    expect(repo.selection()!.instanceId, 'legacy-${plan.id}');
    expect(repo.progress()!.plannedDay, 2);
    expect(repo.acceptedDays(plan.id), {1});
    expect(repo.todoStates(plan.id, 1), {todo: true});
    expect(repo.codingMinutes(20261201), 9);
    expect(db.serverVersionOf('acceptance', day.taskId), 8);
    expect(db.serverVersionOf('plan_state', 'current'), 3);
    expect(db.getRecord('review_state', 'old-card')!['due_at_ms'], 123456);
    expect(db.outbox().single.opId, 'queued-v1');
    expect(db.outbox().single.state, 'inflight');
    expect(db.outbox().single.payload, {'done': 1});
    expect(db.conflicts().single['local_json'], payload);
    expect(db.meta('cursor'), '19');
    expect(
      db.recordPayload('acceptance', day.taskId)!.containsKey('instance_id'),
      isFalse,
    );

    final fresh = repo.importPlan(route('新路线'));
    repo.selectPlan(fresh.id, 20261203);
    expect(repo.progress()!.postponesRemaining, 3);
    expect(repo.unassignedPostpones, 1);
    expect(db.getRecord('postpone', 'pp-20261202')!['created_at'], 1);
    repo.selectPlan(plan.id, 20261203);
    db.applyServerRecord('acceptance', 'v1-pulled', 11, false, {
      'version_id': plan.id,
      'day': 2,
      'summary': 'V1 补拉',
    });
    expect(repo.acceptedDays(plan.id), {1, 2});
    expect(repo.selection()!.startDayKey, 20261201);
    expect(repo.codingMinutes(20261201), 9);
  });
}
