import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/features/ai/history/chat_history.dart';
import 'package:flstudy/features/flashcards/backup_import.dart';
import 'package:flstudy/features/flashcards/deck_repository.dart';
import 'package:flstudy/features/flashcards/models.dart';
import 'package:flstudy/features/flashcards/review_repository.dart';
import 'package:flstudy/features/learning/learning_ai_client.dart';
import 'package:flstudy/features/learning/learning_repository.dart';
import 'package:flstudy/features/learning/plan_import.dart';
import 'package:flstudy/features/learning/route_revision.dart';
import 'package:flstudy/features/library/library_activity.dart';
import 'package:flstudy/features/library/library_activity_sync.dart';
import 'package:flstudy/features/library/library_sync_store.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/sync/sync_client.dart';
import 'package:flstudy/features/sync/sync_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// 启动真实的 Node.js 同步服务 + 嵌入式 PostgreSQL 17 进程，供 Dart 客户端做跨语言端到端联调。
class _RealServerHarness {
  late Process _proc;
  late String baseUrl;
  late String codeMe1;
  late String codeMe2;
  late String codeFriend;
  late StreamSubscription<String> _stderrSub;
  final List<String> _stderrLines = [];

  Future<void> start(String serverDir) async {
    const script = r'''
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { createAccount, issuePairingCode, revokeDevice } from './src/auth.mjs';
import { createMockModel } from './src/learning_ai.mjs';
import { makeClock, sh, startPostgres, startServer } from './test/helpers.mjs';

const pgInst = await startPostgres();
const libraryDir = mkdtempSync(path.join(tmpdir(), 'flstudy-e2e-library-'));
const clock = makeClock(sh(2026, 12, 18, 9, 0, 0));
const srv = await startServer({ url: pgInst.url, model: createMockModel(), now: clock, scheduler: false, libraryDir });

await createAccount(srv.app.pool, 'me', '本人');
await createAccount(srv.app.pool, 'friend', '朋友');
const c1 = await issuePairingCode(srv.app.pool, 'me', 30, clock());
const c2 = await issuePairingCode(srv.app.pool, 'me', 30, clock());
const cf = await issuePairingCode(srv.app.pool, 'friend', 30, clock());

process.stdout.write(JSON.stringify({
  ready: true,
  baseUrl: srv.base,
  codeMe1: c1.code,
  codeMe2: c2.code,
  codeFriend: cf.code,
}) + '\n');

process.stdin.setEncoding('utf8');
let buf = '';
process.stdin.on('data', async (chunk) => {
  buf += chunk;
  while (buf.includes('\n')) {
    const line = buf.slice(0, buf.indexOf('\n')).trim();
    buf = buf.slice(buf.indexOf('\n') + 1);
    if (!line) continue;
    const cmd = JSON.parse(line);
    if (cmd.op === 'revoke') {
      await revokeDevice(srv.app.pool, cmd.deviceId);
      process.stdout.write(JSON.stringify({ revoked: cmd.deviceId }) + '\n');
    } else if (cmd.op === 'stop') {
      await srv.close();
      await pgInst.stop();
      pgInst.cleanup();
      rmSync(libraryDir, { recursive: true, force: true });
      process.exit(0);
    }
  }
});
''';
    _proc = await Process.start('node', ['--input-type=module', '-e', script], workingDirectory: serverDir);
    _stderrSub = _proc.stderr.transform(utf8.decoder).listen(_stderrLines.add);
    final readyCompleter = Completer<Map<String, dynamic>>();
    _proc.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      if (!readyCompleter.isCompleted && line.startsWith('{')) {
        readyCompleter.complete((jsonDecode(line) as Map).cast<String, dynamic>());
      }
    });
    final info = await readyCompleter.future.timeout(
      const Duration(seconds: 45),
      onTimeout: () => throw StateError('真实后端启动超时，stderr=${_stderrLines.join()}'),
    );
    baseUrl = info['baseUrl'] as String;
    codeMe1 = info['codeMe1'] as String;
    codeMe2 = info['codeMe2'] as String;
    codeFriend = info['codeFriend'] as String;
  }

  void revoke(String deviceId) {
    _proc.stdin.writeln(jsonEncode({'op': 'revoke', 'deviceId': deviceId}));
  }

  Future<void> stop() async {
    try {
      _proc.stdin.writeln(jsonEncode({'op': 'stop'}));
      await _proc.stdin.flush();
      await _proc.exitCode.timeout(const Duration(seconds: 15), onTimeout: () {
        _proc.kill();
        return -1;
      });
    } catch (_) {
      _proc.kill();
    } finally {
      await _stderrSub.cancel();
    }
  }
}

Future<void> _waitUntil(bool Function() cond, {Duration timeout = const Duration(seconds: 8)}) async {
  final end = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(end)) fail('等待跨进程实时同步条件超时');
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  test('Dart 客户端 <-> 真实 Node.js + PostgreSQL 17 全栈联调（迁移、双账号隔离、实时同步、每日新卡、代码审查、追赶建议、设备撤销）', () async {
    final serverDir = p.normalize(p.join(Directory.current.path, 'server'));
    if (!Directory(p.join(serverDir, 'node_modules')).existsSync()) {
      markTestSkipped('未安装 server/node_modules，跳过跨进程真实后端联调');
      return;
    }

    final harness = _RealServerHarness();
    await harness.start(serverDir);
    addTearDown(harness.stop);

    final fixedNow = DateTime.utc(2026, 12, 18, 1, 0); // 上海 2026-12-18 09:00
    final sampleMd = File(p.join(Directory.current.path, 'test', 'fixtures', 'sample_plan.md')).readAsStringSync();
    final oldDueAtMs = fixedNow.add(const Duration(days: 3)).millisecondsSinceEpoch;
    final backupJson = jsonEncode({
      'format': 'mc00flash-backup',
      'version': 1,
      'exportedAtMs': fixedNow.millisecondsSinceEpoch,
      'decks': [
        {'id': 'old-deck-1', 'name': '旧 Android 核心', 'description': '从旧版迁移', 'sortOrder': 0, 'createdAtMs': 1700000000000},
      ],
      'cards': [
        {
          'id': 'old-card-1',
          'deckId': 'old-deck-1',
          'front': 'Handler 机制核心三要素是什么？',
          'back': 'Looper、MessageQueue、Handler。',
          'tagsJson': '["Android","Handler"]',
          'sortOrder': 0,
          'createdAtMs': 1700000000100,
        },
      ],
      'reviewStates': [
        {
          'cardId': 'old-card-1',
          'streak': 2,
          'intervalDays': 3,
          'dueAtMs': oldDueAtMs,
          'learningRemaining': 0,
          'learningDayKey': null,
          'lastReviewedAtMs': fixedNow.subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
          'totalReviews': 6,
          'lapseCount': 0,
        },
      ],
      'sessions': [
        {'id': 'old-sess-1', 'scopeType': 'deck', 'deckId': 'old-deck-1', 'status': 'completed', 'startedAtMs': fixedNow.subtract(const Duration(hours: 3)).millisecondsSinceEpoch},
      ],
      'logs': [
        {
          'id': 'old-log-1',
          'sessionId': 'old-sess-1',
          'cardId': 'old-card-1',
          'actionToken': 'old-act-1',
          'rating': 'remembered',
          'phase': 'review',
          'prevStreak': 1,
          'newStreak': 2,
          'prevLearningRemaining': 0,
          'newLearningRemaining': 0,
          'scheduledDueAtMs': oldDueAtMs,
          'isPractice': false,
          'reviewedAtMs': fixedNow.subtract(const Duration(hours: 2)).millisecondsSinceEpoch,
        },
      ],
    });

    final dbWin = LearningDatabase.inMemory();
    final dbPhone = LearningDatabase.inMemory();
    final dbFriend = LearningDatabase.inMemory();
    final client = SyncClient();
    final aiClient = LearningAiClient(client);

    final syncWin = SyncController(
      db: dbWin,
      credentials: MemoryCredentialStore(),
      client: client,
      aiClient: aiClient,
      now: () => fixedNow,
      debounceDuration: const Duration(milliseconds: 30),
    );
    final syncPhone = SyncController(
      db: dbPhone,
      credentials: MemoryCredentialStore(),
      client: client,
      aiClient: aiClient,
      now: () => fixedNow,
      debounceDuration: const Duration(milliseconds: 30),
    );
    final syncFriend = SyncController(
      db: dbFriend,
      credentials: MemoryCredentialStore(),
      client: client,
      aiClient: aiClient,
      now: () => fixedNow,
      debounceDuration: const Duration(milliseconds: 30),
    );
    addTearDown(() {
      syncWin.dispose();
      syncPhone.dispose();
      syncFriend.dispose();
      dbWin.close();
      dbPhone.close();
      dbFriend.close();
    });

    // 1. 三端分别配对（me-电脑、me-手机、friend-手机）
    await syncWin.pair(serverUrl: harness.baseUrl, code: harness.codeMe1, deviceName: 'Windows 电脑', uploadLocalData: false);
    await syncPhone.pair(serverUrl: harness.baseUrl, code: harness.codeMe2, deviceName: 'Android 手机', uploadLocalData: false);
    await syncFriend.pair(serverUrl: harness.baseUrl, code: harness.codeFriend, deviceName: '朋友手机', uploadLocalData: false);
    await _waitUntil(() =>
        syncWin.status.connection == SyncConnectionState.connected &&
        syncPhone.status.connection == SyncConnectionState.connected);

    // 用同一个真实服务验证资料与学习记录复用鉴权，但按账号独立保存。
    final data = Directory.systemTemp.createTempSync('flstudy-library-e2e-');
    addTearDown(() => data.deleteSync(recursive: true));
    final article = File(p.join(data.path, 'windows', 'docs', 'Guide', 'intro.md'));
    await article.parent.create(recursive: true);
    await article.writeAsString('# 初版\n![插图](diagram.png)');
    await File(p.join(article.parent.path, 'diagram.png')).writeAsBytes([1, 2, 3, 4]);
    final cloudWin = LibrarySyncStore(directory: p.join(data.path, 'windows'), accountId: 'me');
    final cloudPhone = LibrarySyncStore(directory: p.join(data.path, 'phone'), accountId: 'me');
    final cloudFriend = LibrarySyncStore(directory: p.join(data.path, 'friend'), accountId: 'friend');
    for (final key in ['phone', 'friend']) {
      await Directory(p.join(data.path, key)).create();
    }
    Future<void> syncLibrary(LibrarySyncStore store, SyncController session) => store.sync(
      serverUrl: harness.baseUrl, token: session.activeToken!, isCurrent: () => session.isActive,
    );
    await cloudWin.manage(libraryDir: article.parent.path, name: 'Guide');
    await syncLibrary(cloudWin, syncWin);
    await syncLibrary(cloudPhone, syncPhone);
    await syncLibrary(cloudFriend, syncFriend);
    expect(cloudFriend.roots, isEmpty);
    File phoneFile(String filename) => File(p.join(cloudPhone.roots.single, 'Guide', filename));
    expect(await phoneFile('intro.md').readAsString(), contains('初版'));
    expect(await phoneFile('diagram.png').readAsBytes(), [1, 2, 3, 4]);
    final oldArticle = phoneFile('intro.md');
    await article.writeAsString('# 更新版\n![插图](diagram.png)');
    await syncLibrary(cloudWin, syncWin);
    await syncLibrary(cloudPhone, syncPhone);
    expect(await phoneFile('intro.md').readAsString(), contains('更新版'));
    expect(await oldArticle.readAsString(), contains('初版'));
    expect(await phoneFile('diagram.png').readAsBytes(), [1, 2, 3, 4]);

    // 2. 电脑端导入 168 天路线（开始日 20261201，验收前 15 天 -> 计划 Day 18、实际 Day 16、落后 2 天）+ 旧闪卡备份
    final repoWin = LearningRepository(dbWin, now: () => fixedNow);
    final plan = repoWin.importPlan(sampleMd);
    repoWin.selectPlan(plan.id, 20261201);
    for (var d = 1; d <= 15; d++) {
      repoWin.accept(versionId: plan.id, day: d, summary: 'Day $d 已验收', allTodosDone: true);
    }
    final importPlan = planBackupImport(dbWin, backupJson);
    commitBackupImport(dbWin, importPlan);

    // 同步推送：云端自动生成闪卡默认关闭，不触发当日新卡生成
    await syncWin.syncNow();
    expect(syncWin.status.dailyBatchStatus, isNull);

    // 3. 手机端通过 SSE 实时拉取到同样的路线与旧库排程（无自动生成的每日新卡）；朋友账号完全隔离
    await _waitUntil(() =>
        LearningRepository(dbPhone, now: () => fixedNow).progress()?.behindDays == 2 &&
        DeckRepository(dbPhone, now: () => fixedNow).decks().length == 1);
    final phoneStats = ReviewRepository(dbPhone, now: () => fixedNow).todayStats();
    expect(phoneStats.batchReady, isFalse);
    expect(phoneStats.newTotal, 0);
    expect(DeckRepository(dbPhone, now: () => fixedNow).decks().single.id, 'old-deck-1');
    expect(LearningRepository(dbFriend, now: () => fixedNow).selection(), isNull);
    expect(DeckRepository(dbFriend, now: () => fixedNow).decks(), isEmpty);

    Future<Map<String, Object?>> api(SyncController session, String method, String path, {Map<String, Object?>? body}) =>
        client.jsonRequest(harness.baseUrl, method, path, token: session.activeToken!, body: body);
    // 兼容旧客户端直接调用 ensure 接口时，服务端返回 skipped/disabled，不生成卡片
    final disabledDaily = await api(syncWin, 'POST', '/v1/daily-cards/ensure');
    expect(disabledDaily['status'], 'skipped');
    expect(disabledDaily['error'], 'disabled');
    expect(disabledDaily['card_ids'], isEmpty);
    final firstDocument = cloudWin.documents().single;
    final reading = {'op_id': 'e2e-reading', 'kind': 'reading_position', 'payload': {
      'library_id': firstDocument.libraryId, 'document_id': firstDocument.fileId, 'anchor': '更新版', 'offset_ratio': 0.4,
      'updated_at': fixedNow.millisecondsSinceEpoch,
    }};
    final message = {'op_id': 'e2e-message', 'kind': 'chat_message', 'payload': {
      'session': {'id': 'e2e-chat', 'title': '指南问答', 'scope': {'all': true},
        'created_at': fixedNow.millisecondsSinceEpoch, 'updated_at': fixedNow.millisecondsSinceEpoch},
      'stable_id': 'e2e-message', 'role': 'assistant', 'content': '这是私有回答', 'citations': [],
      'created_at': fixedNow.millisecondsSinceEpoch,
    }};
    for (var i = 0; i < 2; i++) {
      final reply = await api(syncWin, 'POST', '/v1/library/activity/push', body: {'ops': [reading, message]});
      expect(reply['ack'], ['e2e-reading', 'e2e-message']);
    }
    expect((await api(syncPhone, 'GET', '/v1/library/activity/pull'))['changes'], hasLength(2));
    expect((await api(syncFriend, 'GET', '/v1/library/activity/pull'))['changes'], isEmpty);
    final docs = AppDatabase.inMemory();
    final simulatedPhone = ProviderContainer(overrides: [databaseProvider.overrideWithValue(docs), syncClientProvider.overrideWithValue(client)]);
    addTearDown(() { simulatedPhone.dispose(); docs.close(); });
    final activityDownload = Provider<Future<void> Function()>((ref) => () => syncLibraryActivity(
      ref, harness.baseUrl, syncPhone.activeToken!, () => syncPhone.isActive,
    ));
    await simulatedPhone.read(activityDownload)();
    await simulatedPhone.read(activityDownload)();
    expect(LibraryActivity(docs).readingPosition((libraryId: firstDocument.libraryId, documentId: firstDocument.fileId))?.ratio, 0.4);
    expect(ChatHistoryRepo(docs).loadMessages('e2e-chat').single.content, '这是私有回答');
    expect(LibraryActivity(docs).pending(), isEmpty);

    for (final second in ['extra.md', 'private.md']) {
      await File(p.join(article.parent.path, second)).writeAsString('# $second');
    }
    await syncLibrary(cloudWin, syncWin);
    final sharingPlan = repoWin.importPlan('''
# 可分享路线
## 阶段
### Day 1 · 核心任务
阅读并练习
验收：完成练习
- 练习 | 20 | 编码
资料：Guide/intro.md, Guide/extra.md, Guide/private.md
''');
    await syncWin.syncNow(ensureDailyCards: false);
    final choice = <String, Object?>{'recipient_id': 'friend', 'route_version_id': sharingPlan.id,
      'library_id': firstDocument.libraryId, 'file_ids': [firstDocument.fileId]};
    final preview = await api(syncWin, 'POST', '/v1/shares/preview', body: choice);
    final invite = await api(syncWin, 'POST', '/v1/shares/invite', body: {
      ...choice, 'op_id': 'e2e-share-once', 'preview_token': preview['preview_token'],
    });
    final accepted = await api(syncFriend, 'POST', '/v1/shares/accept', body: {'invite_id': invite['invite_id']});
    expect(await api(syncFriend, 'POST', '/v1/shares/accept', body: {'invite_id': invite['invite_id']}), accepted);
    await syncFriend.syncNow(ensureDailyCards: false);
    await syncLibrary(cloudFriend, syncFriend);
    final recipient = LearningRepository(dbFriend, now: () => fixedNow);
    final copyId = (accepted['route'] as Map)['route_version_id'] as String;
    final copy = recipient.planVersion(copyId)!;
    expect(copy.sharedReferences.values.where((r) => r.fileId == null), hasLength(2));
    expect(copy.sharedReferences.values.where((r) => r.fileId != null), hasLength(1));
    expect(recipient.selection(), isNull);
    expect(cloudFriend.documents(), hasLength(1));
    recipient.selectPlan(copyId, 20261219);
    expect(recipient.selection()!.startDayKey, 20261219);
    expect(repoWin.selection()!.startDayKey, 20261201);
    await cloudWin.changeAccountLibrary(libraryId: firstDocument.libraryId, restore: false,
      serverUrl: harness.baseUrl, token: syncWin.activeToken!, isCurrent: () => syncWin.isActive);
    await syncLibrary(cloudFriend, syncFriend);
    final received = copy.sharedReferences['Guide/intro.md']!;
    expect(await File(cloudFriend.documentPath(received.libraryId!, received.fileId!)!).readAsString(), contains('更新版'));

    // 4. 电脑端提交独立编码 -> 服务端审查并追加针对性卡片（不计入每日 10 张）-> 手机实时同步收到
    final subId = repoWin.addCodeSubmission(
      taskId: plan.dayAt(16)!.taskId,
      day: 16,
      language: 'kotlin',
      code: 'fun main() { println("hello") }',
    );
    final reviewRes = await syncWin.submitCodeForReview(
      submissionId: subId,
      language: 'kotlin',
      code: 'fun main() { println("hello") }',
      taskTitle: plan.dayAt(16)!.title,
    );
    expect(reviewRes.review, isNotEmpty);
    expect(reviewRes.cardIds.length, 2);
    await _waitUntil(() => ReviewRepository(dbPhone, now: () => fixedNow).todayStats().extraTotal == 2);

    // 5. 落后 2 天请求 AI 追赶建议：服务端注入真实进度上下文
    final catchupText = await syncWin.askAssistant(kind: AssistantKind.catchup, question: '如何追赶？');
    expect(catchupText, contains('计划 Day 18'));
    expect(catchupText, contains('实际 Day 16'));
    expect(catchupText, contains('落后 2 天'));

    // 真实客户端超过单次清单上限，由临时数据库和文件服务确认只发布一个可见版本。
    final bulk = Directory(p.join(data.path, 'windows', 'docs', 'Bulk'))..createSync(recursive: true);
    for (var i = 0; i < 2001; i++) {
      File(p.join(bulk.path, '$i.md')).writeAsStringSync('# 文件 ${i % 37}');
    }
    await cloudWin.bindLibraryById(libraryId: 'bulk', libraryDir: bulk.path, name: 'Bulk');
    await syncLibrary(cloudWin, syncWin);
    final full = await api(syncWin, 'GET', '/v1/library/manifest?library_id=bulk');
    expect(full['version'], 1);
    expect(full['files'], hasLength(2001));
    File(p.join(bulk.path, '2000.md')).writeAsStringSync('更新后');
    await syncLibrary(cloudWin, syncWin);
    final updated = await api(syncWin, 'GET', '/v1/library/manifest?library_id=bulk');
    expect(updated['version'], 2);
    expect(updated['files'], hasLength(2001));

    // 两端对同一旧排程作答，离线手机的连续作答只追加历史。
    final phoneReviews = ReviewRepository(dbPhone, now: () => fixedNow);
    final winReviews = ReviewRepository(dbWin, now: () => fixedNow);
    await syncPhone.syncNow(ensureDailyCards: false);
    syncPhone.onAppPause();
    for (var i = 0; i < 3; i++) {
      phoneReviews.submitRating(
        sessionId: 'offline', cardId: 'old-card-1', actionToken: 'offline-$i', rating: Rating.familiar,
      );
    }
    winReviews.submitRating(
      sessionId: 'online', cardId: 'old-card-1', actionToken: 'winner', rating: Rating.familiar,
    );
    await syncWin.syncNow(ensureDailyCards: false);
    await syncPhone.syncNow(ensureDailyCards: false);
    expect(syncPhone.status.lastError, isNull);
    expect(phoneReviews.state('old-card-1')!.totalReviews, 7);
    expect(dbPhone.recordPayload('review_state', 'old-card-1'), dbWin.recordPayload('review_state', 'old-card-1'));
    final history = dbPhone.queryRecords('review_log', where: 'session_id=?', args: ['offline']);
    expect(history, hasLength(3));
    expect(history.every((row) => row['schedule_applied'] == 0), isTrue);

    // 离线连续修订 A → B → C，随后两台设备从 C 分叉，显式按组采用云端版本。
    final phonePlans = LearningRepository(dbPhone, now: () => fixedNow);
    repoWin.selectPlan(sharingPlan.id, 20261218);
    final instance = repoWin.selection()!.instanceId;
    final b = parsePlanMarkdown(sharingPlan.sourceMarkdown.replaceFirst('可分享路线', '修订 B'));
    final c = parsePlanMarkdown(sharingPlan.sourceMarkdown.replaceFirst('可分享路线', '修订 C'));
    repoWin.applyRevision(RouteRevisionPreview(sharingPlan, b), instance, {});
    repoWin.applyRevision(RouteRevisionPreview(b, c), instance, {});
    await syncWin.syncNow(ensureDailyCards: false);
    expect(syncWin.status.lastError, isNull);
    expect(dbWin.conflicts(), isEmpty);
    await syncPhone.syncNow(ensureDailyCards: false);
    expect(phonePlans.selection()!.versionId, c.id);
    expect(phonePlans.selection()!.instanceId, instance);
    final d = parsePlanMarkdown(sharingPlan.sourceMarkdown.replaceFirst('可分享路线', '修订 D'));
    final e = parsePlanMarkdown(sharingPlan.sourceMarkdown.replaceFirst('可分享路线', '修订 E'));
    phonePlans.applyRevision(RouteRevisionPreview(c, e), instance, {});
    repoWin.applyRevision(RouteRevisionPreview(c, d), instance, {});
    await syncWin.syncNow(ensureDailyCards: false);
    await syncPhone.syncNow(ensureDailyCards: false);
    expect(dbPhone.conflicts(), isNotEmpty);
    expect(phonePlans.selection()!.versionId, e.id);
    await syncPhone.resolveConflictUseServer('plan_state', 'current');
    expect(dbPhone.conflicts(), isEmpty);
    expect(phonePlans.selection()!.versionId, d.id);
    expect(phonePlans.selection()!.instanceId, instance);
    await syncPhone.onAppResume();
    await _waitUntil(() => syncPhone.status.connection == SyncConnectionState.connected);

    // 5.5 电脑端验收当天并在设置中手动开启下一天 -> 经未改动的服务端实时同步到手机端
    final advPlan = repoWin.importPlan(
      '# 提前学测试路线\n## 阶段一\n'
      '### Day 1 · 任务一\n说明一\n验收：通过一\n- 练习一 | 20 | 编码\n'
      '### Day 2 · 任务二\n说明二\n验收：通过二\n- 练习二 | 20 | 编码\n',
    );
    repoWin.selectPlan(advPlan.id, 20261218, startNew: true);
    repoWin.accept(versionId: advPlan.id, day: 1, summary: 'Day 1 完成', allTodosDone: true);
    expect(repoWin.progress()!.todayDone, isTrue);
    expect(repoWin.advanceNextDay(), 2);
    await syncWin.syncNow(ensureDailyCards: false);
    expect(syncWin.status.lastError, isNull);
    expect(dbWin.conflicts(), isEmpty);
    await _waitUntil(() =>
        phonePlans.selection()?.versionId == advPlan.id &&
        phonePlans.selection()?.advanceDays == 1 &&
        phonePlans.progress()?.plannedDay == 2);
    expect(phonePlans.progress()!.actualDay, 2);

    // 6. 服务端撤销手机设备 -> 手机 SSE 立刻变为 revoked，电脑仍可正常同步
    harness.revoke(syncPhone.status.deviceId!);
    await _waitUntil(() => syncPhone.status.connection == SyncConnectionState.revoked);
    await syncWin.syncNow(ensureDailyCards: false);
    expect(syncWin.status.connection, SyncConnectionState.connected);
  }, timeout: const Timeout(Duration(seconds: 180)));
}
