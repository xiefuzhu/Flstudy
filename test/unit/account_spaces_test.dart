import 'dart:io';

import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/core/paths.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/sync/account_spaces.dart';
import 'package:flstudy/features/sync/sync_client.dart';
import 'package:flstudy/features/sync/sync_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

const _server = 'https://sync.example.invalid';

PairResult _pair(String id, {String? name}) => PairResult(
  token: 'test-$id',
  deviceId: 'device-$id',
  accountId: id,
  accountName: name ?? id,
);

void _seedLearning(LearningDatabase db) {
  db.setMeta('cursor', '17');
  db.upsertRecord('deck', {'id': 'same-id', 'name': '旧牌组'});
  db.upsertRecord('todo_state', {'id': 'todo'});
  db.setOpState(db.outbox().first.seq, 'inflight');
  db.setOpState(db.outbox().last.seq, 'conflict');
  db.recordConflict(
    entity: 'todo_state',
    recordId: 'todo',
    local: {'done': 1},
    server: {'done': 0},
    serverVersion: 2,
  );
}

void _expectSeedLearning(LearningDatabase db) {
  expect(db.getRecord('deck', 'same-id')?['name'], '旧牌组');
  expect(db.getRecord('todo_state', 'todo'), isNotNull);
  expect(db.outbox().single.state, 'inflight');
  expect(db.outbox(states: {'conflict'}).single.recordId, 'todo');
  expect(db.conflicts().single['record_id'], 'todo');
}

void main() {
  late Directory temp;
  late AppPaths paths;
  late MemoryCredentialStore credentials;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('flstudy-accounts-');
    paths = await AppPaths.init(
      overrideSupportDir: temp.path,
      overrideDefaultLibraryRoot: p.join(temp.path, 'documents'),
    );
    credentials = MemoryCredentialStore();
    await credentials.warmUp();
  });

  tearDown(() => temp.deleteSync(recursive: true));

  test('账号切换保留队列和同名记录；重新配对更换会话但不重置游标', () {
    final spaces = AccountSpaces.open(paths, credentials);
    addTearDown(spaces.dispose);
    final offline = spaces.active;
    expect(offline.isBound, isFalse);
    final deactivated = <AccountSpace>[];
    spaces.onDeactivate = () => deactivated.add(spaces.active);

    spaces.addOrUpdateBinding(' $_server/// ', _pair('a'), deviceName: '平板');
    final a = spaces.active;
    expect(a.serverUrl, _server);
    expect(spaces.isCurrent(offline), isFalse);
    expect(deactivated, [offline]);
    expect(a.learningDbFile, isNot(paths.learningDbFile));
    expect(a.uiStateFile, isNot(paths.stateFile));
    final dbA = LearningDatabase.open(a.learningDbFile);
    try {
      _seedLearning(dbA);
    } finally {
      dbA.close();
    }
    expect(spaces.pendingCount(a), 2);

    spaces.addOrUpdateBinding(_server, _pair('b'), deviceName: '桌面');
    final b = spaces.active;
    expect(b.key, isNot(a.key));
    expect(b.libraryDir, isNot(a.libraryDir));
    expect(b.packageDir, isNot(a.packageDir));
    final dbB = LearningDatabase.open(b.learningDbFile);
    try {
      expect(dbB.getRecord('deck', 'same-id'), isNull);
      dbB.upsertRecord('deck', {'id': 'same-id', 'name': 'B 的牌组'});
    } finally {
      dbB.close();
    }

    spaces.switchTo(a);
    expect(spaces.active.key, a.key);
    expect(spaces.isCurrent(a), isFalse);
    final previous = spaces.active;
    spaces.addOrUpdateBinding(
      _server,
      _pair('a', name: '新名称'),
      deviceName: '新设备',
    );
    expect(spaces.isCurrent(previous), isFalse);
    expect(spaces.active.accountName, '新名称');
    expect(deactivated, [offline, a, b, previous]);
    final rebound = LearningDatabase.open(spaces.active.learningDbFile);
    try {
      _expectSeedLearning(rebound);
      expect(rebound.meta('cursor'), '17');
      expect(rebound.meta('device_name'), '新设备');
    } finally {
      rebound.close();
    }

    expect(() => spaces.remove(a), throwsStateError);
    spaces.signOut();
    expect(spaces.active.key, offline.key);
    expect(spaces.isCurrent(offline), isFalse);
    expect(credentials.read(syncTokenTarget(_server, 'a')), _pair('a').token);
    final reopened = AccountSpaces.open(paths, credentials);
    addTearDown(reopened.dispose);
    expect(reopened.active.isBound, isFalse);
    expect(reopened.savedAccounts.map((space) => space.accountId), ['a', 'b']);
    reopened.remove(a);
    expect(Directory(a.directory).existsSync(), isFalse);
    expect(credentials.read(syncTokenTarget(_server, 'a')), isNull);
    expect(credentials.read(syncTokenTarget(_server, 'b')), _pair('b').token);
    expect(Directory(b.directory).existsSync(), isTrue);
  });

  test('相同账号 ID 在不同服务仍使用独立空间', () {
    final spaces = AccountSpaces.open(paths, credentials);
    addTearDown(spaces.dispose);
    spaces.addOrUpdateBinding(_server, _pair('a'), deviceName: '测试');
    final first = spaces.active;
    spaces.addOrUpdateBinding(
      'http://sync.example.invalid',
      _pair('a'),
      deviceName: '测试',
    );
    expect(spaces.active.key, isNot(first.key));
    expect(spaces.savedAccounts, hasLength(2));
  });

  test('旧学习库从 WAL 快照迁入原绑定，文档库仅迁入离线空间', () {
    final oldLearning = LearningDatabase.open(paths.learningDbFile);
    addTearDown(oldLearning.close);
    _seedLearning(oldLearning);
    oldLearning.setMeta('server_url', _server);
    oldLearning.setMeta('account_id', 'legacy');
    oldLearning.setMeta('account_name', '旧账号');
    oldLearning.setMeta('device_id', 'legacy-device');
    credentials.write(syncTokenTarget(_server, 'legacy'), 'legacy-test-token');
    final oldDocuments = AppDatabase.open(paths.dbFile);
    addTearDown(oldDocuments.close);
    oldDocuments.db.execute(
      "INSERT INTO chat_session (id, title) VALUES ('chat', '旧会话')",
    );
    oldDocuments.db.execute(
      "INSERT INTO chat_message (session_id, content) VALUES ('chat', '旧消息')",
    );
    oldDocuments.db.execute("INSERT INTO chunk (text) VALUES ('旧索引')");
    oldDocuments.saveReadingPosition('lib', 'v1', 'page', 'heading', 0.5);
    File(paths.settingsFile).writeAsStringSync('{"theme":"dark"}');
    File(paths.stateFile).writeAsStringSync('{"windowWidth":900}');

    final spaces = AccountSpaces.open(paths, credentials);
    addTearDown(spaces.dispose);
    final legacy = spaces.active;
    expect(legacy.accountId, 'legacy');
    final copiedLearning = LearningDatabase.open(legacy.learningDbFile);
    try {
      _expectSeedLearning(copiedLearning);
      expect(copiedLearning.meta('cursor'), '17');
      expect(copiedLearning.meta('device_id'), 'legacy-device');
    } finally {
      copiedLearning.close();
    }
    expect(File(legacy.dbFile).existsSync(), isFalse);
    spaces.signOut();
    expect(File(spaces.active.learningDbFile).existsSync(), isFalse);
    final copiedDocuments = AppDatabase.open(spaces.active.dbFile);
    try {
      for (final table in [
        'chat_message',
        'chat_session',
        'chunk',
        'reading_position',
      ]) {
        expect(
          copiedDocuments.db
              .select('SELECT COUNT(*) AS n FROM $table')
              .single['n'],
          1,
        );
      }
    } finally {
      copiedDocuments.close();
    }
    expect(File(paths.settingsFile).readAsStringSync(), '{"theme":"dark"}');
    expect(File(paths.stateFile).readAsStringSync(), '{"windowWidth":900}');
    expect(oldLearning.meta('account_id'), 'legacy');
    _expectSeedLearning(oldLearning);
    expect(
      oldDocuments.db.select('SELECT * FROM chat_message').single['content'],
      '旧消息',
    );

    spaces.remove(legacy);
    final reopened = AccountSpaces.open(paths, credentials);
    addTearDown(reopened.dispose);
    expect(reopened.active.isBound, isFalse);
    expect(reopened.savedAccounts, isEmpty);
    expect(Directory(legacy.directory).existsSync(), isFalse);
    expect(File(paths.learningDbFile).existsSync(), isTrue);
  });

  test('残缺的绑定只迁入离线库并清除副本同步身份；重跑不覆盖目标', () {
    final old = LearningDatabase.open(paths.learningDbFile);
    addTearDown(old.close);
    _seedLearning(old);
    old.setMeta('server_url', _server);
    old.setMeta('account_id', 'ambiguous');
    final spaces = AccountSpaces.open(paths, credentials);
    addTearDown(spaces.dispose);
    expect(spaces.active.isBound, isFalse);
    expect(spaces.savedAccounts, isEmpty);
    final copied = LearningDatabase.open(spaces.active.learningDbFile);
    try {
      _expectSeedLearning(copied);
      expect(copied.db.select('SELECT * FROM sync_meta'), isEmpty);
      copied.upsertRecord('deck', {'id': 'after-migration', 'name': '新改动'});
    } finally {
      copied.close();
    }
    expect(old.meta('server_url'), _server);
    expect(old.meta('account_id'), 'ambiguous');
    expect(old.meta('cursor'), '17');

    // 模拟库已放入目标、但进程还未保存迁移清单就中断。
    File(paths.accountSpacesFile).deleteSync();
    final reopened = AccountSpaces.open(paths, credentials);
    addTearDown(reopened.dispose);
    final reopenedDb = LearningDatabase.open(reopened.active.learningDbFile);
    try {
      expect(reopenedDb.getRecord('deck', 'after-migration')?['name'], '新改动');
      expect(reopenedDb.db.select('SELECT * FROM sync_meta'), isEmpty);
    } finally {
      reopenedDb.close();
    }
  });
}
