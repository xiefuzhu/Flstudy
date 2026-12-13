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
import '../reader/navigation/navigation_controller.dart';
import '../settings/settings_controller.dart';
import '../sync/account_scope.dart';
import 'library_cloud.dart';
import 'library_controller.dart';
import 'library_package.dart';
import 'library_root_picker.dart';
import 'library_sync_store.dart';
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
    final sizes = <String, (int, int)>{};
    for (final dir in libraries.keys) {
      sizes[dir] = await libraryScopeSize(dir);
    }
    if (!context.mounted || !_ref.mounted) return;
    final checked = <String>{};
    final confirmed = await showDialog<bool>(context: context, builder: (ctx) => StatefulBuilder(
      builder: (ctx, update) => ContentDialog(
        title: Text('导入到「${space.accountName ?? space.accountId}」'),
        content: SizedBox(width: 460, child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('将复制选中的文档库，账号副本会自动双向同步所有普通文件（含非 Markdown 文件）。原目录保留且不绑定。'),
          const SizedBox(height: 8),
          Flexible(child: ListView(shrinkWrap: true, children: [
            for (final lib in libraries.values) Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Checkbox(
                checked: checked.contains(lib.dir),
                onChanged: (value) => update(() { if (value == true) { checked.add(lib.dir); } else { checked.remove(lib.dir); } }),
                content: Text('${lib.name} · ${sizes[lib.dir]!.$1} 个文件 · ${(sizes[lib.dir]!.$2 / 1048576).toStringAsFixed(2)} MB\n${lib.dir}'),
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

  Future<void> importPackage(BuildContext context) => _run('导入', () async {
    final picked = await FilePicker.pickFiles(
      dialogTitle: '导入资料包',
      type: FileType.custom,
      allowedExtensions: ['zip'],
    );
    if (picked == null) return;
    final source = picked.files.single.path;
    if (source == null) throw const FormatException('无法读取所选文件');
    final account = _ref.read(accountSpaceProvider);
    final storage = account?.packageDir ?? p.join(AppPaths.instance.supportDir, 'imported_packages');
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
    if (account != null && account.isBound) {
      final counts = await libraryScopeSize(imported.root);
      if (!_ref.mounted || !context.mounted) return;
      final confirmed = await showDialog<bool>(context: context, builder: (ctx) => ContentDialog(
        title: Text('将「${imported.name}」添加到「${account.accountName ?? account.accountId}」？'),
        content: SingleChildScrollView(child: Text('$source\n\n${counts.$1} 个普通文件 · ${(counts.$2 / 1048576).toStringAsFixed(2)} MB\n'
            '导入后的副本将自动双向同步，包括非 Markdown 文件及后续新增的文件。原压缩包保留且不绑定。')),
        actions: [
          Button(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('添加并同步')),
        ],
      ));
      if (confirmed != true || !_ref.mounted || !identical(_ref.read(accountSpaceProvider), account)) return;
    }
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

  /// 弹窗确认并删除文档库（兼容 Windows / macOS / Android 手机与平板、本机外部目录与云同步库）。
  Future<bool> deleteLibrary(BuildContext context, Library lib) async {
    if (_busy) {
      _notice('正在处理文档库，请稍候');
      return false;
    }

    final normDir = p.normalize(p.absolute(lib.dir));
    final normRoot = p.normalize(p.absolute(lib.root));
    final space = _ref.read(accountSpaceProvider);
    final spaces = _ref.read(accountSpacesProvider);
    final supportDir = AppPaths.instanceOrNull == null
        ? null
        : p.normalize(p.absolute(AppPaths.instance.supportDir));

    final cloudCacheDir = space == null
        ? null
        : p.normalize(p.absolute(p.join(space.directory, 'library_sync')));
    final importContainers = <String>[
      if (space != null) p.normalize(p.absolute(space.packageDir)),
      if (space != null)
        p.normalize(p.absolute(p.join(space.directory, 'imported_folders'))),
      if (supportDir != null)
        p.normalize(p.absolute(p.join(supportDir, 'imported_packages'))),
      if (supportDir != null)
        p.normalize(p.absolute(p.join(supportDir, 'imported_libraries'))),
    ];
    final managedMultiRoots = <String>[
      if (space != null) p.normalize(p.absolute(space.libraryDir)),
      p.normalize(p.absolute(AppPaths.defaultLibraryRoot)),
    ];

    final isCloudCache =
        cloudCacheDir != null && p.isWithin(cloudCacheDir, normDir);
    final matchedImportContainer = importContainers
        .where((c) => p.isWithin(c, normDir))
        .firstOrNull;
    final isImportedCopy = matchedImportContainer != null;
    final isManagedSubfolder = managedMultiRoots.any(
      (r) => p.isWithin(r, normDir),
    );

    final settingsRoots = _ref.read(settingsProvider).libraryRoots;
    final isDirectRoot = settingsRoots.any(
      (r) => p.equals(p.normalize(p.absolute(r)), normDir),
    );
    final isExternalDirectRoot =
        !isCloudCache && !isImportedCopy && !isManagedSubfolder && isDirectRoot;

    final LibrarySyncItem? cloudItem = _ref
        .read(libraryCloudProvider)
        .items
        .where((it) {
          final local = it.localRoot;
          return local != null &&
              p.equals(p.normalize(p.absolute(local)), normDir);
        })
        .firstOrNull;
    final isCloudSynced =
        cloudItem != null && cloudItem.version > 0 && !cloudItem.deleted;

    var deleteExternalFiles = false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          final theme = FluentTheme.of(ctx);
          final muted = theme.resources.textFillColorSecondary;
          final title = isExternalDirectRoot && !deleteExternalFiles
              ? '移除文档库「${lib.name}」？'
              : '删除文档库「${lib.name}」？';
          final String body;
          if (isExternalDirectRoot) {
            body = isCloudSynced
                ? '将从文档库列表移除，并将当前账号云端副本移入回收站（30 天内可在「设置 → 学习同步」恢复）。默认保留磁盘上的原始文件夹。'
                : '将从文档库列表移除该文件夹，默认保留磁盘上的原始文件。';
          } else if (isCloudCache) {
            body = isCloudSynced
                ? '该文档库已同步到当前账号，删除后将移入账号回收站（30 天内可在「设置 → 学习同步」恢复），并清理本机索引。'
                : '将删除该文档库的本机缓存副本与向量索引，此操作不可恢复。';
          } else if (isCloudSynced) {
            body =
                '将把云端副本移入账号回收站（30 天内可在「设置 → 学习同步」恢复），并删除本机文件夹与向量索引。';
          } else {
            body = '将永久删除该文档库的本机文件及向量索引，此操作不可恢复。';
          }
          final actionLabel = isExternalDirectRoot && !deleteExternalFiles
              ? '移除'
              : '删除文档库';
          return ContentDialog(
            title: Text(title),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(body),
                  const SizedBox(height: 8),
                  Text(
                    normDir,
                    style: TextStyle(fontSize: 12, color: muted),
                  ),
                  if (isExternalDirectRoot) ...[
                    const SizedBox(height: 12),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Checkbox(
                          checked: deleteExternalFiles,
                          onChanged: (v) =>
                              update(() => deleteExternalFiles = v == true),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: GestureDetector(
                            onTap: () => update(
                              () => deleteExternalFiles = !deleteExternalFiles,
                            ),
                            child: Text(
                              '同时永久删除磁盘上的本地文件夹（不可恢复）',
                              style: TextStyle(
                                fontSize: 13,
                                color: deleteExternalFiles
                                    ? theme.resources.systemFillColorCritical
                                    : null,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              Button(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: ButtonStyle(
                  backgroundColor: WidgetStatePropertyAll(
                    theme.resources.systemFillColorCritical,
                  ),
                ),
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(actionLabel),
              ),
            ],
          );
        },
      ),
    );
    if (confirmed != true || !_ref.mounted) return false;

    final shouldDeleteLocalFiles =
        !isCloudCache && (!isExternalDirectRoot || deleteExternalFiles);

    _busy = true;
    try {
      var deleted = false;
      await _ref.read(accountTransfersProvider).run(() async {
        bool current() =>
            _ref.mounted &&
            (spaces == null || (space != null && spaces.isCurrent(space)));
        if (!current()) return;

        if (isCloudSynced) {
          final session = _ref.read(syncControllerProvider);
          final token = session.activeToken;
          if (token == null) {
            throw StateError('同步会话未就绪，请先在「设置 → 学习同步」恢复连接后再删除');
          }
          await _ref
              .read(libraryCloudProvider.notifier)
              .changeLibrary(
                cloudItem,
                restore: false,
                url: session.status.serverUrl,
                token: token,
                current: current,
              );
        }

        if (!current()) return;
        await _ref
            .read(libraryCloudProvider.notifier)
            .detachLocalDirectory(normDir, current: current);

        if (!current()) return;
        await _ref.read(libraryProvider.notifier).pauseWatcherForMutation();

        if (shouldDeleteLocalFiles) {
          final target = Directory(normDir);
          if (target.existsSync()) {
            await target.delete(recursive: true);
          }
          if (isImportedCopy &&
              p.equals(p.dirname(normRoot), matchedImportContainer)) {
            final container = Directory(normRoot);
            if (container.existsSync() &&
                container.listSync(followLinks: false).isEmpty) {
              await container.delete();
            }
          }
        }

        if (isImportedCopy || isDirectRoot) {
          final currentRoots = _ref.read(settingsProvider).libraryRoots;
          final nextRoots = currentRoots.where((r) {
            final nr = p.normalize(p.absolute(r));
            if (p.equals(nr, normDir)) return false;
            if (isImportedCopy && p.equals(nr, normRoot)) return false;
            return true;
          }).toList();
          if (nextRoots.length != currentRoots.length) {
            _ref.read(settingsProvider.notifier).set('libraryRoots', nextRoots);
          }
        }

        try {
          final db = _ref.read(databaseProvider).db;
          db.execute('DELETE FROM chunk WHERE lib_id = ?', [lib.key]);
          db.execute('DELETE FROM reading_position WHERE lib_id = ?', [
            lib.key,
          ]);
        } catch (e) {
          Log.warn('cleanup db for deleted library failed: $e');
        }

        final readingState = _ref.read(readingUiStateProvider);
        if (readingState.lastLibraryId == lib.key) {
          readingState.lastLibraryId = null;
        }
        if (readingState.lastLocation?['lib'] == lib.key) {
          readingState.lastLocation = null;
        }
        final nav = _ref.read(navigationProvider);
        if (nav.view == AppView.reader &&
            (nav.location?.libKey == lib.key || nav.page?.lib.dir == lib.dir)) {
          _ref.read(navigationProvider.notifier).goHome(push: false);
        }

        await _ref.read(libraryProvider.notifier).reload();
        deleted = true;
      });
      if (deleted) {
        _notice(
          isExternalDirectRoot && !deleteExternalFiles
              ? '已移除文档库「${lib.name}」'
              : '已删除文档库「${lib.name}」',
        );
      }
      return deleted;
    } catch (error, stack) {
      Log.error('delete library failed', error, stack);
      if (_ref.mounted) {
        await _ref.read(libraryProvider.notifier).reload();
      }
      _notice('删除文档库失败：$error', isError: true);
      return false;
    } finally {
      _busy = false;
    }
  }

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
