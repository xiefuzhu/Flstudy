import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import '../../core/learning_database.dart';

/// 从用户确认的离线副本读取，不更改旧库或沿用任何未知账号的游标及版本。
class OfflineLearningImport {
  const OfflineLearningImport._(this.rows, this.held);

  static const _heldEntities = {'postpone', 'card_batch'};
  final List<({String entity, Map<String, Object?> row})> rows;
  final int held;

  static OfflineLearningImport? read(String file) {
    if (!File(file).existsSync()) return null;
    final source = sqlite3.open(file, mode: OpenMode.readOnly);
    try {
      source.execute('BEGIN');
      var held = 0;
      final rows = <({String entity, Map<String, Object?> row})>[];
      for (final entity in kSyncEntities) {
        final saved = source.select(
          'SELECT * FROM ${entity.name} WHERE deleted=0',
        );
        if (_heldEntities.contains(entity.name)) {
          held += saved.length;
        } else {
          rows.addAll(
            saved.map(
              (row) => (entity: entity.name, row: Map<String, Object?>.of(row)),
            ),
          );
        }
      }
      return OfflineLearningImport._(rows, held);
    } finally {
      source.close();
    }
  }

  ({int added, int keptOffline}) importInto(LearningDatabase target) {
    var added = 0;
    var keptOffline = held;
    target.transaction(() {
      for (final entry in rows) {
        final (entity: entity, row: row) = entry;
        final id = row['id'] as String;
        if (target.getRecord(entity, id, includeDeleted: true) != null ||
            (entity == 'review_log' &&
                target
                    .queryRecords(
                      'review_log',
                      where: 'action_token=?',
                      args: [row['action_token']],
                    )
                    .isNotEmpty)) {
          keptOffline++;
          continue;
        }
        target.upsertRecord(entity, row);
        added++;
      }
    });
    return (added: added, keptOffline: keptOffline);
  }
}
