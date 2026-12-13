import 'dart:convert';

import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/features/flashcards/deck_repository.dart';
import 'package:flstudy/features/flashcards/models.dart';
import 'package:flstudy/features/flashcards/review_repository.dart';
import 'package:flstudy/features/learning/learning_ai_client.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/sync/sync_client.dart';
import 'package:flstudy/features/sync/sync_controller.dart';
import 'package:flutter_test/flutter_test.dart';

class _LimitedClient extends SyncClient {
  final batches = <List<String>>[];
  int pulls = 0;
  bool legacy = true;
  final reviewBases = <int>[];

  @override
  Future<ServerAccountInfo> me({required String serverUrl, required String token}) async {
    if (legacy) throw SyncApiException(404, '没有服务能力接口');
    return const ServerAccountInfo(
      accountId: 'demo', accountName: 'demo', deviceId: 'test', head: 0, dayKey: 20261201,
      capabilities: {'learning_groups', 'review_predecessor'},
    );
  }

  @override
  Future<List<PushOpResult>> push({
    required String serverUrl,
    required String token,
    required List<Map<String, Object?>> ops,
  }) async {
    final ids = [for (final op in ops) op['record_id'] as String];
    batches.add(ids);
    expect(utf8.encode(jsonEncode({'ops': ops})).length, lessThanOrEqualTo(2 * 1024 * 1024));
    if (ids.contains('big')) throw SyncApiException(413, '超出限制');
    final answers = ops.where((op) => op['kind'] == 'review');
    if (legacy && answers.isNotEmpty) {
      expect(answers.length, 1);
      expect(answers.single.containsKey('predecessor_id'), isFalse);
      reviewBases.add(answers.single['base_version'] as int);
    }
    return [
      for (final op in ops)
        PushOpResult(opId: op['op_id'] as String, status: op['kind'] == 'review' ? 'superseded' : 'ok', version: 1),
    ];
  }

  @override
  Future<PullResult> pull({
    required String serverUrl,
    required String token,
    required int since,
    int limit = 500,
  }) async {
    pulls++;
    return const PullResult(changes: [], cursor: 1, head: 1, more: false);
  }
}

void main() {
  late LearningDatabase db;
  late _LimitedClient client;
  setUp(() {
    db = LearningDatabase.inMemory();
    addTearDown(db.close);
    client = _LimitedClient();
  });

  SyncController controller({bool bound = false}) {
    const url = 'https://example.invalid';
    final credentials = MemoryCredentialStore();
    if (bound) {
      db.setMeta('server_url', url);
      db.setMeta('account_id', 'demo');
      credentials.write(syncTokenTarget(url, 'demo'), 'device');
    }
    final sync = SyncController(
      db: db,
      credentials: credentials,
      client: client,
      aiClient: LearningAiClient(client),
      autoConnect: false,
    );
    addTearDown(sync.dispose);
    return sync;
  }

  test('离线答题的过期分支在跨批次提交时不能借用其他设备的版本', () {
    final repo = ReviewRepository(db);
    for (var i = 0; i < 3; i++) {
      repo.submitRating(sessionId: 'session', cardId: 'card', actionToken: 'act-$i', rating: Rating.familiar);
    }
    final ops = db.readyBatch();
    expect(ops.length, 3);
    expect(ops[1].predecessorId, ops.first.opId);
    expect(ops[2].predecessorId, ops[1].opId);
    db.setServerVersion('review_state', 'card', 7);
    expect(db.readyBatch().first.baseVersion, 0);
    for (final op in ops.take(2)) {
      db.acknowledge(op, -1);
      expect(db.readyBatch().first.baseVersion, -1);
      expect(db.readyBatch().first.predecessorId, isNull);
    }
  });

  test('展示后排程被更改时，只保留作答历史', () {
    final repo = ReviewRepository(db);
    final displayed = repo.snapshot('card');
    repo.submitRating(sessionId: 'a', cardId: 'card', actionToken: 'first', rating: Rating.familiar);
    final winner = db.recordPayload('review_state', 'card');
    final answer = repo.submitRating(sessionId: 'b', cardId: 'card', actionToken: 'second',
        rating: Rating.familiar, displayed: displayed);
    expect(answer.decision, isNull);
    expect(db.recordPayload('review_state', 'card'), winner);
    expect(db.readyBatch().last.kind, 'upsert');
    expect(db.readyBatch().last.payload['schedule_applied'], 0);
  });

  test('先过滤冲突链再分页，百条阻塞项后仍能上传独立记录', () {
    final decks = DeckRepository(db);
    for (var i = 0; i < 101; i++) {
      decks.createDeck('离线', id: 'd-$i');
      db.setOpState(db.outbox(limit: 500).last.seq, 'conflict');
      decks.renameDeck('d-$i', '又修改');
    }
    decks.createDeck('可以上传', id: 'ready');
    expect(db.readyBatch().single.recordId, 'ready');
  });

  test('导入冲突与同步冲突并存，采用导入数据也会进入上传队列', () async {
    final sync = controller();
    DeckRepository(db).createDeck('本机', id: 'x');
    final local = db.recordPayload('deck', 'x')!;
    db.setOpState(db.readyBatch().single.seq, 'conflict');
    for (final source in ['sync', 'import']) {
      db.recordConflict(entity: 'deck', recordId: 'x', local: local,
          server: {...local, 'name': source}, serverVersion: 0, source: source);
    }
    expect(db.conflicts(), hasLength(2));
    await sync.resolveConflictUseServer('deck', 'x', source: 'import');
    expect(db.conflicts().single['source'], 'sync');
    expect(db.getRecord('deck', 'x')!['name'], 'import');
    expect(db.outbox().single.payload['name'], 'import');
    expect(db.readyBatch(), isEmpty);
    await sync.resolveConflictKeepLocal('deck', 'x');
    expect(db.conflicts(), isEmpty);
    expect(db.readyBatch().last.payload['name'], 'import');
  });

  test('旧服务端上连续答题分开提交，路线修订留在本机，升级后整组重试', () async {
    final sync = controller(bound: true);
    final repo = ReviewRepository(db);
    for (var i = 0; i < 3; i++) {
      repo.submitRating(sessionId: 'session', cardId: 'card', actionToken: 'act-$i', rating: Rating.familiar);
    }
    db.revisionTransaction(() {
      for (final id in ['revision-instance-example-new', 'instance-example', 'current']) {
        db.enqueueOp(entity: 'plan_state', recordId: id, kind: 'upsert', payload: {'version_id': 'new'});
      }
    });
    DeckRepository(db).createDeck('正常', id: 'good');
    await sync.syncNow(ensureDailyCards: false);
    expect(client.reviewBases, [0, -1, -1]);
    expect(client.batches.last, ['good']);
    expect(db.outbox(states: {'upgrade'}), hasLength(3));
    expect(sync.status.lastError, contains('升级'));
    expect(client.pulls, 1);
    client.legacy = false;
    await sync.syncNow(ensureDailyCards: false);
    expect(client.batches.last, ['revision-instance-example-new', 'instance-example', 'current']);
    expect(db.outboxCount(), 0);
    expect(sync.status.lastError, isNull);
  });

  test('按 UTF-8 字节分批，413 拆包后隔离单条超限并继续拉取', () async {
    final sync = controller(bound: true);
    final decks = DeckRepository(db);
    for (final id in ['one', 'two']) {
      decks.createDeck(id, id: id, description: '中' * 360000);
    }
    decks.createDeck('超限', id: 'big');
    decks.createDeck('正常', id: 'good');
    await sync.syncNow(ensureDailyCards: false);
    expect(client.batches.first, ['one']);
    expect(client.batches[1], ['two', 'big', 'good']);
    expect(client.batches.last, ['good']);
    expect(db.outbox(states: {'oversize'}).single.recordId, 'big');
    expect(db.readyBatch(), isEmpty);
    expect(sync.status.lastError, contains('big'));
    expect(client.pulls, 1);
  });
}
