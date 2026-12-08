import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../../core/database.dart';
import '../ai/history/chat_history.dart';
import '../library/library_activity.dart';
import '../library/models.dart';

class OfflineDocumentImport {
  const OfflineDocumentImport._(this.positions, this.sessions);

  final List<Map<String, Object?>> positions;
  final List<({ChatSessionModel session, List<ChatMessageModel> messages})>
  sessions;
  int get messageCount =>
      sessions.fold(0, (count, entry) => count + entry.messages.length);

  static OfflineDocumentImport? read(String path) {
    if (!File(path).existsSync()) return null;
    final source = AppDatabase.open(path);
    try {
      final history = ChatHistoryRepo(source);
      return OfflineDocumentImport._(
        source.db
            .select('SELECT * FROM reading_position')
            .map((r) => Map<String, Object?>.of(r))
            .toList(),
        [
          for (final session in history.listSessions())
            (session: session, messages: history.loadMessages(session.id)),
        ],
      );
    } finally {
      source.close();
    }
  }

  int importInto(AppDatabase db, LibraryDocumentResolver? resolver) =>
      db.transaction(() {
        final activity = LibraryActivity(db);
        final target = ChatHistoryRepo(db, documentResolver: resolver);
        var count = 0;
        for (final position in positions) {
          final (lib, version, page) = (
            position['lib_id'],
            position['version_id'],
            position['page_path'],
          );
          if (lib is! String || version is! String || page is! String) continue;
          final loc = DocLocation(libKey: lib, versionId: version, page: page);
          final anchor = position['anchor'] as String?;
          final ratio = (position['offset_ratio'] as num?)?.toDouble() ?? 0;
          final timestamp = position['updated_at'] as int? ?? 0;
          db.db.execute(
            'INSERT OR IGNORE INTO reading_position VALUES(?,?,?,?,?,?)',
            [lib, version, page, anchor, ratio, timestamp],
          );
          count += db.db.updatedRows;
          final id = resolver?.identify(loc);
          if (id != null && activity.readingPosition(id) == null) {
            activity.saveReadingPosition(
              location: loc,
              document: id,
              anchor: anchor,
              ratio: ratio,
              updatedAt: timestamp,
            );
          }
        }
        for (final entry in sessions) {
          final s = entry.session;
          final id = 'offline-${sha256.convert(utf8.encode(s.id))}';
          if (db.db.select('SELECT 1 FROM chat_session WHERE id=?', [
            id,
          ]).isEmpty) {
            target.upsertSession(
              ChatSessionModel(
                id: id,
                title: s.title,
                scope: s.scope,
                createdAt: s.createdAt,
                updatedAt: s.updatedAt,
              ),
            );
          }
          for (final message in entry.messages) {
            if (message.role != 'user' && message.role != 'assistant') continue;
            final stableId = sha256
                .convert(
                  utf8.encode(jsonEncode([id, message.stableId ?? message.id])),
                )
                .toString();
            if (db.db.select('SELECT 1 FROM chat_message WHERE stable_id=?', [
              stableId,
            ]).isNotEmpty) {
              continue;
            }
            target.addMessage(
              ChatMessageModel(
                stableId: stableId,
                sessionId: id,
                role: message.role,
                content: message.content,
                reasoning: message.reasoning,
                createdAt: message.createdAt,
                citations: [
                  for (final citation in message.citations)
                    _resolve(citation, resolver),
                ],
              ),
            );
            count++;
          }
        }
        return count;
      });

  static ChatCitation _resolve(
    ChatCitation citation,
    LibraryDocumentResolver? resolver,
  ) {
    final loc = citation.location(null);
    final id = loc == null ? null : resolver?.identify(loc);
    if (id == null) return citation;
    return ChatCitation.fromJson({
      ...citation.toJson(),
      'library_id': id.libraryId,
      'document_id': id.documentId,
    });
  }
}
