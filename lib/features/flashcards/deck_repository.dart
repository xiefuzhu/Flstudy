import '../../core/learning_database.dart';
import 'models.dart';

/// 卡组与卡片仓库（sqlite3 直连，写入同时登记待同步操作）。
class DeckRepository {
  DeckRepository(this.db, {DateTime Function()? now}) : _now = now ?? DateTime.now;

  final LearningDatabase db;
  final DateTime Function() _now;

  List<Deck> decks() => [for (final r in db.queryRecords('deck', orderBy: 'sort_order, created_at')) Deck.fromRow(r)];

  Deck? deck(String id) {
    final r = db.getRecord('deck', id);
    return r == null ? null : Deck.fromRow(r);
  }

  /// 各卡组卡片数。
  Map<String, int> cardCounts() => {
        for (final r in db.db.select('SELECT deck_id, COUNT(*) AS n FROM card WHERE deleted=0 GROUP BY deck_id'))
          r['deck_id'] as String: r['n'] as int,
      };

  Deck createDeck(String name, {String description = '', String? id}) {
    final deckId = id ?? newId('deck');
    final order = decks().length;
    db.upsertRecord('deck', {
      'id': deckId,
      'name': name.trim(),
      'description': description,
      'sort_order': order,
      'created_at': _now().millisecondsSinceEpoch,
    });
    return deck(deckId)!;
  }

  /// 确保系统卡组存在（每日新卡、代码审查追加卡）。
  void ensureDeck(String id, String name) {
    if (db.getRecord('deck', id, includeDeleted: true) == null) createDeck(name, id: id);
  }

  void renameDeck(String id, String name, {String? description}) {
    final r = db.getRecord('deck', id);
    if (r == null) return;
    db.upsertRecord('deck', {...r, 'name': name.trim(), 'description': description ?? r['description']});
  }

  /// 删除卡组及其卡片（同步删除标记）。
  void deleteDeck(String id) {
    db.transaction(() {
      for (final c in db.queryRecords('card', where: 'deck_id=?', args: [id])) {
        db.deleteRecord('card', c['id'] as String);
      }
      db.deleteRecord('deck', id);
    });
  }

  List<Flashcard> cards({String? deckId, String query = '', int? limit, int offset = 0}) {
    final where = <String>[];
    final args = <Object?>[];
    if (deckId != null) {
      where.add('deck_id=?');
      args.add(deckId);
    }
    if (query.trim().isNotEmpty) {
      where.add('(front LIKE ? OR back LIKE ? OR tags_json LIKE ?)');
      final q = '%${query.trim()}%';
      args.addAll([q, q, q]);
    }
    if (limit != null && (limit < 1 || offset < 0)) throw ArgumentError('分页参数无效');
    final rows = db.db.select(
      'SELECT * FROM card WHERE deleted=0'
      '${where.isEmpty ? '' : ' AND ${where.join(' AND ')}'}'
      ' ORDER BY sort_order, created_at, id${limit == null ? '' : ' LIMIT ? OFFSET ?'}',
      [...args, if (limit != null) ...[limit, offset]],
    );
    return [for (final row in rows) Flashcard.fromRow(row)];
  }

  Flashcard? card(String id) {
    final r = db.getRecord('card', id);
    return r == null ? null : Flashcard.fromRow(r);
  }

  Flashcard saveCard({
    String? id,
    required String deckId,
    required String front,
    required String back,
    List<String> tags = const [],
    String source = 'manual',
    int? batchDayKey,
  }) {
    final existing = id == null ? null : db.getRecord('card', id);
    final cardId = id ?? newId('card');
    final count = existing == null
        ? (db.db.select('SELECT COUNT(*) AS n FROM card WHERE deck_id=?', [deckId]).first['n'] as int)
        : existing['sort_order'] as int? ?? 0;
    db.upsertRecord('card', {
      'id': cardId,
      'deck_id': deckId,
      'front': front,
      'back': back,
      'tags_json': tags,
      'sort_order': count,
      'source': existing?['source'] ?? source,
      'batch_day_key': existing?['batch_day_key'] ?? batchDayKey,
      'created_at': existing?['created_at'] ?? _now().millisecondsSinceEpoch,
    });
    return card(cardId)!;
  }

  void deleteCards(Iterable<String> ids) {
    db.transaction(() {
      for (final id in ids) {
        db.deleteRecord('card', id);
      }
    });
  }
}
