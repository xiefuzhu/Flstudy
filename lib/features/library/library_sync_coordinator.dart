import 'dart:async';
import 'dart:io';

import 'library_file_worker_pool.dart';
import 'library_transfer_queue.dart';

typedef LibraryTransferProgress = ({
  String name, String phase, int completed, int total, int bytes, String? error,
});

class LibrarySyncCoordinator {
  LibrarySyncCoordinator({bool tablet = false, bool serial = false, this.onProgress})
      : libraryLimit = serial ? 1 : Platform.isAndroid ? 2 : 3,
        workers = LibraryFileWorkerPool(serial ? 1 : Platform.isAndroid ? (tablet ? 3 : 2) : 4),
        uploads = LibraryTransferQueue(serial ? 1 : Platform.isAndroid ? (tablet ? 4 : 3) : 6),
        downloads = LibraryTransferQueue(serial ? 1 : Platform.isAndroid ? (tablet ? 6 : 4) : 8);

  final int libraryLimit;
  final LibraryFileWorkerPool workers;
  final LibraryTransferQueue uploads, downloads;
  final void Function(Map<String, LibraryTransferProgress>)? onProgress;
  final progress = <String, LibraryTransferProgress>{};
  final errors = <String, Object>{};
  final _cacheWrites = <String, Future<Object?>>{};
  final _sent = <String>{};
  bool cancelled = false;
  void Function()? abortNetwork;

  void close() {
    cancelled = true;
    abortNetwork?.call();
    abortNetwork = null;
    workers.close();
  }

  void report(String id, String name, String phase, {int completed = 0, int total = 0, int bytes = 0, String? error}) {
    if (cancelled) return;
    final previous = progress[id];
    if (previous != null && (phase == '完成' || phase == '失败')) {
      completed = previous.completed;
      total = previous.total;
      bytes = previous.bytes;
      name = previous.name;
    }
    progress[id] = (name: name, phase: phase, completed: completed, total: total, bytes: bytes, error: error);
    onProgress?.call(Map.unmodifiable(progress));
  }

  Future<void> libraries(Iterable<String> ids, String Function(String) name, Future<void> Function(String) action) =>
      parallelFiles(ids, libraryLimit, (id) async {
        if (cancelled || errors.containsKey(id)) return;
        try {
          report(id, name(id), '检查中');
          await action(id);
          report(id, name(id), '完成');
        } catch (e) {
          errors[id] = e;
          report(id, name(id), '失败', error: e.toString());
        }
      });

  Future<void> upload(String hash, bool Function() current, Future<void> Function() send) async {
    if (_sent.contains(hash)) return;
    await uploads.transfer(hash, current, () async {
      await send();
      _sent.add(hash);
    });
  }

  /// 下载、写入扫描缓存都必须持有同一个摘要的独占权。
  Future<T> cache<T>(String hash, Future<T> Function() action) async {
    final previous = _cacheWrites[hash];
    final done = Completer<void>();
    _cacheWrites[hash] = done.future;
    try {
      if (previous != null) await previous;
      if (cancelled) throw StateError('文件任务已取消');
      return await action();
    } finally {
      done.complete();
      if (identical(_cacheWrites[hash], done.future)) _cacheWrites.remove(hash);
    }
  }
}
