import 'dart:io';
import 'dart:ui' as ui;

import 'package:flstudy/app/app.dart';
import 'package:flstudy/app/learning_navigation.dart';
import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/core/learning_day.dart';
import 'package:flstudy/core/paths.dart';
import 'package:flstudy/features/flashcards/deck_repository.dart';
import 'package:flstudy/features/flashcards/models.dart';
import 'package:flstudy/features/flashcards/review_controller.dart';
import 'package:flstudy/features/ai/agent_tools.dart';
import 'package:flstudy/features/ai/ai_controller.dart';
import 'package:flstudy/features/ai/client/openai_client.dart';
import 'package:flstudy/features/ai/history/chat_history.dart';
import 'package:flstudy/features/learning/learning_controller.dart';
import 'package:flstudy/features/reader/find/find_controller.dart';
import 'package:flstudy/features/library/models.dart';
import 'package:flstudy/features/learning/learning_repository.dart';
import 'package:flstudy/features/library/library_controller.dart';
import 'package:flstudy/features/search/symbols/symbol_index.dart';
import 'package:flstudy/features/reader/navigation/navigation_controller.dart';
import 'package:flstudy/features/search/rg/rg_service.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:flstudy/features/settings/settings_model.dart';
import 'package:flstudy/features/settings/settings_store.dart';
import 'package:flstudy/features/window/ui_state.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final fixturesRoot = p.normalize(p.join(Directory.current.path, 'test', 'fixtures', 'libraries'));
  final samplePlanMd = File(p.join(Directory.current.path, 'test', 'fixtures', 'sample_plan.md')).readAsStringSync();

  /// 构造测试容器：可预置开始日、已验收天数、固定上海时刻和闪卡数据。
  (ProviderContainer, Directory, AppDatabase, LearningDatabase, SettingsStore, UiState) makeWorkspaceEnv({
    DateTime? fixedNow,
    DateTime Function()? clock,
    bool seedPlan = true,
    int startDayKey = 20261201,
    int acceptedCount = 15,
    bool seedTodayBatchCompleted = false,
  }) {
    final tmp = Directory.systemTemp.createTempSync('fldoc_ws_');
    AppPaths.setForTest(tmp.path);
    final docDb = AppDatabase.inMemory();
    final learnDb = LearningDatabase.inMemory();
    final ui = UiState({});
    final store = SettingsStore(p.join(tmp.path, 'settings.json'));
    store.save(
      AppSettings.defaultSettings()
          .copyWith('oobeCompleted', true)
          .copyWith('libraryRoots', [fixturesRoot.replaceAll('\\', '/')]),
    );
    DateTime nowFn() => clock?.call() ?? fixedNow ?? DateTime.utc(2026, 12, 18, 1, 0); // 上海 2026-12-18 09:00

    if (seedPlan) {
      final repo = LearningRepository(learnDb, now: nowFn);
      final plan = repo.importPlan(samplePlanMd);
      repo.selectPlan(plan.id, startDayKey);
      for (var d = 1; d <= acceptedCount; d++) {
        repo.accept(versionId: plan.id, day: d, summary: 'Day $d 已完成', allTodosDone: true);
      }
      if (seedTodayBatchCompleted) {
        final dk = learningDayKey(nowFn());
        learnDb.upsertRecord('card_batch', {
          'id': 'batch-$dk',
          'day_key': dk,
          'card_ids_json': '["c-done"]',
          'status': 'ready',
          'created_at': nowFn().millisecondsSinceEpoch,
        });
        learnDb.upsertRecord('deck', {'id': kDailyDeckId, 'name': 'AI 每日新卡', 'description': '', 'sort_order': 0, 'created_at': 1});
        learnDb.upsertRecord('card', {
          'id': 'c-done',
          'deck_id': kDailyDeckId,
          'front': 'Q',
          'back': 'A',
          'tags_json': '[]',
          'sort_order': 0,
          'source': 'daily',
          'batch_day_key': dk,
          'created_at': 1,
        });
        learnDb.upsertRecord('review_state', {
          'id': 'c-done',
          'streak': 1,
          'interval_days': 1,
          'due_at_ms': nowFn().add(const Duration(days: 1)).millisecondsSinceEpoch,
          'learning_remaining': 0,
          'learning_day_key': dk,
          'last_reviewed_at_ms': nowFn().millisecondsSinceEpoch,
          'total_reviews': 4,
          'lapse_count': 0,
        });
      }
    }

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(docDb),
        learningDatabaseProvider.overrideWithValue(learnDb),
        learningClockProvider.overrideWithValue(nowFn),
        uiStateProvider.overrideWithValue(ui),
        windowServiceProvider.overrideWithValue(null),
        settingsStoreProvider.overrideWithValue(store),
        credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
        rgServiceProvider.overrideWithValue(RgService.local()),
      ],
    );
    return (container, tmp, docDb, learnDb, store, ui);
  }

  test('计时按运行区间结算，未到期、已暂停和首日推迟不能登记', () async {
    var now = DateTime.utc(2026, 12, 18, 1);
    final (container, tmp, docDb, learnDb, store, ui) =
        makeWorkspaceEnv(clock: () => now, startDayKey: 20261219, acceptedCount: 0);
    addTearDown(() {
      container.dispose();
      store.dispose();
      ui.dispose();
      docDb.close();
      learnDb.close();
      tmp.deleteSync(recursive: true);
    });
    final ctl = container.read(learningControllerProvider.notifier);
    LearningState current() => container.read(learningControllerProvider);
    ctl.startCodingTimer();
    ctl.addManualCodingMinutes(15);
    await ctl.submitCode(language: 'dart', code: 'void main() {}');
    expect(current().timerRunning, isFalse);
    expect(current().codeSubmissions, isEmpty);
    expect(current().codingMinutesToday, 0);
    ctl.updateStartDay(current().selection!.instanceId, 20261218);
    expect(ctl.postponeToday(), isTrue);
    expect(current().progress!.todayDone, isFalse);
    expect(current().canStudy, isFalse);
    expect(ctl.undoPostponeToday(), isTrue);
    final start = now;
    ctl.startCodingTimer();
    now = now.add(const Duration(seconds: 65));
    ctl.pauseCodingTimer();
    expect(ctl.elapsed.value, 65);
    now = now.add(const Duration(minutes: 12));
    ctl.startCodingTimer();
    now = now.add(const Duration(seconds: 55));
    ctl.finishCodingTimer();
    final record = current().codingSessions.single;
    expect(record['minutes'], 2);
    expect(record['started_at'], start.millisecondsSinceEpoch);
    expect(record['ended_at'], now.millisecondsSinceEpoch);
    ctl.setRoutePaused(true);
    ctl.startCodingTimer();
    ctl.addManualCodingMinutes(15);
    expect(current().timerRunning, isFalse);
    expect(current().codingMinutesToday, 2);
  });

  test('助手待确认操作在切换到另一实例后拒绝落库', () async {
    final (container, tmp, docDb, learnDb, store, ui) = makeWorkspaceEnv();
    addTearDown(() {
      container.dispose();
      store.dispose();
      ui.dispose();
      docDb.close();
      learnDb.close();
      tmp.deleteSync(recursive: true);
    });
    final ref = container.read(Provider<Ref>((ref) => ref));
    final result = await LearningAgentToolkit.execute(
      ref: ref, sessionId: 'fixture',
      call: const ToolCallSpec(id: 'pause-test', name: 'adjust_route_schedule', arguments: '{"action":"pause"}'),
    );
    final ctl = container.read(learningControllerProvider.notifier);
    final original = container.read(learningControllerProvider).selection!;
    ctl.selectPlanVersion(original.versionId, original.startDayKey, startNew: true);
    expect(container.read(learningControllerProvider).selection!.instanceId, isNot(original.instanceId));
    expect(() => result.pendingAction!.execute(ref), throwsA(isA<LearningRuleException>()));
    expect(container.read(learningRepositoryProvider).selection()!.paused, isFalse);
  });

  testWidgets('Fluent 布局在窗口、分屏和触屏尺寸下可渲染', (tester) async {
    final (container, tmp, docDb, learnDb, store, uiState) = makeWorkspaceEnv(seedTodayBatchCompleted: true);
    final capturePath = Platform.environment['FLSTUDY_CAPTURE_DIR'];
    addTearDown(() {
      tester.view.reset();
      container.dispose();
      store.dispose();
      uiState.dispose();
      docDb.close();
      learnDb.close();
      tmp.deleteSync(recursive: true);
    });
    tester.view.devicePixelRatio = 1;
    final key = GlobalKey();
    if (capturePath != null) {
      await tester.runAsync(() async {
        final fontPath = Platform.environment['FLSTUDY_CAPTURE_FONT'] ??
            (Platform.isWindows ? p.join(Platform.environment['SystemRoot']!, 'Fonts', 'msyh.ttc') : null);
        if (fontPath == null) throw StateError('截图需要通过 FLSTUDY_CAPTURE_FONT 指定中文字体');
        final font = ByteData.sublistView(await File(fontPath).readAsBytes());
        await (FontLoader('MaterialIcons')..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
        for (final family in ['Microsoft YaHei UI', 'Segoe UI']) {
          await (FontLoader(family)..addFont(Future.value(font))).load();
        }
        if (Platform.isWindows) {
          final mono = File(p.join(Platform.environment['SystemRoot']!, 'Fonts', 'consola.ttf'));
          final code = ByteData.sublistView(await mono.readAsBytes());
          for (final family in ['Consolas', 'Cascadia Code', 'monospace']) {
            await (FontLoader(family)..addFont(Future.value(code))).load();
          }
        }
        for (final family in ['FluentIcons', 'SegoeIcons']) {
          final asset = 'packages/fluent_ui/fonts/$family.ttf';
          await (FontLoader('packages/fluent_ui/$family')..addFont(rootBundle.load(asset))).load();
        }
      });
    }
    Future<void> capture(String name) async {
      if (capturePath == null) return;
      final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        try {
          final pixels = await image.toByteData(format: ui.ImageByteFormat.png);
          final file = File(p.join(capturePath, '$name.png'));
          file.parent.createSync(recursive: true);
          file.writeAsBytesSync(pixels!.buffer.asUint8List(pixels.offsetInBytes, pixels.lengthInBytes));
        } finally {
          image.dispose();
        }
      });
    }
    const viewports = [
      ('windows-wide', TargetPlatform.windows, Size(1280, 800)),
      ('windows-narrow', TargetPlatform.windows, Size(680, 760)),
      ('macos', TargetPlatform.macOS, Size(1100, 800)),
      ('tablet-landscape', TargetPlatform.android, Size(1180, 780)),
      ('tablet-portrait', TargetPlatform.android, Size(820, 1150)),
      ('tablet-split', TargetPlatform.android, Size(570, 880)),
      ('android-phone', TargetPlatform.android, Size(390, 844)),
    ];
    for (final (name, platform, size) in viewports) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: RepaintBoundary(key: key, child: FlDocApp(key: ValueKey(platform), platform: platform)),
      ));
      await tester.pumpAndSettle();
      expect(find.text('今日学习'), findsOneWidget, reason: name);
      expect(tester.takeException(), isNull, reason: name);
      await capture(name);
    }
    final repo = container.read(learningRepositoryProvider);
    final selection = repo.selection()!;
    final task = repo.planVersion(selection.versionId)!.dayAt(repo.progress()!.actualDay!)!;
    final todo = task.todos.first;
    await capture('todo-01-before');
    repo.setTodo(selection.versionId, task.day, todo.id, true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 65));
    await capture('todo-02-transition');
    await tester.pumpAndSettle();
    await capture('todo-03-after');
    if (capturePath == null) return;

    final nav = container.read(learningNavProvider.notifier);
    container.read(settingsProvider.notifier).set('appearance.theme', 'dark');
    tester.platformDispatcher.textScaleFactorTestValue = 1.25;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    await capture('phone-large-dark');
    final decks = container.read(deckRepositoryProvider);
    decks.createDeck('学习日规则', id: 'capture');
    decks.saveCard(id: 'first', deckId: 'capture', front: '学习日何时切换？', back: '上海时间每天 04:00。');
    decks.saveCard(id: 'second', deckId: 'capture', front: '暂停计时后会继续累计吗？', back: '只记录实际编码时长。');
    nav.openReview(deckId: 'capture', includeDeckNew: true);
    await tester.pumpAndSettle();
    await capture('flip-01-front');
    await tester.tap(find.byKey(const ValueKey('flashcard-flip-surface')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 145));
    await capture('flip-02-turn');
    await tester.pumpAndSettle();
    await capture('flip-03-back');
    await tester.tap(find.byKey(const ValueKey('rate-familiar')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    await capture('rate-01-transition');
    await tester.pumpAndSettle();
    await capture('rate-02-next');
    nav.back();
    await tester.pumpAndSettle();
    tester.platformDispatcher.clearTextScaleFactorTestValue();
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: RepaintBoundary(key: key, child: const FlDocApp(platform: TargetPlatform.windows)),
    ));
    await tester.pumpAndSettle();
    await capture('wide-dark');
    container.read(settingsProvider.notifier).set('appearance.theme', 'light');
    for (final tab in [LearningTab.growth, LearningTab.route, LearningTab.flashcards, LearningTab.knowledge]) {
      nav.selectTab(tab);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 70));
      await capture('tab-${tab.name}-transition');
      await tester.pumpAndSettle();
      await capture('tab-${tab.name}');
    }
    for (var i = 0; i < 40 && !container.read(libraryProvider).loadedOnce; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    final library = container.read(libraryProvider).libraries.firstWhere((lib) => lib.name == 'Riverpod');
    await tester.runAsync(() => container.read(navigationProvider.notifier).openLibrary(library));
    for (var i = 0; i < 12; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 40));
    }
    expect(container.read(navigationProvider).page?.lib.name, 'Riverpod');
    await capture('reader');
    nav.openSettings(section: 'sync');
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 40));
    }
    await capture('settings-sync');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 手机端（窄屏 + 大字）：默认今日、落后天数、推迟/撤销、验收推进与成长页右上角设置入口', (tester) async {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1;
    // 同时验证大字号缩放不溢出错位
    tester.platformDispatcher.textScaleFactorTestValue = 1.25;
    final (container, tmp, docDb, learnDb, store, ui) = makeWorkspaceEnv(
      seedTodayBatchCompleted: true,
    );
    addTearDown(() {
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      tester.view.reset();
      container.dispose();
      store.dispose();
      ui.dispose();
      docDb.close();
      learnDb.close();
      tmp.deleteSync(recursive: true);
    });

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const FlDocApp(platform: TargetPlatform.android),
    ));
    await tester.pumpAndSettle();

    final nav = container.read(learningNavProvider.notifier);
    nav.selectTab(LearningTab.knowledge);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(container.read(learningNavProvider).tab, LearningTab.today);
    // 默认打开今日：无底部大方块遮挡，保留左侧滑动把手并可右滑唤出电脑风格导航抽屉
    expect(find.byKey(const ValueKey('android-bottom-nav')), findsNothing);
    expect(find.byKey(const ValueKey('android-drawer-edge-handle')), findsOneWidget);
    expect(find.text('MY LEARNING SPACE'), findsNothing);
    expect(find.text('今日学习'), findsOneWidget);
    expect(find.text('测试样例'), findsOneWidget);

    await tester.flingFrom(const Offset(24, 300), const Offset(220, 0), 900);
    await tester.pumpAndSettle();
    final drawer = find.byKey(const ValueKey('android-nav-drawer'));
    expect(drawer, findsOneWidget);
    for (final label in ['今日', '闪卡', '知识库', '路线', '成长', '设置']) {
      expect(find.descendant(of: drawer, matching: find.text(label)), findsOneWidget);
    }
    await tester.tapAt(const Offset(330, 390));
    await tester.pumpAndSettle();
    expect(drawer, findsNothing);

    // 计划 Day 18、实际 Day 16 -> 显示落后 2 天、推迟按钮（余 3）
    expect(find.text('Day 16 / 168'), findsOneWidget);
    expect(find.text('落后 2 天'), findsOneWidget);
    expect(find.text('推迟一天 (余3)'), findsOneWidget);

    // 点击「推迟一天」-> 落后变为 1 天，按钮变为「撤销推迟 (余2)」
    await tester.tap(find.text('推迟一天 (余3)'));
    await tester.pumpAndSettle();
    expect(find.text('落后 1 天'), findsOneWidget);
    expect(find.text('撤销推迟 (余2)'), findsOneWidget);

    // 撤销推迟 -> 退回额度，恢复落后 2 天
    await tester.tap(find.text('撤销推迟 (余2)'));
    await tester.pumpAndSettle();
    expect(find.text('落后 2 天'), findsOneWidget);
    expect(find.text('推迟一天 (余3)'), findsOneWidget);

    // 勾完 Day 16 全部非闪卡 Todo（闪卡类已因 seedTodayBatchCompleted 自动勾选）
    final day16 = container.read(learningRepositoryProvider).planVersion(
          container.read(learningRepositoryProvider).selection()!.versionId,
        )!.dayAt(16)!;
    for (final todo in day16.todos) {
      if (todo.category.name == 'flashcard') continue;
      final finder = find.text(todo.title);
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    // 全部 Todo 勾完后出现「确认验收」按钮
    final acceptBtn = find.text('确认验收');
    await tester.ensureVisible(acceptBtn);
    expect(acceptBtn, findsOneWidget);
    await tester.tap(acceptBtn);
    await tester.pumpAndSettle();

    // 验收弹窗提交摘要 -> 推进到 Day 17，落后变为 1 天
    await tester.enterText(find.byType(TextBox).last, 'Day 16 独立编码及单测通过');
    await tester.tap(find.text('确认验收').last);
    await tester.pumpAndSettle();
    expect(find.text('Day 17 / 168'), findsOneWidget);
    expect(find.text('落后 1 天'), findsOneWidget);

    // 右滑唤出抽屉切到「成长」页 -> 右上角有设置入口，点击可进入学习同步设置
    await tester.flingFrom(const Offset(24, 300), const Offset(220, 0), 900);
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: drawer, matching: find.text('成长')));
    await tester.pumpAndSettle();
    expect(drawer, findsNothing);
    expect(find.byKey(const ValueKey('mobile-growth-settings-btn')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('mobile-growth-settings-btn')));
    await tester.pumpAndSettle();
    expect(find.text('学习同步与迁移'), findsOneWidget);
    expect(find.byKey(const ValueKey('sync-pair-submit-btn')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 平板宽屏：左侧五栏与底部设置入口 + 三栏宽屏布局', (tester) async {
    tester.view.physicalSize = const Size(1024, 768);
    tester.view.devicePixelRatio = 1;
    final (container, tmp, docDb, learnDb, store, ui) = makeWorkspaceEnv();
    addTearDown(() {
      tester.view.reset();
      container.dispose();
      store.dispose();
      ui.dispose();
      docDb.close();
      learnDb.close();
      tmp.deleteSync(recursive: true);
    });

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const FlDocApp(platform: TargetPlatform.android),
    ));
    await tester.pumpAndSettle();

    // 平板宽屏隐藏手机底部导航，改为左侧五栏 + 底部设置入口
    expect(find.byKey(const ValueKey('android-bottom-nav')), findsNothing);
    expect(find.byKey(const ValueKey('tablet-sidebar-settings-btn')), findsOneWidget);
    expect(find.text('今日学习'), findsOneWidget);
    expect(find.text('AI 学习助手'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows 桌面端：左侧导航轨、闪卡抽背、快捷键切回知识库打开文档', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    final (container, tmp, docDb, learnDb, store, ui) = makeWorkspaceEnv();
    addTearDown(() {
      tester.view.reset();
      container.dispose();
      store.dispose();
      ui.dispose();
      docDb.close();
      learnDb.close();
      tmp.deleteSync(recursive: true);
    });

    // 预置一张卡用于验证抽背界面
    final deckRepo = DeckRepository(learnDb, now: container.read(learningClockProvider));
    final dk = learningDayKey(container.read(learningClockProvider)());
    deckRepo.createDeck('核心卡组', id: 'd-test');
    deckRepo.saveCard(
      id: 'c-test',
      deckId: 'd-test',
      front: '什么是学习日换日规则？',
      back: '固定 UTC+8，每天上海时间 04:00 换日。',
      source: 'daily',
      batchDayKey: dk,
    );

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const FlDocApp(platform: TargetPlatform.windows),
    ));
    for (var i = 0; i < 40; i++) {
      if (container.read(libraryProvider).loadedOnce) break;
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pumpAndSettle();

    // 默认在今日，显示 Windows 左侧五栏导航与底部设置入口
    expect(find.byKey(const ValueKey('desktop-nav-rail')), findsOneWidget);
    expect(find.byKey(const ValueKey('desktop-rail-settings-btn')), findsOneWidget);
    expect(find.text('今日学习'), findsOneWidget);

    // 宽屏支持手动隐藏与重新展开中间概览栏（统计与 AI 学习助手），并持久化到 UiState
    expect(find.byKey(const ValueKey('today-side-pane')), findsOneWidget);
    expect(find.byKey(const ValueKey('today-pane-resize-divider')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('today-toggle-side-pane-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('today-side-pane')), findsNothing);
    expect(find.byKey(const ValueKey('today-pane-resize-divider')), findsNothing);
    expect(ui.todaySidePaneVisible, isFalse);
    await tester.tap(find.byKey(const ValueKey('today-toggle-side-pane-button')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('today-side-pane')), findsOneWidget);
    expect(ui.todaySidePaneVisible, isTrue);

    // 切到闪卡并完成一次翻面抽背
    await tester.tap(find.text('闪卡').first);
    await tester.pumpAndSettle();
    expect(find.text('开始今日复习'), findsOneWidget);
    await tester.tap(find.byIcon(FluentIcons.edit).last);
    await tester.pumpAndSettle();
    expect(find.text('编辑闪卡'), findsOneWidget);
    final deck = container.read(deckRepositoryProvider);
    deck.saveCard(id: 'c-test', deckId: 'd-test', front: '另一设备修改的问题', back: '新答案');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('卡片已修改或删除'), findsOneWidget);
    expect(deck.card('c-test')!.front, '另一设备修改的问题');
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    deck.saveCard(id: 'c-test', deckId: 'd-test', front: '什么是学习日换日规则？', back: '固定 UTC+8，每天上海时间 04:00 换日。');
    await tester.tap(find.text('开始今日复习'));
    await tester.pumpAndSettle();
    expect(find.text('什么是学习日换日规则？'), findsOneWidget);
    await tester.tap(find.text('翻转查看答案'));
    await tester.pumpAndSettle();
    expect(find.text('固定 UTC+8，每天上海时间 04:00 换日。'), findsOneWidget);
    final sessionId = container.read(reviewControllerProvider).sessionId!;
    await tester.tap(find.text('熟悉'));
    await tester.pumpAndSettle();
    expect(container.read(reviewRepositoryProvider).state('c-test')?.totalReviews, 1);

    // 桌面快捷键 Ctrl+3 切回知识库并打开文档
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit3);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(container.read(learningNavProvider).tab, LearningTab.knowledge);
    expect(learnDb.getRecord('review_session', sessionId)!['status'], 'completed');

    await tester.tap(find.text('Riverpod').last);
    for (var i = 0; i < 30 && container.read(navigationProvider).page == null; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pump(const Duration(milliseconds: 120));
    expect(container.read(navigationProvider).page?.lib.name, 'Riverpod');
    final nav = container.read(learningNavProvider.notifier);
    nav.selectTab(LearningTab.today);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(container.read(findProvider).open, isFalse);
    nav.openSettings();
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pumpAndSettle();
    expect(container.read(learningNavProvider).settingsOpen, isFalse);
    expect(container.read(learningNavProvider).tab, LearningTab.today);
    nav.openSettings();
    nav.selectTab(LearningTab.route);
    nav.openSettings();
    expect(container.read(learningNavProvider).settingsOpen, isTrue);
    nav.back();
    expect(container.read(learningNavProvider).tab, LearningTab.route);
    await container.read(navigationProvider.notifier).open(
        const DocLocation(libKey: 'missing', versionId: 'unknown', page: 'missing.md'));
    final missing = container.read(navigationProvider);
    expect(container.read(learningNavProvider).knowledgeVisible, isTrue);
    expect(missing.page, isNull);
    expect(missing.error, isNotNull);
    expect(missing.canBack, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史对话列表支持逐条删除，聊天面板顶部支持删除当前对话', (tester) async {
    final (container, tmp, docDb, learnDb, store, uiState) = makeWorkspaceEnv();
    addTearDown(() {
      tester.view.reset();
      container.dispose();
      store.dispose();
      uiState.dispose();
      docDb.close();
      learnDb.close();
      tmp.deleteSync(recursive: true);
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);

    final repo = container.read(chatHistoryRepoProvider);
    final s1 = ChatSessionModel(
      id: 'sess-keep',
      title: 'Java 并发锁',
      scope: const ChatScope(all: false),
      createdAt: 1700000000000,
      updatedAt: 1700000001000,
    );
    final s2 = ChatSessionModel(
      id: 'sess-del',
      title: '待删除的旧对话',
      scope: const ChatScope(all: true),
      createdAt: 1700000002000,
      updatedAt: 1700000003000,
    );
    repo.addCompletedTurn(
      s1,
      ChatMessageModel(sessionId: s1.id, role: 'user', content: 'Q1', createdAt: 1700000000500),
      ChatMessageModel(sessionId: s1.id, role: 'assistant', content: 'A1', createdAt: 1700000001000),
    );
    repo.addCompletedTurn(
      s2,
      ChatMessageModel(sessionId: s2.id, role: 'user', content: 'Q2', createdAt: 1700000002500),
      ChatMessageModel(sessionId: s2.id, role: 'assistant', content: 'A2', createdAt: 1700000003000),
    );

    container.read(aiControllerProvider.notifier).loadSession(s1);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const FlDocApp(platform: TargetPlatform.windows),
    ));
    await tester.pumpAndSettle();

    // 1. 打开历史对话列表，点击第二条记录右侧的删除按钮，不误打开该会话
    await tester.tap(find.byKey(const ValueKey('ai-history-chat-button')));
    await tester.pumpAndSettle();
    expect(find.text('待删除的旧对话'), findsOneWidget);
    expect(find.byKey(const ValueKey('chat-history-delete-sess-del')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('chat-history-delete-sess-del')));
    await tester.pumpAndSettle();
    expect(find.text('删除对话 >'), findsOneWidget);
    expect(find.textContaining('待删除的旧对话'), findsOneWidget);
    expect(container.read(aiControllerProvider).session?.id, 'sess-keep');

    // 确认删除后自动回到历史列表并实时刷新，剩余 s1
    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();
    expect(find.text('待删除的旧对话'), findsNothing);
    expect(find.text('历史对话 >'), findsOneWidget);
    expect(repo.listSessions().map((s) => s.id), ['sess-keep']);

    // 关闭历史对话浮层，并等待右上角提示条自动消失后再点击顶部删除按钮
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    // 2. 点击聊天面板顶部「删除当前对话」按钮并确认
    await tester.tap(find.byKey(const ValueKey('ai-delete-chat-button')));
    await tester.pumpAndSettle();
    expect(find.text('删除当前对话'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('ai-delete-chat-confirm')));
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    expect(container.read(aiControllerProvider).session, isNull);
    expect(container.read(aiControllerProvider).messages, isEmpty);
    expect(repo.listSessions(), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('设置常规中手动开启下一天：验收前禁用、验收后不自动开启、手动确认后解锁并重新禁用', (tester) async {
    // 2026-12-01 开始，今天 2026-12-18 为计划 Day 18；先只验收到 Day 17
    final (container, tmp, docDb, learnDb, store, uiState) = makeWorkspaceEnv(
      acceptedCount: 17,
      seedTodayBatchCompleted: true,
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
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);

    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const FlDocApp(platform: TargetPlatform.windows),
    ));
    await tester.pumpAndSettle();

    // 1. Day 18 尚未验收：打开「设置 → 常规」，按钮应禁用
    container.read(learningNavProvider.notifier).openSettings(section: 'general');
    await tester.pumpAndSettle();
    final disabledBtn = tester.widget<Button>(find.byKey(const ValueKey('settings-advance-next-day-btn')));
    expect(disabledBtn.onPressed, isNull);
    expect(find.textContaining('请先完成并验收当前任务（Day 18）'), findsOneWidget);

    // 2. 完整验收 Day 18 后，不会自动开启 Day 19
    final ctl = container.read(learningControllerProvider.notifier);
    final day18 = container.read(learningControllerProvider).currentDay!;
    for (final todo in day18.todos) {
      if (todo.category.name != 'flashcard') {
        ctl.toggleTodo(todo);
      }
    }
    expect(ctl.confirmAcceptance('Day 18 验收通过'), isTrue);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    var progress = container.read(learningControllerProvider).progress!;
    expect(progress.plannedDay, 18);
    expect(progress.todayDone, isTrue);
    expect(progress.actualDay, isNull);

    // 3. 设置常规中按钮自动启用，显示「开启 Day 19」
    final enabledBtn = tester.widget<FilledButton>(find.byKey(const ValueKey('settings-advance-next-day-btn')));
    expect(enabledBtn.onPressed, isNotNull);
    expect(find.text('开启 Day 19'), findsOneWidget);

    // 4. 点击开启并在确认弹窗点击确认
    await tester.tap(find.byKey(const ValueKey('settings-advance-next-day-btn')));
    await tester.pumpAndSettle();
    expect(find.text('手动开启 Day 19？'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('settings-advance-next-day-confirm-btn')));
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    progress = container.read(learningControllerProvider).progress!;
    expect(progress.plannedDay, 19);
    expect(progress.actualDay, 19);
    expect(progress.todayDone, isFalse);
    expect(progress.advanceDays, 1);

    // 5. 开启 Day 19 后按钮自动重新变为禁用
    final relockedBtn = tester.widget<Button>(find.byKey(const ValueKey('settings-advance-next-day-btn')));
    expect(relockedBtn.onPressed, isNull);
    expect(find.textContaining('请先完成并验收当前任务（Day 19）'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
