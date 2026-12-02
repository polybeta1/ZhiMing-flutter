import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/writing/zhuque_detector_service.dart';
import 'zhuque_captcha_dialog.dart';

typedef ZhuqueCaptchaRunner =
    Future<ZhuqueCaptchaResult?> Function(BuildContext context);

enum _SegmentFilter { all, aiRisk, highAi }

/// 弹出腾讯朱雀 AI 检测与逐段结果面板。
Future<void> showZhuqueDetectSheet(
  BuildContext context, {
  required String chapterId,
  required String chapterTitle,
  required String fullText,
  String? selectedText,
  bool isReadOnly = false,
  bool hasActiveProvider = true,
  ValueChanged<ZhuqueSegmentLabel>? onLocateSegment,
  ValueChanged<ZhuqueSegmentLabel>? onDeAiSegment,
  ZhuqueDetectorService? detectorService,
  ZhuqueCaptchaRunner? captchaRunner,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => ZhuqueDetectSheet(
      chapterId: chapterId,
      chapterTitle: chapterTitle,
      fullText: fullText,
      selectedText: selectedText,
      isReadOnly: isReadOnly,
      hasActiveProvider: hasActiveProvider,
      onLocateSegment: onLocateSegment,
      onDeAiSegment: onDeAiSegment,
      detectorService: detectorService,
      captchaRunner: captchaRunner,
    ),
  );
}

/// 腾讯朱雀第三方 AI 检测交互面板：
/// - 校验 ≥ 350 字最低长度、展示今日剩余免费额度、缓存上次章节检测结果（正文变更标黄提示过期）
/// - 手动完成 `TencentCaptcha` 弹窗后自动完成 WS 提交与等待分析
/// - 按整章/选区切换，展示 AI 浓度总览、三类特征占比条与逐段风险卡片（支持定位与一键去 AI 味）
class ZhuqueDetectSheet extends StatefulWidget {
  const ZhuqueDetectSheet({
    super.key,
    required this.chapterId,
    required this.chapterTitle,
    required this.fullText,
    this.selectedText,
    this.isReadOnly = false,
    this.hasActiveProvider = true,
    this.onLocateSegment,
    this.onDeAiSegment,
    this.detectorService,
    this.captchaRunner,
  });

  final String chapterId;
  final String chapterTitle;
  final String fullText;
  final String? selectedText;
  final bool isReadOnly;
  final bool hasActiveProvider;
  final ValueChanged<ZhuqueSegmentLabel>? onLocateSegment;
  final ValueChanged<ZhuqueSegmentLabel>? onDeAiSegment;
  final ZhuqueDetectorService? detectorService;
  final ZhuqueCaptchaRunner? captchaRunner;

  @override
  State<ZhuqueDetectSheet> createState() => _ZhuqueDetectSheetState();
}

class _ZhuqueDetectSheetState extends State<ZhuqueDetectSheet> {
  bool _useSelection = false;
  bool _running = false;
  String? _statusText;
  String? _errorText;
  int? _remainingUses;
  String? _fp;
  ZhuqueDetectionResult? _result;
  bool _isStale = false;
  _SegmentFilter _filter = _SegmentFilter.all;
  final Set<int> _expandedOrders = <int>{};

  bool get _hasSelection =>
      widget.selectedText != null && widget.selectedText!.trim().isNotEmpty;

  String get _targetText =>
      (_useSelection && _hasSelection) ? widget.selectedText! : widget.fullText;

  int get _targetUnits => ZhuqueDetectorService.countTextUnits(_targetText);

  @override
  void initState() {
    super.initState();
    unawaited(_loadLocalState());
  }

  Future<void> _loadLocalState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final fp = await ZhuqueLocalStore.getOrCreateFp(prefs);
      final remaining = ZhuqueLocalStore.loadTodayRemainingUses(prefs);
      final currentHash = ZhuqueLocalStore.contentFingerprint(widget.fullText);
      final cached = ZhuqueLocalStore.loadChapterResult(
        prefs,
        chapterId: widget.chapterId,
        currentTextHash: currentHash,
      );
      if (!mounted) return;
      setState(() {
        _fp = fp;
        _remainingUses = remaining;
        if (cached != null) {
          _result = cached.result;
          _isStale = cached.isStale;
        }
      });
    } catch (_) {
      // SharedPreferences 未初始化时保持默认状态
    }
  }

  Future<void> _startDetect() async {
    if (_running) return;
    final text = _targetText;
    final units = ZhuqueDetectorService.countTextUnits(text);
    if (units < ZhuqueDetectorService.minTextUnits) {
      setState(() {
        _errorText =
            '腾讯朱雀检测要求文本长度至少 ${ZhuqueDetectorService.minTextUnits} 字（当前 $units 字）';
      });
      return;
    }

    setState(() {
      _running = true;
      _errorText = null;
      _statusText = '正在连接朱雀检测服务…';
    });

    try {
      final prefs = await SharedPreferences.getInstance();
      final fp = _fp ?? await ZhuqueLocalStore.getOrCreateFp(prefs);
      _fp = fp;

      final service = widget.detectorService ?? ZhuqueDetectorService();
      final runCaptcha =
          widget.captchaRunner ??
          (BuildContext ctx) =>
              showZhuqueCaptchaDialog(ctx, textToCopyForFallback: text);

      final res = await service.detect(
        text: text,
        fp: fp,
        requestCaptcha: () {
          if (!mounted) {
            return Future<ZhuqueCaptchaResult?>.value(null);
          }
          return runCaptcha(context);
        },
        onProgress: (ev) {
          if (!mounted) return;
          setState(() {
            if (ev.message != null && ev.message!.isNotEmpty) {
              _statusText = ev.message;
            }
            if (ev.availableUses != null) {
              _remainingUses = ev.availableUses;
            }
          });
        },
      );

      final updatedUses = res.availableUses ?? _remainingUses;
      if (updatedUses != null) {
        await ZhuqueLocalStore.saveTodayRemainingUses(prefs, updatedUses);
      }

      if (!_useSelection) {
        await ZhuqueLocalStore.saveChapterResult(
          prefs,
          chapterId: widget.chapterId,
          textHash: ZhuqueLocalStore.contentFingerprint(widget.fullText),
          result: res,
        );
      }

      if (!mounted) return;
      setState(() {
        _result = res;
        _isStale = false;
        _remainingUses = updatedUses;
        _statusText = null;
        _errorText = null;
        _filter = _SegmentFilter.all;
      });
    } on ZhuqueException catch (e) {
      if (e.code == ZhuqueErrorCode.quotaExceeded) {
        try {
          final prefs = await SharedPreferences.getInstance();
          await ZhuqueLocalStore.saveTodayRemainingUses(prefs, 0);
        } catch (_) {}
      }
      if (!mounted) return;
      setState(() {
        _statusText = null;
        if (e.code == ZhuqueErrorCode.quotaExceeded) {
          _remainingUses = 0;
        }
        _errorText = e.code == ZhuqueErrorCode.captchaCancelled
            ? '您已取消人机验证，本次未提交检测'
            : e.message;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusText = null;
        _errorText = '朱雀检测失败：$e';
      });
    } finally {
      if (mounted) {
        setState(() => _running = false);
      }
    }
  }

  Color _riskColor(int label, ColorScheme cs) => switch (label) {
    1 => cs.error,
    2 => Colors.amber.shade700,
    _ => Colors.green.shade600,
  };

  Color _overallColor(int aiPercent, ColorScheme cs) {
    if (aiPercent >= 70) return cs.error;
    if (aiPercent >= 40) return Colors.amber.shade700;
    return Colors.green.shade600;
  }

  List<ZhuqueSegmentLabel> _filteredSegments(ZhuqueDetectionResult res) {
    return switch (_filter) {
      _SegmentFilter.all => res.segments,
      _SegmentFilter.aiRisk => res.riskSegments,
      _SegmentFilter.highAi => res.highAiSegments,
    };
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sheetHeight = math.min(
      MediaQuery.sizeOf(context).height * 0.88,
      780.0,
    );
    final res = _result;

    return SizedBox(
      height: sheetHeight,
      child: Column(
        children: [
          _buildHeader(cs),
          const Divider(height: 1),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              children: [
                _buildControlCard(cs),
                if (res != null) ...[
                  const SizedBox(height: 12),
                  if (_isStale) _buildStaleBanner(cs),
                  _buildOverviewCard(cs, res),
                  const SizedBox(height: 14),
                  _buildSegmentSection(cs, res),
                ],
                const SizedBox(height: 16),
                Text(
                  '检测结果来自腾讯朱雀 AI 检测（matrix.tencent.com），仅供参考，不作为唯一判定依据。',
                  style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHeader(ColorScheme cs) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 8, 10),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: cs.primaryContainer.withValues(alpha: 0.7),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              Icons.radar_rounded,
              size: 20,
              color: cs.onPrimaryContainer,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  '朱雀 AI 检测',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  widget.chapterTitle,
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          if (_remainingUses != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              decoration: BoxDecoration(
                color: _remainingUses == 0
                    ? cs.errorContainer.withValues(alpha: 0.7)
                    : cs.secondaryContainer.withValues(alpha: 0.7),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '今日剩余 $_remainingUses 次',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: _remainingUses == 0
                      ? cs.onErrorContainer
                      : cs.onSecondaryContainer,
                ),
              ),
            ),
          IconButton(
            tooltip: '关闭',
            icon: const Icon(Icons.close, size: 20),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  Widget _buildControlCard(ColorScheme cs) {
    final units = _targetUnits;
    final fullUnits = ZhuqueDetectorService.countTextUnits(widget.fullText);
    final selUnits = _hasSelection
        ? ZhuqueDetectorService.countTextUnits(widget.selectedText!)
        : 0;
    final canSubmit = !_running && units >= ZhuqueDetectorService.minTextUnits;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.35),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant.withValues(alpha: 0.45)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_hasSelection) ...[
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<bool>(
                segments: [
                  ButtonSegment<bool>(
                    value: false,
                    label: Text('整章正文 ($fullUnits字)'),
                  ),
                  ButtonSegment<bool>(
                    value: true,
                    label: Text('当前选区 ($selUnits字)'),
                  ),
                ],
                selected: <bool>{_useSelection},
                onSelectionChanged: _running
                    ? null
                    : (s) => setState(() {
                        _useSelection = s.first;
                        _errorText = null;
                      }),
              ),
            ),
            const SizedBox(height: 10),
          ],
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            alignment: WrapAlignment.spaceBetween,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: units < ZhuqueDetectorService.minTextUnits
                      ? cs.errorContainer.withValues(alpha: 0.55)
                      : cs.surface,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: units < ZhuqueDetectorService.minTextUnits
                        ? cs.error.withValues(alpha: 0.5)
                        : cs.outlineVariant.withValues(alpha: 0.4),
                  ),
                ),
                child: Text(
                  '待检 $units 字 · 需 ≥ ${ZhuqueDetectorService.minTextUnits} 字',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: units < ZhuqueDetectorService.minTextUnits
                        ? cs.error
                        : cs.onSurface,
                  ),
                ),
              ),
              FilledButton.icon(
                onPressed: canSubmit ? _startDetect : null,
                icon: _running
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.play_arrow_rounded, size: 18),
                label: Text(
                  _running
                      ? '检测中…'
                      : (_result != null ? '重新检测' : '开始检测（需手动验证）'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '文本将发送至腾讯朱雀官方服务检测，提交前需您手动完成人机验证码。',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          if (_statusText != null && _running) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: cs.primaryContainer.withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _statusText!,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onPrimaryContainer,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (_errorText != null) ...[
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: cs.errorContainer.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.error_outline, size: 16, color: cs.error),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      _errorText!,
                      style: TextStyle(fontSize: 12.5, color: cs.error),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildStaleBanner(ColorScheme cs) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.amber.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: Colors.amber.withValues(alpha: 0.45)),
      ),
      child: const Row(
        children: [
          Icon(Icons.info_outline_rounded, size: 16, color: Colors.amber),
          SizedBox(width: 8),
          Expanded(
            child: Text(
              '正文较上次检测已有修改，当前展示为缓存结果；点击「重新检测」可刷新报告。',
              style: TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOverviewCard(ColorScheme cs, ZhuqueDetectionResult res) {
    final scoreColor = _overallColor(res.aiPercent, cs);
    final humanPct = (res.humanRatio * 100).round().clamp(0, 100);
    final suspectPct = (res.suspectedAiRatio * 100).round().clamp(0, 100);
    final aiPct = (res.aiRatio * 100).round().clamp(0, 100);

    final humanFlex = math.max(0, (res.humanRatio * 1000).round());
    final suspectFlex = math.max(0, (res.suspectedAiRatio * 1000).round());
    final aiFlex = math.max(0, (res.aiRatio * 1000).round());
    final hasAnyFlex = (humanFlex + suspectFlex + aiFlex) > 0;

    final hh = res.detectedAt.hour.toString().padLeft(2, '0');
    final mm = res.detectedAt.minute.toString().padLeft(2, '0');

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scoreColor.withValues(alpha: 0.4)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '${res.aiPercent}%',
                style: TextStyle(
                  fontSize: 30,
                  fontWeight: FontWeight.w800,
                  color: scoreColor,
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: scoreColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  res.riskTag,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: scoreColor,
                  ),
                ),
              ),
              Text(
                '嗅探到 AI 浓度 · ${res.verdictTitle}',
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            '检测时间 $hh:$mm · 共 ${res.analyzedUnits} 字 · 切分 ${res.segments.length} 个片段',
            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
          ),
          const SizedBox(height: 12),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: SizedBox(
              height: 10,
              child: hasAnyFlex
                  ? Row(
                      children: [
                        if (humanFlex > 0)
                          Flexible(
                            flex: humanFlex,
                            child: Container(color: Colors.green.shade500),
                          ),
                        if (suspectFlex > 0)
                          Flexible(
                            flex: suspectFlex,
                            child: Container(color: Colors.amber.shade600),
                          ),
                        if (aiFlex > 0)
                          Flexible(
                            flex: aiFlex,
                            child: Container(color: cs.error),
                          ),
                      ],
                    )
                  : Container(color: cs.surfaceContainerHighest),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              _LegendDot(
                color: Colors.green.shade500,
                label: '人工特征 $humanPct%',
              ),
              _LegendDot(
                color: Colors.amber.shade600,
                label: '疑似AI $suspectPct%',
              ),
              _LegendDot(color: cs.error, label: 'AI特征 $aiPct%'),
            ],
          ),
          if (res.contentType != 0) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.orange.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                '提示：诗歌等特殊体裁拼接内容可能影响结果准确性，请谨慎参考。',
                style: TextStyle(fontSize: 11.5, color: Colors.orange),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSegmentSection(ColorScheme cs, ZhuqueDetectionResult res) {
    final visible = _filteredSegments(res);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '片段解析',
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            ChoiceChip(
              label: Text('全部 (${res.segments.length})'),
              selected: _filter == _SegmentFilter.all,
              onSelected: (_) => setState(() => _filter = _SegmentFilter.all),
            ),
            ChoiceChip(
              label: Text('AI风险 (${res.riskSegments.length})'),
              selected: _filter == _SegmentFilter.aiRisk,
              onSelected: (_) =>
                  setState(() => _filter = _SegmentFilter.aiRisk),
            ),
            ChoiceChip(
              label: Text('高危AI (${res.highAiSegments.length})'),
              selected: _filter == _SegmentFilter.highAi,
              onSelected: (_) =>
                  setState(() => _filter = _SegmentFilter.highAi),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (visible.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Center(
              child: Text(
                '当前筛选条件下暂无片段',
                style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
              ),
            ),
          )
        else
          for (final seg in visible) _buildSegmentCard(cs, seg),
      ],
    );
  }

  Widget _buildSegmentCard(ColorScheme cs, ZhuqueSegmentLabel seg) {
    final color = _riskColor(seg.label, cs);
    final expanded = _expandedOrders.contains(seg.order);
    final needFold = seg.text.length > 240;
    final displayText = (needFold && !expanded)
        ? '${seg.text.substring(0, 240)}…'
        : seg.text;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                '#${seg.order}',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurfaceVariant,
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  seg.labelText,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: color,
                  ),
                ),
              ),
              Text(
                'AIGC ${(seg.conf * 100).toStringAsFixed(1)}%',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: color,
                ),
              ),
              Text(
                '${seg.text.length} 字',
                style: TextStyle(fontSize: 11.5, color: cs.onSurfaceVariant),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SelectableText(
            displayText,
            style: const TextStyle(fontSize: 13, height: 1.55),
          ),
          if (needFold)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                style: const ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  padding: WidgetStatePropertyAll(
                    EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  ),
                ),
                onPressed: () {
                  setState(() {
                    if (expanded) {
                      _expandedOrders.remove(seg.order);
                    } else {
                      _expandedOrders.add(seg.order);
                    }
                  });
                },
                child: Text(expanded ? '收起全文' : '展开全部'),
              ),
            ),
          if (widget.onLocateSegment != null ||
              (seg.isAiRisk &&
                  !widget.isReadOnly &&
                  widget.hasActiveProvider &&
                  widget.onDeAiSegment != null)) ...[
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (widget.onLocateSegment != null && !_isStale)
                  TextButton.icon(
                    style: const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () {
                      Navigator.of(context).pop();
                      widget.onLocateSegment!(seg);
                    },
                    icon: const Icon(Icons.my_location_rounded, size: 16),
                    label: const Text('定位到正文'),
                  ),
                if (seg.isAiRisk &&
                    !widget.isReadOnly &&
                    widget.hasActiveProvider &&
                    widget.onDeAiSegment != null)
                  FilledButton.tonalIcon(
                    style: const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                    ),
                    onPressed: () {
                      Navigator.of(context).pop();
                      widget.onDeAiSegment!(seg);
                    },
                    icon: const Icon(Icons.auto_fix_high_rounded, size: 16),
                    label: const Text('一键去AI味'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _LegendDot extends StatelessWidget {
  const _LegendDot({required this.color, required this.label});

  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(label, style: const TextStyle(fontSize: 12)),
      ],
    );
  }
}
