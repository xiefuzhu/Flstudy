import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/database.dart';
import '../core/learning_database.dart';
import '../features/flashcards/deck_repository.dart';
import '../features/flashcards/review_repository.dart';
import '../features/learning/learning_ai_client.dart';
import '../features/learning/learning_repository.dart';
import '../features/library/library_cloud.dart';
import '../features/settings/settings_controller.dart';
import '../features/sync/sync_client.dart';
import '../features/sync/sync_controller.dart';
import '../features/window/ui_state.dart';
import '../features/window/window_service.dart';

/// Overridden in main() / tests.
final databaseProvider = Provider<AppDatabase>((ref) => throw UnimplementedError('databaseProvider'));
final uiStateProvider = Provider<UiState>((ref) => throw UnimplementedError('uiStateProvider'));
final windowServiceProvider = Provider<WindowService?>((ref) => null);

final readingUiStateProvider = Provider<UiState>((ref) => ref.watch(uiStateProvider));

/// 独立本地学习数据库；`main()` 覆盖为持久文件，未覆盖的测试默认使用内存库。
final learningDatabaseProvider = Provider<LearningDatabase>((ref) {
  final db = LearningDatabase.inMemory();
  ref.onDispose(db.close);
  return db;
});

/// 统一时钟，供学习日与排程计算使用，测试可覆盖注入固定时刻。
final learningClockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

final learningRepositoryProvider = Provider<LearningRepository>((ref) {
  return LearningRepository(
    ref.watch(learningDatabaseProvider),
    now: ref.watch(learningClockProvider),
  );
});

final deckRepositoryProvider = Provider<DeckRepository>((ref) {
  return DeckRepository(
    ref.watch(learningDatabaseProvider),
    now: ref.watch(learningClockProvider),
  );
});

final reviewRepositoryProvider = Provider<ReviewRepository>((ref) {
  return ReviewRepository(
    ref.watch(learningDatabaseProvider),
    now: ref.watch(learningClockProvider),
  );
});

final syncClientProvider = Provider<SyncClient>((ref) {
  final client = SyncClient();
  ref.onDispose(client.close);
  return client;
});

final learningAiClientProvider = Provider<LearningAiClient>((ref) {
  return LearningAiClient(ref.watch(syncClientProvider));
});

final syncControllerProvider = Provider<SyncController>((ref) {
  final ctl = SyncController(
    db: ref.watch(learningDatabaseProvider),
    credentials: ref.watch(credentialStoreProvider),
    client: ref.watch(syncClientProvider),
    aiClient: ref.watch(learningAiClientProvider),
    now: ref.watch(learningClockProvider),
    syncLibraryChanges: ref.read(libraryCloudProvider.notifier).request,
  );
  ref.onDispose(ctl.dispose);
  return ctl;
});

/// 供界面订阅的响应式同步状态。
final syncStatusProvider = NotifierProvider<SyncStatusNotifier, SyncStatus>(SyncStatusNotifier.new);

class SyncStatusNotifier extends Notifier<SyncStatus> {
  @override
  SyncStatus build() {
    final ctl = ref.watch(syncControllerProvider);
    void listener() => state = ctl.status;
    ctl.addListener(listener);
    ref.onDispose(() => ctl.removeListener(listener));
    return ctl.status;
  }
}

/// Transient status text (link hover target etc.).
final statusTextProvider = NotifierProvider<StatusTextNotifier, String?>(StatusTextNotifier.new);

class StatusTextNotifier extends Notifier<String?> {
  @override
  String? build() => null;
  void set(String? v) => state = v;
}

/// Toast-style notifications displayed by the shell.
class AppNotice {
  AppNotice(this.message, {this.isError = false, this.title});
  final String message;
  final String? title;
  final bool isError;
  final DateTime at = DateTime.now();
}

final noticeProvider = NotifierProvider<NoticeNotifier, AppNotice?>(NoticeNotifier.new);

class NoticeNotifier extends Notifier<AppNotice?> {
  @override
  AppNotice? build() => null;

  void show(String message, {bool isError = false, String? title}) =>
      state = AppNotice(message, isError: isError, title: title);

  void clear() => state = null;
}
