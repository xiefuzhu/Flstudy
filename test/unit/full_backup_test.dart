import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flstudy/app/app.dart';
import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/core/paths.dart';
import 'package:flstudy/features/ai/history/chat_history.dart';
import 'package:flstudy/features/flashcards/deck_repository.dart';
import 'package:flstudy/features/learning/learning_repository.dart';
import 'package:flstudy/features/library/scanner.dart';
import 'package:flstudy/features/search/rg/rg_service.dart';
import 'package:flstudy/features/search/symbols/symbol_index.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:flstudy/features/settings/settings_model.dart';
import 'package:flstudy/features/settings/settings_store.dart';
import 'package:flstudy/features/sync/full_backup_package.dart';
import 'package:flstudy/features/sync/full_backup_transfer.dart';
import 'package:flstudy/features/window/ui_state.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final fixturesRoot = p.normalize(
    p.join(Directory.current.path, 'test', 'fixtures', 'libraries'),
  );
  final samplePlanMd = File(
    p.join(Directory.current.path, 'test', 'fixtures', 'sample_plan.md'),
  ).readAsStringSync();

  group('FullBackupPackage 全量导出、跨平台还原与往返手动同步', () {
    test('全量导出自动脱敏本机路径与密钥，新设备完整还原且重复导入幂等', () async {
      final tmp = Directory.systemTemp.createTempSync('flstudy_full_bk_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final learnA = LearningDatabase.inMemory();
      final docA = AppDatabase.inMemory();
      addTearDown(() {
        learnA.close();
        docA.close();
      });

      final t1 = DateTime.utc(2026, 12, 19, 8, 0);
      final learnRepoA = LearningRepository(learnA, now: () => t1);
      final plan = learnRepoA.importPlan(samplePlanMd);
      learnRepoA.selectPlan(plan.id, 20261215);
      learnRepoA.accept(
        versionId: plan.id,
        day: 1,
        summary: 'Day 1 完成',
        allTodosDone: true,
      );

      final decksA = DeckRepository(learnA, now: () => t1);
      decksA.createDeck('并发核心', id: 'deck-1');
      decksA.saveCard(
        id: 'card-1',
        deckId: 'deck-1',
        front: '什么是 synchronized 可重入？',
        back: '同一线程再次获取已持有的对象监视器锁不会死锁。',
      );
      decksA.saveCard(
        id: 'card-2',
        deckId: 'deck-1',
        front: '待删除旧卡',
        back: '稍后在另一端删除',
      );
      learnA.upsertRecord('review_state', {
        'id': 'card-1',
        'streak': 2,
        'interval_days': 3,
        'due_at_ms': t1.add(const Duration(days: 3)).millisecondsSinceEpoch,
        'learning_remaining': 0,
        'learning_day_key': 20261219,
        'last_reviewed_at_ms': t1.millisecondsSinceEpoch,
        'total_reviews': 2,
        'lapse_count': 0,
      });

      // 写入带 @root 本机绝对路径后缀的阅读位置与聊天引用，验证跨平台盘符剥离
      docA.db.execute(
        'INSERT INTO reading_position VALUES(?,?,?,?,?,?)',
        [
          'plain-notes@C:/WindowsSpecific/Root',
          'default',
          'README.md',
          'intro',
          0.42,
          1700000010000,
        ],
      );
      final chatRepoA = ChatHistoryRepo(docA);
      const sess = ChatSessionModel(
        id: 'sess-sync-1',
        title: '多线程架构问答',
        scope: ChatScope(libId: 'plain-notes@C:/WindowsSpecific/Root', all: false),
        createdAt: 1700000001000,
        updatedAt: 1700000002000,
      );
      chatRepoA.addCompletedTurn(
        sess,
        const ChatMessageModel(
          stableId: 'msg-u1',
          sessionId: 'sess-sync-1',
          role: 'user',
          content: '解释对象锁',
          createdAt: 1700000001500,
        ),
        const ChatMessageModel(
          stableId: 'msg-a1',
          sessionId: 'sess-sync-1',
          role: 'assistant',
          content: '请参考笔记 [1]',
          reasoning: '先定位并发章节',
          citations: [
            ChatCitation(
              index: 1,
              libKey: 'plain-notes@C:/WindowsSpecific/Root',
              libName: 'Plain Notes',
              versionId: 'default',
              page: 'README.md',
              anchor: 'intro',
              title: '简介',
              breadcrumb: '简介',
              snippet: '锁说明',
            ),
          ],
          createdAt: 1700000002000,
        ),
      );

      final scannedLibs = LibraryScanner.scan([fixturesRoot]).libraries;
      expect(scannedLibs.length, 2);

      final settingsA = AppSettings.fromJson({
        ...AppSettings.defaultSettings().toJson(),
        'libraryRoots': ['C:/SecretUserPath/flDocLibrary'],
        'appearance': {
          'theme': 'dark',
          'accentColor': '#8764B8',
          'bodyFont': 'Microsoft YaHei UI',
          'codeFont': 'Cascadia Code',
          'fontSize': 17,
          'contentMaxWidth': 920,
        },
        'window': {'launchAtStartup': true, 'alwaysOnTop': true},
        'search': {'rgPath': 'C:/tools/rg.exe', 'maxResults': 500},
        'ai': {
          'chat': {
            'baseUrl': 'https://api.example.com/v1',
            'model': 'deepseek-chat',
            'apiKey': 'sk-MUST-NOT-LEAK',
          },
          'syncSecretToken': 'tok-MUST-NOT-LEAK',
        },
      });

      final snapshotA = FullBackupPackage.captureSnapshot(
        learningDb: learnA,
        docDb: docA,
        settings: settingsA,
        libraries: scannedLibs,
        now: t1,
        platformOverride: 'windows',
      );
      final zip1 = p.join(tmp.path, 'export_a.flstudy.zip');
      final manifest = await FullBackupPackage.exportToFile(snapshotA, zip1);

      expect(File(zip1).existsSync(), isTrue);
      expect(manifest.format, FullBackupPackage.formatId);
      expect(manifest.libraries.length, 2);
      expect(manifest.chatSessionCount, 1);
      expect(manifest.chatMessageCount, 2);
      expect(manifest.readingPositionCount, 1);

      // 验证导出的压缩包内绝无敏感凭据或本机路径泄漏
      final rawZipText = utf8.decode(
        ZipDecoder()
            .decodeBytes(File(zip1).readAsBytesSync())
            .findFile(FullBackupPackage.settingsFile)!
            .content as List<int>,
      );
      expect(rawZipText.contains('MUST-NOT-LEAK'), isFalse);
      expect(rawZipText.contains('SecretUserPath'), isFalse);
      expect(rawZipText.contains('C:/tools/rg.exe'), isFalse);
      expect(rawZipText.contains('launchAtStartup'), isFalse);

      // 导入到模拟 Android / macOS 新设备 B
      final learnB = LearningDatabase.inMemory();
      final docB = AppDatabase.inMemory();
      addTearDown(() {
        learnB.close();
        docB.close();
      });
      final storageB = p.join(tmp.path, 'device_b_packages');
      final settingsBInitial = AppSettings.defaultSettings().copyWith(
        'libraryRoots',
        ['/storage/emulated/0/flDocLibrary'],
      );

      final prepared1 = await FullBackupPackage.prepareImport(zip1, storageB);
      final preview1 = FullBackupPackage.previewDiff(
        prepared: prepared1,
        learningDb: learnB,
        docDb: docB,
        mode: BackupMergeMode.smartMerge,
      );
      expect(preview1.learningInsertCount, greaterThanOrEqualTo(5));
      expect(preview1.chatSessionNewCount, 1);
      expect(preview1.chatMessageNewCount, 2);
      expect(preview1.readingPositionApplyCount, 1);

      final res1 = FullBackupPackage.applyImport(
        prepared: prepared1,
        learningDb: learnB,
        docDb: docB,
        currentSettings: settingsBInitial,
        existingLibraries: const [],
        packageStorageDir: storageB,
        mode: BackupMergeMode.smartMerge,
        applySettings: true,
      );

      expect(res1.learningInserted, preview1.learningInsertCount);
      expect(res1.chatMessagesAdded, 2);
      expect(res1.readingPositionsApplied, 1);
      expect(res1.librariesImported, 2);
      expect(res1.importedRoots.length, 2);
      expect(res1.updatedSettings!.theme, 'dark');
      expect(res1.updatedSettings!.accentColor, '#8764B8');
      expect(res1.updatedSettings!.fontSize, 17);
      expect(res1.updatedSettings!.chatModel, 'deepseek-chat');
      // 保留设备 B 自身根路径并追加导入的知识库包路径
      expect(
        res1.updatedSettings!.libraryRoots.first,
        '/storage/emulated/0/flDocLibrary',
      );

      final posB = docB.readingPosition('plain-notes', 'default', 'README.md');
      expect(posB, isNotNull);
      expect(posB!.anchor, 'intro');
      expect(posB.ratio, closeTo(0.42, 1e-6));

      final msgsB = ChatHistoryRepo(docB).loadMessages('sess-sync-1');
      expect(msgsB.length, 2);
      expect(msgsB.last.reasoning, '先定位并发章节');
      expect(msgsB.last.citations.single.libKey, 'plain-notes');

      // 重复导入同一备份包完全幂等（0 新增、0 更新）
      final libsBLoaded = LibraryScanner.scan(res1.importedRoots).libraries;
      final resDup = FullBackupPackage.applyImport(
        prepared: prepared1,
        learningDb: learnB,
        docDb: docB,
        currentSettings: res1.updatedSettings!,
        existingLibraries: libsBLoaded,
        packageStorageDir: storageB,
        mode: BackupMergeMode.smartMerge,
        applySettings: true,
      );
      expect(resDup.learningInserted, 0);
      expect(resDup.learningUpdated, 0);
      expect(resDup.chatMessagesAdded, 0);
      expect(resDup.readingPositionsApplied, 0);
      expect(resDup.importedRoots, isEmpty);
    });

    test('往返手动同步（A -> B 修改闪卡/删除旧卡/同会话追问/推进阅读 -> 导回 A 智能增量合并）', () async {
      final tmp = Directory.systemTemp.createTempSync('flstudy_roundtrip_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final learnA = LearningDatabase.inMemory();
      final docA = AppDatabase.inMemory();
      final learnB = LearningDatabase.inMemory();
      final docB = AppDatabase.inMemory();
      addTearDown(() {
        learnA.close();
        docA.close();
        learnB.close();
        docB.close();
      });

      // 1. 设备 A 初始数据（t = 1000）
      learnA.upsertRecord('deck', {
        'id': 'd1',
        'name': 'Java',
        'description': '',
        'sort_order': 0,
        'created_at': 1000,
      });
      learnA.db.execute("UPDATE deck SET updated_at=1000 WHERE id='d1'");

      learnA.upsertRecord('card', {
        'id': 'c1',
        'deck_id': 'd1',
        'front': 'Q1',
        'back': 'A1',
        'tags_json': '[]',
        'sort_order': 0,
        'source': 'manual',
        'batch_day_key': null,
        'created_at': 1000,
      });
      learnA.db.execute("UPDATE card SET updated_at=1000 WHERE id='c1'");

      learnA.upsertRecord('card', {
        'id': 'c2',
        'deck_id': 'd1',
        'front': 'Q2',
        'back': 'A2',
        'tags_json': '[]',
        'sort_order': 1,
        'source': 'manual',
        'batch_day_key': null,
        'created_at': 1000,
      });
      learnA.db.execute("UPDATE card SET updated_at=1000 WHERE id='c2'");

      learnA.upsertRecord('review_state', {
        'id': 'c1',
        'streak': 1,
        'interval_days': 1,
        'due_at_ms': 2000,
        'learning_remaining': 0,
        'learning_day_key': 20261219,
        'last_reviewed_at_ms': 1000,
        'total_reviews': 1,
        'lapse_count': 0,
      });
      learnA.db.execute("UPDATE review_state SET updated_at=1000 WHERE id='c1'");

      docA.db.execute(
        'INSERT INTO reading_position VALUES(?,?,?,?,?,?)',
        ['plain-notes', 'default', 'README.md', 's1', 0.20, 1000],
      );
      ChatHistoryRepo(docA).addCompletedTurn(
        const ChatSessionModel(
          id: 'sess-rt',
          title: '第一轮会话',
          scope: ChatScope(all: true),
          createdAt: 1000,
          updatedAt: 1000,
        ),
        const ChatMessageModel(
          stableId: 'm1',
          sessionId: 'sess-rt',
          role: 'user',
          content: '第一问',
          createdAt: 1000,
        ),
        const ChatMessageModel(
          stableId: 'm2',
          sessionId: 'sess-rt',
          role: 'assistant',
          content: '第一答',
          createdAt: 1001,
        ),
      );

      // 构造可变知识库目录用于验证知识库修改后往返替换旧托管副本
      final customLibParent = Directory(p.join(tmp.path, 'lib_src'))..createSync();
      final customLibDir = Directory(p.join(customLibParent.path, 'my-notes'))..createSync();
      File(p.join(customLibDir.path, 'note.md')).writeAsStringSync('# 笔记 v1\n初始内容');
      final libsV1 = LibraryScanner.scan([customLibParent.path]).libraries;

      final zipAtoB = p.join(tmp.path, 'a_to_b.flstudy.zip');
      await FullBackupPackage.exportToFile(
        FullBackupPackage.captureSnapshot(
          learningDb: learnA,
          docDb: docA,
          settings: AppSettings.defaultSettings(),
          libraries: libsV1,
        ),
        zipAtoB,
      );

      // 2. 导入到设备 B
      final storageB = p.join(tmp.path, 'pkg_b');
      final prepB = await FullBackupPackage.prepareImport(zipAtoB, storageB);
      final resB = FullBackupPackage.applyImport(
        prepared: prepB,
        learningDb: learnB,
        docDb: docB,
        currentSettings: AppSettings.defaultSettings(),
        existingLibraries: const [],
        packageStorageDir: storageB,
        mode: BackupMergeMode.smartMerge,
        applySettings: false,
      );

      // 3. 在设备 B 上继续学习（t = 5000）：
      // - 复习 c1 推进 total_reviews = 3
      // - 删除 c2
      // - 在同一会话 sess-rt 中追加第 2 轮问答（m3, m4）
      // - 阅读位置推进到 0.88
      // - 修改托管知识库文档内容为 v2
      learnB.upsertRecord('review_state', {
        'id': 'c1',
        'streak': 3,
        'interval_days': 7,
        'due_at_ms': 9000,
        'learning_remaining': 0,
        'learning_day_key': 20261220,
        'last_reviewed_at_ms': 5000,
        'total_reviews': 3,
        'lapse_count': 0,
      });
      learnB.db.execute("UPDATE review_state SET updated_at=5000 WHERE id='c1'");

      learnB.deleteRecord('card', 'c2');
      learnB.db.execute("UPDATE card SET updated_at=5000 WHERE id='c2'");

      ChatHistoryRepo(docB).addCompletedTurn(
        const ChatSessionModel(
          id: 'sess-rt',
          title: '第一轮会话',
          scope: ChatScope(all: true),
          createdAt: 1000,
          updatedAt: 5000,
        ),
        const ChatMessageModel(
          stableId: 'm3',
          sessionId: 'sess-rt',
          role: 'user',
          content: '平板上的追问',
          createdAt: 5000,
        ),
        const ChatMessageModel(
          stableId: 'm4',
          sessionId: 'sess-rt',
          role: 'assistant',
          content: '平板上的回答',
          createdAt: 5001,
        ),
      );
      docB.db.execute(
        'INSERT OR REPLACE INTO reading_position VALUES(?,?,?,?,?,?)',
        ['my-notes', 'default', 'note.md', 'v2', 0.88, 5000],
      );

      final bLibLoaded = LibraryScanner.scan(resB.importedRoots).libraries;
      File(p.join(bLibLoaded.single.dir, 'note.md')).writeAsStringSync('# 笔记 v2\n平板补充的新段落');

      // 同时设备 A 本地将 deck 标题改成了更新的（t = 9000），验证 smartMerge 不会用 B 的旧（t = 1000）覆盖 A 的新修改
      learnA.upsertRecord('deck', {
        'id': 'd1',
        'name': 'Java 进阶（A 端最新重命名）',
        'description': '',
        'sort_order': 0,
        'created_at': 1000,
      });
      learnA.db.execute("UPDATE deck SET updated_at=9000 WHERE id='d1'");

      // 4. 从设备 B 导出并导回设备 A
      final zipBtoA = p.join(tmp.path, 'b_to_a.flstudy.zip');
      await FullBackupPackage.exportToFile(
        FullBackupPackage.captureSnapshot(
          learningDb: learnB,
          docDb: docB,
          settings: AppSettings.defaultSettings(),
          libraries: LibraryScanner.scan(resB.importedRoots).libraries,
        ),
        zipBtoA,
      );

      final storageA = p.join(tmp.path, 'pkg_a');
      // 先模拟 A 上之前也托管了一份旧 v1 知识库包，验证新版导入时自动替换旧托管 root
      final oldPrepA = await FullBackupPackage.prepareImport(zipAtoB, storageA);
      final oldRootA = oldPrepA.extractedLibraries.single.root;
      final settingsABefore = AppSettings.defaultSettings().copyWith(
        'libraryRoots',
        [oldRootA],
      );
      final existingLibsOnA = LibraryScanner.scan([oldRootA]).libraries;

      final prepBackToA = await FullBackupPackage.prepareImport(zipBtoA, storageA);
      final resBackToA = FullBackupPackage.applyImport(
        prepared: prepBackToA,
        learningDb: learnA,
        docDb: docA,
        currentSettings: settingsABefore,
        existingLibraries: existingLibsOnA,
        packageStorageDir: storageA,
        mode: BackupMergeMode.smartMerge,
        applySettings: false,
      );

      // c1 复习次数推进至 3；c2 同步软删除；d1 保留 A 端更新的名字！
      expect(learnA.getRecord('review_state', 'c1')!['total_reviews'], 3);
      expect(learnA.getRecord('card', 'c2'), isNull);
      expect(learnA.getRecord('deck', 'd1')!['name'], 'Java 进阶（A 端最新重命名）');

      // 聊天会话没有裂变，仍为 1 个会话且合并为 4 条消息
      final sessionsA = ChatHistoryRepo(docA).listSessions();
      expect(sessionsA.length, 1);
      final messagesA = ChatHistoryRepo(docA).loadMessages('sess-rt');
      expect(messagesA.map((m) => m.content).toList(), [
        '第一问',
        '第一答',
        '平板上的追问',
        '平板上的回答',
      ]);

      // 阅读进度推进至 0.88
      expect(
        docA.readingPosition('my-notes', 'default', 'note.md')!.ratio,
        closeTo(0.88, 1e-6),
      );

      // 旧托管知识库 root 已被新 v2 root 替换，无重复库
      expect(resBackToA.replacedManagedRoots, [oldRootA]);
      final finalLibsA = LibraryScanner.scan(
        resBackToA.updatedSettings!.libraryRoots,
      ).libraries;
      expect(finalLibsA.length, 1);
      expect(
        File(p.join(finalLibsA.single.dir, 'note.md')).readAsStringSync(),
        contains('平板补充的新段落'),
      );
    });

    test('拒绝损坏、缺少清单或含路径穿越条目的恶意压缩包', () async {
      final tmp = Directory.systemTemp.createTempSync('flstudy_bad_bk_');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final storage = p.join(tmp.path, 'pkg');

      // 1. 损坏字节
      final broken = File(p.join(tmp.path, 'broken.zip'))
        ..writeAsBytesSync([1, 2, 3, 4, 5]);
      await expectLater(
        FullBackupPackage.prepareImport(broken.path, storage),
        throwsA(isA<FormatException>()),
      );

      // 2. 路径穿越 ../evil.txt
      final evilArchive = Archive()
        ..addFile(ArchiveFile.string(
          FullBackupPackage.descriptorFile,
          jsonEncode({'format': FullBackupPackage.formatId}),
        ))
        ..addFile(ArchiveFile.string('../evil.txt', 'pwn'));
      final evilZip = File(p.join(tmp.path, 'evil.zip'))
        ..writeAsBytesSync(ZipEncoder().encode(evilArchive));
      await expectLater(
        FullBackupPackage.prepareImport(evilZip.path, storage),
        throwsA(isA<FormatException>()),
      );
    });
  });

  testWidgets('设置页「学习同步」展示全量备份卡片，且导入预览弹窗可交互合并数据', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('flstudy_bk_ui_');
    AppPaths.setForTest(tmp.path);
    final docDb = AppDatabase.inMemory();
    final learnDb = LearningDatabase.inMemory();
    final uiState = UiState({});
    final store = SettingsStore(p.join(tmp.path, 'settings.json'));
    store.save(
      AppSettings.defaultSettings()
          .copyWith('oobeCompleted', true)
          .copyWith('libraryRoots', const <String>[]),
    );

    // 先准备一个待导入的真实全量备份包
    final srcLearn = LearningDatabase.inMemory();
    final srcDoc = AppDatabase.inMemory();
    DeckRepository(srcLearn).createDeck('跨端分享卡组', id: 'shared-deck');
    DeckRepository(srcLearn).saveCard(
      id: 'shared-card-1',
      deckId: 'shared-deck',
      front: '跨端备份格式后缀是什么？',
      back: '.flstudy.zip',
    );
    final backupZipPath = p.join(tmp.path, 'incoming.flstudy.zip');
    await tester.runAsync(
      () => FullBackupPackage.exportToFile(
        FullBackupPackage.captureSnapshot(
          learningDb: srcLearn,
          docDb: srcDoc,
          settings: AppSettings.defaultSettings(),
          libraries: const [],
        ),
        backupZipPath,
      ),
    );
    srcLearn.close();
    srcDoc.close();

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(docDb),
        learningDatabaseProvider.overrideWithValue(learnDb),
        uiStateProvider.overrideWithValue(uiState),
        windowServiceProvider.overrideWithValue(null),
        settingsStoreProvider.overrideWithValue(store),
        credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
        rgServiceProvider.overrideWithValue(RgService.local()),
      ],
    );
    addTearDown(() {
      tester.view.reset();
      container.dispose();
      store.dispose();
      uiState.dispose();
      docDb.close();
      learnDb.close();
      tmp.deleteSync(recursive: true);
    });

    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 820);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const FlDocApp(platform: TargetPlatform.windows),
      ),
    );
    await tester.pumpAndSettle();

    // 打开设置页，默认即在「学习同步」看到全量备份三按钮卡片
    await tester.tap(find.byKey(const ValueKey('desktop-rail-settings-btn')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('full-backup-card')), findsOneWidget);
    expect(find.byKey(const ValueKey('full-backup-export-btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('full-backup-share-btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('full-backup-import-btn')), findsOneWidget);

    // 在 runAsync 中完成真实 Isolate 解包校验，随后弹出预览确认对话框交互合并
    final pkgStorage = p.join(tmp.path, 'imported_packages');
    final prepared = await tester.runAsync(
      () => FullBackupPackage.prepareImport(backupZipPath, pkgStorage),
    );
    expect(prepared, isNotNull);

    final Element ctx = tester.element(find.byKey(const ValueKey('full-backup-card')));
    final future = container
        .read(fullBackupTransferProvider)
        .importPreparedBackup(ctx, prepared!, packageStorageOverride: pkgStorage);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('full-backup-import-dialog')), findsOneWidget);
    expect(find.textContaining('预计同步变更'), findsOneWidget);

    // 切换合并方式单选框与偏好设置勾选框均正常响应
    await tester.tap(find.byKey(const ValueKey('backup-mode-overwrite')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('backup-mode-smart-merge')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('full-backup-confirm-import-btn')));
    await tester.pumpAndSettle();
    expect(await future, isTrue);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    expect(learnDb.getRecord('deck', 'shared-deck')!['name'], '跨端分享卡组');
    expect(learnDb.getRecord('card', 'shared-card-1')!['back'], '.flstudy.zip');
    expect(tester.takeException(), isNull);
  });
}
