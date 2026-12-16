import 'dart:io';

import 'package:flstudy/app/app.dart';
import 'package:flstudy/app/providers.dart';
import 'package:flstudy/app/theme.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/learning_database.dart';
import 'package:flstudy/core/paths.dart';
import 'package:flstudy/features/learning/learning_repository.dart';
import 'package:flstudy/features/reader/markdown/md_parser.dart';
import 'package:flstudy/features/reader/render/block_renderer.dart';
import 'package:flstudy/features/search/rg/rg_service.dart';
import 'package:flstudy/features/search/symbols/symbol_index.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:flstudy/features/settings/settings_model.dart';
import 'package:flstudy/features/settings/settings_store.dart';
import 'package:flstudy/features/window/ui_state.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  testWidgets('桌面端三处列分隔条全高可拖拽调整宽度并持久化到 UiState', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('flstudy_layout_drag_');
    AppPaths.setForTest(tmp.path);
    final docDb = AppDatabase.inMemory();
    final learnDb = LearningDatabase.inMemory();
    final uiState = UiState({
      'sidebarWidth': 240.0,
      'todayMainRatio': 0.60,
      'aiPanelWidth': 340.0,
      'aiPanelVisible': true,
    });
    final store = SettingsStore(p.join(tmp.path, 'settings.json'));
    store.save(
      AppSettings.defaultSettings()
          .copyWith('oobeCompleted', true)
          .copyWith('libraryRoots', const <String>[]),
    );
    final samplePlanMd = File(p.join(Directory.current.path, 'test', 'fixtures', 'sample_plan.md')).readAsStringSync();
    final fixedNow = DateTime.utc(2026, 12, 18, 1, 0);
    final learningRepo = LearningRepository(learnDb, now: () => fixedNow);
    final plan = learningRepo.importPlan(samplePlanMd);
    learningRepo.selectPlan(plan.id, 20261201);

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(docDb),
        learningDatabaseProvider.overrideWithValue(learnDb),
        learningClockProvider.overrideWithValue(() => fixedNow),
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
    tester.view.physicalSize = const Size(1520, 900);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const FlDocApp(platform: TargetPlatform.windows),
      ),
    );
    await tester.pumpAndSettle();

    // 电脑端标题栏包含全屏按钮与最大化按钮
    expect(find.byKey(const ValueKey('window-fullscreen-btn')), findsOneWidget);
    expect(find.byKey(const ValueKey('window-maximize-btn')), findsOneWidget);

    final sidebarDivider = find.byKey(const ValueKey('sidebar-resize-divider'));
    final todayDivider = find.byKey(const ValueKey('today-pane-resize-divider'));
    final aiDivider = find.byKey(const ValueKey('ai-panel-resize-divider'));
    expect(sidebarDivider, findsOneWidget);
    expect(todayDivider, findsOneWidget);
    expect(aiDivider, findsOneWidget);

    // 三条分隔条都必须全高渲染（而非 0px 高度导致点不到）
    expect(tester.getSize(sidebarDivider).height, greaterThan(500));
    expect(tester.getSize(todayDivider).height, greaterThan(500));
    expect(tester.getSize(aiDivider).height, greaterThan(500));

    // 1. 拖动左侧导航栏分隔条向右 +60px（扣除测试拖拽启动阈值后宽度明显增加）
    final sidebarBefore = tester.getSize(find.byKey(const ValueKey('desktop-nav-rail'))).width;
    await tester.drag(sidebarDivider, const Offset(60, 0));
    await tester.pumpAndSettle();
    final sidebarAfter = tester.getSize(find.byKey(const ValueKey('desktop-nav-rail'))).width;
    expect(sidebarAfter, greaterThan(sidebarBefore + 25));
    expect(uiState.sidebarWidth, closeTo(sidebarAfter, 1.0));

    // 2. 拖动今日学习中间两列分隔条向右 +80px
    final todayLeftBefore = tester.getSize(find.byKey(const ValueKey('today-main-pane'))).width;
    await tester.drag(todayDivider, const Offset(80, 0));
    await tester.pumpAndSettle();
    final todayLeftAfter = tester.getSize(find.byKey(const ValueKey('today-main-pane'))).width;
    expect(todayLeftAfter, greaterThan(todayLeftBefore + 40));
    expect(uiState.todayMainRatio, greaterThan(0.60));

    // 3. 拖动右侧 AI 聊天分隔条向左 -90px（拉宽聊天栏，且连续多步细粒度拖动绝不断触/丢位移）
    final aiBefore = tester.getSize(find.byKey(const ValueKey('ai-panel-body'))).width;
    final gesture = await tester.startGesture(tester.getCenter(aiDivider));
    await tester.pump();
    // 连续发送 9 次 -10px（含同帧多次移动），验证 1:1 精准累积不丢位移
    for (var i = 0; i < 9; i++) {
      await gesture.moveBy(const Offset(-10, 0));
      if (i.isOdd) await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();
    final aiAfter = tester.getSize(find.byKey(const ValueKey('ai-panel-body'))).width;
    expect(aiAfter, closeTo(aiBefore + 90, 1.0));
    expect(uiState.aiPanelWidth, closeTo(aiAfter, 1.0));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Markdown 表格：短表静止不滚动，超宽表仅表格内部独立横向滚动且正文保持静止', (tester) async {
    const md = '''
顶部说明段落：无论下方表格怎么滚动，这段文字都必须保持静止。

| 项 | 值 |
| --- | --- |
| 模式 | FSRS |
| 留存 | 90% |

| 阶段 | 核心模块 | 关键类名称 | 线程模型 | 内存策略 | 面试追问重点 |
| --- | --- | --- | --- | --- | --- |
| 第一周 | FrameStore | CameraFrameProcessorChain | FixedThreadPool | 帧对象复用 | HashMap 与 equals/hashCode 一致性 |
| 第二周 | LatestSlot | CoroutineFrameDispatcher | Dispatchers.Default | 丢弃旧帧只留最新 | 为什么 wait 必须在 while 循环里 |

底部结论段落：这里也必须保持静止，不跟随表格横向偏移。
''';
    final doc = MdParser.parse(md);

    await tester.pumpWidget(
      FluentApp(
        home: Center(
          child: SizedBox(
            width: 320,
            child: Builder(
              builder: (context) {
                final style = ReaderStyle(
                  theme: FluentTheme.of(context),
                  fontSize: 13.5,
                  bodyFont: 'Microsoft YaHei UI',
                  codeFont: 'Cascadia Code',
                  maxWidth: null,
                );
                final ctx = RenderContext(
                  style: style,
                  onLink: (_) {},
                  onHover: (_) {},
                  pageFile: '',
                  libDir: '',
                );
                return SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final b in doc.blocks) BlockView(block: b, ctx: ctx),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 短表走静止模式，不套横向滚动；超宽表走独立横向滚动模式
    expect(find.byKey(const ValueKey('md-table-static')), findsOneWidget);
    expect(find.byKey(const ValueKey('md-table-scrollable')), findsOneWidget);
    expect(find.byKey(const ValueKey('md-table-scroll-view')), findsOneWidget);

    final topTextFinder = find.textContaining('顶部说明段落');
    final bottomTextFinder = find.textContaining('底部结论段落');
    final topBefore = tester.getTopLeft(topTextFinder);
    final bottomBefore = tester.getTopLeft(bottomTextFinder);

    final scrollView = tester.widget<SingleChildScrollView>(find.byKey(const ValueKey('md-table-scroll-view')));
    final ctrl = scrollView.controller!;
    expect(ctrl.position.maxScrollExtent, greaterThan(100));
    expect(ctrl.offset, 0);

    // 仅横向拖动超宽表格
    await tester.drag(find.byKey(const ValueKey('md-table-scroll-view')), const Offset(-140, 0));
    await tester.pumpAndSettle();

    expect(ctrl.offset, greaterThan(80));
    // 上下普通段落位置纹丝不动
    expect(tester.getTopLeft(topTextFinder), topBefore);
    expect(tester.getTopLeft(bottomTextFinder), bottomBefore);
    expect(tester.takeException(), isNull);
  });

  testWidgets('无极滑动条无 divisions 卡顿，拖动基础字号与缩放实时修改全局文字尺寸', (tester) async {
    final tmp = Directory.systemTemp.createTempSync('flstudy_font_scale_');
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

    // 打开设置 -> 外观与阅读
    await tester.tap(find.byKey(const ValueKey('desktop-rail-settings-btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('外观与阅读'));
    await tester.pumpAndSettle();

    final fontSliderFinder = find.descendant(
      of: find.byKey(const ValueKey('settings-font-size-slider')),
      matching: find.byType(Slider),
    );
    await tester.ensureVisible(fontSliderFinder);
    await tester.pumpAndSettle();
    expect(fontSliderFinder, findsOneWidget);
    // 确认是无极滑块（divisions == null）
    expect(tester.widget<Slider>(fontSliderFinder).divisions, isNull);

    double currentTextScale() =>
        MediaQuery.textScalerOf(tester.element(find.byKey(const ValueKey('desktop-nav-rail')))).scale(1.0);

    final scaleBefore = currentTextScale();
    final topBarHeightBefore = tester.getSize(find.byKey(const ValueKey('settings-top-bar'))).height;
    expect(scaleBefore, closeTo(1.0, 0.01));

    // 向右拖动基础字号滑块：字号增大且全局 textScaler 与设置顶栏高度同步放大（不被截断）
    await tester.drag(fontSliderFinder, const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).fontSize, greaterThan(15));
    final scaleAfterFontSize = currentTextScale();
    expect(scaleAfterFontSize, greaterThan(scaleBefore));
    expect(tester.getSize(find.byKey(const ValueKey('settings-top-bar'))).height, greaterThan(topBarHeightBefore));

    // 同页滚动到「字号缩放」拖动无极缩放滑块：再次叠加生效，点击重置还原
    final zoomSliderFinder = find.descendant(
      of: find.byKey(const ValueKey('settings-font-scale-slider')),
      matching: find.byType(Slider),
    );
    await tester.ensureVisible(zoomSliderFinder);
    await tester.pumpAndSettle();
    expect(tester.widget<Slider>(zoomSliderFinder).divisions, isNull);
    await tester.drag(zoomSliderFinder, const Offset(60, 0));
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).fontScale, greaterThan(1.0));
    expect(currentTextScale(), greaterThan(scaleAfterFontSize));

    await tester.ensureVisible(find.text('重置'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('重置'));
    await tester.pumpAndSettle();
    expect(container.read(settingsProvider).fontScale, 1.0);
    expect(tester.takeException(), isNull);
  });
}
