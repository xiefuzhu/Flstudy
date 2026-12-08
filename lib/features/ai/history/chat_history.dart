import 'dart:convert';

import '../../../core/database.dart';
import '../../library/library_activity.dart';
import '../../library/models.dart';

class ChatCitation {
  const ChatCitation({
    required this.index,
    required this.libKey,
    required this.libName,
    required this.versionId,
    required this.page,
    required this.anchor,
    required this.title,
    required this.breadcrumb,
    required this.snippet,
    this.document,
  });

  final int index; // 1-based [1]..[n]
  final String libKey;
  final String libName;
  final String versionId;
  final String page;
  final String anchor;
  final String title;
  final String breadcrumb;
  final String snippet;
  final LibraryDocumentId? document;

  DocLocation? location(LibraryDocumentResolver? resolver) {
    final id = document;
    final resolved = id == null ? null : resolver?.locate(id);
    if (id != null && resolver != null && resolved == null) return null;
    if (resolved == null && (libKey.isEmpty || versionId.isEmpty || page.isEmpty)) return null;
    return DocLocation(
      libKey: resolved?.libKey ?? libKey,
      versionId: resolved?.versionId ?? versionId,
      page: resolved?.page ?? page,
      anchor: anchor.isEmpty ? null : anchor,
      highlight: breadcrumb.isNotEmpty ? breadcrumb.split('>').last.trim() : null,
    );
  }

  Map<String, dynamic> toJson({bool includeLocalPath = true}) => {
        'index': index,
        if (includeLocalPath) 'libId': libKey,
        'libName': libName,
        if (includeLocalPath) 'versionId': versionId,
        if (includeLocalPath) 'page': page,
        if (document case final id?) ...{
          'library_id': id.libraryId,
          'document_id': id.documentId,
        },
        'anchor': anchor,
        'title': title,
        'breadcrumb': breadcrumb,
        'snippet': snippet,
      };

  static ChatCitation fromJson(Map<String, dynamic> j) => ChatCitation(
        index: (j['index'] as num?)?.toInt() ?? 1,
        libKey: j['libId'] as String? ?? '',
        libName: j['libName'] as String? ?? '',
        versionId: j['versionId'] as String? ?? '',
        page: j['page'] as String? ?? '',
        anchor: j['anchor'] as String? ?? '',
        title: j['title'] as String? ?? '',
        breadcrumb: j['breadcrumb'] as String? ?? '',
        snippet: j['snippet'] as String? ?? '',
        document: switch ((j['library_id'], j['document_id'])) {
          (final String libraryId, final String documentId) =>
            (libraryId: libraryId, documentId: documentId),
          _ => null,
        },
      );
}

class ChatMessageModel {
  const ChatMessageModel({
    this.id,
    this.stableId,
    required this.sessionId,
    required this.role, // 'user' | 'assistant'
    required this.content,
    this.reasoning = '',
    this.citations = const [],
    required this.createdAt,
  });

  final int? id;
  final String? stableId;
  final String sessionId;
  final String role;
  final String content;
  final String reasoning;
  final List<ChatCitation> citations;
  final int createdAt;

  ChatMessageModel copyWith({String? content, String? reasoning, List<ChatCitation>? citations}) => ChatMessageModel(
        id: id,
        stableId: stableId,
        sessionId: sessionId,
        role: role,
        content: content ?? this.content,
        reasoning: reasoning ?? this.reasoning,
        citations: citations ?? this.citations,
        createdAt: createdAt,
      );
}

class ChatScope {
  const ChatScope({this.libId, this.versionId, this.all = false});

  final String? libId;
  final String? versionId;
  final bool all;

  Map<String, dynamic> toJson() => {'libId': libId, 'versionId': versionId, 'all': all};

  static ChatScope fromJson(String? raw) {
    if (raw == null || raw.isEmpty) return const ChatScope(all: false);
    try {
      final j = jsonDecode(raw);
      if (j is Map) {
        return ChatScope(
          libId: j['libId'] as String?,
          versionId: j['versionId'] as String?,
          all: j['all'] == true,
        );
      }
    } catch (_) {}
    return const ChatScope(all: false);
  }
}

class ChatSessionModel {
  const ChatSessionModel({
    required this.id,
    required this.title,
    required this.scope,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String title;
  final ChatScope scope;
  final int createdAt;
  final int updatedAt;
}

/// SQLite persistence for AI chat sessions and messages (doc 02 §4.1 & 06 §5.3).
class ChatHistoryRepo {
  ChatHistoryRepo(this.db, {this.documentResolver});

  final AppDatabase db;
  final LibraryDocumentResolver? documentResolver;

  void upsertSession(ChatSessionModel s) {
    db.db.execute('''
      INSERT INTO chat_session (id, title, scope, created_at, updated_at)
      VALUES (?,?,?,?,?)
      ON CONFLICT(id) DO UPDATE SET title=excluded.title, scope=excluded.scope,
        updated_at=max(chat_session.updated_at, excluded.updated_at)
    ''', [s.id, s.title, jsonEncode(s.scope.toJson()), s.createdAt, s.updatedAt]);
  }

  void addMessage(ChatMessageModel message) => db.transaction(() {
    final session = _session(message.sessionId);
    _storeLocalMessage(message, session);
  });

  /// 一轮成功生成后，将会话、两条最终消息和待上传操作一起提交。
  void addCompletedTurn(
    ChatSessionModel session,
    ChatMessageModel question,
    ChatMessageModel answer,
  ) => db.transaction(() {
    if (question.sessionId != session.id || answer.sessionId != session.id ||
        question.role != 'user' || answer.role != 'assistant') {
      throw ArgumentError('问答消息与会话不匹配');
    }
    upsertSession(session);
    _storeLocalMessage(question, session);
    _storeLocalMessage(answer, session);
  });

  void _storeLocalMessage(ChatMessageModel message, ChatSessionModel? session) {
    final stableId = message.stableId ?? newLibraryActivityId();
    if (!_insertMessage(message, stableId) || session == null) return;
    LibraryActivity(db).enqueue(LibraryActivityOperation(
      opId: stableId,
      kind: 'chat_message',
      payload: {
        'session': {
          'id': session.id,
          'title': session.title,
          'scope': {'all': session.scope.all},
          'created_at': session.createdAt,
          'updated_at': message.createdAt,
        },
        'stable_id': stableId,
        'role': message.role,
        'content': message.content,
        'reasoning': message.reasoning,
        'citations': [for (final citation in message.citations) citation.toJson(includeLocalPath: false)],
        'created_at': message.createdAt,
      },
    ));
  }

  void applyRemoteMessage(LibraryActivityOperation operation) => db.transaction(() {
    if (operation.kind != 'chat_message') {
      throw ArgumentError.value(operation.kind, 'kind');
    }
    final payload = operation.payload;
    final session = payload['session'] as Map<String, dynamic>;
    final sessionId = session['id'] as String;
    final hidden = db.db.select('SELECT 1 FROM library_activity_hidden_session WHERE id=?', [sessionId]);
    if (hidden.isNotEmpty) return;
    final stableId = payload['stable_id'] as String;
    final role = payload['role'] as String;
    if (stableId != operation.opId || (role != 'user' && role != 'assistant')) {
      throw const FormatException('问答消息 ID 或角色无效');
    }
    final createdAt = payload['created_at'] as int;
    db.db.execute('''
      INSERT INTO chat_session (id, title, scope, created_at, updated_at)
      VALUES (?,?,?,?,?) ON CONFLICT(id) DO NOTHING
    ''', [sessionId, session['title'] as String, jsonEncode(session['scope']),
      session['created_at'] as int, createdAt]);
    _insertMessage(ChatMessageModel(
      stableId: stableId,
      sessionId: sessionId,
      role: role,
      content: payload['content'] as String,
      reasoning: payload['reasoning'] as String? ?? '',
      citations: [for (final citation in payload['citations'] as List) ChatCitation.fromJson(Map<String, dynamic>.from(citation as Map))],
      createdAt: createdAt,
    ), stableId);
  });

  bool _insertMessage(ChatMessageModel m, String stableId) {
    final citations = jsonEncode([for (final c in m.citations) c.toJson()]);
    db.db.execute('''
      INSERT INTO chat_message (stable_id, session_id, role, content, reasoning, citations, created_at)
      VALUES (?,?,?,?,?,?,?) ON CONFLICT(stable_id) DO NOTHING
    ''', [stableId, m.sessionId, m.role, m.content, m.reasoning, citations, m.createdAt]);
    if (db.db.updatedRows == 0) return false;
    db.db.execute('UPDATE chat_session SET updated_at=max(coalesce(updated_at, 0), ?) WHERE id=?',
      [m.createdAt, m.sessionId]);
    return true;
  }

  ChatSessionModel? _session(String id) {
    final rows = db.db.select(
      'SELECT id, title, scope, created_at, updated_at FROM chat_session WHERE id=?',
      [id],
    );
    return rows.isEmpty ? null : _parseSession(rows.single);
  }

  ChatSessionModel _parseSession(Map<String, Object?> r) => ChatSessionModel(
    id: r['id'] as String,
    title: r['title'] as String? ?? '新对话',
    scope: ChatScope.fromJson(r['scope'] as String?),
    createdAt: (r['created_at'] as num?)?.toInt() ?? 0,
    updatedAt: (r['updated_at'] as num?)?.toInt() ?? 0,
  );

  List<ChatSessionModel> listSessions({String? query}) {
    final q = query?.trim().toLowerCase() ?? '';
    final rs = db.db.select('SELECT id, title, scope, created_at, updated_at FROM chat_session ORDER BY updated_at DESC');
    final all = rs.map(_parseSession).toList();
    if (q.isEmpty) return all;
    // Match title or message contents.
    final matchingIds = <String>{};
    for (final s in all) {
      if (s.title.toLowerCase().contains(q)) matchingIds.add(s.id);
    }
    final mrs = db.db.select(
      'SELECT DISTINCT session_id FROM chat_message WHERE LOWER(content) LIKE ?',
      ['%$q%'],
    );
    for (final r in mrs) {
      final sid = r['session_id'] as String?;
      if (sid != null) matchingIds.add(sid);
    }
    return all.where((s) => matchingIds.contains(s.id)).toList();
  }

  List<ChatMessageModel> loadMessages(String sessionId) {
    final rs = db.db.select(
      'SELECT id, stable_id, session_id, role, content, reasoning, citations, created_at '
      'FROM chat_message WHERE session_id=? ORDER BY created_at ASC, id ASC',
      [sessionId],
    );
    return [
      for (final r in rs)
        ChatMessageModel(
          id: (r['id'] as num?)?.toInt(),
          stableId: r['stable_id'] as String?,
          sessionId: r['session_id'] as String,
          role: r['role'] as String? ?? '',
          content: r['content'] as String? ?? '',
          reasoning: r['reasoning'] as String,
          citations: _parseCitations(r['citations'] as String?),
          createdAt: (r['created_at'] as num?)?.toInt() ?? 0,
        ),
    ];
  }

  void deleteSession(String sessionId) => db.transaction(() {
    db.db.execute('INSERT OR IGNORE INTO library_activity_hidden_session (id) VALUES (?)', [sessionId]);
    db.db.execute('DELETE FROM chat_message WHERE session_id=?', [sessionId]);
    db.db.execute('DELETE FROM chat_session WHERE id=?', [sessionId]);
    db.db.execute(r'''
      DELETE FROM library_activity_outbox WHERE kind='chat_message'
        AND json_extract(payload, '$.session.id')=?
    ''', [sessionId]);
  });

  List<ChatCitation> _parseCitations(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw);
      if (list is List) {
        return [
          for (final item in list.whereType<Map<String, dynamic>>())
            _resolveCitation(ChatCitation.fromJson(item)),
        ];
      }
    } catch (_) {}
    return const [];
  }

  ChatCitation _resolveCitation(ChatCitation citation) {
    final location = citation.location(documentResolver);
    if (location == null || (location.libKey == citation.libKey &&
        location.versionId == citation.versionId && location.page == citation.page)) {
      return citation;
    }
    return ChatCitation.fromJson({
      ...citation.toJson(),
      'libId': location.libKey,
      'versionId': location.versionId,
      'page': location.page,
    });
  }
}
