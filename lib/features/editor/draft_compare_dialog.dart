import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/design_tokens.dart';
import '../../core/widgets/thinking_process_card.dart';
import '../../core/widgets/zm_widgets.dart';
import '../../domain/writing/draft_candidates.dart';

enum DraftCompareActionKind { accept, archiveSingle }

class DraftCompareAction {
  const DraftCompareAction({
    required this.kind,
    required this.candidateIndex,
    this.archiveOthers = true,
  });

  final DraftCompareActionKind kind;
  final int candidateIndex;
  final bool archiveOthers;
}

/// Opens a responsive side-by-side (wide) or tabbed (narrow) A/B draft comparison dialog.
Future<DraftCompareAction?> showDraftCompareDialog(
  BuildContext context, {
  required List<DraftCandidate> candidates,
  required bool isRewrite,
  String? rewriteMode,
  int initialLeftIndex = 0,
  int initialRightIndex = 1,
}) {
  return showDialog<DraftCompareAction>(
    context: context,
    builder: (ctx) => DraftCompareDialog(
      candidates: candidates,
      isRewrite: isRewrite,
      rewriteMode: rewriteMode,
      initialLeftIndex: initialLeftIndex,
      initialRightIndex: initialRightIndex,
    ),
  );
}

class DraftCompareDialog extends StatefulWidget {
  const DraftCompareDialog({
    super.key,
    required this.candidates,
    required this.isRewrite,
    this.rewriteMode,
    this.initialLeftIndex = 0,
    this.initialRightIndex = 1,
  });

  final List<DraftCandidate> candidates;
  final bool isRewrite;
  final String? rewriteMode;
  final int initialLeftIndex;
  final int initialRightIndex;

  @override
  State<DraftCompareDialog> createState() => _DraftCompareDialogState();
}

class _DraftCompareDialogState extends State<DraftCompareDialog> {
  late int _leftIdx;
  late int _rightIdx;
  late int _mobileIdx;
  bool _archiveOthers = true;
  final Set<String> _expandedIssues = <String>{};

  @override
  void initState() {
    super.initState();
    final maxIdx = widget.candidates.isEmpty ? 0 : widget.candidates.length - 1;
    _leftIdx = widget.initialLeftIndex.clamp(0, maxIdx);
    _rightIdx = widget.initialRightIndex.clamp(0, maxIdx);
    if (widget.candidates.length > 1 && _rightIdx == _leftIdx) {
      _rightIdx = (_leftIdx + 1) % widget.candidates.length;
    }
    _mobileIdx = _leftIdx;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final title = widget.isRewrite
        ? '精修候选稿对比（${widget.rewriteMode ?? '精修'}）'
        : '多版候选稿对比';

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1120, maxHeight: 740),
        child: Padding(
          padding: const EdgeInsets.all(AppTokens.s4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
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
                          title,
                          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            '${widget.candidates.length} 个版本',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              const SizedBox(height: AppTokens.s2),
              Expanded(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    if (constraints.maxWidth >= 720 &&
                        widget.candidates.length >= 2) {
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(
                            child: _buildCandidatePane(
                              context,
                              paneKey: 'left',
                              selectedIdx: _leftIdx,
                              onSelectIdx: (v) => setState(() => _leftIdx = v),
                            ),
                          ),
                          VerticalDivider(
                            width: 16,
                            color: cs.outlineVariant.withValues(alpha: 0.45),
                          ),
                          Expanded(
                            child: _buildCandidatePane(
                              context,
                              paneKey: 'right',
                              selectedIdx: _rightIdx,
                              onSelectIdx: (v) => setState(() => _rightIdx = v),
                            ),
                          ),
                        ],
                      );
                    }
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (var i = 0; i < widget.candidates.length; i++)
                              ChoiceChip(
                                label: Text(
                                  '${widget.candidates[i].label} · ${widget.candidates[i].metrics.charCount}字',
                                  style: const TextStyle(fontSize: 12),
                                ),
                                selected: _mobileIdx == i,
                                visualDensity: VisualDensity.compact,
                                onSelected: (_) => setState(() => _mobileIdx = i),
                              ),
                          ],
                        ),
                        const SizedBox(height: AppTokens.s2),
                        Expanded(
                          child: _buildCandidatePane(
                            context,
                            paneKey: 'mobile',
                            selectedIdx: _mobileIdx,
                            showSelector: false,
                            onSelectIdx: (v) => setState(() => _mobileIdx = v),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              if (widget.candidates.length > 1) ...[
                const SizedBox(height: AppTokens.s2),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => setState(() => _archiveOthers = !_archiveOthers),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 4,
                    ),
                    child: Row(
                      children: [
                        Checkbox(
                          value: _archiveOthers,
                          onChanged: (v) =>
                              setState(() => _archiveOthers = v ?? true),
                          visualDensity: VisualDensity.compact,
                        ),
                        const Expanded(
                          child: Text(
                            '采纳时将其余未选中版本自动存入本章「废稿 / IF 线」',
                            style: TextStyle(fontSize: 12.5),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCandidatePane(
    BuildContext context, {
    required String paneKey,
    required int selectedIdx,
    required ValueChanged<int> onSelectIdx,
    bool showSelector = true,
  }) {
    final cs = Theme.of(context).colorScheme;
    final candidate = widget.candidates[selectedIdx];
    final metrics = candidate.metrics;
    final issueKey = '$paneKey-${candidate.id}';
    final showIssues = _expandedIssues.contains(issueKey);

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(AppTokens.radiusInput),
        border: Border.all(
          color: cs.outlineVariant.withValues(alpha: 0.55),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (showSelector)
                DropdownButtonHideUnderline(
                  child: DropdownButton<int>(
                    value: selectedIdx,
                    isDense: true,
                    items: [
                      for (var i = 0; i < widget.candidates.length; i++)
                        DropdownMenuItem(
                          value: i,
                          child: Text(
                            widget.candidates[i].label,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 13.5,
                            ),
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) onSelectIdx(v);
                    },
                  ),
                )
              else
                Text(
                  candidate.label,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13.5,
                  ),
                ),
              const SizedBox(width: 8),
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  alignment: WrapAlignment.end,
                  children: [
                    _metricPill(
                      context,
                      label: 'T=${candidate.temperature.toStringAsFixed(2)}',
                      bg: cs.surfaceContainerHighest,
                      fg: cs.onSurfaceVariant,
                    ),
                    _metricPill(
                      context,
                      label: '${metrics.charCount} 字',
                      bg: cs.surfaceContainerHighest,
                      fg: cs.onSurface,
                    ),
                    InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: metrics.proseIssues.isEmpty
                          ? null
                          : () => setState(() {
                              if (showIssues) {
                                _expandedIssues.remove(issueKey);
                              } else {
                                _expandedIssues.add(issueKey);
                              }
                            }),
                      child: _metricPill(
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
                      ),
                    ),
                    if (metrics.cacheHitPercent != null &&
                        metrics.cacheHitPercent! > 0)
                      _metricPill(
                        context,
                        label: '缓存 ${metrics.cacheHitPercent}%',
                        bg: cs.primaryContainer.withValues(alpha: 0.7),
                        fg: cs.onPrimaryContainer,
                      ),
                    if (candidate.streaming)
                      _metricPill(
                        context,
                        label: '生成中',
                        bg: cs.secondaryContainer,
                        fg: cs.onSecondaryContainer,
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (showIssues && metrics.proseIssues.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(top: 6),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.orange.withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.orange.withValues(alpha: 0.3)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final issue in metrics.proseIssues)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 2),
                      child: Text(
                        '• ${issue.rule}：${issue.detail}',
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                ],
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: ThinkingProcessCard(
              key: ValueKey('compare-thinking-${candidate.id}-$paneKey'),
              tracker: candidate.progress,
              maxExpandedHeight: 120,
            ),
          ),
          const SizedBox(height: 8),
          Expanded(
            child: SingleChildScrollView(
              child: candidate.error != null && !candidate.hasContent
                  ? Text(
                      candidate.error!,
                      style: TextStyle(fontSize: 12.5, color: cs.error),
                    )
                  : SelectableText(
                      candidate.text.isEmpty
                          ? (candidate.waitingWarmup
                                ? '等待首版预热 KV 缓存…'
                                : (candidate.streaming ? '等待生成内容…' : '暂无内容'))
                          : candidate.text,
                      style: const TextStyle(fontSize: 13.5, height: 1.6),
                    ),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            alignment: WrapAlignment.end,
            children: [
              TextButton(
                onPressed: !candidate.hasContent
                    ? null
                    : () => Navigator.of(context).pop(
                        DraftCompareAction(
                          kind: DraftCompareActionKind.archiveSingle,
                          candidateIndex: candidate.index,
                        ),
                      ),
                child: const Text('存为废稿'),
              ),
              FilledButton(
                onPressed: (candidate.streaming || !candidate.hasContent)
                    ? null
                    : () => Navigator.of(context).pop(
                        DraftCompareAction(
                          kind: DraftCompareActionKind.accept,
                          candidateIndex: candidate.index,
                          archiveOthers: _archiveOthers,
                        ),
                      ),
                child: const Text('采纳此版'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _metricPill(
    BuildContext context, {
    required String label,
    required Color bg,
    required Color fg,
  }) {
    return Container(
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
  }
}

/// Opens the per-chapter "废稿 / IF 线" archive bottom sheet.
Future<void> showDraftBranchArchiveSheet(
  BuildContext context, {
  required String chapterId,
  required String chapterTitle,
  required bool isOriginal,
  required DraftBranchStore store,
  required Future<void> Function(ArchivedDraftBranch branch) onAppend,
  required Future<void> Function(ArchivedDraftBranch branch) onReplaceWithDiff,
  VoidCallback? onChanged,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (ctx) => DraftBranchArchiveSheet(
      chapterId: chapterId,
      chapterTitle: chapterTitle,
      isOriginal: isOriginal,
      store: store,
      onAppend: onAppend,
      onReplaceWithDiff: onReplaceWithDiff,
      onChanged: onChanged,
    ),
  );
}

class DraftBranchArchiveSheet extends StatefulWidget {
  const DraftBranchArchiveSheet({
    super.key,
    required this.chapterId,
    required this.chapterTitle,
    required this.isOriginal,
    required this.store,
    required this.onAppend,
    required this.onReplaceWithDiff,
    this.onChanged,
  });

  final String chapterId;
  final String chapterTitle;
  final bool isOriginal;
  final DraftBranchStore store;
  final Future<void> Function(ArchivedDraftBranch branch) onAppend;
  final Future<void> Function(ArchivedDraftBranch branch) onReplaceWithDiff;
  final VoidCallback? onChanged;

  @override
  State<DraftBranchArchiveSheet> createState() =>
      _DraftBranchArchiveSheetState();
}

class _DraftBranchArchiveSheetState extends State<DraftBranchArchiveSheet> {
  List<ArchivedDraftBranch> _branches = const [];
  bool _loading = true;
  final Set<String> _expandedIds = <String>{};

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final items = await widget.store.loadForChapter(widget.chapterId);
    if (!mounted) return;
    setState(() {
      _branches = items;
      _loading = false;
    });
  }

  String _formatTime(DateTime dt) {
    final local = dt.toLocal();
    String two(int v) => v.toString().padLeft(2, '0');
    return '${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}';
  }

  Future<void> _deleteBranch(ArchivedDraftBranch branch) async {
    final updated = await widget.store.deleteBranch(
      widget.chapterId,
      branch.id,
    );
    if (!mounted) return;
    setState(() {
      _branches = updated;
      _expandedIds.remove(branch.id);
    });
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return FractionallySizedBox(
      heightFactor: 0.84,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.call_split_rounded, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '废稿 / IF 线',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '${widget.chapterTitle} · 共 ${_branches.length} 条分支（每章至多保留 ${DraftBranchStore.maxBranchesPerChapter} 条）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  icon: const Icon(Icons.close_rounded),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _branches.isEmpty
                  ? const ZmEmptyState(
                      icon: Icons.call_split_rounded,
                      title: '暂无废稿 / IF 线',
                      description: '多版试写未采纳的方案或手动暂存的草稿会保存在这里',
                    )
                  : ListView.separated(
                      itemCount: _branches.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, index) {
                        final b = _branches[index];
                        final expanded = _expandedIds.contains(b.id);
                        return ZmCard(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        Text(
                                          b.label,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w600,
                                            fontSize: 13.5,
                                          ),
                                        ),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 1,
                                          ),
                                          decoration: BoxDecoration(
                                            color: cs.secondaryContainer,
                                            borderRadius: BorderRadius.circular(
                                              6,
                                            ),
                                          ),
                                          child: Text(
                                            b.modeBadge,
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              color: cs.onSecondaryContainer,
                                            ),
                                          ),
                                        ),
                                        Text(
                                          '${b.content.length} 字 · AI味 ${b.proseIssueCount}',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: cs.onSurfaceVariant,
                                          ),
                                        ),
                                        if (b.cacheHitPercent != null &&
                                            b.cacheHitPercent! > 0)
                                          Text(
                                            '缓存 ${b.cacheHitPercent}%',
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              color: cs.primary,
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  Text(
                                    _formatTime(b.createdAt),
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                              if (b.modelName != null ||
                                  b.temperature != null) ...[
                                const SizedBox(height: 3),
                                Text(
                                  [
                                    if (b.modelName != null) b.modelName!,
                                    if (b.temperature != null)
                                      'T=${b.temperature!.toStringAsFixed(2)}',
                                    if (b.effortLabel != null)
                                      'Effort=${b.effortLabel}',
                                  ].join(' · '),
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 6),
                              if (expanded) ...[
                                if ((b.reasoningText ?? '').trim().isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 8),
                                    child: ThinkingProcessCard(
                                      key: ValueKey('branch-thinking-${b.id}'),
                                      staticText: b.reasoningText,
                                      maxExpandedHeight: 120,
                                      showUsageBadge: false,
                                    ),
                                  ),
                                SelectableText(
                                  b.content,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    height: 1.55,
                                  ),
                                ),
                              ] else
                                Text(
                                  b.content,
                                  maxLines: 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    height: 1.5,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              const SizedBox(height: 8),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                alignment: WrapAlignment.end,
                                children: [
                                  TextButton(
                                    onPressed: () => setState(() {
                                      if (expanded) {
                                        _expandedIds.remove(b.id);
                                      } else {
                                        _expandedIds.add(b.id);
                                      }
                                    }),
                                    child: Text(expanded ? '收起' : '展开全文'),
                                  ),
                                  TextButton(
                                    onPressed: () async {
                                      await Clipboard.setData(
                                        ClipboardData(text: b.content),
                                      );
                                      if (context.mounted) {
                                        ScaffoldMessenger.of(
                                          context,
                                        ).showSnackBar(
                                          const SnackBar(
                                            content: Text('已复制分支正文'),
                                            duration: Duration(seconds: 1),
                                          ),
                                        );
                                      }
                                    },
                                    child: const Text('复制'),
                                  ),
                                  if (!widget.isOriginal) ...[
                                    OutlinedButton(
                                      onPressed: () async {
                                        Navigator.of(context).pop();
                                        await widget.onAppend(b);
                                      },
                                      child: const Text('追加到正文'),
                                    ),
                                    FilledButton.tonal(
                                      onPressed: () async {
                                        Navigator.of(context).pop();
                                        await widget.onReplaceWithDiff(b);
                                      },
                                      child: const Text('Diff 替换正文'),
                                    ),
                                  ],
                                  TextButton(
                                    style: TextButton.styleFrom(
                                      foregroundColor: cs.error,
                                    ),
                                    onPressed: () => _deleteBranch(b),
                                    child: const Text('删除'),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
