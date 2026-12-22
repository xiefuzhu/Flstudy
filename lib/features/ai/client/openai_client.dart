import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../../../core/log.dart';

enum AiErrorKind { unauthorized, rateLimited, network, timeout, server, invalidResponse, cancelled }

class AiException implements Exception {
  const AiException(this.kind, this.message, {this.statusCode});

  final AiErrorKind kind;
  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

class ToolCallSpec {
  const ToolCallSpec({
    required this.id,
    required this.name,
    required this.arguments,
  });

  final String id;
  final String name;
  final String arguments;

  Map<String, dynamic> toOpenAiJson() => {
        'id': id,
        'type': 'function',
        'function': {
          'name': name,
          'arguments': arguments,
        },
      };
}

class ChatDelta {
  const ChatDelta({
    this.content = '',
    this.reasoning = '',
    this.toolCalls = const [],
    this.finishReason,
  });
  final String content;
  final String reasoning;
  final List<ToolCallSpec> toolCalls;
  final String? finishReason;
}

class EmbedResponse {
  const EmbedResponse({required this.vectors, required this.dim, required this.elapsedMs});
  final List<Float32List> vectors;
  final int dim;
  final int elapsedMs;
}

class AiCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void onCancel(void Function() cb) {
    if (_cancelled) {
      cb();
    } else {
      _listeners.add(cb);
    }
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final cb in List<void Function()>.of(_listeners)) {
      try {
        cb();
      } catch (_) {}
    }
    _listeners.clear();
  }
}

/// OpenAI-compatible HTTP client (`/models`, `/chat/completions`, `/embeddings`).
class OpenAiClient {
  OpenAiClient({http.Client? httpClient}) : _injected = httpClient;

  final http.Client? _injected;

  static String normalizeBaseUrl(String baseUrl) {
    var u = baseUrl.trim();
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    return u;
  }

  static bool isLocalBaseUrl(String baseUrl) {
    final host = Uri.tryParse(baseUrl.trim())?.host.toLowerCase();
    return host == 'localhost' || host == '127.0.0.1' || host == '::1' || host == '0.0.0.0';
  }

  Map<String, String> _headers(String apiKey) => {
        'Content-Type': 'application/json',
        if (apiKey.trim().isNotEmpty) 'Authorization': 'Bearer ${apiKey.trim()}',
      };

  http.Client _makeClient() => _injected ?? http.Client();

  void _maybeClose(http.Client c) {
    if (_injected == null) c.close();
  }

  /// `GET {baseUrl}/models`
  Future<List<String>> listModels({required String baseUrl, required String apiKey}) async {
    final base = normalizeBaseUrl(baseUrl);
    if (base.isEmpty) throw const AiException(AiErrorKind.invalidResponse, '请先填写 Base URL');
    final client = _makeClient();
    try {
      final resp = await client
          .get(Uri.parse('$base/models'), headers: _headers(apiKey))
          .timeout(const Duration(seconds: 15));
      final responseBody = utf8.decode(resp.bodyBytes, allowMalformed: true);
      _checkStatus(resp.statusCode, responseBody);
      final decoded = jsonDecode(responseBody);
      final data = decoded is Map ? decoded['data'] : null;
      if (data is! List) {
        throw const AiException(AiErrorKind.invalidResponse, '模型列表响应格式无效');
      }
      final ids = <String>[];
      for (final item in data) {
        if (item is Map && item['id'] is String) ids.add(item['id'] as String);
      }
      ids.sort();
      return ids;
    } on AiException {
      rethrow;
    } on TimeoutException {
      throw const AiException(AiErrorKind.timeout, '获取模型列表超时，请检查网络或 Base URL');
    } on SocketException catch (e) {
      throw AiException(AiErrorKind.network, '网络连接失败：${e.message}');
    } on http.ClientException catch (e) {
      throw AiException(AiErrorKind.network, '网络请求失败：${e.message}');
    } catch (e) {
      throw AiException(AiErrorKind.invalidResponse, '解析模型列表失败：$e');
    } finally {
      _maybeClose(client);
    }
  }

  /// Non-streaming chat completion (used for query rewrite, web search delegation & test connection).
  Future<String> chatComplete({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<Map<String, String>> messages,
    double temperature = 0.0,
    int maxTokens = 512,
    Duration timeout = const Duration(seconds: 30),
    Map<String, dynamic>? extraBody,
    AiCancelToken? cancelToken,
  }) async {
    final base = normalizeBaseUrl(baseUrl);
    final client = _makeClient();
    var closed = false;
    void closeClient() {
      if (!closed) {
        closed = true;
        _maybeClose(client);
      }
    }

    cancelToken?.onCancel(closeClient);
    try {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiException(AiErrorKind.cancelled, '已停止生成');
      }
      final payload = <String, dynamic>{
        'model': model,
        'messages': messages,
        'temperature': temperature,
        if (maxTokens > 0) 'max_tokens': maxTokens,
        'stream': false,
        ...?extraBody,
      };
      final body = jsonEncode(payload);
      final resp = await client
          .post(Uri.parse('$base/chat/completions'), headers: _headers(apiKey), body: body)
          .timeout(timeout);
      if (cancelToken?.isCancelled ?? false) {
        throw const AiException(AiErrorKind.cancelled, '已停止生成');
      }
      final responseBody = utf8.decode(resp.bodyBytes, allowMalformed: true);
      _checkStatus(resp.statusCode, responseBody);
      final decoded = jsonDecode(responseBody);
      final choices = decoded is Map ? decoded['choices'] : null;
      if (choices is List && choices.isNotEmpty && choices.first is Map) {
        final first = choices.first as Map;
        final msg = first['message'];
        if (msg is Map) {
          final extracted = _extractMessageText(msg['content']);
          if (extracted.isNotEmpty) return extracted;
          // 某些思考/联网中转模型在非流式模式下仅填充 reasoning_content 或 reasoning
          final fallbackReasoning = _extractMessageText(msg['reasoning_content'] ?? msg['reasoning']);
          if (fallbackReasoning.isNotEmpty) return fallbackReasoning;
        }
        final legacyText = _extractMessageText(first['text']);
        if (legacyText.isNotEmpty) return legacyText;
      }
      return '';
    } on AiException {
      rethrow;
    } on TimeoutException {
      throw const AiException(AiErrorKind.timeout, '对话模型请求超时');
    } on SocketException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiException(AiErrorKind.cancelled, '已停止生成');
      }
      throw AiException(AiErrorKind.network, '网络连接失败：${e.message}');
    } on http.ClientException catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiException(AiErrorKind.cancelled, '已停止生成');
      }
      throw AiException(AiErrorKind.network, '网络请求失败：${e.message}');
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) {
        throw const AiException(AiErrorKind.cancelled, '已停止生成');
      }
      throw AiException(AiErrorKind.invalidResponse, '解析对话响应失败：$e');
    } finally {
      closeClient();
    }
  }

  /// 兼容 OpenAI 字符串 `content` 与多段 `[{"type":"text","text":"..."}]` 数组响应。
  static String _extractMessageText(Object? raw) {
    if (raw is String) return raw;
    if (raw is List) {
      final buf = StringBuffer();
      for (final part in raw) {
        if (part is String) {
          buf.write(part);
        } else if (part is Map) {
          final text = part['text'] ?? part['content'];
          if (text is String) buf.write(text);
        }
      }
      return buf.toString();
    }
    return '';
  }

  /// Tests chat model connection with a 1-token ping and returns latency in ms.
  Future<int> testChat({
    required String baseUrl,
    required String apiKey,
    required String model,
    Map<String, dynamic>? extraBody,
  }) async {
    final sw = Stopwatch()..start();
    await chatComplete(
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: model,
      messages: const [
        {'role': 'user', 'content': 'ping'},
      ],
      temperature: 0,
      maxTokens: 1,
      timeout: const Duration(seconds: 20),
      extraBody: extraBody,
    );
    sw.stop();
    return sw.elapsedMilliseconds;
  }

  /// Streaming SSE chat completion (spec 06 §7), supporting OpenAI-compatible `tools`.
  /// Timeouts: 10s connect, 60s first chunk, 5m total.
  Stream<ChatDelta> streamChat({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<Map<String, dynamic>> messages,
    List<Map<String, dynamic>>? tools,
    String? toolChoice,
    double temperature = 0.2,
    int maxTokens = 0,
    String? reasoningEffort,
    AiCancelToken? cancelToken,
  }) async* {
    final base = normalizeBaseUrl(baseUrl);
    final client = _makeClient();
    final deadline = DateTime.now().add(const Duration(minutes: 15));
    var closed = false;
    void closeClient() {
      if (!closed) {
        closed = true;
        _maybeClose(client);
      }
    }

    cancelToken?.onCancel(closeClient);

    try {
      final payload = <String, dynamic>{
        'model': model,
        'messages': messages,
        'temperature': temperature,
        if (maxTokens > 0) 'max_tokens': maxTokens,
        'stream': true,
      };
      if (tools != null && tools.isNotEmpty) {
        payload['tools'] = tools;
        payload['tool_choice'] = (toolChoice != null && toolChoice.isNotEmpty) ? toolChoice : 'auto';
      }
      if (reasoningEffort != null && reasoningEffort.isNotEmpty && reasoningEffort != 'auto') {
        payload['reasoning_effort'] = reasoningEffort;
      }
      final req = http.Request('POST', Uri.parse('$base/chat/completions'))
        ..headers.addAll(_headers(apiKey))
        ..headers['Accept'] = 'text/event-stream'
        ..body = jsonEncode(payload);

      // 长上下文 prefill 或推理模型首包响应头耗时较长，放宽至 120 秒避免误超时
      final streamed = await client.send(req).timeout(const Duration(seconds: 120));
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        final errBody = await streamed.stream.bytesToString().timeout(const Duration(seconds: 5), onTimeout: () => '');
        _checkStatus(streamed.statusCode, errBody);
      }

      var gotFirstChunk = false;
      var completed = false;
      String? lastFinishReason;
      final toolAcc = <int, ({String id, String name, StringBuffer args})>{};
      final nonSseBuf = StringBuffer();
      var sawSseData = false;
      final lineStream = streamed.stream
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter());
      final iter = StreamIterator<String>(lineStream);

      while (true) {
        if (cancelToken?.isCancelled ?? false) {
          throw const AiException(AiErrorKind.cancelled, '已停止生成');
        }
        final remaining = deadline.difference(DateTime.now());
        if (remaining <= Duration.zero) {
          throw const AiException(AiErrorKind.timeout, '生成总时长超过 15 分钟，已超时');
        }
        final idleLimit = gotFirstChunk ? const Duration(seconds: 90) : const Duration(seconds: 120);
        final stepTimeout = remaining < idleLimit ? remaining : idleLimit;

        final hasNext = await iter.moveNext().timeout(stepTimeout);
        if (!hasNext) break;

        final line = iter.current.trim();
        if (line.isEmpty || line.startsWith(':')) continue;
        if (!line.startsWith('data:')) {
          if (!sawSseData) nonSseBuf.writeln(line);
          continue;
        }
        sawSseData = true;
        final dataStr = line.substring(5).trim();
        if (dataStr == '[DONE]') {
          completed = true;
          break;
        }

        Object? decoded;
        try {
          decoded = jsonDecode(dataStr);
        } catch (_) {
          continue;
        }
        if (decoded is! Map) continue;
        final choices = decoded['choices'];
        if (choices is! List || choices.isEmpty) continue;
        final first = choices.first;
        if (first is! Map) continue;
        final reason = first['finish_reason'];
        if (reason is String && reason.isNotEmpty) {
          completed = true;
          lastFinishReason = reason;
        }
        final delta = first['delta'] ?? first['message'];
        if (delta is! Map) continue;

        final rawTools = delta['tool_calls'];
        if (rawTools is List) {
          for (var i = 0; i < rawTools.length; i++) {
            final tc = rawTools[i];
            if (tc is! Map) continue;
            gotFirstChunk = true;
            final idx = (tc['index'] as num?)?.toInt() ?? i;
            final prev = toolAcc[idx] ?? (id: '', name: '', args: StringBuffer());
            final nextId = (tc['id'] is String && (tc['id'] as String).isNotEmpty) ? tc['id'] as String : prev.id;
            final fn = tc['function'];
            final nextName = (fn is Map && fn['name'] is String && (fn['name'] as String).isNotEmpty)
                ? fn['name'] as String
                : prev.name;
            if (fn is Map && fn['arguments'] is String) {
              prev.args.write(fn['arguments'] as String);
            }
            toolAcc[idx] = (id: nextId, name: nextName, args: prev.args);
          }
        }

        final content = _extractMessageText(delta['content']);
        final reasoning = _extractMessageText(delta['reasoning_content'] ?? delta['reasoning']);
        if (content.isNotEmpty || reasoning.isNotEmpty) {
          gotFirstChunk = true;
          yield ChatDelta(content: content, reasoning: reasoning);
        }
      }
      await iter.cancel();

      // Fallback when an OpenAI-compatible gateway returns a non-SSE JSON body even with stream=true.
      if (!sawSseData && nonSseBuf.isNotEmpty) {
        try {
          final decoded = jsonDecode(nonSseBuf.toString());
          if (decoded is Map && decoded['choices'] is List && (decoded['choices'] as List).isNotEmpty) {
            final first = (decoded['choices'] as List).first;
            final rawReason = first is Map ? first['finish_reason'] : null;
            if (rawReason is String && rawReason.isNotEmpty) {
              lastFinishReason = rawReason;
            }
            final msg = first is Map ? first['message'] : null;
            if (msg is Map) {
              completed = true;
              final content = _extractMessageText(msg['content']);
              final reasoning = _extractMessageText(msg['reasoning_content'] ?? msg['reasoning']);
              if (content.isNotEmpty || reasoning.isNotEmpty) {
                yield ChatDelta(content: content, reasoning: reasoning);
              }
              final rawTools = msg['tool_calls'];
              if (rawTools is List) {
                for (var i = 0; i < rawTools.length; i++) {
                  final tc = rawTools[i];
                  if (tc is! Map) continue;
                  final fn = tc['function'];
                  if (fn is! Map || fn['name'] is! String) continue;
                  toolAcc[i] = (
                    id: tc['id'] is String ? tc['id'] as String : 'call_$i',
                    name: fn['name'] as String,
                    args: StringBuffer(fn['arguments'] is String ? fn['arguments'] as String : '{}'),
                  );
                }
              }
            }
          }
        } catch (_) {}
      }

      var emittedFinishReason = false;
      if (toolAcc.isNotEmpty) {
        final orderedKeys = toolAcc.keys.toList()..sort();
        final specs = <ToolCallSpec>[
          for (final k in orderedKeys)
            if (toolAcc[k]!.name.isNotEmpty)
              ToolCallSpec(
                id: toolAcc[k]!.id.isNotEmpty ? toolAcc[k]!.id : 'call_$k',
                name: toolAcc[k]!.name,
                arguments: toolAcc[k]!.args.isEmpty ? '{}' : toolAcc[k]!.args.toString(),
              ),
        ];
        if (specs.isNotEmpty) {
          completed = true;
          emittedFinishReason = lastFinishReason != null;
          yield ChatDelta(toolCalls: specs, finishReason: lastFinishReason);
        }
      }

      if (!completed) throw const AiException(AiErrorKind.invalidResponse, '回答流在完成前中断，请重试');
      if (!emittedFinishReason && lastFinishReason != null) {
        yield ChatDelta(finishReason: lastFinishReason);
      }
    } on AiException {
      rethrow;
    } on TimeoutException {
      throw const AiException(AiErrorKind.timeout, '模型响应超时，请稍后重试');
    } on SocketException catch (e) {
      if (cancelToken?.isCancelled ?? false) throw const AiException(AiErrorKind.cancelled, '已停止生成');
      throw AiException(AiErrorKind.network, '网络连接失败：${e.message}');
    } on http.ClientException catch (e) {
      if (cancelToken?.isCancelled ?? false) throw const AiException(AiErrorKind.cancelled, '已停止生成');
      throw AiException(AiErrorKind.network, '网络请求失败：${e.message}');
    } catch (e) {
      if (cancelToken?.isCancelled ?? false) throw const AiException(AiErrorKind.cancelled, '已停止生成');
      Log.error('streamChat error', e);
      throw AiException(AiErrorKind.network, '请求异常：$e');
    } finally {
      closeClient();
    }
  }

  /// `POST {baseUrl}/embeddings` (spec 06 §6.3).
  Future<EmbedResponse> embed({
    required String baseUrl,
    required String apiKey,
    required String model,
    required List<String> inputs,
  }) async {
    final base = normalizeBaseUrl(baseUrl);
    if (inputs.isEmpty) return const EmbedResponse(vectors: [], dim: 0, elapsedMs: 0);
    final sw = Stopwatch()..start();
    final client = _makeClient();
    try {
      final resp = await client
          .post(
            Uri.parse('$base/embeddings'),
            headers: _headers(apiKey),
            body: jsonEncode({
              'model': model,
              'input': inputs,
              'encoding_format': 'float',
            }),
          )
          .timeout(const Duration(seconds: 60));
      final responseBody = utf8.decode(resp.bodyBytes, allowMalformed: true);
      _checkStatus(resp.statusCode, responseBody);
      final decoded = jsonDecode(responseBody);
      final data = decoded is Map ? decoded['data'] : null;
      if (data is! List || data.length != inputs.length) {
        throw const AiException(AiErrorKind.invalidResponse, '嵌入接口返回的向量数量与输入不一致');
      }
      // Sort by `index` field when present.
      final ordered = List<Map>.from(data.whereType<Map>())
        ..sort((a, b) => ((a['index'] as num?) ?? 0).compareTo((b['index'] as num?) ?? 0));

      final vectors = <Float32List>[];
      var dim = 0;
      for (final item in ordered) {
        final rawVec = item['embedding'];
        if (rawVec is! List || rawVec.isEmpty) {
          throw const AiException(AiErrorKind.invalidResponse, '嵌入响应缺少 embedding 数组');
        }
        final vec = Float32List(rawVec.length);
        for (var i = 0; i < rawVec.length; i++) {
          vec[i] = (rawVec[i] as num).toDouble();
        }
        dim = vec.length;
        vectors.add(vec);
      }
      sw.stop();
      return EmbedResponse(vectors: vectors, dim: dim, elapsedMs: sw.elapsedMilliseconds);
    } on AiException {
      rethrow;
    } on TimeoutException {
      throw const AiException(AiErrorKind.timeout, '嵌入接口请求超时');
    } on SocketException catch (e) {
      throw AiException(AiErrorKind.network, '嵌入接口网络连接失败：${e.message}');
    } on http.ClientException catch (e) {
      throw AiException(AiErrorKind.network, '嵌入接口请求失败：${e.message}');
    } catch (e) {
      throw AiException(AiErrorKind.invalidResponse, '解析嵌入响应失败：$e');
    } finally {
      _maybeClose(client);
    }
  }

  /// Tests embedding connection with `"Flstudy"` and returns `(dim, elapsedMs)`.
  Future<({int dim, int elapsedMs})> testEmbedding({
    required String baseUrl,
    required String apiKey,
    required String model,
  }) async {
    final res = await embed(baseUrl: baseUrl, apiKey: apiKey, model: model, inputs: const ['Flstudy']);
    return (dim: res.dim, elapsedMs: res.elapsedMs);
  }

  void _checkStatus(int status, String body) {
    if (status >= 200 && status < 300) return;
    if (status == 401 || status == 403) {
      throw AiException(AiErrorKind.unauthorized, '认证失败（HTTP $status），请检查 API Key', statusCode: status);
    }
    if (status == 429) {
      throw AiException(AiErrorKind.rateLimited, '请求过于频繁（HTTP 429），请稍后重试', statusCode: status);
    }
    if (status >= 500) {
      throw AiException(AiErrorKind.server, '服务端错误（HTTP $status），请稍后重试', statusCode: status);
    }
    final detail = _errorDetail(status, body);
    throw AiException(AiErrorKind.invalidResponse, '请求失败（HTTP $status）$detail', statusCode: status);
  }

  String _errorDetail(int status, String body) {
    String? message;
    try {
      final j = jsonDecode(body);
      if (j is Map) {
        final error = j['error'];
        final detail = j['detail'];
        final candidates = [
          if (error is Map) error['message'],
          j['message'],
          error,
          detail,
          if (detail is List) ...detail.whereType<Map>().map((item) => item['msg']),
        ];
        message = candidates.whereType<String>().firstWhere((s) => s.trim().isNotEmpty, orElse: () => '');
      } else if (j is String) {
        message = j;
      }
    } on FormatException {
      if (status == 400 && !body.trimLeft().startsWith('<')) message = body;
    }
    if (message == null || message.trim().isEmpty) return '';
    final cleaned = Log.redact(message).replaceAll(RegExp(r'\s+'), ' ').trim();
    final chars = cleaned.runes.take(501).toList();
    final shortened = chars.length <= 500 ? cleaned : '${String.fromCharCodes(chars.take(500))}…';
    return '：$shortened';
  }
}
