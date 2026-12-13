import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'library_transfer_queue.dart';

typedef FileDigest = ({String hash, int size});
typedef ScannedPath = ({String name, String path});

/// 每一轮同步复用常驻线程，线程只接收文件路径和纯数据，不传递账号凭据或数据库。
class LibraryFileWorkerPool {
  LibraryFileWorkerPool(int size)
      : size = size.clamp(1, math.max(1, Platform.numberOfProcessors - 1)) {
    _slots = LibraryTransferQueue(this.size);
  }

  final int size;
  late final LibraryTransferQueue _slots;
  final _idle = <_Worker>[];
  final _all = <_Worker>{};
  bool _closed = false;

  Future<T> _run<T>(Object job, bool Function()? current) => _slots.run(() async {
    void check() {
      if (_closed || current?.call() == false) throw StateError('文件任务已取消');
    }
    check();
    final worker = _idle.isEmpty ? await _Worker.start() : _idle.removeLast();
    if (_closed) worker.close();
    _all.add(worker);
    try {
      check();
      final result = await worker.run(job);
      check();
      return result as T;
    } finally {
      if (!_closed && !worker.closed) _idle.add(worker);
    }
  });

  Future<List<ScannedPath>> list(String root, Set<String> ignored, bool external, bool Function()? current) =>
      _run((root, ignored, external), current);

  Future<FileDigest> digest(String path, bool Function()? current, {String? copyTo}) =>
      _run((path, copyTo), current);

  Future<T> calculate<T>(T Function() pureTask, bool Function()? current) => _run(pureTask, current);

  void close() {
    _closed = true;
    for (final worker in _all) {
      worker.close();
    }
    _idle.clear();
    _all.clear();
  }
}

class _Worker {
  _Worker(this.isolate, this.port, this.inbox) {
    inbox.listen((msg) {
      if (msg == null) {
        close();
      } else if (msg is (Object, String)) {
        _reply?.completeError(msg.$1, StackTrace.fromString(msg.$2));
      } else {
        _reply?.complete((msg as List).first);
      }
    });
  }
  final Isolate isolate;
  final SendPort port;
  final ReceivePort inbox;
  Completer<Object?>? _reply;
  bool closed = false;

  static Future<_Worker> start() async {
    final hello = ReceivePort();
    final inbox = ReceivePort();
    final isolate = await Isolate.spawn(_work, (hello.sendPort, inbox.sendPort),
        onExit: inbox.sendPort, debugName: 'Flstudy 文档校验');
    try {
      return _Worker(isolate, await hello.first as SendPort, inbox);
    } finally {
      hello.close();
    }
  }

  Future<Object?> run(Object job) {
    final reply = _reply = Completer<Object?>();
    port.send(job);
    return reply.future;
  }

  void close() {
    if (closed) return;
    closed = true;
    inbox.close();
    isolate.kill(priority: Isolate.immediate);
    if (_reply?.isCompleted == false) _reply!.completeError(StateError('文件线程已停止'));
  }
}

void _work((SendPort, SendPort) ports) {
  final incoming = ReceivePort();
  ports.$1.send(incoming.sendPort);
  incoming.listen((job) {
    try {
      final output = switch (job) {
        (String root, Set<String> ignored, bool external) => _list(root, ignored, external),
        (String path, String? destination) => _digest(path, destination),
        Function f => f(),
        _ => throw StateError('无效文件任务'),
      };
      ports.$2.send([output]);
    } catch (e, st) {
      ports.$2.send((e, st.toString()));
    }
  });
}

List<ScannedPath> _list(String root, Set<String> ignored, bool external) {
  final result = <ScannedPath>[];
  void visit(String dir) {
    if (FileSystemEntity.typeSync(dir, followLinks: false) != FileSystemEntityType.directory) {
      throw StateError('资料目录在扫描时发生变化');
    }
    for (final item in Directory(dir).listSync(followLinks: false)) {
      if (external && ignored.contains(p.basename(item.path).toLowerCase())) continue;
      if (item is Directory) {
        visit(item.path);
      } else if (item is File) {
        result.add((name: p.split(p.relative(item.path, from: root)).join('/'), path: item.path));
      } else if (!external) {
        throw const FormatException('资料包含链接或非常规文件');
      }
    }
  }
  visit(root);
  return result..sort((a, b) => a.name.compareTo(b.name));
}

class _DigestSink implements Sink<Digest> {
  late Digest value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

FileDigest _digest(String path, String? destination) {
  if (FileSystemEntity.typeSync(path, followLinks: false) != FileSystemEntityType.file) {
    throw StateError('资料已变更或不是普通文件');
  }
  final source = File(path);
  final before = source.statSync();
  final input = source.openSync();
  RandomAccessFile? output;
  try {
    if (destination != null) {
      final file = File(destination)..createSync(exclusive: true);
      output = file.openSync(mode: FileMode.write);
    }
    final sink = _DigestSink();
    final hash = sha256.startChunkedConversion(sink);
    var size = 0;
    while (true) {
      final bytes = input.readSync(128 * 1024);
      if (bytes.isEmpty) break;
      output?.writeFromSync(bytes);
      hash.add(bytes);
      size += bytes.length;
    }
    hash.close();
    output?.flushSync();
    final after = source.statSync();
    if (size != before.size || size != after.size || before.modified != after.modified) {
      throw StateError('资料在读取时发生变化，请重试');
    }
    return (size: size, hash: sink.value.toString());
  } finally {
    input.closeSync();
    output?.closeSync();
  }
}
