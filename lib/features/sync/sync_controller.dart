import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../core/learning_database.dart';
import '../../core/learning_day.dart';
import '../learning/learning_ai_client.dart';
import '../learning/learning_repository.dart';
import '../settings/credential_store.dart';
import 'sync_client.dart';

enum SyncConnectionState {
  unbound('未绑定'),
  disconnected('未连接'),
  connecting('连接中'),
  connected('实时已连接'),
  syncing('同步中'),
  revoked('设备已撤销'),
  error('同步异常');

  const SyncConnectionState(this.label);
  final String label;
}

class SyncStatus {
  const SyncStatus({
    this.serverUrl = '',
    this.accountId,
    this.accountName,
    this.deviceId,
    this.deviceName,
    this.connection = SyncConnectionState.unbound,
    this.lastSyncedAt,
    this.pendingCount = 0,
    this.conflictCount = 0,
    this.lastError,
    this.lastNotice,
    this.dailyBatchStatus,
    this.dailyBatchError,
  });

  final String serverUrl;
  final String? accountId;
  final String? accountName;
  final String? deviceId;
  final String? deviceName;
  final SyncConnectionState connection;
  final DateTime? lastSyncedAt;
  final int pendingCount;
  final int conflictCount;
  final String? lastError;
  final String? lastNotice;
  final String? dailyBatchStatus;
  final String? dailyBatchError;

  bool get isBound => serverUrl.isNotEmpty && accountId != null && accountId!.isNotEmpty;

  SyncStatus copyWith({
    String? serverUrl,
    String? accountId,
    bool clearAccount = false,
    String? accountName,
    String? deviceId,
    String? deviceName,
    SyncConnectionState? connection,
    DateTime? lastSyncedAt,
    bool clearLastSyncedAt = false,
    int? pendingCount,
    int? conflictCount,
    String? lastError,
    bool clearError = false,
    String? lastNotice,
    bool clearNotice = false,
    String? dailyBatchStatus,
    String? dailyBatchError,
    bool clearDailyBatchError = false,
  }) =>
      SyncStatus(
        serverUrl: serverUrl ?? this.serverUrl,
        accountId: clearAccount ? null : (accountId ?? this.accountId),
        accountName: clearAccount ? null : (accountName ?? this.accountName),
        deviceId: clearAccount ? null : (deviceId ?? this.deviceId),
        deviceName: clearAccount ? null : (deviceName ?? this.deviceName),
        connection: connection ?? this.connection,
        lastSyncedAt: clearLastSyncedAt ? null : (lastSyncedAt ?? this.lastSyncedAt),
        pendingCount: pendingCount ?? this.pendingCount,
        conflictCount: conflictCount ?? this.conflictCount,
        lastError: clearError ? null : (lastError ?? this.lastError),
        lastNotice: clearNotice ? null : (lastNotice ?? this.lastNotice),
        dailyBatchStatus: dailyBatchStatus ?? this.dailyBatchStatus,
        dailyBatchError: clearDailyBatchError ? null : (dailyBatchError ?? this.dailyBatchError),
      );
}

/// 同步元数据键名（存在学习库 `sync_meta` 表）。
class _Meta {
  static const serverUrl = 'server_url';
  static const accountId = 'account_id';
  static const accountName = 'account_name';
  static const deviceId = 'device_id';
  static const deviceName = 'device_name';
  static const cursor = 'cursor';
  static const lastSyncedAt = 'last_synced_at';
}

/// 生成按服务地址和账号隔离的系统凭据键。
String syncTokenTarget(String serverUrl, String accountId) {
  final digest = sha256.convert(utf8.encode('${normalizeServerUrl(serverUrl)}|$accountId')).toString();
  return 'flDoc/sync/${digest.substring(0, 16)}';
}

/// 学习数据同步控制器：配对/解绑、推拉同步、SSE 实时通知、断线补拉、每日新卡兜底和冲突处理。
class SyncController extends ChangeNotifier {
  SyncController({
    required this.db,
    required this.credentials,
    required this.client,
    required this.aiClient,
    DateTime Function()? now,
    this.autoConnect = true,
    this.debounceDuration = const Duration(milliseconds: 150),
  }) : _now = now ?? DateTime.now {
    _status = _loadStatusFromDb();
    _dbSub = db.changes.listen(_onDbChanged);
    if (autoConnect && _status.isBound) {
      unawaited(start());
    }
  }

  final LearningDatabase db;
  final CredentialStore credentials;
  final SyncClient client;
  final LearningAiClient aiClient;
  final DateTime Function() _now;
  final bool autoConnect;
  final Duration debounceDuration;

  late SyncStatus _status;
  SyncStatus get status => _status;

  StreamSubscription<Set<String>>? _dbSub;
  SyncEventHandle? _sse;
  Timer? _debounce;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;

  bool _syncing = false;
  Completer<void>? _syncCompleter;
  bool _syncAgain = false;
  bool _disposed = false;
  bool _sseConnected = false;
  int? _ensuredBatchDayKey;

  String? get activeToken {
    final url = _status.serverUrl;
    final acc = _status.accountId;
    if (url.isEmpty || acc == null || acc.isEmpty) return null;
    final t = credentials.read(syncTokenTarget(url, acc));
    return (t == null || t.isEmpty) ? null : t;
  }

  bool hasLocalData() {
    for (final e in kSyncEntities) {
      final n = db.db.select('SELECT COUNT(*) AS n FROM ${e.name} WHERE deleted=0').first['n'] as int;
      if (n > 0) return true;
    }
    return false;
  }

  SyncStatus _loadStatusFromDb() {
    final url = db.meta(_Meta.serverUrl) ?? '';
    final accId = db.meta(_Meta.accountId);
    final accName = db.meta(_Meta.accountName);
    final devId = db.meta(_Meta.deviceId);
    final devName = db.meta(_Meta.deviceName);
    final lastMs = int.tryParse(db.meta(_Meta.lastSyncedAt) ?? '');
    final bound = url.isNotEmpty && accId != null && accId.isNotEmpty;
    return SyncStatus(
      serverUrl: url,
      accountId: accId,
      accountName: accName,
      deviceId: devId,
      deviceName: devName,
      connection: bound ? SyncConnectionState.disconnected : SyncConnectionState.unbound,
      lastSyncedAt: lastMs == null ? null : DateTime.fromMillisecondsSinceEpoch(lastMs),
      pendingCount: db.outboxCount(),
      conflictCount: db.conflicts().length,
    );
  }

  void _emit(SyncStatus next) {
    if (_disposed) return;
    _status = next;
    notifyListeners();
  }

  void _refreshCounters() {
    _emit(_status.copyWith(
      pendingCount: db.outboxCount(),
      conflictCount: db.conflicts().length,
    ));
  }

  void _onDbChanged(Set<String> entities) {
    if (_disposed) return;
    final pending = db.outboxCount();
    final conflicts = db.conflicts().length;
    if (pending != _status.pendingCount || conflicts != _status.conflictCount) {
      _emit(_status.copyWith(pendingCount: pending, conflictCount: conflicts));
    }
    if (entities.contains('sync_outbox') && _status.isBound && _status.connection != SyncConnectionState.revoked) {
      _debounce?.cancel();
      _debounce = Timer(debounceDuration, () {
        if (!_disposed && db.outboxCount() > 0) unawaited(syncNow());
      });
    }
  }

  /// 启动实时连接并执行一次补拉同步。
  Future<void> start() async {
    if (!_status.isBound || _disposed) return;
    if (activeToken == null) {
      _emit(_status.copyWith(
        connection: SyncConnectionState.revoked,
        lastError: '本机缺少设备令牌，请重新配对',
      ));
      return;
    }
    _connectSse();
    await syncNow();
  }

  /// 应用返回前台或网络恢复时调用。
  Future<void> onAppResume() async {
    if (!_status.isBound || _status.connection == SyncConnectionState.revoked || _disposed) return;
    if (!_sseConnected) _connectSse();
    await syncNow();
  }

  /// 使用一次性配对码绑定本设备到一个学习账号。
  /// [uploadLocalData] 为 true 时保留本机离线学习数据并登记上传；为 false 时清空本机再全量拉取。
  Future<void> pair({
    required String serverUrl,
    required String code,
    required String deviceName,
    required bool uploadLocalData,
  }) async {
    final normalized = normalizeServerUrl(serverUrl);
    if (normalized.isEmpty) throw SyncApiException(0, '请输入同步服务地址');
    final res = await client.pair(serverUrl: normalized, code: code, deviceName: deviceName);

    await _closeSse();
    _reconnectTimer?.cancel();
    _ensuredBatchDayKey = null;

    if (!uploadLocalData) {
      db.wipeAll();
    }

    credentials.write(syncTokenTarget(normalized, res.accountId), res.token);
    db.transaction(() {
      db.setMeta(_Meta.serverUrl, normalized);
      db.setMeta(_Meta.accountId, res.accountId);
      db.setMeta(_Meta.accountName, res.accountName);
      db.setMeta(_Meta.deviceId, res.deviceId);
      db.setMeta(_Meta.deviceName, deviceName);
      db.setMeta(_Meta.cursor, '0');
      if (uploadLocalData) {
        _enqueueUnqueuedLocalRecords();
      }
    });

    _emit(_loadStatusFromDb().copyWith(
      connection: SyncConnectionState.connecting,
      clearError: true,
      lastNotice: '已绑定账号「${res.accountName}」',
    ));

    _connectSse();
    await syncNow();
  }

  /// 解除绑定：断开 SSE、删除凭据、清空本地学习库和待同步队列。
  Future<void> unbind() async {
    final url = _status.serverUrl;
    final acc = _status.accountId;
    await _closeSse();
    _reconnectTimer?.cancel();
    _debounce?.cancel();
    _ensuredBatchDayKey = null;
    if (url.isNotEmpty && acc != null && acc.isNotEmpty) {
      credentials.delete(syncTokenTarget(url, acc));
    }
    db.wipeAll();
    _emit(const SyncStatus(connection: SyncConnectionState.unbound));
  }

  /// 首次配对保留本地数据时，将不在 outbox 中的本地业务记录按依赖顺序补登记到同步队列。
  void _enqueueUnqueuedLocalRecords() {
    for (final e in kSyncEntities) {
      for (final row in db.queryRecords(e.name)) {
        final id = row['id'] as String;
        if (db.hasLocalOps(e.name, id)) continue;
        final payload = db.recordPayload(e.name, id);
        if (payload == null) continue;
        db.enqueueOp(entity: e.name, recordId: id, kind: 'upsert', payload: payload);
      }
    }
  }

  void _connectSse() {
    if (_disposed || !_status.isBound) return;
    final token = activeToken;
    if (token == null) return;
    unawaited(_closeSse());
    _reconnectTimer?.cancel();
    _emit(_status.copyWith(
      connection: _syncing ? SyncConnectionState.syncing : SyncConnectionState.connecting,
      clearError: true,
    ));

    _sse = client.connectEvents(
      serverUrl: _status.serverUrl,
      token: token,
      onEvent: (ev) {
        if (_disposed) return;
        if (ev.event == 'hello') {
          _sseConnected = true;
          _reconnectAttempt = 0;
          _emit(_status.copyWith(
            connection: _syncing ? SyncConnectionState.syncing : SyncConnectionState.connected,
            clearError: true,
          ));
          final seq = (ev.data['seq'] as num?)?.toInt() ?? 0;
          if (seq > _cursor) unawaited(syncNow());
        } else if (ev.event == 'change') {
          unawaited(syncNow());
        } else if (ev.event == 'revoked') {
          _handleRevoked('该设备已被服务端撤销，请重新配对或解除绑定');
        }
      },
      onError: (err) {
        if (_disposed) return;
        _sseConnected = false;
        if (err is SyncApiException && err.isUnauthorized) {
          _handleRevoked(err.message);
          return;
        }
        _emit(_status.copyWith(
          connection: SyncConnectionState.disconnected,
          lastError: '实时连接中断：$err',
        ));
        _scheduleReconnect();
      },
      onDone: () {
        if (_disposed) return;
        _sseConnected = false;
        if (_status.connection != SyncConnectionState.revoked && _status.isBound) {
          _emit(_status.copyWith(connection: SyncConnectionState.disconnected));
          _scheduleReconnect();
        }
      },
    );
  }

  void _scheduleReconnect() {
    if (_disposed || !_status.isBound || _status.connection == SyncConnectionState.revoked) return;
    _reconnectTimer?.cancel();
    const delays = [2, 5, 10, 20, 30];
    final sec = delays[_reconnectAttempt.clamp(0, delays.length - 1)];
    _reconnectAttempt++;
    _reconnectTimer = Timer(Duration(seconds: sec), () {
      if (!_disposed && _status.isBound && _status.connection != SyncConnectionState.revoked) {
        _connectSse();
      }
    });
  }

  void _handleRevoked(String message) {
    _sseConnected = false;
    _reconnectTimer?.cancel();
    unawaited(_closeSse());
    _emit(_status.copyWith(
      connection: SyncConnectionState.revoked,
      lastError: message,
      lastNotice: message,
    ));
  }

  Future<void> _closeSse() async {
    _sseConnected = false;
    final h = _sse;
    _sse = null;
    if (h != null) await h.close();
  }

  int get _cursor => int.tryParse(db.meta(_Meta.cursor) ?? '') ?? 0;

  /// 执行一轮完整的 推送 → 增量拉取 → 每日新卡兜底。
  /// 拉取期间如果又收到新通知，会在本轮结束后自动再同步一次；重入调用等待本轮结束。
  Future<void> syncNow({bool ensureDailyCards = true}) async {
    if (_disposed || !_status.isBound) return;
    if (_status.connection == SyncConnectionState.revoked) return;
    final token = activeToken;
    if (token == null) return;

    if (_syncing) {
      _syncAgain = true;
      await _syncCompleter?.future;
      return;
    }

    _syncing = true;
    final done = Completer<void>();
    _syncCompleter = done;
    _emit(_status.copyWith(connection: SyncConnectionState.syncing, clearError: true));
    try {
      do {
        _syncAgain = false;
        await _pushAll(_status.serverUrl, token);
        if (_disposed) return;
        await _pullAll(_status.serverUrl, token);
        if (_disposed) return;
        if (ensureDailyCards) {
          await _maybeEnsureDailyCards(_status.serverUrl, token);
          if (_disposed) return;
        }
      } while (_syncAgain && !_disposed && _status.isBound && _status.connection != SyncConnectionState.revoked);

      if (_disposed) return;
      final syncedAt = _now();
      db.setMeta(_Meta.lastSyncedAt, syncedAt.millisecondsSinceEpoch.toString());
      if (_status.connection != SyncConnectionState.revoked) {
        _emit(_status.copyWith(
          connection: _sseConnected ? SyncConnectionState.connected : SyncConnectionState.disconnected,
          lastSyncedAt: syncedAt,
          pendingCount: db.outboxCount(),
          conflictCount: db.conflicts().length,
          clearError: true,
        ));
      }
    } on SyncApiException catch (e) {
      if (_disposed) return;
      if (e.isUnauthorized) {
        _handleRevoked(e.message);
      } else {
        _emit(_status.copyWith(
          connection: SyncConnectionState.error,
          lastError: e.message,
          pendingCount: db.outboxCount(),
          conflictCount: db.conflicts().length,
        ));
      }
    } catch (e) {
      if (_disposed) return;
      _emit(_status.copyWith(
        connection: SyncConnectionState.error,
        lastError: '同步失败：$e',
        pendingCount: db.outboxCount(),
        conflictCount: db.conflicts().length,
      ));
    } finally {
      _syncing = false;
      if (!done.isCompleted) done.complete();
      if (identical(_syncCompleter, done)) _syncCompleter = null;
    }
  }

  Future<void> _pushAll(String serverUrl, String token) async {
    while (!_disposed) {
      final allPending = db.outbox(limit: 100);
      if (allPending.isEmpty) return;

      // 已经被冲突阻塞的 chainKey 本轮跳过
      final conflictOps = db.outbox(limit: 500, states: const {'conflict'});
      final blockedKeys = {for (final c in conflictOps) c.chainKey};
      final batch = <OutboxOp>[];
      for (final op in allPending) {
        if (blockedKeys.contains(op.chainKey)) continue;
        batch.add(op);
      }
      if (batch.isEmpty) return;

      db.markOpsInflight([for (final o in batch) o.seq]);

      final seenKeys = <String>{};
      final wireOps = <Map<String, Object?>>[];
      for (final op in batch) {
        final isChained = !seenKeys.add(op.chainKey);
        final baseEntity = op.kind == 'review' ? 'review_state' : op.entity;
        final baseId = op.kind == 'review' ? (op.payload['card_id'] as String) : op.recordId;
        wireOps.add({
          'op_id': op.opId,
          'entity': op.entity,
          'record_id': op.recordId,
          'kind': op.kind,
          'base_version': db.serverVersionOf(baseEntity, baseId),
          if (isChained) 'chain': true,
          'payload': op.payload,
        });
      }

      final results = await client.push(serverUrl: serverUrl, token: token, ops: wireOps);
      final byOpId = {for (final r in results) r.opId: r};
      String? latestNotice;
      var progressed = false;

      db.transaction(() {
        for (final op in batch) {
          final res = byOpId[op.opId];
          if (res == null) continue;
          switch (res.status) {
            case 'ok':
              db.removeOp(op.seq);
              progressed = true;
              if (res.version != null) {
                db.setServerVersion(op.entity, op.recordId, res.version!);
              }
              if (op.kind == 'review' && res.stateVersion != null) {
                db.setServerVersion('review_state', op.payload['card_id'] as String, res.stateVersion!);
              }
            case 'superseded':
              // 另一设备已先推进排程：保留本机历史（标明 schedule_applied=0），排程采用先到版本
              db.removeOp(op.seq);
              progressed = true;
              for (final rec in res.records) {
                db.applyServerRecord(rec.entity, rec.id, rec.version, rec.deleted, rec.data);
              }
              latestNotice = res.message ?? '该卡片排程已以其他设备为准，本次答题保留在历史中';
            case 'rejected':
              // 推迟额度超限或换日后撤销等服务端规则拒绝：以服务端结果为准并提示
              db.removeOp(op.seq);
              progressed = true;
              for (final rec in res.records) {
                db.applyServerRecord(rec.entity, rec.id, rec.version, rec.deleted, rec.data);
              }
              latestNotice = res.message ?? '服务端已拒绝该操作，已按服务端状态同步';
            case 'conflict':
              if (res.blocked) {
                db.setOpState(op.seq, 'pending');
              } else {
                db.setOpState(op.seq, 'conflict');
                final srv = res.records.isNotEmpty ? res.records.first : null;
                db.recordConflict(
                  entity: op.entity,
                  recordId: op.recordId,
                  local: op.kind == 'delete' ? null : op.payload,
                  server: srv?.deleted == true ? null : srv?.data,
                  serverVersion: srv?.version ?? db.serverVersionOf(op.entity, op.recordId),
                  message: res.message ?? '该记录已在其他设备修改',
                  source: 'sync',
                );
                latestNotice = res.message ?? '检测到跨设备修改冲突，请在设置中查看';
              }
          }
        }
      });

      if (latestNotice != null) {
        _emit(_status.copyWith(lastNotice: latestNotice));
      }
      if (!progressed) return;
    }
  }

  Future<void> _pullAll(String serverUrl, String token) async {
    var cur = _cursor;
    while (!_disposed) {
      final res = await client.pull(serverUrl: serverUrl, token: token, since: cur, limit: 500);
      db.transaction(() {
        for (final ch in res.changes) {
          if (db.hasLocalOps(ch.entity, ch.id)) {
            // 本机有尚未确认的改动，不直接覆盖；下次 push 由服务端根据版本决定是否冲突
            continue;
          }
          db.applyServerRecord(ch.entity, ch.id, ch.version, ch.deleted, ch.data);
        }
        if (res.cursor > cur) {
          db.setMeta(_Meta.cursor, res.cursor.toString());
        }
      });
      cur = res.cursor;
      if (!res.more) break;
    }
  }

  /// 检查当日新卡批次：本地尚无且今天未推迟时请求服务端兜底生成。
  Future<void> _maybeEnsureDailyCards(String serverUrl, String token) async {
    final dayKey = learningDayKey(_now());
    final hasPlan = db.getRecord('plan_state', 'current') != null;
    if (!hasPlan) return;
    final postponed = db.getRecord('postpone', LearningRepository.postponeId(dayKey)) != null;
    if (postponed) {
      _emit(_status.copyWith(dailyBatchStatus: 'skipped', clearDailyBatchError: true));
      return;
    }
    final localBatch = db.getRecord('card_batch', 'batch-$dayKey');
    if (localBatch != null) {
      _ensuredBatchDayKey = dayKey;
      _emit(_status.copyWith(dailyBatchStatus: 'ready', clearDailyBatchError: true));
      return;
    }
    if (_ensuredBatchDayKey == dayKey) return;
    try {
      final batch = await aiClient.ensureDailyCards(serverUrl: serverUrl, token: token);
      _emit(_status.copyWith(
        dailyBatchStatus: batch.status,
        dailyBatchError: batch.error,
        clearDailyBatchError: batch.error == null,
      ));
      if (batch.status == 'ready' || batch.status == 'skipped') {
        _ensuredBatchDayKey = dayKey;
        if (batch.status == 'ready') {
          await _pullAll(serverUrl, token);
        }
      }
    } catch (e) {
      _emit(_status.copyWith(dailyBatchStatus: 'failed', dailyBatchError: '$e'));
    }
  }

  /// 手动重试当日新卡生成（模型超时或结构错误后由用户触发）。
  Future<DailyBatchStatus?> retryDailyCards() async {
    final token = activeToken;
    if (!_status.isBound || token == null) return null;
    _ensuredBatchDayKey = null;
    final res = await aiClient.ensureDailyCards(serverUrl: _status.serverUrl, token: token);
    _emit(_status.copyWith(
      dailyBatchStatus: res.status,
      dailyBatchError: res.error,
      clearDailyBatchError: res.error == null,
    ));
    if (res.status == 'ready') {
      await syncNow(ensureDailyCards: false);
    }
    return res;
  }

  /// 提交代码到后端审查并拉取生成的针对性追加卡。
  Future<CodeReviewResult> submitCodeForReview({
    required String submissionId,
    required String language,
    required String code,
    String? taskTitle,
  }) async {
    final token = activeToken;
    if (!_status.isBound || token == null) {
      throw SyncApiException(0, '请先在设置中绑定同步服务');
    }
    // 先把 code_submission 推送上去，保证服务端能同步更新其 review_text
    await syncNow(ensureDailyCards: false);
    final res = await aiClient.reviewCode(
      serverUrl: _status.serverUrl,
      token: token,
      submissionId: submissionId,
      language: language,
      code: code,
      taskTitle: taskTitle,
    );
    await syncNow(ensureDailyCards: false);
    return res;
  }

  /// 调用学习助手（最小提示、概念解释、追赶建议）。
  Future<String> askAssistant({
    required AssistantKind kind,
    required String question,
    Map<String, Object?>? context,
  }) async {
    final token = activeToken;
    if (!_status.isBound || token == null) {
      throw SyncApiException(0, '请先在设置中绑定同步服务以使用学习助手');
    }
    return aiClient.assist(
      serverUrl: _status.serverUrl,
      token: token,
      kind: kind,
      question: question,
      context: context,
    );
  }

  /// 解决冲突：采用服务端版本，丢弃该记录的本地冲突修改。
  Future<void> resolveConflictUseServer(String entity, String recordId) async {
    final c = db.conflicts().where((x) => x['entity'] == entity && x['record_id'] == recordId).firstOrNull;
    if (c == null) return;
    final serverVersion = c['server_version'] as int;
    final serverJson = c['server_json'] as String?;
    final serverData = serverJson == null || serverJson == 'null'
        ? null
        : (jsonDecode(serverJson) as Map?)?.cast<String, Object?>();

    db.transaction(() {
      db.db.execute('DELETE FROM sync_outbox WHERE entity=? AND record_id=?', [entity, recordId]);
      db.deleteConflict(entity, recordId);
      db.applyServerRecord(entity, recordId, serverVersion, serverData == null, serverData);
    });
    _refreshCounters();
  }

  /// 解决冲突：保留本机修改，并基于服务端最新版本重新提交覆盖。
  Future<void> resolveConflictKeepLocal(String entity, String recordId) async {
    final c = db.conflicts().where((x) => x['entity'] == entity && x['record_id'] == recordId).firstOrNull;
    if (c == null) return;
    final serverVersion = c['server_version'] as int;
    final source = c['source'] as String? ?? 'sync';

    db.transaction(() {
      db.deleteConflict(entity, recordId);
      if (source == 'sync') {
        db.setServerVersion(entity, recordId, serverVersion);
        db.db.execute("UPDATE sync_outbox SET state='pending' WHERE entity=? AND record_id=?", [entity, recordId]);
        db.markChanged('sync_outbox');
      }
    });
    _refreshCounters();
    if (_status.isBound && source == 'sync') {
      await syncNow(ensureDailyCards: false);
    }
  }

  void clearNotice() {
    if (_status.lastNotice != null) _emit(_status.copyWith(clearNotice: true));
  }

  @override
  void dispose() {
    _disposed = true;
    _debounce?.cancel();
    _reconnectTimer?.cancel();
    unawaited(_dbSub?.cancel());
    unawaited(_closeSse());
    super.dispose();
  }
}
