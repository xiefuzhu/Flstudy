import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/learning_navigation.dart';
import '../../app/providers.dart';
import '../../core/log.dart';
import '../library/library_activity.dart';
import '../library/library_controller.dart';
import '../library/models.dart';
import '../reader/navigation/navigation_controller.dart';
import '../search/models.dart';
import '../search/rg/rg_service.dart';
import '../search/symbols/symbol_index.dart';
import '../settings/credential_store.dart';
import '../settings/settings_controller.dart';
import 'agent_tools.dart';
import 'client/openai_client.dart';
import 'history/chat_history.dart';
import 'index/embed_indexer.dart';
import 'retrieval/hybrid_retriever.dart';

enum AiConfigStatus { ok, bothMissing, chatMissing, embedMissing }

class AiPanelState {
  const AiPanelState({
    this.visible = false,
    this.session,
    this.messages = const [],
    this.scope = SearchScope.currentLibrary,
    this.streaming = false,
    this.streamingContent = '',
    this.streamingReasoning = '',
    this.streamingCitations = const [],
    this.streamingToolEvents = const [],
    this.messageToolEvents = const {},
    this.pendingActions = const [],
    this.draftInput,
    this.draftNonce = 0,
    this.vectorNotice,
    this.error,
    this.errorKind,
    this.lastQuestion,
    this.focusPage,
  });

  final bool visible;
  final ChatSessionModel? session;
  final List<ChatMessageModel> messages;
  final SearchScope scope;
  final bool streaming;
  final String streamingContent;
  final String streamingReasoning;
  final List<ChatCitation> streamingCitations;
  final List<AgentToolEvent> streamingToolEvents;
  final Map<String, List<AgentToolEvent>> messageToolEvents;
  final List<PendingAgentAction> pendingActions;
  final String? draftInput;
  final int draftNonce;
  final String? vectorNotice;
  final String? error;
  final AiErrorKind? errorKind;
  final String? lastQuestion;
  final DocLocation? focusPage;

  AiPanelState copyWith({
    bool? visible,
    ChatSessionModel? session,
    bool clearSession = false,
    List<ChatMessageModel>? messages,
    SearchScope? scope,
    bool? streaming,
    String? streamingContent,
    String? streamingReasoning,
    List<ChatCitation>? streamingCitations,
    List<AgentToolEvent>? streamingToolEvents,
    Map<String, List<AgentToolEvent>>? messageToolEvents,
    List<PendingAgentAction>? pendingActions,
    String? draftInput,
    int? draftNonce,
    String? vectorNotice,
    bool clearVectorNotice = false,
    String? error,
    AiErrorKind? errorKind,
    bool clearError = false,
    String? lastQuestion,
    DocLocation? focusPage,
    bool clearFocusPage = false,
  }) =>
      AiPanelState(
        visible: visible ?? this.visible,
        session: clearSession ? null : (session ?? this.session),
        messages: messages ?? this.messages,
        scope: scope ?? this.scope,
        streaming: streaming ?? this.streaming,
        streamingContent: streamingContent ?? this.streamingContent,
        streamingReasoning: streamingReasoning ?? this.streamingReasoning,
        streamingCitations: streamingCitations ?? this.streamingCitations,
        streamingToolEvents: streamingToolEvents ?? this.streamingToolEvents,
        messageToolEvents: messageToolEvents ?? this.messageToolEvents,
        pendingActions: pendingActions ?? this.pendingActions,
        draftInput: draftInput ?? this.draftInput,
        draftNonce: draftNonce ?? this.draftNonce,
        vectorNotice: clearVectorNotice ? null : (vectorNotice ?? this.vectorNotice),
        error: clearError ? null : (error ?? this.error),
        errorKind: clearError ? null : (errorKind ?? this.errorKind),
        lastQuestion: lastQuestion ?? this.lastQuestion,
        focusPage: clearFocusPage ? null : (focusPage ?? this.focusPage),
      );
}

final chatHistoryRepoProvider = Provider<ChatHistoryRepo>((ref) {
  return ChatHistoryRepo(
    ref.watch(databaseProvider),
    documentResolver: ref.watch(libraryDocumentResolverProvider),
  );
});

final aiControllerProvider = NotifierProvider<AiController, AiPanelState>(AiController.new);

class AiController extends Notifier<AiPanelState> {
  AiController({OpenAiClient? client}) : _client = client ?? OpenAiClient();

  final OpenAiClient _client;
  AiCancelToken? _cancel;

  @override
  AiPanelState build() {
    ref.onDispose(() {
      _cancel?.cancel();
      _cancel = null;
    });
    final ui = ref.read(uiStateProvider);
    final defScope = ref.read(settingsProvider).defaultScope == 'allLibraries'
        ? SearchScope.allLibraries
        : SearchScope.currentLibrary;
    return AiPanelState(visible: ui.aiPanelVisible, scope: defScope);
  }

  /// Evaluates whether Chat and/or Embedding models are configured (spec 06 §8).
  AiConfigStatus checkConfig() {
    final s = ref.read(settingsProvider);
    final creds = ref.read(credentialStoreProvider);
    final chatKey = creds.read(CredentialStore.chatTarget) ?? '';
    final embedKey = creds.read(CredentialStore.embeddingTarget) ?? '';
    final chatLocal = OpenAiClient.isLocalBaseUrl(s.chatBaseUrl);
    final embedLocal = OpenAiClient.isLocalBaseUrl(s.embedBaseUrl);
    final hasChat = s.chatBaseUrl.trim().isNotEmpty && s.chatModel.trim().isNotEmpty && (chatLocal || chatKey.trim().isNotEmpty);
    final hasEmbed = s.embedBaseUrl.trim().isNotEmpty && s.embedModel.trim().isNotEmpty && (embedLocal || embedKey.trim().isNotEmpty);
    if (!hasChat && !hasEmbed) return AiConfigStatus.bothMissing;
    if (!hasChat) return AiConfigStatus.chatMissing;
    if (!hasEmbed) return AiConfigStatus.embedMissing;
    return AiConfigStatus.ok;
  }

  /// Fetches remote chat models and persists them to `ai.chat.models`.
  Future<List<String>> refreshChatModels() async {
    final s = ref.read(settingsProvider);
    if (s.chatBaseUrl.trim().isEmpty) {
      throw const AiException(AiErrorKind.invalidResponse, '请先在设置中填写对话模型 Base URL');
    }
    final key = ref.read(credentialStoreProvider).read(CredentialStore.chatTarget) ?? '';
    final fetched = await _client.listModels(baseUrl: s.chatBaseUrl, apiKey: key);
    final seen = <String>{};
    final merged = <String>[];
    for (final raw in [
      if (s.chatModel.trim().isNotEmpty) s.chatModel.trim(),
      ...fetched,
      ...s.chatModels,
    ]) {
      final m = raw.trim();
      if (m.isNotEmpty && seen.add(m)) merged.add(m);
    }
    ref.read(settingsProvider.notifier).set('ai.chat.models', merged);
    return merged;
  }

  void togglePanel() => setVisible(!state.visible);

  void setVisible(bool v) {
    ref.read(uiStateProvider).aiPanelVisible = v;
    state = state.copyWith(visible: v);
  }

  /// Opens the AI panel and pre-fills the composer input box.
  void openWithDraft(String draft) {
    ref.read(uiStateProvider).aiPanelVisible = true;
    state = state.copyWith(
      visible: true,
      draftInput: draft,
      draftNonce: state.draftNonce + 1,
    );
  }

  void confirmPendingAction(String actionId, {Set<int>? approved}) {
    final idx = state.pendingActions.indexWhere((a) => a.id == actionId);
    if (idx < 0) return;
    final target = state.pendingActions[idx];
    if (target.status != PendingActionStatus.pending) return;
    final nextList = List<PendingAgentAction>.of(state.pendingActions);
    try {
      final msg = target.execute(ref, approved: approved);
      nextList[idx] = target.copyWith(status: PendingActionStatus.executed, resultMessage: msg);
      state = state.copyWith(pendingActions: nextList);
      ref.read(noticeProvider.notifier).show(msg);
    } catch (e) {
      nextList[idx] = target.copyWith(status: PendingActionStatus.failed, resultMessage: '执行失败：$e');
      state = state.copyWith(pendingActions: nextList);
      ref.read(noticeProvider.notifier).show('执行失败：$e', isError: true);
    }
  }

  void cancelPendingAction(String actionId) {
    final idx = state.pendingActions.indexWhere((a) => a.id == actionId);
    if (idx < 0) return;
    final target = state.pendingActions[idx];
    if (target.status != PendingActionStatus.pending) return;
    final nextList = List<PendingAgentAction>.of(state.pendingActions);
    nextList[idx] = target.copyWith(status: PendingActionStatus.cancelled, resultMessage: '已取消执行');
    state = state.copyWith(pendingActions: nextList);
  }

  void setScope(SearchScope scope) => state = state.copyWith(scope: scope);

  void newChat({DocLocation? focusPage}) {
    stop();
    state = state.copyWith(
      clearSession: true,
      messages: const [],
      streamingContent: '',
      streamingReasoning: '',
      streamingCitations: const [],
      streamingToolEvents: const [],
      clearVectorNotice: true,
      clearError: true,
      focusPage: focusPage,
      clearFocusPage: focusPage == null,
    );
  }

  void loadSession(ChatSessionModel session) {
    stop();
    final repo = ref.read(chatHistoryRepoProvider);
    final msgs = repo.loadMessages(session.id);
    state = state.copyWith(
      visible: true,
      session: session,
      messages: msgs,
      scope: session.scope.all ? SearchScope.allLibraries : SearchScope.currentLibrary,
      streamingContent: '',
      streamingReasoning: '',
      streamingCitations: const [],
      streamingToolEvents: const [],
      clearVectorNotice: true,
      clearError: true,
      clearFocusPage: true,
    );
    ref.read(uiStateProvider).aiPanelVisible = true;
  }

  void deleteCurrentSession() {
    final sess = state.session;
    if (sess != null) {
      ref.read(chatHistoryRepoProvider).deleteSession(sess.id);
      state = state.copyWith(
        pendingActions: [for (final a in state.pendingActions) if (a.sessionId != sess.id) a],
      );
    }
    newChat();
  }

  void deleteSessionById(String sessionId) {
    ref.read(chatHistoryRepoProvider).deleteSession(sessionId);
    state = state.copyWith(
      pendingActions: [for (final a in state.pendingActions) if (a.sessionId != sessionId) a],
    );
    if (state.session?.id == sessionId) {
      newChat();
    }
  }

  Future<bool> openCitation(ChatCitation citation) async {
    final location = citation.location(ref.read(libraryDocumentResolverProvider));
    if (location == null) {
      ref.read(noticeProvider.notifier).show('来源文档在本机不可用，请先下载对应资料');
      return false;
    }
    ref.read(learningNavProvider.notifier).selectTab(LearningTab.knowledge);
    await ref.read(navigationProvider.notifier).open(location);
    return true;
  }

  void stop() {
    _cancel?.cancel();
    _cancel = null;
    if (!state.streaming) return;
    final sess = state.session;
    final content = state.streamingContent.trim();
    final reasoning = state.streamingReasoning.trim();
    final stableId = newLibraryActivityId();
    final events = List<AgentToolEvent>.of(state.streamingToolEvents);
    state = state.copyWith(
      messages: sess != null && (content.isNotEmpty || reasoning.isNotEmpty || events.isNotEmpty)
          ? [
              ...state.messages,
              ChatMessageModel(
                stableId: stableId,
                sessionId: sess.id,
                role: 'assistant',
                content: content.isEmpty ? '*（已停止生成）*' : '$content\n\n*（已停止生成）*',
                reasoning: reasoning,
                citations: state.streamingCitations,
                createdAt: DateTime.now().millisecondsSinceEpoch,
              ),
            ]
          : state.messages,
      messageToolEvents: events.isEmpty ? state.messageToolEvents : {...state.messageToolEvents, stableId: events},
      streaming: false,
      streamingContent: '',
      streamingReasoning: '',
      streamingCitations: const [],
      streamingToolEvents: const [],
    );
  }

  bool _isActive(AiCancelToken cancel) =>
      ref.mounted && identical(_cancel, cancel) && !cancel.isCancelled;

  /// Performs hybrid AI search (used by `search.ai` command palette submode).
  Future<HybridSearchResult> hybridSearch(
    String query, {
    required SearchScope scope,
    RgCancelToken? cancelToken,
  }) async {
    final s = ref.read(settingsProvider);
    final creds = ref.read(credentialStoreProvider);
    final libs = ref.read(libraryProvider).libraries;
    final nav = ref.read(navigationProvider);
    final curLib = nav.page?.lib ?? (libs.isNotEmpty ? libs.first : null);
    final curVer = nav.page?.version ?? curLib?.defaultVersion;

    final retriever = HybridRetriever(
      rgService: ref.read(rgServiceProvider),
      symbolIndex: ref.read(symbolIndexProvider),
      client: _client,
    );

    return retriever.retrieve(
      query: query,
      libraries: libs,
      scope: scope,
      currentLibrary: curLib,
      currentVersion: curVer,
      currentLang: s.language,
      rewriteEnabled: s.rewriteQuery,
      chatBaseUrl: s.chatBaseUrl,
      chatApiKey: creds.read(CredentialStore.chatTarget) ?? '',
      chatModel: s.chatModel,
      vectorSearcher: (q) => ref.read(embedIndexerProvider.notifier).searchVectors(
            query: q,
            libraries: libs,
            currentLibrary: curLib,
            currentVersion: curVer,
            allLibraries: scope == SearchScope.allLibraries || curLib == null,
          ),
      cancelToken: cancelToken,
    );
  }

  /// Sends a question or instruction to the Flstudy Learning Agent (RAG + tool calling).
  Future<void> ask(String question, {DocLocation? focusPage, List<RetrievedChunk>? preRetrieved}) async {
    final q = question.trim();
    if (q.isEmpty) return;
    if (state.streaming) stop();

    setVisible(true);
    final s = ref.read(settingsProvider);
    final creds = ref.read(credentialStoreProvider);
    final chatKey = creds.read(CredentialStore.chatTarget) ?? '';
    final chatLocal = OpenAiClient.isLocalBaseUrl(s.chatBaseUrl);
    if (s.chatBaseUrl.trim().isEmpty || s.chatModel.trim().isEmpty || (!chatLocal && chatKey.trim().isEmpty)) {
      state = state.copyWith(
        error: '尚未配置对话模型，请先在设置中填写 Base URL、API Key 与模型',
        errorKind: AiErrorKind.unauthorized,
        lastQuestion: q,
      );
      return;
    }

    final now = DateTime.now().millisecondsSinceEpoch;
    final libs = ref.read(libraryProvider).libraries;
    final nav = ref.read(navigationProvider);
    final curLib = nav.page?.lib ?? (libs.isNotEmpty ? libs.first : null);
    final curVer = nav.page?.version ?? curLib?.defaultVersion;

    var session = state.session;
    final effectiveFocus = focusPage ?? state.focusPage;
    if (session == null) {
      final title = q.length > 28 ? '${q.substring(0, 28)}…' : q;
      session = ChatSessionModel(
        id: newLibraryActivityId(),
        title: title,
        scope: ChatScope(
          libId: state.scope == SearchScope.currentLibrary ? curLib?.key : null,
          versionId: state.scope == SearchScope.currentLibrary ? curVer?.id : null,
          all: state.scope == SearchScope.allLibraries,
        ),
        createdAt: now,
        updatedAt: now,
      );
    }

    final history = s.saveHistory ? ref.read(chatHistoryRepoProvider) : null;
    final resolver = ref.read(libraryDocumentResolverProvider);
    final userMsg = ChatMessageModel(
      stableId: newLibraryActivityId(),
      sessionId: session.id,
      role: 'user',
      content: q,
      createdAt: now,
    );
    final priorMessages = List<ChatMessageModel>.of(state.messages);
    final updatedMessages = [...priorMessages, userMsg];

    final cancel = AiCancelToken();
    _cancel = cancel;

    state = state.copyWith(
      session: session,
      messages: updatedMessages,
      streaming: true,
      streamingContent: '',
      streamingReasoning: '',
      streamingCitations: const [],
      streamingToolEvents: const [],
      clearError: true,
      clearVectorNotice: true,
      lastQuestion: q,
      focusPage: effectiveFocus,
    );

    try {
      // 1. Optional multi-turn standalone query rewrite & hybrid retrieval when libraries exist.
      List<RetrievedChunk> retrieved = const [];
      String? vectorNotice;
      if (preRetrieved != null) {
        retrieved = preRetrieved;
      } else if (libs.isNotEmpty) {
        var retrievalQuery = q;
        if (priorMessages.isNotEmpty) {
          final recent = priorMessages.length > 6 ? priorMessages.sublist(priorMessages.length - 6) : priorMessages;
          try {
            final historyText = recent.map((m) => '${m.role == 'user' ? '用户' : '助手'}：${m.content}').join('\n');
            final rewritten = await _client.chatComplete(
              baseUrl: s.chatBaseUrl,
              apiKey: chatKey,
              model: s.chatModel,
              messages: [
                {
                  'role': 'system',
                  'content': '根据对话历史把用户的最新追问改写为一个独立、完整的检索问题。只输出改写后的问题本身，不要解释。',
                },
                {'role': 'user', 'content': '历史：\n$historyText\n\n最新问题：$q'},
              ],
              temperature: 0.0,
              maxTokens: 160,
              timeout: const Duration(seconds: 15),
            );
            if (rewritten.trim().isNotEmpty) retrievalQuery = rewritten.trim();
          } catch (e) {
            Log.warn('multi-turn rewrite skipped: $e');
          }
        }

        if (!_isActive(cancel)) return;

        final retriever = HybridRetriever(
          rgService: ref.read(rgServiceProvider),
          symbolIndex: ref.read(symbolIndexProvider),
          client: _client,
        );
        final res = await retriever.retrieve(
          query: retrievalQuery,
          libraries: libs,
          scope: state.scope,
          currentLibrary: curLib,
          currentVersion: curVer,
          currentLang: s.language,
          rewriteEnabled: s.rewriteQuery,
          chatBaseUrl: s.chatBaseUrl,
          chatApiKey: chatKey,
          chatModel: s.chatModel,
          focusPage: effectiveFocus,
          vectorSearcher: (rq) => ref.read(embedIndexerProvider.notifier).searchVectors(
                query: rq,
                libraries: libs,
                currentLibrary: curLib,
                currentVersion: curVer,
                allLibraries: state.scope == SearchScope.allLibraries || curLib == null,
              ),
          limit: s.ragTopK.clamp(1, 20),
        );
        retrieved = res.chunks;
        vectorNotice = res.vectorNotice;
      }

      if (!_isActive(cancel)) return;

      // 2. Assemble numbered context [1]..[n] respecting contextWindow tier.
      final is500k = s.chatContextWindow == 500000;
      final citations = <ChatCitation>[];
      final ctxBuf = StringBuffer();
      var chars = 0;
      final maxChars = is500k
          ? math.max(s.ragMaxContextChars, 48000).clamp(1000, 160000)
          : math.max(s.ragMaxContextChars, 24000).clamp(1000, 80000);
      final topChunks = retrieved.take(s.ragTopK.clamp(1, 20)).toList();

      for (final ch in topChunks) {
        final idx = citations.length + 1;
        var snippet = ch.text.trim();
        if (chars + snippet.length > maxChars) {
          final remain = maxChars - chars;
          if (remain < 120) break;
          snippet = '${snippet.substring(0, remain)}…';
        }
        chars += snippet.length;
        ctxBuf.writeln('[$idx] ${ch.libName} / ${ch.pageTitle} / ${ch.breadcrumb}');
        ctxBuf.writeln(snippet);
        ctxBuf.writeln();
        citations.add(ChatCitation(
          index: idx,
          libKey: ch.libKey,
          libName: ch.libName,
          versionId: ch.versionId,
          page: ch.page,
          anchor: ch.anchor,
          title: ch.pageTitle,
          breadcrumb: ch.breadcrumb,
          snippet: snippet.length > 260 ? '${snippet.substring(0, 260)}…' : snippet,
          document: resolver?.identify(DocLocation(libKey: ch.libKey, versionId: ch.versionId, page: ch.page)),
        ));
      }

      state = state.copyWith(
        streamingCitations: citations,
        vectorNotice: vectorNotice,
      );

      // 3. Build Learning Agent system prompt + workspace snapshot + RAG context.
      final workspaceSnapshot = LearningAgentToolkit.buildWorkspaceSnapshot(ref);
      final systemPrompt = '''你是 Flstudy 学习工作台内置的学习 Agent，使用简体中文。你兼具文档知识库问答、文档库写入导入、实时联网资料搜集与学习管理能力：
1. 【学习工作台与联网工具】：
   - 联网工具：`web_search` 会将联网检索任务直接委托给已配置的联网模型（如 DeepSeek 联网 API）。当需要搜集教程、准备闪卡素材、查阅最新技术文档/版本变化、或本地知识库缺少相关资料时，优先调用 `web_search` 搜集权威素材，拿到资料后再结合需求回答、调用 `add_flashcards` 制卡或调用 `save_library_documents` 写入文档库。
   - 只读工具（`get_learning_overview`、`get_route_details`、`list_flashcards`、`list_libraries`）用于查看今日任务、路线详情、已有闪卡与现有文档库。
   - 轻写操作（`create_deck`、`add_flashcards`、`set_todo_done`、`save_library_documents`）会直接执行生效。当用户要求将教程、总结、资料索引「导入文档库 / 写入知识库 / 保存为文档」时，务必直接调用 `save_library_documents` 写入本地文档库（工具会自动建库、刷新知识库并同步），不要说没有写入工具。制作闪卡时正面应是具体问题，背面是清晰要点或自查步骤。
   - 重写操作（`import_learning_route`、`revise_active_route`、`adjust_route_schedule`、`delete_flashcards`）会先校验语法与规则，校验通过后在聊天区生成「待确认卡片」；若返回 `validation_error`，请立即根据 `errors` 修正后重新调用；返回 `pending_user_confirmation` 后，提醒用户点击下方卡片的「确认执行」。
2. 【Flstudy 学习路线 Markdown 严格语法】（生成或修订路线时必须完全遵守）：
   - 第一行必须是 `# 路线标题`
   - 阶段标题使用 `## 阶段名称`
   - 学习日必须从 `### Day 1 · 当天核心任务标题` 起严格连续递增（Day 1, Day 2, ...）
   - 每个 Day 下可选写 `任务标识：B0-01`（字母数字横线点号）、`里程碑：...`、`面试：...`、`算法：...`
   - 每个 Day 必须包含至少一行任务描述正文（注意：描述正文严禁以 `- ` 或 `* ` 开头，如需分点请用 `1. 2.`）
   - 每个 Day 必须包含 `验收：明确的验收标准`
   - 每个 Day 必须包含至少一条 Todo，格式严格为 `- Todo标题 | 分钟数(1-600整数) | 类别`（类别仅限：`资料`、`闪卡`、`编码`、`算法`、`验收`、`其他`）
3. 【知识库引用规则】：
   - 当回答本地知识库文档相关事实且下方提供了文档片段时，在事实后用 `[编号]` 标注出处（如 `[1]`），不要编造未在文档中出现的项目私有 API。
   - 当用户询问通用学科知识、制定/导入/调整学习计划或制作闪卡时，直接结合专业知识与工具协助完成，简洁清晰，先给结论再给步骤。

当前工作台实时快照：
$workspaceSnapshot

检索到的本地知识库文档片段：
${ctxBuf.isEmpty ? '（当前未检索到知识库片段）' : ctxBuf.toString()}''';

      final apiMessages = <Map<String, dynamic>>[
        {'role': 'system', 'content': systemPrompt},
      ];
      final maxHistoryMsgs = is500k ? 32 : 16;
      final maxHistoryChars = is500k ? 120000 : 60000;
      final selectedHistory = <ChatMessageModel>[];
      var historyChars = 0;
      for (var i = priorMessages.length - 1; i >= 0 && selectedHistory.length < maxHistoryMsgs; i--) {
        final hm = priorMessages[i];
        if (historyChars + hm.content.length > maxHistoryChars && selectedHistory.isNotEmpty) break;
        historyChars += hm.content.length;
        selectedHistory.add(hm);
      }
      for (final hm in selectedHistory.reversed) {
        apiMessages.add({'role': hm.role, 'content': hm.content});
      }
      apiMessages.add({'role': 'user', 'content': q});

      // 4. Multi-turn Agent tool-calling loop (up to 6 rounds).
      final finalContentBuf = StringBuffer();
      final totalReasoningBuf = StringBuffer();
      final turnEvents = <AgentToolEvent>[];
      var toolsEnabled = true;

      for (var round = 0; round < 6; round++) {
        final roundContentBuf = StringBuffer();
        final roundToolCalls = <ToolCallSpec>[];

        try {
          await for (final delta in _client.streamChat(
            baseUrl: s.chatBaseUrl,
            apiKey: chatKey,
            model: s.chatModel,
            messages: apiMessages,
            tools: toolsEnabled ? LearningAgentToolkit.toolDefinitions : null,
            temperature: s.chatTemperature,
            maxTokens: s.chatMaxTokens,
            reasoningEffort: s.chatReasoningEffort,
            cancelToken: cancel,
          )) {
            if (!_isActive(cancel)) return;
            if (delta.content.isNotEmpty) {
              roundContentBuf.write(delta.content);
            }
            if (delta.reasoning.isNotEmpty) {
              totalReasoningBuf.write(delta.reasoning);
            }
            if (delta.toolCalls.isNotEmpty) {
              roundToolCalls.addAll(delta.toolCalls);
            }
            state = state.copyWith(
              streamingContent: roundContentBuf.toString(),
              streamingReasoning: totalReasoningBuf.toString(),
            );
          }
        } on AiException catch (e) {
          // Graceful fallback if the configured model/gateway does not support `tools`.
          if (round == 0 && toolsEnabled && e.statusCode == 400 && roundContentBuf.isEmpty && roundToolCalls.isEmpty) {
            Log.warn('model rejected tools payload, retrying without tools: ${e.message}');
            toolsEnabled = false;
            round--;
            continue;
          }
          rethrow;
        }

        if (!_isActive(cancel)) return;

        if (roundToolCalls.isEmpty) {
          finalContentBuf.write(roundContentBuf.toString());
          break;
        }

        // Model invoked tools: append assistant tool_calls message + execute each tool.
        apiMessages.add({
          'role': 'assistant',
          'content': roundContentBuf.isEmpty ? null : roundContentBuf.toString(),
          'tool_calls': [for (final tc in roundToolCalls) tc.toOpenAiJson()],
        });

        for (final tc in roundToolCalls) {
          if (!_isActive(cancel)) return;
          if (tc.name == 'web_search') {
            state = state.copyWith(
              streamingContent: roundContentBuf.isEmpty ? '正在委托联网模型搜集资料…' : roundContentBuf.toString(),
            );
          } else if (tc.name == 'save_library_documents') {
            state = state.copyWith(
              streamingContent: roundContentBuf.isEmpty ? '正在将资料写入文档库并刷新目录…' : roundContentBuf.toString(),
            );
          }
          final res = await LearningAgentToolkit.execute(
            ref: ref,
            sessionId: session.id,
            call: tc,
            client: _client,
            cancelToken: cancel,
          );
          if (!_isActive(cancel)) return;
          if (res.event != null) {
            turnEvents.add(res.event!);
          }
          if (res.pendingAction != null) {
            state = state.copyWith(
              pendingActions: [...state.pendingActions, res.pendingAction!],
            );
          }
          state = state.copyWith(
            streamingToolEvents: List<AgentToolEvent>.of(turnEvents),
            streamingContent: roundContentBuf.isEmpty
                ? (tc.name == 'web_search' ? '已获取联网资料，正在整理回复…' : '已执行 ${tc.name}，正在整理结果…')
                : roundContentBuf.toString(),
          );
          apiMessages.add({
            'role': 'tool',
            'tool_call_id': tc.id,
            'content': jsonEncode(res.payload),
          });
        }

        // If last allowed round still called tools, synthesize summary.
        if (round == 5) {
          finalContentBuf.write(roundContentBuf.toString());
        }
      }

      if (!_isActive(cancel)) return;
      var content = finalContentBuf.toString().trim();
      final reasoning = totalReasoningBuf.toString().trim();
      if (content.isEmpty && turnEvents.isNotEmpty) {
        content = turnEvents.map((e) => '- ${e.summary}').join('\n');
      }
      if (content.isEmpty && reasoning.isEmpty) {
        throw const AiException(AiErrorKind.invalidResponse, '模型未返回回答');
      }
      final assistantStableId = newLibraryActivityId();
      final assistantMsg = ChatMessageModel(
        stableId: assistantStableId,
        sessionId: session.id,
        role: 'assistant',
        content: content,
        reasoning: reasoning,
        citations: citations,
        createdAt: math.max(now + 1, DateTime.now().millisecondsSinceEpoch),
      );
      if (ref.read(settingsProvider).saveHistory) {
        history?.addCompletedTurn(session, userMsg, assistantMsg);
        ref.read(syncControllerProvider).onLibraryChanged(kind: 'activity');
      }
      state = state.copyWith(
        messages: [...state.messages, assistantMsg],
        messageToolEvents: turnEvents.isEmpty
            ? state.messageToolEvents
            : {...state.messageToolEvents, assistantStableId: List<AgentToolEvent>.of(turnEvents)},
        streaming: false,
        streamingContent: '',
        streamingReasoning: '',
        streamingCitations: const [],
        streamingToolEvents: const [],
      );
    } on AiException catch (e) {
      if (!_isActive(cancel)) return;
      if (e.kind == AiErrorKind.cancelled) {
        stop();
      } else {
        state = state.copyWith(streaming: false, error: e.message, errorKind: e.kind);
      }
    } catch (e, st) {
      Log.error('Agent ask failed', e, st);
      if (_isActive(cancel)) {
        state = state.copyWith(
          streaming: false,
          error: '回答生成失败：$e',
          errorKind: AiErrorKind.network,
        );
      }
    } finally {
      if (_cancel == cancel) _cancel = null;
    }
  }

  Future<void> retryLast() async {
    final q = state.lastQuestion;
    if (q == null || q.isEmpty) return;
    if (state.messages.isNotEmpty && state.messages.last.role == 'user') {
      state = state.copyWith(messages: state.messages.sublist(0, state.messages.length - 1), clearError: true);
    }
    await ask(q);
  }
}
