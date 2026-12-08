import 'dart:io';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:fluent_ui/fluent_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../core/atomic_file.dart';
import '../../core/log.dart';
import '../../core/paths.dart';
import '../settings/settings_controller.dart';
import '../sync/account_scope.dart';
import 'library_cloud.dart';
import 'library_controller.dart';
import 'library_package.dart';
import 'models.dart';
import 'scanner.dart';

final libraryTransferProvider = Provider(LibraryTransfer.new);

class LibraryTransfer {
  LibraryTransfer(this._ref);

  static const _androidLibraries = MethodChannel('dev.flstudy/libraries');
  final Ref _ref;
  bool _busy = false;

  /// 显式选择本机资料，验证并复制到当前账号目录；不挂载外部扫描目录。
  Future<void> adoptFolders(BuildContext context, {List<String>? sources}) => _run('导入', () async {
    final space = _ref.read(accountSpaceProvider);
    if (space == null || !space.isBound) return;
    var roots = sources;
    if (roots == null) {
      final selected = await FilePicker.getDirectoryPath(dialogTitle: '选择文档库或文档库根目录');
      if (selected == null) return;
      roots = [selected];
    }
    final accountParent = p.dirname(AtomicFile.canonicalizePath(space.directory));
    final offline = p.join(accountParent, 'offline');
    final libraries = <String, Library>{};
    for (final root in roots) {
      if (!await Directory(root).exists()) continue;
      final source = AtomicFile.canonicalizePath(root);
      if (p.equals(source, accountParent) || p.isWithin(source, accountParent) ||
          (p.isWithin(accountParent, source) && !p.isWithin(offline, source))) {
        throw const FormatException('不能从其他账号的目录直接导入资料');
      }
      final scanned = await LibraryScanner.scanAsync([source], eagerPageMetas: false);
      for (final lib in scanned.libraries) {
        libraries[lib.dir] = lib;
      }
      if (scanned.libraries.isEmpty) {
        final single = await Isolate.run(() => LibraryScanner.loadLibrary(source, p.dirname(source), eagerPageMetas: false));
        if (single != null) libraries[single.dir] = single;
      }
    }
    if (libraries.isEmpty) throw const FormatException('所选目录没有可导入的文档库');
    final sizes = await Isolate.run(() => {
      for (final dir in libraries.keys)
        dir: Directory(dir).listSync(recursive: true, followLinks: false).whereType<File>().fold(0, (n, f) => n + f.lengthSync()),
    });
    if (!context.mounted || !_ref.mounted) return;
    final checked = <String>{};
    final confirmed = await showDialog<bool>(context: context, builder: (ctx) => StatefulBuilder(
      builder: (ctx, update) => ContentDialog(
        title: Text('导入到「${space.accountName ?? space.accountId}」'),
        content: SizedBox(width: 460, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('勾选复制到此账号的文档库，原目录保留。后续可在账号副本中编辑。'),
          const SizedBox(height: 8),
          Flexible(child: ListView(shrinkWrap: true, children: [
            for (final lib in libraries.values) Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Checkbox(
                checked: checked.contains(lib.dir),
                onChanged: (value) => update(() { if (value == true) { checked.add(lib.dir); } else { checked.remove(lib.dir); } }),
                content: Text('${lib.name} · ${((sizes[lib.dir] ?? 0) / 1048576).toStringAsFixed(2)} MB'),
              ),
            ),
          ])),
        ])),
        actions: [
          Button(onPressed: () => Navigator.of(ctx).pop(false), child: const Text('取消')),
          FilledButton(onPressed: checked.isEmpty ? null : () => Navigator.of(ctx).pop(true), child: const Text('复制选中资料')),
        ],
      ),
    ));
    if (confirmed != true || !_ref.mounted) return;
    final staging = Directory(space.directory).createTempSync('.adopt-');
    try {
      var index = 0;
      for (final path in checked) {
        final lib = libraries[path]!;
        final zip = p.join(staging.path, '${index++}.fldoc.zip');
        _notice('正在复制「${lib.name}」…');
        await LibraryPackage.export(lib, zip);
        final imported = await LibraryPackage.importFile(zip, space.packageDir);
        await File(zip).delete();
        if (!_ref.mounted) return;
        await _ref.read(libraryCloudProvider.notifier).registerImportedRoot(imported.root);
        if (!_ref.mounted) return;
        final roots = _ref.read(settingsProvider).libraryRoots;
        if (!roots.any((r) => p.equals(r, imported.root))) {
          _ref.read(settingsProvider.notifier).set('libraryRoots', [...roots, imported.root]);
        }
      }
      _ref.read(syncControllerProvider).onLibraryChanged();
      _notice('已复制 ${checked.length} 个文档库到当前账号');
    } finally {
      await _deleteCacheDirectory(staging);
    }
  });

  Future<void> importPackage() => _run('导入', () async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: '导入资料包',
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    if (picked == null) return;
    final source = picked.files.single.path;
    if (source == null) throw const FormatException('无法读取所选文件');
    final storage = _ref.read(accountSpaceProvider)?.packageDir ?? p.join(AppPaths.instance.supportDir, 'imported_packages');
    _notice('正在导入资料包…');
    final ({String root, String name}) imported;
    try {
      imported = await LibraryPackage.importFile(source, storage);
    } finally {
      if (Platform.isAndroid) {
        try {
          await FilePicker.clearTemporaryFiles();
        } on PlatformException catch (error) {
          Log.warn('cannot clean up picked library package: $error');
        }
      }
    }
    if (!_ref.mounted) return;
    await _ref.read(libraryCloudProvider.notifier).registerImportedRoot(imported.root);
    if (!_ref.mounted) return;
    if (_ref.read(accountSpaceProvider)?.isBound == true) _ref.read(syncControllerProvider).onLibraryChanged();
    final root = imported.root.replaceAll('\\', '/');
    final roots = _ref.read(settingsProvider).libraryRoots;
    if (roots.any(
      (existing) => p.equals(p.normalize(existing), p.normalize(root)),
    )) {
      await _ref.read(libraryProvider.notifier).reload();
      _notice('「${imported.name}」已在文档库中');
    } else {
      _ref.read(settingsProvider.notifier).set('libraryRoots', [
        ...roots,
        root,
      ]);
      _notice('已导入「${imported.name}」');
    }
  });

  Future<void> exportPackage(Library library) => _run('导出', () async {
    final name = LibraryPackage.fileName(library);
    if (Platform.isAndroid) {
      final directory = await _newCacheDirectory();
      try {
        final source = p.join(directory.path, name);
        _notice('正在打包「${library.name}」…');
        await LibraryPackage.export(library, source);
        final saved = await _androidLibraries.invokeMethod<bool>(
          'savePackage',
          {'path': source, 'name': name},
        );
        if (saved == true) _notice('已导出「${library.name}」');
      } finally {
        await _deleteCacheDirectory(directory);
      }
    } else {
      final selected = await FilePicker.saveFile(
        dialogTitle: '导出资料包',
        fileName: name,
        type: FileType.custom,
        allowedExtensions: ['zip'],
      );
      if (selected == null) return;
      _notice('正在打包「${library.name}」…');
      await LibraryPackage.export(library, selected);
      _notice('已导出至 $selected');
    }
  });

  Future<void> sharePackage(Library library, Rect? origin) => _run(
    '分享',
    () async {
      final directory = await _newCacheDirectory();
      var keepForRecipient = false;
      try {
        final path = p.join(directory.path, LibraryPackage.fileName(library));
        _notice('正在打包「${library.name}」…');
        await LibraryPackage.export(library, path);
        final result = await SharePlus.instance.share(
          ShareParams(
            title: library.name,
            files: [XFile(path, mimeType: 'application/zip')],
            sharePositionOrigin: origin,
          ),
        );
        // Some platforms cannot report a result. The receiving app may open the
        // shared path after the chooser returns, so retain it in the cache.
        keepForRecipient = result.status != ShareResultStatus.dismissed;
      } finally {
        if (!keepForRecipient) await _deleteCacheDirectory(directory);
      }
    },
  );

  Future<Directory> _newCacheDirectory() async {
    final space = _ref.read(accountSpaceProvider);
    final cache = await Directory(
      p.join(space?.directory ?? AppPaths.instance.cacheDir, 'library-packages'),
    ).create(recursive: true);
    final cutoff = DateTime.now().subtract(const Duration(days: 3));
    await for (final item in cache.list(followLinks: false)) {
      if (item is Directory &&
          p.basename(item.path).startsWith('transfer-') &&
          (await item.stat()).modified.isBefore(cutoff)) {
        await _deleteCacheDirectory(item);
      }
    }
    return cache.createTemp('transfer-');
  }

  Future<void> _deleteCacheDirectory(Directory directory) async {
    try {
      await directory.delete(recursive: true);
    } on FileSystemException catch (error) {
      Log.warn('cannot clean up library package: $error');
    }
  }

  Future<void> _run(String action, Future<void> Function() operation) async {
    if (_busy) {
      _notice('正在处理资料包，请稍候');
      return;
    }
    _busy = true;
    try {
      await _ref.read(accountTransfersProvider).run(operation);
    } catch (error, stack) {
      Log.error('library package $action failed', error, stack);
      final detail = switch (error) {
        FormatException() => '：${error.message}',
        PlatformException() when error.message != null => '：${error.message}',
        UnimplementedError() when action == '分享' => '：当前系统可以通过「导出资料包」保存文件后分享',
        _ => '',
      };
      _notice('$action资料包失败$detail', isError: true);
    } finally {
      _busy = false;
    }
  }

  void _notice(String message, {bool isError = false}) {
    if (_ref.mounted) {
      _ref.read(noticeProvider.notifier).show(message, isError: isError);
    }
  }
}

Rect? libraryShareOrigin(BuildContext context) {
  final box = context.findRenderObject();
  return box is RenderBox && box.hasSize
      ? box.localToGlobal(Offset.zero) & box.size
      : null;
}
