import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// 同步接口异常。
class SyncApiException implements Exception {
  SyncApiException(this.statusCode, this.message, {this.code});

  final int statusCode;
  final String message;
  final String? code;

  bool get isUnauthorized => statusCode == 401;

  @override
  String toString() => 'SyncApiException($statusCode): $message';
}

class PairResult {
  const PairResult({
    required this.token,
    required this.deviceId,
    required this.accountId,
    required this.accountName,
  });

  final String token;
  final String deviceId;
  final String accountId;
  final String accountName;
}

class ServerAccountInfo {
  const ServerAccountInfo({
    required this.accountId,
    required this.accountName,
    required this.deviceId,
    required this.head,
    required this.dayKey,
    this.capabilities = const {},
  });

  final String accountId;
  final String accountName;
  final String deviceId;
  final int head;
  final int dayKey;
  final Set<String> capabilities;
}

class ServerRecord {
  const ServerRecord({
    required this.entity,
    required this.id,
    required this.version,
    required this.deleted,
    required this.data,
    this.seq,
  });

  final String entity;
  final String id;
  final int version;
  final bool deleted;
  final Map<String, Object?>? data;
  final int? seq;

  factory ServerRecord.fromJson(Map<String, Object?> j) => ServerRecord(
        entity: j['entity'] as String,
        id: j['id'] as String,
        version: (j['version'] as num?)?.toInt() ?? 0,
        deleted: j['deleted'] == true || j['deleted'] == 1,
        data: (j['data'] as Map?)?.cast<String, Object?>(),
        seq: (j['seq'] as num?)?.toInt(),
      );
}

class PushOpResult {
  const PushOpResult({
    required this.opId,
    required this.status,
    this.version,
    this.stateVersion,
    this.duplicate = false,
    this.deduplicated = false,
    this.blocked = false,
    this.message,
    this.records = const [],
  });

  final String opId;

  /// `ok`、`conflict`、`superseded`、`rejected`。
  final String status;
  final int? version;
  final int? stateVersion;
  final bool duplicate;
  final bool deduplicated;
  final bool blocked;
  final String? message;
  final List<ServerRecord> records;

  factory PushOpResult.fromJson(Map<String, Object?> j) => PushOpResult(
        opId: j['op_id'] as String,
        status: j['status'] as String,
        version: (j['version'] as num?)?.toInt(),
        stateVersion: (j['state_version'] as num?)?.toInt(),
        duplicate: j['duplicate'] == true,
        deduplicated: j['deduplicated'] == true,
        blocked: j['blocked'] == true,
        message: j['message'] as String?,
        records: [
          for (final r in (j['records'] as List? ?? const []))
            ServerRecord.fromJson((r as Map).cast<String, Object?>()),
        ],
      );
}

class PullResult {
  const PullResult({
    required this.changes,
    required this.cursor,
    required this.more,
    required this.head,
  });

  final List<ServerRecord> changes;
  final int cursor;
  final bool more;
  final int head;
}

class SyncEvent {
  const SyncEvent({required this.event, required this.data});
  final String event;
  final Map<String, Object?> data;
}

/// 已打开的 SSE 实时通知连接句柄。
class SyncEventHandle {
  SyncEventHandle(this._close);
  final Future<void> Function() _close;
  bool _closed = false;

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _close();
  }
}

/// 规范主机、默认端口与路径，拒绝作为账号身份不明确的地址片段。
String normalizeServerUrl(String url) {
  final parsed = Uri.tryParse(url.trim());
  if (parsed == null || (parsed.scheme != 'https' && parsed.scheme != 'http') ||
      !parsed.hasAuthority || parsed.host.isEmpty || parsed.userInfo.isNotEmpty ||
      parsed.hasQuery || parsed.hasFragment) {
    return '';
  }
  return parsed.normalizePath().toString().replaceAll(RegExp(r'/+$'), '');
}

/// 版本化同步 HTTP + SSE 客户端（JSON 请求复用持久连接池，SSE 带心跳超时看门狗）。
class SyncClient {
  SyncClient({
    http.Client Function()? clientFactory,
    this.requestTimeout = const Duration(seconds: 20),
    this.sseIdleTimeout = const Duration(seconds: 65),
  })  : _customClientFactory = clientFactory,
        _clientFactory = clientFactory ?? http.Client.new;

  final http.Client Function()? _customClientFactory;
  final http.Client Function() _clientFactory;
  final Duration requestTimeout;

  /// SSE 心跳超时阈值（服务端默认每 25s 发送 `: ping`）；超时后判定连接半开并主动触发重连。
  final Duration? sseIdleTimeout;

  http.Client? _sharedClient;
  bool _closed = false;

  /// 丢弃可能已半开的复用连接（如息屏/切网恢复前台时），下次请求会自动重建连接池。
  void resetConnections() {
    final client = _sharedClient;
    _sharedClient = null;
    client?.close();
  }

  /// 释放复用的 HTTP 连接池。
  void close() {
    _closed = true;
    resetConnections();
  }

  Future<Map<String, Object?>> healthz(String serverUrl) =>
      _jsonRequest(serverUrl, 'GET', '/healthz');

  Future<PairResult> pair({
    required String serverUrl,
    required String code,
    required String deviceName,
  }) async {
    final body = await _jsonRequest(
      serverUrl,
      'POST',
      '/v1/pair',
      body: {'code': code.trim(), 'device_name': deviceName},
    );
    final acc = (body['account'] as Map).cast<String, Object?>();
    return PairResult(
      token: body['token'] as String,
      deviceId: body['device_id'] as String,
      accountId: acc['id'] as String,
      accountName: acc['name'] as String,
    );
  }

  Future<ServerAccountInfo> me({required String serverUrl, required String token}) async {
    final body = await _jsonRequest(serverUrl, 'GET', '/v1/me', token: token);
    final acc = (body['account'] as Map).cast<String, Object?>();
    return ServerAccountInfo(
      accountId: acc['id'] as String,
      accountName: acc['name'] as String,
      deviceId: body['device_id'] as String,
      head: (body['head'] as num?)?.toInt() ?? 0,
      dayKey: (body['day_key'] as num?)?.toInt() ?? 0,
      capabilities: {
        for (final entry in (body['capabilities'] as Map? ?? const {}).entries)
          if (entry.value == true && entry.key is String) entry.key as String,
      },
    );
  }

  Future<List<PushOpResult>> push({
    required String serverUrl,
    required String token,
    required List<Map<String, Object?>> ops,
  }) async {
    final body = await _jsonRequest(
      serverUrl,
      'POST',
      '/v1/sync/push',
      token: token,
      body: {'ops': ops},
    );
    return [
      for (final r in (body['results'] as List? ?? const []))
        PushOpResult.fromJson((r as Map).cast<String, Object?>()),
    ];
  }

  Future<PullResult> pull({
    required String serverUrl,
    required String token,
    required int since,
    int limit = 500,
  }) async {
    final body = await _jsonRequest(
      serverUrl,
      'GET',
      '/v1/sync/pull?since=$since&limit=$limit',
      token: token,
    );
    return PullResult(
      changes: [
        for (final c in (body['changes'] as List? ?? const []))
          ServerRecord.fromJson((c as Map).cast<String, Object?>()),
      ],
      cursor: (body['cursor'] as num?)?.toInt() ?? since,
      more: body['more'] == true,
      head: (body['head'] as num?)?.toInt() ?? 0,
    );
  }

  /// 建立 SSE 实时变更通知连接。调用方通过返回的句柄取消订阅。
  SyncEventHandle connectEvents({
    required String serverUrl,
    required String token,
    required void Function(SyncEvent event) onEvent,
    required void Function(Object error) onError,
    required void Function() onDone,
  }) {
    final client = _clientFactory();
    StreamSubscription<String>? sub;
    Timer? idleTimer;
    var closed = false;

    void cancelIdleTimer() {
      idleTimer?.cancel();
      idleTimer = null;
    }

    void resetIdleTimer() {
      cancelIdleTimer();
      final limit = sseIdleTimeout;
      if (closed || limit == null || limit <= Duration.zero) return;
      idleTimer = Timer(limit, () {
        if (closed) return;
        closed = true;
        cancelIdleTimer();
        unawaited(sub?.cancel());
        client.close();
        onError(TimeoutException('实时连接心跳超时'));
      });
    }

    Future<void> start() async {
      try {
        final uri = Uri.parse('${normalizeServerUrl(serverUrl)}/v1/events');
        final req = http.Request('GET', uri)
          ..headers['authorization'] = 'Bearer $token'
          ..headers['accept'] = 'text/event-stream';
        final resp = await client.send(req).timeout(requestTimeout);
        if (closed) {
          client.close();
          return;
        }
        if (resp.statusCode != 200) {
          final text = await resp.stream.bytesToString();
          String msg = '实时通知连接失败 (${resp.statusCode})';
          try {
            final j = jsonDecode(text);
            if (j is Map && j['error'] is String) msg = j['error'] as String;
          } catch (_) {}
          onError(SyncApiException(resp.statusCode, msg));
          client.close();
          return;
        }

        resetIdleTimer();
        var buf = '';
        sub = resp.stream.transform(utf8.decoder).listen(
          (chunk) {
            if (closed) return;
            resetIdleTimer();
            buf += chunk.replaceAll('\r\n', '\n');
            while (true) {
              final idx = buf.indexOf('\n\n');
              if (idx < 0) break;
              final block = buf.substring(0, idx);
              buf = buf.substring(idx + 2);
              if (block.trim().isEmpty || block.startsWith(':')) continue;
              var eventName = 'message';
              final dataLines = <String>[];
              for (final line in block.split('\n')) {
                if (line.startsWith('event:')) {
                  eventName = line.substring(6).trim();
                } else if (line.startsWith('data:')) {
                  dataLines.add(line.substring(5).trim());
                }
              }
              if (dataLines.isEmpty) continue;
              try {
                final decoded = jsonDecode(dataLines.join('\n'));
                final map = decoded is Map ? decoded.cast<String, Object?>() : <String, Object?>{};
                onEvent(SyncEvent(event: eventName, data: map));
              } catch (_) {
                // 忽略格式异常的事件载荷
              }
            }
          },
          onError: (Object e) {
            cancelIdleTimer();
            client.close();
            if (!closed) {
              closed = true;
              onError(e);
            }
          },
          onDone: () {
            cancelIdleTimer();
            client.close();
            if (!closed) {
              closed = true;
              onDone();
            }
          },
          cancelOnError: true,
        );
      } catch (e) {
        cancelIdleTimer();
        client.close();
        if (!closed) {
          closed = true;
          onError(e);
        }
      }
    }

    unawaited(start());

    return SyncEventHandle(() async {
      closed = true;
      cancelIdleTimer();
      await sub?.cancel();
      client.close();
    });
  }

  /// 供同包下 AI 客户端复用的 JSON 请求方法。
  Future<Map<String, Object?>> jsonRequest(
    String serverUrl,
    String method,
    String path, {
    String? token,
    Map<String, Object?>? body,
    Duration? timeout,
  }) =>
      _jsonRequest(serverUrl, method, path, token: token, body: body, timeout: timeout);

  Future<Map<String, Object?>> _jsonRequest(
    String serverUrl,
    String method,
    String path, {
    String? token,
    Map<String, Object?>? body,
    Duration? timeout,
  }) async {
    final base = normalizeServerUrl(serverUrl);
    if (base.isEmpty) throw SyncApiException(0, '未配置同步服务地址');
    final uri = Uri.parse('$base$path');
    final ownClient = _customClientFactory != null || _closed;
    final client = ownClient ? _clientFactory() : (_sharedClient ??= http.Client());
    try {
      final headers = <String, String>{
        'accept': 'application/json',
        if (body != null) 'content-type': 'application/json; charset=utf-8',
        if (token != null && token.isNotEmpty) 'authorization': 'Bearer $token',
      };
      final http.Response resp;
      final limit = timeout ?? requestTimeout;
      if (method == 'POST') {
        resp = await client.post(uri, headers: headers, body: jsonEncode(body ?? const {})).timeout(limit);
      } else {
        resp = await client.get(uri, headers: headers).timeout(limit);
      }
      Map<String, Object?>? decoded;
      if (resp.body.isNotEmpty) {
        try {
          final v = jsonDecode(resp.body);
          if (v is Map) decoded = v.cast<String, Object?>();
        } catch (_) {}
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        final msg = (decoded?['error'] as String?) ?? '请求失败 (${resp.statusCode})';
        throw SyncApiException(resp.statusCode, msg, code: decoded?['code'] as String?);
      }
      return decoded ?? const {};
    } finally {
      if (ownClient) client.close();
    }
  }
}
