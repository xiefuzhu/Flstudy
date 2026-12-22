import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/features/ai/ai_controller.dart';
import 'package:flstudy/features/ai/client/openai_client.dart';
import 'package:flstudy/features/ai/history/chat_history.dart';
import 'package:flstudy/features/library/library_activity.dart';
import 'package:flstudy/features/library/library_controller.dart';
import 'package:flstudy/features/library/models.dart';
import 'package:flstudy/features/reader/navigation/navigation_controller.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:flstudy/features/settings/settings_model.dart';
import 'package:flstudy/features/settings/settings_store.dart';
import 'package:flstudy/features/sync/offline_document_import.dart';
import 'package:flstudy/features/window/ui_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

const _document = (libraryId: 'cloud-library', documentId: 'document');
const _oldLocation = DocLocation(
  libKey: 'old',
  versionId: 'v1',
  page: 'before.md',
);
const _newLocation = DocLocation(
  libKey: 'local',
  versionId: 'v2',
  page: 'after.md',
);
const _session = ChatSessionModel(
  id: 'session',
  title: '问题',
  scope: ChatScope(all: true),
  createdAt: 100,
  updatedAt: 100,
);
const _question = ChatMessageModel(
  stableId: 'question',
  sessionId: 'session',
  role: 'user',
  content: '问题',
  createdAt: 100,
);
const _citation = ChatCitation(
  index: 1,
  libKey: 'old',
  libName: '知识库',
  versionId: 'v1',
  page: 'before.md',
  anchor: 'intro',
  title: '文章',
  breadcrumb: '简介',
  snippet: '片段',
  document: _document,
);
const _answer = ChatMessageModel(
  stableId: 'answer',
  sessionId: 'session',
  role: 'assistant',
  content: '回答 [1]',
  reasoning: '推理',
  citations: [_citation],
  createdAt: 101,
);

void main() {
  test('确认导入离线文档历史可重跑，已有阅读位置和原库保留', () {
    final dir = Directory.systemTemp.createTempSync('flstudy-offline-history-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = p.join(dir.path, 'offline.db');
    final offline = AppDatabase.open(file);
    offline.saveReadingPosition('old', 'v1', 'before.md', '旧锚点', 0.3);
    final oldHistory = ChatHistoryRepo(offline);
    oldHistory.upsertSession(const ChatSessionModel(id: 'session', title: '旧问答', scope: ChatScope(), createdAt: 100, updatedAt: 101));
    oldHistory.addMessage(const ChatMessageModel(stableId: 'legacy-message', sessionId: 'session', role: 'user', content: '旧问题', createdAt: 100));
    offline.close();
    final target = AppDatabase.inMemory();
    addTearDown(target.close);
    target.saveReadingPosition('old', 'v1', 'before.md', '目标位置', 0.8);
    final import = OfflineDocumentImport.read(file)!;
    expect(import.importInto(target, null), 1);
    expect(import.importInto(target, null), 0);
    expect(target.readingPosition('old', 'v1', 'before.md')!.anchor, '目标位置');
    expect(ChatHistoryRepo(target).listSessions().single.title, '旧问答');
    expect(LibraryActivity(target).pending().single.payload['content'], '旧问题');
    final source = AppDatabase.open(file);
    try {
      expect(source.readingPosition('old', 'v1', 'before.md')!.anchor, '旧锚点');
      expect(ChatHistoryRepo(source).listSessions().single.id, 'session');
    } finally {
      source.close();
    }
  });

  test('升级 v1 后保留本机阅读位置、历史引用和全文索引，并生成持久消息 ID', () {
    final dir = Directory.systemTemp.createTempSync(
      'flstudy_activity_migration',
    );
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = p.join(dir.path, 'docs.sqlite');
    final v1 = sqlite3.open(path);
    v1.execute('''
      CREATE TABLE schema_meta (key TEXT PRIMARY KEY, value TEXT);
      INSERT INTO schema_meta VALUES ('schema_version', '1');
      CREATE TABLE reading_position (
        lib_id TEXT, version_id TEXT, page_path TEXT, anchor TEXT, offset_ratio REAL, updated_at INTEGER,
        PRIMARY KEY (lib_id, version_id, page_path)
      );
      CREATE TABLE chat_session (id TEXT PRIMARY KEY, title TEXT, scope TEXT, created_at INTEGER, updated_at INTEGER);
      CREATE TABLE chat_message (id INTEGER PRIMARY KEY, session_id TEXT, role TEXT, content TEXT, citations TEXT, created_at INTEGER);
      CREATE TABLE chunk (
        id INTEGER PRIMARY KEY, lib_id TEXT, version_id TEXT, page_path TEXT, lang TEXT,
        anchor TEXT, breadcrumb TEXT, text TEXT, content_hash TEXT, embed_model TEXT, dim INTEGER,
        vector BLOB, updated_at INTEGER
      );
      INSERT INTO reading_position VALUES ('old', 'v1', 'before.md', 'intro', 0.5, 10);
      INSERT INTO chat_session VALUES ('session', '旧会话', NULL, 100, 101);
      INSERT INTO chunk (id, text) VALUES (1, '保留的索引');
    ''');
    v1.execute('INSERT INTO chat_message VALUES (1, ?, ?, ?, ?, ?)', [
      'session',
      'assistant',
      '旧回答',
      jsonEncode([
        _citation.toJson()
          ..remove('document_id')
          ..remove('library_id'),
      ]),
      101,
    ]);
    v1.close();

    final migrated = AppDatabase.open(path);
    final oldMessage = ChatHistoryRepo(migrated).loadMessages('session').single;
    expect(oldMessage.stableId, matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(oldMessage.reasoning, '');
    expect(oldMessage.citations.single.page, 'before.md');
    expect(oldMessage.citations.single.anchor, 'intro');
    expect(migrated.readingPosition('old', 'v1', 'before.md'), (
      anchor: 'intro',
      ratio: 0.5,
    ));
    expect(
      migrated.db.select('SELECT text FROM chunk').single['text'],
      '保留的索引',
    );
    expect(LibraryActivity(migrated).pending(), isEmpty);
    migrated.close();

    final reopened = AppDatabase.open(path);
    addTearDown(reopened.close);
    expect(
      ChatHistoryRepo(reopened).loadMessages('session').single.stableId,
      oldMessage.stableId,
    );
  });

  test('阅读位置按文档 ID 合并，确认旧操作时保留后来产生的队列项', () {
    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final activity = LibraryActivity(db);
    activity.saveReadingPosition(
      location: _oldLocation,
      document: null,
      anchor: 'offline',
      ratio: 0.2,
      updatedAt: 5,
    );
    expect(activity.pending(), isEmpty);
    expect(db.readingPosition('old', 'v1', 'before.md')?.anchor, 'offline');
    activity.saveReadingPosition(
      location: _oldLocation,
      document: _document,
      anchor: 'intro',
      ratio: 0.2,
      updatedAt: 10,
    );
    final first = activity.pending().single;
    expect(first.payload, isNot(contains('page')));
    activity.saveReadingPosition(
      location: _newLocation,
      document: _document,
      anchor: 'next',
      ratio: 0.5,
      updatedAt: 30,
    );
    final second = activity.pending().last;
    activity.applyReadingPosition(_reading('remote', 'late', 35));
    activity.applyReadingPosition(first);
    activity.applyReadingPosition(second);
    activity.saveReadingPosition(
      location: _newLocation,
      document: _document,
      anchor: 'stale scroll',
      ratio: 0,
      updatedAt: 34,
    );
    activity.acknowledge([first.opId, first.opId]);
    expect(activity.pending().map((o) => o.opId), [second.opId]);
    expect(activity.readingPosition(_document), (
      anchor: 'late',
      ratio: 0.5,
      updatedAt: 35,
    ));
  });

  test('问答整轮原子提交，稳定 ID 重放去重并使用文档 ID 定位引用', () {
    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final activity = LibraryActivity(db);
    final repo = ChatHistoryRepo(db);
    db.db.execute("""
      CREATE TRIGGER abort_answer BEFORE INSERT ON library_activity_outbox
      WHEN new.op_id='answer' BEGIN SELECT raise(ABORT, '队列故障'); END;
    """);
    expect(
      () => repo.addCompletedTurn(_session, _question, _answer),
      throwsA(isA<SqliteException>()),
    );
    expect(repo.listSessions(), isEmpty);
    expect(repo.loadMessages(_session.id), isEmpty);
    expect(activity.pending(), isEmpty);
    db.db.execute('DROP TRIGGER abort_answer');
    repo.addCompletedTurn(_session, _question, _answer);
    repo.addCompletedTurn(_session, _question, _answer);
    final pending = activity.pending();
    expect(pending.map((o) => o.opId), ['question', 'answer']);
    expect(
      (pending.last.payload['citations'] as List).single,
      containsPair('document_id', 'document'),
    );
    expect(
      (pending.last.payload['citations'] as List).single,
      isNot(contains('page')),
    );

    final target = AppDatabase.inMemory();
    addTearDown(target.close);
    var downloaded = false;
    final resolver = LibraryDocumentResolver(
      identify: (_) => _document,
      locate: (id) => downloaded && id == _document ? _newLocation : null,
    );
    final remote = ChatHistoryRepo(target, documentResolver: resolver);
    for (final op in [...pending.reversed, ...pending]) {
      remote.applyRemoteMessage(LibraryActivityOperation.fromJson(op.toJson()));
    }
    expect(remote.listSessions().single.updatedAt, 101);
    expect(remote.loadMessages(_session.id).map((m) => m.stableId), [
      'question',
      'answer',
    ]);
    final reply = remote.loadMessages(_session.id).last;
    expect(reply.reasoning, '推理');
    expect(reply.citations.single.page, '');
    expect(reply.citations.single.location(resolver), isNull);
    expect(_citation.location(resolver), isNull);
    downloaded = true;
    expect(reply.citations.single.location(resolver)?.page, 'after.md');
    expect(
      remote.loadMessages(_session.id).last.citations.single.page,
      'after.md',
    );
    expect(LibraryActivity(target).pending(), isEmpty);
  });

  test('远端阅读位置在重新打开后生效，文档改名且锚点消失时回退', () async {
    final (container, db, dir) = _testContainer();
    final file = File(p.join(dir.path, _newLocation.page));
    file.writeAsStringSync(
      '标题前一段\n\n标题前二段\n\n# Intro\n\n段落一\n\n## Next\n\n段落二',
    );
    final activity = LibraryActivity(db);
    activity.saveReadingPosition(
      location: _oldLocation,
      document: _document,
      anchor: 'intro',
      ratio: 0.5,
      updatedAt: 10,
    );
    final controller = container.read(navigationProvider.notifier);
    await controller.open(_newLocation);
    final initial = container.read(navigationProvider).scroll!;
    expect(initial.anchor, 'intro');
    expect(initial.ratio, 0.5);
    activity.applyReadingPosition(_reading('remote', 'missing', 11));
    expect(container.read(navigationProvider).scroll!.token, initial.token);
    controller.goHome();
    await controller.open(_newLocation);
    expect(container.read(navigationProvider).scroll!.anchor, isNull);
    expect(container.read(navigationProvider).scroll!.blockIndex, 1);
    expect(activity.pending(), hasLength(1));
  });

  test('停稳后只入列最后一个阅读位置，自动恢复的位置不会再次入列', () async {
    final (container, db, dir) = _testContainer();
    File(p.join(dir.path, _newLocation.page)).writeAsStringSync(
      '# Intro\n\n段落一\n\n段落二\n\n## Next\n\n段落三',
    );
    final activity = LibraryActivity(db);
    final controller = container.read(navigationProvider.notifier);
    await controller.open(_newLocation);
    controller.reportPosition(anchor: 'intro', ratio: 0, blockIndex: 0);
    controller.reportPosition(anchor: 'intro', ratio: 1 / 3, blockIndex: 1);
    controller.reportPosition(anchor: 'intro', ratio: 2 / 3, blockIndex: 2);
    expect(activity.pending(), isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 650));
    final position = activity.pending().single;
    expect(position.payload['offset_ratio'], 2 / 3);
    controller.goHome();
    await controller.back();
    expect(container.read(navigationProvider).scroll!.anchor, 'intro');
    controller.reportPosition(anchor: 'intro', ratio: 2 / 3, blockIndex: 2);
    controller.goHome();
    expect(activity.pending().map((op) => op.opId), [position.opId]);
  });

  test('问答生成中、主动停止和流报错均不留历史，仅正常结束提交整轮', () async {
    final client = _ControlledClient();
    final (container, db, _) = _testContainer(client: client);
    final controller = container.read(aiControllerProvider.notifier);
    final repo = ChatHistoryRepo(db);
    final activity = LibraryActivity(db);

    final stopped = controller.ask('停止的提问', preRetrieved: []);
    client.current.add(const ChatDelta(content: '部分回答'));
    await _settleStream();
    expect(container.read(aiControllerProvider).streamingContent, '部分回答');
    expect(repo.listSessions(), isEmpty);
    expect(activity.pending(), isEmpty);
    controller.stop();
    await client.current.close();
    await stopped;
    expect(activity.pending(), isEmpty);

    controller.newChat();
    final failed = controller.ask('失败的提问', preRetrieved: []);
    client.current.add(const ChatDelta(content: '部分回答'));
    client.current.addError(const AiException(AiErrorKind.network, '请求失败'));
    await client.current.close();
    await failed;
    // 报错时不写入持久化历史，但当前会话气泡保留已生成的部分回答避免内容丢失
    expect(repo.listSessions(), isEmpty);
    expect(activity.pending(), isEmpty);
    final failedMsgs = container.read(aiControllerProvider).messages;
    expect(failedMsgs.length, 2);
    expect(failedMsgs.last.content, contains('部分回答'));
    expect(failedMsgs.last.content, contains('生成中断：请求失败'));

    controller.newChat();
    final done = controller.ask('成功的提问', preRetrieved: []);
    client.current.add(const ChatDelta(content: '最终'));
    client.current.add(const ChatDelta(content: '回答'));
    await _settleStream();
    expect(activity.pending(), isEmpty);
    await client.current.close();
    await done;
    expect(
      repo.loadMessages(repo.listSessions().single.id).map((m) => m.content),
      ['成功的提问', '最终回答'],
    );
    expect(activity.pending(), hasLength(2));
  });

  test('切换聊天记录或新建对话不中止当前流式对话，支持并发与无损切回', () async {
    final client = _ControlledClient();
    final (container, db, _) = _testContainer(client: client);
    final controller = container.read(aiControllerProvider.notifier);
    final repo = ChatHistoryRepo(db);

    // 预置一条已保存的历史会话 B
    const sessionB = ChatSessionModel(
      id: 'session-b',
      title: '历史会话 B',
      scope: ChatScope(all: false),
      createdAt: 1000,
      updatedAt: 1000,
    );
    repo.addCompletedTurn(
      sessionB,
      const ChatMessageModel(stableId: 'b-u1', sessionId: 'session-b', role: 'user', content: '旧问题', createdAt: 1000),
      const ChatMessageModel(stableId: 'b-a1', sessionId: 'session-b', role: 'assistant', content: '旧回答', createdAt: 1001),
    );

    // 1. 新建会话 A 开始流式生成
    final taskA = controller.ask('解释状态机层级结构', preRetrieved: []);
    final streamA = client.streams.last;
    // 验证 system prompt 包含 mermaid、禁 text 图、禁 emoji 与简洁约束
    final sysPrompt = client.lastMessages.first['content'] as String;
    expect(sysPrompt, contains('mermaid'));
    expect(sysPrompt, contains('严禁出现任何 Emoji'));
    expect(sysPrompt, contains('严禁使用 `text` 代码块'));
    expect(sysPrompt, contains('简洁克制'));
    final sessionA = container.read(aiControllerProvider).session!;
    streamA.add(const ChatDelta(content: '前半段'));
    await _settleStream();
    expect(container.read(aiControllerProvider).streamingContent, '前半段');
    expect(controller.isSessionStreaming(sessionA.id), isTrue);

    // 2. 切换到历史会话 B：不应中止 A，也不串台到 B
    controller.loadSession(sessionB);
    expect(container.read(aiControllerProvider).session?.id, 'session-b');
    expect(container.read(aiControllerProvider).streaming, isFalse);
    expect(container.read(aiControllerProvider).messages.map((m) => m.content), ['旧问题', '旧回答']);
    expect(controller.isSessionStreaming(sessionA.id), isTrue);
    expect(controller.listSessionsWithActive().map((s) => s.id), contains(sessionA.id));

    // A 在后台继续收到 chunk，B 的 UI 状态不受干扰
    streamA.add(const ChatDelta(content: '后半段'));
    await _settleStream();
    expect(container.read(aiControllerProvider).session?.id, 'session-b');
    expect(container.read(aiControllerProvider).streamingContent, isEmpty);

    // 3. 切回正在生成中的 A：无缝恢复实时流式内容
    controller.loadSession(sessionA);
    expect(container.read(aiControllerProvider).session?.id, sessionA.id);
    expect(container.read(aiControllerProvider).streaming, isTrue);
    expect(container.read(aiControllerProvider).streamingContent, '前半段后半段');

    // 4. 在 A 仍在生成时新建对话并发起会话 C；停止 C 不影响 A
    controller.newChat();
    final taskC = controller.ask('并发会话 C', preRetrieved: []);
    final streamC = client.streams.last;
    streamC.add(const ChatDelta(content: 'C 部分'));
    await _settleStream();
    controller.stop();
    await streamC.close();
    await taskC;
    expect(controller.isSessionStreaming(sessionA.id), isTrue);

    // 5. A 在后台完成：即使当前不在 A 页面，也完整落库
    await streamA.close();
    await taskA;
    expect(controller.isSessionStreaming(sessionA.id), isFalse);
    expect(
      repo.loadMessages(sessionA.id).map((m) => m.content),
      ['解释状态机层级结构', '前半段后半段'],
    );
  });

  test('聊天记录导出 Markdown 格式化与文件名清理', () {
    const sess = ChatSessionModel(
      id: 's1',
      title: '架构: A/B*分层?',
      scope: ChatScope(all: true),
      createdAt: 1700000000000,
      updatedAt: 1700000001000,
    );
    final fileName = AiController.suggestedExportFileName(sess, now: DateTime(2026, 12, 16, 13, 30));
    expect(fileName, 'Flstudy-架构_ A_B_分层-20261216-1330.md');

    final md = AiController.formatChatAsMarkdown(
      session: sess,
      messages: const [
        ChatMessageModel(
          sessionId: 's1',
          role: 'user',
          content: '画一下分层结构',
          createdAt: 1700000000000,
        ),
        ChatMessageModel(
          sessionId: 's1',
          role: 'assistant',
          content: '```mermaid\nflowchart TD\n  UI --> VM\n```',
          reasoning: '先理清上下层依赖',
          citations: [
            ChatCitation(
              index: 1,
              libKey: 'k',
              libName: '架构文档',
              versionId: 'v1',
              page: 'arch.md',
              anchor: '',
              title: '总览',
              breadcrumb: '分层',
              snippet: '...',
            ),
          ],
          createdAt: 1700000001000,
        ),
      ],
      exportedAt: DateTime(2026, 12, 16, 13, 30, 5),
    );
    expect(md, contains('# 架构: A/B*分层?'));
    expect(md, contains('检索范围：全部库'));
    expect(md, contains('<summary>思考过程</summary>'));
    expect(md, contains('先理清上下层依赖'));
    expect(md, contains('```mermaid'));
    expect(md, contains('- [1] 架构文档 / 总览 / 分层'));
  });
}

Future<void> _settleStream() => Future<void>.delayed(Duration.zero);

LibraryActivityOperation _reading(String opId, String anchor, int time) =>
    LibraryActivityOperation(
      opId: opId,
      kind: 'reading_position',
      payload: {
        'library_id': _document.libraryId,
        'document_id': _document.documentId,
        'anchor': anchor,
        'offset_ratio': 0.5,
        'updated_at': time,
      },
    );

(ProviderContainer, AppDatabase, Directory) _testContainer({
  OpenAiClient? client,
}) {
  final db = AppDatabase.inMemory();
  final dir = Directory.systemTemp.createTempSync('flstudy_activity');
  final store = SettingsStore(p.join(dir.path, 'settings.json'));
  store.save(
    AppSettings.defaultSettings()
        .copyWith('ai.chat.baseUrl', 'http://localhost:1234/v1')
        .copyWith('ai.chat.model', 'test'),
  );
  final ui = UiState({});
  final version = LibraryVersion(
    id: 'v2',
    label: '第二版',
    dir: '.',
    absDir: dir.path,
    toc: [],
  );
  final library = Library(
    id: 'local',
    name: '知识库',
    dir: dir.path,
    root: dir.path,
    format: LibraryFormat.plain,
    versions: [version],
    defaultVersionId: version.id,
  );
  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(db),
      uiStateProvider.overrideWithValue(ui),
      settingsStoreProvider.overrideWithValue(store),
      credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
      libraryProvider.overrideWith(() => _TestLibrary(library)),
      libraryDocumentResolverProvider.overrideWithValue(
        LibraryDocumentResolver(
          identify: (_) => _document,
          locate: (_) => _newLocation,
        ),
      ),
      if (client != null)
        aiControllerProvider.overrideWith(() => AiController(client: client)),
    ],
  );
  addTearDown(() {
    container.dispose();
    store.dispose();
    ui.dispose();
    db.close();
    dir.deleteSync(recursive: true);
  });
  return (container, db, dir);
}

class _TestLibrary extends LibraryController {
  _TestLibrary(this.library);

  final Library library;

  @override
  LibraryState build() => LibraryState(libraries: [library]);
}

class _ControlledClient extends OpenAiClient {
  late StreamController<ChatDelta> current;
  final List<StreamController<ChatDelta>> streams = [];
  List<Map<String, dynamic>> lastMessages = const [];

  @override
  Stream<ChatDelta> streamChat({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    String? toolChoice,
    double temperature = 0.2,
    int maxTokens = 0,
    String? reasoningEffort,
    AiCancelToken? cancelToken,
  }) {
    lastMessages = messages;
    current = StreamController<ChatDelta>();
    streams.add(current);
    return current.stream;
  }
}
