import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/learning_day.dart';
import '../flashcards/models.dart';
import '../learning/learning_controller.dart';
import '../learning/learning_repository.dart';
import '../learning/plan_import.dart';
import '../learning/postpone_rules.dart';
import '../learning/route_revision.dart';
import '../settings/credential_store.dart';
import '../settings/settings_controller.dart';
import 'client/openai_client.dart';

/// 已执行或待确认的工具事件摘要（用于在聊天面板展示操作结果卡片）。
class AgentToolEvent {
  const AgentToolEvent({
    required this.toolName,
    required this.summary,
    this.isWrite = false,
    this.isError = false,
  });

  final String toolName;
  final String summary;
  final bool isWrite;
  final bool isError;
}

enum PendingActionStatus { pending, executed, cancelled, failed }

/// 重操作待确认卡片（选项 A：路线导入/修订、进度推迟/暂停/切换等需用户点击确认后才落库）。
class PendingAgentAction {
  const PendingAgentAction({
    required this.id,
    required this.sessionId,
    required this.title,
    required this.description,
    required this.execute,
    this.previewMarkdown,
    this.status = PendingActionStatus.pending,
    this.resultMessage,
  });

  final String id;
  final String sessionId;
  final String title;
  final String description;
  final String? previewMarkdown;
  final String Function(Ref ref) execute;
  final PendingActionStatus status;
  final String? resultMessage;

  PendingAgentAction copyWith({
    PendingActionStatus? status,
    String? resultMessage,
  }) =>
      PendingAgentAction(
        id: id,
        sessionId: sessionId,
        title: title,
        description: description,
        previewMarkdown: previewMarkdown,
        execute: execute,
        status: status ?? this.status,
        resultMessage: resultMessage ?? this.resultMessage,
      );
}

class ToolExecutionResult {
  const ToolExecutionResult({
    required this.payload,
    this.event,
    this.pendingAction,
  });

  final Map<String, Object?> payload;
  final AgentToolEvent? event;
  final PendingAgentAction? pendingAction;
}

/// Flstudy 基础学习 Agent 工具集：
/// - 只读查询：今日概览、路线详情、闪卡检索（自动执行）
/// - 轻写操作：创建卡组、批量新增闪卡、勾选/取消今日 Todo（自动执行并回显结果标签）
/// - 重写操作：生成/导入新路线、修订当前路线、推迟/撤销/暂停/切换路线（先做语法与规则校验，通过后生成待确认卡片）
class LearningAgentToolkit {
  static const List<Map<String, dynamic>> toolDefinitions = [
    {
      'type': 'function',
      'function': {
        'name': 'web_search',
        'description': '委托已配置的联网搜索模型（如 DeepSeek 联网 API）实时上网搜集最新技术文档、概念要点、面试考点或制卡素材。当准备闪卡缺少素材、需要核实最新 API/版本变化、或本地知识库无相关内容时调用。',
        'parameters': {
          'type': 'object',
          'properties': {
            'query': {
              'type': 'string',
              'description': '明确具体的联网搜索问题或主题，例如「Android CameraX KEEP_ONLY_LATEST 原理与面试高频考点」或「FSRS-5 记忆算法核心参数与原理」。',
            },
            'purpose': {
              'type': 'string',
              'enum': ['flashcards', 'fact_check', 'general'],
              'description': '搜集用途：flashcards（整理成适合拆解闪卡的知识点/易错点素材）、fact_check（核验最新文档/版本细节）、general（常规资料检索）。默认 general。',
            },
          },
          'required': ['query'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'get_learning_overview',
        'description': '获取当前学习工作台总览：上海学习日、当前活跃路线进度、今日任务与 Todo 完成状态、已导入的所有路线列表、以及闪卡卡组与今日待复习统计。',
        'parameters': {
          'type': 'object',
          'properties': {},
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'get_route_details',
        'description': '读取指定学习路线（默认当前活跃路线）的各阶段、每日任务与可选原始 Markdown，用于在回答或修订路线前查看现有安排。',
        'parameters': {
          'type': 'object',
          'properties': {
            'version_id': {
              'type': 'string',
              'description': '路线版本 ID；留空表示读取当前活跃路线。',
            },
            'start_day': {
              'type': 'integer',
              'description': '起始 Day 编号（从 1 开始，默认 1）。',
            },
            'end_day': {
              'type': 'integer',
              'description': '结束 Day 编号（默认 30）。',
            },
            'include_markdown': {
              'type': 'boolean',
              'description': '是否返回完整原始 Markdown（要在此基础上修改/修订路线时设为 true）。',
            },
          },
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'list_flashcards',
        'description': '查询闪卡卡组及卡片内容，可按卡组或关键词过滤，用于查看已有闪卡、避免重复出卡。',
        'parameters': {
          'type': 'object',
          'properties': {
            'deck_id': {
              'type': 'string',
              'description': '可选，指定卡组 ID。',
            },
            'query': {
              'type': 'string',
              'description': '可选，按正面、背面或标签搜索关键词。',
            },
            'limit': {
              'type': 'integer',
              'description': '返回卡片上限（默认 20，最大 50）。',
            },
          },
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'create_deck',
        'description': '创建新的闪卡卡组（轻操作，直接执行；若同名卡组已存在则直接返回已有卡组）。',
        'parameters': {
          'type': 'object',
          'properties': {
            'name': {
              'type': 'string',
              'description': '卡组名称，如「DL-反向传播」「Python基础」。',
            },
            'description': {
              'type': 'string',
              'description': '可选，卡组简介。',
            },
          },
          'required': ['name'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'add_flashcards',
        'description': '向指定卡组批量添加一张或多张闪卡（轻操作，直接执行并自动跳过同卡组内重复题面）。',
        'parameters': {
          'type': 'object',
          'properties': {
            'deck_name': {
              'type': 'string',
              'description': '目标卡组名称（若不存在会自动创建；未传 deck_id 时默认写入「学习笔记闪卡」）。',
            },
            'deck_id': {
              'type': 'string',
              'description': '可选，已知的目标卡组 ID。',
            },
            'cards': {
              'type': 'array',
              'description': '要添加的闪卡列表（单次最多 20 张）。',
              'items': {
                'type': 'object',
                'properties': {
                  'front': {'type': 'string', 'description': '卡片正面（问题/提示，建议简洁具体）。'},
                  'back': {'type': 'string', 'description': '卡片背面（答案/推导要点/动手自查步骤）。'},
                  'tags': {
                    'type': 'array',
                    'items': {'type': 'string'},
                    'description': '可选标签数组。',
                  },
                },
                'required': ['front', 'back'],
              },
            },
          },
          'required': ['cards'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'set_todo_done',
        'description': '勾选或取消勾选今日当前任务中的某条非闪卡 Todo（轻操作，直接执行）。',
        'parameters': {
          'type': 'object',
          'properties': {
            'todo_id': {
              'type': 'string',
              'description': 'Todo ID（可从 get_learning_overview 获取）。',
            },
            'todo_title': {
              'type': 'string',
              'description': '若不知 todo_id，可传 Todo 标题进行匹配。',
            },
            'done': {
              'type': 'boolean',
              'description': 'true 表示标记完成，false 表示取消完成。',
            },
          },
          'required': ['done'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'import_learning_route',
        'description': '生成或导入一条新的 Flstudy 学习路线 Markdown（重操作：工具会先做严格格式校验，若格式报错请修正后重调；校验通过后会在界面弹出确认卡片供用户点击确认落库）。',
        'parameters': {
          'type': 'object',
          'properties': {
            'markdown': {
              'type': 'string',
              'description': '严格符合 Flstudy 语法的完整路线 Markdown（含 # 路线名、## 阶段、连续 ### Day 1..N、任务描述、验收：...、以及「- 标题 | 分钟 | 类别」格式的 Todo）。',
            },
            'activate': {
              'type': 'boolean',
              'description': '用户确认后是否立即设为当前活跃路线（默认 true；若只是预导入后续阶段路线可设为 false）。',
            },
            'start_date': {
              'type': 'string',
              'description': '可选开始日，格式 YYYY-MM-DD（默认今天）。',
            },
          },
          'required': ['markdown'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'revise_active_route',
        'description': '修订当前正在执行的学习路线（调整天数、增删任务或修改 Todo 时长），保留已验收进度（重操作：先校验格式并计算差异预览，生成确认卡片由用户确认执行）。调用前请先用 get_route_details(include_markdown: true) 获取原 Markdown。',
        'parameters': {
          'type': 'object',
          'properties': {
            'markdown': {
              'type': 'string',
              'description': '修订后的完整路线 Markdown（尽量保留未变任务的「任务标识：...」或标题以便自动继承验收进度）。',
            },
            'inherit_changed_acceptances': {
              'type': 'boolean',
              'description': '对内容有微调的已匹配任务是否继续继承原验收记录（默认 true）。',
            },
          },
          'required': ['markdown'],
        },
      },
    },
    {
      'type': 'function',
      'function': {
        'name': 'adjust_route_schedule',
        'description': '调整学习路线排期状态：推迟今日一天、撤销今日推迟、暂停学习、恢复学习、切换活跃路线或修改开始日期（重操作：先校验规则，生成确认卡片由用户确认执行）。',
        'parameters': {
          'type': 'object',
          'properties': {
            'action': {
              'type': 'string',
              'enum': ['postpone_today', 'undo_postpone', 'pause', 'resume', 'switch_route', 'set_start_date'],
              'description': '要执行的排期操作类型。',
            },
            'version_id': {
              'type': 'string',
              'description': '当 action 为 switch_route 时必填的目标路线版本 ID。',
            },
            'start_date': {
              'type': 'string',
              'description': '当 action 为 set_start_date 或 switch_route 时可选的开始日（YYYY-MM-DD）。',
            },
            'start_new': {
              'type': 'boolean',
              'description': 'switch_route 时是否开启全新学习实例（默认 false 优先续学已有实例）。',
            },
          },
          'required': ['action'],
        },
      },
    },
  ];

  /// 判断联网搜索模型（如 DeepSeek 联网 API）是否已启用并配置完整。
  static bool isWebSearchReady(Ref ref) {
    final s = ref.read(settingsProvider);
    if (!s.webSearchEnabled) return false;
    final base = s.webSearchBaseUrl.trim();
    final model = s.webSearchModel.trim();
    if (base.isEmpty || model.isEmpty) return false;
    if (OpenAiClient.isLocalBaseUrl(base)) return true;
    final key = ref.read(credentialStoreProvider).read(CredentialStore.webSearchTarget) ?? '';
    return key.trim().isNotEmpty;
  }

  /// 构造简要实时工作台摘要，注入 Agent 系统提示词。
  static String buildWorkspaceSnapshot(Ref ref) {
    final st = ref.read(learningControllerProvider);
    final deckRepo = ref.read(deckRepositoryProvider);
    final decks = deckRepo.decks();
    final counts = deckRepo.cardCounts();
    final stats = st.cardStats;
    final s = ref.read(settingsProvider);
    final webReady = isWebSearchReady(ref);
    final buf = StringBuffer();
    buf.writeln('- 今日上海学习日：${formatDayKey(st.todayKey)}（每天 04:00 换日）');
    buf.writeln(
      webReady
          ? '- 联网搜索模型：已就绪（${s.webSearchModel}，需要最新资料或准备闪卡素材时可调用 web_search）'
          : '- 联网搜索模型：未启用或未配置 API Key（如需联网可提示用户在「设置 → AI → 联网搜索模型」配置 DeepSeek API）',
    );
    if (st.hasPlan && st.plan != null && st.progress != null) {
      final plan = st.plan!;
      final p = st.progress!;
      final d = st.currentDay;
      buf.writeln(
        '- 当前活跃路线：「${plan.title}」（ID: ${plan.id}，共 ${plan.totalDays} 天）｜'
        '开始日 ${formatDayKey(p.startDayKey)}｜计划 Day ${p.plannedDay}｜'
        '实际 ${p.actualDay == null ? "今日已完成" : "Day ${p.actualDay}"}｜'
        '已验收 ${st.acceptedDays.length}/${plan.totalDays}｜落后 ${p.behindDays} 天｜'
        '累计推迟 ${p.postponesUsed} 天（当前连续 ${p.consecutivePostpones}/$kMaxPostponeDays，余 ${p.postponesRemaining}）'
        '${p.paused ? "｜状态：已暂停" : ""}',
      );
      if (d != null) {
        buf.writeln('- 当前展示任务：Day ${d.day} · ${d.title}（阶段：${d.phase}）');
      }
    } else {
      buf.writeln('- 当前活跃路线：无（已导入路线版本数：${st.versions.length}）');
    }
    if (decks.isEmpty) {
      buf.writeln('- 闪卡卡组：暂无卡组');
    } else {
      final summary = decks.take(8).map((d) => '${d.name}(${counts[d.id] ?? 0}张)').join('、');
      buf.writeln('- 闪卡卡组（共 ${decks.length} 个）：$summary');
    }
    if (stats != null) {
      buf.writeln(
        '- 今日闪卡进度：新卡 ${stats.newLearned}/${stats.newTotal}'
        '${stats.manualNew > 0 ? "，自建待学 ${stats.manualNew} 张" : ""}'
        '，到期旧卡待复习 ${stats.oldDue} 张',
      );
    }
    return buf.toString().trim();
  }

  static Future<ToolExecutionResult> execute({
    required Ref ref,
    required String sessionId,
    required ToolCallSpec call,
    OpenAiClient? client,
    AiCancelToken? cancelToken,
  }) async {
    Map<String, Object?> args = const {};
    try {
      final decoded = jsonDecode(call.arguments);
      if (decoded is Map) {
        args = decoded.cast<String, Object?>();
      }
    } catch (e) {
      return ToolExecutionResult(
        payload: {'status': 'error', 'error': '工具参数 JSON 解析失败：$e'},
        event: AgentToolEvent(toolName: call.name, summary: '参数解析失败（${call.name}）', isError: true),
      );
    }

    try {
      if (call.name == 'web_search') {
        return await _webSearch(ref, args, client: client, cancelToken: cancelToken);
      }
      return switch (call.name) {
        'get_learning_overview' => _getLearningOverview(ref),
        'get_route_details' => _getRouteDetails(ref, args),
        'list_flashcards' => _listFlashcards(ref, args),
        'create_deck' => _createDeck(ref, args),
        'add_flashcards' => _addFlashcards(ref, args),
        'set_todo_done' => _setTodoDone(ref, args),
        'import_learning_route' => _importLearningRoute(ref, sessionId, call.id, args),
        'revise_active_route' => _reviseActiveRoute(ref, sessionId, call.id, args),
        'adjust_route_schedule' => _adjustRouteSchedule(ref, sessionId, call.id, args),
        _ => ToolExecutionResult(
            payload: {'status': 'error', 'error': '未知工具：${call.name}'},
            event: AgentToolEvent(toolName: call.name, summary: '未知工具 ${call.name}', isError: true),
          ),
      };
    } on AiException catch (e) {
      if (e.kind == AiErrorKind.cancelled) rethrow;
      return ToolExecutionResult(
        payload: {'status': 'error', 'error': e.message},
        event: AgentToolEvent(toolName: call.name, summary: '${call.name} 失败：${e.message}', isError: true),
      );
    } catch (e) {
      return ToolExecutionResult(
        payload: {'status': 'error', 'error': '$e'},
        event: AgentToolEvent(toolName: call.name, summary: '${call.name} 失败：$e', isError: true),
      );
    }
  }

  static Future<ToolExecutionResult> _webSearch(
    Ref ref,
    Map<String, Object?> args, {
    OpenAiClient? client,
    AiCancelToken? cancelToken,
  }) async {
    final query = (args['query'] as String? ?? '').trim();
    if (query.isEmpty) {
      return const ToolExecutionResult(
        payload: {'status': 'error', 'error': 'query 不能为空'},
        event: AgentToolEvent(toolName: 'web_search', summary: '联网搜索失败：检索词为空', isError: true),
      );
    }
    final s = ref.read(settingsProvider);
    if (!s.webSearchEnabled) {
      return const ToolExecutionResult(
        payload: {
          'status': 'not_configured',
          'error': '联网搜索能力当前已关闭，请前往「设置 → AI → 联网搜索模型」开启。',
        },
        event: AgentToolEvent(toolName: 'web_search', summary: '联网搜索未开启', isError: true),
      );
    }
    final baseUrl = s.webSearchBaseUrl.trim();
    final model = s.webSearchModel.trim();
    final apiKey = ref.read(credentialStoreProvider).read(CredentialStore.webSearchTarget) ?? '';
    final isLocal = OpenAiClient.isLocalBaseUrl(baseUrl);
    if (baseUrl.isEmpty || model.isEmpty || (!isLocal && apiKey.trim().isEmpty)) {
      return const ToolExecutionResult(
        payload: {
          'status': 'not_configured',
          'error': '尚未配置联网搜索模型，请前往「设置 → AI → 联网搜索模型」填写 DeepSeek Base URL、API Key 与模型名称。',
        },
        event: AgentToolEvent(toolName: 'web_search', summary: '未配置联网搜索 API Key', isError: true),
      );
    }

    final purpose = (args['purpose'] as String? ?? 'general').trim();
    final purposePrompt = switch (purpose) {
      'flashcards' => '你的任务是联网搜集并整理用于制作高质量学习闪卡的一手素材：给出准确定义、底层原理、关键对比、易错坑点与高频面试追问，条理清晰并尽量附上参考来源链接。',
      'fact_check' => '你的任务是联网核实最新官方文档、API 变更与准确技术事实，明确指出适用版本与参考来源链接，不要猜测编造。',
      _ => '你的任务是联网检索并提炼准确、权威的最新资料要点，结论清晰并尽量附上关键参考来源。',
    };

    final effectiveClient = client ?? OpenAiClient();
    final extraBody = s.webSearchEnableParam ? const <String, dynamic>{'enable_search': true} : null;
    final answer = await effectiveClient.chatComplete(
      baseUrl: baseUrl,
      apiKey: apiKey,
      model: model,
      messages: [
        {
          'role': 'system',
          'content': '你是具备实时联网能力的资料调研助手，全程使用简体中文。$purposePrompt',
        },
        {'role': 'user', 'content': query},
      ],
      temperature: 0.2,
      maxTokens: 2048,
      timeout: const Duration(seconds: 60),
      extraBody: extraBody,
      cancelToken: cancelToken,
    );

    final trimmed = answer.trim();
    if (trimmed.isEmpty) {
      return const ToolExecutionResult(
        payload: {'status': 'error', 'error': '联网模型未返回有效内容'},
        event: AgentToolEvent(toolName: 'web_search', summary: '联网搜索返回为空', isError: true),
      );
    }
    final shortQuery = query.length > 26 ? '${query.substring(0, 26)}…' : query;
    return ToolExecutionResult(
      payload: {
        'status': 'ok',
        'query': query,
        'provider_model': model,
        'purpose': purpose,
        'content': trimmed,
      },
      event: AgentToolEvent(
        toolName: 'web_search',
        summary: '已联网检索（$model）：$shortQuery',
      ),
    );
  }

  static ToolExecutionResult _getLearningOverview(Ref ref) {
    final st = ref.read(learningControllerProvider);
    final deckRepo = ref.read(deckRepositoryProvider);
    final decks = deckRepo.decks();
    final counts = deckRepo.cardCounts();
    final p = st.progress;
    final plan = st.plan;
    final day = st.currentDay;

    return ToolExecutionResult(
      payload: {
        'status': 'ok',
        'today': formatDayKey(st.todayKey),
        'today_key': st.todayKey,
        'routes': [
          for (final v in st.versions)
            {
              'version_id': v.id,
              'title': v.title,
              'is_active': v.id == st.selection?.versionId,
            },
        ],
        'active_route': plan == null || p == null
            ? null
            : {
                'version_id': plan.id,
                'title': plan.title,
                'total_days': plan.totalDays,
                'start_date': formatDayKey(p.startDayKey),
                'end_date': formatDayKey(p.endDayKey),
                'planned_day': p.plannedDay,
                'actual_day': p.actualDay,
                'accepted_count': st.acceptedDays.length,
                'behind_days': p.behindDays,
                'postpones_used_total': p.postponesUsed,
                'consecutive_postpones': p.consecutivePostpones,
                'consecutive_postpones_remaining': p.postponesRemaining,
                'postponed_today': p.postponedToday,
                'paused': p.paused,
              },
        'current_task': day == null
            ? null
            : {
                'day': day.day,
                'stable_key': day.stableKey,
                'phase': day.phase,
                'title': day.title,
                'description': day.description,
                'acceptance': day.acceptance,
                'milestone': day.milestone,
                'interview': day.interview,
                'todos': [
                  for (final t in day.todos)
                    {
                      'id': t.id,
                      'title': t.title,
                      'minutes': t.minutes,
                      'category': t.category.label,
                      'done': st.todoDone[t.id] ?? false,
                    },
                ],
              },
        'flashcards': {
          'decks': [
            for (final d in decks)
              {
                'id': d.id,
                'name': d.name,
                'description': d.description,
                'card_count': counts[d.id] ?? 0,
              },
          ],
          if (st.cardStats != null)
            'today_stats': {
              'new_learned': st.cardStats!.newLearned,
              'new_total': st.cardStats!.newTotal,
              'old_due': st.cardStats!.oldDue,
              'extra_total': st.cardStats!.extraTotal,
            },
        },
      },
      event: const AgentToolEvent(toolName: 'get_learning_overview', summary: '已读取当前学习进度与闪卡概览'),
    );
  }

  static ToolExecutionResult _getRouteDetails(Ref ref, Map<String, Object?> args) {
    final repo = ref.read(learningRepositoryProvider);
    final st = ref.read(learningControllerProvider);
    final rawVid = (args['version_id'] as String?)?.trim();
    final vid = (rawVid != null && rawVid.isNotEmpty) ? rawVid : st.selection?.versionId;
    if (vid == null) {
      return const ToolExecutionResult(
        payload: {'status': 'error', 'error': '当前没有活跃路线，且未指定 version_id'},
      );
    }
    final plan = repo.planVersion(vid);
    if (plan == null) {
      return ToolExecutionResult(
        payload: {'status': 'error', 'error': '找不到路线版本：$vid'},
      );
    }
    final startDay = ((args['start_day'] as num?)?.toInt() ?? 1).clamp(1, plan.totalDays);
    final endDay = ((args['end_day'] as num?)?.toInt() ?? 30).clamp(startDay, plan.totalDays);
    final includeMd = args['include_markdown'] == true;
    final accepted = repo.acceptedDays(plan.id);

    return ToolExecutionResult(
      payload: {
        'status': 'ok',
        'version_id': plan.id,
        'title': plan.title,
        'total_days': plan.totalDays,
        'days': [
          for (var d = startDay; d <= endDay; d++)
            if (plan.dayAt(d) case final day?)
              {
                'day': day.day,
                'stable_key': day.stableKey,
                'phase': day.phase,
                'title': day.title,
                'description': day.description,
                'acceptance': day.acceptance,
                'accepted': accepted.contains(day.day),
                'milestone': day.milestone,
                'interview': day.interview,
                'todos': [
                  for (final t in day.todos)
                    {'title': t.title, 'minutes': t.minutes, 'category': t.category.label},
                ],
              },
        ],
        if (includeMd) 'source_markdown': plan.sourceMarkdown,
      },
      event: AgentToolEvent(toolName: 'get_route_details', summary: '已读取路线「${plan.title}」（Day $startDay–$endDay）'),
    );
  }

  static ToolExecutionResult _listFlashcards(Ref ref, Map<String, Object?> args) {
    final deckRepo = ref.read(deckRepositoryProvider);
    final deckId = (args['deck_id'] as String?)?.trim();
    final query = (args['query'] as String?)?.trim() ?? '';
    final limit = ((args['limit'] as num?)?.toInt() ?? 20).clamp(1, 50);
    final cards = deckRepo.cards(
      deckId: (deckId != null && deckId.isNotEmpty) ? deckId : null,
      query: query,
    );
    return ToolExecutionResult(
      payload: {
        'status': 'ok',
        'total_matched': cards.length,
        'cards': [
          for (final c in cards.take(limit))
            {
              'id': c.id,
              'deck_id': c.deckId,
              'front': c.front,
              'back': c.back,
              'tags': c.tags,
            },
        ],
      },
      event: AgentToolEvent(toolName: 'list_flashcards', summary: '已检索闪卡（匹配 ${cards.length} 张）'),
    );
  }

  static ToolExecutionResult _createDeck(Ref ref, Map<String, Object?> args) {
    final name = (args['name'] as String? ?? '').trim();
    final desc = (args['description'] as String? ?? '').trim();
    if (name.isEmpty) {
      return const ToolExecutionResult(
        payload: {'status': 'error', 'error': '卡组名称不能为空'},
        event: AgentToolEvent(toolName: 'create_deck', summary: '创建卡组失败：名称为空', isError: true),
      );
    }
    final deckRepo = ref.read(deckRepositoryProvider);
    final existing = deckRepo.decks().where((d) => d.name.toLowerCase() == name.toLowerCase()).firstOrNull;
    if (existing != null) {
      return ToolExecutionResult(
        payload: {'status': 'ok', 'created': false, 'deck_id': existing.id, 'name': existing.name},
        event: AgentToolEvent(toolName: 'create_deck', summary: '复用已有卡组「${existing.name}」', isWrite: true),
      );
    }
    final created = deckRepo.createDeck(name, description: desc);
    ref.read(learningControllerProvider.notifier).refresh();
    return ToolExecutionResult(
      payload: {'status': 'ok', 'created': true, 'deck_id': created.id, 'name': created.name},
      event: AgentToolEvent(toolName: 'create_deck', summary: '已创建卡组「${created.name}」', isWrite: true),
    );
  }

  static ToolExecutionResult _addFlashcards(Ref ref, Map<String, Object?> args) {
    final rawCards = args['cards'];
    if (rawCards is! List || rawCards.isEmpty) {
      return const ToolExecutionResult(
        payload: {'status': 'error', 'error': 'cards 必须是非空数组'},
        event: AgentToolEvent(toolName: 'add_flashcards', summary: '添加闪卡失败：列表为空', isError: true),
      );
    }
    final deckRepo = ref.read(deckRepositoryProvider);
    final reqDeckId = (args['deck_id'] as String?)?.trim();
    final reqDeckName = (args['deck_name'] as String?)?.trim();

    Deck? targetDeck;
    if (reqDeckId != null && reqDeckId.isNotEmpty) {
      targetDeck = deckRepo.deck(reqDeckId);
    }
    if (targetDeck == null) {
      final name = (reqDeckName != null && reqDeckName.isNotEmpty) ? reqDeckName : '学习笔记闪卡';
      targetDeck = deckRepo.decks().where((d) => d.name.toLowerCase() == name.toLowerCase()).firstOrNull ??
          deckRepo.createDeck(name);
    }

    String normFront(String s) => s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    final existingFronts = {
      for (final c in deckRepo.cards(deckId: targetDeck.id)) normFront(c.front),
    };

    var added = 0;
    var skipped = 0;
    final addedFronts = <String>[];
    for (final item in rawCards.take(20)) {
      if (item is! Map) continue;
      final front = (item['front'] as String? ?? '').trim();
      final back = (item['back'] as String? ?? '').trim();
      if (front.isEmpty || back.isEmpty) continue;
      final nf = normFront(front);
      if (!existingFronts.add(nf)) {
        skipped++;
        continue;
      }
      final tags = [
        if (item['tags'] is List)
          for (final t in item['tags'] as List)
            if (t is String && t.trim().isNotEmpty) t.trim(),
      ];
      deckRepo.saveCard(
        deckId: targetDeck.id,
        front: front,
        back: back,
        tags: tags,
        source: 'manual',
      );
      added++;
      addedFronts.add(front);
    }

    ref.read(learningControllerProvider.notifier).refresh();
    return ToolExecutionResult(
      payload: {
        'status': 'ok',
        'deck_id': targetDeck.id,
        'deck_name': targetDeck.name,
        'added_count': added,
        'skipped_duplicates': skipped,
        'added_fronts': addedFronts,
      },
      event: AgentToolEvent(
        toolName: 'add_flashcards',
        summary: '已向卡组「${targetDeck.name}」新增 $added 张闪卡${skipped > 0 ? "（跳过 $skipped 张重复）" : ""}',
        isWrite: true,
      ),
    );
  }

  static ToolExecutionResult _setTodoDone(Ref ref, Map<String, Object?> args) {
    final st = ref.read(learningControllerProvider);
    final sel = st.selection;
    final day = st.currentDay;
    if (sel == null || day == null) {
      return const ToolExecutionResult(
        payload: {'status': 'error', 'error': '当前没有正在执行的今日任务'},
        event: AgentToolEvent(toolName: 'set_todo_done', summary: '操作 Todo 失败：无活跃任务', isError: true),
      );
    }
    final done = args['done'] == true;
    final todoId = (args['todo_id'] as String?)?.trim();
    final todoTitle = (args['todo_title'] as String?)?.trim();

    PlanTodo? target;
    if (todoId != null && todoId.isNotEmpty) {
      target = day.todos.where((t) => t.id == todoId).firstOrNull;
    }
    if (target == null && todoTitle != null && todoTitle.isNotEmpty) {
      final needle = todoTitle.toLowerCase();
      target = day.todos.where((t) => t.title.toLowerCase() == needle).firstOrNull ??
          day.todos.where((t) => t.title.toLowerCase().contains(needle)).firstOrNull;
    }
    if (target == null) {
      return ToolExecutionResult(
        payload: {
          'status': 'error',
          'error': '在今日任务中未找到匹配的 Todo',
          'available_todos': [for (final t in day.todos) {'id': t.id, 'title': t.title, 'category': t.category.label}],
        },
        event: const AgentToolEvent(toolName: 'set_todo_done', summary: '未找到匹配的今日 Todo', isError: true),
      );
    }
    if (target.category == TodoCategory.flashcard) {
      return ToolExecutionResult(
        payload: {'status': 'error', 'error': '闪卡类 Todo 由闪卡复习进度自动推导完成，不支持手动勾选'},
        event: AgentToolEvent(toolName: 'set_todo_done', summary: '「${target.title}」需通过复习闪卡自动完成', isError: true),
      );
    }
    ref.read(learningRepositoryProvider).setTodo(sel.versionId, day.day, target.id, done);
    ref.read(learningControllerProvider.notifier).refresh();
    return ToolExecutionResult(
      payload: {'status': 'ok', 'todo_id': target.id, 'title': target.title, 'done': done},
      event: AgentToolEvent(
        toolName: 'set_todo_done',
        summary: '${done ? "已勾选" : "已取消勾选"} Todo「${target.title}」',
        isWrite: true,
      ),
    );
  }

  static int? _parseDateKey(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(raw.trim());
    if (m == null) return null;
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    final dt = DateTime.utc(y, mo, d);
    if (dt.year != y || dt.month != mo || dt.day != d) return null;
    return y * 10000 + mo * 100 + d;
  }

  static ToolExecutionResult _importLearningRoute(
    Ref ref,
    String sessionId,
    String callId,
    Map<String, Object?> args,
  ) {
    final md = (args['markdown'] as String? ?? '').trim();
    if (md.isEmpty) {
      return const ToolExecutionResult(
        payload: {'status': 'validation_error', 'error': 'markdown 不能为空'},
      );
    }
    final PlanVersion parsed;
    try {
      parsed = parsePlanMarkdown(md);
    } on PlanImportException catch (e) {
      return ToolExecutionResult(
        payload: {
          'status': 'validation_error',
          'message': '路线 Markdown 未通过 Flstudy 语法校验，请按 errors 修正后重新调用 import_learning_route',
          'errors': e.errors,
        },
        event: AgentToolEvent(toolName: 'import_learning_route', summary: '路线语法自检未通过，正在自动修正…', isError: true),
      );
    }

    final activate = args['activate'] != false;
    final rawDate = args['start_date'] as String?;
    final parsedKey = _parseDateKey(rawDate);
    if (rawDate != null && rawDate.trim().isNotEmpty && parsedKey == null) {
      return const ToolExecutionResult(
        payload: {'status': 'validation_error', 'error': 'start_date 格式应为 YYYY-MM-DD'},
      );
    }

    final phases = <String>{for (final d in parsed.days) d.phase}.toList();
    final desc = '共 ${parsed.totalDays} 天 · ${phases.length} 个阶段（${phases.take(3).join(" / ")}）'
        '${activate ? " · 确认后设为当前路线（开始日 ${formatDayKey(parsedKey ?? ref.read(learningRepositoryProvider).todayKey)}）" : " · 仅导入到路线库，暂不启动"}';

    final pending = PendingAgentAction(
      id: 'act-$callId-${DateTime.now().microsecondsSinceEpoch}',
      sessionId: sessionId,
      title: '导入学习路线「${parsed.title}」',
      description: desc,
      previewMarkdown: md,
      execute: (r) {
        final repo = r.read(learningRepositoryProvider);
        final ctl = r.read(learningControllerProvider.notifier);
        if (activate) {
          final plan = ctl.importAndSelectPlan(md, startDayKey: parsedKey);
          return '已导入并启动路线「${plan.title}」（共 ${plan.totalDays} 天）';
        } else {
          final plan = repo.importPlan(md);
          ctl.refresh();
          return '已导入路线「${plan.title}」（共 ${plan.totalDays} 天，可在路线页随时启动）';
        }
      },
    );

    return ToolExecutionResult(
      payload: {
        'status': 'pending_user_confirmation',
        'title': parsed.title,
        'total_days': parsed.totalDays,
        'phases': phases,
        'activate': activate,
        'instruction': '路线语法校验已通过，界面已向用户展示确认卡片，请提示用户点击卡片上的「确认执行」完成导入。',
      },
      event: AgentToolEvent(toolName: 'import_learning_route', summary: '已准备路线「${parsed.title}」（${parsed.totalDays} 天），等待你确认'),
      pendingAction: pending,
    );
  }

  static ToolExecutionResult _reviseActiveRoute(
    Ref ref,
    String sessionId,
    String callId,
    Map<String, Object?> args,
  ) {
    final st = ref.read(learningControllerProvider);
    final activePlan = st.plan;
    final sel = st.selection;
    if (activePlan == null || sel == null) {
      return const ToolExecutionResult(
        payload: {'status': 'error', 'error': '当前没有正在执行的活跃路线，请改用 import_learning_route'},
      );
    }
    final md = (args['markdown'] as String? ?? '').trim();
    final PlanVersion nextPlan;
    try {
      nextPlan = parsePlanMarkdown(md);
    } on PlanImportException catch (e) {
      return ToolExecutionResult(
        payload: {
          'status': 'validation_error',
          'message': '修订版 Markdown 未通过语法校验，请修正后重试',
          'errors': e.errors,
        },
        event: const AgentToolEvent(toolName: 'revise_active_route', summary: '修订版语法自检未通过，正在修正…', isError: true),
      );
    }
    if (nextPlan.id == activePlan.id) {
      return const ToolExecutionResult(
        payload: {'status': 'error', 'error': '修订后的 Markdown 与当前路线完全相同，无需修订'},
      );
    }
    final preview = RouteRevisionPreview(activePlan, nextPlan);
    final inheritChanged = args['inherit_changed_acceptances'] != false;
    final desc = '从「${activePlan.title}」（${activePlan.totalDays} 天）修订为「${nextPlan.title}」（${nextPlan.totalDays} 天）：'
        '匹配保留 ${preview.matches.length} 天（其中内容微调 ${preview.changed.length} 天），'
        '新增 ${preview.added.length} 天，移除 ${preview.removed.length} 天。已有验收进度将自动迁移。';

    final instanceId = sel.instanceId;
    final pending = PendingAgentAction(
      id: 'act-$callId-${DateTime.now().microsecondsSinceEpoch}',
      sessionId: sessionId,
      title: '修订当前路线为「${nextPlan.title}」',
      description: desc,
      previewMarkdown: md,
      execute: (r) {
        final repo = r.read(learningRepositoryProvider);
        final current = repo.selection();
        if (current == null || current.instanceId != instanceId) {
          throw LearningRuleException('当前活跃路线已变化，请重新生成修订');
        }
        final curPlan = repo.planVersion(current.versionId)!;
        final freshPreview = RouteRevisionPreview(curPlan, parsePlanMarkdown(md));
        final approved = inheritChanged ? Set<int>.of(freshPreview.changed) : <int>{};
        repo.applyRevision(freshPreview, instanceId, approved);
        r.read(learningControllerProvider.notifier).refresh();
        return '已完成路线修订「${nextPlan.title}」（${nextPlan.totalDays} 天），原验收记录已保留';
      },
    );

    return ToolExecutionResult(
      payload: {
        'status': 'pending_user_confirmation',
        'matched_days': preview.matches.length,
        'changed_days': preview.changed.length,
        'added_days': preview.added.length,
        'removed_days': preview.removed.length,
        'instruction': '修订预览已生成并展示给用户，请提示用户点击确认卡片完成修订。',
      },
      event: AgentToolEvent(toolName: 'revise_active_route', summary: '已生成路线修订预览（${nextPlan.totalDays} 天），等待你确认'),
      pendingAction: pending,
    );
  }

  static ToolExecutionResult _adjustRouteSchedule(
    Ref ref,
    String sessionId,
    String callId,
    Map<String, Object?> args,
  ) {
    final action = (args['action'] as String? ?? '').trim();
    final st = ref.read(learningControllerProvider);
    final repo = ref.read(learningRepositoryProvider);
    final p = st.progress;

    switch (action) {
      case 'postpone_today':
        if (p == null) {
          return const ToolExecutionResult(payload: {'status': 'error', 'error': '当前没有活跃路线'});
        }
        final check = p.checkPostpone();
        if (!check.allowed) {
          return ToolExecutionResult(
            payload: {'status': 'error', 'error': '当前不可推迟：${check.reason}'},
            event: AgentToolEvent(toolName: 'adjust_route_schedule', summary: '不可推迟：${check.reason}', isError: true),
          );
        }
        final pending = PendingAgentAction(
          id: 'act-$callId-${DateTime.now().microsecondsSinceEpoch}',
          sessionId: sessionId,
          title: '推迟今日任务一天',
          description: '整条路线顺延 1 天，今日不生成新卡（推迟后当前连续 ${p.consecutivePostpones + 1}/$kMaxPostponeDays 天）。',
          execute: (r) {
            r.read(learningRepositoryProvider).postponeToday();
            r.read(learningControllerProvider.notifier).refresh();
            return '已推迟今日任务 1 天';
          },
        );
        return ToolExecutionResult(
          payload: {'status': 'pending_user_confirmation', 'action': action},
          event: const AgentToolEvent(toolName: 'adjust_route_schedule', summary: '已准备「推迟今日一天」，等待你确认'),
          pendingAction: pending,
        );

      case 'undo_postpone':
        if (p == null || !p.postponedToday) {
          return const ToolExecutionResult(payload: {'status': 'error', 'error': '今天没有可撤销的推迟记录'});
        }
        final pending = PendingAgentAction(
          id: 'act-$callId-${DateTime.now().microsecondsSinceEpoch}',
          sessionId: sessionId,
          title: '撤销今日推迟',
          description: '恢复今日学习任务并退回本次连续推迟额度。',
          execute: (r) {
            r.read(learningRepositoryProvider).undoPostpone();
            r.read(learningControllerProvider.notifier).refresh();
            return '已撤销今日推迟';
          },
        );
        return ToolExecutionResult(
          payload: {'status': 'pending_user_confirmation', 'action': action},
          event: const AgentToolEvent(toolName: 'adjust_route_schedule', summary: '已准备「撤销今日推迟」，等待你确认'),
          pendingAction: pending,
        );

      case 'pause':
      case 'resume':
        if (p == null || st.selection == null) {
          return const ToolExecutionResult(payload: {'status': 'error', 'error': '当前没有活跃路线'});
        }
        final wantPause = action == 'pause';
        if (p.paused == wantPause) {
          return ToolExecutionResult(
            payload: {'status': 'ok', 'message': wantPause ? '当前路线已经处于暂停状态' : '当前路线已经处于进行状态'},
          );
        }
        final pending = PendingAgentAction(
          id: 'act-$callId-${DateTime.now().microsecondsSinceEpoch}',
          sessionId: sessionId,
          title: wantPause ? '暂停当前学习路线' : '恢复当前学习路线',
          description: wantPause ? '暂停期间跨过的学习日将自动顺延，不消耗连续推迟额度。' : '恢复路线推进与今日任务打卡。',
          execute: (r) {
            r.read(learningRepositoryProvider).setPaused(wantPause);
            r.read(learningControllerProvider.notifier).refresh();
            return wantPause ? '路线已暂停' : '路线已恢复学习';
          },
        );
        return ToolExecutionResult(
          payload: {'status': 'pending_user_confirmation', 'action': action},
          event: AgentToolEvent(
            toolName: 'adjust_route_schedule',
            summary: '已准备「${wantPause ? "暂停学习" : "恢复学习"}」，等待你确认',
          ),
          pendingAction: pending,
        );

      case 'switch_route':
        final vid = (args['version_id'] as String? ?? '').trim();
        final target = repo.planVersion(vid);
        if (target == null) {
          return ToolExecutionResult(payload: {'status': 'error', 'error': '找不到目标路线版本：$vid'});
        }
        final startKey = _parseDateKey(args['start_date'] as String?) ?? repo.todayKey;
        final startNew = args['start_new'] == true;
        final pending = PendingAgentAction(
          id: 'act-$callId-${DateTime.now().microsecondsSinceEpoch}',
          sessionId: sessionId,
          title: '切换到路线「${target.title}」',
          description: '${startNew ? "开启全新学习实例" : "优先续学已有进度"}（开始日 ${formatDayKey(startKey)}，共 ${target.totalDays} 天）。',
          execute: (r) {
            r.read(learningRepositoryProvider).selectPlan(target.id, startKey, startNew: startNew);
            r.read(learningControllerProvider.notifier).refresh();
            return '已切换到路线「${target.title}」';
          },
        );
        return ToolExecutionResult(
          payload: {'status': 'pending_user_confirmation', 'action': action, 'target_title': target.title},
          event: AgentToolEvent(toolName: 'adjust_route_schedule', summary: '已准备切换至「${target.title}」，等待你确认'),
          pendingAction: pending,
        );

      case 'set_start_date':
        final sel = st.selection;
        if (sel == null) {
          return const ToolExecutionResult(payload: {'status': 'error', 'error': '当前没有活跃路线'});
        }
        final startKey = _parseDateKey(args['start_date'] as String?);
        if (startKey == null) {
          return const ToolExecutionResult(payload: {'status': 'error', 'error': '请提供有效的 start_date（YYYY-MM-DD）'});
        }
        final pending = PendingAgentAction(
          id: 'act-$callId-${DateTime.now().microsecondsSinceEpoch}',
          sessionId: sessionId,
          title: '修改路线开始日为 ${formatDayKey(startKey)}',
          description: '将当前路线实例开始日从 ${formatDayKey(sel.startDayKey)} 调整为 ${formatDayKey(startKey)}。',
          execute: (r) {
            r.read(learningRepositoryProvider).updateStartDay(sel.instanceId, startKey);
            r.read(learningControllerProvider.notifier).refresh();
            return '已将开始日更新为 ${formatDayKey(startKey)}';
          },
        );
        return ToolExecutionResult(
          payload: {'status': 'pending_user_confirmation', 'action': action, 'start_date': formatDayKey(startKey)},
          event: AgentToolEvent(toolName: 'adjust_route_schedule', summary: '已准备修改开始日为 ${formatDayKey(startKey)}，等待你确认'),
          pendingAction: pending,
        );

      default:
        return ToolExecutionResult(payload: {'status': 'error', 'error': '不支持的排期操作：$action'});
    }
  }
}
