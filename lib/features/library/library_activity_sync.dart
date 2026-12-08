import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../app/providers.dart';
import '../ai/history/chat_history.dart';
import '../sync/account_scope.dart';
import '../sync/sync_client.dart';
import 'library_activity.dart';
import 'library_controller.dart';
import 'library_sync_store.dart';
import 'models.dart';

LibraryDocumentResolver? resolveManagedDocuments(Ref ref) {
  final space = ref.read(accountSpaceProvider);
  if (space == null || !space.isBound) return null;
  final store = LibrarySyncStore(
    directory: space.directory,
    accountId: space.accountId,
  );
  return LibraryDocumentResolver(
    identify: (loc) {
      final version = ref
          .read(libraryProvider)
          .version(loc.libKey, loc.versionId);
      final local = version == null
          ? null
          : store.documentAt(version.absPath(loc.page));
      return local == null
          ? null
          : (libraryId: local.libraryId, documentId: local.fileId);
    },
    locate: (document) {
      final filename = store.documentPath(
        document.libraryId,
        document.documentId,
      );
      if (filename == null) return null;
      final target = p.normalize(filename);
      for (final library in ref.read(libraryProvider).libraries) {
        if (!p.isWithin(p.normalize(library.dir), target)) continue;
        final versions =
            library.versions
                .where((v) => p.isWithin(p.normalize(v.absDir), target))
                .toList()
              ..sort((a, b) => b.absDir.length.compareTo(a.absDir.length));
        if (versions.isEmpty) continue;
        final version = versions.first;
        return DocLocation(
          libKey: library.key,
          versionId: version.id,
          page: p.split(p.relative(target, from: version.absDir)).join('/'),
        );
      }
      return null;
    },
  );
}

Future<void> syncLibraryActivity(
  Ref ref,
  String url,
  String token,
  bool Function() current,
) async {
  if (!current()) return;
  final db = ref.read(databaseProvider);
  final client = ref.read(syncClientProvider);
  final activity = LibraryActivity(db);
  final chat = ChatHistoryRepo(db);
  const cursorKey = 'library_activity_cursor';
  try {
    while (current()) {
      final operations = activity.pending(limit: 2);
      if (operations.isEmpty) break;
      final result = await client.jsonRequest(
        url,
        'POST',
        '/v1/library/activity/push',
        token: token,
        body: {
          'ops': [for (final op in operations) op.toJson()],
        },
      );
      if (!current()) return;
      final acknowledged = (result['ack'] as List).whereType<String>().toSet();
      if (operations.any((op) => !acknowledged.contains(op.opId))) {
        throw const FormatException('同步确认不完整');
      }
      activity.acknowledge(operations.map((op) => op.opId));
    }
    if (!current()) return;
    final saved = db.db.select('SELECT value FROM schema_meta WHERE key=?', [
      cursorKey,
    ]);
    var cursor = saved.isEmpty ? 0 : int.parse(saved.single['value'] as String);
    while (current()) {
      final result = await client.jsonRequest(
        url,
        'GET',
        '/v1/library/activity/pull?since=$cursor',
        token: token,
      );
      if (!current()) return;
      final next = result['cursor'] as int;
      if (next < cursor || (next == cursor && result['more'] == true)) {
        throw const FormatException('同步游标无效');
      }
      db.transaction(() {
        for (final row in result['changes'] as List) {
          final operation = LibraryActivityOperation.fromJson(
            Map<String, dynamic>.from(row as Map),
          );
          switch (operation.kind) {
            case 'reading_position':
              activity.applyReadingPosition(operation);
            case 'chat_message':
              chat.applyRemoteMessage(operation);
          }
        }
        db.db.execute(
          'INSERT OR REPLACE INTO schema_meta(key,value) VALUES (?,?)',
          [cursorKey, '$next'],
        );
      });
      cursor = next;
      if (result['more'] != true) return;
    }
  } on SyncApiException catch (error) {
    // 老服务仍支持学习记录和知识库文件，同步队列等服务升级后上传。
    if (error.statusCode != 404) rethrow;
  }
}
