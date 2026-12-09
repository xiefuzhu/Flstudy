import 'dart:convert';
import 'dart:io';

import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/features/ai/agent_tools.dart';
import 'package:flstudy/features/ai/client/openai_client.dart';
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
}
