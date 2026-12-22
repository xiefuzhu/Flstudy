import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show Rect;

import 'package:file_picker/file_picker.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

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

class _SessionRun {
  _SessionRun({
    required this.session,
    required this.scope,
    required this.cancel,
    required this.messages,
    required this.lastQuestion,
    this.focusPage,
  });

  final ChatSessionModel session;
  final SearchScope scope;
  final AiCancelToken cancel;
  final List<ChatMessageModel> messages;
  final String lastQuestion;
  final DocLocation? focusPage;
  String streamingContent = '';
  String streamingReasoning = '';
  List<ChatCitation> streamingCitations = const [];
  List<AgentToolEvent> streamingToolEvents = const [];
  String? vectorNotice;
  Timer? _syncTimer;
  bool _hasSyncedDelta = false;

  void disposeTimer() {
    _syncTimer?.cancel();
    _syncTimer = null;
  }
}

class _SessionErrorSnapshot {
  const _SessionErrorSnapshot({
    required this.messages,
    required this.error,
    required this.errorKind,
    required this.lastQuestion,
  });

  final List<ChatMessageModel> messages;
  final String error;
  final AiErrorKind errorKind;
  final String lastQuestion;
}

class AiController extends Notifier<AiPanelState> {
  AiController({OpenAiClient? client}) : _client = client ?? OpenAiClient();

  final OpenAiClient _client;
  final Map<String, _SessionRun> _runs = {};
  final Map<String, _SessionErrorSnapshot> _sessionErrors = {};
  final Map<String, List<ChatMessageModel>> _unsavedMessages = {};

  @override
  AiPanelState build() {
    ref.onDispose(() {
      for (final run in _runs.values) {
        run.disposeTimer();
        run.cancel.cancel();
      }
      _runs.clear();
      _sessionErrors.clear();
      _unsavedMessages.clear();
    });
    final ui = ref.read(uiStateProvider);
    final defScope = ref.read(settingsProvider).defaultScope == 'allLibraries'
        ? SearchScope.allLibraries
        : SearchScope.currentLibrary;
    return AiPanelState(visible: ui.aiPanelVisible, scope: defScope);
  }

  /// 指定会话是否正在后台生成中。
  bool isSessionStreaming(String sessionId) => _runs.containsKey(sessionId);

  /// 合并已持久化历史会话与正在后台生成中（含尚未首次落库）的会话列表。
  List<ChatSessionModel> listSessionsWithActive({String? query}) {
    final repo = ref.read(chatHistoryRepoProvider);
    final persisted = repo.listSessions(query: query);
    final byId = <String, ChatSessionModel>{
      for (final s in persisted) s.id: s,
    };
    final q = query?.trim().toLowerCase() ?? '';
    for (final run in _runs.values) {
      if (q.isNotEmpty) {
        final matchesTitle = run.session.title.toLowerCase().contains(q);
        final matchesMsg = run.messages.any((m) => m.content.toLowerCase().contains(q));
        if (!matchesTitle && !matchesMsg) continue;
      }
      byId[run.session.id] = run.session;
    }
    final merged = byId.values.toList();
    merged.sort((a, b) {
      final aActive = _runs.containsKey(a.id);
      final bActive = _runs.containsKey(b.id);
      if (aActive != bActive) return aActive ? -1 : 1;
      return b.updatedAt.compareTo(a.updatedAt);
    });
    return merged;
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
    state = state.copyWith(
      clearSession: true,
      messages: const [],
      streaming: false,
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
    final activeRun = _runs[session.id];
    if (activeRun != null) {
      state = state.copyWith(
        visible: true,
        session: activeRun.session,
        messages: List<ChatMessageModel>.of(activeRun.messages),
        scope: activeRun.scope,
        streaming: true,
        streamingContent: activeRun.streamingContent,
        streamingReasoning: activeRun.streamingReasoning,
        streamingCitations: activeRun.streamingCitations,
        streamingToolEvents: List<AgentToolEvent>.of(activeRun.streamingToolEvents),
        vectorNotice: activeRun.vectorNotice,
        clearVectorNotice: activeRun.vectorNotice == null,
        clearError: true,
        lastQuestion: activeRun.lastQuestion,
        focusPage: activeRun.focusPage,
        clearFocusPage: activeRun.focusPage == null,
      );
      ref.read(uiStateProvider).aiPanelVisible = true;
      return;
    }

    final repo = ref.read(chatHistoryRepoProvider);
    final dbMsgs = repo.loadMessages(session.id);
    final errSnap = _sessionErrors[session.id];
    final msgs = errSnap != null
        ? errSnap.messages
        : (dbMsgs.isNotEmpty ? dbMsgs : (_unsavedMessages[session.id] ?? const <ChatMessageModel>[]));
    state = state.copyWith(
      visible: true,
      session: session,
      messages: msgs,
      scope: session.scope.all ? SearchScope.allLibraries : SearchScope.currentLibrary,
      streaming: false,
      streamingContent: '',
      streamingReasoning: '',
      streamingCitations: const [],
      streamingToolEvents: const [],
      clearVectorNotice: true,
      error: errSnap?.error,
      errorKind: errSnap?.errorKind,
      clearError: errSnap == null,
      lastQuestion: errSnap?.lastQuestion ?? state.lastQuestion,
      clearFocusPage: true,
    );
    ref.read(uiStateProvider).aiPanelVisible = true;
  }

  void _cancelSessionRun(String sessionId) {
    final run = _runs.remove(sessionId);
    run?.disposeTimer();
    run?.cancel.cancel();
    _sessionErrors.remove(sessionId);
    _unsavedMessages.remove(sessionId);
  }

  void deleteCurrentSession() {
    final sess = state.session;
    if (sess != null) {
      _cancelSessionRun(sess.id);
      ref.read(chatHistoryRepoProvider).deleteSession(sess.id);
      state = state.copyWith(
        pendingActions: [for (final a in state.pendingActions) if (a.sessionId != sess.id) a],
      );
    }
    newChat();
  }

  void deleteSessionById(String sessionId) {
    _cancelSessionRun(sessionId);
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

  /// 生成安全可读的聊天记录导出文件名（`.md`）。
  static String suggestedExportFileName(ChatSessionModel? session, {DateTime? now}) {
    final rawTitle = (session?.title ?? '聊天记录').trim();
    final safe = rawTitle
        .replaceAll(RegExp(r'[\\/:*?"<>|\r\n]+'), '_')
        .replaceAll(RegExp(r'\s+'), ' ')
        .replaceAll(RegExp(r'^[.\s_]+|[.\s_]+$'), '');
    final base = safe.isEmpty ? '聊天记录' : (safe.length > 40 ? safe.substring(0, 40).trim() : safe);
    final t = (now ?? DateTime.now()).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    final stamp = '${t.year}${two(t.month)}${two(t.day)}-${two(t.hour)}${two(t.minute)}';
    return 'Flstudy-$base-$stamp.md';
  }

  /// 将指定聊天会话格式化为可阅读、可再导入知识库的 Markdown 文本。
  static String formatChatAsMarkdown({
    ChatSessionModel? session,
    required List<ChatMessageModel> messages,
    SearchScope? scope,
    String streamingContent = '',
    String streamingReasoning = '',
    List<ChatCitation> streamingCitations = const [],
    DateTime? exportedAt,
  }) {
    final buf = StringBuffer();
    final title = (session?.title ?? '').trim().isEmpty ? 'Flstudy 聊天记录' : session!.title.trim();
    final t = (exportedAt ?? DateTime.now()).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    final timeText = '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
    final effectiveAll = scope != null ? scope == SearchScope.allLibraries : (session?.scope.all ?? false);

    buf.writeln('# $title');
    buf.writeln();
    buf.writeln('- 导出时间：$timeText');
    buf.writeln('- 检索范围：${effectiveAll ? '全部库' : '当前库'}');
    buf.writeln();

    void writeMessage({
      required String role,
      required String content,
      String reasoning = '',
      List<ChatCitation> citations = const [],
      int? createdAt,
      bool inProgress = false,
    }) {
      buf.writeln('---');
      buf.writeln();
      final roleLabel = role == 'user' ? '用户' : (inProgress ? '助手（生成中）' : '助手');
      if (createdAt != null && createdAt > 0) {
        final mt = DateTime.fromMillisecondsSinceEpoch(createdAt).toLocal();
        final mTime = '${mt.year}-${two(mt.month)}-${two(mt.day)} ${two(mt.hour)}:${two(mt.minute)}:${two(mt.second)}';
        buf.writeln('## $roleLabel · $mTime');
      } else {
        buf.writeln('## $roleLabel');
      }
      buf.writeln();
      if (reasoning.trim().isNotEmpty) {
        buf.writeln('<details>');
        buf.writeln('<summary>思考过程</summary>');
        buf.writeln();
        buf.writeln(reasoning.trim());
        buf.writeln();
        buf.writeln('</details>');
        buf.writeln();
      }
      buf.writeln(content.trim());
      buf.writeln();
      if (citations.isNotEmpty) {
        buf.writeln('**参考出处**');
        buf.writeln();
        for (final c in citations) {
          final loc = [c.libName, c.title, c.breadcrumb].where((e) => e.trim().isNotEmpty).join(' / ');
          buf.writeln('- [${c.index}] $loc');
        }
        buf.writeln();
      }
    }

    for (final m in messages) {
      writeMessage(
        role: m.role,
        content: m.content,
        reasoning: m.reasoning,
        citations: m.citations,
        createdAt: m.createdAt,
      );
    }

    if (streamingContent.trim().isNotEmpty || streamingReasoning.trim().isNotEmpty) {
      writeMessage(
        role: 'assistant',
        content: streamingContent.trim().isEmpty ? '（正在生成中…）' : streamingContent,
        reasoning: streamingReasoning,
        citations: streamingCitations,
        inProgress: true,
      );
    }

    return buf.toString();
  }

  /// 导出当前聊天记录为 Markdown 文件（Windows/macOS 另存为本地文件，移动端调用系统分享/保存）。
  Future<String?> exportCurrentChat({Rect? sharePositionOrigin}) async {
    final cur = state;
    if (cur.messages.isEmpty && cur.streamingContent.trim().isEmpty && cur.streamingReasoning.trim().isEmpty) {
      ref.read(noticeProvider.notifier).show('当前对话暂无可导出内容');
      return null;
    }
    final markdown = formatChatAsMarkdown(
      session: cur.session,
      messages: cur.messages,
      scope: cur.scope,
      streamingContent: cur.streaming ? cur.streamingContent : '',
      streamingReasoning: cur.streaming ? cur.streamingReasoning : '',
      streamingCitations: cur.streaming ? cur.streamingCitations : const [],
    );
    final fileName = suggestedExportFileName(cur.session);
    try {
      if (Platform.isAndroid || Platform.isIOS) {
        final cacheRoot = await getTemporaryDirectory();
        final outDir = Directory(p.join(cacheRoot.path, 'flstudy_chat_exports'));
        await outDir.create(recursive: true);
        final outPath = p.join(outDir.path, fileName);
        await File(outPath).writeAsString(markdown, encoding: utf8);
        await SharePlus.instance.share(
          ShareParams(
            title: cur.session?.title ?? '聊天记录',
            files: [XFile(outPath, mimeType: 'text/markdown')],
            sharePositionOrigin: sharePositionOrigin,
          ),
        );
        return outPath;
      }
      final selected = await FilePicker.saveFile(
        dialogTitle: '导出聊天记录',
        fileName: fileName,
        type: FileType.custom,
        allowedExtensions: ['md'],
      );
      if (selected == null || selected.trim().isEmpty) return null;
      final outPath = selected.toLowerCase().endsWith('.md') ? selected : '$selected.md';
      await File(outPath).writeAsString(markdown, encoding: utf8);
      ref.read(noticeProvider.notifier).show('已导出聊天记录至 $outPath');
      return outPath;
    } catch (e) {
      ref.read(noticeProvider.notifier).show('导出聊天记录失败：$e', isError: true);
      return null;
    }
  }

  void stop() {
    final sess = state.session;
    final run = sess == null ? null : _runs.remove(sess.id);
    run?.disposeTimer();
    run?.cancel.cancel();
    if (!state.streaming && run == null) return;
    final content = (run?.streamingContent ?? state.streamingContent).trim();
    final reasoning = (run?.streamingReasoning ?? state.streamingReasoning).trim();
    final citations = run?.streamingCitations ?? state.streamingCitations;
    final stableId = newLibraryActivityId();
    final events = List<AgentToolEvent>.of(run?.streamingToolEvents ?? state.streamingToolEvents);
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
                citations: citations,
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

  bool _isActive(_SessionRun run) =>
      ref.mounted && identical(_runs[run.session.id], run) && !run.cancel.isCancelled;

  void _syncRunToState(_SessionRun run) {
    if (!ref.mounted || state.session?.id != run.session.id) return;
    state = state.copyWith(
      streaming: true,
      streamingContent: run.streamingContent,
      streamingReasoning: run.streamingReasoning,
      streamingCitations: run.streamingCitations,
      streamingToolEvents: List<AgentToolEvent>.of(run.streamingToolEvents),
      vectorNotice: run.vectorNotice,
      clearVectorNotice: run.vectorNotice == null,
    );
  }

  /// 对高频流式 token 做 60ms 节流（首包立即刷新），避免每秒数十次全量 Markdown 重解析导致卡顿攒包。
  void _scheduleSyncRun(_SessionRun run) {
    if (!run._hasSyncedDelta) {
      run._hasSyncedDelta = true;
      _syncRunToState(run);
      return;
    }
    if (run._syncTimer != null) return;
    run._syncTimer = Timer(const Duration(milliseconds: 60), () {
      run._syncTimer = null;
      if (_isActive(run)) {
        _syncRunToState(run);
      }
    });
  }

  List<ChatMessageModel> _messagesWithPartialError(_SessionRun run, String errText) {
    final content = run.streamingContent.trim();
    final reasoning = run.streamingReasoning.trim();
    if (content.isEmpty && reasoning.isEmpty) {
      return List<ChatMessageModel>.of(run.messages);
    }
    final partial = ChatMessageModel(
      stableId: newLibraryActivityId(),
      sessionId: run.session.id,
      role: 'assistant',
      content: content.isEmpty ? '*（生成中断：$errText）*' : '$content\n\n*（生成中断：$errText）*',
      reasoning: reasoning,
      citations: run.streamingCitations,
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    return [...run.messages, partial];
  }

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
    if (state.session != null && _runs.containsKey(state.session!.id)) {
      stop();
    }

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
    final requestScope = state.scope;

    var session = state.session;
    final effectiveFocus = focusPage ?? state.focusPage;
    if (session == null) {
      final title = q.length > 28 ? '${q.substring(0, 28)}…' : q;
      session = ChatSessionModel(
        id: newLibraryActivityId(),
        title: title,
        scope: ChatScope(
          libId: requestScope == SearchScope.currentLibrary ? curLib?.key : null,
          versionId: requestScope == SearchScope.currentLibrary ? curVer?.id : null,
          all: requestScope == SearchScope.allLibraries,
        ),
        createdAt: now,
        updatedAt: now,
      );
    } else {
      session = ChatSessionModel(
        id: session.id,
        title: session.title,
        scope: session.scope,
        createdAt: session.createdAt,
        updatedAt: math.max(session.updatedAt, now),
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
    final run = _SessionRun(
      session: session,
      scope: requestScope,
      cancel: cancel,
      messages: updatedMessages,
      lastQuestion: q,
      focusPage: effectiveFocus,
    );
    _sessionErrors.remove(session.id);
    _runs[session.id] = run;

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

        if (!_isActive(run)) return;

        final retriever = HybridRetriever(
          rgService: ref.read(rgServiceProvider),
          symbolIndex: ref.read(symbolIndexProvider),
          client: _client,
        );
        final res = await retriever.retrieve(
          query: retrievalQuery,
          libraries: libs,
          scope: requestScope,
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
                allLibraries: requestScope == SearchScope.allLibraries || curLib == null,
              ),
          limit: s.ragTopK.clamp(1, 20),
        );
        retrieved = res.chunks;
        vectorNotice = res.vectorNotice;
      }

      if (!_isActive(run)) return;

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

      run.streamingCitations = citations;
      run.vectorNotice = vectorNotice;
      _syncRunToState(run);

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
   - 当用户询问通用学科知识、制定/导入/调整学习计划或制作闪卡时，直接结合专业知识与工具协助完成。
4. 【回复风格与格式硬约束】：
   - **简洁克制**：严格匹配问题复杂度控制篇幅。简单问题一两句话直接给结论，不要把一句话能说清的事拆解成几百字的长篇大论；仅在用户明确要求详细解释或问题确实复杂时再分步骤展开。
   - **禁止 Emoji**：正文、标题、列表、代码块和图表标签中严禁出现任何 Emoji 表情符号。
   - **图示统一使用 Mermaid**：当需要绘制系统架构、模块/类/继承层级、数据结构、状态机流转或调用流程时，统一且仅使用标准 `mermaid` 代码块（如 `flowchart TD`、`flowchart LR`、`classDiagram`、`sequenceDiagram`、`stateDiagram-v2`），严禁使用 `text` 代码块或纯文本/ASCII 字符框图画示意图。
   - Mermaid 节点标签若包含括号、冒号、引号等特殊字符，务必用双引号包裹（如 `A["ViewModel (状态层)"]`），避免语法错误。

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

      // 4. Multi-turn Agent tool-calling loop (up to 12 tool rounds + 1 forced synthesis round).
      const maxToolRounds = 12;
      final finalContentBuf = StringBuffer();
      final totalReasoningBuf = StringBuffer();
      final turnEvents = <AgentToolEvent>[];
      var toolsEnabled = true;
      var sendToolsOnFinalRound = true;
      var includeReasoningInToolHistory = true;
      String? effectiveReasoningEffort = s.chatReasoningEffort;
      var truncatedByLength = false;

      for (var round = 0; round <= maxToolRounds; round++) {
        final isFinalSynthesisRound = round == maxToolRounds;
        final roundContentBuf = StringBuffer();
        final roundReasoningBuf = StringBuffer();
        final roundToolCalls = <ToolCallSpec>[];
        String? roundFinishReason;
        final sendTools =
            toolsEnabled && (!isFinalSynthesisRound || (turnEvents.isNotEmpty && sendToolsOnFinalRound));
        final roundToolChoice = isFinalSynthesisRound && sendTools ? 'none' : null;

        try {
          await for (final delta in _client.streamChat(
            baseUrl: s.chatBaseUrl,
            apiKey: chatKey,
            model: s.chatModel,
            messages: apiMessages,
            tools: sendTools ? LearningAgentToolkit.toolDefinitions : null,
            toolChoice: roundToolChoice,
            temperature: s.chatTemperature,
            maxTokens: s.chatMaxTokens,
            reasoningEffort: effectiveReasoningEffort,
            cancelToken: cancel,
          )) {
            if (!_isActive(run)) return;
            if (delta.content.isNotEmpty) {
              roundContentBuf.write(delta.content);
            }
            if (delta.reasoning.isNotEmpty) {
              if (roundReasoningBuf.isEmpty && totalReasoningBuf.isNotEmpty) {
                totalReasoningBuf.write('\n\n');
              }
              roundReasoningBuf.write(delta.reasoning);
              totalReasoningBuf.write(delta.reasoning);
            }
            if (delta.toolCalls.isNotEmpty) {
              roundToolCalls.addAll(delta.toolCalls);
            }
            if (delta.finishReason != null && delta.finishReason!.isNotEmpty) {
              roundFinishReason = delta.finishReason;
            }
            run.streamingContent = roundContentBuf.toString();
            run.streamingReasoning = totalReasoningBuf.toString();
            _scheduleSyncRun(run);
          }
        } on AiException catch (e) {
          if (e.statusCode == 400 && roundContentBuf.isEmpty && roundToolCalls.isEmpty) {
            final msgLower = e.message.toLowerCase();
            final hasCustomEffort = effectiveReasoningEffort != null &&
                effectiveReasoningEffort.isNotEmpty &&
                effectiveReasoningEffort != 'auto';
            // 1) reasoning_effort 与 tools 冲突或模型不支持 reasoning_effort：优先降级思考强度以保留工具能力
            if (hasCustomEffort && msgLower.contains('reasoning_effort')) {
              Log.warn('model rejected reasoning_effort payload, retrying without reasoning_effort: ${e.message}');
              effectiveReasoningEffort = 'auto';
              round--;
              continue;
            }
            // 2) 多轮工具历史中的 reasoning_content 不被该网关接受：剥离后重试本轮
            if (round > 0 &&
                includeReasoningInToolHistory &&
                apiMessages.any((m) => m['role'] == 'assistant' && m.containsKey('reasoning_content'))) {
              Log.warn('model rejected reasoning_content in tool history, stripping and retrying: ${e.message}');
              includeReasoningInToolHistory = false;
              for (final m in apiMessages) {
                if (m['role'] == 'assistant') m.remove('reasoning_content');
              }
              round--;
              continue;
            }
            // 3) 最终收尾轮不接受 tool_choice=none：退回不传 tools 重试
            if (isFinalSynthesisRound && sendTools && sendToolsOnFinalRound) {
              Log.warn('model rejected tool_choice=none on final round, retrying without tools: ${e.message}');
              sendToolsOnFinalRound = false;
              round--;
              continue;
            }
            // 4) 首轮不支持 tools：降级为无工具普通对话
            if (round == 0 && toolsEnabled) {
              Log.warn('model rejected tools payload, retrying without tools: ${e.message}');
              toolsEnabled = false;
              round--;
              continue;
            }
          }
          rethrow;
        }

        if (!_isActive(run)) return;

        final hitLengthLimit = roundFinishReason == 'length';
        if (roundToolCalls.isEmpty || isFinalSynthesisRound) {
          finalContentBuf.write(roundContentBuf.toString());
          truncatedByLength = hitLengthLimit;
          break;
        }

        // Model invoked tools: append assistant tool_calls message + execute each tool.
        apiMessages.add({
          'role': 'assistant',
          'content': roundContentBuf.isEmpty ? null : roundContentBuf.toString(),
          'tool_calls': [for (final tc in roundToolCalls) tc.toOpenAiJson()],
          if (includeReasoningInToolHistory && roundReasoningBuf.isNotEmpty)
            'reasoning_content': roundReasoningBuf.toString(),
        });

        for (final tc in roundToolCalls) {
          if (!_isActive(run)) return;
          if (tc.name == 'web_search') {
            run.streamingContent = roundContentBuf.isEmpty ? '正在委托联网模型搜集资料…' : roundContentBuf.toString();
            _syncRunToState(run);
          } else if (tc.name == 'save_library_documents') {
            run.streamingContent = roundContentBuf.isEmpty ? '正在将资料写入文档库并刷新目录…' : roundContentBuf.toString();
            _syncRunToState(run);
          }
          final res = await LearningAgentToolkit.execute(
            ref: ref,
            sessionId: session.id,
            call: tc,
            client: _client,
            cancelToken: cancel,
          );
          if (!_isActive(run)) return;
          if (res.event != null) {
            turnEvents.add(res.event!);
          }
          if (res.pendingAction != null) {
            state = state.copyWith(
              pendingActions: [...state.pendingActions, res.pendingAction!],
            );
          }
          run.streamingToolEvents = List<AgentToolEvent>.of(turnEvents);
          run.streamingContent = roundContentBuf.isEmpty
              ? (tc.name == 'web_search' ? '已获取联网资料，正在整理回复…' : '已执行 ${tc.name}，正在整理结果…')
              : roundContentBuf.toString();
          _syncRunToState(run);
          final toolPayload = Map<String, Object?>.of(res.payload);
          if (hitLengthLimit && toolPayload['status'] == 'error') {
            final prevErr = toolPayload['error']?.toString() ?? '';
            toolPayload['error'] = '$prevErr（本轮输出触及单次最大输出长度上限导致工具参数被截断，请拆分内容后分批调用）';
            toolPayload['truncated_by_length'] = true;
          }
          apiMessages.add({
            'role': 'tool',
            'tool_call_id': tc.id,
            'content': jsonEncode(toolPayload),
          });
        }
      }

      if (!_isActive(run)) return;
      var content = finalContentBuf.toString().trim();
      final reasoning = totalReasoningBuf.toString().trim();
      if (truncatedByLength) {
        final limitDesc = s.chatMaxTokens > 0 ? '${s.chatMaxTokens} tokens' : '模型默认上限';
        if (content.isEmpty) {
          final doneList = turnEvents.isEmpty
              ? ''
              : '\n\n本轮已完成的工具操作：\n${turnEvents.map((e) => '- ${e.summary}').join('\n')}';
          content = '本次回复因达到单次输出长度上限（$limitDesc）而被服务端截断，思考过程耗尽了输出额度，正文尚未开始生成。\n\n'
              '建议：\n'
              '1. 前往「设置 → AI 模型」将「单次最大输出长度」调整为「自动（不限制）」或更高档位；\n'
              '2. 或在输入框底部降低「思考强度」后重新提问。$doneList';
        } else {
          content = '$content\n\n> **提示**：本次回复已达到单次最大输出上限（$limitDesc）而被截断。'
              '你可以直接回复「继续」接着生成，或前往「设置 → AI 模型」将「单次最大输出长度」设为「自动（不限制）」或更高档位。';
        }
      } else if (content.isEmpty && turnEvents.isNotEmpty) {
        content = turnEvents.map((e) => '- ${e.summary}').join('\n');
      }
      if (content.isEmpty && reasoning.isEmpty) {
        throw const AiException(AiErrorKind.invalidResponse, '模型未返回回答');
      }
      final assistantStableId = newLibraryActivityId();
      final completedAt = math.max(now + 1, DateTime.now().millisecondsSinceEpoch);
      final assistantMsg = ChatMessageModel(
        stableId: assistantStableId,
        sessionId: session.id,
        role: 'assistant',
        content: content,
        reasoning: reasoning,
        citations: citations,
        createdAt: completedAt,
      );
      final completedSession = ChatSessionModel(
        id: session.id,
        title: session.title,
        scope: session.scope,
        createdAt: session.createdAt,
        updatedAt: completedAt,
      );
      final finalMessages = [...run.messages, assistantMsg];
      if (ref.read(settingsProvider).saveHistory) {
        history?.addCompletedTurn(completedSession, userMsg, assistantMsg);
        ref.read(syncControllerProvider).onLibraryChanged(kind: 'activity');
      } else {
        _unsavedMessages[session.id] = finalMessages;
      }
      run.disposeTimer();
      _runs.remove(session.id);
      final nextToolEvents = turnEvents.isEmpty
          ? state.messageToolEvents
          : {...state.messageToolEvents, assistantStableId: List<AgentToolEvent>.of(turnEvents)};
      if (state.session?.id == session.id) {
        state = state.copyWith(
          session: completedSession,
          messages: finalMessages,
          messageToolEvents: nextToolEvents,
          streaming: false,
          streamingContent: '',
          streamingReasoning: '',
          streamingCitations: const [],
          streamingToolEvents: const [],
        );
      } else if (turnEvents.isNotEmpty) {
        state = state.copyWith(messageToolEvents: nextToolEvents);
      }
    } on AiException catch (e) {
      if (!_isActive(run)) return;
      run.disposeTimer();
      if (e.kind == AiErrorKind.cancelled) {
        if (state.session?.id == session.id) {
          stop();
        } else {
          _runs.remove(session.id);
        }
      } else {
        _runs.remove(session.id);
        final preservedMessages = _messagesWithPartialError(run, e.message);
        if (state.session?.id == session.id) {
          state = state.copyWith(
            messages: preservedMessages,
            streaming: false,
            streamingContent: '',
            streamingReasoning: '',
            streamingCitations: const [],
            streamingToolEvents: const [],
            error: e.message,
            errorKind: e.kind,
          );
        } else {
          _sessionErrors[session.id] = _SessionErrorSnapshot(
            messages: preservedMessages,
            error: e.message,
            errorKind: e.kind,
            lastQuestion: q,
          );
        }
      }
    } catch (e, st) {
      Log.error('Agent ask failed', e, st);
      if (_isActive(run)) {
        run.disposeTimer();
        _runs.remove(session.id);
        final errText = '回答生成失败：$e';
        final preservedMessages = _messagesWithPartialError(run, errText);
        if (state.session?.id == session.id) {
          state = state.copyWith(
            messages: preservedMessages,
            streaming: false,
            streamingContent: '',
            streamingReasoning: '',
            streamingCitations: const [],
            streamingToolEvents: const [],
            error: errText,
            errorKind: AiErrorKind.network,
          );
        } else {
          _sessionErrors[session.id] = _SessionErrorSnapshot(
            messages: preservedMessages,
            error: errText,
            errorKind: AiErrorKind.network,
            lastQuestion: q,
          );
        }
      }
    } finally {
      run.disposeTimer();
      if (identical(_runs[session.id], run)) _runs.remove(session.id);
    }
  }

  Future<void> retryLast() async {
    final q = state.lastQuestion;
    if (q == null || q.isEmpty) return;
    var msgs = state.messages;
    if (msgs.isNotEmpty && msgs.last.role == 'assistant' && msgs.last.content.contains('*（生成中断：')) {
      msgs = msgs.sublist(0, msgs.length - 1);
    }
    if (msgs.isNotEmpty && msgs.last.role == 'user') {
      msgs = msgs.sublist(0, msgs.length - 1);
    }
    if (!identical(msgs, state.messages)) {
      state = state.copyWith(messages: msgs, clearError: true);
    }
    await ask(q);
  }
}
