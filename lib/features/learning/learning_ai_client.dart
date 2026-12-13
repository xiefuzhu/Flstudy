import '../sync/sync_client.dart';

/// 每日出卡批次状态。
class DailyBatchStatus {
  const DailyBatchStatus({
    required this.dayKey,
    required this.status,
    required this.cardIds,
    this.error,
    this.attempts = 0,
  });

  final int dayKey;

  /// `ready`、`generating`、`skipped`（推迟当天）、`failed`、`missing`。
  final String status;
  final List<String> cardIds;
  final String? error;
  final int attempts;

  factory DailyBatchStatus.fromJson(Map<String, Object?> j) => DailyBatchStatus(
        dayKey: (j['day_key'] as num?)?.toInt() ?? 0,
        status: j['status'] as String? ?? 'missing',
        cardIds: [for (final id in (j['card_ids'] as List? ?? const [])) id as String],
        error: j['error'] as String?,
        attempts: (j['attempts'] as num?)?.toInt() ?? 0,
      );
}

/// 代码审查与针对性追加卡结果。
class CodeReviewResult {
  const CodeReviewResult({
    required this.review,
    required this.cardIds,
    required this.dayKey,
  });

  final String review;
  final List<String> cardIds;
  final int dayKey;

  factory CodeReviewResult.fromJson(Map<String, Object?> j) => CodeReviewResult(
        review: j['review'] as String? ?? '',
        cardIds: [for (final id in (j['card_ids'] as List? ?? const [])) id as String],
        dayKey: (j['day_key'] as num?)?.toInt() ?? 0,
      );
}

enum AssistantKind {
  hint('hint', '最小提示'),
  explain('explain', '概念解释'),
  catchup('catchup', '追赶建议');

  const AssistantKind(this.apiValue, this.label);
  final String apiValue;
  final String label;
}

/// 应用内学习 AI 客户端：调用自托管后端（使用相同的设备令牌和账号上下文）。
class LearningAiClient {
  LearningAiClient(this._syncClient, {this.aiTimeout = const Duration(seconds: 210)});

  final SyncClient _syncClient;
  final Duration aiTimeout;

  /// 检查或兜底触发当日 10 张新卡生成。
  Future<DailyBatchStatus> ensureDailyCards({
    required String serverUrl,
    required String token,
  }) async {
    final j = await _syncClient.jsonRequest(
      serverUrl,
      'POST',
      '/v1/daily-cards/ensure',
      token: token,
      body: const {},
      timeout: aiTimeout,
    );
    return DailyBatchStatus.fromJson(j);
  }

  /// 提交独立编码审查，按发现的问题追加针对性卡片（不计入每日 10 张）。
  Future<CodeReviewResult> reviewCode({
    required String serverUrl,
    required String token,
    required String submissionId,
    required String language,
    required String code,
    String? taskTitle,
  }) async {
    final j = await _syncClient.jsonRequest(
      serverUrl,
      'POST',
      '/v1/code-review',
      token: token,
      body: {
        'submission_id': submissionId,
        'language': language,
        'code': code,
        'task_title': ?taskTitle,
      },
      timeout: aiTimeout,
    );
    return CodeReviewResult.fromJson(j);
  }

  /// 学习助手：概念解释、最小提示或追赶建议。
  Future<String> assist({
    required String serverUrl,
    required String token,
    required AssistantKind kind,
    required String question,
    Map<String, Object?>? context,
  }) async {
    final j = await _syncClient.jsonRequest(
      serverUrl,
      'POST',
      '/v1/assistant',
      token: token,
      body: {
        'kind': kind.apiValue,
        'question': question,
        'context': ?context,
      },
      timeout: aiTimeout,
    );
    return (j['text'] as String? ?? '').trim();
  }
}
