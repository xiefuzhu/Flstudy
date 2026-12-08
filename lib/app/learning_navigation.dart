import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/library/library_controller.dart';
import '../features/library/models.dart';
import '../features/reader/navigation/navigation_controller.dart';
import 'providers.dart';

/// 学习工作台五栏一级导航。
enum LearningTab {
  today('今日', FluentIcons.home),
  flashcards('闪卡', FluentIcons.stacked_line_chart),
  knowledge('知识库', FluentIcons.reading_mode),
  route('路线', FluentIcons.timeline_progress),
  growth('成长', FluentIcons.bar_chart_vertical);

  const LearningTab(this.label, this.icon);
  final String label;
  final IconData icon;
}

class LearningNavState {
  const LearningNavState({
    this.tab = LearningTab.today,
    this.settingsOpen = false,
    this.reviewActive = false,
    this.reviewDeckId,
    this.reviewIncludeDeckNew = false,
  });

  final LearningTab tab;

  /// 是否正在查看工作台级设置页。
  final bool settingsOpen;

  /// 是否处于闪卡全屏复习页。
  final bool reviewActive;
  final String? reviewDeckId;
  final bool reviewIncludeDeckNew;

  LearningNavState copyWith({
    LearningTab? tab,
    bool? settingsOpen,
    bool? reviewActive,
    String? reviewDeckId,
    bool clearReviewDeckId = false,
    bool? reviewIncludeDeckNew,
  }) =>
      LearningNavState(
        tab: tab ?? this.tab,
        settingsOpen: settingsOpen ?? this.settingsOpen,
        reviewActive: reviewActive ?? this.reviewActive,
        reviewDeckId: clearReviewDeckId ? null : (reviewDeckId ?? this.reviewDeckId),
        reviewIncludeDeckNew: reviewIncludeDeckNew ?? this.reviewIncludeDeckNew,
      );
}

final learningNavProvider = NotifierProvider<LearningNavNotifier, LearningNavState>(LearningNavNotifier.new);

class LearningNavNotifier extends Notifier<LearningNavState> {
  @override
  LearningNavState build() => const LearningNavState();

  void selectTab(LearningTab tab) {
    state = state.copyWith(tab: tab, settingsOpen: false, reviewActive: false);
  }

  void openSettings({String? section}) {
    ref.read(navigationProvider.notifier).openSettings(section: section);
    state = state.copyWith(settingsOpen: true, reviewActive: false);
  }

  void closeSettings() {
    if (!state.settingsOpen) return;
    final nav = ref.read(navigationProvider);
    if (nav.view == AppView.settings) {
      if (nav.canBack) {
        ref.read(navigationProvider.notifier).back();
      } else {
        ref.read(navigationProvider.notifier).goHome(push: false);
      }
    }
    state = state.copyWith(settingsOpen: false);
  }

  /// 进入闪卡复习页。
  void openReview({String? deckId, bool includeDeckNew = false}) {
    state = state.copyWith(
      tab: LearningTab.flashcards,
      settingsOpen: false,
      reviewActive: true,
      reviewDeckId: deckId,
      clearReviewDeckId: deckId == null,
      reviewIncludeDeckNew: includeDeckNew,
    );
  }

  void closeReview() {
    if (!state.reviewActive) return;
    state = state.copyWith(reviewActive: false, clearReviewDeckId: true);
  }
}

/// 跳转到今日任务关联的知识库文档（格式：`库/版本/页面#章节` 或 `库/页面`）。
/// 若本地缺少对应文档库或页面，切回知识库页并提示导入资料包。
Future<void> openLearningReference(WidgetRef ref, String reference) async {
  final raw = reference.trim();
  if (raw.isEmpty) {
    ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
    return;
  }

  String pathPart = raw;
  String? anchor;
  final hashIdx = raw.indexOf('#');
  if (hashIdx >= 0) {
    pathPart = raw.substring(0, hashIdx);
    anchor = raw.substring(hashIdx + 1).trim();
    if (anchor.isEmpty) anchor = null;
  }
  final segments = pathPart.split('/').where((s) => s.isNotEmpty).toList();
  final libs = ref.read(libraryProvider);

  ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
  if (segments.isEmpty) return;

  final libKey = segments.first;
  final lib = libs.byKey(libKey) ??
      libs.libraries.where((l) => l.name.toLowerCase() == libKey.toLowerCase()).firstOrNull;
  if (lib == null) {
    ref.read(navigationProvider.notifier).goHome();
    ref.read(noticeProvider.notifier).show(
          '本机尚未导入文档库「$libKey」，可在知识库导入 .fldoc.zip 资料包',
          title: '缺少关联资料',
        );
    return;
  }

  LibraryVersion? ver;
  String? page;
  if (segments.length >= 3) {
    ver = lib.version(segments[1]);
    if (ver != null) {
      page = segments.sublist(2).join('/');
    }
  }
  ver ??= lib.defaultVersion;
  page ??= segments.length >= 2 ? segments.sublist(1).join('/') : null;

  if (page == null || page.isEmpty) {
    await ref.read(navigationProvider.notifier).openLibrary(lib);
    return;
  }

  await ref.read(navigationProvider.notifier).open(
        DocLocation(libKey: lib.key, versionId: ver.id, page: page, anchor: anchor),
      );
}
