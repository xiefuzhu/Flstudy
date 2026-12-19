import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../core/app_info.dart';
import '../../core/database.dart';
import '../../core/learning_database.dart';
import '../ai/history/chat_history.dart';
import '../library/library_activity.dart';
import '../library/models.dart';
import '../library/scanner.dart';
import '../settings/settings_model.dart';

/// 导入合并策略。
enum BackupMergeMode {
  /// 智能增量合并（推荐）：保留两边各自新增记录，同 ID 记录按 `updated_at` 取较新状态。
  smartMerge,

  /// 以备份包为准：备份包中存在的同 ID 记录直接覆盖本机对应记录（本机独有记录仍保留）。
  overwrite,
}

/// 单个知识库在备份包中的元信息。
class BackupLibraryDescriptor {
  const BackupLibraryDescriptor({
    required this.archivePrefix,
    required this.folder,
    required this.libraryId,
    required this.name,
    required this.fileCount,
    required this.totalBytes,
  });

  factory BackupLibraryDescriptor.fromJson(Map<String, dynamic> j) =>
      BackupLibraryDescriptor(
        archivePrefix: j['archivePrefix'] as String? ?? '',
        folder: j['folder'] as String? ?? '',
        libraryId: j['libraryId'] as String? ?? '',
        name: j['name'] as String? ?? '',
        fileCount: (j['fileCount'] as num?)?.toInt() ?? 0,
        totalBytes: (j['totalBytes'] as num?)?.toInt() ?? 0,
      );

  final String archivePrefix;
  final String folder;
  final String libraryId;
  final String name;
  final int fileCount;
  final int totalBytes;

  Map<String, dynamic> toJson() => {
        'archivePrefix': archivePrefix,
        'folder': folder,
        'libraryId': libraryId,
        'name': name,
        'fileCount': fileCount,
        'totalBytes': totalBytes,
      };
}

/// 备份包顶层描述清单。
class FullBackupManifest {
  const FullBackupManifest({
    required this.format,
    required this.appVersion,
    required this.platform,
    required this.exportedAtMs,
    required this.learningRecordCount,
    required this.chatSessionCount,
    required this.chatMessageCount,
    required this.readingPositionCount,
    required this.libraries,
    required this.hasSettings,
  });

  factory FullBackupManifest.fromJson(Map<String, dynamic> j) =>
      FullBackupManifest(
        format: j['format'] as String? ?? '',
        appVersion: j['appVersion'] as String? ?? '',
        platform: j['platform'] as String? ?? 'unknown',
        exportedAtMs: (j['exportedAtMs'] as num?)?.toInt() ?? 0,
        learningRecordCount: (j['learningRecordCount'] as num?)?.toInt() ?? 0,
        chatSessionCount: (j['chatSessionCount'] as num?)?.toInt() ?? 0,
        chatMessageCount: (j['chatMessageCount'] as num?)?.toInt() ?? 0,
        readingPositionCount: (j['readingPositionCount'] as num?)?.toInt() ?? 0,
        libraries: [
          for (final item in (j['libraries'] as List? ?? const []))
            if (item is Map)
              BackupLibraryDescriptor.fromJson(Map<String, dynamic>.from(item)),
        ],
        hasSettings: j['hasSettings'] == true,
      );

  final String format;
  final String appVersion;
  final String platform;
  final int exportedAtMs;
  final int learningRecordCount;
  final int chatSessionCount;
  final int chatMessageCount;
  final int readingPositionCount;
  final List<BackupLibraryDescriptor> libraries;
  final bool hasSettings;

  Map<String, dynamic> toJson() => {
        'format': format,
        'appVersion': appVersion,
        'platform': platform,
        'exportedAtMs': exportedAtMs,
        'learningRecordCount': learningRecordCount,
        'chatSessionCount': chatSessionCount,
        'chatMessageCount': chatMessageCount,
        'readingPositionCount': readingPositionCount,
        'libraries': [for (final l in libraries) l.toJson()],
        'hasSettings': hasSettings,
      };
}

/// 导出前在主线程采集的内存快照（毫秒级只读事务，兼容内存库与 WAL 文件库）。
class FullBackupSnapshot {
  const FullBackupSnapshot({
    required this.exportedAtMs,
    required this.platform,
    required this.appVersion,
    required this.learningEntities,
    required this.chatSessions,
    required this.chatMessages,
    required this.hiddenSessionIds,
    required this.readingPositions,
    required this.sanitizedSettings,
    required this.libraries,
  });

  final int exportedAtMs;
  final String platform;
  final String appVersion;
  final Map<String, List<Map<String, Object?>>> learningEntities;
  final List<Map<String, Object?>> chatSessions;
  final List<Map<String, Object?>> chatMessages;
  final List<String> hiddenSessionIds;
  final List<Map<String, Object?>> readingPositions;
  final Map<String, dynamic> sanitizedSettings;
  final List<({String id, String name, String dir})> libraries;
}

/// 解压校验后的待导入数据包及变更预览统计。
class PreparedFullBackup {
  const PreparedFullBackup({
    required this.sourcePath,
    required this.manifest,
    required this.learningEntities,
    required this.chatSessions,
    required this.chatMessages,
    required this.hiddenSessionIds,
    required this.readingPositions,
    required this.sanitizedSettings,
    required this.extractedLibraries,
  });

  final String sourcePath;
  final FullBackupManifest manifest;
  final Map<String, List<Map<String, Object?>>> learningEntities;
  final List<Map<String, Object?>> chatSessions;
  final List<Map<String, Object?>> chatMessages;
  final List<String> hiddenSessionIds;
  final List<Map<String, Object?>> readingPositions;
  final Map<String, dynamic>? sanitizedSettings;

  /// 已在 `packageStorageDir` 下完成校验并原子落盘的知识库目录。
  final List<({String root, String libraryId, String name})> extractedLibraries;
}

/// 针对当前本机数据库的干跑对比预览。
class FullBackupDiffPreview {
  const FullBackupDiffPreview({
    required this.learningInsertCount,
    required this.learningUpdateCount,
    required this.learningUnchangedCount,
    required this.chatSessionNewCount,
    required this.chatMessageNewCount,
    required this.readingPositionApplyCount,
    required this.libraryCount,
    required this.hasSettings,
  });

  final int learningInsertCount;
  final int learningUpdateCount;
  final int learningUnchangedCount;
  final int chatSessionNewCount;
  final int chatMessageNewCount;
  final int readingPositionApplyCount;
  final int libraryCount;
  final bool hasSettings;
}

/// 导入执行结果统计。
class FullBackupApplyResult {
  const FullBackupApplyResult({
    required this.learningInserted,
    required this.learningUpdated,
    required this.chatMessagesAdded,
    required this.readingPositionsApplied,
    required this.librariesImported,
    required this.importedRoots,
    required this.replacedManagedRoots,
    required this.updatedSettings,
  });

  final int learningInserted;
  final int learningUpdated;
  final int chatMessagesAdded;
  final int readingPositionsApplied;
  final int librariesImported;
  final List<String> importedRoots;
  final List<String> replacedManagedRoots;
  final AppSettings? updatedSettings;
}

/// 全量跨平台备份包（`.flstudy.zip`）：流式打包、安全解包、跨平台路径还原与智能增量合并。
class FullBackupPackage {
  static const suffix = '.flstudy.zip';
  static const descriptorFile = 'flstudy-backup.json';
  static const formatId = 'flstudy.backup/1';
  static const learningFile = 'learning.json';
  static const documentsFile = 'documents_activity.json';
  static const settingsFile = 'settings.json';
  static const librariesPrefix = 'libraries';

  static const _maxTotalBytes = 8 * 1024 * 1024 * 1024; // 8 GB
  static const _maxEntries = 150000;
  static const _maxControlJsonBytes = 256 * 1024 * 1024; // 256 MB
  static const _ignoredNames = {
    '.flstudy-recovery',
    '.git',
    '.hg',
    '.svn',
    '.ds_store',
    'thumbs.db',
    'desktop.ini',
  };

  static final _forbiddenSegment = RegExp(r'[\x00-\x1f<>:"\\|?*]');
  static final _reservedWinName = RegExp(
    r'^(CON|PRN|AUX|NUL|(?:COM|LPT)[1-9¹²³])$',
    caseSensitive: false,
  );
  static final _secretKeyPattern = RegExp(
    r'(api[_-]?key|secret|token|password|passwd|credential|authorization)',
    caseSensitive: false,
  );

  /// 生成建议的备份压缩包文件名。
  static String suggestedFileName({DateTime? now}) {
    final t = (now ?? DateTime.now()).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp =
        '${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}';
    return 'Flstudy-backup-$stamp$suffix';
  }

  /// 剥离 `Library.key` 中可能附带的 `@root` 本机路径后缀，保留跨平台稳定的 `libId`。
  static String stripLibraryRootSuffix(String libKey) {
    final at = libKey.indexOf('@');
    return at > 0 ? libKey.substring(0, at) : libKey;
  }

  /// 白名单提取并脱敏跨平台偏好设置（严禁包含任何凭据或本机绝对路径）。
  static Map<String, dynamic> sanitizeSettingsForExport(AppSettings settings) {
    final raw = settings.toJson();
    final out = <String, dynamic>{
      'schemaVersion': AppSettings.currentSchema,
    };

    if (raw['appearance'] is Map) {
      out['appearance'] = _stripSensitiveMap(
        Map<String, dynamic>.from(raw['appearance'] as Map),
      );
    }
    if (raw['reading'] is Map) {
      out['reading'] = _stripSensitiveMap(
        Map<String, dynamic>.from(raw['reading'] as Map),
      );
    }
    if (raw['sidebar'] is Map) {
      out['sidebar'] = _stripSensitiveMap(
        Map<String, dynamic>.from(raw['sidebar'] as Map),
      );
    }
    if (raw['window'] is Map) {
      final w = Map<String, dynamic>.from(raw['window'] as Map)
        ..remove('launchAtStartup');
      out['window'] = _stripSensitiveMap(w);
    }
    if (raw['search'] is Map) {
      final s = Map<String, dynamic>.from(raw['search'] as Map)
        ..remove('rgPath');
      out['search'] = _stripSensitiveMap(s);
    }
    if (raw['ai'] is Map) {
      out['ai'] = _stripSensitiveMap(
        Map<String, dynamic>.from(raw['ai'] as Map),
      );
    }
    if (raw['update'] is Map) {
      final u = Map<String, dynamic>.from(raw['update'] as Map)
        ..remove('lastCheckedAt');
      out['update'] = _stripSensitiveMap(u);
    }
    return out;
  }

  static Map<String, dynamic> _stripSensitiveMap(Map<String, dynamic> input) {
    final clean = <String, dynamic>{};
    for (final entry in input.entries) {
      if (_secretKeyPattern.hasMatch(entry.key)) continue;
      final val = entry.value;
      if (val is Map) {
        clean[entry.key] = _stripSensitiveMap(Map<String, dynamic>.from(val));
      } else if (val is List) {
        clean[entry.key] = [
          for (final item in val)
            if (item is Map)
              _stripSensitiveMap(Map<String, dynamic>.from(item))
            else
              item,
        ];
      } else {
        clean[entry.key] = val;
      }
    }
    return clean;
  }

  /// 将备份包中的跨端设置安全合并到本机当前 [AppSettings]，保留本机 `libraryRoots`、`rgPath` 等路径配置。
  static AppSettings mergeImportedSettings(
    AppSettings current,
    Map<String, dynamic> importedSanitized,
  ) {
    final clean = _stripSensitiveMap(importedSanitized)
      ..remove('libraryRoots')
      ..remove('oobeCompleted');
    if (clean['search'] is Map) {
      (clean['search'] as Map).remove('rgPath');
    }
    if (clean['window'] is Map) {
      (clean['window'] as Map).remove('launchAtStartup');
    }
    final mergedJson = _deepMergeMap(current.toJson(), clean);
    return AppSettings.fromJson(mergedJson);
  }

  static Map<String, dynamic> _deepMergeMap(
    Map<String, dynamic> base,
    Map<String, dynamic> patch,
  ) {
    final out = Map<String, dynamic>.from(base);
    for (final e in patch.entries) {
      final bVal = out[e.key];
      final pVal = e.value;
      if (bVal is Map && pVal is Map) {
        out[e.key] = _deepMergeMap(
          Map<String, dynamic>.from(bVal),
          Map<String, dynamic>.from(pVal),
        );
      } else {
        out[e.key] = pVal;
      }
    }
    return out;
  }

  /// 在主 Isolate 快速提取数据库与设置一致性快照。
  static FullBackupSnapshot captureSnapshot({
    required LearningDatabase learningDb,
    required AppDatabase docDb,
    required AppSettings settings,
    required List<Library> libraries,
    LibraryDocumentResolver? documentResolver,
    DateTime? now,
    String? platformOverride,
  }) {
    try {
      docDb.checkpoint();
    } catch (_) {}
    try {
      learningDb.db.execute('PRAGMA wal_checkpoint(PASSIVE);');
    } catch (_) {}

    final learningEntities = <String, List<Map<String, Object?>>>{};
    learningDb.transaction(() {
      for (final entity in kSyncEntities) {
        final rs = learningDb.db.select('SELECT * FROM ${entity.name}');
        final rows = <Map<String, Object?>>[];
        for (final r in rs) {
          rows.add({
            'id': r['id'],
            'deleted': (r['deleted'] as num?)?.toInt() ?? 0,
            'updated_at': (r['updated_at'] as num?)?.toInt() ?? 0,
            for (final col in entity.columns) col: r[col],
          });
        }
        learningEntities[entity.name] = rows;
      }
    });

    final chatSessions = <Map<String, Object?>>[];
    final chatMessages = <Map<String, Object?>>[];
    final hiddenIds = <String>[];
    final positionsByKey = <String, Map<String, Object?>>{};

    docDb.transaction(() {
      final history = ChatHistoryRepo(docDb, documentResolver: documentResolver);
      for (final s in history.listSessions()) {
        chatSessions.add({
          'id': s.id,
          'title': s.title,
          'scope': {
            'libId': s.scope.libId == null
                ? null
                : stripLibraryRootSuffix(s.scope.libId!),
            'versionId': s.scope.versionId,
            'all': s.scope.all,
          },
          'created_at': s.createdAt,
          'updated_at': s.updatedAt,
        });
        for (final m in history.loadMessages(s.id)) {
          final stableId = (m.stableId != null && m.stableId!.isNotEmpty)
              ? m.stableId!
              : _deterministicMessageStableId(
                  s.id,
                  m.role,
                  m.createdAt,
                  m.content,
                );
          chatMessages.add({
            'stable_id': stableId,
            'session_id': s.id,
            'role': m.role,
            'content': m.content,
            'reasoning': m.reasoning,
            'created_at': m.createdAt,
            'citations': [
              for (final c in m.citations) _portableCitationJson(c),
            ],
          });
        }
      }

      for (final r in docDb.db.select(
        'SELECT id FROM library_activity_hidden_session',
      )) {
        final id = r['id'];
        if (id is String && id.isNotEmpty) hiddenIds.add(id);
      }

      for (final r in docDb.db.select('SELECT * FROM reading_position')) {
        final rawLib = r['lib_id'];
        final ver = r['version_id'];
        final page = r['page_path'];
        if (rawLib is! String || ver is! String || page is! String) continue;
        final libId = stripLibraryRootSuffix(rawLib);
        final updatedAt = (r['updated_at'] as num?)?.toInt() ?? 0;
        final key = '$libId\u0000$ver\u0000$page';
        final prev = positionsByKey[key];
        if (prev == null || ((prev['updated_at'] as int? ?? 0) < updatedAt)) {
          positionsByKey[key] = {
            'lib_id': libId,
            'version_id': ver,
            'page_path': page,
            'anchor': r['anchor'] as String?,
            'offset_ratio': (r['offset_ratio'] as num?)?.toDouble() ?? 0.0,
            'updated_at': updatedAt,
          };
        }
      }

      if (documentResolver != null) {
        for (final r in docDb.db.select(
          'SELECT * FROM library_reading_position',
        )) {
          final libraryId = r['library_id'] as String?;
          final documentId = r['document_id'] as String?;
          if (libraryId == null || documentId == null) continue;
          final loc = documentResolver.locate((
            libraryId: libraryId,
            documentId: documentId,
          ));
          if (loc == null) continue;
          final libId = stripLibraryRootSuffix(loc.libKey);
          final updatedAt = (r['updated_at'] as num?)?.toInt() ?? 0;
          final key = '$libId\u0000${loc.versionId}\u0000${loc.page}';
          final prev = positionsByKey[key];
          if (prev == null || ((prev['updated_at'] as int? ?? 0) < updatedAt)) {
            positionsByKey[key] = {
              'lib_id': libId,
              'version_id': loc.versionId,
              'page_path': loc.page,
              'anchor': r['anchor'] as String?,
              'offset_ratio': (r['offset_ratio'] as num?)?.toDouble() ?? 0.0,
              'updated_at': updatedAt,
            };
          }
        }
      }
    });

    final seenDirs = <String>{};
    final libEntries = <({String id, String name, String dir})>[];
    for (final lib in libraries) {
      final norm = p.normalize(p.absolute(lib.dir));
      if (!Directory(norm).existsSync()) continue;
      if (seenDirs.add(norm.toLowerCase())) {
        libEntries.add((id: lib.id, name: lib.name, dir: norm));
      }
    }

    return FullBackupSnapshot(
      exportedAtMs: (now ?? DateTime.now()).millisecondsSinceEpoch,
      platform: platformOverride ?? Platform.operatingSystem,
      appVersion: AppInfo.version,
      learningEntities: learningEntities,
      chatSessions: chatSessions,
      chatMessages: chatMessages,
      hiddenSessionIds: hiddenIds,
      readingPositions: positionsByKey.values.toList(),
      sanitizedSettings: sanitizeSettingsForExport(settings),
      libraries: libEntries,
    );
  }

  static Map<String, dynamic> _portableCitationJson(ChatCitation c) {
    final json = c.toJson(includeLocalPath: true);
    json['libId'] = stripLibraryRootSuffix(c.libKey);
    return json;
  }

  static String _deterministicMessageStableId(
    String sessionId,
    String role,
    int createdAt,
    String content,
  ) =>
      sha256
          .convert(utf8.encode(jsonEncode([sessionId, role, createdAt, content])))
          .toString();

  /// 在后台 Isolate 中将快照与全部知识库流式打包为单个 `.flstudy.zip`。
  static Future<FullBackupManifest> exportToFile(
    FullBackupSnapshot snapshot,
    String destinationPath,
  ) =>
      Isolate.run(() => _exportSync(snapshot, destinationPath));

  static FullBackupManifest _exportSync(
    FullBackupSnapshot snapshot,
    String destinationPath,
  ) {
    final target = File(destinationPath);
    target.parent.createSync(recursive: true);
    final destParentCanonical = target.parent.resolveSymbolicLinksSync();

    final collectedLibs =
        <
          ({
            BackupLibraryDescriptor descriptor,
            Map<String, FileSystemEntity> entries,
          })
        >[];
    var totalEntries = 4; // 4 个顶层 JSON 控制文件
    var totalBytes = 0;

    for (var i = 0; i < snapshot.libraries.length; i++) {
      final lib = snapshot.libraries[i];
      final dir = Directory(lib.dir);
      if (!dir.existsSync()) continue;
      final libCanonical = dir.resolveSymbolicLinksSync();
      if (p.equals(libCanonical, destParentCanonical) ||
          p.isWithin(libCanonical, destParentCanonical)) {
        throw FormatException('请选择知识库目录「${lib.name}」以外的位置保存备份包');
      }
      final rawFolder = _sanitizeFolderName(p.basename(dir.path), fallback: 'lib_$i');
      final archivePrefix = '$librariesPrefix/${i.toString().padLeft(3, '0')}_$rawFolder';
      final entries = <String, FileSystemEntity>{};
      final collisionPaths = <String, String>{};
      var libFiles = 0;
      var libBytes = 0;

      void walk(Directory current) {
        final children = current.listSync(followLinks: false)
          ..sort((a, b) => a.path.compareTo(b.path));
        for (final child in children) {
          final baseName = p.basename(child.path);
          if (_ignoredNames.contains(baseName.toLowerCase()) || child is Link) {
            continue;
          }
          _checkSegment(baseName);
          final rel = p.split(p.relative(child.path, from: dir.path)).join('/');
          _recordPath(collisionPaths, rel, isFile: child is File);
          entries[rel] = child;
          totalEntries++;
          if (child is File) {
            final len = child.lengthSync();
            libFiles++;
            libBytes += len;
            totalBytes += len;
          }
          if (totalEntries > _maxEntries || totalBytes > _maxTotalBytes) {
            throw const FormatException('备份数据超过压缩包上限（8 GB / 15 万个条目）');
          }
          if (child is Directory) walk(child);
        }
      }

      walk(dir);
      if (libFiles == 0) continue;
      collectedLibs.add((
        descriptor: BackupLibraryDescriptor(
          archivePrefix: archivePrefix,
          folder: rawFolder,
          libraryId: lib.id,
          name: lib.name,
          fileCount: libFiles,
          totalBytes: libBytes,
        ),
        entries: entries,
      ));
    }

    var learningTotal = 0;
    for (final list in snapshot.learningEntities.values) {
      learningTotal += list.where((r) => (r['deleted'] as num? ?? 0) == 0).length;
    }

    final manifest = FullBackupManifest(
      format: formatId,
      appVersion: snapshot.appVersion,
      platform: snapshot.platform,
      exportedAtMs: snapshot.exportedAtMs,
      learningRecordCount: learningTotal,
      chatSessionCount: snapshot.chatSessions.length,
      chatMessageCount: snapshot.chatMessages.length,
      readingPositionCount: snapshot.readingPositions.length,
      libraries: [for (final c in collectedLibs) c.descriptor],
      hasSettings: snapshot.sanitizedSettings.isNotEmpty,
    );

    final learningJson = jsonEncode({
      'schemaVersion': LearningDatabase.schemaVersion,
      'entities': snapshot.learningEntities,
    });
    final documentsJson = jsonEncode({
      'schemaVersion': AppDatabase.schemaVersion,
      'sessions': snapshot.chatSessions,
      'messages': snapshot.chatMessages,
      'hiddenSessions': snapshot.hiddenSessionIds,
      'readingPositions': snapshot.readingPositions,
    });
    final settingsJson = jsonEncode(snapshot.sanitizedSettings);

    final staging = target.parent.createTempSync('.flstudy-backup-');
    try {
      final tempZip = File(p.join(staging.path, 'backup.zip'));
      final out = OutputFileStream(tempZip.path);
      try {
        final encoder = ZipEncoder(streamed: true)..startEncode(out);
        encoder.add(
          ArchiveFile.string(descriptorFile, jsonEncode(manifest.toJson())),
        );
        encoder.add(ArchiveFile.string(learningFile, learningJson));
        encoder.add(ArchiveFile.string(documentsFile, documentsJson));
        encoder.add(ArchiveFile.string(settingsFile, settingsJson));

        for (final lib in collectedLibs) {
          final prefix = lib.descriptor.archivePrefix;
          for (final MapEntry(key: rel, value: entity) in lib.entries.entries) {
            final zipPath = '$prefix/$rel';
            if (entity is Directory) {
              encoder.add(ArchiveFile.directory(zipPath));
            } else if (entity is File) {
              final input = InputFileStream(entity.path);
              try {
                encoder.add(
                  ArchiveFile.stream(zipPath, input)
                    ..lastModTime =
                        entity.lastModifiedSync().millisecondsSinceEpoch ~/ 1000,
                );
              } finally {
                input.closeSync();
              }
            }
          }
        }
        encoder.endEncode();
      } finally {
        out.closeSync();
      }
      if (target.existsSync()) {
        target.deleteSync();
      }
      tempZip.renameSync(target.path);
    } finally {
      if (staging.existsSync()) {
        staging.deleteSync(recursive: true);
      }
    }
    return manifest;
  }

  /// 在后台 Isolate 中校验备份包、解析结构并将包内知识库按内容哈希解压到 `packageStorageDir`。
  static Future<PreparedFullBackup> prepareImport(
    String sourceZipPath,
    String packageStorageDir,
  ) =>
      Isolate.run(() => _prepareImportSync(sourceZipPath, packageStorageDir));

  static PreparedFullBackup _prepareImportSync(
    String sourceZipPath,
    String packageStorageDir,
  ) {
    final file = File(sourceZipPath);
    if (!file.existsSync()) {
      throw const FormatException('找不到所选备份文件');
    }
    if (file.lengthSync() > _maxTotalBytes + (128 << 20)) {
      throw const FormatException('备份文件超过大小限制');
    }

    final input = InputFileStream(sourceZipPath);
    try {
      final files = <String, ZipFile?>{};
      final collisionPaths = <String, String>{};
      var totalUncompressed = 0;

      for (final header in ZipDirectory().headers(input, verify: true)) {
        final entry = header.file!
          ..verify = true
          ..throwOnError = true;
        final mode = (header.externalFileAttributes >> 16) & 0xf000;
        if ((mode != 0 && mode != 0x4000 && mode != 0x8000) ||
            (entry.flags & 1) != 0 ||
            (header.compressionMethod != 0 && header.compressionMethod != 8)) {
          throw const FormatException('备份包包含不支持或已加密的文件条目');
        }
        final isDirectory =
            entry.filename.endsWith('/') ||
            mode == 0x4000 ||
            (header.versionMadeBy >> 8 == 0 &&
                (header.externalFileAttributes & 0x10) != 0);
        final rawName = entry.filename.replaceAll('\\', '/');
        final cleanName = rawName.endsWith('/')
            ? rawName.substring(0, rawName.length - 1)
            : rawName;
        if (cleanName.isEmpty) continue;
        final segments = cleanName.split('/');
        if (segments.first == '__MACOSX' ||
            _ignoredNames.contains(segments.last.toLowerCase())) {
          continue;
        }
        _recordPath(collisionPaths, cleanName, isFile: !isDirectory);
        if (files.containsKey(cleanName)) {
          throw FormatException('备份包内存在重复路径：$cleanName');
        }
        final size = entry.uncompressedSize;
        if (size < 0 ||
            size > _maxTotalBytes - totalUncompressed ||
            files.length >= _maxEntries) {
          throw const FormatException('备份包解压大小或条目数超出安全限制');
        }
        totalUncompressed += size;
        files[cleanName] = isDirectory ? null : entry;
      }

      final manifestEntry = files[descriptorFile];
      if (manifestEntry == null) {
        throw const FormatException('该压缩包不是 Flstudy 全量备份包（缺少 flstudy-backup.json）');
      }
      final manifestMap = _decodeJsonEntry(manifestEntry, maxBytes: 1024 * 1024);
      final manifest = FullBackupManifest.fromJson(manifestMap);
      if (manifest.format != formatId) {
        throw FormatException('不支持的备份包格式版本：${manifest.format}');
      }

      final learningEntry = files[learningFile];
      final learningMap = learningEntry == null
          ? const <String, dynamic>{}
          : _decodeJsonEntry(learningEntry, maxBytes: _maxControlJsonBytes);
      final rawEntities = learningMap['entities'];
      final learningEntities = <String, List<Map<String, Object?>>>{};
      if (rawEntities is Map) {
        for (final e in rawEntities.entries) {
          final name = e.key.toString();
          if (!kSyncEntityByName.containsKey(name)) continue;
          final list = e.value;
          if (list is List) {
            learningEntities[name] = [
              for (final item in list)
                if (item is Map)
                  Map<String, Object?>.from(item)
                else
                  throw FormatException('学习记录格式错误：$name'),
            ];
          }
        }
      }

      final docsEntry = files[documentsFile];
      final docsMap = docsEntry == null
          ? const <String, dynamic>{}
          : _decodeJsonEntry(docsEntry, maxBytes: _maxControlJsonBytes);
      final chatSessions = <Map<String, Object?>>[
        for (final item in (docsMap['sessions'] as List? ?? const []))
          if (item is Map) Map<String, Object?>.from(item),
      ];
      final chatMessages = <Map<String, Object?>>[
        for (final item in (docsMap['messages'] as List? ?? const []))
          if (item is Map) Map<String, Object?>.from(item),
      ];
      final hiddenSessionIds = <String>[
        for (final item in (docsMap['hiddenSessions'] as List? ?? const []))
          if (item is String && item.isNotEmpty) item,
      ];
      final readingPositions = <Map<String, Object?>>[
        for (final item in (docsMap['readingPositions'] as List? ?? const []))
          if (item is Map) Map<String, Object?>.from(item),
      ];

      Map<String, dynamic>? sanitizedSettings;
      final settingsEntry = files[settingsFile];
      if (settingsEntry != null) {
        final decoded = _decodeJsonEntry(settingsEntry, maxBytes: 4 * 1024 * 1024);
        sanitizedSettings = _stripSensitiveMap(decoded);
      }

      // 按知识库描述符提取并内容寻址落盘，天然去重
      final storageDir = Directory(packageStorageDir)..createSync(recursive: true);
      final extractedLibs = <({String root, String libraryId, String name})>[];

      for (final libDesc in manifest.libraries) {
        final prefix = libDesc.archivePrefix.endsWith('/')
            ? libDesc.archivePrefix
            : '${libDesc.archivePrefix}/';
        if (!prefix.startsWith('$librariesPrefix/')) {
          throw FormatException('备份包知识库路径非法：${libDesc.archivePrefix}');
        }
        final folder = _sanitizeFolderName(libDesc.folder, fallback: 'library');
        _checkSegment(folder, libraryFolder: true);

        final libEntries = <MapEntry<String, ZipFile?>>[];
        for (final entry in files.entries) {
          if (entry.key.startsWith(prefix)) {
            final rel = entry.key.substring(prefix.length);
            if (rel.isNotEmpty) {
              libEntries.add(MapEntry(rel, entry.value));
            }
          }
        }
        if (libEntries.isEmpty) continue;
        libEntries.sort((a, b) => a.key.compareTo(b.key));

        final staging = storageDir.createTempSync('.backup-lib-');
        try {
          final stagingLibDir = Directory(p.join(staging.path, folder))
            ..createSync(recursive: true);
          final contentHashOut = _DigestSink();
          final hasher = sha256.startChunkedConversion(contentHashOut);
          hasher.add(utf8.encode('folder:$folder\n'));

          for (final MapEntry(key: rel, value: zipEntry) in libEntries) {
            final destPath = p.joinAll([stagingLibDir.path, ...rel.split('/')]);
            if (zipEntry == null) {
              Directory(destPath).createSync(recursive: true);
            } else {
              File(destPath).createSync(recursive: true, exclusive: true);
              final out = OutputFileStream(destPath);
              try {
                zipEntry.decompress(out);
              } finally {
                out.closeSync();
              }
              hasher.add(utf8.encode('file:$rel:'));
              hasher.add(File(destPath).readAsBytesSync());
              hasher.add(const [0]);
            }
          }
          hasher.close();
          final digestHex = contentHashOut.value.toString();

          final loaded = LibraryScanner.loadLibrary(
            stagingLibDir.path,
            staging.path,
            eagerPageMetas: false,
          );
          if (loaded == null) {
            throw FormatException('备份包中的知识库「${libDesc.name}」不是有效的 Markdown 文档库');
          }

          final finalRoot = p.join(storageDir.path, 'bk-$digestHex');
          final existingLibDir = Directory(p.join(finalRoot, folder));
          if (!existingLibDir.existsSync()) {
            try {
              staging.renameSync(finalRoot);
            } on FileSystemException {
              if (!existingLibDir.existsSync()) rethrow;
            }
          }
          extractedLibs.add((
            root: finalRoot,
            libraryId: loaded.id,
            name: loaded.name,
          ));
        } finally {
          if (staging.existsSync()) {
            staging.deleteSync(recursive: true);
          }
        }
      }

      return PreparedFullBackup(
        sourcePath: sourceZipPath,
        manifest: manifest,
        learningEntities: learningEntities,
        chatSessions: chatSessions,
        chatMessages: chatMessages,
        hiddenSessionIds: hiddenSessionIds,
        readingPositions: readingPositions,
        sanitizedSettings: sanitizedSettings,
        extractedLibraries: extractedLibs,
      );
    } on ArchiveException {
      throw const FormatException('备份压缩包已损坏或无法解压');
    } finally {
      input.closeSync();
    }
  }

  static Map<String, dynamic> _decodeJsonEntry(
    ZipFile entry, {
    required int maxBytes,
  }) {
    if (entry.uncompressedSize > maxBytes) {
      throw FormatException('备份包元数据文件超出大小上限：${entry.filename}');
    }
    final bytes = entry.getStream().toUint8List();
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is! Map) {
      throw FormatException('备份包元数据格式错误：${entry.filename}');
    }
    return Map<String, dynamic>.from(decoded);
  }

  /// 计算将 [prepared] 以指定 [mode] 合并进当前数据库时的干跑变更预览（不写库）。
  static FullBackupDiffPreview previewDiff({
    required PreparedFullBackup prepared,
    required LearningDatabase learningDb,
    required AppDatabase docDb,
    required BackupMergeMode mode,
  }) {
    var learnInsert = 0;
    var learnUpdate = 0;
    var learnUnchanged = 0;

    for (final entity in kSyncEntities) {
      final incomingRows = prepared.learningEntities[entity.name];
      if (incomingRows == null || incomingRows.isEmpty) continue;
      for (final rawRow in incomingRows) {
        final id = rawRow['id'];
        if (id is! String || id.isEmpty) continue;
        final action = _evaluateLearningRowAction(
          learningDb,
          entity,
          id,
          rawRow,
          mode,
        );
        switch (action) {
          case _RowAction.insert:
            learnInsert++;
          case _RowAction.update:
          case _RowAction.delete:
            learnUpdate++;
          case _RowAction.skip:
            learnUnchanged++;
        }
      }
    }

    final hiddenLocal = {
      for (final r in docDb.db.select(
        'SELECT id FROM library_activity_hidden_session',
      ))
        if (r['id'] is String) r['id'] as String,
    };
    final hiddenIncoming = prepared.hiddenSessionIds.toSet();

    var newSessions = 0;
    for (final s in prepared.chatSessions) {
      final id = s['id'];
      if (id is! String || id.isEmpty) continue;
      if (mode == BackupMergeMode.smartMerge && hiddenLocal.contains(id)) {
        continue;
      }
      if (hiddenIncoming.contains(id)) continue;
      final exists = docDb.db
          .select('SELECT 1 FROM chat_session WHERE id=?', [id])
          .isNotEmpty;
      if (!exists) newSessions++;
    }

    var newMessages = 0;
    for (final m in prepared.chatMessages) {
      final sessionId = m['session_id'];
      final role = m['role'];
      if (sessionId is! String ||
          (role != 'user' && role != 'assistant')) {
        continue;
      }
      if (mode == BackupMergeMode.smartMerge &&
          hiddenLocal.contains(sessionId)) {
        continue;
      }
      if (hiddenIncoming.contains(sessionId)) continue;
      final stableId = (m['stable_id'] is String &&
              (m['stable_id'] as String).isNotEmpty)
          ? m['stable_id'] as String
          : _deterministicMessageStableId(
              sessionId,
              role as String,
              (m['created_at'] as num?)?.toInt() ?? 0,
              m['content'] as String? ?? '',
            );
      final exists = docDb.db
          .select('SELECT 1 FROM chat_message WHERE stable_id=?', [stableId])
          .isNotEmpty;
      if (!exists) newMessages++;
    }

    var posApply = 0;
    for (final pos in prepared.readingPositions) {
      final libId = pos['lib_id'];
      final ver = pos['version_id'];
      final page = pos['page_path'];
      if (libId is! String || ver is! String || page is! String) continue;
      final incomingAt = (pos['updated_at'] as num?)?.toInt() ?? 0;
      final rs = docDb.db.select(
        'SELECT updated_at, anchor, offset_ratio FROM reading_position '
        'WHERE lib_id=? AND version_id=? AND page_path=?',
        [libId, ver, page],
      );
      if (rs.isEmpty) {
        posApply++;
      } else {
        final localAt = (rs.first['updated_at'] as num?)?.toInt() ?? 0;
        final sameAnchor = rs.first['anchor'] == pos['anchor'];
        final localRatio = (rs.first['offset_ratio'] as num?)?.toDouble() ?? 0;
        final inRatio = (pos['offset_ratio'] as num?)?.toDouble() ?? 0;
        final samePos = sameAnchor && (localRatio - inRatio).abs() < 1e-6;
        if (!samePos &&
            (mode == BackupMergeMode.overwrite || incomingAt > localAt)) {
          posApply++;
        }
      }
    }

    return FullBackupDiffPreview(
      learningInsertCount: learnInsert,
      learningUpdateCount: learnUpdate,
      learningUnchangedCount: learnUnchanged,
      chatSessionNewCount: newSessions,
      chatMessageNewCount: newMessages,
      readingPositionApplyCount: posApply,
      libraryCount: prepared.extractedLibraries.length,
      hasSettings:
          prepared.sanitizedSettings != null &&
          prepared.sanitizedSettings!.isNotEmpty,
    );
  }

  /// 将准备好的备份包事务性合并/写入本机数据库，并计算新知识库根路径与更新后的设置。
  static FullBackupApplyResult applyImport({
    required PreparedFullBackup prepared,
    required LearningDatabase learningDb,
    required AppDatabase docDb,
    required AppSettings currentSettings,
    required List<Library> existingLibraries,
    required String packageStorageDir,
    required BackupMergeMode mode,
    required bool applySettings,
    LibraryDocumentResolver? documentResolver,
  }) {
    var learnInserted = 0;
    var learnUpdated = 0;

    learningDb.transaction(() {
      for (final entity in kSyncEntities) {
        final incomingRows = prepared.learningEntities[entity.name];
        if (incomingRows == null || incomingRows.isEmpty) continue;
        for (final rawRow in incomingRows) {
          final id = rawRow['id'];
          if (id is! String || id.isEmpty) continue;
          final action = _evaluateLearningRowAction(
            learningDb,
            entity,
            id,
            rawRow,
            mode,
          );
          if (action == _RowAction.skip) continue;

          final incomingAt = (rawRow['updated_at'] as num?)?.toInt() ?? 0;
          if (action == _RowAction.delete) {
            learningDb.deleteRecord(entity.name, id);
            if (incomingAt > 0) {
              learningDb.db.execute(
                'UPDATE ${entity.name} SET updated_at=? WHERE id=?',
                [incomingAt, id],
              );
            }
            learnUpdated++;
          } else {
            final cleanPayload = <String, Object?>{
              'id': id,
              for (final col in entity.columns) col: rawRow[col],
            };
            learningDb.upsertRecord(entity.name, cleanPayload);
            if (incomingAt > 0) {
              learningDb.db.execute(
                'UPDATE ${entity.name} SET updated_at=? WHERE id=?',
                [incomingAt, id],
              );
            }
            if (action == _RowAction.insert) {
              learnInserted++;
            } else {
              learnUpdated++;
            }
          }
        }
      }
    });

    // 构建已知 libId -> 本机 libKey 的映射（包含已有库与本次新导入库）
    final libKeyById = <String, String>{
      for (final l in existingLibraries) l.id: l.key,
      for (final ext in prepared.extractedLibraries)
        ext.libraryId: libKeyByIdLookupFallback(existingLibraries, ext.libraryId),
    };

    var chatMessagesAdded = 0;
    var readingPositionsApplied = 0;

    docDb.transaction(() {
      final chatRepo = ChatHistoryRepo(docDb, documentResolver: documentResolver);
      final activity = LibraryActivity(docDb);
      final hiddenLocal = {
        for (final r in docDb.db.select(
          'SELECT id FROM library_activity_hidden_session',
        ))
          if (r['id'] is String) r['id'] as String,
      };
      final hiddenIncoming = prepared.hiddenSessionIds.toSet();

      for (final hiddenId in hiddenIncoming) {
        final existsLocally = docDb.db
            .select('SELECT 1 FROM chat_session WHERE id=?', [hiddenId])
            .isNotEmpty;
        if (mode == BackupMergeMode.overwrite || !existsLocally) {
          chatRepo.deleteSession(hiddenId);
          hiddenLocal.add(hiddenId);
        }
      }

      for (final s in prepared.chatSessions) {
        final id = s['id'];
        if (id is! String || id.isEmpty) continue;
        if (hiddenLocal.contains(id) && mode == BackupMergeMode.smartMerge) {
          continue;
        }
        if (hiddenIncoming.contains(id)) continue;
        if (mode == BackupMergeMode.overwrite && hiddenLocal.remove(id)) {
          docDb.db.execute(
            'DELETE FROM library_activity_hidden_session WHERE id=?',
            [id],
          );
        }

        final title = s['title'] as String? ?? '新对话';
        final rawScope = s['scope'];
        final scopeMap = rawScope is Map
            ? Map<String, dynamic>.from(rawScope)
            : const <String, dynamic>{};
        final rawScopeLib = scopeMap['libId'] as String?;
        final resolvedScopeLib = rawScopeLib == null
            ? null
            : (libKeyById[stripLibraryRootSuffix(rawScopeLib)] ?? rawScopeLib);
        final scope = ChatScope(
          libId: resolvedScopeLib,
          versionId: scopeMap['versionId'] as String?,
          all: scopeMap['all'] == true,
        );
        final createdAt = (s['created_at'] as num?)?.toInt() ?? 0;
        final updatedAt = (s['updated_at'] as num?)?.toInt() ?? createdAt;

        final existing = docDb.db.select(
          'SELECT updated_at FROM chat_session WHERE id=?',
          [id],
        );
        if (existing.isEmpty) {
          chatRepo.upsertSession(
            ChatSessionModel(
              id: id,
              title: title,
              scope: scope,
              createdAt: createdAt,
              updatedAt: updatedAt,
            ),
          );
        } else {
          final localAt = (existing.first['updated_at'] as num?)?.toInt() ?? 0;
          if (mode == BackupMergeMode.overwrite || updatedAt > localAt) {
            chatRepo.upsertSession(
              ChatSessionModel(
                id: id,
                title: title,
                scope: scope,
                createdAt: createdAt,
                updatedAt: updatedAt,
              ),
            );
          }
        }
      }

      for (final m in prepared.chatMessages) {
        final sessionId = m['session_id'];
        final role = m['role'];
        if (sessionId is! String ||
            sessionId.isEmpty ||
            (role != 'user' && role != 'assistant')) {
          continue;
        }
        if (hiddenLocal.contains(sessionId) ||
            hiddenIncoming.contains(sessionId)) {
          continue;
        }
        final content = m['content'] as String? ?? '';
        final reasoning = m['reasoning'] as String? ?? '';
        final createdAt = (m['created_at'] as num?)?.toInt() ?? 0;
        final stableId = (m['stable_id'] is String &&
                (m['stable_id'] as String).isNotEmpty)
            ? m['stable_id'] as String
            : _deterministicMessageStableId(
                sessionId,
                role as String,
                createdAt,
                content,
              );

        final exists = docDb.db
            .select('SELECT 1 FROM chat_message WHERE stable_id=?', [stableId])
            .isNotEmpty;
        if (exists) continue;

        // 确保所属会话存在
        if (docDb.db
            .select('SELECT 1 FROM chat_session WHERE id=?', [sessionId])
            .isEmpty) {
          chatRepo.upsertSession(
            ChatSessionModel(
              id: sessionId,
              title: '导入对话',
              scope: const ChatScope(all: true),
              createdAt: createdAt,
              updatedAt: createdAt,
            ),
          );
        }

        final citations = <ChatCitation>[];
        for (final rawCit in (m['citations'] as List? ?? const [])) {
          if (rawCit is Map) {
            final map = Map<String, dynamic>.from(rawCit);
            final rawLib = map['libId'] as String? ?? '';
            final cleanLib = stripLibraryRootSuffix(rawLib);
            map['libId'] = libKeyById[cleanLib] ?? cleanLib;
            var cit = ChatCitation.fromJson(map);
            final loc = cit.location(null);
            final docId = loc == null ? null : documentResolver?.identify(loc);
            if (docId != null) {
              cit = ChatCitation.fromJson({
                ...cit.toJson(),
                'library_id': docId.libraryId,
                'document_id': docId.documentId,
              });
            }
            citations.add(cit);
          }
        }

        chatRepo.addMessage(
          ChatMessageModel(
            stableId: stableId,
            sessionId: sessionId,
            role: role as String,
            content: content,
            reasoning: reasoning,
            citations: citations,
            createdAt: createdAt,
          ),
        );
        chatMessagesAdded++;
      }

      for (final pos in prepared.readingPositions) {
        final rawLib = pos['lib_id'];
        final ver = pos['version_id'];
        final page = pos['page_path'];
        if (rawLib is! String || ver is! String || page is! String) continue;
        final cleanLib = stripLibraryRootSuffix(rawLib);
        final targetLibKey = libKeyById[cleanLib] ?? cleanLib;
        final anchor = pos['anchor'] as String?;
        final ratio = ((pos['offset_ratio'] as num?)?.toDouble() ?? 0.0)
            .clamp(0.0, 1.0);
        final updatedAt = (pos['updated_at'] as num?)?.toInt() ?? 0;

        final existing = docDb.db.select(
          'SELECT updated_at, anchor, offset_ratio FROM reading_position '
          'WHERE lib_id=? AND version_id=? AND page_path=?',
          [targetLibKey, ver, page],
        );
        final shouldWrite = existing.isEmpty ||
            (() {
              final localAt = (existing.first['updated_at'] as num?)?.toInt() ?? 0;
              final sameAnchor = existing.first['anchor'] == anchor;
              final localRatio =
                  (existing.first['offset_ratio'] as num?)?.toDouble() ?? 0.0;
              if (sameAnchor && (localRatio - ratio).abs() < 1e-6) return false;
              return mode == BackupMergeMode.overwrite || updatedAt > localAt;
            })();
        if (!shouldWrite) continue;

        docDb.db.execute(
          'INSERT OR REPLACE INTO reading_position VALUES(?,?,?,?,?,?)',
          [targetLibKey, ver, page, anchor, ratio, updatedAt],
        );
        final loc = DocLocation(
          libKey: targetLibKey,
          versionId: ver,
          page: page,
        );
        final docId = documentResolver?.identify(loc);
        if (docId != null) {
          final currentCloudPos = activity.readingPosition(docId);
          if (currentCloudPos == null ||
              mode == BackupMergeMode.overwrite ||
              updatedAt > currentCloudPos.updatedAt) {
            activity.saveReadingPosition(
              location: loc,
              document: docId,
              anchor: anchor,
              ratio: ratio,
              updatedAt: updatedAt,
            );
          }
        }
        readingPositionsApplied++;
      }
    });

    // 梳理知识库挂载根路径：若本机 packageStorageDir 下已有同 libraryId 的旧备份托管副本，自动替换避免重复
    final normStorage = p.normalize(p.absolute(packageStorageDir));
    final importedRoots = <String>[];
    final replacedManagedRoots = <String>[];

    for (final ext in prepared.extractedLibraries) {
      final newNormRoot = p.normalize(p.absolute(ext.root));
      // 若用户本机已挂载某外部非托管目录且其 libraryId 相同、目录存在，检查是否已有托管旧副本需替换
      var alreadyIdenticalMounted = false;
      for (final oldLib in existingLibraries) {
        if (oldLib.id != ext.libraryId) continue;
        final oldNormRoot = p.normalize(p.absolute(oldLib.root));
        if (p.equals(oldNormRoot, newNormRoot)) {
          alreadyIdenticalMounted = true;
          break;
        }
        if (p.isWithin(normStorage, oldNormRoot)) {
          replacedManagedRoots.add(oldLib.root);
        }
      }
      if (!alreadyIdenticalMounted) {
        importedRoots.add(ext.root.replaceAll('\\', '/'));
      }
    }

    var effectiveSettings = applySettings && prepared.sanitizedSettings != null
        ? mergeImportedSettings(currentSettings, prepared.sanitizedSettings!)
        : currentSettings;

    if (importedRoots.isNotEmpty || replacedManagedRoots.isNotEmpty) {
      final replacedNormSet = {
        for (final r in replacedManagedRoots)
          p.normalize(p.absolute(r)).toLowerCase(),
      };
      final nextRoots = <String>[
        for (final r in effectiveSettings.libraryRoots)
          if (!replacedNormSet.contains(
            p.normalize(p.absolute(r)).toLowerCase(),
          ))
            r,
      ];
      for (final nr in importedRoots) {
        final nrNorm = p.normalize(p.absolute(nr)).toLowerCase();
        if (!nextRoots.any(
          (r) => p.normalize(p.absolute(r)).toLowerCase() == nrNorm,
        )) {
          nextRoots.add(nr);
        }
      }
      effectiveSettings = effectiveSettings.copyWith('libraryRoots', nextRoots);
    }

    final settingsChanged =
        jsonEncode(effectiveSettings.toJson()) !=
        jsonEncode(currentSettings.toJson());

    return FullBackupApplyResult(
      learningInserted: learnInserted,
      learningUpdated: learnUpdated,
      chatMessagesAdded: chatMessagesAdded,
      readingPositionsApplied: readingPositionsApplied,
      librariesImported: prepared.extractedLibraries.length,
      importedRoots: importedRoots,
      replacedManagedRoots: replacedManagedRoots,
      updatedSettings: settingsChanged ? effectiveSettings : null,
    );
  }

  static String libKeyByIdLookupFallback(
    List<Library> existingLibraries,
    String libraryId,
  ) {
    for (final l in existingLibraries) {
      if (l.id == libraryId) return l.key;
    }
    return libraryId;
  }

  static _RowAction _evaluateLearningRowAction(
    LearningDatabase db,
    SyncEntity entity,
    String id,
    Map<String, Object?> incoming,
    BackupMergeMode mode,
  ) {
    final incomingDeleted = ((incoming['deleted'] as num?)?.toInt() ?? 0) != 0;
    final incomingAt = (incoming['updated_at'] as num?)?.toInt() ?? 0;

    if (entity.name == 'review_log') {
      final token = incoming['action_token'];
      if (token is String && token.isNotEmpty) {
        final dupToken = db.db
            .select(
              'SELECT 1 FROM review_log WHERE action_token=? LIMIT 1',
              [token],
            )
            .isNotEmpty;
        if (dupToken) return _RowAction.skip;
      }
    }

    final local = db.getRecord(entity.name, id, includeDeleted: true);
    if (local == null) {
      return incomingDeleted ? _RowAction.skip : _RowAction.insert;
    }

    final localDeleted = ((local['deleted'] as num?)?.toInt() ?? 0) != 0;
    if (_isSameBusinessRow(entity, local, localDeleted, incoming, incomingDeleted)) {
      return _RowAction.skip;
    }

    if (entity.name == 'review_log') {
      // 答题历史日志为只追加不可变表，同 ID 已存在则不覆盖
      return _RowAction.skip;
    }

    if (mode == BackupMergeMode.overwrite) {
      if (incomingDeleted) {
        return localDeleted ? _RowAction.skip : _RowAction.delete;
      }
      return _RowAction.update;
    }

    // smartMerge：优先对 review_state 结合累计复习次数单调演进，其余比较 updated_at
    var incomingNewer = false;
    if (entity.name == 'review_state' && !incomingDeleted && !localDeleted) {
      final inReviews = (incoming['total_reviews'] as num?)?.toInt() ?? 0;
      final locReviews = (local['total_reviews'] as num?)?.toInt() ?? 0;
      if (inReviews != locReviews) {
        incomingNewer = inReviews > locReviews;
      } else {
        final inLast = (incoming['last_reviewed_at_ms'] as num?)?.toInt() ?? 0;
        final locLast = (local['last_reviewed_at_ms'] as num?)?.toInt() ?? 0;
        incomingNewer = inLast != locLast
            ? inLast > locLast
            : incomingAt > ((local['updated_at'] as num?)?.toInt() ?? 0);
      }
    } else {
      final localAt = (local['updated_at'] as num?)?.toInt() ?? 0;
      incomingNewer = incomingAt > localAt;
    }

    if (!incomingNewer) return _RowAction.skip;
    if (incomingDeleted) {
      return localDeleted ? _RowAction.skip : _RowAction.delete;
    }
    return _RowAction.update;
  }

  static bool _isSameBusinessRow(
    SyncEntity entity,
    Map<String, Object?> local,
    bool localDeleted,
    Map<String, Object?> incoming,
    bool incomingDeleted,
  ) {
    if (localDeleted != incomingDeleted) return false;
    if (localDeleted && incomingDeleted) return true;
    for (final col in entity.columns) {
      if (!_sameCellValue(local[col], incoming[col])) return false;
    }
    return true;
  }

  static bool _sameCellValue(Object? a, Object? b) {
    final na = _normalizeCell(a);
    final nb = _normalizeCell(b);
    if (na is double && nb is double) {
      return (na - nb).abs() < 1e-9;
    }
    return na == nb;
  }

  static Object? _normalizeCell(Object? v) {
    if (v == null) return null;
    if (v is bool) return v ? 1 : 0;
    if (v is int) return v;
    if (v is double) {
      return v == v.truncateToDouble() ? v.toInt() : v;
    }
    if (v is Map || v is List) return jsonEncode(v);
    return v.toString();
  }

  static String _sanitizeFolderName(String raw, {required String fallback}) {
    var s = raw
        .trim()
        .replaceAll(_forbiddenSegment, '_')
        .replaceAll(RegExp(r'^[\s.]+|[\s.]+$'), '');
    if (s.isEmpty || _reservedWinName.hasMatch(s.split('.').first.trimRight())) {
      s = fallback;
    }
    return s;
  }

  static void _recordPath(
    Map<String, String> paths,
    String path, {
    required bool isFile,
  }) {
    final parts = path.split('/');
    for (final part in parts) {
      _checkSegment(part);
    }
    var current = '';
    for (var i = 0; i < parts.length; i++) {
      current += parts[i];
      final key = current.toLowerCase();
      if (i < parts.length - 1 || !isFile) current += '/';
      if (paths.putIfAbsent(key, () => current) != current) {
        throw FormatException('备份包内存在跨平台大小写冲突路径：$path');
      }
    }
  }

  static void _checkSegment(String name, {bool libraryFolder = false}) {
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.endsWith('.') ||
        name.endsWith(' ') ||
        name.contains('/') ||
        _forbiddenSegment.hasMatch(name) ||
        _reservedWinName.hasMatch(name.split('.').first.trimRight()) ||
        (libraryFolder && name.startsWith('.'))) {
      throw FormatException('备份包包含不兼容的路径段：$name');
    }
  }
}

enum _RowAction { insert, update, delete, skip }

class _DigestSink implements Sink<Digest> {
  late Digest value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
