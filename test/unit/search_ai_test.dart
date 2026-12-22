import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/core/paths.dart';
import 'package:flstudy/features/ai/ai_controller.dart';
import 'package:flstudy/features/ai/chunker.dart';
import 'package:flstudy/features/ai/client/openai_client.dart';
import 'package:flstudy/features/ai/history/chat_history.dart';
import 'package:flstudy/features/ai/index/embed_indexer.dart';
import 'package:flstudy/features/ai/retrieval/hybrid_retriever.dart';
import 'package:flstudy/features/library/library_controller.dart';
import 'package:flstudy/features/library/scanner.dart';
import 'package:flstudy/features/palette/fuzzy_match.dart';
import 'package:flstudy/features/reader/markdown/md_parser.dart';
import 'package:flstudy/features/search/models.dart';
import 'package:flstudy/features/search/rg/rg_service.dart';
import 'package:flstudy/features/search/symbols/symbol_index.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:flstudy/features/settings/settings_model.dart';
import 'package:flstudy/features/settings/settings_store.dart';
import 'package:flstudy/features/window/ui_state.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final fixturesRoot = p.normalize(p.join(Directory.current.path, 'test', 'fixtures', 'libraries'));
  late ScanResult scan;

  setUpAll(() => scan = LibraryScanner.scan([fixturesRoot]));

  test('fuzzy pinyin matching & RgJsonParser UTF-8 byte offsets', () {
    expect(pinyinInitials('全局搜索'), 'qjss');
    expect(fuzzyScore('qjss', '搜索: 全局搜索'), greaterThan(0));
    expect(fuzzyScore('qhzd', '窗口: 切换置顶'), greaterThan(0));
    expect(fuzzyScore('xyznotfound', '搜索: 全局搜索'), 0);

    const lineText = '使用 ProviderScope 监听状态\n';
    final byteStart = utf8.encode('使用 ').length;
    final byteEnd = byteStart + utf8.encode('ProviderScope').length;
    final parser = RgJsonParser(maxResults: 1)
      ..feedLine(jsonEncode({
        'type': 'begin',
        'data': {'path': {'text': 'pages/index.md'}},
      }));
    final hitLimit = parser.feedLine(jsonEncode({
      'type': 'match',
      'data': {
        'path': {'text': 'pages/index.md'},
        'lines': {'text': lineText},
        'line_number': 12,
        'submatches': [
          {'match': {'text': 'ProviderScope'}, 'start': byteStart, 'end': byteEnd},
        ],
      },
    }));
    expect(hitLimit, isTrue);
    final out = parser.finish();
    expect(out.truncated, isTrue);
    expect(out.files.single.matches.single.submatches.single.start, 3);
    expect(out.files.single.matches.single.submatches.single.end, 16);
  });

  test('rg.exe search & SymbolIndex scoring + fenced code fallback', () async {
    final rgRes = await RgService().search(
      query: 'ProviderScope',
      libraries: scan.libraries,
      scope: SearchScope.allLibraries,
      currentLang: 'zh',
    );
    expect(rgRes.error, isNull);
    expect(rgRes.totalHits, greaterThan(0));
    expect(rgRes.groups.any((g) => g.lib.id == 'sample-riverpod'), isTrue);

    final idx = SymbolIndex()..loadLibraries(scan.libraries);
    expect(idx.length, 2);
    expect(idx.search('watch').first.entry?.name, 'watch');
    expect(idx.search('PS').first.entry?.name, 'ProviderScope');

    final plain = scan.libraries.firstWhere((l) => l.id == 'plain-notes');
    final hits = await idx.searchWithFallback(
      'computeDelta',
      libraries: scan.libraries,
      scope: SearchScope.currentLibrary,
      currentLibrary: plain,
    );
    expect(hits.first.isCodeFallback, isTrue);
    expect(hits.first.page, 'README.md');
  });

  test('DocChunker, HybridRetriever RRF & vector math', () {
    final lib = scan.libraries.firstWhere((l) => l.id == 'sample-riverpod');
    final chunks = DocChunker.chunkVersion(lib, lib.defaultVersion);
    final intro = chunks.firstWhere((c) => c.lang == 'zh' && c.anchor == 'install-dependencies');
    expect(intro.embedText, contains('Riverpod'));
    expect(intro.embedText, isNot(contains('concepts/reading.md')));

    final longPara = '这是一个测试段落，用来验证超过一千五百字符时切块器会按块切分并保留相邻重叠。' * 20;
    final splitDoc = MdParser.parse('## 长章节 {#long}\n\n$longPara\n\n$longPara\n\n$longPara\n\n## 小节 {#tiny}\n\n短句。');
    expect(
      DocChunker.chunkDocument(
        libKey: 'k',
        libName: 'Lib',
        versionId: '1.0',
        page: 'pages/a.md',
        pageTitle: 'A',
        lang: 'zh',
        doc: splitDoc,
      ).length,
      greaterThanOrEqualTo(2),
    );

    RetrievedChunk mk(String page, String anchor, String lang, RetrievalSource s) => RetrievedChunk(
          libKey: 'lib',
          libName: 'Lib',
          versionId: '1',
          page: page,
          pageTitle: page,
          lang: lang,
          anchor: anchor,
          breadcrumb: anchor,
          text: '$lang:$anchor',
          score: 1,
          sources: {s},
        );
    final fused = HybridRetriever.fuseRrf(
      rgList: [mk('p1.md', 'a1', 'zh', RetrievalSource.keyword), mk('p2.md', 'a2', 'zh', RetrievalSource.keyword)],
      vectorList: [mk('p1.md', 'a1', 'original', RetrievalSource.semantic)],
      symbolList: [mk('p1.md', 'a1', 'zh', RetrievalSource.symbol)],
      preferredLang: 'zh',
    );
    expect(fused.first.page, 'p1.md');
    expect(fused.first.lang, 'zh');
    expect(fused.first.sources, {RetrievalSource.keyword, RetrievalSource.semantic, RetrievalSource.symbol});
    expect(HybridRetriever.parseRewriteJson('```json\n{"keywords":["状态"],"symbols":["Ref.watch"]}\n```')?.symbols,
        ['Ref.watch']);

    final vec = normalizeVector(decodeVector(normalizeAndEncodeVector(Float32List.fromList([3.0, 4.0]))));
    expect(vec[0], closeTo(0.6, 1e-5));
    expect(dotProduct(vec, vec), closeTo(1.0, 1e-5));
  });

  test('oversized details and code blocks keep their full text in bounded chunks', () {
    final longWord = '字😀' * 2200;
    final code = '  print(123);\n' * 400;
    final doc = MdParser.parse(
      '## Section\n\n<details>\n<summary>Start</summary>\n\n${longWord}details-tail\n</details>\n\n'
      '```dart\n${code}code-tail\n```',
    );
    final chunks = DocChunker.chunkDocument(
      libKey: 'library',
      libName: 'Library',
      versionId: 'latest',
      page: 'page.md',
      pageTitle: 'Page',
      lang: 'zh',
      doc: doc,
    );

    expect(chunks.length, greaterThan(6));
    expect(chunks.every((chunk) => chunk.embedText.length <= DocChunker.maxChunkChars), isTrue);
    expect(chunks.every((chunk) => chunk.anchor == 'section' && !chunk.embedText.runes.contains(0xfffd)), isTrue);
    final display = chunks.map((chunk) => chunk.displayText).join();
    expect(display, contains('${longWord}details-tail'));
    expect(display, contains('${code}code-tail'));
  });

  test('a failed embedding batch stays incomplete after restart and can resume', () async {
    final temp = Directory.systemTemp.createTempSync('fldoc_resume_');
    addTearDown(() => temp.deleteSync(recursive: true));
    AppPaths.setForTest(temp.path);
    final root = Directory(p.join(temp.path, 'libraries', 'fixture'))..createSync(recursive: true);
    final page = File(p.join(root.path, 'page.md'));
    page.writeAsStringSync([
      for (var i = 0; i < 3; i++) '## Section $i\n\n${'word $i ' * 140}',
    ].join('\n\n'));

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    var rejectBatch = true;
    const error = '输入文本超过模型限制';
    server.listen((request) async {
      await request.drain<void>();
      requests++;
      final reject = rejectBatch && requests == 2;
      request.response
        ..statusCode = reject ? 400 : 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(reject ? {'code': 20001, 'message': error} : {
          'data': [{'index': 0, 'embedding': [1.0]}],
        }));
      await request.response.close();
    });

    final database = AppDatabase.open(AppPaths.instance.dbFile);
    final store = SettingsStore(AppPaths.instance.settingsFile);
    // 回环地址上的模型不需要凭据。
    final creds = MemoryCredentialStore();
    addTearDown(() {
      store.dispose();
      database.close();
    });
    store.save(AppSettings.defaultSettings().copyWithMany({
      'libraryRoots': [root.parent.path],
      'ai.embedding.baseUrl': 'http://127.0.0.1:${server.port}/v1',
      'ai.embedding.batchSize': 1,
      'ai.embedding.autoIndex': true,
    }));

    ProviderContainer open() => ProviderContainer(overrides: [
      databaseProvider.overrideWithValue(database),
      settingsStoreProvider.overrideWithValue(store),
      credentialStoreProvider.overrideWithValue(creds),
    ]);

    Future<LibraryIndexStatus> waitFor(ProviderContainer container, IndexStateKind kind) async {
      for (var i = 0; i < 250; i++) {
        final status = container.read(embedIndexerProvider)['fixture'];
        if (status?.kind == kind) return status!;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      fail('Expected $kind, got ${container.read(embedIndexerProvider)['fixture']?.label}');
    }

    final first = open();
    try {
      final status = await waitFor(first, IndexStateKind.failed);
      expect(status.error, contains('HTTP 400'));
      expect(status.error, contains(error));
      expect(status.indexed, 1);
      expect(status.total, 3);
      // Turn off background embedding so a restart can verify coverage without network calls.
      first.read(settingsProvider.notifier).set('ai.embedding.autoIndex', false);
      first.read(embedIndexerProvider.notifier).refreshStatuses();
      expect(first.read(embedIndexerProvider)['fixture']?.kind, IndexStateKind.failed);
    } finally {
      first.dispose();
    }

    final second = open();
    try {
      final partial = await waitFor(second, IndexStateKind.incomplete);
      expect(partial.indexed, 1);
      expect(partial.total, 3);
      expect(requests, 2);
      rejectBatch = false;
      final lib = second.read(libraryProvider).libraries.single;
      await second.read(embedIndexerProvider.notifier).indexLibrary(lib);
      final ready = second.read(embedIndexerProvider)['fixture']!;
      expect(ready.kind, IndexStateKind.ready);
      expect(ready.indexed, 3);
      expect(requests, 4);
    } finally {
      second.dispose();
    }

    final third = open();
    try {
      expect((await waitFor(third, IndexStateKind.ready)).indexed, 3);
      expect(requests, 4);
    } finally {
      third.dispose();
    }

    page.writeAsStringSync(page.readAsStringSync().replaceAll('word 2', 'edit 2'));
    final edited = open();
    try {
      final partial = await waitFor(edited, IndexStateKind.incomplete);
      expect(partial.indexed, 2);
      expect(partial.total, 3);
      expect(requests, 4);
      expect(database.db.select('SELECT id FROM chunk'), hasLength(2));

      final libs = edited.read(libraryProvider).libraries;
      final indexer = edited.read(embedIndexerProvider.notifier);
      final result = await indexer.searchVectors(query: 'word', libraries: libs, allLibraries: true);
      expect(result.hits, hasLength(2));
      expect(result.hits.every((h) => !h.text.contains('word 2')), isTrue);
      // 不等待文件监听，验证在索引重建之前原文已变化或删除也不会进入上下文。
      page.writeAsStringSync('## 新版\n\n新内容');
      expect((await indexer.searchVectors(query: 'word', libraries: libs, allLibraries: true)).hits, isEmpty);
      page.deleteSync();
      expect((await indexer.searchVectors(query: 'word', libraries: libs, allLibraries: true)).hits, isEmpty);
    } finally {
      edited.dispose();
    }
  });

  test('OpenAiClient mock server (models, embeddings, SSE reasoningEffort, 401) & ChatHistoryRepo', () async {
    Map<String, dynamic>? lastChatBody;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final baseUrl = 'http://127.0.0.1:${server.port}/v1';

    server.listen((req) async {
      if ((req.headers.value('authorization') ?? '') == 'Bearer bad-key') {
        req.response
          ..statusCode = 401
          ..write('{"error":{"message":"invalid key"}}');
        await req.response.close();
        return;
      }
      if (req.uri.path == '/v1/models') {
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'data': [
              {'id': 'gpt-4o-mini'},
              {'id': 'deepseek-r1'},
            ],
          }));
      } else if (req.uri.path == '/v1/embeddings') {
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'data': [
              {'index': 0, 'embedding': [0.6, 0.8, 0.0]},
            ],
          }));
      } else if (req.uri.path == '/v1/chat/completions') {
        lastChatBody = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
        req.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
        req.response.add(utf8.encode('data: {"choices":[{"delta":{"reasoning_content":"思考中"}}]}\n\n'));
        final msgDump = jsonEncode(lastChatBody?['messages']);
        if (msgDump.contains('长度截断演练')) {
          req.response.add(utf8.encode('data: {"choices":[{"delta":{"content":"半截答案"},"finish_reason":"length"}]}\n\n'));
          req.response.add(utf8.encode('data: [DONE]\n\n'));
        } else {
          req.response.add(utf8.encode('data: {"choices":[{"delta":{"content":"答案 42 [1]"}}]}\n\n'));
          if (!msgDump.contains('中断演练')) {
            req.response.add(utf8.encode('data: [DONE]\n\n'));
          }
        }
      }
      await req.response.close();
    });

    final client = OpenAiClient();
    expect(await client.listModels(baseUrl: baseUrl, apiKey: 'sk-test'), ['deepseek-r1', 'gpt-4o-mini']);
    expect((await client.testEmbedding(baseUrl: baseUrl, apiKey: 'sk-test', model: 'BAAI/bge-m3')).dim, 3);

    final deltas = await client
        .streamChat(
          baseUrl: baseUrl,
          apiKey: 'sk-test',
          model: 'deepseek-r1',
          messages: const [{'role': 'user', 'content': 'hi'}],
          reasoningEffort: 'auto',
        )
        .toList();
    expect(deltas.map((d) => d.reasoning).join(), '思考中');
    expect(deltas.map((d) => d.content).join(), '答案 42 [1]');
    expect(lastChatBody?.containsKey('reasoning_effort'), isFalse);
    expect(lastChatBody?.containsKey('max_tokens'), isFalse);

    final truncatedDeltas = await client
        .streamChat(
          baseUrl: baseUrl,
          apiKey: 'sk-test',
          model: 'deepseek-r1',
          messages: const [{'role': 'user', 'content': '长度截断演练'}],
          tools: const [
            {
              'type': 'function',
              'function': {'name': 'list_libraries', 'parameters': {'type': 'object'}},
            },
          ],
          toolChoice: 'none',
          maxTokens: 16384,
          reasoningEffort: 'high',
        )
        .toList();
    expect(lastChatBody?['reasoning_effort'], 'high');
    expect(lastChatBody?['max_tokens'], 16384);
    expect(lastChatBody?['tool_choice'], 'none');
    expect(truncatedDeltas.map((d) => d.content).join(), '半截答案');
    expect(truncatedDeltas.last.finishReason, 'length');

    await expectLater(
      client.streamChat(
        baseUrl: baseUrl, apiKey: 'sk-test', model: 'deepseek-r1',
        messages: const [{'role': 'user', 'content': '中断演练'}],
      ).toList(),
      throwsA(isA<AiException>().having((error) => error.kind, 'kind', AiErrorKind.invalidResponse)),
    );

    await expectLater(
      client.listModels(baseUrl: baseUrl, apiKey: 'bad-key'),
      throwsA(isA<AiException>().having((e) => e.kind, 'kind', AiErrorKind.unauthorized)),
    );

    final db = AppDatabase.inMemory();
    addTearDown(db.close);
    final repo = ChatHistoryRepo(db);
    final now = DateTime.now().millisecondsSinceEpoch;
    repo.upsertSession(ChatSessionModel(
      id: 's1',
      title: '关于 ProviderScope',
      scope: const ChatScope(libId: 'riverpod', versionId: '3.x'),
      createdAt: now,
      updatedAt: now,
    ));
    repo.addMessage(ChatMessageModel(
      sessionId: 's1',
      role: 'assistant',
      content: '使用 ProviderScope [1]',
      citations: const [
        ChatCitation(
          index: 1,
          libKey: 'riverpod',
          libName: 'Riverpod',
          versionId: '3.x',
          page: 'pages/index.md',
          anchor: 'install-dependencies',
          title: '快速开始',
          breadcrumb: '安装依赖',
          snippet: 'ProviderScope',
        ),
      ],
      createdAt: now + 1,
    ));
    expect(repo.listSessions(query: 'ProviderScope').length, 1);
    expect(repo.loadMessages('s1').single.citations.single.anchor, 'install-dependencies');
    repo.deleteSession('s1');
    expect(repo.listSessions(), isEmpty);

    // Regression test: EmbedIndexer.searchVectors inside Riverpod Notifier must not capture `this` into Isolate.run.
    final tmp = Directory.systemTemp.createTempSync('fldoc_vec_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    AppPaths.setForTest(tmp.path);
    final vecDb = AppDatabase.inMemory();
    final ui = UiState({});
    final store = SettingsStore(p.join(tmp.path, 'settings.json'));
    store.save(
      AppSettings.defaultSettings()
          .copyWith('ai.embedding.baseUrl', baseUrl)
          .copyWith('ai.embedding.model', 'BAAI/bge-m3')
          .copyWith('ai.embedding.autoIndex', false)
          .copyWith('libraryRoots', <String>[]),
    );
    final creds = MemoryCredentialStore()..write(CredentialStore.embeddingTarget, 'sk-test');
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(vecDb),
        uiStateProvider.overrideWithValue(ui),
        windowServiceProvider.overrideWithValue(null),
        settingsStoreProvider.overrideWithValue(store),
        credentialStoreProvider.overrideWithValue(creds),
      ],
    );
    addTearDown(() {
      store.dispose();
      ui.dispose();
      container.dispose();
      vecDb.close();
    });

    final riverpod = scan.libraries.firstWhere((l) => l.id == 'sample-riverpod');
    final source = DocChunker.chunkVersion(riverpod, riverpod.defaultVersion)
        .firstWhere((c) => c.anchor == 'install-dependencies' && c.lang == 'zh');
    final modelKey = '${OpenAiClient.normalizeBaseUrl(baseUrl)}::BAAI/bge-m3';
    vecDb.db.execute(
      'INSERT INTO chunk (lib_id, version_id, page_path, lang, anchor, breadcrumb, text, content_hash, embed_model, dim, vector, updated_at) '
      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
      [
        riverpod.key,
        riverpod.defaultVersion.id,
        source.page,
        source.lang,
        source.anchor,
        source.breadcrumb,
        source.displayText,
        source.contentHash,
        modelKey,
        3,
        normalizeAndEncodeVector(Float32List.fromList([0.6, 0.8, 0.0])),
        1,
      ],
    );

    for (var i = 0; i < 20 && !container.read(libraryProvider).loadedOnce; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    final vecRes = await container.read(embedIndexerProvider.notifier).searchVectors(
          query: '怎么自定义文本输入框样式',
          libraries: scan.libraries,
          currentLibrary: riverpod,
          allLibraries: false,
        );
    expect(vecRes.notice, isNull);
    expect(vecRes.hits.length, 1);
    expect(vecRes.hits.single.score, closeTo(1.0, 1e-5));
  });

  test('RgService ranks title and heading hits above anchorless catalog mentions', () async {
    final tmpLibRoot = Directory.systemTemp.createTempSync('fldoc_rg_rank_');
    addTearDown(() => tmpLibRoot.deleteSync(recursive: true));

    final pagesDir = Directory(p.join(tmpLibRoot.path, 'flutter', 'latest', 'pages'))..createSync(recursive: true);
    Directory(p.join(pagesDir.path, 'reference')).createSync(recursive: true);
    Directory(p.join(pagesDir.path, 'cookbook', 'forms')).createSync(recursive: true);
    Directory(p.join(pagesDir.path, 'widgets')).createSync(recursive: true);

    File(p.join(tmpLibRoot.path, 'flutter', 'manifest.json')).writeAsStringSync(jsonEncode({
      'schema': 'fldoc.library/1',
      'id': 'test-flutter',
      'name': 'Flutter',
      'sourceLanguage': 'en',
      'displayLanguage': 'zh-CN',
      'defaultVersion': 'latest',
      'versions': [
        {
          'id': 'latest',
          'label': 'latest',
          'dir': 'latest',
          'toc': [
            {'title': 'Flutter Widget 索引', 'page': 'pages/reference/widgets.md'},
            {'title': '创建并自定义文本输入框', 'page': 'pages/cookbook/forms/text-input.md'},
            {'title': 'TextField Widget', 'page': 'pages/widgets/textfield.md'},
          ],
        },
      ],
    }));

    File(p.join(pagesDir.path, 'reference', 'widgets.md')).writeAsStringSync(
      '---\ntitle: Flutter Widget 索引\n---\n\n'
      '[TextField](a.md) 文本输入框。[TextField](a.md) 支持定制。[TextField](a.md) 常用。\n'
      '[TextField](a.md) [TextField](a.md)\n',
    );
    File(p.join(pagesDir.path, 'cookbook', 'forms', 'text-input.md')).writeAsStringSync(
      '---\ntitle: 创建并自定义文本输入框\n---\n\n'
      '## TextField {#textfield}\n\n'
      '使用 TextField 组件接收用户输入。\n',
    );
    File(p.join(pagesDir.path, 'widgets', 'textfield.md')).writeAsStringSync(
      '---\ntitle: TextField Widget\n---\n\n'
      '# TextField\n\n'
      '基础文本输入组件。\n',
    );

    final rankScan = LibraryScanner.scan([tmpLibRoot.path]);
    final rgRes = await RgService().search(
      query: 'TextField',
      libraries: rankScan.libraries,
      scope: SearchScope.allLibraries,
      currentLang: 'zh',
    );

    expect(rgRes.error, isNull);
    expect(rgRes.groups.length, 3);
    expect(rgRes.groups[0].page, 'pages/widgets/textfield.md');
    expect(rgRes.groups[0].hasTitleHit, isTrue);
    expect(rgRes.groups[1].page, 'pages/cookbook/forms/text-input.md');
    expect(rgRes.groups[1].hasTitleHit, isFalse);
    expect(rgRes.groups[1].hasHeadingHit, isTrue);
    expect(rgRes.groups[2].page, 'pages/reference/widgets.md');
    expect(rgRes.groups[2].hasTitleHit, isFalse);
    expect(rgRes.groups[2].hasHeadingHit, isFalse);
  });

  test('AiController 处理思考耗尽截断、正文截断、多轮工具强制收尾与 reasoning_effort 冲突降级', () async {
    Future<({ProviderContainer container, Directory tmp})> createHarness(_ScriptedAiClient client, {
      int maxTokens = 0,
      String reasoningEffort = 'high',
    }) async {
      final tmp = Directory.systemTemp.createTempSync('flstudy_ai_trunc_');
      AppPaths.setForTest(tmp.path);
      final docDb = AppDatabase.inMemory();
      final learnDb = LearningDatabase.inMemory();
      final ui = UiState({});
      final store = SettingsStore(p.join(tmp.path, 'settings.json'));
      store.save(
        AppSettings.defaultSettings().copyWithMany({
          'libraryRoots': <String>[],
          'ai.chat.baseUrl': 'http://127.0.0.1:11434/v1',
          'ai.chat.model': 'deepseek-r1',
          'ai.chat.maxTokens': maxTokens,
          'ai.chat.reasoningEffort': reasoningEffort,
          'ai.rag.saveHistory': false,
        }),
      );
      final creds = MemoryCredentialStore();
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(docDb),
          learningDatabaseProvider.overrideWithValue(learnDb),
          uiStateProvider.overrideWithValue(ui),
          windowServiceProvider.overrideWithValue(null),
          settingsStoreProvider.overrideWithValue(store),
          credentialStoreProvider.overrideWithValue(creds),
          aiControllerProvider.overrideWith(() => AiController(client: client)),
        ],
      );
      addTearDown(() {
        store.dispose();
        ui.dispose();
        container.dispose();
        docDb.close();
        learnDb.close();
        tmp.deleteSync(recursive: true);
      });
      return (container: container, tmp: tmp);
    }

    // 1. 工具调用后思考过程耗尽 max_tokens 且正文为空：明确提示截断原因，而非只覆盖成工具列表
    final reasoningExhaustedClient = _ScriptedAiClient([
      (req) async* {
        yield const ChatDelta(
          reasoning: '先查文档库',
          toolCalls: [ToolCallSpec(id: 'c1', name: 'list_libraries', arguments: '{}')],
          finishReason: 'tool_calls',
        );
      },
      (req) async* {
        // 验证多轮工具调用回传了上轮 reasoning_content
        final assistantMsg = req.messages.firstWhere((m) => m['role'] == 'assistant');
        expect(assistantMsg['reasoning_content'], '先查文档库');
        yield const ChatDelta(reasoning: '思考到一半直接触顶...', finishReason: 'length');
      },
    ]);
    final h1 = await createHarness(reasoningExhaustedClient, maxTokens: 2048);
    await h1.container.read(aiControllerProvider.notifier).ask('生成完整教学');
    final msg1 = h1.container.read(aiControllerProvider).messages.last;
    expect(msg1.role, 'assistant');
    expect(msg1.content, contains('单次输出长度上限（2048 tokens）'));
    expect(msg1.content, contains('思考过程耗尽了输出额度'));
    expect(msg1.content, contains('已查看文档库列表'));

    // 2. 正文写到一半返回 finish_reason=length：保留已生成正文并追加截断提示
    final bodyTruncatedClient = _ScriptedAiClient([
      (req) async* {
        yield const ChatDelta(content: '## 第一节\n核心内容写到一半', finishReason: 'length');
      },
    ]);
    final h2 = await createHarness(bodyTruncatedClient, maxTokens: 4096);
    await h2.container.read(aiControllerProvider.notifier).ask('写一篇长教程');
    final msg2 = h2.container.read(aiControllerProvider).messages.last;
    expect(msg2.content, startsWith('## 第一节\n核心内容写到一半'));
    expect(msg2.content, contains('单次最大输出上限（4096 tokens）'));
    expect(msg2.content, contains('继续'));

    // 3. 连续 12 轮工具调用后，第 13 轮强制 toolChoice=none 收尾输出最终正文
    final multiToolClient = _ScriptedAiClient([
      for (var i = 0; i < 12; i++)
        (req) async* {
          expect(req.tools, isNotNull);
          expect(req.toolChoice, isNull);
          yield ChatDelta(
            toolCalls: [ToolCallSpec(id: 'call_$i', name: 'list_libraries', arguments: '{}')],
            finishReason: 'tool_calls',
          );
        },
      (req) async* {
        expect(req.tools, isNotNull);
        expect(req.toolChoice, 'none');
        yield const ChatDelta(content: '已汇总全部 12 次检索结果并输出完整正文。', finishReason: 'stop');
      },
    ]);
    final h3 = await createHarness(multiToolClient);
    await h3.container.read(aiControllerProvider.notifier).ask('深度整理资料');
    final msg3 = h3.container.read(aiControllerProvider).messages.last;
    expect(multiToolClient.requests.length, 13);
    expect(msg3.content, '已汇总全部 12 次检索结果并输出完整正文。');

    // 4. reasoning_effort 与 tools 冲突（HTTP 400）：优先降级 reasoning_effort=auto 且保留 tools
    final effortConflictClient = _ScriptedAiClient([
      (req) async* {
        expect(req.reasoningEffort, 'high');
        expect(req.tools, isNotNull);
        throw const AiException(
          AiErrorKind.invalidResponse,
          "请求失败（HTTP 400）：function tools conflict with the requested 'reasoning_effort'",
          statusCode: 400,
        );
      },
      (req) async* {
        expect(req.reasoningEffort, 'auto');
        expect(req.tools, isNotNull);
        yield const ChatDelta(
          toolCalls: [ToolCallSpec(id: 'c_ok', name: 'list_libraries', arguments: '{}')],
          finishReason: 'tool_calls',
        );
      },
      (req) async* {
        expect(req.reasoningEffort, 'auto');
        yield const ChatDelta(content: '降级思考强度后保留工具调用成功。', finishReason: 'stop');
      },
    ]);
    final h4 = await createHarness(effortConflictClient, reasoningEffort: 'high');
    await h4.container.read(aiControllerProvider.notifier).ask('查一下文档库');
    final msg4 = h4.container.read(aiControllerProvider).messages.last;
    expect(effortConflictClient.requests.length, 3);
    expect(msg4.content, '降级思考强度后保留工具调用成功。');
  });
}

class _CapturedStreamReq {
  const _CapturedStreamReq({
    required this.messages,
    required this.tools,
    required this.toolChoice,
    required this.maxTokens,
    required this.reasoningEffort,
  });

  final List<Map<String, dynamic>> messages;
  final List<Map<String, dynamic>>? tools;
  final String? toolChoice;
  final int maxTokens;
  final String? reasoningEffort;
}

class _ScriptedAiClient extends OpenAiClient {
  _ScriptedAiClient(this._handlers);

  final List<Stream<ChatDelta> Function(_CapturedStreamReq req)> _handlers;
  final List<_CapturedStreamReq> requests = [];
  var _cursor = 0;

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
    final req = _CapturedStreamReq(
      messages: [for (final m in messages) Map<String, dynamic>.from(m)],
      tools: tools,
      toolChoice: toolChoice,
      maxTokens: maxTokens,
      reasoningEffort: reasoningEffort,
    );
    requests.add(req);
    final idx = _cursor++;
    if (idx >= _handlers.length) {
      throw StateError('Unexpected streamChat call #$idx');
    }
    return _handlers[idx](req);
  }
}
