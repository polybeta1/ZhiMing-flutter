import 'dart:convert';
import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/llm/llm_types.dart';
import '../../core/llm/stream_progress.dart';
import '../../core/storage/blob_store.dart';
import 'prose_checker.dart';

/// Computes temperature offset for parallel candidate variants.
///
/// Variant 0 uses [baseTemp]. Subsequent variants add controlled sampling diversity
/// (+0.08 for B, +0.15 for C, ...) clamped at 1.5 (unless [baseTemp] > 1.5, up to 2.0)
/// while keeping the prompt prefix byte-for-byte identical for KV cache reuse.
double temperatureForVariant(double baseTemp, int variantIndex) {
  final clampedBase = baseTemp.clamp(0.0, 2.0).toDouble();
  if (variantIndex <= 0) return clampedBase;
  final delta = variantIndex == 1 ? 0.08 : 0.08 + 0.07 * (variantIndex - 1);
  final ceiling = math.max(clampedBase, 1.5).clamp(0.0, 2.0).toDouble();
  final raw = (clampedBase + delta).clamp(0.0, ceiling).toDouble();
  return double.parse(raw.toStringAsFixed(2));
}

/// Human-friendly label for candidate variant index (0 -> '版本 A', 1 -> '版本 B', ...).
String draftVariantLabel(int index) {
  if (index >= 0 && index < 26) {
    return '版本 ${String.fromCharCode(65 + index)}';
  }
  return '版本 ${index + 1}';
}

/// Local quality metrics for a generated draft candidate (zero LLM cost).
class DraftQualityMetrics {
  const DraftQualityMetrics({
    required this.charCount,
    required this.proseIssues,
    required this.promptTokens,
    required this.cachedTokens,
    required this.completionTokens,
    required this.cacheHitRate,
  });

  final int charCount;
  final List<ProseIssue> proseIssues;
  final int promptTokens;
  final int cachedTokens;
  final int completionTokens;
  final double? cacheHitRate;

  int get proseIssueCount => proseIssues.length;

  int? get cacheHitPercent =>
      cacheHitRate == null ? null : (cacheHitRate! * 100).round();

  factory DraftQualityMetrics.analyze(String text, {UsageReport? usage}) {
    final trimmedLen = text.trim().length;
    final issues = ProseChecker.check(text);
    final promptTokens = usage?.promptTokens ?? 0;
    final cachedTokens = usage?.cachedTokens ?? 0;
    final completionTokens = usage?.completionTokens ?? 0;
    final hitRate = (usage != null && usage.promptTokens > 0)
        ? usage.cacheHitRate
        : null;
    return DraftQualityMetrics(
      charCount: trimmedLen == 0 ? 0 : text.length,
      proseIssues: issues,
      promptTokens: promptTokens,
      cachedTokens: cachedTokens,
      completionTokens: completionTokens,
      cacheHitRate: hitRate,
    );
  }
}

/// Live session draft candidate with independent stream tracker, cancel token, and lazy metrics.
class DraftCandidate {
  DraftCandidate({
    required this.index,
    required this.id,
    required this.temperature,
    this.effort,
    required this.modelName,
    StreamProgressTracker? progress,
    this.cancelToken,
    this.streaming = false,
    this.waitingWarmup = false,
    this.text = '',
    this.error,
    this.usage,
  }) : progress = progress ?? StreamProgressTracker();

  final int index;
  final String id;
  final double temperature;
  final ReasoningEffort? effort;
  final String modelName;
  final StreamProgressTracker progress;
  CancelToken? cancelToken;
  bool streaming;
  bool waitingWarmup;
  String text;
  String? error;
  UsageReport? usage;

  DraftQualityMetrics? _cachedMetrics;
  String? _cachedMetricsText;
  int _cachedPromptTokens = -1;
  int _cachedCachedTokens = -1;

  String get label => draftVariantLabel(index);

  String get reasoningText => progress.value.reasoningText;

  double get thinkingElapsedSeconds => progress.value.thinkingElapsedSeconds;

  bool get hasContent => text.trim().isNotEmpty;

  DraftQualityMetrics get metrics {
    final p = usage?.promptTokens ?? -1;
    final c = usage?.cachedTokens ?? -1;
    if (_cachedMetrics != null &&
        _cachedMetricsText == text &&
        _cachedPromptTokens == p &&
        _cachedCachedTokens == c) {
      return _cachedMetrics!;
    }
    final computed = DraftQualityMetrics.analyze(text, usage: usage);
    _cachedMetrics = computed;
    _cachedMetricsText = text;
    _cachedPromptTokens = p;
    _cachedCachedTokens = c;
    return computed;
  }

  void cancel() => cancelToken?.cancel();

  void dispose() {
    cancelToken?.cancel();
    progress.dispose();
  }
}

/// Immutable persisted draft branch ("废稿 / IF 线") stored per chapter.
class ArchivedDraftBranch {
  const ArchivedDraftBranch({
    required this.id,
    required this.chapterId,
    required this.label,
    required this.content,
    required this.sourceMode,
    this.rewriteMode,
    this.selection,
    this.modelName,
    this.temperature,
    this.effortLabel,
    this.reasoningText,
    this.cacheHitPercent,
    this.proseIssueCount = 0,
    required this.createdAt,
  });

  static const int maxSavedReasoningChars = 16000;

  final String id;
  final String chapterId;
  final String label;
  final String content;
  final String sourceMode; // 'write' | 'continue' | 'rewrite'
  final String? rewriteMode;
  final String? selection;
  final String? modelName;
  final double? temperature;
  final String? effortLabel;
  final String? reasoningText;
  final int? cacheHitPercent;
  final int proseIssueCount;
  final DateTime createdAt;

  String get modeBadge {
    if (sourceMode == 'rewrite') {
      return rewriteMode != null && rewriteMode!.isNotEmpty
          ? '精修·$rewriteMode'
          : '精修';
    }
    return sourceMode == 'write' ? '撰写' : '续写';
  }

  Map<String, dynamic> toJson() {
    var savedReasoning = reasoningText;
    if (savedReasoning != null && savedReasoning.length > maxSavedReasoningChars) {
      savedReasoning =
          '…（前段思考已截断）\n${savedReasoning.substring(savedReasoning.length - maxSavedReasoningChars)}';
    }
    return {
      'id': id,
      'chapterId': chapterId,
      'label': label,
      'content': content,
      'sourceMode': sourceMode,
      if (rewriteMode != null) 'rewriteMode': rewriteMode,
      if (selection != null) 'selection': selection,
      if (modelName != null) 'modelName': modelName,
      if (temperature != null) 'temperature': temperature,
      if (effortLabel != null) 'effortLabel': effortLabel,
      if (savedReasoning != null && savedReasoning.isNotEmpty)
        'reasoningText': savedReasoning,
      if (cacheHitPercent != null) 'cacheHitPercent': cacheHitPercent,
      'proseIssueCount': proseIssueCount,
      'createdAt': createdAt.toIso8601String(),
    };
  }

  factory ArchivedDraftBranch.fromJson(Map<String, dynamic> json) {
    final createdRaw = json['createdAt']?.toString();
    final createdAt = (createdRaw != null ? DateTime.tryParse(createdRaw) : null) ??
        DateTime.fromMillisecondsSinceEpoch(0);
    return ArchivedDraftBranch(
      id: json['id']?.toString() ?? '',
      chapterId: json['chapterId']?.toString() ?? '',
      label: json['label']?.toString() ?? '未命名分支',
      content: json['content']?.toString() ?? '',
      sourceMode: json['sourceMode']?.toString() ?? 'continue',
      rewriteMode: json['rewriteMode']?.toString(),
      selection: json['selection']?.toString(),
      modelName: json['modelName']?.toString(),
      temperature: (json['temperature'] as num?)?.toDouble(),
      effortLabel: json['effortLabel']?.toString(),
      reasoningText: json['reasoningText']?.toString(),
      cacheHitPercent: (json['cacheHitPercent'] as num?)?.toInt(),
      proseIssueCount: (json['proseIssueCount'] as num?)?.toInt() ?? 0,
      createdAt: createdAt,
    );
  }
}

/// Per-chapter rolling storage for unused draft candidates and IF-line branches via [BlobStore].
class DraftBranchStore {
  DraftBranchStore(this._blobStore);

  final BlobStore _blobStore;
  static const int maxBranchesPerChapter = 20;

  Future<List<ArchivedDraftBranch>> loadForChapter(String chapterId) async {
    try {
      final raw = await _blobStore.loadText(BlobKinds.draftBranches, chapterId);
      if (raw == null || raw.trim().isEmpty) return const [];
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final items = <ArchivedDraftBranch>[];
      for (final entry in decoded) {
        if (entry is Map) {
          final branch = ArchivedDraftBranch.fromJson(
            Map<String, dynamic>.from(entry),
          );
          if (branch.id.isNotEmpty && branch.content.trim().isNotEmpty) {
            items.add(branch);
          }
        }
      }
      items.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      return items;
    } catch (_) {
      return const [];
    }
  }

  Future<List<ArchivedDraftBranch>> addBranches(
    String chapterId,
    List<ArchivedDraftBranch> incoming,
  ) async {
    final validIncoming = [
      for (final b in incoming)
        if (b.content.trim().isNotEmpty) b,
    ];
    if (validIncoming.isEmpty) {
      return loadForChapter(chapterId);
    }

    final existing = await loadForChapter(chapterId);
    final seenContents = <String>{};
    final merged = <ArchivedDraftBranch>[];

    // Newest incoming items win deduplication by trimmed content.
    final sortedIncoming = List<ArchivedDraftBranch>.of(validIncoming)
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));

    for (final b in [...sortedIncoming, ...existing]) {
      final key = b.content.trim();
      if (seenContents.add(key)) {
        merged.add(b);
      }
    }

    merged.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final capped = merged.length > maxBranchesPerChapter
        ? merged.sublist(0, maxBranchesPerChapter)
        : merged;

    await _saveList(chapterId, capped);
    return capped;
  }

  Future<List<ArchivedDraftBranch>> deleteBranch(
    String chapterId,
    String branchId,
  ) async {
    final existing = await loadForChapter(chapterId);
    final updated = [
      for (final b in existing)
        if (b.id != branchId) b,
    ];
    if (updated.isEmpty) {
      await clearChapter(chapterId);
      return const [];
    }
    await _saveList(chapterId, updated);
    return updated;
  }

  Future<void> clearChapter(String chapterId) async {
    try {
      await _blobStore.delete(BlobKinds.draftBranches, chapterId);
    } catch (_) {}
  }

  Future<void> _saveList(
    String chapterId,
    List<ArchivedDraftBranch> items,
  ) async {
    final encoded = jsonEncode([for (final b in items) b.toJson()]);
    await _blobStore.saveText(BlobKinds.draftBranches, chapterId, encoded);
  }
}

final draftBranchStoreProvider = Provider<DraftBranchStore>(
  (ref) => DraftBranchStore(ref.watch(blobStoreProvider)),
);
