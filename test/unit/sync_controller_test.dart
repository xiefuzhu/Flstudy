import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/core/learning_day.dart';
import 'package:flstudy/core/paths.dart';
import 'package:flstudy/features/flashcards/deck_repository.dart';
import 'package:flstudy/features/flashcards/models.dart';
import 'package:flstudy/features/flashcards/review_repository.dart';
import 'package:flstudy/features/learning/learning_ai_client.dart';
import 'package:flstudy/features/learning/learning_repository.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/sync/account_spaces.dart';
import 'package:flstudy/features/sync/sync_client.dart';
import 'package:flstudy/features/sync/sync_controller.dart';
import 'package:flutter_test/flutter_test.dart';

/// 轻量本地 HTTP + SSE 模拟同步服务端，完整复现后端协议（支持注入丢包、延迟拉取和撤销设备）。
class _FakeSyncServer {
  late HttpServer _server;
  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  final Map<String, ({String accountId, String accountName, bool revoked})> tokens = {};
  final Map<String, String> pairCodes = {}; // code -> accountId
  final Map<String, int> seqByAccount = {};
  final Map<String, Map<String, Map<String, Object?>>> recordsByAccount = {};
  final Map<String, Map<String, Map<String, Object?>>> appliedOps = {};
  final Map<String, List<({String token, HttpResponse res})>> sseClients = {};

  /// 故障注入钩子。
  bool dropNextPushResponseAfterCommit = false;
  int failNextPushCount = 0;
  Completer<void>? holdNextPush;
  Completer<void>? holdNextPull;
  Completer<void>? dailyEnsureEntered;
  Completer<void>? holdNextDailyEnsure;
  final List<Map<String, Object?>> queuedDailyEnsureResponses = [];
  int dailyEnsureCallCount = 0;
  int sseOpenCount = 0;
  int pullCallCount = 0;
  int pushCallCount = 0;
  DateTime now = DateTime.utc(2026, 12, 18, 1, 0); // 上海 2026-12-18 09:00

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server.listen(_handle);
  }

  Future<void> close() async {
    for (final list in List.of(sseClients.values)) {
      for (final c in List.of(list)) {
        try {
          await c.res.close();
        } catch (_) {}
      }
    }
    sseClients.clear();
    await _server.close(force: true);
  }

  String issueCode(String accountId) {
    final code = 'CODE${pairCodes.length + 1}';
    pairCodes[code] = accountId;
    return code;
  }

  void revokeToken(String token) {
    final info = tokens[token];
    if (info == null) return;
    tokens[token] = (accountId: info.accountId, accountName: info.accountName, revoked: true);
    final list = sseClients[info.accountId];
    if (list != null) {
      for (final c in List.of(list)) {
        if (c.token == token) {
          try {
            c.res.write('event: revoked\ndata: {}\n\n');
            unawaited(c.res.close());
          } catch (_) {}
          list.remove(c);
        }
      }
    }
  }

  void notifyChange(String accountId) {
    final seq = seqByAccount[accountId] ?? 0;
    for (final c in List.of(sseClients[accountId] ?? const [])) {
      try {
        c.res.write('event: change\ndata: ${jsonEncode({'seq': seq})}\n\n');
        unawaited(c.res.flush());
      } catch (_) {}
    }
  }

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    if (req.method == 'POST' && path == '/v1/pair') {
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
      final code = body['code'] as String?;
      final acc = pairCodes.remove(code);
      if (acc == null) {
        _send(req.response, 401, {'error': '配对码无效'});
        return;
      }
      final tok = 'tok-${tokens.length + 1}';
      tokens[tok] = (accountId: acc, accountName: acc == 'me' ? '本人' : '朋友', revoked: false);
      _send(req.response, 200, {
        'token': tok,
        'device_id': 'dev-${tokens.length}',
        'account': {'id': acc, 'name': tokens[tok]!.accountName},
      });
      return;
    }

    final auth = req.headers.value(HttpHeaders.authorizationHeader) ?? '';
    final tok = auth.startsWith('Bearer ') ? auth.substring(7) : '';
    final info = tokens[tok];
    if (info == null || info.revoked) {
      _send(req.response, 401, {'error': '设备令牌无效或已撤销'});
      return;
    }
    final acc = info.accountId;

    if (req.method == 'GET' && path == '/v1/events') {
      sseOpenCount++;
      req.response.statusCode = 200;
      req.response.headers.set('content-type', 'text/event-stream; charset=utf-8');
      req.response.headers.set('cache-control', 'no-store');
      req.response.bufferOutput = false;
      final seq = seqByAccount[acc] ?? 0;
      req.response.write('event: hello\ndata: ${jsonEncode({'seq': seq})}\n\n');
      await req.response.flush();
      final entry = (token: tok, res: req.response);
      sseClients.putIfAbsent(acc, () => []).add(entry);
      unawaited(req.response.done.catchError((_) {}).whenComplete(() => sseClients[acc]?.remove(entry)));
      return;
    }

    if (req.method == 'POST' && path == '/v1/sync/push') {
      pushCallCount++;
      if (failNextPushCount > 0) {
        failNextPushCount--;
        await utf8.decoder.bind(req).join();
        _send(req.response, 503, {'error': '临时服务不可用'});
        return;
      }
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
      final ops = (body['ops'] as List).cast<Map<String, dynamic>>();
      final results = <Map<String, Object?>>[];
      final accRecords = recordsByAccount.putIfAbsent(acc, () => {});
      final accOps = appliedOps.putIfAbsent(acc, () => {});
      final chain = <String, int?>{};
      var changed = false;

      for (final op in ops) {
        final opId = op['op_id'] as String;
        if (accOps.containsKey(opId)) {
          results.add({...accOps[opId]!, 'duplicate': true});
          continue;
        }
        final entity = op['entity'] as String;
        final id = op['record_id'] as String;
        final kind = op['kind'] as String;
        final payload = (op['payload'] as Map?)?.cast<String, Object?>() ?? const {};
        final chainKey = kind == 'review' ? 'review_state/${payload['card_id']}' : '$entity/$id';
        var base = (op['base_version'] as num?)?.toInt() ?? 0;
        if (op['chain'] == true && chain.containsKey(chainKey)) {
          final prev = chain[chainKey];
          if (prev == null) {
            results.add({'op_id': opId, 'status': 'conflict', 'blocked': true, 'message': '等待冲突解决'});
            continue;
          }
          base = prev;
        }

        Map<String, Object?> res;
        if (entity == 'postpone') {
          final today = learningDayKey(now);
          final dk = (payload['day_key'] as num?)?.toInt() ?? int.tryParse(id.replaceFirst('pp-', '')) ?? 0;
          final recKey = '$entity/$id';
          final cur = accRecords[recKey];
          if (kind == 'delete') {
            if (dk != today) {
              res = {
                'op_id': opId,
                'status': 'rejected',
                'message': '只能在当天换日前撤销',
                'records': [_wireRec(entity, id, cur)],
              };
            } else {
              final v = ((cur?['version'] as int?) ?? 0) + 1;
              final seq = (seqByAccount[acc] ?? 0) + 1;
              seqByAccount[acc] = seq;
              accRecords[recKey] = {'entity': entity, 'id': id, 'version': v, 'deleted': true, 'data': cur?['data'], 'seq': seq};
              changed = true;
              res = {'op_id': opId, 'status': 'ok', 'version': v};
            }
          } else {
            final used = accRecords.values
                .where((r) => r['entity'] == 'postpone' && r['deleted'] != true && r['id'] != id)
                .length;
            if (dk != today) {
              res = {'op_id': opId, 'status': 'rejected', 'message': '只能推迟当前学习日', 'records': [_wireRec(entity, id, cur)]};
            } else if (cur != null && cur['deleted'] != true) {
              res = {'op_id': opId, 'status': 'ok', 'version': cur['version'], 'deduplicated': true};
            } else if (used >= 3) {
              res = {'op_id': opId, 'status': 'rejected', 'message': '推迟额度已用完', 'records': [_wireRec(entity, id, cur)]};
            } else {
              final v = ((cur?['version'] as int?) ?? 0) + 1;
              final seq = (seqByAccount[acc] ?? 0) + 1;
              seqByAccount[acc] = seq;
              accRecords[recKey] = {'entity': entity, 'id': id, 'version': v, 'deleted': false, 'data': payload, 'seq': seq};
              changed = true;
              res = {'op_id': opId, 'status': 'ok', 'version': v};
            }
          }
        } else if (kind == 'review') {
          final cardId = payload['card_id'] as String;
          final stateData = (payload['state'] as Map?)?.cast<String, Object?>();
          final logData = Map<String, Object?>.of(payload)..remove('state');
          final sKey = 'review_state/$cardId';
          final curState = accRecords[sKey];
          final curV = (curState?['version'] as int?) ?? 0;
          final applied = curV == base && stateData != null;

          final logSeq = (seqByAccount[acc] ?? 0) + 1;
          seqByAccount[acc] = logSeq;
          final savedLog = {...logData, 'schedule_applied': applied ? 1 : 0};
          accRecords['review_log/$id'] = {
            'entity': 'review_log',
            'id': id,
            'version': 1,
            'deleted': false,
            'data': savedLog,
            'seq': logSeq,
          };
          changed = true;

          if (applied) {
            final sSeq = (seqByAccount[acc] ?? 0) + 1;
            seqByAccount[acc] = sSeq;
            final nextV = curV + 1;
            accRecords[sKey] = {
              'entity': 'review_state',
              'id': cardId,
              'version': nextV,
              'deleted': false,
              'data': stateData,
              'seq': sSeq,
            };
            res = {'op_id': opId, 'status': 'ok', 'version': 1, 'state_version': nextV};
          } else {
            res = {
              'op_id': opId,
              'status': 'superseded',
              'version': 1,
              'message': '其他设备已先答题，排程以先到为准',
              'records': [
                _wireRec('review_state', cardId, curState),
                _wireRec('review_log', id, accRecords['review_log/$id']),
              ],
            };
          }
        } else {
          final recKey = '$entity/$id';
          final cur = accRecords[recKey];
          final curV = (cur?['version'] as int?) ?? 0;
          if (curV != base) {
            res = {
              'op_id': opId,
              'status': 'conflict',
              'message': '该记录已在其他设备修改',
              'records': [_wireRec(entity, id, cur)],
            };
          } else {
            final v = curV + 1;
            final seq = (seqByAccount[acc] ?? 0) + 1;
            seqByAccount[acc] = seq;
            accRecords[recKey] = {
              'entity': entity,
              'id': id,
              'version': v,
              'deleted': kind == 'delete',
              'data': kind == 'delete' ? (cur == null ? null : cur['data']) : payload,
              'seq': seq,
            };
            changed = true;
            res = {'op_id': opId, 'status': 'ok', 'version': v};
          }
        }

        if (res['status'] == 'ok' || res['status'] == 'superseded') accOps[opId] = res;
        if (res['status'] == 'ok') {
          chain[chainKey] = (kind == 'review' ? res['state_version'] : res['version']) as int?;
        } else {
          chain[chainKey] = null;
        }
        results.add(res);
      }

      if (changed) notifyChange(acc);
      final gate = holdNextPush;
      if (gate != null) {
        holdNextPush = null;
        await gate.future;
      }
      if (dropNextPushResponseAfterCommit) {
        dropNextPushResponseAfterCommit = false;
        // 服务端已提交，但直接断开连接让客户端收不到响应
        await req.response.detachSocket().then((s) => s.destroy());
        return;
      }
      _send(req.response, 200, {'results': results});
      return;
    }

    if (req.method == 'GET' && path == '/v1/sync/pull') {
      pullCallCount++;
      final gate = holdNextPull;
      if (gate != null) {
        holdNextPull = null;
        await gate.future;
      }
      final since = int.tryParse(req.uri.queryParameters['since'] ?? '0') ?? 0;
      final list = (recordsByAccount[acc]?.values ?? const <Map<String, Object?>>[])
          .where((r) => (r['seq'] as int) > since)
          .toList()
        ..sort((a, b) => (a['seq'] as int).compareTo(b['seq'] as int));
      final cursor = list.isEmpty ? since : (list.last['seq'] as int);
      _send(req.response, 200, {
        'changes': list,
        'cursor': cursor,
        'more': false,
        'head': seqByAccount[acc] ?? 0,
      });
      return;
    }

    if (req.method == 'POST' && path == '/v1/daily-cards/ensure') {
      dailyEnsureCallCount++;
      final entered = dailyEnsureEntered;
      if (entered != null && !entered.isCompleted) entered.complete();
      final gate = holdNextDailyEnsure;
      if (gate != null) {
        holdNextDailyEnsure = null;
        await gate.future;
      }
      final body = queuedDailyEnsureResponses.isNotEmpty
          ? queuedDailyEnsureResponses.removeAt(0)
          : <String, Object?>{'day_key': learningDayKey(now), 'status': 'skipped', 'card_ids': []};
      if (body['status'] == 'ready') {
        final dk = (body['day_key'] as num?)?.toInt() ?? learningDayKey(now);
        final cardIds = (body['card_ids'] as List?) ?? const [];
        final nextSeq = (seqByAccount[acc] ?? 0) + 1;
        seqByAccount[acc] = nextSeq;
        recordsByAccount.putIfAbsent(acc, () => {})['card_batch/batch-$dk'] = {
          'entity': 'card_batch',
          'id': 'batch-$dk',
          'version': 1,
          'deleted': false,
          'data': {
            'day_key': dk,
            'card_ids_json': jsonEncode(cardIds),
            'status': 'ready',
            'created_at': 1,
          },
          'seq': nextSeq,
        };
      }
      _send(req.response, 200, body);
      return;
    }

    _send(req.response, 404, {'error': 'not found'});
  }

  Map<String, Object?> _wireRec(String entity, String id, Map<String, Object?>? cur) => {
        'entity': entity,
        'id': id,
        'version': cur?['version'] ?? 0,
        'deleted': cur == null ? true : cur['deleted'],
        'data': cur?['data'],
      };

  void _send(HttpResponse res, int status, Map<String, Object?> body) {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(body));
    unawaited(res.close());
  }
}

Future<void> _waitUntil(bool Function() cond, {Duration timeout = const Duration(seconds: 4)}) async {
  final end = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(end)) fail('等待条件超时');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  late _FakeSyncServer server;

  setUp(() async {
    server = _FakeSyncServer();
    await server.start();
  });

  tearDown(() async {
    await server.close();
  });

  SyncController makeSync(LearningDatabase db, {CredentialStore? cred, DateTime Function()? now}) {
    final client = SyncClient();
    return SyncController(
      db: db,
      credentials: cred ?? MemoryCredentialStore(),
      client: client,
      aiClient: LearningAiClient(client),
      now: now ?? () => server.now,
      debounceDuration: const Duration(milliseconds: 20),
    );
  }

  test('同账号双端实时同步、双账号隔离、首次配对上传本地数据与退出保留本机数据', () async {
    final dbA = LearningDatabase.inMemory();
    final dbB = LearningDatabase.inMemory();
    final dbFriend = LearningDatabase.inMemory();
    final repoA = LearningRepository(dbA, now: () => server.now);
    final repoB = LearningRepository(dbB, now: () => server.now);
    final deckA = DeckRepository(dbA, now: () => server.now);
    final revA = ReviewRepository(dbA, now: () => server.now);
    final revB = ReviewRepository(dbB, now: () => server.now);

    // 设备 A 未绑定时先在本地学习，再首次配对确认上传本地数据
    repoA.setTodo('v1', 1, 'v1-d1-t1', true);
    final syncA = makeSync(dbA);
    final syncB = makeSync(dbB);
    final syncF = makeSync(dbFriend);
    addTearDown(() {
      syncA.dispose();
      syncB.dispose();
      syncF.dispose();
      dbA.close();
      dbB.close();
      dbFriend.close();
    });

    await syncA.pair(serverUrl: server.baseUrl, code: server.issueCode('me'), deviceName: '电脑', uploadLocalData: true);
    await syncB.pair(serverUrl: server.baseUrl, code: server.issueCode('me'), deviceName: '手机', uploadLocalData: false);
    await syncF.pair(serverUrl: server.baseUrl, code: server.issueCode('friend'), deviceName: '朋友', uploadLocalData: false);

    // B 自动拉到 A 之前本地勾选的 Todo；朋友账号隔离，看不到
    expect(repoB.todoStates('v1', 1)['v1-d1-t1'], isTrue);
    expect(LearningRepository(dbFriend).todoStates('v1', 1), isEmpty);

    // 等待双方 SSE 建立
    await _waitUntil(() => syncA.status.connection == SyncConnectionState.connected && syncB.status.connection == SyncConnectionState.connected);

    // 手机答卡后，在线电脑自动通过 SSE 更新
    deckA.createDeck('核心概念', id: 'd1');
    deckA.saveCard(id: 'c1', deckId: 'd1', front: 'Q1', back: 'A1');
    await _waitUntil(() => DeckRepository(dbB).card('c1') != null);

    final sess = revB.startSession();
    revB.submitRating(sessionId: sess, cardId: 'c1', actionToken: 'tok-1', rating: Rating.familiar);
    await _waitUntil(() => revA.state('c1')?.totalReviews == 1);
    expect(revA.history(cardId: 'c1').length, 1);
    expect(revA.state('c1')?.hasFsrsData, isTrue);
    expect(revA.state('c1')?.fsrsState, FsrsState.review.code);
    expect(revA.state('c1')?.fsrsStability, greaterThan(2.5));

    // 退出时仅停止原控制器，本机账号库和凭据均保留。
    syncB.deactivate();
    expect(syncB.isActive, isFalse);
    expect(DeckRepository(dbB).decks(), isNotEmpty);
    expect(syncB.activeToken, isNotNull);
  });

  test('断网连续勾选再取消重启补传 + 服务端已提交但丢响应的幂等重试', () async {
    final tmp = Directory.systemTemp.createTempSync('sync-restart-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final dbPath = '${tmp.path}${Platform.pathSeparator}learning.db';
    final cred = MemoryCredentialStore();

    // 首次配对后关闭控制器模拟离线操作并重启
    var db = LearningDatabase.open(dbPath);
    var sync = makeSync(db, cred: cred);
    await sync.pair(serverUrl: server.baseUrl, code: server.issueCode('me'), deviceName: '手机', uploadLocalData: false);
    sync.dispose();
    // 离线写入：先勾再取消
    final repoOffline = LearningRepository(db, now: () => server.now);
    repoOffline.setTodo('v1', 1, 'v1-d1-t1', true);
    repoOffline.setTodo('v1', 1, 'v1-d1-t1', false);
    expect(db.outboxCount(), 1); // 未发出的 pending 合并为最新操作
    db.close();

    // 重启打开数据库并同步，注入一次“服务端已提交但断开响应”
    db = LearningDatabase.open(dbPath);
    sync = SyncController(
      db: db,
      credentials: cred,
      client: SyncClient(),
      aiClient: LearningAiClient(SyncClient()),
      now: () => server.now,
      autoConnect: false,
    );
    addTearDown(() {
      sync.dispose();
      db.close();
    });
    server.dropNextPushResponseAfterCommit = true;
    await sync.syncNow(ensureDailyCards: false);
    expect(sync.status.connection, SyncConnectionState.error);
    expect(db.outboxCount(), 1); // 未确认保留在队列

    // 再次同步：同一 op_id 幂等重试，服务端返回 duplicate 且不重复推进版本
    await sync.syncNow(ensureDailyCards: false);
    expect(db.outboxCount(), 0);
    expect(db.serverVersionOf('todo_state', 'v1-d1-t1'), 1);
    expect(LearningRepository(db).todoStates('v1', 1)['v1-d1-t1'], isFalse);
  });

  test('并发离线答题均保留历史且排程以先到为准；跨设备修改可查看并解决冲突', () async {
    final dbA = LearningDatabase.inMemory();
    final dbB = LearningDatabase.inMemory();
    final syncA = makeSync(dbA);
    final syncB = makeSync(dbB);
    var disposedInitial = false;
    addTearDown(() {
      if (!disposedInitial) {
        syncA.dispose();
        syncB.dispose();
      }
      dbA.close();
      dbB.close();
    });

    await syncA.pair(serverUrl: server.baseUrl, code: server.issueCode('me'), deviceName: 'A', uploadLocalData: false);
    await syncB.pair(serverUrl: server.baseUrl, code: server.issueCode('me'), deviceName: 'B', uploadLocalData: false);
    await syncA.onAppResume();
    DeckRepository(dbA).createDeck('D', id: 'd1');
    DeckRepository(dbA).saveCard(id: 'c1', deckId: 'd1', front: '旧面', back: '旧背');
    await syncA.syncNow(ensureDailyCards: false);
    await syncB.syncNow(ensureDailyCards: false);

    // 暂时销毁自动监听，纯手动控制离线提交顺序
    syncA.dispose();
    syncB.dispose();
    disposedInitial = true;

    // 1. 并发答题：A 和 B 对同一张 c1 离线答题
    final revA = ReviewRepository(dbA, now: () => server.now);
    final revB = ReviewRepository(dbB, now: () => server.now.add(const Duration(seconds: 5)));
    revA.submitRating(sessionId: 'sA', cardId: 'c1', actionToken: 'act-A', rating: Rating.familiar);
    revB.submitRating(sessionId: 'sB', cardId: 'c1', actionToken: 'act-B', rating: Rating.forgot);

    // 2. 同记录内容修改冲突：A 和 B 改同一张卡片
    DeckRepository(dbA).saveCard(id: 'c1', deckId: 'd1', front: 'A 改的面', back: '旧背');
    DeckRepository(dbB).saveCard(id: 'c1', deckId: 'd1', front: 'B 改的面', back: '旧背');

    final credA = MemoryCredentialStore()
      ..write(syncTokenTarget(server.baseUrl, 'me'), server.tokens.keys.first);
    final credB = MemoryCredentialStore()
      ..write(syncTokenTarget(server.baseUrl, 'me'), server.tokens.keys.last);
    final syncA2 = SyncController(
      db: dbA,
      credentials: credA,
      client: SyncClient(),
      aiClient: LearningAiClient(SyncClient()),
      now: () => server.now,
      autoConnect: false,
    );
    final syncB2 = SyncController(
      db: dbB,
      credentials: credB,
      client: SyncClient(),
      aiClient: LearningAiClient(SyncClient()),
      now: () => server.now,
      autoConnect: false,
    );
    addTearDown(() {
      syncA2.dispose();
      syncB2.dispose();
    });

    await syncA2.syncNow(ensureDailyCards: false);
    await syncB2.syncNow(ensureDailyCards: false);
    await syncA2.syncNow(ensureDailyCards: false);

    // 排程以先到的 A 为准（familiar -> 毕业进入 review，learningRemaining=0），B 的历史保留但标明 schedule_applied=0
    expect(revB.state('c1')?.learningRemaining, 0);
    expect(revB.state('c1')?.fsrsState, FsrsState.review.code);
    final bLogs = revB.history(cardId: 'c1');
    expect(bLogs.length, 2);
    expect(bLogs.where((l) => l['action_token'] == 'act-B').first['schedule_applied'], 0);

    // 卡片内容冲突被记录，保留 B 本地并可查看
    expect(dbB.conflicts().length, 1);
    expect(dbB.conflicts().first['entity'], 'card');
    expect(DeckRepository(dbB).card('c1')?.front, 'B 改的面');

    // 选择「保留本机修改」后，重新提交覆盖服务端，双方一致
    await syncB2.resolveConflictKeepLocal('card', 'c1');
    await syncA2.syncNow(ensureDailyCards: false);
    expect(dbB.conflicts(), isEmpty);
    expect(DeckRepository(dbA).card('c1')?.front, 'B 改的面');
  });

  test('推迟超额回滚提示、拉取期间到达通知再拉一次、撤销设备断开并提示', () async {
    final db = LearningDatabase.inMemory();
    final sync = makeSync(db);
    addTearDown(() {
      sync.dispose();
      db.close();
    });

    await sync.pair(serverUrl: server.baseUrl, code: server.issueCode('me'), deviceName: '平板', uploadLocalData: false);
    await _waitUntil(() => sync.status.connection == SyncConnectionState.connected);

    // 服务端先用完 3 次历史推迟，模拟客户端离线推迟第 4 次 -> 服务端拒绝，客户端自动回滚并提示
    for (final dk in [20261215, 20261216, 20261217]) {
      final nextSeq = (server.seqByAccount['me'] ?? 0) + 1;
      server.seqByAccount['me'] = nextSeq;
      server.recordsByAccount.putIfAbsent('me', () => {})['postpone/pp-$dk'] = {
        'entity': 'postpone',
        'id': 'pp-$dk',
        'version': 1,
        'deleted': false,
        'data': {'day_key': dk, 'created_at': 1},
        'seq': nextSeq,
      };
    }
    db.upsertRecord('postpone', {'id': 'pp-20261218', 'day_key': 20261218, 'created_at': 2});
    await sync.syncNow(ensureDailyCards: false);
    expect(db.getRecord('postpone', 'pp-20261218'), isNull); // 已按服务端回滚
    expect(sync.status.lastNotice, contains('额度'));

    // 拉取期间到达新通知：当前拉取结束后再拉一次
    final gate = Completer<void>();
    server.holdNextPull = gate;
    final callsBefore = server.pullCallCount;
    final syncingFuture = sync.syncNow(ensureDailyCards: false);
    await _waitUntil(() => server.pullCallCount == callsBefore + 1);
    server.notifyChange('me'); // 在拉取进行中触发新通知
    await Future<void>.delayed(const Duration(milliseconds: 50));
    gate.complete();
    await syncingFuture;
    expect(server.pullCallCount, greaterThanOrEqualTo(callsBefore + 2));

    // 撤销设备后立即变为 revoked 状态
    server.revokeToken(sync.activeToken!);
    await _waitUntil(() => sync.status.connection == SyncConnectionState.revoked);
    expect(sync.status.lastError, contains('撤销'));
  });

  test('切换账号后忽略晚到的推送确认和拉取，切回原账号后从队列恢复', () async {
    final dir = Directory.systemTemp.createTempSync('sync-account-switch-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final paths = await AppPaths.init(overrideSupportDir: dir.path, overrideDefaultLibraryRoot: dir.path);
    final credentials = MemoryCredentialStore();
    final spaces = AccountSpaces.open(paths, credentials);
    addTearDown(spaces.dispose);
    final client = SyncClient();
    Future<AccountSpace> bind(String account) async {
      final result = await client.pair(serverUrl: server.baseUrl, code: server.issueCode(account), deviceName: account);
      spaces.addOrUpdateBinding(server.baseUrl, result, deviceName: account);
      return spaces.active;
    }
    final b = await bind('friend');
    final a = await bind('me');
    final dbA = LearningDatabase.open(a.learningDbFile);
    final dbB = LearningDatabase.open(b.learningDbFile);
    addTearDown(dbA.close);
    addTearDown(dbB.close);
    dbA.upsertRecord('deck', {'id': 'same', 'name': 'A'});
    dbB.upsertRecord('deck', {'id': 'same', 'name': 'B'}, enqueue: false);
    dbB.setMeta('cursor', '43');

    SyncController session(LearningDatabase db) {
      final ctl = SyncController(db: db, credentials: credentials, client: client, aiClient: LearningAiClient(client), autoConnect: false);
      addTearDown(ctl.dispose);
      spaces.onDeactivate = ctl.deactivate;
      return ctl;
    }
    final first = session(dbA);
    final holdAck = Completer<void>();
    server.holdNextPush = holdAck;
    final ack = first.syncNow(ensureDailyCards: false);
    await _waitUntil(() => server.recordsByAccount['me']?['deck/same'] != null);
    spaces.switchTo(b);
    final friend = session(dbB);
    holdAck.complete();
    await ack;
    expect(dbA.outbox().single.state, 'inflight');
    expect(friend.status.accountId, 'friend');
    expect(dbB.meta('cursor'), '43');
    expect(dbB.getRecord('deck', 'same')?['name'], 'B');

    spaces.switchTo(a);
    final resumed = session(dbA);
    await resumed.syncNow(ensureDailyCards: false);
    expect(dbA.outboxCount(), 0);
    expect(dbA.serverVersionOf('deck', 'same'), 1);
    final oldCursor = dbA.meta('cursor');
    final token = resumed.activeToken!;
    await client.push(serverUrl: server.baseUrl, token: token, ops: [
      {'op_id': 'test-remote-addition', 'kind': 'upsert', 'base_version': 0, 'entity': 'deck', 'record_id': 'remote', 'payload': {'name': 'A 的云端资料'}},
    ]);
    final holdPull = Completer<void>();
    server.holdNextPull = holdPull;
    final pull = resumed.syncNow(ensureDailyCards: false);
    await _waitUntil(() => server.holdNextPull == null);
    spaces.switchTo(b);
    holdPull.complete();
    await pull;
    expect(dbA.meta('cursor'), oldCursor);
    expect(dbA.getRecord('deck', 'remote'), isNull);
    expect(dbB.meta('cursor'), '43');
    expect(dbB.getRecord('deck', 'remote'), isNull);
  });

  test('闪卡推送遇瞬时 503 后自动退避重试成功，无需手动重新同步', () async {
    final db = LearningDatabase.inMemory();
    final client = SyncClient();
    final sync = SyncController(
      db: db,
      credentials: MemoryCredentialStore(),
      client: client,
      aiClient: LearningAiClient(client),
      now: () => server.now,
      autoConnect: true,
      autoRetry: true,
      debounceDuration: const Duration(milliseconds: 20),
      retryDelays: const [Duration(milliseconds: 50), Duration(milliseconds: 80)],
    );
    addTearDown(() {
      sync.dispose();
      client.close();
      db.close();
    });

    await sync.pair(serverUrl: server.baseUrl, code: server.issueCode('me'), deviceName: '手机', uploadLocalData: false);
    await _waitUntil(() => sync.status.connection == SyncConnectionState.connected);

    DeckRepository(db, now: () => server.now).createDeck('测试卡组', id: 'd1');
    DeckRepository(db, now: () => server.now).saveCard(id: 'c1', deckId: 'd1', front: 'Q1', back: 'A1');
    await _waitUntil(() => db.outboxCount() == 0);

    // 注入 2 次连续 503 瞬时失败，模拟弱网/代理抖动；不应需要手动点同步
    server.failNextPushCount = 2;
    final rev = ReviewRepository(db, now: () => server.now);
    final sess = rev.startSession();
    rev.submitRating(sessionId: sess, cardId: 'c1', actionToken: 'retry-act-1', rating: Rating.familiar);

    await _waitUntil(() =>
        db.outboxCount() == 0 &&
        server.recordsByAccount['me']?['review_state/c1'] != null &&
        sync.status.connection == SyncConnectionState.connected);
    expect(sync.status.lastError, isNull);
  });

  test('每日新卡 AI 生成阻塞期间闪卡答题仍并行实时推送，且 generating 自动重试收口', () async {
    final db = LearningDatabase.inMemory();
    final client = SyncClient();
    final sync = SyncController(
      db: db,
      credentials: MemoryCredentialStore(),
      client: client,
      aiClient: LearningAiClient(client),
      now: () => server.now,
      autoConnect: true,
      autoRetry: true,
      autoDailyCards: true,
      debounceDuration: const Duration(milliseconds: 20),
      retryDelays: const [Duration(milliseconds: 40)],
      dailyRetryDelays: const [Duration(milliseconds: 60), Duration(milliseconds: 60)],
    );
    addTearDown(() {
      sync.dispose();
      client.close();
      db.close();
    });

    final repo = LearningRepository(db, now: () => server.now);
    final sampleMd = File('test/fixtures/sample_plan.md').readAsStringSync();
    final plan = repo.importPlan(sampleMd);
    repo.selectPlan(plan.id, learningDayKey(server.now));
    DeckRepository(db, now: () => server.now).createDeck('测试卡组', id: 'd1');
    DeckRepository(db, now: () => server.now).saveCard(id: 'c1', deckId: 'd1', front: 'Q1', back: 'A1');

    final ensureEntered = Completer<void>();
    final ensureGate = Completer<void>();
    final dayKey = learningDayKey(server.now);
    server.dailyEnsureEntered = ensureEntered;
    server.holdNextDailyEnsure = ensureGate;
    server.queuedDailyEnsureResponses.addAll([
      {'day_key': dayKey, 'status': 'generating', 'card_ids': <String>[]},
      {'day_key': dayKey, 'status': 'ready', 'card_ids': <String>['daily-$dayKey-1']},
    ]);

    final pairFuture = sync.pair(
      serverUrl: server.baseUrl,
      code: server.issueCode('me'),
      deviceName: '平板',
      uploadLocalData: true,
    );
    await ensureEntered.future;

    // 每日新卡 AI 接口仍处于阻塞态，但此时答题必须能立即并行推送，不等待 AI 返回
    final rev = ReviewRepository(db, now: () => server.now);
    final sess = rev.startSession();
    rev.submitRating(sessionId: sess, cardId: 'c1', actionToken: 'parallel-act-1', rating: Rating.familiar);
    await _waitUntil(() => server.recordsByAccount['me']?['review_state/c1'] != null);
    expect(ensureGate.isCompleted, isFalse);

    ensureGate.complete();
    await pairFuture;

    await _waitUntil(() => sync.status.dailyBatchStatus == 'ready' && db.getRecord('card_batch', 'batch-$dayKey') != null);
    expect(server.dailyEnsureCallCount, greaterThanOrEqualTo(2));
  });

  test('答完闪卡立刻切后台（防抖尚未触发）仍尽力补推，不丢失云端同步', () async {
    final db = LearningDatabase.inMemory();
    final client = SyncClient();
    final sync = SyncController(
      db: db,
      credentials: MemoryCredentialStore(),
      client: client,
      aiClient: LearningAiClient(client),
      now: () => server.now,
      autoConnect: true,
      debounceDuration: const Duration(seconds: 5),
    );
    addTearDown(() {
      sync.dispose();
      client.close();
      db.close();
    });

    await sync.pair(serverUrl: server.baseUrl, code: server.issueCode('me'), deviceName: '手机', uploadLocalData: false);
    await _waitUntil(() => sync.status.connection == SyncConnectionState.connected);

    DeckRepository(db, now: () => server.now).createDeck('测试卡组', id: 'd1');
    DeckRepository(db, now: () => server.now).saveCard(id: 'c1', deckId: 'd1', front: 'Q1', back: 'A1');
    await sync.syncNow(ensureDailyCards: false, includeLibrary: false);

    final rev = ReviewRepository(db, now: () => server.now);
    final sess = rev.startSession();
    rev.submitRating(sessionId: sess, cardId: 'c1', actionToken: 'pause-act-1', rating: Rating.familiar);
    // 在 5 秒防抖到期前立刻切后台，onAppPause 应尽力补推而不是丢弃待发闪卡
    sync.onAppPause();

    await _waitUntil(() => db.outboxCount() == 0 && server.recordsByAccount['me']?['review_state/c1'] != null);
  });

  test('SSE 心跳超时看门狗自动检测静默断连并重建实时连接', () async {
    final db = LearningDatabase.inMemory();
    final client = SyncClient(sseIdleTimeout: const Duration(milliseconds: 180));
    final sync = SyncController(
      db: db,
      credentials: MemoryCredentialStore(),
      client: client,
      aiClient: LearningAiClient(client),
      now: () => server.now,
      autoConnect: true,
    );
    addTearDown(() {
      sync.dispose();
      client.close();
      db.close();
    });

    await sync.pair(serverUrl: server.baseUrl, code: server.issueCode('me'), deviceName: '电脑', uploadLocalData: false);
    await _waitUntil(() => sync.status.connection == SyncConnectionState.connected);
    expect(server.sseOpenCount, 1);
    // FakeServer 不发 : ping，超过 180ms 后心跳看门狗应主动断开并触发重连
    await _waitUntil(() => sync.status.connection == SyncConnectionState.disconnected);
    expect(sync.status.lastError, contains('心跳超时'));
    await _waitUntil(() => server.sseOpenCount >= 2 && sync.status.connection == SyncConnectionState.connected);
  });

  test('默认关闭云端自动生成闪卡：配对、选路线、同步与手动调用均不请求 daily-cards/ensure', () async {
    final db = LearningDatabase.inMemory();
    final client = SyncClient();
    final sync = SyncController(
      db: db,
      credentials: MemoryCredentialStore(),
      client: client,
      aiClient: LearningAiClient(client),
      now: () => server.now,
      autoConnect: true,
      debounceDuration: const Duration(milliseconds: 20),
    );
    addTearDown(() {
      sync.dispose();
      client.close();
      db.close();
    });

    final repo = LearningRepository(db, now: () => server.now);
    final sampleMd = File('test/fixtures/sample_plan.md').readAsStringSync();
    final plan = repo.importPlan(sampleMd);
    repo.selectPlan(plan.id, learningDayKey(server.now));

    await sync.pair(
      serverUrl: server.baseUrl,
      code: server.issueCode('me'),
      deviceName: '电脑',
      uploadLocalData: true,
    );
    await _waitUntil(() => sync.status.connection == SyncConnectionState.connected);
    await sync.syncNow();
    final retryRes = await sync.retryDailyCards();

    expect(retryRes, isNull);
    expect(server.dailyEnsureCallCount, 0);
    expect(sync.status.dailyBatchStatus, isNull);
  });
}
