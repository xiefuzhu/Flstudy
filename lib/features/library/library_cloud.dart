import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../settings/settings_controller.dart';
import '../sync/account_scope.dart';
import '../sync/sync_client.dart';
import 'library_activity_sync.dart';
import 'library_sync_store.dart';
import 'scanner.dart';

typedef LibraryConflict = ({
  String libraryId,
  String name,
  String? localRoot,
  String? cloudRoot,
  String code,
});

class LibraryCloudState {
  const LibraryCloudState({
    this.roots = const [],
    this.hiddenDirectories = const [],
    this.conflicts = const [],
    this.items = const [],
    this.syncing = false,
    this.error,
    this.lastSuccess,
    this.transferProgress,
    this.hasShareInvites = false,
  });

  final List<String> roots;
  final List<String> hiddenDirectories;
  final List<LibraryConflict> conflicts;
  final List<LibrarySyncItem> items;
  final bool syncing;
  final String? error;
  final DateTime? lastSuccess;
  final ({String name, int completed, int total})? transferProgress;
  final bool hasShareInvites;

  String get layoutKey => [...roots, '', ...hiddenDirectories].join('\u0000');
}

final libraryCloudProvider = NotifierProvider<LibraryCloud, LibraryCloudState>(
  LibraryCloud.new,
);

class LibraryCloud extends Notifier<LibraryCloudState> {
  LibrarySyncStore? _store;
  bool _running = false;
  Future<void> Function()? _again;

  @override
  LibraryCloudState build() {
    final space = ref.watch(accountSpaceProvider);
    _store = space == null || !space.isBound
        ? null
        : LibrarySyncStore(
            directory: space.directory,
            accountId: space.accountId,
          );
    try {
      return _snapshot(_store);
    } catch (e) {
      return const LibraryCloudState(error: '无法读取本机知识库同步清单');
    }
  }

  static LibraryCloudState _snapshot(
    LibrarySyncStore? store, {
    bool syncing = false,
    String? error,
    DateTime? lastSuccess,
    bool hasShareInvites = false,
  }) => LibraryCloudState(
    roots: store?.roots ?? const [],
    hiddenDirectories: store?.hiddenRoots ?? const [],
    conflicts: store?.conflicts ?? const [],
    items: store?.items ?? const [],
    syncing: syncing,
    error: error,
    lastSuccess: lastSuccess,
    hasShareInvites: hasShareInvites,
  );

  void request(String url, String token, bool Function() isCurrent) {
    final store = _store;
    if (store == null || !isCurrent()) return;
    _again = () async {
      bool current() => ref.mounted && isCurrent();
      if (!current()) return;
      final previous = state;
      try {
        state = _snapshot(
          store,
          syncing: true,
          lastSuccess: previous.lastSuccess,
          hasShareInvites: previous.hasShareInvites,
        );
        // 同步前自动按文档库 ID 绑定用户指定的本机根目录下的所有文档库
        final userRoots = ref.read(settingsProvider).libraryRoots;
        if (userRoots.isNotEmpty && current()) {
          final scanned = await LibraryScanner.scanAsync(
            userRoots,
            excludedDirs: store.hiddenRoots.toSet(),
            eagerPageMetas: false,
          );
          for (final lib in scanned.libraries) {
            if (!current()) return;
            try {
              await store.bindLibraryById(
                libraryId: lib.id,
                libraryDir: lib.dir,
                name: lib.name,
                isCurrent: current,
              );
            } catch (_) {
              // 单个目录路径不合法时跳过，不阻塞其余文档库同步
            }
          }
        }
        var lastProgress = 0;
        await store.sync(
          serverUrl: url,
          token: token,
          isCurrent: current,
          onDownload: (name, completed, total) {
            if (!current()) return;
            final now = DateTime.now().millisecondsSinceEpoch;
            if (completed != 0 &&
                completed != total &&
                now - lastProgress < 120) {
              return;
            }
            lastProgress = now;
            state = LibraryCloudState(
              roots: previous.roots,
              hiddenDirectories: previous.hiddenDirectories,
              conflicts: previous.conflicts,
              items: previous.items,
              syncing: true,
              lastSuccess: previous.lastSuccess,
              transferProgress: (
                name: name,
                completed: completed,
                total: total,
              ),
              hasShareInvites: previous.hasShareInvites,
            );
          },
        );
        await syncLibraryActivity(ref, url, token, current);
        var invites = previous.hasShareInvites;
        try {
          if (current()) {
            final response = await ref
                .read(syncClientProvider)
                .jsonRequest(
                  url,
                  'GET',
                  '/v1/shares/inbox?pending=1&limit=1',
                  token: token,
                );
            invites = (response['invites'] as List).isNotEmpty;
          }
        } on SyncApiException catch (error) {
          if (error.statusCode != 404) rethrow;
        }
        if (!ref.mounted) return;
        state = _snapshot(
          store,
          lastSuccess: current() ? DateTime.now() : previous.lastSuccess,
          hasShareInvites: invites,
        );
      } catch (e) {
        if (ref.mounted) {
          state = LibraryCloudState(
            roots: previous.roots,
            hiddenDirectories: previous.hiddenDirectories,
            conflicts: previous.conflicts,
            items: previous.items,
            hasShareInvites: previous.hasShareInvites,
            lastSuccess: previous.lastSuccess,
            error: current() ? '知识库未完成同步，可重试：$e' : previous.error,
          );
        }
      }
    };
    if (!_running) {
      _running = true;
      scheduleMicrotask(() => unawaited(_drain()));
    }
  }

  Future<void> _drain() async {
    try {
      while (_again != null) {
        final action = _again!;
        _again = null;
        await action();
      }
    } finally {
      _running = false;
    }
  }

  Future<void> changeLibrary(
    LibrarySyncItem item, {
    required bool restore,
    required String url,
    required String token,
    required bool Function() current,
  }) async {
    final store = _store;
    if (store == null) return;
    try {
      await store.changeAccountLibrary(
        libraryId: item.libraryId,
        restore: restore,
        serverUrl: url,
        token: token,
        isCurrent: current,
        expectedVersion: item.version,
      );
    } finally {
      if (ref.mounted && current()) {
        state = _snapshot(store, lastSuccess: state.lastSuccess, hasShareInvites: state.hasShareInvites);
      }
    }
  }

  Future<void> resolveLibrary(
    LibrarySyncItem item, {
    required bool useCloud,
    required String url,
    required String token,
    required bool Function() current,
  }) async {
    final store = _store;
    if (store == null) return;
    try {
      await store.resolveConflict(
        libraryId: item.libraryId,
        useCloud: useCloud,
        serverUrl: url,
        token: token,
        isCurrent: current,
        expectedVersion: item.version,
      );
    } finally {
      if (ref.mounted && current()) {
        state = _snapshot(store, lastSuccess: state.lastSuccess, hasShareInvites: state.hasShareInvites);
      }
    }
    if (!useCloud && current()) request(url, token, current);
  }

  Future<void> registerImportedRoot(String root) async {
    final store = _store;
    if (store == null) return;
    final spaces = ref.read(accountSpacesProvider);
    final origin = ref.read(accountSpaceProvider);
    bool current() =>
        ref.mounted &&
        (spaces == null || (origin != null && spaces.isCurrent(origin)));
    final scan = await LibraryScanner.scanAsync([root], eagerPageMetas: false);
    for (final lib in scan.libraries) {
      if (!current()) return;
      await store.bindLibraryById(
        libraryId: lib.id,
        libraryDir: lib.dir,
        name: lib.name,
        isCurrent: current,
      );
    }
  }

  Future<void> detachLocalDirectory(
    String libraryDir, {
    required bool Function() current,
  }) async {
    final store = _store;
    if (store == null) return;
    try {
      await store.detachLocalDirectory(libraryDir, isCurrent: current);
    } finally {
      if (ref.mounted && current()) {
        state = _snapshot(
          store,
          lastSuccess: state.lastSuccess,
          hasShareInvites: state.hasShareInvites,
        );
      }
    }
  }
}
