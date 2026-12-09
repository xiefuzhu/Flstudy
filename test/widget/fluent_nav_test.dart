import 'dart:io';

import 'package:flstudy/app/app.dart';
import 'package:flstudy/app/fluent_nav_indicator.dart';
import 'package:flstudy/app/platform_text_menu.dart';
import 'package:flstudy/app/providers.dart';
import 'package:flstudy/core/database.dart';
import 'package:flstudy/core/paths.dart';
import 'package:flstudy/features/library/library_controller.dart';
import 'package:flstudy/features/settings/credential_store.dart';
import 'package:flstudy/features/settings/settings_controller.dart';
import 'package:flstudy/features/settings/settings_model.dart';
import 'package:flstudy/features/settings/settings_store.dart';
import 'package:flstudy/features/window/ui_state.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart' as m;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  testWidgets('FluentNavTrack 在快速连续切换时平滑过渡且不抛异常', (tester) async {
    String selected = 'a';
    late StateSetter rebuild;

    await tester.pumpWidget(
      FluentApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuild = setState;
            return Center(
              child: FluentNavTrack<String>(
                selectedKey: selected,
                axis: Axis.horizontal,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final id in const ['a', 'b', 'c', 'd'])
                      FluentNavItemSurface<String>(
                        navKey: id,
                        selected: selected == id,
                        showSelectedBackground: false,
                        onTap: () => setState(() => selected = id),
                        builder: (_, _, _) => Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          child: Text('Tab-$id'),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 连续在中途切换目标，验证可从当前位置无缝转向
    rebuild(() => selected = 'd');
    await tester.pump(const Duration(milliseconds: 80));
    rebuild(() => selected = 'b');
    await tester.pump(const Duration(milliseconds: 60));
    rebuild(() => selected = 'c');
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows 侧栏知识库目录可真正收起且不遮挡路线/成长，设置页顶部选项卡切换正常', (tester) async {
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final fixturesRoot = p.normalize(p.join(Directory.current.path, 'test', 'fixtures', 'libraries'));
    final tmp = Directory.systemTemp.createTempSync('flstudy_nav_');
    AppPaths.setForTest(tmp.path);
    final db = AppDatabase.inMemory();
    final ui = UiState({});
    final store = SettingsStore(p.join(tmp.path, 'settings.json'));
    store.save(
      AppSettings.defaultSettings()
          .copyWith('oobeCompleted', true)
          .copyWith('libraryRoots', [fixturesRoot.replaceAll('\\', '/')]),
    );
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        uiStateProvider.overrideWithValue(ui),
        windowServiceProvider.overrideWithValue(null),
        settingsStoreProvider.overrideWithValue(store),
        credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
      ],
    );
    addTearDown(() {
      container.dispose();
      store.dispose();
      ui.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const FlDocApp(platform: TargetPlatform.windows),
      ),
    );
    for (var i = 0; i < 40; i++) {
      if (container.read(libraryProvider).loadedOnce) break;
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pumpAndSettle();

    final rail = find.byKey(const ValueKey('desktop-nav-rail'));
    final routeNav = find.descendant(of: rail, matching: find.text('路线'));
    final growthNav = find.descendant(of: rail, matching: find.text('成长'));
    final routeYBefore = tester.getTopLeft(routeNav).dy;
    final growthYBefore = tester.getTopLeft(growthNav).dy;

    // 切入知识库：下方自动展开目录区，但「路线」「成长」位置完全不变且位于目录区上方
    await tester.tap(find.descendant(of: rail, matching: find.text('知识库')));
    await tester.pumpAndSettle();

    final overviewRow = find.descendant(of: rail, matching: find.text('资料库总览'));
    expect(overviewRow, findsOneWidget);
    expect(tester.getTopLeft(routeNav).dy, closeTo(routeYBefore, 0.5));
    expect(tester.getTopLeft(growthNav).dy, closeTo(growthYBefore, 0.5));
    expect(tester.getBottomLeft(growthNav).dy, lessThan(tester.getTopLeft(overviewRow).dy));

    // 点击收起按钮：目录区真正收起
    await tester.tap(find.byTooltip('收起文档目录'));
    await tester.pumpAndSettle();
    expect(overviewRow, findsNothing);

    // 再次点击展开按钮：目录区重新展开
    await tester.tap(find.byTooltip('展开文档目录'));
    await tester.pumpAndSettle();
    expect(overviewRow, findsOneWidget);

    // 打开设置页并在顶部选项卡间快速切换
    await tester.tap(find.byKey(const ValueKey('desktop-rail-settings-btn')));
    await tester.pumpAndSettle();
    expect(find.text('外观与阅读'), findsOneWidget);
    await tester.tap(find.text('外观与阅读'));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(find.text('常规与窗口'));
    await tester.pumpAndSettle();
    expect(find.text('侧边栏收起形态'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 手机端默认无底栏遮挡，支持右滑唤出、左滑关闭与侧边把手唤出抽屉', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    tester.view.padding = const FakeViewPadding(top: 44, bottom: 28);
    tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 28);
    addTearDown(tester.view.reset);

    final fixturesRoot = p.normalize(p.join(Directory.current.path, 'test', 'fixtures', 'libraries'));
    final tmp = Directory.systemTemp.createTempSync('flstudy_android_drawer_');
    AppPaths.setForTest(tmp.path);
    final db = AppDatabase.inMemory();
    final ui = UiState({});
    final store = SettingsStore(p.join(tmp.path, 'settings.json'));
    store.save(
      AppSettings.defaultSettings()
          .copyWith('oobeCompleted', true)
          .copyWith('libraryRoots', [fixturesRoot.replaceAll('\\', '/')]),
    );
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        uiStateProvider.overrideWithValue(ui),
        windowServiceProvider.overrideWithValue(null),
        settingsStoreProvider.overrideWithValue(store),
        credentialStoreProvider.overrideWithValue(MemoryCredentialStore()),
      ],
    );
    addTearDown(() {
      container.dispose();
      store.dispose();
      ui.dispose();
      db.close();
      tmp.deleteSync(recursive: true);
    });

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const FlDocApp(platform: TargetPlatform.android),
      ),
    );
    for (var i = 0; i < 40; i++) {
      if (container.read(libraryProvider).loadedOnce) break;
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await tester.pumpAndSettle();

    // 默认无底栏方块，抽屉处于隐藏状态
    expect(find.byKey(const ValueKey('android-bottom-nav')), findsNothing);
    final drawer = find.byKey(const ValueKey('android-nav-drawer'));
    expect(drawer, findsNothing);

    // 1. 屏幕右滑跟手唤出抽屉，且抽屉与遮罩沉浸式拉满至状态栏最顶与底部最底
    await tester.flingFrom(const Offset(36, 320), const Offset(220, 0), 900);
    await tester.pumpAndSettle();
    expect(drawer, findsOneWidget);
    final drawerRect = tester.getRect(drawer);
    expect(drawerRect.top, closeTo(0, 0.5));
    expect(drawerRect.bottom, closeTo(844, 0.5));

    // 2. 向左滑动关闭抽屉
    await tester.flingFrom(const Offset(220, 320), const Offset(-200, 0), 900);
    await tester.pumpAndSettle();
    expect(drawer, findsNothing);

    // 3. 轻点左侧边缘细把手唤出抽屉并点击「知识库」自动收起抽屉
    await tester.tap(find.byKey(const ValueKey('android-drawer-edge-handle')));
    await tester.pumpAndSettle();
    expect(drawer, findsOneWidget);
    await tester.tap(find.descendant(of: drawer, matching: find.text('知识库')));
    await tester.pumpAndSettle();
    expect(drawer, findsNothing);
    expect(find.text('导入资料包'), findsOneWidget);

    // 4. 在知识库页点顶栏汉堡按钮唤出抽屉并点击底部「设置」进入设置页
    await tester.tap(find.byTooltip('打开导航菜单'));
    await tester.pumpAndSettle();
    expect(drawer, findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('android-drawer-settings-btn')));
    await tester.pumpAndSettle();
    expect(drawer, findsNothing);
    expect(find.text('学习同步'), findsOneWidget);
    expect(find.text('外观与阅读'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Android 长按 TextBox 弹出原生横向工具条而非桌面右键菜单，且大量扩展项不溢出', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    final ctrl = TextEditingController(text: 'http://192.168.1.100:8080/v1');
    addTearDown(ctrl.dispose);

    await tester.pumpWidget(
      FluentApp(
        home: Center(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: TextBox(
              controller: ctrl,
              contextMenuBuilder: platformTextContextMenuBuilder,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 长按输入框触发上下文菜单
    await tester.longPress(find.byType(TextBox));
    await tester.pumpAndSettle();

    // 应使用 Android 原生 AdaptiveTextSelectionToolbar，而非带 Ctrl+C 的 WindowsTextSelectionToolbar
    expect(find.byType(m.AdaptiveTextSelectionToolbar), findsOneWidget);
    expect(find.byType(WindowsTextSelectionToolbar), findsNothing);
    expect(find.textContaining('Ctrl+'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
