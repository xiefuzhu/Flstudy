import 'dart:convert';
import 'dart:io';

import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/features/ai/agent_tools.dart';
import 'package:flstudy/features/ai/client/openai_client.dart';
import 'package:flstudy/features/library/library_controller.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:flstudy/features/settings/settings_model.dart';
import 'package:flstudy/features/settings/settings_store.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('AI 联网工具委托给配置的 DeepSeek 联网接口，未配置有引导，搜集后制卡立即可复习', () async {
    final capturedRequests = <Map<String, dynamic>>[];
    final capturedAuth = <String?>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      final raw = await utf8.decoder.bind(req).join();
      capturedAuth.add(req.headers.value(HttpHeaders.authorizationHeader));
      capturedRequests.add(jsonDecode(raw) as Map<String, dynamic>);
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'content': 'FSRS-5 使用稳定性 S 与难度 D 建模记忆曲线，默认 19 维参数，支持同日短期复习更新。',
              },
            },
          ],
        }));
      await req.response.close();
    });

    final tmp = Directory.systemTemp.createTempSync('flstudy_web_search_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final docDb = AppDatabase.inMemory();
    final learnDb = LearningDatabase.inMemory();
    final creds = MemoryCredentialStore();
    final settingsStore = SettingsStore(p.join(tmp.path, 'settings.json'));
    settingsStore.save(AppSettings.defaultSettings());
    addTearDown(() {
      docDb.close();
      learnDb.close();
    });

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(docDb),
        learningDatabaseProvider.overrideWithValue(learnDb),
        credentialStoreProvider.overrideWithValue(creds),
        settingsStoreProvider.overrideWithValue(settingsStore),
      ],
    );
    addTearDown(container.dispose);

    // 借助一个 Provider 读取 Ref 来直接执行 LearningAgentToolkit
    late Ref testRef;
    final refProbe = Provider<void>((ref) => testRef = ref);
    container.read(refProbe);

    // 1. 默认未配置 API Key：返回 not_configured
    expect(LearningAgentToolkit.isWebSearchReady(testRef), isFalse);
    final unconfigured = await LearningAgentToolkit.execute(
      ref: testRef,
      sessionId: 's1',
      call: const ToolCallSpec(
        id: 'tc-0',
        name: 'web_search',
        arguments: '{"query":"FSRS-5 原理","purpose":"flashcards"}',
      ),
    );
    expect(unconfigured.payload['status'], 'not_configured');
    expect(unconfigured.event?.isError, isTrue);

    // 2. 配置 DeepSeek 联网接口（使用本地测试服务器地址 + Key）
    container.read(settingsProvider.notifier).setMany({
      'ai.webSearch.enabled': true,
      'ai.webSearch.baseUrl': 'http://127.0.0.1:${server.port}/v1',
      'ai.webSearch.model': 'deepseek-chat',
      'ai.webSearch.enableSearchParam': false,
    });
    creds.write(CredentialStore.webSearchTarget, 'sk-deepseek-test');
    expect(LearningAgentToolkit.isWebSearchReady(testRef), isTrue);

    final res1 = await LearningAgentToolkit.execute(
      ref: testRef,
      sessionId: 's1',
      call: const ToolCallSpec(
        id: 'tc-1',
        name: 'web_search',
        arguments: '{"query":"FSRS-5 原理","purpose":"flashcards"}',
      ),
    );
    expect(res1.payload['status'], 'ok');
    expect(res1.payload['provider_model'], 'deepseek-chat');
    expect(res1.payload['content'], contains('FSRS-5'));
    expect(capturedAuth.last, 'Bearer sk-deepseek-test');
    expect(capturedRequests.last['model'], 'deepseek-chat');
    expect(capturedRequests.last.containsKey('enable_search'), isFalse);

    // 3. 开启 enable_search 参数开关后，请求体附带 enable_search: true
    container.read(settingsProvider.notifier).set('ai.webSearch.enableSearchParam', true);
    final res2 = await LearningAgentToolkit.execute(
      ref: testRef,
      sessionId: 's1',
      call: const ToolCallSpec(
        id: 'tc-2',
        name: 'web_search',
        arguments: '{"query":"CameraX 1.4 更新","purpose":"fact_check"}',
      ),
    );
    expect(res2.payload['status'], 'ok');
    expect(capturedRequests.last['enable_search'], isTrue);

    // 4. 拿到联网素材后调用 add_flashcards 制卡，立即可进入今日复习队列
    final added = await LearningAgentToolkit.execute(
      ref: testRef,
      sessionId: 's1',
      call: ToolCallSpec(
        id: 'tc-3',
        name: 'add_flashcards',
        arguments: jsonEncode({
          'deck_name': '算法原理',
          'cards': [
            {
              'front': 'FSRS-5 建模记忆的核心变量是什么？',
              'back': '稳定性 S 与难度 D，默认 19 维权重参数。',
              'tags': ['FSRS'],
            },
          ],
        }),
      ),
    );
    expect(added.payload['status'], 'ok');
    expect(added.payload['added_count'], 1);

    final reviewRepo = container.read(reviewRepositoryProvider);
    expect(reviewRepo.todayStats().manualNew, 1);
    expect(reviewRepo.buildQueue().length, 1);
  });

  test('web_search 遇偶发空响应自动重试，并兼容多段数组 content', () async {
    var hits = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));

    server.listen((req) async {
      hits++;
      await utf8.decoder.bind(req).join();
      req.response
        ..statusCode = HttpStatus.ok
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'content': hits == 1
                    ? ''
                    : [
                        {'type': 'text', 'text': 'Kotlin Coroutines 官方指南要点：'},
                        {'type': 'text', 'text': '结构化并发与取消传播。'},
                      ],
              },
            },
          ],
        }));
      await req.response.close();
    });

    final tmp = Directory.systemTemp.createTempSync('flstudy_web_retry_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final docDb = AppDatabase.inMemory();
    final learnDb = LearningDatabase.inMemory();
    final creds = MemoryCredentialStore()..write(CredentialStore.webSearchTarget, 'sk-test');
    final settingsStore = SettingsStore(p.join(tmp.path, 'settings.json'));
    settingsStore.save(
      AppSettings.defaultSettings().copyWithMany({
        'ai.webSearch.enabled': true,
        'ai.webSearch.baseUrl': 'http://127.0.0.1:${server.port}/v1',
        'ai.webSearch.model': 'deepseek-flash',
      }),
    );
    addTearDown(() {
      docDb.close();
      learnDb.close();
    });

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(docDb),
        learningDatabaseProvider.overrideWithValue(learnDb),
        credentialStoreProvider.overrideWithValue(creds),
        settingsStoreProvider.overrideWithValue(settingsStore),
      ],
    );
    addTearDown(container.dispose);

    late Ref testRef;
    final refProbe = Provider<void>((ref) => testRef = ref);
    container.read(refProbe);

    final res = await LearningAgentToolkit.execute(
      ref: testRef,
      sessionId: 's2',
      call: const ToolCallSpec(
        id: 'tc-retry',
        name: 'web_search',
        arguments: '{"query":"Kotlin Coroutines 结构化并发"}',
      ),
    );
    expect(hits, 2);
    expect(res.payload['status'], 'ok');
    expect(res.payload['content'], contains('结构化并发'));
  });

  test('save_library_documents 支持自动建库、更新合约库 manifest 并拦截路径穿越', () async {
    final tmp = Directory.systemTemp.createTempSync('flstudy_ai_save_lib_');
    addTearDown(() => tmp.deleteSync(recursive: true));
    final rootDir = Directory(p.join(tmp.path, 'roots'))..createSync(recursive: true);

    // 预置一个合约文档库（带 manifest.json）
    final contractDir = Directory(p.join(rootDir.path, 'android-roadmap-v4'))..createSync(recursive: true);
    File(p.join(contractDir.path, '00.md')).writeAsStringSync('# 总纲\n');
    File(p.join(contractDir.path, 'manifest.json')).writeAsStringSync(jsonEncode({
      'schema': 'fldoc.library/1',
      'id': 'android-roadmap-v4',
      'name': 'Android 成长计划',
      'defaultVersion': 'v4',
      'versions': [
        {
          'id': 'v4',
          'label': 'v4',
          'dir': '.',
          'pageCount': 1,
          'toc': [
            {'title': '总纲', 'page': '00.md'},
          ],
        },
      ],
    }));

    final docDb = AppDatabase.inMemory();
    final learnDb = LearningDatabase.inMemory();
    final settingsStore = SettingsStore(p.join(tmp.path, 'settings.json'));
    settingsStore.save(
      AppSettings.defaultSettings().copyWith('libraryRoots', [rootDir.path.replaceAll('\\', '/')]),
    );
    addTearDown(() {
      docDb.close();
      learnDb.close();
    });

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(docDb),
        learningDatabaseProvider.overrideWithValue(learnDb),
        settingsStoreProvider.overrideWithValue(settingsStore),
      ],
    );
    addTearDown(container.dispose);

    late Ref testRef;
    final refProbe = Provider<void>((ref) => testRef = ref);
    container.read(refProbe);

    await container.read(libraryProvider.notifier).reload();

    // 1. list_libraries 能看到已有合约库
    final listRes = await LearningAgentToolkit.execute(
      ref: testRef,
      sessionId: 's3',
      call: const ToolCallSpec(id: 'l1', name: 'list_libraries', arguments: '{}'),
    );
    expect(listRes.payload['status'], 'ok');
    expect(listRes.payload['count'], 1);

    // 2. 写入新文档库：自动建目录并加载到 libraryProvider
    final createRes = await LearningAgentToolkit.execute(
      ref: testRef,
      sessionId: 's3',
      call: ToolCallSpec(
        id: 'w1',
        name: 'save_library_documents',
        arguments: jsonEncode({
          'library_name': 'Android 配套教程',
          'documents': [
            {
              'path': 'W01-W04-Android-配套教程.md',
              'title': 'W01-W04 配套教程索引',
              'content': '## Week 1\n- Dev.java Collections',
            },
          ],
        }),
      ),
    );
    expect(createRes.payload['status'], 'ok');
    expect(createRes.payload['created_new_library'], isTrue);
    expect(createRes.payload['written_count'], 1);
    expect(
      container.read(libraryProvider).libraries.any((l) => l.name == 'Android 配套教程'),
      isTrue,
    );

    // 3. 写入已有合约库：同步更新 manifest.json 的 toc 与 pageCount
    final appendRes = await LearningAgentToolkit.execute(
      ref: testRef,
      sessionId: 's3',
      call: ToolCallSpec(
        id: 'w2',
        name: 'save_library_documents',
        arguments: jsonEncode({
          'library_name': 'android-roadmap-v4',
          'documents': [
            {
              'path': 'tutorials/w01-java.md',
              'title': 'W01 Java 集合教程',
              'content': '# W01 Java 集合教程\n正文内容',
            },
          ],
        }),
      ),
    );
    expect(appendRes.payload['status'], 'ok');
    expect(appendRes.payload['created_new_library'], isFalse);
    final updatedLib = container.read(libraryProvider).libraries.firstWhere((l) => l.id == 'android-roadmap-v4');
    expect(updatedLib.defaultVersion.orderedPages, contains('tutorials/w01-java.md'));

    // 4. 拦截路径穿越
    final badRes = await LearningAgentToolkit.execute(
      ref: testRef,
      sessionId: 's3',
      call: ToolCallSpec(
        id: 'w3',
        name: 'save_library_documents',
        arguments: jsonEncode({
          'library_name': 'Android 配套教程',
          'documents': [
            {'path': '../../evil.md', 'content': 'bad'},
          ],
        }),
      ),
    );
    expect(badRes.payload['status'], 'error');
    expect(badRes.event?.isError, isTrue);
  });
}
