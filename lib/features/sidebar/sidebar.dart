import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/learning_navigation.dart';
import '../../app/providers.dart';
import '../library/library_controller.dart';
import '../library/models.dart';
import '../reader/navigation/navigation_controller.dart';
import '../settings/settings_controller.dart';
import '../sync/sync_controller.dart';

/// Fluent UI 统一主导航侧栏：一级包含「今日 / 闪卡 / 知识库 / 路线 / 成长」，
/// 切入「知识库」时自动展开子级文档库选择、资料库总览与章节目录树，切到其他一级模块时自动折叠。
class AppSidebar extends ConsumerStatefulWidget {
  const AppSidebar({super.key});

  @override
  ConsumerState<AppSidebar> createState() => _AppSidebarState();
}

class _AppSidebarState extends ConsumerState<AppSidebar> {
  final Set<String> _expanded = {};
  late double _width;
  String? _lastAutoExpandedPage;

  @override
  void initState() {
    super.initState();
    _width = ref.read(uiStateProvider).sidebarWidth.clamp(200.0, 460.0);
  }

  Library? _activeLibrary(List<Library> libs, NavState nav) {
    if (libs.isEmpty) return null;
    if (nav.location != null) {
      final hit = libs.where((l) => l.key == nav.location!.libKey).firstOrNull;
      if (hit != null) return hit;
    }
    final lastKey = ref.read(readingUiStateProvider).lastLibraryId;
    if (lastKey != null) {
      final hit = libs.where((l) => l.key == lastKey).firstOrNull;
      if (hit != null) return hit;
    }
    return libs.first;
  }

  void _autoExpandToPage(List<TocNode> toc, String page, String prefix) {
    bool walk(List<TocNode> nodes, String pfx) {
      for (var i = 0; i < nodes.length; i++) {
        final n = nodes[i];
        final key = '$pfx/$i:${n.title}';
        if (n.page == page) return true;
        if (n.children.isNotEmpty && walk(n.children, key)) {
          _expanded.add(key);
          return true;
        }
      }
      return false;
    }

    walk(toc, prefix);
  }

  void _selectTab(LearningTab tab, NavState nav) {
    ref.read(learningNavProvider.notifier).selectTab(tab);
    if (tab == LearningTab.knowledge && nav.view == AppView.settings) {
      ref.read(navigationProvider.notifier).goHome(push: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final libState = ref.watch(libraryProvider);
    final nav = ref.watch(navigationProvider);
    final lnav = ref.watch(learningNavProvider);
    final syncStatus = ref.watch(syncStatusProvider);
    final theme = FluentTheme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final borderColor = dark ? const Color(0x22FFFFFF) : const Color(0x18000000);
    final bgColor = dark ? const Color(0xFF1A1A1A) : const Color(0xFFF5F5F5);

    final inKnowledge = !lnav.settingsOpen && !lnav.reviewActive && lnav.tab == LearningTab.knowledge;

    if (!settings.sidebarVisible) {
      if (settings.sidebarCollapsedMode == 'iconBar') {
        return _buildIconRail(theme, borderColor, bgColor, nav, lnav);
      }
      return const SizedBox.shrink(key: ValueKey('desktop-nav-rail'));
    }

    final activeLib = _activeLibrary(libState.libraries, nav);
    final activeVer = activeLib == null
        ? null
        : (nav.location != null && nav.location!.libKey == activeLib.key
            ? (activeLib.version(nav.location!.versionId) ?? activeLib.defaultVersion)
            : activeLib.defaultVersion);

    final activePage = nav.view == AppView.reader ? nav.location?.page : null;
    if (activeLib != null && activeVer != null && activePage != null) {
      final expandKey = '${activeLib.key}|${activeVer.id}|$activePage';
      if (_lastAutoExpandedPage != expandKey) {
        _lastAutoExpandedPage = expandKey;
        _autoExpandToPage(activeVer.toc, activePage, '${activeLib.key}|${activeVer.id}');
      }
    }

    const upperTabs = [LearningTab.today, LearningTab.flashcards, LearningTab.knowledge];
    const lowerTabs = [LearningTab.route, LearningTab.growth];

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          key: const ValueKey('desktop-nav-rail'),
          width: _width,
          decoration: BoxDecoration(
            color: bgColor,
            border: Border(right: BorderSide(color: borderColor)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Top bar: hamburger + unified app label
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 10, 6),
                child: Row(
                  children: [
                    Tooltip(
                      message: '收起侧边栏 (Ctrl+B)',
                      child: IconButton(
                        icon: const Icon(FluentIcons.global_nav_button, size: 15),
                        onPressed: () => ref.read(settingsProvider.notifier).toggle('sidebar.visible'),
                      ),
                    ),
                    const SizedBox(width: 6),
                    const Expanded(
                      child: Text(
                        'Flstudy',
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),

              // Upper primary navigation items: 今日 / 闪卡 / 知识库（父级）
              for (final tab in upperTabs)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  child: _NavRow(
                    icon: tab.icon,
                    label: tab.label,
                    selected: !lnav.settingsOpen && lnav.tab == tab,
                    trailingIcon: tab == LearningTab.knowledge
                        ? (inKnowledge ? FluentIcons.chevron_down : FluentIcons.chevron_right)
                        : null,
                    onTap: () => _selectTab(tab, nav),
                  ),
                ),

              // Sub-tree under「知识库」: auto-expands only when Knowledge tab is active
              if (inKnowledge)
                Expanded(
                  child: Container(
                    margin: const EdgeInsets.fromLTRB(18, 4, 6, 4),
                    padding: const EdgeInsets.only(left: 8),
                    decoration: BoxDecoration(
                      border: Border(left: BorderSide(color: borderColor, width: 1.5)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Library + version selector (downshifted one level under 知识库)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(2, 2, 2, 4),
                          child: Row(
                            children: [
                              Expanded(
                                child: libState.libraries.isEmpty
                                    ? Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                        child: Text(
                                          '无文档库',
                                          style: TextStyle(fontSize: 12.5, color: theme.resources.textFillColorSecondary),
                                        ),
                                      )
                                    : ComboBox<String>(
                                        isExpanded: true,
                                        value: activeLib?.key,
                                        items: [
                                          for (final l in libState.libraries)
                                            ComboBoxItem<String>(
                                              value: l.key,
                                              child: Text(l.name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5)),
                                            ),
                                        ],
                                        onChanged: (key) {
                                          if (key == null) return;
                                          final lib = libState.byKey(key);
                                          if (lib != null) ref.read(navigationProvider.notifier).openLibrary(lib);
                                        },
                                      ),
                              ),
                              if (activeLib != null && activeLib.versions.length > 1 && activeVer != null) ...[
                                const SizedBox(width: 4),
                                SizedBox(
                                  width: 74,
                                  child: ComboBox<String>(
                                    isExpanded: true,
                                    value: activeVer.id,
                                    items: [
                                      for (final v in activeLib.versions)
                                        ComboBoxItem<String>(
                                          value: v.id,
                                          child: Text(v.label, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5)),
                                        ),
                                    ],
                                    onChanged: (vid) {
                                      if (vid == null) return;
                                      if (nav.location != null && nav.location!.libKey == activeLib.key) {
                                        ref.read(navigationProvider.notifier).switchVersion(vid);
                                      } else {
                                        ref.read(navigationProvider.notifier).openLibrary(activeLib, versionId: vid);
                                      }
                                    },
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                        _NavRow(
                          icon: FluentIcons.library,
                          label: '资料库总览',
                          compact: true,
                          selected: nav.view == AppView.home,
                          onTap: () => ref.read(navigationProvider.notifier).goHome(),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                          child: Container(height: 1, color: borderColor),
                        ),
                        Expanded(
                          child: activeLib == null || activeVer == null
                              ? Center(
                                  child: Text(
                                    '暂无目录',
                                    style: TextStyle(fontSize: 12, color: theme.resources.textFillColorSecondary),
                                  ),
                                )
                              : ListView(
                                  padding: const EdgeInsets.fromLTRB(0, 0, 2, 8),
                                  children: _buildTocNodes(
                                    activeVer.toc,
                                    activeLib,
                                    activeVer,
                                    activePage,
                                    '${activeLib.key}|${activeVer.id}',
                                    0,
                                  ),
                                ),
                        ),
                      ],
                    ),
                  ),
                ),

              // Lower primary navigation items: 路线 / 成长（与知识库同级）
              for (final tab in lowerTabs)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  child: _NavRow(
                    icon: tab.icon,
                    label: tab.label,
                    selected: !lnav.settingsOpen && lnav.tab == tab,
                    onTap: () => _selectTab(tab, nav),
                  ),
                ),

              if (!inKnowledge) const Spacer() else const SizedBox(height: 4),

              Container(height: 1, color: borderColor),

              if (syncStatus.isBound)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 6, 12, 0),
                  child: Row(
                    children: [
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: switch (syncStatus.connection) {
                            SyncConnectionState.connected => const Color(0xFF16A34A),
                            SyncConnectionState.syncing || SyncConnectionState.connecting => const Color(0xFF2563EB),
                            SyncConnectionState.revoked || SyncConnectionState.error => const Color(0xFFDC2626),
                            _ => const Color(0xFF9CA3AF),
                          },
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          syncStatus.conflictCount > 0
                              ? '冲突 ${syncStatus.conflictCount}'
                              : (syncStatus.accountName ?? syncStatus.connection.label),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.5, color: theme.resources.textFillColorSecondary),
                        ),
                      ),
                    ],
                  ),
                ),

              // Fixed bottom Settings item (single unified entry)
              Padding(
                padding: const EdgeInsets.all(6),
                child: _NavRow(
                  key: const ValueKey('desktop-rail-settings-btn'),
                  icon: FluentIcons.settings,
                  label: '设置',
                  selected: lnav.settingsOpen,
                  onTap: () => ref.read(learningNavProvider.notifier).openSettings(),
                ),
              ),
            ],
          ),
        ),
        // Draggable splitter (FR-SB-07)
        MouseRegion(
          cursor: SystemMouseCursors.resizeColumn,
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onHorizontalDragUpdate: (d) {
              setState(() => _width = (_width + d.delta.dx).clamp(200.0, 460.0));
            },
            onHorizontalDragEnd: (_) => ref.read(uiStateProvider).sidebarWidth = _width,
            child: const SizedBox(width: 4),
          ),
        ),
      ],
    );
  }

  Widget _buildIconRail(
    FluentThemeData theme,
    Color borderColor,
    Color bgColor,
    NavState nav,
    LearningNavState lnav,
  ) {
    return Container(
      key: const ValueKey('desktop-nav-rail'),
      width: 48,
      decoration: BoxDecoration(
        color: bgColor,
        border: Border(right: BorderSide(color: borderColor)),
      ),
      child: Column(
        children: [
          const SizedBox(height: 8),
          Tooltip(
            message: '展开侧边栏 (Ctrl+B)',
            child: IconButton(
              icon: const Icon(FluentIcons.global_nav_button, size: 16),
              onPressed: () => ref.read(settingsProvider.notifier).set('sidebar.visible', true),
            ),
          ),
          const SizedBox(height: 6),
          for (final tab in LearningTab.values)
            _RailIcon(
              icon: tab.icon,
              tooltip: tab.label,
              selected: !lnav.settingsOpen && lnav.tab == tab,
              onTap: () {
                if (tab == LearningTab.knowledge && !lnav.settingsOpen && lnav.tab == LearningTab.knowledge) {
                  ref.read(settingsProvider.notifier).set('sidebar.visible', true);
                } else {
                  _selectTab(tab, nav);
                }
              },
            ),
          const Spacer(),
          _RailIcon(
            key: const ValueKey('desktop-rail-settings-btn'),
            icon: FluentIcons.settings,
            tooltip: '设置',
            selected: lnav.settingsOpen,
            onTap: () => ref.read(learningNavProvider.notifier).openSettings(),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  List<Widget> _buildTocNodes(
    List<TocNode> nodes,
    Library lib,
    LibraryVersion ver,
    String? activePage,
    String prefix,
    int depth,
  ) {
    final out = <Widget>[];
    for (var i = 0; i < nodes.length; i++) {
      final n = nodes[i];
      final key = '$prefix/$i:${n.title}';
      final hasKids = n.children.isNotEmpty;
      final isExpanded = _expanded.contains(key);
      final isSelected = n.page != null && n.page == activePage;

      out.add(_TocRow(
        title: n.title,
        depth: depth,
        hasChildren: hasKids,
        expanded: isExpanded,
        selected: isSelected,
        onToggle: hasKids
            ? () => setState(() {
                  if (!_expanded.remove(key)) _expanded.add(key);
                })
            : null,
        onTap: () {
          if (n.page != null) {
            ref.read(navigationProvider.notifier).open(
                  DocLocation(libKey: lib.key, versionId: ver.id, page: n.page!),
                );
            if (hasKids && !isExpanded) {
              setState(() => _expanded.add(key));
            }
          } else if (hasKids) {
            setState(() {
              if (!_expanded.remove(key)) _expanded.add(key);
            });
          }
        },
      ));
      if (hasKids && isExpanded) {
        out.addAll(_buildTocNodes(n.children, lib, ver, activePage, key, depth + 1));
      }
    }
    return out;
  }
}

class _NavRow extends StatefulWidget {
  const _NavRow({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.trailingIcon,
    this.compact = false,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final IconData? trailingIcon;
  final bool compact;

  @override
  State<_NavRow> createState() => _NavRowState();
}

class _NavRowState extends State<_NavRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final hoverBg = theme.brightness == Brightness.dark ? const Color(0x14FFFFFF) : const Color(0x0D000000);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          height: widget.compact ? 30 : 34,
          padding: EdgeInsets.symmetric(horizontal: widget.compact ? 8 : 10),
          decoration: BoxDecoration(
            color: widget.selected || _hovered ? hoverBg : Colors.transparent,
            borderRadius: BorderRadius.circular(5),
          ),
          child: Row(
            children: [
              Container(
                width: 3,
                height: widget.compact ? 14 : 16,
                decoration: BoxDecoration(
                  color: widget.selected ? accent : Colors.transparent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 8),
              Icon(widget.icon, size: widget.compact ? 14 : 15, color: widget.selected ? accent : null),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: widget.compact ? 12.5 : 13.5,
                    fontWeight: widget.selected ? FontWeight.w600 : FontWeight.normal,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (widget.trailingIcon != null) ...[
                const SizedBox(width: 4),
                Icon(widget.trailingIcon, size: 10, color: theme.resources.textFillColorSecondary),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _TocRow extends StatefulWidget {
  const _TocRow({
    required this.title,
    required this.depth,
    required this.hasChildren,
    required this.expanded,
    required this.selected,
    this.onToggle,
    required this.onTap,
  });

  final String title;
  final int depth;
  final bool hasChildren;
  final bool expanded;
  final bool selected;
  final VoidCallback? onToggle;
  final VoidCallback onTap;

  @override
  State<_TocRow> createState() => _TocRowState();
}

class _TocRowState extends State<_TocRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    final hoverBg = theme.brightness == Brightness.dark ? const Color(0x14FFFFFF) : const Color(0x0D000000);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Container(
          height: 32,
          margin: const EdgeInsets.symmetric(vertical: 1),
          padding: EdgeInsets.only(left: 6.0 + widget.depth * 14.0, right: 8),
          decoration: BoxDecoration(
            color: widget.selected || _hovered ? hoverBg : Colors.transparent,
            borderRadius: BorderRadius.circular(5),
          ),
          child: Row(
            children: [
              Container(
                width: 3,
                height: 14,
                decoration: BoxDecoration(
                  color: widget.selected ? accent : Colors.transparent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(width: 4),
              if (widget.hasChildren)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onToggle,
                  child: Padding(
                    padding: const EdgeInsets.all(4),
                    child: Icon(
                      widget.expanded ? FluentIcons.chevron_down : FluentIcons.chevron_right,
                      size: 10,
                      color: theme.resources.textFillColorSecondary,
                    ),
                  ),
                )
              else
                const SizedBox(width: 18),
              const SizedBox(width: 2),
              Expanded(
                child: Text(
                  widget.title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: widget.selected
                        ? FontWeight.w600
                        : (widget.hasChildren && widget.depth == 0 ? FontWeight.w600 : FontWeight.normal),
                    color: widget.selected ? accent : null,
                  ),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RailIcon extends StatelessWidget {
  const _RailIcon({super.key, required this.icon, required this.tooltip, required this.selected, required this.onTap});

  final IconData icon;
  final String tooltip;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = FluentTheme.of(context);
    final accent = theme.accentColor.defaultBrushFor(theme.brightness);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Tooltip(
        message: tooltip,
        child: IconButton(
          icon: Icon(icon, size: 17, color: selected ? accent : null),
          onPressed: onTap,
        ),
      ),
    );
  }
}
