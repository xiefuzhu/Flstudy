import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:http/http.dart' as http;

/// 后到任务不能越过已经在等待的文件。任务结束时直接将名额移交给队首。
class LibraryTransferQueue {
  LibraryTransferQueue(this.limit) : assert(limit > 0);

  final int limit;
  int _active = 0;
  final _waiting = Queue<Completer<void>>();
  final _running = <String, Future<Object?>>{};

  Future<T> run<T>(Future<T> Function() action) async {
    if (_active >= limit) {
      final signal = Completer<void>();
      _waiting.add(signal);
      await signal.future;
    } else {
      _active++;
    }
    try {
      return await action();
    } finally {
      if (_waiting.isEmpty) {
        _active--;
      } else {
        _waiting.removeFirst().complete();
      }
    }
  }

  /// 仅合并同一轮、同一方向、同一账号的同摘要任务。
  Future<T> transfer<T>(String hash, bool Function() current, Future<T> Function() send) async {
    final pending = _running[hash];
    if (pending != null) return (await pending) as T;
    final work = run(() async {
      for (var attempt = 0; ; attempt++) {
        if (!current()) throw StateError('传输任务已取消');
        try {
          return await send();
        } catch (e) {
          if (attempt >= 2 || !current() ||
              !(e is TimeoutException || e is SocketException || e is http.ClientException)) {
            rethrow;
          }
          await Future<void>.delayed(Duration(milliseconds: 250 << attempt));
        }
      }
    });
    _running[hash] = work;
    try {
      return await work;
    } finally {
      _running.remove(hash);
    }
  }
}

/// 每个执行槽仅在完成当前项后取下一项，避免为整库一次创建上万个 Future。
Future<void> parallelFiles<T>(Iterable<T> items, int concurrency, Future<void> Function(T) action) async {
  final iterator = items.iterator;
  var stopped = false;
  Future<void> consume() async {
    while (!stopped && iterator.moveNext()) {
      try {
        await action(iterator.current);
      } catch (_) {
        stopped = true;
        rethrow;
      }
    }
  }
  await Future.wait(List.generate(concurrency, (_) => consume()));
}
