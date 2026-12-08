import 'dart:convert';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database.dart';
import 'models.dart';

typedef LibraryDocumentId = ({String libraryId, String documentId});

class LibraryDocumentResolver {
  const LibraryDocumentResolver({required this.identify, required this.locate});

  final LibraryDocumentId? Function(DocLocation location) identify;
  final DocLocation? Function(LibraryDocumentId document) locate;
}

/// 由账号空间提供当前清单与本机文档的映射。
final libraryDocumentResolverProvider = Provider<LibraryDocumentResolver?>(
  (ref) => null,
);

final _random = Random.secure();

String newLibraryActivityId() => List.generate(
  16,
  (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

class LibraryActivityOperation {
  const LibraryActivityOperation({
    required this.opId,
    required this.kind,
    required this.payload,
  });

  factory LibraryActivityOperation.fromJson(Map<String, dynamic> json) =>
      LibraryActivityOperation(
        opId: json['op_id'] as String,
        kind: json['kind'] as String,
        payload: Map<String, dynamic>.from(json['payload'] as Map),
      );

  final String opId;
  final String kind;
  final Map<String, dynamic> payload;

  Map<String, dynamic> toJson() => {
    'op_id': opId,
    'kind': kind,
    'payload': payload,
  };
}

class LibraryActivity {
  LibraryActivity(this.database);

  final AppDatabase database;

  /// 从业务写入所在的事务调用。
  void enqueue(LibraryActivityOperation operation) {
    database.db.execute(
      'INSERT INTO library_activity_outbox (op_id, kind, payload) VALUES (?, ?, ?)',
      [operation.opId, operation.kind, jsonEncode(operation.payload)],
    );
  }

  List<LibraryActivityOperation> pending({int limit = 100}) => [
    for (final row in database.db.select(
      'SELECT op_id, kind, payload FROM library_activity_outbox ORDER BY sequence LIMIT ?',
      [limit],
    ))
      LibraryActivityOperation(
        opId: row['op_id'] as String,
        kind: row['kind'] as String,
        payload: jsonDecode(row['payload'] as String) as Map<String, dynamic>,
      ),
  ];

  void acknowledge(Iterable<String> opIds) => database.transaction(() {
    final statement = database.db.prepare(
      'DELETE FROM library_activity_outbox WHERE op_id=?',
    );
    try {
      for (final id in opIds) {
        statement.execute([id]);
      }
    } finally {
      statement.close();
    }
  });

  ({String? anchor, double ratio, int updatedAt})? readingPosition(
    LibraryDocumentId document,
  ) {
    final rows = database.db.select(
      '''
      SELECT anchor, offset_ratio, updated_at FROM library_reading_position
      WHERE library_id=? AND document_id=?
    ''',
      [document.libraryId, document.documentId],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return (
      anchor: row['anchor'] as String?,
      ratio: (row['offset_ratio'] as num).toDouble(),
      updatedAt: row['updated_at'] as int,
    );
  }

  void saveReadingPosition({
    required DocLocation location,
    required LibraryDocumentId? document,
    required String? anchor,
    required double ratio,
    required int updatedAt,
  }) => database.transaction(() {
    final offset = ratio.isFinite ? ratio.clamp(0.0, 1.0) : 0.0;
    if (document == null) {
      database.saveReadingPosition(
        location.libKey,
        location.versionId,
        location.page,
        anchor,
        offset,
      );
      return;
    }
    final previous = readingPosition(document);
    if (previous?.anchor == anchor && previous?.ratio == offset) return;
    final operation = LibraryActivityOperation(
      opId: newLibraryActivityId(),
      kind: 'reading_position',
      payload: {
        'library_id': document.libraryId,
        'document_id': document.documentId,
        'anchor': anchor,
        'offset_ratio': offset,
        'updated_at': updatedAt,
      },
    );
    if (_applyReadingPosition(operation)) enqueue(operation);
  });

  /// 只更新持久层，阅读器在下次打开文档时读取。
  void applyReadingPosition(LibraryActivityOperation operation) {
    if (operation.kind != 'reading_position') {
      throw ArgumentError.value(operation.kind, 'kind');
    }
    _applyReadingPosition(operation);
  }

  bool _applyReadingPosition(LibraryActivityOperation operation) {
    final payload = operation.payload;
    final ratio = (payload['offset_ratio'] as num).toDouble();
    if (!ratio.isFinite || ratio < 0 || ratio > 1) {
      throw const FormatException('阅读偏移不在有效范围');
    }
    database.db.execute(
      '''
      INSERT INTO library_reading_position
        (library_id, document_id, anchor, offset_ratio, updated_at, op_id)
      VALUES (?,?,?,?,?,?)
      ON CONFLICT(library_id, document_id) DO UPDATE SET
        anchor=excluded.anchor, offset_ratio=excluded.offset_ratio,
        updated_at=excluded.updated_at, op_id=excluded.op_id
      WHERE (excluded.updated_at, excluded.op_id) >
        (library_reading_position.updated_at, library_reading_position.op_id)
    ''',
      [
        payload['library_id'] as String,
        payload['document_id'] as String,
        payload['anchor'] as String?,
        ratio,
        payload['updated_at'] as int,
        operation.opId,
      ],
    );
    return database.db.updatedRows > 0;
  }
}
