import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../core/database/app_database.dart';
import '../../core/database/novel_repository.dart';
import '../../core/llm/llm_types.dart';
import '../../core/llm/provider_client_factory.dart';
import '../../core/llm/stream_progress.dart';
import '../../core/llm/token_usage_ledger.dart';
import '../../core/prompts/prompt_library.dart';
import '../../core/prompts/prompt_limits.dart';
import '../../core/prompts/prompt_templates.dart';
import '../../core/security/api_key_vault.dart';
import '../../core/storage/blob_store.dart';
import '../../core/theme/design_tokens.dart';
import '../../core/utils/prompt_guard.dart';
import '../../core/widgets/effort_selector_bar.dart';
import '../../core/widgets/streaming_status_chip.dart';
import '../../core/widgets/thinking_process_card.dart';
import '../../core/widgets/zm_widgets.dart';
import '../../domain/creation/creation_session_engine.dart';
import '../../domain/models/blueprint_models.dart';
import '../../domain/models/novel_domain.dart';
import '../../domain/writing/assistant_patch.dart';
import '../../domain/writing/assistant_tools.dart';
import '../../domain/writing/context_builder.dart';
import '../app_settings/model_selector_sheet.dart';
import 'blueprint_review_card.dart';

/// 跨页面触发「增量新卷共创（Arc Expansion）」模式（如从「大纲伏笔」页一键唤起）
class ArcExpansionTriggerNotifier extends FamilyNotifier<int, String> {
  @override
  int build(String arg) => 0;

  void trigger() => state++;
}

final arcExpansionTriggerProvider =
    NotifierProvider.family<ArcExpansionTriggerNotifier, int, String>(
      ArcExpansionTriggerNotifier.new,
    );

/// 块淘汰（Block Eviction）对话窗口裁剪：
/// 以 [blockSize] 为单位整块丢弃最旧消息，使连续 [blockSize] 轮共享同一对话前缀，
/// 避免滑窗每轮前移 1 条导致 KV Prefix Cache 全量失效。
@visibleForTesting
List<T> selectCacheFriendlyHistory<T>(
  List<T> all, {
  int blockSize = 12,
  int maxWindow = 24,
}) {
  if (all.length <= maxWindow || blockSize <= 0) {
    return List<T>.from(all);
  }
  final overflow = all.length - maxWindow;
  final dropBlocks = (overflow + blockSize - 1) ~/ blockSize;
  final start = (dropBlocks * blockSize).clamp(0, all.length);
  return all.sublist(start);
}

/// 作品助手统一视图：
/// - 若作品存在未完成的初始立项会话，自动打开「立项共创（五阶段状态机 + Drift 持久化恢复）」；
/// - 若作者在写作中途点击「规划新卷」，随时进入可暂停/可恢复的「新卷共创（arc_expansion）」模式；
/// - 否则打开「写作助手（本地按需工具集 zm-tool + 双断点 KV Cache + zm-patch v2 逐项确认卡）」。
class AssistantChatView extends ConsumerStatefulWidget {
  const AssistantChatView({
    super.key,
    required this.novelId,
    this.resolveStyleCard,
    this.resolveSourceContext,
    this.onCreationConfirmed,
  });

  final String novelId;
  final Future<String?> Function(NovelBundle bundle)? resolveStyleCard;
  final Future<String?> Function(NovelBundle bundle)? resolveSourceContext;
  final VoidCallback? onCreationConfirmed;

  @override
  ConsumerState<AssistantChatView> createState() => _AssistantChatViewState();
}

class _AssistantChatViewState extends ConsumerState<AssistantChatView> {
  static const _uuid = Uuid();
  static const _kAccessMode = 'assistant.accessMode';

  final _inputCtrl = TextEditingController();
  final _scrollCtrl = ScrollController();
  final _progress = StreamProgressTracker();

  ChatThread? _thread;
  CreationSessionEngine? _engine;
  ProviderRecord? _sessionProvider;
  ReasoningEffort? _sessionEffort;
  AssistantAccessMode _accessMode = AssistantAccessMode.readOnly;

  bool _loading = true;
  bool _streaming = false;
  String _streamingBuffer = '';
  String? _error;
  bool _hasExpansionDraft = false;
  int _handledExpansionTrigger = 0;

  AssistantPatch? _pendingPatch;
  List<AssistantPatchPreviewItem> _pendingPatchItems = const [];
  final Set<String> _selectedPatchItemIds = {};
  final Set<String> _expandedPatchItemIds = {};

  CancelToken? _cancel;
  final Map<String, ({String text, double seconds, UsageReport? usage})>
  _messageThinkings = {};
  final Map<String, List<String>> _messageToolTraces = {};
  final Map<String, String> _sentDynamicPrefixByMsgId = {};
  String? _lastDynamicFingerprint;

  bool get _isCreation =>
      _thread?.purpose == 'creation' || _thread?.purpose == 'arc_expansion';
  bool get _isArcExpansion => _thread?.purpose == 'arc_expansion';

  @override
  void initState() {
    super.initState();
    _initThread();
  }

  @override
  void dispose() {
    _cancel?.cancel();
    _progress.dispose();
    _inputCtrl.dispose();
    _scrollCtrl.dispose();
    unawaited(_disableWakelockSafely());
    super.dispose();
  }

  Future<void> _enableWakelockSafely() async {
    try {
      await WakelockPlus.enable();
    } catch (_) {}
  }

  Future<void> _disableWakelockSafely() async {
    try {
      await WakelockPlus.disable();
    } catch (_) {}
  }

  Future<ChatThread> _ensureThread(
    AppDatabase db,
    String purpose, {
    bool skipsClarification = false,
  }) async {
    final threads = await db.getChatThreads(widget.novelId);
    final existing = threads.where((t) => t.purpose == purpose).firstOrNull;
    if (existing != null) return existing;

    final id = _uuid.v4();
    await db.upsertChatThread(
      ChatThreadsCompanion.insert(
        id: id,
        novelId: widget.novelId,
        purpose: purpose,
        skipsClarification: Value(skipsClarification),
        createdAt: DateTime.now(),
      ),
    );
    return (await db.getChatThreads(
      widget.novelId,
    )).firstWhere((t) => t.id == id);
  }

  Future<void> _refreshExpansionDraftFlag(AppDatabase db) async {
    final threads = await db.getChatThreads(widget.novelId);
    final exp = threads.where((t) => t.purpose == 'arc_expansion').firstOrNull;
    final hasCache =
        exp != null && (await db.loadCreationCache(exp.id)) != null;
    if (mounted) setState(() => _hasExpansionDraft = hasCache);
  }

  Future<void> _initThread() async {
    final db = ref.read(appDatabaseProvider);
    final repo = ref.read(novelRepositoryProvider);
    final prefs = await SharedPreferences.getInstance();
    final modeStr = prefs.getString(_kAccessMode);
    if (modeStr == AssistantAccessMode.readWrite.name) {
      _accessMode = AssistantAccessMode.readWrite;
    }

    final pendingCreation = await repo.hasPendingCreationThread(widget.novelId);
    final triggerVal = ref.read(arcExpansionTriggerProvider(widget.novelId));
    if (!pendingCreation && triggerVal > _handledExpansionTrigger) {
      _handledExpansionTrigger = triggerVal;
      await _openArcExpansion(fromInit: true);
      return;
    }

    final threads = await db.getChatThreads(widget.novelId);
    ChatThread? target;
    if (pendingCreation) {
      target = threads.where((t) => t.purpose == 'creation').firstOrNull;
    }
    target ??= await _ensureThread(db, 'writing');

    final expThread = threads
        .where((t) => t.purpose == 'arc_expansion')
        .firstOrNull;
    final hasExpDraft =
        expThread != null && (await db.loadCreationCache(expThread.id)) != null;

    _thread = target;
    _hasExpansionDraft = hasExpDraft;

    if (target.purpose == 'creation') {
      final cachedJson = await db.loadCreationCache(target.id);
      CreationSessionState state;
      if (cachedJson != null) {
        try {
          state = CreationSessionState.fromJson(
            jsonDecode(cachedJson) as Map<String, dynamic>,
          );
        } catch (_) {
          state = CreationSessionState();
        }
      } else {
        final novel = await db.getNovel(widget.novelId);
        state = CreationSessionState(brief: novel?.synopsis ?? '');
      }
      _engine = CreationSessionEngine(state);

      // 新建一句话立项 / 完整思路立项：首进自动触发启动
      final existingMsgs = await db.getChatMessages(target.id);
      if (mounted) setState(() => _loading = false);
      if (existingMsgs.isEmpty &&
          state.phase == CreationPhase.collecting &&
          state.brief.trim().isNotEmpty &&
          _activeProvider != null) {
        if (target.skipsClarification) {
          await _appendMessage('user', state.brief);
          await _appendMessage('assistant', '已收到完整思路，跳过问答直接规划卷章结构…');
          await _runCreationStream(CreationStreamKind.structure);
        } else {
          await _appendMessage('user', state.brief);
          await _runCreationStream(CreationStreamKind.clarify);
        }
      }
      return;
    }

    if (mounted) setState(() => _loading = false);
  }

  Future<void> _openArcExpansion({bool fromInit = false}) async {
    if (_streaming) return;
    final db = ref.read(appDatabaseProvider);
    final repo = ref.read(novelRepositoryProvider);
    final thread = await _ensureThread(db, 'arc_expansion');
    final cachedJson = await db.loadCreationCache(thread.id);

    CreationSessionState state;
    if (cachedJson != null) {
      try {
        state = CreationSessionState.fromJson(
          jsonDecode(cachedJson) as Map<String, dynamic>,
        );
        state.mode = CreationSessionMode.arcExpansion;
      } catch (_) {
        state = CreationSessionState(mode: CreationSessionMode.arcExpansion);
      }
    } else {
      final bundle = await repo.loadBundle(widget.novelId);
      final sourceCtx = bundle == null
          ? null
          : await widget.resolveSourceContext?.call(bundle);
      final anchor = bundle == null
          ? ''
          : CreationSessionEngine.buildExpansionAnchor(
              bundle,
              sourceContext: sourceCtx,
            );
      state = CreationSessionState(
        mode: CreationSessionMode.arcExpansion,
        existingBookAnchor: anchor,
      );
      await db.saveCreationCache(thread.id, jsonEncode(state.toJson()));
    }

    if (!mounted) return;
    setState(() {
      _thread = thread;
      _engine = CreationSessionEngine(state);
      _error = null;
      _pendingPatch = null;
      _pendingPatchItems = const [];
      _hasExpansionDraft = true;
      if (fromInit) _loading = false;
    });
    _scrollToBottom();
  }

  Future<void> _switchToWritingThread() async {
    if (_streaming) return;
    await _persistCreationState();
    final db = ref.read(appDatabaseProvider);
    final writing = await _ensureThread(db, 'writing');
    await _refreshExpansionDraftFlag(db);
    if (!mounted) return;
    setState(() {
      _thread = writing;
      _engine = null;
      _error = null;
    });
    _scrollToBottom();
  }

  Future<void> _discardArcExpansion() async {
    final thread = _thread;
    if (thread == null || thread.purpose != 'arc_expansion' || _streaming) return;
    final ok = await showZmConfirmDialog(
      context,
      title: '放弃当前新卷规划草稿？',
      message: '将清空尚未落库的新卷规划进度，不影响已有卷章与正文。',
      confirmLabel: '放弃草稿',
      destructive: true,
    );
    if (!ok) return;
    final db = ref.read(appDatabaseProvider);
    await db.deleteCreationCache(thread.id);
    await db.clearChatMessages(thread.id);
    final writing = await _ensureThread(db, 'writing');
    if (!mounted) return;
    setState(() {
      _thread = writing;
      _engine = null;
      _hasExpansionDraft = false;
      _error = null;
    });
  }

  Future<void> _toggleSkipClarification(bool value) async {
    final thread = _thread;
    if (thread == null) return;
    final db = ref.read(appDatabaseProvider);
    await db.upsertChatThread(
      ChatThreadsCompanion.insert(
        id: thread.id,
        novelId: thread.novelId,
        purpose: thread.purpose,
        skipsClarification: Value(value),
        createdAt: thread.createdAt,
      ),
    );
    if (!mounted) return;
    setState(() {
      _thread = ChatThread(
        id: thread.id,
        novelId: thread.novelId,
        purpose: thread.purpose,
        skipsClarification: value,
        createdAt: thread.createdAt,
      );
    });
  }

  ProviderRecord? get _activeProvider =>
      _sessionProvider ?? ref.read(defaultProviderProvider);

  Future<String?> _appendMessage(
    String role,
    String content, {
    String? thinkingText,
    double thinkingSeconds = 0,
    UsageReport? usage,
    List<String>? toolTraces,
  }) async {
    final thread = _thread;
    if (thread == null || content.trim().isEmpty) return null;
    final id = _uuid.v4();
    if (thinkingText != null && thinkingText.trim().isNotEmpty) {
      _messageThinkings[id] = (
        text: thinkingText,
        seconds: thinkingSeconds,
        usage: usage,
      );
    }
    if (toolTraces != null && toolTraces.isNotEmpty) {
      _messageToolTraces[id] = toolTraces;
    }
    await ref
        .read(appDatabaseProvider)
        .insertChatMessage(
          ChatMessagesCompanion.insert(
            id: id,
            threadId: thread.id,
            role: role,
            content: content.trim(),
            createdAt: DateTime.now(),
          ),
        );
    _scrollToBottom();
    return id;
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.animateTo(
          _scrollCtrl.position.maxScrollExtent,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> _persistCreationState() async {
    final thread = _thread;
    final engine = _engine;
    if (thread == null || engine == null) return;
    await ref
        .read(appDatabaseProvider)
        .saveCreationCache(thread.id, jsonEncode(engine.state.toJson()));
  }

  // ---- 发送消息路由 ----

  Future<void> _sendInput() async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty || _streaming) return;
    if (_activeProvider == null) {
      showZmSnackBar(context, '请先在「设置 → 模型提供商」配置一个接口', isError: true);
      return;
    }
    _inputCtrl.clear();
    await _appendMessage('user', text);

    if (_isCreation) {
      await _routeCreationInput(text);
    } else {
      await _sendWritingAssistant();
    }
  }

  Future<void> _routeCreationInput(String text) async {
    final engine = _engine!;
    switch (engine.state.phase) {
      case CreationPhase.collecting:
        if (engine.state.brief.trim().isEmpty) {
          engine.state.brief = text;
        } else {
          engine.state.qaText += '【作者回答】\n$text\n';
        }
        await _persistCreationState();
        if (_thread?.skipsClarification == true) {
          await _runCreationStream(CreationStreamKind.structure);
        } else {
          await _runCreationStream(CreationStreamKind.clarify);
        }
      case CreationPhase.proposing:
        await _runCreationStream(CreationStreamKind.structure, feedback: text);
      case CreationPhase.blueprintReady:
      case CreationPhase.outlining:
        if (engine.state.blueprint != null) {
          await _runCreationStream(CreationStreamKind.revise, feedback: text);
        } else {
          await _runCreationStream(CreationStreamKind.foundation, feedback: text);
        }
      case CreationPhase.confirmed:
        await _appendMessage('assistant', '作品已完成立项落库，请切换到「写作」或「大纲伏笔」页继续创作。');
    }
  }

  Future<void> _runCreationStream(
    CreationStreamKind kind, {
    String? feedback,
    int chapterNameVolIdx = -1,
  }) async {
    final provider = _activeProvider;
    final engine = _engine;
    if (provider == null || engine == null || _streaming) return;

    final repo = ref.read(novelRepositoryProvider);
    final bundle = await repo.loadBundle(widget.novelId);
    if (bundle == null) return;
    final lib = ref.read(promptLibraryProvider);

    // 补充约束：增量前情锚点 + 智能标签命中 + R18 + 文风对齐
    final supplements = <String>[];
    if (engine.state.isExpansion &&
        engine.state.existingBookAnchor.trim().isNotEmpty &&
        kind != CreationStreamKind.volumeBatch &&
        kind != CreationStreamKind.chapterBatch) {
      supplements.add(engine.state.existingBookAnchor.trim());
    }
    final enabledTags = decodeStringList(bundle.novel.enabledTagIdsJson);
    final tagSup = lib.matchedSupplement(enabledTags, engine.state.brief);
    if (tagSup != null) supplements.add(tagSup);
    if (bundle.novel.r18Enabled) {
      supplements.add(await lib.r18Supplement(engine.state.brief));
    }
    final styleCard = await widget.resolveStyleCard?.call(bundle);
    if (styleCard != null && styleCard.isNotEmpty) {
      supplements.add('【文风档案对齐】\n规划 style_guide 与叙事基调时须与以下文风档案保持一致：\n$styleCard');
    }
    final supplement = supplements.isEmpty ? null : supplements.join('\n\n');
    final sourceCtx = await widget.resolveSourceContext?.call(bundle);

    List<LLMMessage> msgs;
    switch (kind) {
      case CreationStreamKind.clarify:
        msgs = PromptTemplates.creationClarify(
          library: lib,
          brief: engine.state.brief,
          qaHistory: engine.state.qaText,
          supplement: supplement,
          sourceContext: sourceCtx,
        );
      case CreationStreamKind.structure:
        msgs = PromptTemplates.creationStructure(
          library: lib,
          brief: engine.state.brief,
          qaHistory: engine.state.qaText,
          feedback: feedback,
          supplement: supplement,
          sourceContext: sourceCtx,
        );
      case CreationStreamKind.foundation:
        msgs = PromptTemplates.creationFoundation(
          library: lib,
          brief: engine.state.brief,
          qaHistory: engine.state.qaText,
          structureJson: engine.state.proposal?.toPrettyJson() ?? '{}',
          feedback: feedback,
          supplement: supplement,
          sourceContext: sourceCtx,
        );
      case CreationStreamKind.revise:
        msgs = PromptTemplates.creationRevise(
          library: lib,
          blueprintJson: engine.state.blueprint?.toPrettyJson() ?? '{}',
          feedback: feedback ?? '',
          supplement: supplement,
        );
      case CreationStreamKind.volumeBatch:
        final targets = engine.pendingVolumes(engine.state.volumesPerBatch);
        if (targets.isEmpty) return;
        msgs = PromptTemplates.creationVolumeBatch(
          library: lib,
          staticContext: engine.staticBatchContext(sourceWindow: sourceCtx),
          context: engine.dynamicVolumeBatchContext(targets),
          targets: targets,
          supplement: supplement,
        );
      case CreationStreamKind.chapterNames:
        final bp = engine.state.blueprint;
        if (bp == null ||
            chapterNameVolIdx < 0 ||
            chapterNameVolIdx >= bp.volumes.length) {
          return;
        }
        final vol = bp.volumes[chapterNameVolIdx];
        final ctx =
            '【书名】${bp.titleSuggestion ?? ''}\n【梗概】${bp.synopsis ?? ''}\n【目标卷】${vol.name ?? '本卷'}（本章数：${vol.chapters.length}）';
        msgs = PromptTemplates.creationChapterNames(
          library: lib,
          context: ctx,
          supplement: supplement,
        );
      case CreationStreamKind.chapterBatch:
        final targets = engine.pendingChapters(engine.state.chaptersPerBatch);
        if (targets.isEmpty) return;
        msgs = PromptTemplates.creationChapterBatch(
          library: lib,
          staticContext: engine.staticBatchContext(sourceWindow: sourceCtx),
          context: engine.dynamicChapterBatchContext(targets),
          targets: targets,
          supplement: supplement,
        );
    }

    msgs = PromptTemplates.applyingExtra(provider.systemPromptExtra, msgs);
    if (!mounted) return;
    if (!await PromptGuard.authorize(
      context,
      totalChars: msgs.totalContentChars,
    )) {
      return;
    }

    setState(() {
      _streaming = true;
      _error = null;
      _streamingBuffer = '';
    });
    _cancel = CancelToken();
    _progress.begin();
    await _enableWakelockSafely();

    final raw = StringBuffer();
    try {
      final client = await createClientForProvider(
        provider,
        ref.read(apiKeyVaultProvider),
        defaultReasoningEffort: _sessionEffort,
      );
      await for (final ev in client.streamChat(
        msgs,
        config: GenerationConfig(
          temperature: provider.temperature,
          maxTokens: provider.maxTokens,
          enablePromptCacheControl: true,
        ),
        cancelToken: _cancel,
      )) {
        _progress.handle(ev);
        if (ev is ContentDelta) raw.write(ev.text);
      }
      if (_cancel?.isCancelled ?? false) return;

      final turnUsage = _progress.lastCompletedUsage;
      final turnThinking = _progress.lastCompletedReasoningText;
      final turnThinkingSec = _progress.lastCompletedThinkingSeconds;
      if (turnUsage != null) {
        unawaited(
          ref
              .read(tokenUsageLedgerProvider.notifier)
              .recordUsage(
                usage: turnUsage,
                category: UsageCategory.assistant,
                provider: provider,
                novelId: widget.novelId,
                effort: _sessionEffort,
              ),
        );
      }

      final outcome = engine.settle(
        kind: kind,
        raw: raw.toString(),
        chapterNameTargetIndex: chapterNameVolIdx,
      );
      await _persistCreationState();

      if (outcome.error != null) {
        setState(() => _error = outcome.error);
      }
      if (outcome.message != null) {
        await _appendMessage(
          'assistant',
          outcome.message!,
          thinkingText: turnThinking,
          thinkingSeconds: turnThinkingSec,
          usage: turnUsage,
        );
      }

      if (mounted) {
        setState(() => _streaming = false);
      }
      _progress.finish();
      await _disableWakelockSafely();
      _scrollToBottom();

      if (outcome.nextStep == CreationNextStep.requestStructure) {
        await _runCreationStream(CreationStreamKind.structure);
      } else if (outcome.autoNext && mounted) {
        await Future<void>.delayed(const Duration(seconds: 1));
        if (mounted && engine.state.autoContinue) {
          await _runCreationStream(kind);
        }
      }
      return;
    } catch (e) {
      if (mounted) setState(() => _error = '请求失败：$e');
    } finally {
      _progress.finish();
      await _disableWakelockSafely();
      if (mounted) setState(() => _streaming = false);
    }
  }

  Future<void> _confirmAndPersistBlueprint() async {
    final engine = _engine;
    final bp = engine?.state.blueprint;
    if (engine == null || bp == null) return;
    final db = ref.read(appDatabaseProvider);

    if (_isArcExpansion) {
      final summary = await CreationSessionEngine.persistExpansionToDb(
        db: db,
        novelId: widget.novelId,
        blueprint: bp,
      );
      engine.state.phase = CreationPhase.confirmed;
      if (_thread != null) {
        await db.deleteCreationCache(_thread!.id);
        await db.clearChatMessages(_thread!.id);
      }
      final writing = await _ensureThread(db, 'writing');
      if (mounted) {
        setState(() {
          _thread = writing;
          _engine = null;
          _hasExpansionDraft = false;
          _error = null;
        });
        showZmSnackBar(
          context,
          '已增量落库 ${summary.volumes} 卷 ${summary.chapters} 章'
          '${summary.characters > 0 ? ' · 新增 ${summary.characters} 角色' : ''}'
          '${summary.foreshadowings > 0 ? ' · 登记 ${summary.foreshadowings} 伏笔' : ''}！',
        );
        widget.onCreationConfirmed?.call();
      }
      return;
    }

    await CreationSessionEngine.persistBlueprintToDb(
      db: db,
      novelId: widget.novelId,
      blueprint: bp,
    );
    engine.state.phase = CreationPhase.confirmed;
    if (_thread != null) {
      await db.deleteCreationCache(_thread!.id);
    }
    if (mounted) {
      showZmSnackBar(context, '作品蓝图已落库，可以开始写作了！');
      widget.onCreationConfirmed?.call();
    }
  }

  // ---- 写作助手对话（本地按需工具集 zm-tool + 双断点 KV Cache + zm-patch v2） ----

  Future<void> _sendWritingAssistant() async {
    final provider = _activeProvider;
    final thread = _thread;
    if (provider == null || thread == null) return;

    final repo = ref.read(novelRepositoryProvider);
    final bundle = await repo.loadBundle(widget.novelId);
    if (bundle == null) return;
    final lib = ref.read(promptLibraryProvider);

    final styleCard = await widget.resolveStyleCard?.call(bundle);
    // 读写协议常驻 system 以稳固 KV Prefix Cache，权限开关只作为动态末尾状态说明
    final rwProtocol = lib.resolvedText(PromptID.assistantReadWrite);
    final r18Text = bundle.novel.r18Enabled
        ? await lib.r18Supplement(bundle.novel.synopsis)
        : null;

    final budget = PromptTemplates.adjustedInputBudget(
      provider.contextBudgetChars,
      [
        AssistantToolProtocol.systemInstruction,
        rwProtocol,
        r18Text,
        styleCard,
        provider.systemPromptExtra,
      ],
    );
    final refCtx = ContextBuilder.buildAssistantContext(
      bundle: bundle,
      budgetChars: budget,
    );

    final systemBase = PromptTemplates.writingAssistantSystem(
      library: lib,
      title: bundle.novel.title,
      synopsis: bundle.novel.synopsis,
      styleGuide: bundle.novel.styleGuide,
      styleCard: styleCard,
    );

    final dbMsgs = await ref.read(appDatabaseProvider).getChatMessages(thread.id);
    final recent = selectCacheFriendlyHistory(dbMsgs);
    final dynamicState = refCtx.dynamicSuffix.trim().isNotEmpty
        ? refCtx.dynamicSuffix.trim()
        : (refCtx.staticPrefix.trim().isEmpty ? refCtx.rendered.trim() : '');

    final assembled = AssistantPromptAssembler.buildMessages(
      systemBase: systemBase,
      rwProtocol: rwProtocol,
      r18Text: r18Text,
      providerExtra: provider.systemPromptExtra,
      staticPrefix: refCtx.staticPrefix,
      history: [
        for (final m in recent)
          (id: m.id, role: m.role, content: m.content),
      ],
      dynamicState: dynamicState,
      accessMode: _accessMode,
      sentDynamicPrefixByMsgId: _sentDynamicPrefixByMsgId,
      lastSentDynamicFingerprint: _lastDynamicFingerprint,
    );
    if (assembled.currentMsgId != null &&
        assembled.currentDynamicPrefix != null) {
      _sentDynamicPrefixByMsgId[assembled.currentMsgId!] =
          assembled.currentDynamicPrefix!;
    }
    _lastDynamicFingerprint = assembled.newDynamicFingerprint;

    if (!mounted) return;
    if (!await PromptGuard.authorize(
      context,
      totalChars: assembled.messages.totalContentChars,
    )) {
      return;
    }

    setState(() {
      _streaming = true;
      _error = null;
      _streamingBuffer = '';
      _pendingPatch = null;
      _pendingPatchItems = const [];
      _selectedPatchItemIds.clear();
      _expandedPatchItemIds.clear();
    });
    _cancel = CancelToken();
    _progress.begin();
    await _enableWakelockSafely();

    final executor = AssistantToolExecutor(
      bundle: bundle,
      blobStore: ref.read(blobStoreProvider),
      resolveSourceContext: widget.resolveSourceContext,
    );

    try {
      final client = await createClientForProvider(
        provider,
        ref.read(apiKeyVaultProvider),
        defaultReasoningEffort: _sessionEffort,
      );
      var activeMsgs = List<LLMMessage>.from(assembled.messages);
      var finalText = '';
      final thinkingParts = <String>[];
      var totalThinkSec = 0.0;
      UsageReport? lastTurnUsage;
      final collectedTraces = <String>[];

      // 最多支持 4 轮本地工具查阅（zm-tool / 兼容 zm-search），双断点 KV Prefix Cache
      for (var toolRound = 0; toolRound <= 4; toolRound++) {
        if (toolRound > 0) _progress.begin();
        final buf = StringBuffer();
        await for (final ev in client.streamChat(
          activeMsgs,
          config: GenerationConfig(
            temperature: provider.temperature,
            maxTokens: provider.maxTokens,
            enablePromptCacheControl: true,
          ),
          cancelToken: _cancel,
        )) {
          _progress.handle(ev);
          if (ev is ContentDelta) {
            buf.write(ev.text);
            if (mounted) setState(() => _streamingBuffer = buf.toString());
          }
        }
        final roundUsage = _progress.lastCompletedUsage;
        if (roundUsage != null) {
          lastTurnUsage = roundUsage;
          unawaited(
            ref
                .read(tokenUsageLedgerProvider.notifier)
                .recordUsage(
                  usage: roundUsage,
                  category: UsageCategory.assistant,
                  provider: provider,
                  novelId: widget.novelId,
                  effort: _sessionEffort,
                ),
          );
        }
        if (_progress.lastCompletedReasoningText.trim().isNotEmpty) {
          thinkingParts.add(_progress.lastCompletedReasoningText.trim());
          totalThinkSec += _progress.lastCompletedThinkingSeconds;
        }
        if (_cancel?.isCancelled ?? false) return;

        final roundText = buf.toString().trim();
        final toolCalls = AssistantToolProtocol.extractCalls(roundText);
        if (toolCalls.isNotEmpty && toolRound < 4) {
          if (mounted) {
            setState(
              () => _streamingBuffer =
                  '正在本地查阅资料（第 ${toolRound + 1} 轮）…',
            );
          }
          final toolRes = await executor.execute(toolCalls);
          collectedTraces.addAll([
            for (final label in toolRes.traceLabels)
              '$label（${toolRes.elapsedMs}ms）',
          ]);
          activeMsgs = AssistantPromptAssembler.appendToolRound(
            activeMsgs,
            assistantToolCallText: roundText,
            toolEvidenceText: toolRes.output,
          );
          continue;
        }
        finalText = AssistantToolProtocol.stripToolBlocks(roundText);
        break;
      }

      final mergedThinking = thinkingParts.join('\n\n---\n\n');
      if (finalText.isNotEmpty) {
        if (_accessMode == AssistantAccessMode.readWrite) {
          final extracted = AssistantPatch.extract(finalText);
          await _appendMessage(
            'assistant',
            extracted.cleanedText.isEmpty
                ? '已生成设定/大纲变更提案，请审阅下方确认卡片：'
                : extracted.cleanedText,
            thinkingText: mergedThinking,
            thinkingSeconds: totalThinkSec,
            usage: lastTurnUsage,
            toolTraces: collectedTraces,
          );
          if (extracted.patch != null) {
            final latestBundle = await repo.loadBundle(widget.novelId);
            if (latestBundle != null && mounted) {
              final items = extracted.patch!.previewItems(latestBundle);
              setState(() {
                _pendingPatch = extracted.patch;
                _pendingPatchItems = items;
                _selectedPatchItemIds
                  ..clear()
                  ..addAll(items.where((e) => !e.isWarning).map((e) => e.id));
                _expandedPatchItemIds.clear();
              });
              _scrollToBottom();
            }
          }
        } else {
          await _appendMessage(
            'assistant',
            finalText,
            thinkingText: mergedThinking,
            thinkingSeconds: totalThinkSec,
            usage: lastTurnUsage,
            toolTraces: collectedTraces,
          );
        }
      }
    } catch (e) {
      if (mounted) setState(() => _error = '助手请求失败：$e');
    } finally {
      _progress.finish();
      await _disableWakelockSafely();
      if (mounted) {
        setState(() {
          _streaming = false;
          _streamingBuffer = '';
        });
      }
    }
  }

  Future<void> _applyPatch() async {
    final patch = _pendingPatch;
    if (patch == null || _selectedPatchItemIds.isEmpty) return;
    final bundle = await ref
        .read(novelRepositoryProvider)
        .loadBundle(widget.novelId);
    if (bundle == null) return;
    final results = await patch.applyToDb(
      db: ref.read(appDatabaseProvider),
      bundle: bundle,
      selectedItemIds: _selectedPatchItemIds,
    );
    setState(() {
      _pendingPatch = null;
      _pendingPatchItems = const [];
      _selectedPatchItemIds.clear();
      _expandedPatchItemIds.clear();
    });
    if (mounted) {
      showZmSnackBar(context, results.join('；'));
    }
  }

  Future<void> _toggleAccessMode() async {
    final next = _accessMode == AssistantAccessMode.readOnly
        ? AssistantAccessMode.readWrite
        : AssistantAccessMode.readOnly;
    setState(() => _accessMode = next);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kAccessMode, next.name);
  }

  // ---- 快捷引用动作（适配手机小屏，少打字直达核心工具） ----

  Future<void> _pickVolumeToQuote() async {
    final bundle = await ref
        .read(novelRepositoryProvider)
        .loadBundle(widget.novelId);
    if (!mounted || bundle == null) return;
    final chosen = await showModalBottomSheet<String>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(16, 14, 16, 6),
              child: Text(
                '选择要让助手查阅的卷纲',
                style: TextStyle(fontWeight: FontWeight.w600, fontSize: 15),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.menu_book_outlined),
              title: const Text('全书各卷卷纲概览'),
              onTap: () => Navigator.of(ctx).pop('all'),
            ),
            for (final v in bundle.volumes)
              ListTile(
                leading: const Icon(Icons.layers_outlined),
                title: Text('第${v.volume.sortOrder}卷：${v.volume.name}'),
                subtitle: Text(
                  '${v.chapters.length} 章 · ${(v.volume.outline ?? '').trim().isEmpty ? '无卷纲' : '有卷纲'}',
                ),
                onTap: () => Navigator.of(ctx).pop(v.volume.name),
              ),
          ],
        ),
      ),
    );
    if (chosen == null || !mounted) return;
    final prompt = chosen == 'all'
        ? '请调用本地工具读取全书各卷完整卷纲，帮我分析整体节奏与后续发展建议：'
        : '请调用本地工具读取《$chosen》的完整卷纲和章节细纲，帮我：';
    _insertToInput(prompt);
  }

  Future<void> _pickChapterToQuote() async {
    final bundle = await ref
        .read(novelRepositoryProvider)
        .loadBundle(widget.novelId);
    if (!mounted || bundle == null) return;
    final hasRef = (bundle.novel.sourceProfileId ?? '').trim().isNotEmpty;
    final chCtrl = TextEditingController(
      text: bundle.allChaptersInOrder.isNotEmpty
          ? '${bundle.allChaptersInOrder.length}'
          : '1',
    );
    var source = 'novel';
    var mode = 'full';

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setLocal) => AlertDialog(
          title: const Text('引用章节正文 / 细纲'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (hasRef) ...[
                SegmentedButton<String>(
                  showSelectedIcon: false,
                  segments: const [
                    ButtonSegment(value: 'novel', label: Text('本作章节')),
                    ButtonSegment(value: 'reference', label: Text('关联原作')),
                  ],
                  selected: {source},
                  onSelectionChanged: (s) => setLocal(() => source = s.first),
                ),
                const SizedBox(height: 10),
              ],
              TextField(
                controller: chCtrl,
                decoration: const InputDecoration(
                  labelText: '章号、范围或章名',
                  hintText: '如 12 或 248-250',
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 6,
                children: [
                  ChoiceChip(
                    label: const Text('完整正文'),
                    selected: mode == 'full',
                    onSelected: (_) => setLocal(() => mode = 'full'),
                  ),
                  if (source == 'novel')
                    ChoiceChip(
                      label: const Text('细纲摘要'),
                      selected: mode == 'outline',
                      onSelected: (_) => setLocal(() => mode = 'outline'),
                    ),
                  ChoiceChip(
                    label: const Text('末尾节选'),
                    selected: mode == 'tail',
                    onSelected: (_) => setLocal(() => mode = 'tail'),
                  ),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('填入提问栏'),
            ),
          ],
        ),
      ),
    );
    final chapterStr = chCtrl.text.trim();
    chCtrl.dispose();
    if (ok != true || chapterStr.isEmpty || !mounted) return;
    final srcLabel = source == 'reference' ? '原作' : '本作';
    final modeLabel = mode == 'outline'
        ? '细纲与摘要'
        : mode == 'tail'
        ? '正文末尾'
        : '完整原文';
    _insertToInput('请调用本地工具读取$srcLabel第$chapterStr章的$modeLabel，帮我：');
  }

  void _insertToInput(String text) {
    final cur = _inputCtrl.text.trim();
    final next = cur.isEmpty ? text : '$cur\n$text';
    _inputCtrl.text = next;
    _inputCtrl.selection = TextSelection.collapsed(offset: next.length);
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(arcExpansionTriggerProvider(widget.novelId), (prev, next) {
      if (next > _handledExpansionTrigger) {
        _handledExpansionTrigger = next;
        unawaited(_openArcExpansion());
      }
    });

    if (_loading) return const Center(child: CircularProgressIndicator());
    final thread = _thread;
    if (thread == null) return const SizedBox.shrink();

    final db = ref.watch(appDatabaseProvider);
    final activeProvider = _sessionProvider ?? ref.watch(defaultProviderProvider);
    final cs = Theme.of(context).colorScheme;
    final media = MediaQuery.of(context);
    final compactWidth = media.size.width < 460;
    final compactHeight =
        media.size.height < 700 || media.viewInsets.bottom > 0;
    final keyboardOpen = media.viewInsets.bottom > 0;

    final String headerTitle;
    if (_isArcExpansion) {
      headerTitle = compactWidth ? '新卷共创' : '新卷增量共创';
    } else if (_isCreation) {
      headerTitle = compactWidth ? '立项助手' : '立项共创助手';
    } else {
      headerTitle = '写作助手';
    }

    return Column(
      children: [
        // 顶栏（清晰模式切换 + 模型胶囊 + Effort + 清空/放弃）
        Container(
          padding: EdgeInsets.symmetric(
            horizontal: compactWidth ? 10 : 12,
            vertical: 6,
          ),
          decoration: BoxDecoration(
            color: cs.surface,
            border: Border(
              bottom: BorderSide(
                color: cs.outlineVariant.withValues(alpha: 0.4),
              ),
            ),
          ),
          child: Row(
            children: [
              Icon(
                _isCreation ? Icons.auto_awesome_rounded : Icons.chat_rounded,
                size: 18,
                color: cs.primary,
              ),
              const SizedBox(width: 6),
              Text(
                headerTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Align(
                  alignment: Alignment.centerRight,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_isArcExpansion) ...[
                          ActionChip(
                            avatar: const Icon(Icons.chat_outlined, size: 15),
                            padding: compactWidth
                                ? const EdgeInsets.symmetric(horizontal: 4)
                                : null,
                            label: const Text(
                              '返回助手',
                              style: TextStyle(fontSize: 12),
                            ),
                            visualDensity: VisualDensity.compact,
                            onPressed: _streaming ? null : _switchToWritingThread,
                          ),
                          const SizedBox(width: 6),
                        ] else if (!_isCreation) ...[
                          ActionChip(
                            avatar: Icon(
                              Icons.add_box_outlined,
                              size: 15,
                              color: cs.primary,
                            ),
                            padding: compactWidth
                                ? const EdgeInsets.symmetric(horizontal: 4)
                                : null,
                            label: Text(
                              _hasExpansionDraft ? '继续新卷' : '规划新卷',
                              style: const TextStyle(fontSize: 12),
                            ),
                            visualDensity: VisualDensity.compact,
                            onPressed: _streaming ? null : _openArcExpansion,
                          ),
                          const SizedBox(width: 6),
                        ],
                        ActionChip(
                          avatar: const Icon(Icons.memory_rounded, size: 15),
                          padding: compactWidth
                              ? const EdgeInsets.symmetric(horizontal: 4)
                              : null,
                          label: ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: compactWidth ? 84 : 120,
                            ),
                            child: Text(
                              activeProvider?.modelName ?? '未配模型',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                          visualDensity: VisualDensity.compact,
                          onPressed: () async {
                            final picked = await showModelSelectorSheet(
                              context,
                              ref: ref,
                              currentSessionProvider: _sessionProvider,
                            );
                            if (mounted) {
                              setState(() => _sessionProvider = picked);
                            }
                          },
                        ),
                        const SizedBox(width: 6),
                        EffortCompactChip(
                          value: _sessionEffort,
                          provider: activeProvider,
                          onChanged: (v) => setState(() => _sessionEffort = v),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              if (_isArcExpansion)
                IconButton(
                  tooltip: '放弃草稿',
                  visualDensity: compactWidth
                      ? VisualDensity.compact
                      : VisualDensity.standard,
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: _streaming ? null : _discardArcExpansion,
                )
              else if (!_isCreation)
                IconButton(
                  tooltip: '清空对话记录',
                  visualDensity: compactWidth
                      ? VisualDensity.compact
                      : VisualDensity.standard,
                  icon: const Icon(Icons.delete_sweep_outlined, size: 20),
                  onPressed: () async {
                    final ok = await showZmConfirmDialog(
                      context,
                      title: '清空助手对话？',
                      message: '不会影响作品设定与正文。',
                      confirmLabel: '清空',
                      destructive: true,
                    );
                    if (ok) {
                      _sentDynamicPrefixByMsgId.clear();
                      _lastDynamicFingerprint = null;
                      _messageToolTraces.clear();
                      _messageThinkings.clear();
                      await db.clearChatMessages(thread.id);
                    }
                  },
                ),
            ],
          ),
        ),

        if (_isCreation && _engine != null)
          CreationStageBar(phase: _engine!.state.phase),

        // 聊天消息流 + 提案/蓝图/变更交互卡（同区滚动，避免小屏/弹窗键盘挤没底部输入框）
        Expanded(
          child: StreamBuilder<List<ChatMessage>>(
            stream: db.watchChatMessages(thread.id),
            builder: (context, snap) {
              final msgs = snap.data ?? const [];
              final footerCards = <Widget>[
                if (_isArcExpansion &&
                    _engine != null &&
                    _engine!.state.phase == CreationPhase.collecting &&
                    _engine!.state.brief.trim().isEmpty)
                  _ArcExpansionStarterCard(
                    skipsClarification: thread.skipsClarification,
                    onToggleSkip: _toggleSkipClarification,
                  ),
                if (_isCreation && _engine != null) ...[
                  if (_engine!.state.phase == CreationPhase.proposing &&
                      _engine!.state.proposal != null)
                    StructureProposalCard(
                      proposal: _engine!.state.proposal!,
                      busy: _streaming,
                      onConfirm: () =>
                          _runCreationStream(CreationStreamKind.foundation),
                    ),
                  if ((_engine!.state.phase == CreationPhase.blueprintReady ||
                          _engine!.state.phase == CreationPhase.outlining) &&
                      _engine!.state.blueprint != null)
                    BlueprintActionPanel(
                      state: _engine!.state,
                      progress: _engine!.outlineProgress,
                      busy: _streaming,
                      isExpansion: _isArcExpansion,
                      onGenerateVolumeBatch: () =>
                          _runCreationStream(CreationStreamKind.volumeBatch),
                      onGenerateChapterBatch: () =>
                          _runCreationStream(CreationStreamKind.chapterBatch),
                      onGenerateChapterNames: (volIdx) => _runCreationStream(
                        CreationStreamKind.chapterNames,
                        chapterNameVolIdx: volIdx,
                      ),
                      onToggleAutoContinue: (v) {
                        setState(() => _engine!.state.autoContinue = v);
                        _persistCreationState();
                      },
                      onChaptersPerBatchChanged: (n) {
                        setState(() => _engine!.state.chaptersPerBatch = n);
                        _persistCreationState();
                      },
                      onEditBlueprint: () async {
                        await showBlueprintEditorDialog(
                          context,
                          blueprint: _engine!.state.blueprint!,
                          onChanged: () {
                            setState(() {});
                            _persistCreationState();
                          },
                        );
                      },
                      onConfirmPersist: _confirmAndPersistBlueprint,
                    ),
                ],
                if (!_isCreation && _pendingPatch != null)
                  _PatchPreviewCard(
                    summary: _pendingPatch!.summary ?? '写作助手提议修改以下设定与结构',
                    items: _pendingPatchItems,
                    selectedIds: _selectedPatchItemIds,
                    expandedIds: _expandedPatchItemIds,
                    onToggleSelect: (id, selected) {
                      setState(() {
                        if (selected) {
                          _selectedPatchItemIds.add(id);
                        } else {
                          _selectedPatchItemIds.remove(id);
                        }
                      });
                    },
                    onToggleExpand: (id) {
                      setState(() {
                        if (_expandedPatchItemIds.contains(id)) {
                          _expandedPatchItemIds.remove(id);
                        } else {
                          _expandedPatchItemIds.add(id);
                        }
                      });
                    },
                    onDismiss: () => setState(() {
                      _pendingPatch = null;
                      _pendingPatchItems = const [];
                      _selectedPatchItemIds.clear();
                    }),
                    onApply: _applyPatch,
                  ),
              ];
              final hasLiveBubble = _streamingBuffer.isNotEmpty;
              final baseCount = msgs.length + (hasLiveBubble ? 1 : 0);

              return Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: ListView.builder(
                    controller: _scrollCtrl,
                    padding: EdgeInsets.all(compactWidth ? 10 : 14),
                    itemCount: baseCount + footerCards.length,
                    itemBuilder: (_, idx) {
                      if (idx >= baseCount) {
                        return footerCards[idx - baseCount];
                      }
                      if (hasLiveBubble && idx == msgs.length) {
                        return _Bubble(
                          isUser: false,
                          text: _streamingBuffer,
                        );
                      }
                      final m = msgs[idx];
                      final thinking = m.role == 'user'
                          ? null
                          : _messageThinkings[m.id];
                      final traces = m.role == 'user'
                          ? null
                          : _messageToolTraces[m.id];
                      return _Bubble(
                        isUser: m.role == 'user',
                        text: m.content,
                        thinkingText: thinking?.text,
                        thinkingSeconds: thinking?.seconds ?? 0,
                        thinkingUsage: thinking?.usage,
                        toolTraces: traces,
                      );
                    },
                  ),
                ),
              );
            },
          ),
        ),

        if (_streaming || _error != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        if (_streaming) StreamingStatusChip(tracker: _progress),
                        if (_error != null)
                          Expanded(
                            child: Text(
                              _error!,
                              style: TextStyle(fontSize: 12, color: cs.error),
                            ),
                          ),
                      ],
                    ),
                    if (_streaming)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: ThinkingProcessCard(
                          tracker: _progress,
                          maxExpandedHeight: compactHeight ? 84 : 150,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),

        // 手机快捷引用条（键盘弹起时不额外占位，保底输入框空间）
        if (!_isCreation && !(compactHeight && keyboardOpen))
          Container(
            width: double.infinity,
            padding: EdgeInsets.fromLTRB(
              compactWidth ? 10 : 12,
              4,
              compactWidth ? 10 : 12,
              2,
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 820),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      _QuickActionChip(
                        icon: Icons.layers_outlined,
                        label: '查卷纲',
                        onPressed: _streaming ? null : _pickVolumeToQuote,
                      ),
                      const SizedBox(width: 6),
                      _QuickActionChip(
                        icon: Icons.chrome_reader_mode_outlined,
                        label: '查原文',
                        onPressed: _streaming ? null : _pickChapterToQuote,
                      ),
                      const SizedBox(width: 6),
                      _QuickActionChip(
                        icon: Icons.bookmark_added_outlined,
                        label: '巡检伏笔',
                        onPressed: _streaming
                            ? null
                            : () => _insertToInput(
                                '请调用本地工具查阅全书未回收伏笔台账和各卷卷纲，检查是否存在遗漏或时间线冲突，并建议后续章节如何回收。',
                              ),
                      ),
                      const SizedBox(width: 6),
                      _QuickActionChip(
                        icon: Icons.auto_awesome_outlined,
                        label: _hasExpansionDraft ? '继续规划新卷' : '新卷共创',
                        onPressed: _streaming ? null : _openArcExpansion,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),

        // 底部输入胶囊（写作助手仅在此保留唯一的只读/读写权限胶囊）
        Container(
          padding: EdgeInsets.fromLTRB(
            compactWidth ? 10 : 12,
            6,
            compactWidth ? 10 : 12,
            compactHeight ? 8 : 12,
          ),
          decoration: BoxDecoration(
            color: cs.surface,
            border: Border(
              top: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.4)),
            ),
          ),
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 820),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  if (!_isCreation) ...[
                    ActionChip(
                      avatar: Icon(
                        _accessMode == AssistantAccessMode.readWrite
                            ? Icons.lock_open_rounded
                            : Icons.lock_outline_rounded,
                        size: 16,
                        color: _accessMode == AssistantAccessMode.readWrite
                            ? cs.primary
                            : cs.onSurfaceVariant,
                      ),
                      label: Text(
                        _accessMode == AssistantAccessMode.readWrite
                            ? '可改设定'
                            : '只读',
                        style: const TextStyle(fontSize: 12),
                      ),
                      onPressed: _toggleAccessMode,
                    ),
                    const SizedBox(width: 8),
                  ],
                  Expanded(
                    child: TextField(
                      controller: _inputCtrl,
                      minLines: 1,
                      maxLines: 5,
                      decoration: InputDecoration(
                        hintText: _isArcExpansion
                            ? '描述下一卷想写的剧情走向、新角色或对提案的修改意见…'
                            : _isCreation
                            ? '回答澄清问题，或输入对结构/蓝图的修订意见…'
                            : '向写作助手提问、查卷纲/原文，或提出修改需求…',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(
                            AppTokens.radiusCapsule,
                          ),
                        ),
                      ),
                      onSubmitted: (_) => _sendInput(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (_streaming)
                    IconButton.filledTonal(
                      tooltip: '停止生成',
                      icon: const Icon(Icons.stop_rounded),
                      onPressed: () {
                        _cancel?.cancel();
                        if (_engine != null) {
                          _engine!.state.autoContinue = false;
                        }
                      },
                    )
                  else
                    IconButton.filled(
                      tooltip: '发送',
                      icon: const Icon(Icons.arrow_upward_rounded),
                      onPressed: _sendInput,
                    ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _QuickActionChip extends StatelessWidget {
  const _QuickActionChip({
    required this.icon,
    required this.label,
    this.onPressed,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return ActionChip(
      avatar: Icon(icon, size: 14),
      label: Text(label, style: const TextStyle(fontSize: 11.5)),
      visualDensity: const VisualDensity(horizontal: -2, vertical: -3),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      onPressed: onPressed,
    );
  }
}

class _ArcExpansionStarterCard extends StatelessWidget {
  const _ArcExpansionStarterCard({
    required this.skipsClarification,
    required this.onToggleSkip,
  });

  final bool skipsClarification;
  final ValueChanged<bool> onToggleSkip;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6),
      color: cs.primaryContainer.withValues(alpha: 0.25),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.auto_awesome_rounded, size: 18, color: cs.primary),
                const SizedBox(width: 6),
                const Expanded(
                  child: Text(
                    '新卷增量共创已就绪',
                    style: TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '已自动锚定前文各卷卷纲、现有角色名录、未回收伏笔与最新正文断点。请在下方直接输入新卷构想（或粘贴需求），我会引导生成卷章提案、蓝图与分批细纲，并在确认后无损追加到作品末尾。',
              style: TextStyle(
                fontSize: 12.5,
                height: 1.45,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                FilterChip(
                  label: const Text(
                    '跳过问答直接规划结构',
                    style: TextStyle(fontSize: 12),
                  ),
                  selected: skipsClarification,
                  onSelected: onToggleSkip,
                  visualDensity: VisualDensity.compact,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _PatchPreviewCard extends StatelessWidget {
  const _PatchPreviewCard({
    required this.summary,
    required this.items,
    required this.selectedIds,
    required this.expandedIds,
    required this.onToggleSelect,
    required this.onToggleExpand,
    required this.onDismiss,
    required this.onApply,
  });

  final String summary;
  final List<AssistantPatchPreviewItem> items;
  final Set<String> selectedIds;
  final Set<String> expandedIds;
  final void Function(String id, bool selected) onToggleSelect;
  final ValueChanged<String> onToggleExpand;
  final VoidCallback onDismiss;
  final VoidCallback onApply;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 6),
      color: cs.primaryContainer.withValues(alpha: 0.35),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.edit_note_rounded, color: cs.primary),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    summary,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            for (final item in items)
              Padding(
                padding: const EdgeInsets.only(bottom: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        SizedBox(
                          width: 24,
                          height: 24,
                          child: Checkbox(
                            value: selectedIds.contains(item.id),
                            visualDensity: VisualDensity.compact,
                            onChanged: item.isWarning
                                ? null
                                : (v) => onToggleSelect(item.id, v ?? false),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: InkWell(
                            onTap: (item.detail ?? '').isEmpty
                                ? null
                                : () => onToggleExpand(item.id),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 2),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Expanded(
                                    child: Text(
                                      item.title,
                                      style: TextStyle(
                                        fontSize: 12.5,
                                        color: item.isWarning
                                            ? cs.error
                                            : cs.onSurface,
                                      ),
                                    ),
                                  ),
                                  if ((item.detail ?? '').isNotEmpty)
                                    Icon(
                                      expandedIds.contains(item.id)
                                          ? Icons.expand_less
                                          : Icons.expand_more,
                                      size: 16,
                                      color: cs.onSurfaceVariant,
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                    if ((item.detail ?? '').isNotEmpty &&
                        expandedIds.contains(item.id))
                      Container(
                        width: double.infinity,
                        margin: const EdgeInsets.only(left: 30, top: 4, bottom: 4),
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: cs.surface.withValues(alpha: 0.65),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          item.detail!,
                          style: TextStyle(
                            fontSize: 11.5,
                            height: 1.45,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              children: [
                TextButton(
                  onPressed: onDismiss,
                  child: const Text('忽略'),
                ),
                FilledButton(
                  onPressed: selectedIds.isEmpty ? null : onApply,
                  child: Text('确认应用 (${selectedIds.length})'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _Bubble extends StatefulWidget {
  const _Bubble({
    required this.isUser,
    required this.text,
    this.thinkingText,
    this.thinkingSeconds = 0,
    this.thinkingUsage,
    this.toolTraces,
  });
  final bool isUser;
  final String text;
  final String? thinkingText;
  final double thinkingSeconds;
  final UsageReport? thinkingUsage;
  final List<String>? toolTraces;

  @override
  State<_Bubble> createState() => _BubbleState();
}

class _BubbleState extends State<_Bubble> {
  bool _showTools = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = widget.isUser
        ? cs.primary.withValues(alpha: isDark ? 0.72 : 0.92)
        : cs.surfaceContainerHighest.withValues(alpha: isDark ? 0.65 : 0.75);
    final fg = widget.isUser ? cs.onPrimary : cs.onSurface;
    final hasThinking =
        !widget.isUser && (widget.thinkingText?.trim().isNotEmpty ?? false);
    final hasTools =
        !widget.isUser && (widget.toolTraces?.isNotEmpty ?? false);

    return Align(
      alignment: widget.isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 620),
        child: Column(
          crossAxisAlignment: widget.isUser
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasTools)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => setState(() => _showTools = !_showTools),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: cs.secondaryContainer.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.manage_search_rounded,
                              size: 14,
                              color: cs.onSecondaryContainer,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                '已查阅 ${widget.toolTraces!.length} 项本地资料',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: cs.onSecondaryContainer,
                                ),
                              ),
                            ),
                            const SizedBox(width: 2),
                            Icon(
                              _showTools
                                  ? Icons.expand_less
                                  : Icons.expand_more,
                              size: 14,
                              color: cs.onSecondaryContainer,
                            ),
                          ],
                        ),
                      ),
                    ),
                    if (_showTools)
                      Padding(
                        padding: const EdgeInsets.only(top: 4, left: 4),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            for (final t in widget.toolTraces!)
                              Text(
                                '• $t',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            if (hasThinking)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: ThinkingProcessCard(
                  staticText: widget.thinkingText,
                  staticElapsedSeconds: widget.thinkingSeconds,
                  staticUsage: widget.thinkingUsage,
                  maxExpandedHeight: 160,
                ),
              ),
            Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.only(
                  topLeft: const Radius.circular(AppTokens.radiusBubble),
                  topRight: const Radius.circular(AppTokens.radiusBubble),
                  bottomLeft: Radius.circular(
                    widget.isUser
                        ? AppTokens.radiusBubble
                        : AppTokens.radiusTail,
                  ),
                  bottomRight: Radius.circular(
                    widget.isUser
                        ? AppTokens.radiusTail
                        : AppTokens.radiusBubble,
                  ),
                ),
              ),
              child: SelectableText(
                widget.text,
                style: TextStyle(color: fg, fontSize: 14, height: 1.55),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
