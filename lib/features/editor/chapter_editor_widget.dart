import 'dart:async';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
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
import '../../core/theme/app_theme.dart';
import '../../core/theme/design_tokens.dart';
import '../../core/utils/prompt_guard.dart';
import '../../core/widgets/diff_preview_dialog.dart';
import '../../core/widgets/effort_selector_bar.dart';
import '../../core/widgets/streaming_status_chip.dart';
import '../../core/widgets/thinking_process_card.dart';
import '../../core/widgets/zm_widgets.dart';
import '../../domain/models/novel_domain.dart';
import '../../domain/writing/chapter_ledger.dart';
import '../../domain/writing/context_builder.dart';
import '../../domain/writing/draft_candidates.dart';
import '../../domain/writing/editor_history.dart';
import '../../domain/writing/fact_review_service.dart';
import '../../domain/writing/prose_checker.dart';
import '../../domain/writing/writing_director_composer.dart';
import '../../domain/writing/writing_director_config.dart';
import '../../domain/writing/zhuque_detector_service.dart';
import '../app_settings/model_selector_sheet.dart';
import 'draft_compare_dialog.dart';
import 'fact_review_sheet.dart';
import 'zhuque_detect_sheet.dart';

/// 会话级文风选择三态（仅当前编辑会话生效，不落库）
sealed class SessionStyleMode {
  const SessionStyleMode();
}

final class FollowBookStyle extends SessionStyleMode {
  const FollowBookStyle();
}

final class OffSessionStyle extends SessionStyleMode {
  const OffSessionStyle();
}

final class CustomSessionStyle extends SessionStyleMode {
  const CustomSessionStyle(this.profileId);
  final String profileId;
}

/// 不可变续写参数对象（修复 B6：重新生成保留 antiAIInline 开关）
class _ContinueRequest {
  const _ContinueRequest({
    required this.isNewChapter,
    required this.wordTarget,
    required this.antiAIInline,
    this.instruction,
    this.effort,
    this.variantCount = 1,
  });

  final bool isNewChapter;
  final int wordTarget;
  final bool antiAIInline;
  final String? instruction;
  final ReasoningEffort? effort;
  final int variantCount;
}

class _RewriteRequest {
  const _RewriteRequest({
    required this.mode,
    required this.selection,
    this.instruction,
    this.effort,
    this.variantCount = 1,
  });

  final String mode;
  final String selection;
  final String? instruction;
  final ReasoningEffort? effort;
  final int variantCount;
}

/// 增强章节编辑器：
/// - 顶栏属性胶囊（模型 / 文风 / 查找 / 排版 / 版本历史）+ 底栏仅 4 主动作
/// - 原生划词选中即出现悬浮精修条（改写/润色/扩写/去AI味），彻底告别手动复制粘贴
/// - Diff 对比替换（修复 B4 选区丢失吞报错与丢草稿）
/// - 1.2s 防抖增量 SQLite 保存（修复 B1 整库卡顿）
class ChapterEditorWidget extends ConsumerStatefulWidget {
  const ChapterEditorWidget({
    super.key,
    required this.novelId,
    required this.chapterId,
    this.onOpenStyleEval,
    this.resolveStyleCard,
    this.resolveSourceWindow,
    this.onToggleReferencePane,
    this.referencePaneOpen = false,
  });

  final String novelId;
  final String chapterId;
  final Future<void> Function(
    String draftText,
    String chapterTitle,
    ProviderRecord provider,
    ValueChanged<String> onApply,
  )?
  onOpenStyleEval;
  final Future<String?> Function(
    NovelBundle bundle,
    SessionStyleMode mode,
    String variant,
  )?
  resolveStyleCard;
  final Future<String?> Function(NovelBundle bundle, ChapterBundle ch)?
  resolveSourceWindow;
  final VoidCallback? onToggleReferencePane;
  final bool referencePaneOpen;

  @override
  ConsumerState<ChapterEditorWidget> createState() =>
      _ChapterEditorWidgetState();
}

class _ChapterEditorWidgetState extends ConsumerState<ChapterEditorWidget> {
  final _textCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();
  final _replaceCtrl = TextEditingController();
  late final NovelRepository _repo;

  Chapter? _chapter;
  bool _loading = true;
  bool _dirty = false;
  Timer? _debounce;
  int _chapterLoadGeneration = 0;
  Future<void> _saveQueue = Future<void>.value();

  // 正文保护：类 Word 撤销/重做历史栈 + 误删自动快照 + 章节锁定
  final _history = EditorHistoryStack();
  bool _suppressHistoryRecord = false;
  bool _userLocked = false;
  bool _sessionBackupTaken = false;
  String? _lastAutoGuardSavedText;
  ({int deletedChars, String previousText})? _deletionWarning;

  bool get _isReadOnly => (_chapter?.isOriginal ?? false) || _userLocked;

  // 编辑器快捷工具
  bool _showFindBar = false;
  ProviderRecord? _sessionProvider;
  ReasoningEffort? _sessionEffort;
  SessionStyleMode _sessionStyle = const FollowBookStyle();

  // AI 多方案候选草稿状态
  final List<DraftCandidate> _candidates = [];
  int _activeCandidateIdx = 0;
  int _draftRunGeneration = 0;
  List<String> _truncatedSections = const [];
  _ContinueRequest? _lastContinue;
  _RewriteRequest? _lastRewrite;
  List<LLMMessage>? _lastDraftMessages;
  ProviderRecord? _lastDraftProvider;
  ReasoningEffort? _lastDraftEffort;
  int _archivedBranchCount = 0;

  DraftCandidate? get _activeCandidate {
    if (_candidates.isEmpty) return null;
    final idx = _activeCandidateIdx.clamp(0, _candidates.length - 1);
    return _candidates[idx];
  }

  bool get _streaming => _candidates.any((c) => c.streaming);

  void _disposeCandidates() {
    for (final c in _candidates) {
      c.dispose();
    }
    _candidates.clear();
    _activeCandidateIdx = 0;
  }

  // 摘要流状态
  bool _summarizing = false;
  final _summaryProgress = StreamProgressTracker();
  CancelToken? _summaryCancel;

  @override
  void initState() {
    super.initState();
    _repo = ref.read(novelRepositoryProvider);
    _loadChapter(widget.chapterId);
    _textCtrl.addListener(_onTextOrSelectionChanged);
  }

  @override
  void didUpdateWidget(covariant ChapterEditorWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chapterId != widget.chapterId) {
      _debounce?.cancel();
      unawaited(_switchChapter(widget.chapterId));
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    unawaited(_flushSaveOnDispose());
    _disposeCandidates();
    _summaryCancel?.cancel();
    _summaryProgress.dispose();
    _textCtrl.removeListener(_onTextOrSelectionChanged);
    _textCtrl.dispose();
    _searchCtrl.dispose();
    _replaceCtrl.dispose();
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

  Future<void> _loadChapter(String chapterId) async {
    final generation = ++_chapterLoadGeneration;
    setState(() {
      _loading = true;
      _archivedBranchCount = 0;
    });
    final ch = await ref.read(appDatabaseProvider).getChapter(chapterId);
    if (!mounted ||
        generation != _chapterLoadGeneration ||
        chapterId != widget.chapterId) {
      return;
    }
    _chapter = ch;
    _suppressHistoryRecord = true;
    _textCtrl.text = ch?.content ?? '';
    _history.reset(_textCtrl.value);
    _suppressHistoryRecord = false;
    _dirty = false;
    _sessionBackupTaken = false;
    _lastAutoGuardSavedText = null;
    _deletionWarning = null;
    _userLocked = false;
    setState(() => _loading = false);
    if (ch != null) {
      unawaited(_refreshArchivedBranchCount(ch.id, generation));
      if (!ch.isOriginal) {
        unawaited(_refreshChapterLock(ch.id, generation));
      }
    }
  }

  Future<void> _refreshChapterLock(
    String chapterId,
    int expectedGeneration,
  ) async {
    try {
      final locked = await ChapterLockStore.isLocked(chapterId);
      if (!mounted ||
          expectedGeneration != _chapterLoadGeneration ||
          _chapter?.id != chapterId) {
        return;
      }
      setState(() => _userLocked = locked);
    } catch (_) {}
  }

  Future<void> _refreshArchivedBranchCount(
    String chapterId, [
    int? expectedGeneration,
  ]) async {
    try {
      final branches = await ref
          .read(draftBranchStoreProvider)
          .loadForChapter(chapterId);
      if (!mounted) return;
      if (expectedGeneration != null &&
          expectedGeneration != _chapterLoadGeneration) {
        return;
      }
      if (_chapter?.id != chapterId) return;
      setState(() => _archivedBranchCount = branches.length);
    } catch (_) {}
  }

  Future<void> _switchChapter(String chapterId) async {
    while (_dirty) {
      final chapter = _chapter;
      if (chapter == null || chapter.isOriginal) break;
      final saved = await _saveNow();
      if (!saved || !mounted || chapterId != widget.chapterId) return;
    }
    if (!mounted || chapterId != widget.chapterId) return;
    _resetDraft();
    await _loadChapter(chapterId);
  }

  void _onTextOrSelectionChanged() {
    if (_chapter == null || _isReadOnly) return;
    if (_suppressHistoryRecord) {
      setState(() {});
      return;
    }

    final prevText = _history.currentText ?? _chapter!.content;
    final nextText = _textCtrl.text;

    if (prevText != nextText) {
      // 1) 每次打开章节后首次实质改动，对 >=100 字旧正文自动留一版安全起点快照
      if (!_sessionBackupTaken && prevText.length >= 100) {
        _sessionBackupTaken = true;
        unawaited(
          _takeSafetySnapshotSafely(_chapter!.id, prevText, 'auto_session'),
        );
      }

      // 2) 检测大幅删除风险：强制入撤销栈 + 自动写防误删快照 + 弹出轻量一键撤回条
      if (DeletionGuardAnalyzer.isLargeDeletion(
        previousText: prevText,
        nextText: nextText,
      )) {
        _history.record(
          _textCtrl.value,
          forceCheckpoint: true,
          label: '大幅删除',
        );
        if (_lastAutoGuardSavedText != prevText) {
          _lastAutoGuardSavedText = prevText;
          unawaited(
            _takeSafetySnapshotSafely(
              _chapter!.id,
              prevText,
              'auto_delete_guard',
            ),
          );
        }
        _deletionWarning = (
          deletedChars: prevText.length - nextText.length,
          previousText: prevText,
        );
      } else {
        _history.record(_textCtrl.value);
      }
    } else {
      _history.record(_textCtrl.value);
    }

    if (nextText != _chapter!.content) {
      _dirty = true;
      _debounce?.cancel();
      _debounce = Timer(const Duration(milliseconds: 1200), _saveNow);
    }
    setState(() {});
  }

  Future<void> _takeSafetySnapshotSafely(
    String chapterId,
    String content,
    String triggerType,
  ) async {
    try {
      await _repo.takeSnapshot(
        chapterId: chapterId,
        content: content,
        triggerType: triggerType,
      );
    } catch (_) {}
  }

  void _applyProgrammaticText(
    String newText, {
    TextSelection? selection,
    String? label,
    bool clearDeletionWarning = true,
  }) {
    final len = newText.length;
    final sel = selection == null
        ? TextSelection.collapsed(offset: len)
        : TextSelection(
            baseOffset: selection.baseOffset.clamp(0, len),
            extentOffset: selection.extentOffset.clamp(0, len),
          );
    _suppressHistoryRecord = true;
    _textCtrl.value = TextEditingValue(text: newText, selection: sel);
    _history.record(_textCtrl.value, forceCheckpoint: true, label: label);
    _suppressHistoryRecord = false;
    if (clearDeletionWarning) _deletionWarning = null;
    if (_chapter != null && newText != _chapter!.content) {
      _dirty = true;
    }
    if (mounted) setState(() {});
  }

  void _performUndo() {
    if (_isReadOnly || !_history.canUndo) return;
    final val = _history.undo();
    if (val == null) return;
    _suppressHistoryRecord = true;
    _textCtrl.value = val;
    _suppressHistoryRecord = false;
    _deletionWarning = null;
    if (_chapter != null && val.text != _chapter!.content) {
      _dirty = true;
      _debounce?.cancel();
      _debounce = Timer(const Duration(milliseconds: 1200), _saveNow);
    } else {
      _dirty = false;
      _debounce?.cancel();
    }
    setState(() {});
  }

  void _performRedo() {
    if (_isReadOnly || !_history.canRedo) return;
    final val = _history.redo();
    if (val == null) return;
    _suppressHistoryRecord = true;
    _textCtrl.value = val;
    _suppressHistoryRecord = false;
    _deletionWarning = null;
    if (_chapter != null && val.text != _chapter!.content) {
      _dirty = true;
      _debounce?.cancel();
      _debounce = Timer(const Duration(milliseconds: 1200), _saveNow);
    } else {
      _dirty = false;
      _debounce?.cancel();
    }
    setState(() {});
  }

  Future<void> _toggleChapterLock() async {
    final ch = _chapter;
    if (ch == null || ch.isOriginal) return;
    final next = !_userLocked;
    if (next && _dirty) {
      await _saveNow();
    }
    await ChapterLockStore.setLocked(ch.id, next);
    if (!mounted) return;
    setState(() => _userLocked = next);
    showZmSnackBar(
      context,
      next ? '已锁定本章，防止误触删改' : '已解锁本章，可继续编辑',
    );
  }

  Future<void> _flushSaveOnDispose() async {
    if (_dirty && _chapter != null && !_chapter!.isOriginal) {
      await _saveNow();
    }
  }

  Future<bool> _saveNow({bool notify = false}) async {
    final ch = _chapter;
    if (ch == null || ch.isOriginal) return true;
    _debounce?.cancel();
    final content = _textCtrl.text;
    final previousSave = _saveQueue;
    final save = previousSave
        .catchError((Object _) {})
        .then(
          (_) => _repo.saveChapterContent(
            novelId: widget.novelId,
            chapterId: ch.id,
            content: content,
          ),
        );
    _saveQueue = save;
    try {
      await save;
      if (_chapter?.id == ch.id) {
        _chapter = ch.copyWith(content: content, wordCount: content.length);
        _dirty = _textCtrl.text != content;
      }
      if (notify && mounted) {
        showZmSnackBar(context, '已保存（${content.length} 字）');
      }
      return true;
    } catch (error, stackTrace) {
      if (_chapter?.id == ch.id) _dirty = true;
      if (mounted) {
        showZmSnackBar(context, '保存失败，正文仍保留在编辑器中：$error', isError: true);
      } else {
        FlutterError.reportError(
          FlutterErrorDetails(
            exception: error,
            stack: stackTrace,
            library: 'chapter editor',
            context: ErrorDescription('while saving a chapter during disposal'),
          ),
        );
      }
      return false;
    }
  }

  ProviderRecord? get _activeProvider =>
      _sessionProvider ?? ref.read(defaultProviderProvider);

  String get _selectedText {
    final sel = _textCtrl.selection;
    if (!sel.isValid || sel.isCollapsed) return '';
    final start = sel.start.clamp(0, _textCtrl.text.length);
    final end = sel.end.clamp(0, _textCtrl.text.length);
    if (end <= start) return '';
    return _textCtrl.text.substring(start, end);
  }

  void _resetDraft() {
    _draftRunGeneration++;
    _disposeCandidates();
    unawaited(_disableWakelockSafely());
    setState(() {
      _truncatedSections = const [];
      _lastContinue = null;
      _lastRewrite = null;
      _lastDraftMessages = null;
      _lastDraftProvider = null;
      _lastDraftEffort = null;
    });
  }

  // ---- 撰写 / 续写 ----

  Future<void> _openContinueDialog() async {
    if (_isReadOnly) return;
    final provider = _activeProvider;
    if (provider == null) {
      showZmSnackBar(context, '请先在「设置 → 模型提供商」配置一个接口', isError: true);
      return;
    }
    final isNew = _textCtrl.text.trim().isEmpty;
    final hasOutline = (_chapter?.detailedOutline ?? '').trim().isNotEmpty;
    final prefs = await SharedPreferences.getInstance();
    var antiAI = prefs.getBool('writing.antiai.inline') ?? false;
    var wordTarget = isNew ? 2000 : 1500;
    var variantCount = 1;
    var effort = _sessionEffort;
    final instrCtrl = TextEditingController();

    if (!mounted) return;
    final req = await showDialog<_ContinueRequest>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => AlertDialog(
          title: Text(isNew ? 'AI 撰写整章' : 'AI 续写'),
          content: SizedBox(
            width: 460,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                if (isNew && !hasOutline)
                  Container(
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: Colors.orange.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Text(
                      '本章尚未填写细纲，建议先在「大纲与伏笔」页补全以提升连贯度。',
                      style: TextStyle(fontSize: 12, color: Colors.orange),
                    ),
                  ),
                const Text('目标字数'),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: [
                    for (final opt
                        in isNew
                            ? const [1500, 2000, 2500, 3000, 4000]
                            : const [800, 1500, 2500])
                      ChoiceChip(
                        label: Text('约 $opt 字'),
                        selected: wordTarget == opt,
                        onSelected: (_) => setModal(() => wordTarget = opt),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: instrCtrl,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: '附加指令（可选）',
                    hintText: isNew ? '例如：开篇以对话切入，节奏紧凑…' : '例如：本段偏动作推进，少写心理独白…',
                  ),
                ),
                const SizedBox(height: 10),
                const Text('生成版数'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    for (final n in const [1, 2, 3])
                      ChoiceChip(
                        label: Text(n == 1 ? '1 版' : '$n 版对比'),
                        selected: variantCount == n,
                        onSelected: (_) => setModal(() => variantCount = n),
                      ),
                  ],
                ),
                if (variantCount > 1)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      '首版预热 KV 缓存后并行生成其余版本，复用上下文前缀更省费提速',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: Theme.of(ctx).colorScheme.primary,
                      ),
                    ),
                  ),
                const SizedBox(height: 10),
                EffortSelectorBar(
                  value: effort,
                  provider: provider,
                  compact: true,
                  onChanged: (v) => setModal(() => effort = v),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('去AI味 · 写作时自动约束'),
                  subtitle: const Text(
                    '前置注入反模板规则，减少说明腔与套话',
                    style: TextStyle(fontSize: 12),
                  ),
                  value: antiAI,
                  onChanged: (v) => setModal(() => antiAI = v),
                ),
                Builder(
                  builder: (ctx) {
                    final dirCfg = ref.read(
                      writingDirectorProvider(widget.novelId),
                    );
                    final novel = ref
                        .read(novelStreamProvider(widget.novelId))
                        .valueOrNull;
                    final labels = dirCfg.activeLabels(
                      r18Enabled: novel?.r18Enabled ?? false,
                    );
                    if (labels.isEmpty) {
                      return Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(
                          '提示：可在「设定集 → 作品信息」按书开启电影运镜 / 活人感 / 防全知 / 深度推演等写作导演开关。',
                          style: TextStyle(
                            fontSize: 11,
                            color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      );
                    }
                    return Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final l in labels)
                            Chip(
                              label: Text(
                                l,
                                style: const TextStyle(fontSize: 11),
                              ),
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize:
                                  MaterialTapTargetSize.shrinkWrap,
                            ),
                        ],
                      ),
                    );
                  },
                ),
              ],
            ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () async {
                await prefs.setBool('writing.antiai.inline', antiAI);
                if (ctx.mounted) {
                  Navigator.of(ctx).pop(
                    _ContinueRequest(
                      isNewChapter: isNew,
                      wordTarget: wordTarget,
                      antiAIInline: antiAI,
                      instruction: instrCtrl.text.trim().isEmpty
                          ? null
                          : instrCtrl.text.trim(),
                      effort: effort,
                      variantCount: variantCount,
                    ),
                  );
                }
              },
              child: const Text('开始生成'),
            ),
          ],
        ),
      ),
    );
    instrCtrl.dispose();
    if (req != null) {
      if (mounted) setState(() => _sessionEffort = req.effort);
      await _startContinue(req);
    }
  }

  Future<void> _startContinue(_ContinueRequest req) async {
    final provider = _activeProvider;
    if (provider == null || _chapter == null) return;
    await _saveNow();
    final repo = ref.read(novelRepositoryProvider);
    final bundle = await repo.loadBundle(widget.novelId);
    if (bundle == null) return;
    final chBundle = bundle.allChaptersInOrder
        .where((c) => c.chapter.id == _chapter!.id)
        .firstOrNull;
    if (chBundle == null) return;

    final lib = ref.read(promptLibraryProvider);
    String? r18Text;
    if (bundle.novel.r18Enabled) {
      final sample = (req.instruction ?? '').isNotEmpty
          ? req.instruction!
          : (_textCtrl.text.isNotEmpty
                ? _textCtrl.text.substring(
                    0,
                    _textCtrl.text.length.clamp(0, 400),
                  )
                : (chBundle.chapter.detailedOutline ?? bundle.novel.synopsis));
      r18Text = await lib.r18Supplement(sample);
    }
    final styleCard = await widget.resolveStyleCard?.call(
      bundle,
      _sessionStyle,
      'writing',
    );
    final sourceWindow = await widget.resolveSourceWindow?.call(
      bundle,
      chBundle,
    );
    final antiAI = req.antiAIInline
        ? lib.resolvedText(PromptID.antiAIInline)
        : null;
    final directorCfg = await WritingDirectorStore.load(widget.novelId);
    final directorBlock = WritingDirectorComposer.composeStaticBlock(
      directorCfg,
      r18Enabled: bundle.novel.r18Enabled,
      library: lib,
    );
    final budget = PromptTemplates.adjustedInputBudget(
      provider.contextBudgetChars,
      [
        r18Text,
        styleCard,
        antiAI,
        directorBlock.isEmpty ? null : directorBlock,
        provider.systemPromptExtra,
      ],
    );
    final ctx = ContextBuilder.buildContinueContext(
      chapter: chBundle,
      bundle: bundle,
      budgetChars: budget,
      styleCard: styleCard,
      sourceWindow: sourceWindow,
      directorConfig: directorCfg,
      promptLibrary: lib,
    );
    final msgs = req.isNewChapter
        ? PromptTemplates.writing(
            library: lib,
            invariantExtras: [provider.systemPromptExtra, antiAI, r18Text],
            staticContext: ctx.staticPrefix,
            renderedContext: ctx.dynamicSuffix.isNotEmpty
                ? ctx.dynamicSuffix
                : ctx.rendered,
            wordTarget: req.wordTarget,
            extra: req.instruction,
          )
        : PromptTemplates.continueWriting(
            library: lib,
            invariantExtras: [provider.systemPromptExtra, antiAI, r18Text],
            staticContext: ctx.staticPrefix,
            renderedContext: ctx.dynamicSuffix.isNotEmpty
                ? ctx.dynamicSuffix
                : ctx.rendered,
            wordTarget: req.wordTarget,
            extra: req.instruction,
          );

    if (!mounted) return;
    if (!await PromptGuard.authorize(
      context,
      totalChars: msgs.totalContentChars,
    )) {
      return;
    }

    setState(() {
      _lastContinue = req;
      _lastRewrite = null;
      _truncatedSections = ctx.truncatedSections;
    });
    await _runDraftStreams(
      provider,
      msgs,
      variantCount: req.variantCount,
      effortOverride: req.effort,
    );
  }

  // ---- 划词精修 / 改写 / 润色 / 扩写 / 去AI味 ----

  Future<void> _openRewriteDialog({
    String presetMode = '改写',
    String? overrideSelection,
    String? presetInstruction,
  }) async {
    if (_isReadOnly) return;
    final provider = _activeProvider;
    if (provider == null) {
      showZmSnackBar(context, '请先在「设置 → 模型提供商」配置一个接口', isError: true);
      return;
    }
    final initialSelection =
        (overrideSelection != null && overrideSelection.isNotEmpty)
        ? overrideSelection
        : (_selectedText.isNotEmpty ? _selectedText : _textCtrl.text);
    var mode = presetMode;
    var variantCount = 1;
    var effort = _sessionEffort;
    final selCtrl = TextEditingController(text: initialSelection);
    final instrCtrl = TextEditingController(text: presetInstruction ?? '');

    final req = await showDialog<_RewriteRequest>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => AlertDialog(
          title: const Text('AI 精修'),
          content: SizedBox(
            width: 520,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SegmentedButton<String>(
                    segments: const [
                      ButtonSegment(value: '改写', label: Text('改写')),
                      ButtonSegment(value: '润色', label: Text('润色')),
                      ButtonSegment(value: '扩写', label: Text('扩写')),
                      ButtonSegment(value: '去AI味', label: Text('去AI味')),
                    ],
                    selected: {mode},
                    onSelectionChanged: (s) => setModal(() => mode = s.first),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: selCtrl,
                    minLines: 4,
                    maxLines: 8,
                    decoration: InputDecoration(
                      labelText: _selectedText.isNotEmpty
                          ? '已自动带入编辑器选中片段（${_selectedText.length} 字）'
                          : '待精修原文（未划词则默认全章）',
                      alignLabelWithHint: true,
                    ),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: instrCtrl,
                    minLines: 1,
                    maxLines: 3,
                    decoration: const InputDecoration(
                      labelText: '附加要求（可选）',
                      hintText: '例如：削减形容词，增加环境细节…',
                    ),
                  ),
                  const SizedBox(height: 10),
                  const Text('生成版数'),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      for (final n in const [1, 2, 3])
                        ChoiceChip(
                          label: Text(n == 1 ? '1 版' : '$n 版对比'),
                          selected: variantCount == n,
                          onSelected: (_) => setModal(() => variantCount = n),
                        ),
                    ],
                  ),
                  if (variantCount > 1)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        '首版预热 KV 缓存后并行生成其余版本，复用上下文前缀更省费提速',
                        style: TextStyle(
                          fontSize: 11.5,
                          color: Theme.of(ctx).colorScheme.primary,
                        ),
                      ),
                    ),
                  const SizedBox(height: 10),
                  EffortSelectorBar(
                    value: effort,
                    provider: provider,
                    compact: true,
                    onChanged: (v) => setModal(() => effort = v),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () {
                if (selCtrl.text.trim().isEmpty) return;
                Navigator.of(ctx).pop(
                  _RewriteRequest(
                    mode: mode,
                    selection: selCtrl.text,
                    instruction: instrCtrl.text.trim().isEmpty
                        ? null
                        : instrCtrl.text.trim(),
                    effort: effort,
                    variantCount: variantCount,
                  ),
                );
              },
              child: const Text('开始精修'),
            ),
          ],
        ),
      ),
    );
    selCtrl.dispose();
    instrCtrl.dispose();
    if (req != null) {
      if (mounted) setState(() => _sessionEffort = req.effort);
      await _startRewrite(req);
    }
  }

  Future<void> _startRewrite(_RewriteRequest req) async {
    final provider = _activeProvider;
    if (provider == null || _chapter == null) return;
    final bundle = await ref
        .read(novelRepositoryProvider)
        .loadBundle(widget.novelId);
    if (bundle == null) return;
    final lib = ref.read(promptLibraryProvider);

    var effectiveInstruction = req.instruction;
    if (req.mode == '去AI味') {
      final issues = ProseChecker.reportLines(req.selection);
      final report = issues.isEmpty
          ? '本地快检未发现明显模板腔，请通读后按规范微调。'
          : issues.join('\n');
      effectiveInstruction =
          '【本地体检结果】\n$report${effectiveInstruction != null ? '\n【作者附加】$effectiveInstruction' : ''}';
    }

    final styleCard = await widget.resolveStyleCard?.call(
      bundle,
      _sessionStyle,
      req.mode == '去AI味' ? 'antiAI' : 'writing',
    );
    String? r18Text;
    if (bundle.novel.r18Enabled) {
      r18Text = await lib.r18Supplement(req.instruction ?? req.selection);
    }

    var msgs = PromptTemplates.rewrite(
      library: lib,
      mode: req.mode,
      selection: req.selection,
      instruction: effectiveInstruction,
      styleCard: styleCard,
    );
    msgs = PromptTemplates.applyingExtra(r18Text, msgs);
    msgs = PromptTemplates.applyingExtra(provider.systemPromptExtra, msgs);

    if (!mounted) return;
    if (!await PromptGuard.authorize(
      context,
      totalChars: msgs.totalContentChars,
    )) {
      return;
    }

    setState(() {
      _lastRewrite = req;
      _lastContinue = null;
      _truncatedSections = const [];
    });
    await _runDraftStreams(
      provider,
      msgs,
      variantCount: req.variantCount,
      effortOverride: req.effort,
    );
  }

  Future<void> _runDraftStreams(
    ProviderRecord provider,
    List<LLMMessage> messages, {
    int variantCount = 1,
    ReasoningEffort? effortOverride,
  }) async {
    final runGen = ++_draftRunGeneration;
    _disposeCandidates();

    final count = variantCount.clamp(1, 3);
    final effectiveEffort = effortOverride ?? _sessionEffort;
    final frozenMessages = List<LLMMessage>.unmodifiable(messages);
    final seed = DateTime.now().microsecondsSinceEpoch;
    final created = [
      for (var i = 0; i < count; i++)
        DraftCandidate(
          index: i,
          id: '$seed-$i',
          temperature: temperatureForVariant(provider.temperature, i),
          effort: effectiveEffort,
          modelName: provider.modelName,
          cancelToken: CancelToken(),
          streaming: true,
          waitingWarmup: i > 0,
        ),
    ];

    setState(() {
      _lastDraftMessages = frozenMessages;
      _lastDraftProvider = provider;
      _lastDraftEffort = effectiveEffort;
      _candidates.addAll(created);
      _activeCandidateIdx = 0;
    });
    await _enableWakelockSafely();

    final kvWarmed = Completer<void>();
    var firstFailedBeforeDelta = false;
    final firstFuture = _streamCandidate(
      created[0],
      provider: provider,
      messages: frozenMessages,
      effort: effectiveEffort,
      runGen: runGen,
      onKvWarmed: () {
        if (!kvWarmed.isCompleted) kvWarmed.complete();
      },
      onFailedBeforeDelta: () {
        firstFailedBeforeDelta = true;
      },
    );

    try {
      if (created.length > 1) {
        await kvWarmed.future;
        if (!mounted || runGen != _draftRunGeneration) {
          await firstFuture;
          return;
        }
        final firstCancelled = created[0].cancelToken?.isCancelled ?? false;
        if (firstFailedBeforeDelta || firstCancelled) {
          setState(() {
            for (var i = 1; i < created.length; i++) {
              created[i].streaming = false;
              created[i].waitingWarmup = false;
              created[i].error = firstCancelled
                  ? null
                  : '首版请求失败，已跳过并行续刷';
            }
          });
        } else {
          final restFutures = <Future<void>>[];
          for (var i = 1; i < created.length; i++) {
            created[i].waitingWarmup = false;
            restFutures.add(
              _streamCandidate(
                created[i],
                provider: provider,
                messages: frozenMessages,
                effort: effectiveEffort,
                runGen: runGen,
              ),
            );
          }
          if (mounted) setState(() {});
          await Future.wait(restFutures);
        }
      }
      await firstFuture;
    } finally {
      if (!_streaming) {
        await _disableWakelockSafely();
      }
    }
  }

  Future<void> _addAnotherVariant() async {
    final messages = _lastDraftMessages;
    final provider = _lastDraftProvider ?? _activeProvider;
    if (messages == null ||
        provider == null ||
        _streaming ||
        _candidates.length >= 5) {
      return;
    }

    final runGen = _draftRunGeneration;
    final nextIdx = _candidates.length;
    final candidate = DraftCandidate(
      index: nextIdx,
      id: '${DateTime.now().microsecondsSinceEpoch}-$nextIdx',
      temperature: temperatureForVariant(provider.temperature, nextIdx),
      effort: _lastDraftEffort,
      modelName: provider.modelName,
      cancelToken: CancelToken(),
      streaming: true,
    );

    setState(() {
      _candidates.add(candidate);
      _activeCandidateIdx = nextIdx;
    });
    await _enableWakelockSafely();
    await _streamCandidate(
      candidate,
      provider: provider,
      messages: messages,
      effort: _lastDraftEffort,
      runGen: runGen,
    );
  }

  Future<void> _streamCandidate(
    DraftCandidate candidate, {
    required ProviderRecord provider,
    required List<LLMMessage> messages,
    required ReasoningEffort? effort,
    required int runGen,
    VoidCallback? onKvWarmed,
    VoidCallback? onFailedBeforeDelta,
  }) async {
    candidate.progress.begin();
    final buf = StringBuffer();
    var lastFlush = DateTime.fromMillisecondsSinceEpoch(0);
    var sawDelta = false;

    try {
      final client = await createClientForProvider(
        provider,
        ref.read(apiKeyVaultProvider),
        defaultReasoningEffort: effort,
      );
      await for (final ev in client.streamChat(
        messages,
        config: GenerationConfig(
          temperature: candidate.temperature,
          maxTokens: provider.maxTokens,
          enablePromptCacheControl: true,
        ),
        cancelToken: candidate.cancelToken,
      )) {
        if (!mounted || runGen != _draftRunGeneration) break;
        candidate.progress.handle(ev);
        if (ev is ReasoningDelta || ev is ContentDelta) {
          if (!sawDelta) {
            sawDelta = true;
            onKvWarmed?.call();
          }
        }
        if (ev is ContentDelta) {
          buf.write(ev.text);
          final now = DateTime.now();
          if (now.difference(lastFlush).inMilliseconds >= 100) {
            lastFlush = now;
            candidate.text = buf.toString();
            if (mounted && runGen == _draftRunGeneration) {
              setState(() {});
            }
          }
        }
      }
      if (mounted && runGen == _draftRunGeneration) {
        candidate.text = buf.toString();
        setState(() {});
      }
    } catch (e) {
      if (!sawDelta) onFailedBeforeDelta?.call();
      if (mounted && runGen == _draftRunGeneration) {
        candidate.error = '$e';
        setState(() {});
      }
    } finally {
      final usage = candidate.progress.lastCompletedUsage;
      candidate.usage = usage;
      candidate.progress.finish();
      candidate.streaming = false;
      candidate.waitingWarmup = false;
      onKvWarmed?.call();

      if (usage != null) {
        unawaited(
          ref
              .read(tokenUsageLedgerProvider.notifier)
              .recordUsage(
                usage: usage,
                category: _lastRewrite != null
                    ? UsageCategory.rewrite
                    : UsageCategory.writing,
                provider: provider,
                novelId: widget.novelId,
                chapterId: _chapter?.id,
                chapterTitle: _chapter?.title,
                effort: effort,
              ),
        );
      }
      if (!_streaming) {
        await _disableWakelockSafely();
      }
      if (mounted && runGen == _draftRunGeneration) {
        setState(() {});
      }
    }
  }

  ArchivedDraftBranch _toArchivedBranch(DraftCandidate candidate) {
    final metrics = candidate.metrics;
    final sourceMode = _lastRewrite != null
        ? 'rewrite'
        : (_lastContinue?.isNewChapter == true ? 'write' : 'continue');
    final modeTitle = _lastRewrite != null
        ? _lastRewrite!.mode
        : (_lastContinue?.isNewChapter == true ? '撰写' : '续写');
    return ArchivedDraftBranch(
      id: '${DateTime.now().microsecondsSinceEpoch}-${candidate.index}',
      chapterId: _chapter?.id ?? widget.chapterId,
      label: '${candidate.label} · $modeTitle',
      content: candidate.text,
      sourceMode: sourceMode,
      rewriteMode: _lastRewrite?.mode,
      selection: _lastRewrite?.selection,
      modelName: candidate.modelName,
      temperature: candidate.temperature,
      effortLabel: candidate.effort?.label,
      reasoningText: candidate.reasoningText.trim().isEmpty
          ? null
          : candidate.reasoningText,
      cacheHitPercent: metrics.cacheHitPercent,
      proseIssueCount: metrics.proseIssueCount,
      createdAt: DateTime.now(),
    );
  }

  Future<int> _archiveCandidates(List<DraftCandidate> items) async {
    final chapterId = _chapter?.id;
    if (chapterId == null) return 0;
    final valid = [
      for (final c in items)
        if (c.hasContent) _toArchivedBranch(c),
    ];
    if (valid.isEmpty) return 0;
    try {
      final updated = await ref
          .read(draftBranchStoreProvider)
          .addBranches(chapterId, valid);
      if (mounted && _chapter?.id == chapterId) {
        setState(() => _archivedBranchCount = updated.length);
      }
      return valid.length;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _acceptDraft({
    int? candidateIndex,
    bool archiveOthers = true,
  }) async {
    if (_candidates.isEmpty || _chapter == null || _isReadOnly) return;
    final targetIdx = (candidateIndex ?? _activeCandidateIdx).clamp(
      0,
      _candidates.length - 1,
    );
    final target = _candidates[targetIdx];
    final draftText = target.text;
    if (target.streaming || draftText.trim().isEmpty) return;

    final repo = ref.read(novelRepositoryProvider);
    final othersToArchive = archiveOthers
        ? [
            for (var i = 0; i < _candidates.length; i++)
              if (i != targetIdx && _candidates[i].hasContent) _candidates[i],
          ]
        : const <DraftCandidate>[];

    if (_lastRewrite != null) {
      final selection = _lastRewrite!.selection;
      final confirmed = await showDiffConfirmDialog(
        context,
        title: '确认应用${target.label}「${_lastRewrite!.mode}」修改',
        before: selection,
        after: draftText,
        confirmLabel: '建快照并替换',
      );
      if (!confirmed || !mounted) return;

      final currentText = _textCtrl.text;
      final idx = currentText.indexOf(selection);
      if (idx == -1) {
        // 修复 B4：选区已变动时不静默丢草稿，让用户决定复制或追加
        final action = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('原选区已变动'),
            content: const Text('你在生成期间修改了正文，原选中文本已找不到。草稿已保留，请选择处理方式：'),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop('cancel'),
                child: const Text('保留草稿'),
              ),
              TextButton(
                onPressed: () => Navigator.of(ctx).pop('copy'),
                child: const Text('复制草稿'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop('append'),
                child: const Text('追加到章末'),
              ),
            ],
          ),
        );
        if (action == 'copy') {
          await Clipboard.setData(ClipboardData(text: draftText));
          if (mounted) showZmSnackBar(context, '草稿已复制到剪贴板');
        } else if (action == 'append') {
          await repo.takeSnapshot(
            chapterId: _chapter!.id,
            content: currentText,
            triggerType: 'ai_insert',
          );
          _applyProgrammaticText('$currentText\n$draftText', label: 'AI 追加');
          await _saveNow();
          final archivedCount = await _archiveCandidates(othersToArchive);
          _resetDraft();
          if (mounted) {
            showZmSnackBar(
              context,
              archivedCount > 0
                  ? '已追加${target.label}（其余 $archivedCount 版已存入「废稿 / IF 线」）'
                  : '已保存快照并追加到章末',
            );
          }
        }
        return;
      }

      await repo.takeSnapshot(
        chapterId: _chapter!.id,
        content: currentText,
        triggerType: 'ai_insert',
      );
      final updated = currentText.replaceRange(
        idx,
        idx + selection.length,
        draftText,
      );
      _applyProgrammaticText(updated, label: 'AI 精修替换');
      await _saveNow();
      final archivedCount = await _archiveCandidates(othersToArchive);
      _resetDraft();
      if (mounted) {
        showZmSnackBar(
          context,
          archivedCount > 0
              ? '已应用${target.label}并保存快照（其余 $archivedCount 版已存入「废稿 / IF 线」）'
              : '已保存快照并完成替换',
        );
      }
      return;
    }

    // 撰写 / 续写采纳
    await repo.takeSnapshot(
      chapterId: _chapter!.id,
      content: _textCtrl.text,
      triggerType: 'ai_insert',
    );
    _applyProgrammaticText('${_textCtrl.text}$draftText', label: 'AI 续写采纳');
    await _saveNow();
    final archivedCount = await _archiveCandidates(othersToArchive);
    _resetDraft();
    if (mounted) {
      showZmSnackBar(
        context,
        archivedCount > 0
            ? '已保存快照并采纳${target.label}（其余 $archivedCount 版已存入「废稿 / IF 线」）'
            : '已保存快照并采纳正文',
      );
    }
  }

  Future<void> _regenerate() async {
    if (_lastContinue != null) {
      await _startContinue(_lastContinue!);
    } else if (_lastRewrite != null) {
      await _startRewrite(_lastRewrite!);
    }
  }

  // ---- 摘要建档 ----

  Future<void> _openSummarySheet() async {
    if (_chapter == null) return;
    await _saveNow();
    final existing = await ref
        .read(appDatabaseProvider)
        .getSummary(_chapter!.id);
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _SummarySheet(
        chapter: _chapter!,
        existing: existing,
        onGenerate: () async {
          Navigator.of(ctx).pop();
          await _generateSummary();
        },
        onSaveManual: (text, facts) async {
          await ref
              .read(appDatabaseProvider)
              .upsertSummary(
                ChapterSummariesCompanion.insert(
                  chapterId: _chapter!.id,
                  summaryText: text,
                  keyFactsJson: Value(encodeStringList(facts)),
                  updatedAt: DateTime.now(),
                ),
              );
          if (mounted) showZmSnackBar(context, '摘要已保存');
        },
      ),
    );
  }

  Future<void> _generateSummary() async {
    final provider =
        _sessionProvider ??
        ref.read(fastToolProviderProvider) ??
        ref.read(defaultProviderProvider);
    if (provider == null) {
      showZmSnackBar(context, '请先配置模型提供商', isError: true);
      return;
    }
    final content = _textCtrl.text.trim();
    if (content.isEmpty) {
      showZmSnackBar(context, '本章还没有正文，先写点内容再建档', isError: true);
      return;
    }
    final db = ref.read(appDatabaseProvider);
    final repo = ref.read(novelRepositoryProvider);
    final existingChars = await db.getCharacters(widget.novelId);
    final existingRels = await db.getCharacterRelations(widget.novelId);
    final charNameById = {for (final c in existingChars) c.id: c.name};
    final relationHints = [
      for (final r in existingRels.take(20))
        if (charNameById[r.sourceCharacterId] != null &&
            charNameById[r.targetCharacterId] != null)
          '${charNameById[r.sourceCharacterId]} ↔ ${charNameById[r.targetCharacterId]}［${r.relationType}·${r.line}］：${r.label}',
    ];
    final openFs = (await db.getForeshadowings(widget.novelId))
        .where((f) => f.status != 'resolved')
        .map((f) => f.title)
        .toList();
    final bundleForOrder = await repo.loadBundle(widget.novelId);
    final chapterOrder =
        bundleForOrder?.globalIndexMap()[_chapter!.id] ?? _chapter!.sortOrder;

    final msgs = PromptTemplates.applyingExtra(
      provider.systemPromptExtra,
      PromptTemplates.summarize(
        library: ref.read(promptLibraryProvider),
        content: content,
        title: _chapter!.title,
        existingCharacters: existingChars.map((c) => c.name).toList(),
        openForeshadowings: openFs,
        existingRelations: relationHints,
      ),
    );
    if (!mounted) return;
    if (!await PromptGuard.authorize(
      context,
      totalChars: msgs.totalContentChars,
    )) {
      return;
    }

    setState(() => _summarizing = true);
    _summaryCancel = CancelToken();
    _summaryProgress.begin();
    try {
      final client = await createClientForProvider(
        provider,
        ref.read(apiKeyVaultProvider),
        defaultReasoningEffort: _sessionEffort,
      );
      final raw = StringBuffer();
      await for (final ev in client.streamChat(
        msgs,
        config: GenerationConfig(
          temperature: 0.2,
          maxTokens: math.max(provider.maxTokens, 12288),
          jsonMode: true,
          reasoningEffort: _sessionEffort ?? ReasoningEffort.none,
          enablePromptCacheControl: true,
        ),
        cancelToken: _summaryCancel,
      )) {
        _summaryProgress.handle(ev);
        if (ev is ContentDelta) raw.write(ev.text);
      }
      final extraction = ChapterLedgerExtraction.tryParse(raw.toString());
      if (extraction == null) {
        if (mounted) {
          showZmSnackBar(context, '摘要 JSON 解析失败，请重试或手动编辑', isError: true);
        }
        return;
      }

      if (!mounted) return;
      if (extraction.hasWriteBackCandidates) {
        final decision = await showDialog<_LedgerConfirmDecision>(
          context: context,
          builder: (_) => _LedgerConfirmDialog(
            chapterTitle: _chapter!.title,
            extraction: extraction,
          ),
        );
        if (decision == null || !mounted) return;
        final report = await ChapterLedgerApplier.applyToDb(
          db: db,
          repo: repo,
          novelId: widget.novelId,
          chapter: _chapter!,
          chapterOrder: chapterOrder,
          extraction: extraction,
          selectedDeltaIndices: decision.deltaIndices,
          selectedNewCharacterIndices: decision.newCharacterIndices,
          selectedNewWorldIndices: decision.newWorldIndices,
          selectedNewForeshadowIndices: decision.newForeshadowIndices,
          selectedResolvedForeshadowIndices: decision.resolvedForeshadowIndices,
          selectedRelationDeltaIndices: decision.relationDeltaIndices,
          selectedTimelineEventIndices: decision.timelineEventIndices,
        );
        if (mounted) {
          showZmSnackBar(
            context,
            '建档完成（${extraction.summaryResult.keyFacts.length} 条事实 · ${report.formatSummary()}）',
          );
        }
      } else {
        await ChapterLedgerApplier.applyToDb(
          db: db,
          repo: repo,
          novelId: widget.novelId,
          chapter: _chapter!,
          chapterOrder: chapterOrder,
          extraction: extraction,
        );
        if (mounted) {
          showZmSnackBar(
            context,
            '建档完成（${extraction.summaryResult.keyFacts.length} 条关键事实）',
          );
        }
      }
    } catch (e) {
      if (mounted) showZmSnackBar(context, '建档失败：$e', isError: true);
    } finally {
      final usage = _summaryProgress.lastCompletedUsage;
      _summaryProgress.finish();
      if (usage != null) {
        unawaited(
          ref
              .read(tokenUsageLedgerProvider.notifier)
              .recordUsage(
                usage: usage,
                category: UsageCategory.summary,
                provider: provider,
                novelId: widget.novelId,
                chapterId: _chapter?.id,
                chapterTitle: _chapter?.title,
                effort: _sessionEffort ?? ReasoningEffort.none,
              ),
        );
      }
      if (mounted) setState(() => _summarizing = false);
    }
  }

  // ---- 5 维事实审稿 ----

  Future<void> _openFactReview() async {
    final provider = _activeProvider;
    final ch = _chapter;
    if (ch == null) return;
    if (_textCtrl.text.trim().length < 60) {
      showZmSnackBar(context, '事实审稿至少需要 60 字正文', isError: true);
      return;
    }
    if (provider == null) {
      showZmSnackBar(context, '请先配置模型提供商', isError: true);
      return;
    }
    await _saveNow();
    final repo = ref.read(novelRepositoryProvider);
    final bundle = await repo.loadBundle(widget.novelId);
    if (bundle == null || !mounted) return;
    final chBundle = bundle.allChaptersInOrder
        .where((c) => c.chapter.id == ch.id)
        .firstOrNull;
    if (chBundle == null) return;

    final sourceWindow = await widget.resolveSourceWindow?.call(
      bundle,
      chBundle,
    );
    final truthArchive = FactReviewService.buildTruthArchive(
      chapter: chBundle,
      bundle: bundle,
      draftContent: _textCtrl.text,
      sourceWindow: sourceWindow,
      maxChars: provider.contextBudgetChars >= 80000 ? 48000 : 24000,
    );
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => FactReviewSheet(
        draft: _textCtrl.text,
        chapterTitle: ch.title,
        truthArchive: truthArchive,
        provider: provider,
        novelId: widget.novelId,
        chapterId: ch.id,
        initialEffort: _sessionEffort,
        onApply: (fixedText) async {
          await repo.takeSnapshot(
            chapterId: ch.id,
            content: _textCtrl.text,
            triggerType: 'factReview',
          );
          _applyProgrammaticText(fixedText, label: '事实勘误');
          await _saveNow();
          if (mounted) {
            showZmSnackBar(context, '已建快照并应用事实勘误修改');
          }
        },
      ),
    );
  }

  // ---- 腾讯朱雀第三方 AI 检测 ----

  bool _locateSegmentInEditor(ZhuqueSegmentLabel seg) {
    final full = _textCtrl.text;
    if (full.isEmpty || seg.text.isEmpty) return false;
    var start = -1;
    var end = -1;
    if (seg.startPos >= 0 &&
        seg.endPos > seg.startPos &&
        seg.endPos <= full.length &&
        full.substring(seg.startPos, seg.endPos) == seg.text) {
      start = seg.startPos;
      end = seg.endPos;
    } else {
      final idx = full.indexOf(seg.text);
      if (idx != -1) {
        start = idx;
        end = idx + seg.text.length;
      }
    }
    if (start == -1 || end <= start) {
      showZmSnackBar(context, '正文已变动，未能精确匹配该片段位置');
      return false;
    }
    _textCtrl.selection = TextSelection(baseOffset: start, extentOffset: end);
    showZmSnackBar(context, '已在正文中选中第 #${seg.order} 片段（${seg.labelText}）');
    return true;
  }

  Future<void> _openZhuqueDetect() async {
    final ch = _chapter;
    if (ch == null) return;
    await showZhuqueDetectSheet(
      context,
      chapterId: ch.id,
      chapterTitle: ch.title,
      fullText: _textCtrl.text,
      selectedText: _selectedText,
      isReadOnly: _isReadOnly,
      hasActiveProvider: _activeProvider != null,
      onLocateSegment: _locateSegmentInEditor,
      onDeAiSegment: (seg) {
        _locateSegmentInEditor(seg);
        unawaited(
          _openRewriteDialog(
            presetMode: '去AI味',
            overrideSelection: seg.text,
            presetInstruction:
                '该片段在腾讯朱雀 AI 检测中被判定为「${seg.labelText}」（AIGC值 ${(seg.conf * 100).toStringAsFixed(1)}%），'
                '请重点消除模板化与规整 AI 句式，增强人类叙述节奏、具体动作细节与情绪落差，同时严格保持原情节与人设不变。',
          ),
        );
      },
    );
  }

  // ---- 版本快照 ----

  Future<void> _openSnapshots() async {
    if (_chapter == null) return;
    await _saveNow();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _SnapshotHistorySheet(
        novelId: widget.novelId,
        chapterId: _chapter!.id,
        currentText: _textCtrl.text,
        onManualSnapshot: () async {
          await ref
              .read(novelRepositoryProvider)
              .takeSnapshot(
                chapterId: _chapter!.id,
                content: _textCtrl.text,
                triggerType: 'manual_save',
              );
          if (mounted) showZmSnackBar(context, '已保存手动快照');
        },
        onRestored: (restoredText) {
          _applyProgrammaticText(restoredText, label: '回退快照');
          showZmSnackBar(context, '已回退（原正文已自动备份为新版本）');
        },
      ),
    );
  }

  // ---- 排版设置弹窗 ----

  Future<void> _openTypographySheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (_) => Consumer(
        builder: (ctx, ref, _) {
          final st = ref.watch(appearanceProvider);
          final nt = ref.read(appearanceProvider.notifier);
          return Padding(
            padding: const EdgeInsets.all(AppTokens.s4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '编辑器排版与护眼纸感',
                  style: Theme.of(ctx).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final p in EditorPaperTheme.values)
                      ChoiceChip(
                        label: Text(p.label),
                        selected: st.editorPaperTheme == p,
                        onSelected: (_) => nt.setEditorPaperTheme(p),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    const Text('字号'),
                    Expanded(
                      child: Slider(
                        value: st.editorFontSize,
                        min: 13,
                        max: 24,
                        divisions: 11,
                        onChanged: nt.setEditorFontSize,
                      ),
                    ),
                    Text('${st.editorFontSize.round()}'),
                  ],
                ),
                Row(
                  children: [
                    const Text('行距'),
                    Expanded(
                      child: Slider(
                        value: st.editorLineHeight,
                        min: 1.3,
                        max: 2.3,
                        divisions: 10,
                        onChanged: nt.setEditorLineHeight,
                      ),
                    ),
                    Text(st.editorLineHeight.toStringAsFixed(1)),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  // ---- 会话内文风选择 ----

  Future<void> _openSessionStylePicker() async {
    final profiles = await ref.read(appDatabaseProvider).getStyleProfiles();
    if (!mounted) return;
    final picked = await showModalBottomSheet<SessionStyleMode>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.all(AppTokens.s3),
          children: [
            ListTile(
              title: const Text('跟随本书绑定文风'),
              trailing: _sessionStyle is FollowBookStyle
                  ? const Icon(Icons.check)
                  : null,
              onTap: () => Navigator.of(ctx).pop(const FollowBookStyle()),
            ),
            ListTile(
              title: const Text('本次会话暂时关闭文风'),
              trailing: _sessionStyle is OffSessionStyle
                  ? const Icon(Icons.check)
                  : null,
              onTap: () => Navigator.of(ctx).pop(const OffSessionStyle()),
            ),
            if (profiles.isNotEmpty) const Divider(),
            for (final p in profiles)
              ListTile(
                title: Text(p.name),
                subtitle: const Text('临时指定（不改变本书默认绑定）'),
                trailing:
                    _sessionStyle is CustomSessionStyle &&
                        (_sessionStyle as CustomSessionStyle).profileId == p.id
                    ? const Icon(Icons.check)
                    : null,
                onTap: () => Navigator.of(ctx).pop(CustomSessionStyle(p.id)),
              ),
          ],
        ),
      ),
    );
    if (picked != null) setState(() => _sessionStyle = picked);
  }

  void _replaceAll() {
    final q = _searchCtrl.text;
    if (q.isEmpty || _isReadOnly || _chapter == null) return;
    final prevText = _textCtrl.text;
    final count = RegExp(RegExp.escape(q)).allMatches(prevText).length;
    if (count == 0) {
      showZmSnackBar(context, '未找到匹配内容');
      return;
    }
    final nextText = prevText.replaceAll(q, _replaceCtrl.text);
    final largeDel = DeletionGuardAnalyzer.isLargeDeletion(
      previousText: prevText,
      nextText: nextText,
    );
    if (largeDel) {
      unawaited(
        _takeSafetySnapshotSafely(_chapter!.id, prevText, 'auto_delete_guard'),
      );
    }
    _applyProgrammaticText(
      nextText,
      label: '批量替换',
      clearDeletionWarning: !largeDel,
    );
    if (largeDel) {
      setState(() {
        _deletionWarning = (
          deletedChars: prevText.length - nextText.length,
          previousText: prevText,
        );
      });
    }
    _saveNow();
    showZmSnackBar(context, '已替换 $count 处');
  }

  @override
  Widget build(BuildContext context) {
    final appearance = ref.watch(appearanceProvider);
    // 响应式订阅全局默认模型（修复 B7 陈旧快照）
    final defaultProvider = ref.watch(defaultProviderProvider);
    final activeProvider = _sessionProvider ?? defaultProvider;
    final cs = Theme.of(context).colorScheme;

    if (_loading) return const Center(child: CircularProgressIndicator());
    final ch = _chapter;
    if (ch == null) {
      return const ZmEmptyState(icon: Icons.article_outlined, title: '未找到章节');
    }

    final paperBg =
        appearance.editorPaperTheme.background ?? cs.surfaceContainerLowest;
    final paperFg = appearance.editorPaperTheme.foreground ?? cs.onSurface;
    final hasSelection = _selectedText.isNotEmpty && !_isReadOnly;
    final showDraft = _candidates.isNotEmpty;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyS, control: true): () =>
            _saveNow(notify: true),
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () =>
            setState(() => _showFindBar = !_showFindBar),
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true):
            _performUndo,
        const SingleActivator(LogicalKeyboardKey.keyZ, meta: true):
            _performUndo,
        const SingleActivator(LogicalKeyboardKey.keyY, control: true):
            _performRedo,
        const SingleActivator(
          LogicalKeyboardKey.keyZ,
          control: true,
          shift: true,
        ): _performRedo,
        const SingleActivator(
          LogicalKeyboardKey.keyZ,
          meta: true,
          shift: true,
        ): _performRedo,
        const SingleActivator(LogicalKeyboardKey.enter, control: true): () {
          if (!_isReadOnly && !_streaming) {
            _openContinueDialog();
          }
        },
      },
      child: LayoutBuilder(
        builder: (context, constraints) {
          final tightHeight =
              constraints.hasBoundedHeight && constraints.maxHeight < 280;
          final ultraTightHeight =
              constraints.hasBoundedHeight && constraints.maxHeight < 220;
          return Column(
        children: [
          // 1) 顶栏属性胶囊区
          Container(
            padding: EdgeInsets.symmetric(
              horizontal: 12,
              vertical: tightHeight ? 4 : 8,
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
                Expanded(
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 220),
                          child: Text(
                            ch.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            '${_textCtrl.text.length} 字',
                            style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurfaceVariant,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                        if (ch.isOriginal) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.purple.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: const Text(
                              '原作 · 只读',
                              style: TextStyle(
                                fontSize: 11,
                                color: Colors.purple,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ] else if (_userLocked) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.amber.withValues(alpha: 0.18),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: const Text(
                              '已锁定',
                              style: TextStyle(
                                fontSize: 11,
                                color: Colors.amber,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                // 模型胶囊与工具按钮（窄屏/分屏自动横向滚动防溢出）
                Flexible(
                  flex: 2,
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          ActionChip(
                            avatar: const Icon(Icons.memory_rounded, size: 15),
                            label: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 110),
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
                              onChanged: (v) =>
                                  setState(() => _sessionEffort = v),
                            ),
                            const SizedBox(width: 4),
                          IconButton(
                            tooltip: '会话文风',
                            icon: Icon(
                              Icons.text_format_rounded,
                              size: 20,
                              color: _sessionStyle is OffSessionStyle
                                  ? cs.onSurfaceVariant.withValues(alpha: 0.4)
                                  : cs.primary,
                            ),
                            onPressed: _openSessionStylePicker,
                          ),
                          IconButton(
                            tooltip: '查找与替换 (Ctrl+F)',
                            icon: const Icon(
                              Icons.find_replace_rounded,
                              size: 20,
                            ),
                            onPressed: () =>
                                setState(() => _showFindBar = !_showFindBar),
                          ),
                          IconButton(
                            tooltip: '排版与纸感',
                            icon: const Icon(
                              Icons.format_size_rounded,
                              size: 20,
                            ),
                            onPressed: _openTypographySheet,
                          ),
                          IconButton(
                            tooltip: '版本快照',
                            icon: const Icon(Icons.history_rounded, size: 20),
                            onPressed: _openSnapshots,
                          ),
                          IconButton(
                            tooltip: '废稿 / IF 线',
                            icon: _archivedBranchCount > 0
                                ? Badge.count(
                                    count: _archivedBranchCount,
                                    child: const Icon(
                                      Icons.call_split_rounded,
                                      size: 20,
                                    ),
                                  )
                                : const Icon(
                                    Icons.call_split_rounded,
                                    size: 20,
                                  ),
                            onPressed: _openDraftBranchesSheet,
                          ),
                          if (widget.onToggleReferencePane != null)
                            IconButton(
                              tooltip: '对照参考栏（细纲/角色/伏笔）',
                              icon: Icon(
                                widget.referencePaneOpen
                                    ? Icons.vertical_split_rounded
                                    : Icons.vertical_split_outlined,
                                size: 20,
                                color: widget.referencePaneOpen
                                    ? cs.primary
                                    : null,
                              ),
                              onPressed: widget.onToggleReferencePane,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),

          // 1.5) 快捷保护条（撤销 / 重做 / 防误改锁定，窄屏直达无需横向滚动；极矮横屏键盘弹出时自动折叠给正文留空间）
          if (!ch.isOriginal && !ultraTightHeight)
            Container(
              height: 34,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                color: cs.surfaceContainerLow,
                border: Border(
                  bottom: BorderSide(
                    color: cs.outlineVariant.withValues(alpha: 0.25),
                  ),
                ),
              ),
              child: Row(
                children: [
                  IconButton(
                    tooltip: '撤销上一步 (Ctrl+Z)',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 30,
                    ),
                    icon: const Icon(Icons.undo_rounded, size: 18),
                    onPressed: (!_isReadOnly && _history.canUndo)
                        ? _performUndo
                        : null,
                  ),
                  IconButton(
                    tooltip: '恢复下一步 (Ctrl+Y)',
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 32,
                      minHeight: 30,
                    ),
                    icon: const Icon(Icons.redo_rounded, size: 18),
                    onPressed: (!_isReadOnly && _history.canRedo)
                        ? _performRedo
                        : null,
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      _history.undoDepth > 0
                          ? '可撤回 ${_history.undoDepth} 步'
                          : '支持 Ctrl+Z 撤销',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Tooltip(
                    message: _userLocked ? '解锁编辑' : '锁定防误改',
                    child: TextButton.icon(
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 28),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        foregroundColor: _userLocked
                            ? Colors.amber
                            : cs.onSurfaceVariant,
                      ),
                      onPressed: _toggleChapterLock,
                      icon: Icon(
                        _userLocked
                            ? Icons.lock_rounded
                            : Icons.lock_open_rounded,
                        size: 15,
                      ),
                      label: Text(
                        _userLocked ? '已锁定 · 解锁' : '锁定防误改',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                  ),
                ],
              ),
            ),

          // 查找替换条
          if (_showFindBar)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              color: cs.surfaceContainerHighest.withValues(alpha: 0.4),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _searchCtrl,
                      decoration: const InputDecoration(
                        hintText: '查找…',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _replaceCtrl,
                      decoration: const InputDecoration(
                        hintText: '替换为…',
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  FilledButton.tonal(
                    onPressed: _isReadOnly ? null : _replaceAll,
                    child: const Text('全部替换'),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => setState(() => _showFindBar = false),
                  ),
                ],
              ),
            ),

          // 大幅删除防误删恢复条
          if (_deletionWarning != null && !_isReadOnly)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              color: Colors.amber.withValues(alpha: 0.16),
              child: Row(
                children: [
                  const Icon(
                    Icons.shield_outlined,
                    size: 18,
                    color: Colors.amber,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '检测到正文减少 ${_deletionWarning!.deletedChars} 字，已自动备份防误删快照',
                      style: const TextStyle(fontSize: 12.5),
                    ),
                  ),
                  const SizedBox(width: 6),
                  FilledButton.tonal(
                    style: const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                      padding: WidgetStatePropertyAll(
                        EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      ),
                    ),
                    onPressed: () {
                      if (_history.canUndo) {
                        _performUndo();
                      } else {
                        _applyProgrammaticText(
                          _deletionWarning!.previousText,
                          label: '防误删恢复',
                        );
                        _saveNow();
                      }
                    },
                    child: const Text('一键撤回', style: TextStyle(fontSize: 12)),
                  ),
                  IconButton(
                    tooltip: '忽略提示',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 16),
                    onPressed: () => setState(() => _deletionWarning = null),
                  ),
                ],
              ),
            ),

          // 2) 沉浸正文编辑区
          Expanded(
            child: Container(
              color: paperBg,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 820),
                  child: TextField(
                    controller: _textCtrl,
                    readOnly: _isReadOnly,
                    maxLines: null,
                    expands: true,
                    textAlignVertical: TextAlignVertical.top,
                    style: TextStyle(
                      fontSize: appearance.editorFontSize,
                      height: appearance.editorLineHeight,
                      color: paperFg,
                    ),
                    decoration: const InputDecoration(
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      filled: false,
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 24,
                        vertical: 20,
                      ),
                      hintText: '开始写下本章故事，或点击下方「撰写 / 续写」让 AI 协助…',
                    ),
                  ),
                ),
              ),
            ),
          ),

          // 3) 划词快捷精修浮条（选区非空自动出现）
          if (hasSelection && !showDraft)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              color: cs.primaryContainer.withValues(alpha: 0.45),
              child: Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '已选中 ${_selectedText.length} 字：',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                  for (final m in const ['改写', '润色', '扩写', '去AI味'])
                    ActionChip(
                      label: Text(m, style: const TextStyle(fontSize: 12)),
                      visualDensity: VisualDensity.compact,
                      onPressed: () => _openRewriteDialog(presetMode: m),
                    ),
                ],
              ),
            ),

          // 4) AI 流式草稿卡 或 精简 4 按钮主操作条
          if (showDraft)
            _buildDraftCard(cs)
          else
            Container(
              padding: EdgeInsets.symmetric(
                horizontal: 12,
                vertical: tightHeight ? 4 : 8,
              ),
              decoration: BoxDecoration(
                color: cs.surface,
                border: Border(
                  top: BorderSide(
                    color: cs.outlineVariant.withValues(alpha: 0.4),
                  ),
                ),
              ),
              child: _isReadOnly
                  ? Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.lock_outline,
                          size: 16,
                          color: _userLocked
                              ? Colors.amber
                              : cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            ch.isOriginal
                                ? '原作章节仅供阅读与续写衔接锚定，请在后续新章中续写。'
                                : '本章已锁定只读（点右上角锁图标可随时解锁编辑）。',
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 8),
                        TextButton.icon(
                          style: const ButtonStyle(
                            visualDensity: VisualDensity.compact,
                            padding: WidgetStatePropertyAll(
                              EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            ),
                          ),
                          onPressed: _openZhuqueDetect,
                          icon: const Icon(Icons.radar_rounded, size: 16),
                          label: const Text(
                            '朱雀检测',
                            style: TextStyle(fontSize: 12),
                          ),
                        ),
                      ],
                    )
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_summarizing) ...[
                          Row(
                            children: [
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: StreamingStatusChip(
                                    tracker: _summaryProgress,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              TextButton(
                                onPressed: () => _summaryCancel?.cancel(),
                                child: const Text('停止建档'),
                              ),
                            ],
                          ),
                          Padding(
                            padding: const EdgeInsets.only(top: 6),
                            child: ThinkingProcessCard(
                              tracker: _summaryProgress,
                              maxExpandedHeight: 110,
                            ),
                          ),
                          const SizedBox(height: 6),
                        ],
                        _buildBottomActionRow(
                          tightHeight: tightHeight,
                          children: [
                            FilledButton.icon(
                              onPressed: _openContinueDialog,
                              icon: Icon(
                                _textCtrl.text.trim().isEmpty
                                    ? Icons.edit_note_rounded
                                    : Icons.auto_awesome_rounded,
                                size: 18,
                              ),
                              label: Text(
                                _textCtrl.text.trim().isEmpty
                                    ? 'AI 撰写'
                                    : 'AI 续写',
                              ),
                            ),
                            FilledButton.tonalIcon(
                              onPressed: () => _openRewriteDialog(),
                              icon: const Icon(
                                Icons.auto_fix_high_rounded,
                                size: 18,
                              ),
                              label: const Text('AI 精修'),
                            ),
                            OutlinedButton.icon(
                              onPressed: () async {
                                if (_textCtrl.text.trim().length < 60) {
                                  showZmSnackBar(
                                    context,
                                    '风格体检至少需要 60 字正文',
                                    isError: true,
                                  );
                                  return;
                                }
                                if (activeProvider == null) {
                                  showZmSnackBar(
                                    context,
                                    '请先配置模型提供商',
                                    isError: true,
                                  );
                                  return;
                                }
                                if (widget.onOpenStyleEval != null) {
                                  await widget.onOpenStyleEval!(
                                    _textCtrl.text,
                                    ch.title,
                                    activeProvider,
                                    (newText) async {
                                      await ref
                                          .read(novelRepositoryProvider)
                                          .takeSnapshot(
                                            chapterId: ch.id,
                                            content: _textCtrl.text,
                                            triggerType: 'styleEval',
                                          );
                                      _applyProgrammaticText(
                                        newText,
                                        label: '风格体检改写',
                                      );
                                      await _saveNow();
                                      if (!mounted) return;
                                      showZmSnackBar(
                                        this.context,
                                        '已建快照并应用风格体检修改',
                                      );
                                    },
                                  );
                                } else {
                                  final issues = ProseChecker.reportLines(
                                    _textCtrl.text,
                                  );
                                  showZmSnackBar(
                                    context,
                                    issues.isEmpty
                                        ? '本地快检：未发现明显 AI 腔问题'
                                        : '本地快检发现 ${issues.length} 项提示（完整 7 维体检将在 Phase 4 接入）',
                                  );
                                }
                              },
                              icon: const Icon(
                                Icons.fact_check_outlined,
                                size: 18,
                              ),
                              label: const Text('风格体检'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _openFactReview,
                              icon: const Icon(
                                Icons.verified_user_outlined,
                                size: 18,
                              ),
                              label: const Text('事实审稿'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _openZhuqueDetect,
                              icon: const Icon(
                                Icons.radar_rounded,
                                size: 18,
                              ),
                              label: const Text('朱雀检测'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _summarizing
                                  ? null
                                  : _openSummarySheet,
                              icon: const Icon(
                                Icons.summarize_outlined,
                                size: 18,
                              ),
                              label: const Text('摘要建档'),
                            ),
                          ],
                        ),
                      ],
                    ),
            ),
        ],
          );
        },
      ),
    );
  }

  Widget _buildBottomActionRow({
    required bool tightHeight,
    required List<Widget> children,
  }) {
    if (tightHeight) {
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) const SizedBox(width: 8),
              children[i],
            ],
          ],
        ),
      );
    }
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      alignment: WrapAlignment.center,
      children: children,
    );
  }

  Future<void> _openDraftBranchesSheet() async {
    final ch = _chapter;
    if (ch == null) return;
    final store = ref.read(draftBranchStoreProvider);
    final repo = ref.read(novelRepositoryProvider);
    await showDraftBranchArchiveSheet(
      context,
      chapterId: ch.id,
      chapterTitle: ch.title,
      isOriginal: _isReadOnly,
      store: store,
      onChanged: () => unawaited(_refreshArchivedBranchCount(ch.id)),
      onAppend: (branch) async {
        if (!mounted || _chapter == null || _isReadOnly) return;
        await repo.takeSnapshot(
          chapterId: _chapter!.id,
          content: _textCtrl.text,
          triggerType: 'ai_insert',
        );
        final sep =
            _textCtrl.text.isEmpty || _textCtrl.text.endsWith('\n')
            ? ''
            : '\n';
        _applyProgrammaticText(
          '${_textCtrl.text}$sep${branch.content}',
          label: '追加废稿分支',
        );
        await _saveNow();
        if (mounted) {
          showZmSnackBar(context, '已保存快照并追加分支「${branch.label}」到正文');
        }
      },
      onReplaceWithDiff: (branch) async {
        if (!mounted || _chapter == null || _isReadOnly) return;
        final currentText = _textCtrl.text;
        final sel = branch.selection;
        final selIdx = (sel != null && sel.isNotEmpty)
            ? currentText.indexOf(sel)
            : -1;
        final beforeText = selIdx != -1 ? sel! : currentText;
        final confirmed = await showDiffConfirmDialog(
          context,
          title: '确认用分支「${branch.label}」替换${selIdx != -1 ? '原选区' : '本章正文'}',
          before: beforeText,
          after: branch.content,
          confirmLabel: '建快照并替换',
        );
        if (!confirmed || !mounted || _chapter == null) return;

        await repo.takeSnapshot(
          chapterId: _chapter!.id,
          content: currentText,
          triggerType: 'ai_insert',
        );
        _applyProgrammaticText(
          selIdx != -1
              ? currentText.replaceRange(
                  selIdx,
                  selIdx + sel!.length,
                  branch.content,
                )
              : branch.content,
          label: '应用废稿分支',
        );
        await _saveNow();
        if (mounted) {
          showZmSnackBar(context, '已保存快照并应用分支「${branch.label}」');
        }
      },
    );
    if (mounted) {
      await _refreshArchivedBranchCount(ch.id);
    }
  }

  Future<void> _openDraftCompare() async {
    if (_candidates.length < 2) return;
    final left = _activeCandidateIdx.clamp(0, _candidates.length - 1);
    final right = left == 0 ? 1 : 0;
    final action = await showDraftCompareDialog(
      context,
      candidates: _candidates,
      isRewrite: _lastRewrite != null,
      rewriteMode: _lastRewrite?.mode,
      initialLeftIndex: left,
      initialRightIndex: right,
    );
    if (action == null || !mounted) return;
    if (action.candidateIndex < 0 ||
        action.candidateIndex >= _candidates.length) {
      return;
    }
    if (action.kind == DraftCompareActionKind.accept) {
      await _acceptDraft(
        candidateIndex: action.candidateIndex,
        archiveOthers: action.archiveOthers,
      );
    } else if (action.kind == DraftCompareActionKind.archiveSingle) {
      final candidate = _candidates[action.candidateIndex];
      final count = await _archiveCandidates([candidate]);
      if (mounted && count > 0) {
        showZmSnackBar(context, '已将${candidate.label}存入「废稿 / IF 线」');
      }
    }
  }

  void _showProseIssuesDialog(DraftCandidate candidate) {
    final issues = candidate.metrics.proseIssues;
    if (issues.isEmpty) return;
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${candidate.label} · 本地 AI 味快检 (${issues.length} 项)'),
        content: SizedBox(
          width: 440,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final issue in issues)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      '• ${issue.rule}：${issue.detail}',
                      style: const TextStyle(fontSize: 13, height: 1.45),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('知道了'),
          ),
        ],
      ),
    );
  }

  Widget _buildDraftMetricPill(
    BuildContext context, {
    required String label,
    required Color bg,
    required Color fg,
    VoidCallback? onTap,
  }) {
    final child = Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w500,
          color: fg,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
    if (onTap == null) return child;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: onTap,
      child: child,
    );
  }

  Widget _buildDraftCard(ColorScheme cs) {
    final active = _activeCandidate;
    if (active == null) return const SizedBox.shrink();
    final metrics = active.metrics;
    final maxCardHeight = math.min(
      440.0,
      MediaQuery.sizeOf(context).height * 0.54,
    );

    return Container(
      constraints: BoxConstraints(maxHeight: maxCardHeight),
      margin: const EdgeInsets.all(10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(AppTokens.radiusCard),
        border: Border.all(color: cs.primary.withValues(alpha: 0.35)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.08),
            blurRadius: 12,
            offset: const Offset(0, -2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      _lastRewrite != null
                          ? 'AI 精修草稿（${_lastRewrite!.mode}）'
                          : 'AI 写作草稿',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    StreamingStatusChip(
                      tracker: active.progress,
                      hideWhenOutputting: true,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${metrics.charCount} 字',
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
          if (_candidates.length > 1 ||
              (!_streaming && _lastDraftMessages != null)) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (var i = 0; i < _candidates.length; i++)
                  ChoiceChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    selected: _activeCandidateIdx == i,
                    onSelected: (_) => setState(() => _activeCandidateIdx = i),
                    label: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _candidates[i].label,
                          style: const TextStyle(fontSize: 12),
                        ),
                        if (_candidates[i].streaming) ...[
                          const SizedBox(width: 4),
                          const SizedBox(
                            width: 10,
                            height: 10,
                            child: CircularProgressIndicator(strokeWidth: 1.6),
                          ),
                        ] else if (_candidates[i].error != null &&
                            !_candidates[i].hasContent) ...[
                          const SizedBox(width: 4),
                          Icon(
                            Icons.error_outline_rounded,
                            size: 13,
                            color: cs.error,
                          ),
                        ] else ...[
                          const SizedBox(width: 4),
                          Text(
                            '${_candidates[i].metrics.charCount}字',
                            style: TextStyle(
                              fontSize: 11,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                if (_lastDraftMessages != null && _candidates.length < 5)
                  ActionChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    tooltip: '复用 KV 前缀缓存再生成一版',
                    avatar: const Icon(Icons.add_rounded, size: 15),
                    label: const Text('再刷一版', style: TextStyle(fontSize: 12)),
                    onPressed: _streaming ? null : _addAnotherVariant,
                  ),
              ],
            ),
          ],
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              _buildDraftMetricPill(
                context,
                label: 'T=${active.temperature.toStringAsFixed(2)}',
                bg: cs.surfaceContainerHighest,
                fg: cs.onSurfaceVariant,
              ),
              _buildDraftMetricPill(
                context,
                label: metrics.proseIssueCount == 0
                    ? 'AI味 0'
                    : 'AI味 ${metrics.proseIssueCount} ▾',
                bg: metrics.proseIssueCount == 0
                    ? Colors.green.withValues(alpha: 0.14)
                    : Colors.orange.withValues(alpha: 0.16),
                fg: metrics.proseIssueCount == 0
                    ? Colors.green.shade700
                    : Colors.orange.shade800,
                onTap: metrics.proseIssues.isNotEmpty
                    ? () => _showProseIssuesDialog(active)
                    : null,
              ),
              if (metrics.cacheHitPercent != null &&
                  metrics.cacheHitPercent! > 0)
                _buildDraftMetricPill(
                  context,
                  label: '缓存 ${metrics.cacheHitPercent}%',
                  bg: cs.primaryContainer.withValues(alpha: 0.7),
                  fg: cs.onPrimaryContainer,
                ),
            ],
          ),
          if (_truncatedSections.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                '预算裁剪：${_truncatedSections.join('、')}',
                style: const TextStyle(fontSize: 11, color: Colors.orange),
              ),
            ),
          if (active.error != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                active.error!,
                style: TextStyle(fontSize: 12, color: cs.error),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: ThinkingProcessCard(
              key: ValueKey('thinking-${active.id}'),
              tracker: active.progress,
              maxExpandedHeight: 136,
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: SingleChildScrollView(
              child: SelectableText(
                active.waitingWarmup
                    ? '等待首版预热 KV 缓存…'
                    : (active.text.isEmpty && active.streaming
                          ? '等待生成内容…'
                          : active.text),
                style: const TextStyle(fontSize: 14, height: 1.6),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Align(
            alignment: Alignment.centerRight,
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              alignment: WrapAlignment.end,
              children: [
                if (_streaming) ...[
                  if (active.streaming)
                    OutlinedButton(
                      onPressed: active.cancel,
                      child: const Text('停止当前'),
                    ),
                  FilledButton.tonal(
                    onPressed: () {
                      for (final c in _candidates) {
                        c.cancel();
                      }
                    },
                    child: const Text('全部停止'),
                  ),
                ] else ...[
                  TextButton(onPressed: _resetDraft, child: const Text('放弃')),
                  TextButton(
                    onPressed: !active.hasContent
                        ? null
                        : () async {
                            final count = await _archiveCandidates([active]);
                            if (mounted && count > 0) {
                              showZmSnackBar(
                                context,
                                '已将${active.label}存入「废稿 / IF 线」',
                              );
                            }
                          },
                    child: const Text('存为废稿'),
                  ),
                  if (_candidates.length >= 2)
                    OutlinedButton.icon(
                      onPressed: _openDraftCompare,
                      icon: const Icon(Icons.compare_rounded, size: 16),
                      label: const Text('并排对比'),
                    ),
                  OutlinedButton(
                    onPressed: _regenerate,
                    child: const Text('重新生成'),
                  ),
                  FilledButton(
                    onPressed: !active.hasContent ? null : () => _acceptDraft(),
                    child: Text(_lastRewrite != null ? 'Diff 对比并替换' : '采纳到正文'),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SummarySheet extends StatefulWidget {
  const _SummarySheet({
    required this.chapter,
    required this.existing,
    required this.onGenerate,
    required this.onSaveManual,
  });

  final Chapter chapter;
  final ChapterSummary? existing;
  final VoidCallback onGenerate;
  final Future<void> Function(String summary, List<String> facts) onSaveManual;

  @override
  State<_SummarySheet> createState() => _SummarySheetState();
}

class _SummarySheetState extends State<_SummarySheet> {
  late final TextEditingController _sumCtrl;
  late final TextEditingController _factsCtrl;

  @override
  void initState() {
    super.initState();
    _sumCtrl = TextEditingController(text: widget.existing?.summaryText ?? '');
    _factsCtrl = TextEditingController(
      text: decodeStringList(widget.existing?.keyFactsJson).join('\n'),
    );
  }

  @override
  void dispose() {
    _sumCtrl.dispose();
    _factsCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        8,
        16,
        MediaQuery.viewInsetsOf(context).bottom + 16,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  '叙事账本 · ${widget.chapter.title}',
                  style: Theme.of(context).textTheme.titleMedium
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              FilledButton.tonalIcon(
                onPressed: widget.onGenerate,
                icon: const Icon(Icons.auto_awesome, size: 16),
                label: const Text('AI 生成摘要'),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _sumCtrl,
            minLines: 3,
            maxLines: 6,
            decoration: const InputDecoration(
              labelText: '本章摘要',
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _factsCtrl,
            minLines: 3,
            maxLines: 6,
            decoration: const InputDecoration(
              labelText: '关键事实（每行一条）',
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton(
              onPressed: () async {
                final facts = _factsCtrl.text
                    .split('\n')
                    .map((e) => e.trim())
                    .where((e) => e.isNotEmpty)
                    .toList();
                await widget.onSaveManual(_sumCtrl.text.trim(), facts);
                if (context.mounted) Navigator.of(context).pop();
              },
              child: const Text('保存摘要'),
            ),
          ),
        ],
      ),
    );
  }
}

class _SnapshotHistorySheet extends ConsumerWidget {
  const _SnapshotHistorySheet({
    required this.novelId,
    required this.chapterId,
    required this.currentText,
    required this.onManualSnapshot,
    required this.onRestored,
  });

  final String novelId;
  final String chapterId;
  final String currentText;
  final Future<void> Function() onManualSnapshot;
  final ValueChanged<String> onRestored;

  String _triggerLabel(String type) => switch (type) {
    'manual_save' => '手动快照',
    'ai_insert' => 'AI 采纳前自动备份',
    'restore' => '回退前自动备份',
    'auto_delete_guard' => '防误删保护',
    'auto_session' => '编辑前自动备份',
    'styleEval' => '风格体检改写前备份',
    'factReview' => '事实审稿勘误前备份',
    _ => type,
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final db = ref.watch(appDatabaseProvider);
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      maxChildSize: 0.92,
      builder: (ctx, scrollCtrl) => Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '版本快照（最近 50 版，回退永不丢历史）',
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w600),
                  ),
                ),
                FilledButton.tonalIcon(
                  onPressed: onManualSnapshot,
                  icon: const Icon(Icons.bookmark_add_outlined, size: 16),
                  label: const Text('存一版'),
                ),
              ],
            ),
          ),
          const Divider(height: 1),
          Expanded(
            child: StreamBuilder<List<ChapterSnapshot>>(
              stream: db.watchSnapshots(chapterId),
              builder: (context, snap) {
                final list = snap.data ?? const [];
                if (list.isEmpty) {
                  return const ZmEmptyState(
                    icon: Icons.history,
                    title: '暂无历史快照',
                    description: '点击右上角手动保存，或每次采纳 AI 草稿前会自动创建快照。',
                  );
                }
                return ListView.separated(
                  controller: scrollCtrl,
                  padding: const EdgeInsets.all(12),
                  itemCount: list.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (_, i) {
                    final s = list[i];
                    return Card(
                      child: ListTile(
                        title: Text(
                          'v${s.versionNumber} · ${_triggerLabel(s.triggerType)}',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          '${s.content.length} 字 · ${s.createdAt.toString().substring(0, 16)}',
                        ),
                        trailing: OutlinedButton(
                          onPressed: () async {
                            final nav = Navigator.of(context);
                            final ok = await showDiffConfirmDialog(
                              context,
                              title: '对比并回退到 v${s.versionNumber}',
                              before: currentText,
                              after: s.content,
                              confirmLabel: '确认回退',
                            );
                            if (!ok) return;
                            await ref
                                .read(novelRepositoryProvider)
                                .restoreSnapshot(
                                  novelId: novelId,
                                  chapterId: chapterId,
                                  snapshot: s,
                                );
                            onRestored(s.content);
                            nav.pop();
                          },
                          child: const Text('对比回退'),
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _LedgerConfirmDecision {
  const _LedgerConfirmDecision({
    required this.deltaIndices,
    required this.newCharacterIndices,
    required this.newWorldIndices,
    required this.newForeshadowIndices,
    required this.resolvedForeshadowIndices,
    required this.relationDeltaIndices,
    required this.timelineEventIndices,
  });

  final Set<int> deltaIndices;
  final Set<int> newCharacterIndices;
  final Set<int> newWorldIndices;
  final Set<int> newForeshadowIndices;
  final Set<int> resolvedForeshadowIndices;
  final Set<int> relationDeltaIndices;
  final Set<int> timelineEventIndices;
}

class _LedgerConfirmDialog extends StatefulWidget {
  const _LedgerConfirmDialog({
    required this.chapterTitle,
    required this.extraction,
  });

  final String chapterTitle;
  final ChapterLedgerExtraction extraction;

  @override
  State<_LedgerConfirmDialog> createState() => _LedgerConfirmDialogState();
}

class _LedgerConfirmDialogState extends State<_LedgerConfirmDialog> {
  late final Set<int> _deltas;
  late final Set<int> _newChars;
  late final Set<int> _newWorlds;
  late final Set<int> _newFs;
  late final Set<int> _resolvedFs;
  late final Set<int> _relDeltas;
  late final Set<int> _timelineEvents;

  @override
  void initState() {
    super.initState();
    final e = widget.extraction;
    _deltas = Set<int>.from(List.generate(e.characterDeltas.length, (i) => i));
    _newChars = Set<int>.from(List.generate(e.newCharacters.length, (i) => i));
    _newWorlds = Set<int>.from(
      List.generate(e.newWorldEntries.length, (i) => i),
    );
    _newFs = Set<int>.from(
      List.generate(e.summaryResult.newForeshadowings.length, (i) => i),
    );
    _resolvedFs = Set<int>.from(
      List.generate(
        e.summaryResult.resolvedForeshadowingTitles.length,
        (i) => i,
      ),
    );
    _relDeltas = Set<int>.from(
      List.generate(e.relationshipDeltas.length, (i) => i),
    );
    _timelineEvents = Set<int>.from(
      List.generate(e.timelineEvents.length, (i) => i),
    );
  }

  @override
  Widget build(BuildContext context) {
    final e = widget.extraction;
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text('确认写回活体账本 · ${widget.chapterTitle}'),
      content: SizedBox(
        width: 560,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '摘要预览（含 ${e.summaryResult.keyFacts.length} 条关键事实）',
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      e.summaryResult.summary,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    if ((e.sceneFreeze ?? '').trim().isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '章末定格快照（下章衣着/持物/姿态衔接锚点）',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        e.sceneFreeze!,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                    if (e.offscreenBeats.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Text(
                        '场外暗线演化',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: cs.tertiary,
                        ),
                      ),
                      for (final beat in e.offscreenBeats)
                        Text(
                          '· $beat',
                          style: TextStyle(
                            fontSize: 12,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ],
                ),
              ),
              if (e.characterDeltas.isNotEmpty) ...[
                const SizedBox(height: 12),
                const Text(
                  '角色状态变动（将局部更新角色卡）',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                for (var i = 0; i < e.characterDeltas.length; i++)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _deltas.contains(i),
                    onChanged: (v) => setState(() {
                      v == true ? _deltas.add(i) : _deltas.remove(i);
                    }),
                    title: Text(
                      e.characterDeltas[i].name,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    subtitle: Text(
                      e.characterDeltas[i].describeChanges(),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
              if (e.newCharacters.isNotEmpty) ...[
                const SizedBox(height: 10),
                const Text(
                  '新出场角色（自动建卡）',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                for (var i = 0; i < e.newCharacters.length; i++)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _newChars.contains(i),
                    onChanged: (v) => setState(() {
                      v == true ? _newChars.add(i) : _newChars.remove(i);
                    }),
                    title: Text(e.newCharacters[i].name),
                    subtitle: Text(
                      [
                        if (e.newCharacters[i].personality != null)
                          e.newCharacters[i].personality!,
                        if (e.newCharacters[i].currentLocation != null)
                          '位置：${e.newCharacters[i].currentLocation}',
                      ].join(' · '),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
              if (e.newWorldEntries.isNotEmpty) ...[
                const SizedBox(height: 10),
                const Text(
                  '新世界观条目（附 Lorebook 触发词）',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                for (var i = 0; i < e.newWorldEntries.length; i++)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _newWorlds.contains(i),
                    onChanged: (v) => setState(() {
                      v == true ? _newWorlds.add(i) : _newWorlds.remove(i);
                    }),
                    title: Text(
                      '[${e.newWorldEntries[i].category}] ${e.newWorldEntries[i].name}',
                    ),
                    subtitle: Text(
                      '${e.newWorldEntries[i].content}${e.newWorldEntries[i].keywords.isEmpty ? '' : '\n触发词：${e.newWorldEntries[i].keywords.join('、')}'}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
              if (e.summaryResult.newForeshadowings.isNotEmpty) ...[
                const SizedBox(height: 10),
                const Text(
                  '新埋伏笔',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                for (
                  var i = 0;
                  i < e.summaryResult.newForeshadowings.length;
                  i++
                )
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _newFs.contains(i),
                    onChanged: (v) => setState(() {
                      v == true ? _newFs.add(i) : _newFs.remove(i);
                    }),
                    title: Text(
                      e.summaryResult.newForeshadowings[i].title ?? '未命名伏笔',
                    ),
                    subtitle:
                        (e.summaryResult.newForeshadowings[i].detail ?? '')
                            .isNotEmpty
                        ? Text(
                            e.summaryResult.newForeshadowings[i].detail!,
                            style: const TextStyle(fontSize: 12),
                          )
                        : null,
                  ),
              ],
              if (e.summaryResult.resolvedForeshadowingTitles.isNotEmpty) ...[
                const SizedBox(height: 10),
                const Text(
                  '疑似已回收伏笔（标记待确认）',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                for (
                  var i = 0;
                  i < e.summaryResult.resolvedForeshadowingTitles.length;
                  i++
                )
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _resolvedFs.contains(i),
                    onChanged: (v) => setState(() {
                      v == true ? _resolvedFs.add(i) : _resolvedFs.remove(i);
                    }),
                    title: Text(e.summaryResult.resolvedForeshadowingTitles[i]),
                  ),
              ],
              if (e.relationshipDeltas.isNotEmpty) ...[
                const SizedBox(height: 10),
                const Text(
                  '人物关系变动（写入关系图谱）',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                for (var i = 0; i < e.relationshipDeltas.length; i++)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _relDeltas.contains(i),
                    onChanged: (v) => setState(() {
                      v == true ? _relDeltas.add(i) : _relDeltas.remove(i);
                    }),
                    title: Text(
                      '${e.relationshipDeltas[i].from} ↔ ${e.relationshipDeltas[i].to}［${e.relationshipDeltas[i].relationType}·${e.relationshipDeltas[i].line}］',
                    ),
                    subtitle: Text(
                      '${e.relationshipDeltas[i].label}${e.relationshipDeltas[i].changeNote != null ? ' · ${e.relationshipDeltas[i].changeNote}' : ''}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
              if (e.timelineEvents.isNotEmpty) ...[
                const SizedBox(height: 10),
                const Text(
                  '故事时间线事件',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                for (var i = 0; i < e.timelineEvents.length; i++)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _timelineEvents.contains(i),
                    onChanged: (v) => setState(() {
                      v == true
                          ? _timelineEvents.add(i)
                          : _timelineEvents.remove(i);
                    }),
                    title: Text(e.timelineEvents[i].title),
                    subtitle: Text(
                      [
                        if (e.timelineEvents[i].inWorldTime != null)
                          e.timelineEvents[i].inWorldTime!,
                        e.timelineEvents[i].summary,
                      ].join(' · '),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(
            const _LedgerConfirmDecision(
              deltaIndices: {},
              newCharacterIndices: {},
              newWorldIndices: {},
              newForeshadowIndices: {},
              resolvedForeshadowIndices: {},
              relationDeltaIndices: {},
              timelineEventIndices: {},
            ),
          ),
          child: const Text('仅保存摘要'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            _LedgerConfirmDecision(
              deltaIndices: _deltas,
              newCharacterIndices: _newChars,
              newWorldIndices: _newWorlds,
              newForeshadowIndices: _newFs,
              resolvedForeshadowIndices: _resolvedFs,
              relationDeltaIndices: _relDeltas,
              timelineEventIndices: _timelineEvents,
            ),
          ),
          child: const Text('写入账本与设定库'),
        ),
      ],
    );
  }
}
