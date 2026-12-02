import 'dart:convert';
import 'dart:math' as math;

import '../../core/llm/llm_json_parser.dart';
import '../../core/llm/llm_types.dart';
import '../../core/prompts/prompt_limits.dart';
import '../../core/storage/blob_store.dart';
import '../creation/creation_session_engine.dart';
import '../models/novel_domain.dart';
import '../source/novel_local_indexer.dart';
import 'assistant_patch.dart';
import 'assistant_search.dart';
import 'context_builder.dart';

/// 写作助手单次本地工具调用描述
class AssistantToolCall {
  const AssistantToolCall({required this.tool, this.args = const {}});

  final String tool;
  final Map<String, dynamic> args;
}

/// 写作助手统一本地工具协议（`zm-tool`，向下兼容 `zm-search`）
abstract final class AssistantToolProtocol {
  static const String systemInstruction = '''【本地工具箱协议（按需查阅，本地零延迟执行）】
当前上下文仅展示目录索引与近期摘要。当你需要核对完整卷纲、某几章细纲/原文、关联原作内容、全量角色/世界观/人物关系/伏笔台账或故事时间线，**切勿凭空猜测**，请只输出一个 ```zm-tool JSON 代码块（单轮最多 4 个调用），系统会立刻在本地查取完整资料并返回给你：
```zm-tool
{"calls": [
  {"tool": "read_volume_outline", "args": {"volume": "第一卷", "include_chapters": true, "include_scene_cards": true}},
  {"tool": "read_chapter", "args": {"source": "novel", "chapter": "12", "mode": "full", "offset": 0, "limit": 6000}}
]}
```
可用工具与参数：
1. `read_volume_outline`: 读取指定卷或全部卷（`volume`: "卷名"/"第N卷"/"all"；`include_chapters`: bool；`include_scene_cards`: bool）的完整卷纲、情绪走势、冲突阶梯、信息差与章节细纲；
2. `read_chapter`: 读取章节（`source`: "novel"本作 或 "reference"关联原作；`chapter`: 章号如 "12"、范围如 "248-250" 或章题；`mode`: "full"全文 / "outline"细纲与摘要 / "tail"末尾；长章可用 `offset` 与 `limit` 分页）；
3. `read_bible`: 全量查阅设定台账（`section`: "characters"|"world"|"relations"|"foreshadows"|"timeline"|"source_profile"；`filter`: 可选关键词或 "open"/"resolved"）；
4. `search_text`: 全文检索原文证据（`queries`: ["关键词1", "关键词2"]；`scope`: "all"|"novel"|"reference"；`max_hits`: 1~6；`radius`: 100~600）。
注意：若输出 `zm-tool` 调用本轮请不要编造答案，等待工具结果返回后再正式回复；若当前信息已足够则直接作答。''';

  static final RegExp _toolFenceRe = RegExp(
    r'```zm-tool\s*([\s\S]*?)```',
    caseSensitive: false,
  );
  static final RegExp _searchFenceRe = RegExp(
    r'```zm-search\s*([\s\S]*?)```',
    caseSensitive: false,
  );

  /// 提取 `zm-tool` 工具调用；若未命中 `zm-tool` 则自动兼容旧 `zm-search` 块。
  static List<AssistantToolCall> extractCalls(String raw) {
    final m = _toolFenceRe.firstMatch(raw);
    if (m != null) {
      final jsonPart = m.group(1)?.trim() ?? '';
      final decoded = LLMJSONParser.decodeObject(jsonPart, (map) => map);
      if (decoded != null) {
        final out = <AssistantToolCall>[];
        final callsRaw = decoded['calls'];
        if (callsRaw is List) {
          for (final item in callsRaw) {
            final parsed = _parseSingleCall(item);
            if (parsed != null) out.add(parsed);
            if (out.length >= 4) break;
          }
          if (out.isNotEmpty) return out;
        }
        final single = _parseSingleCall(decoded);
        if (single != null) return [single];
      }
    }

    final legacyQueries = AssistantSearchProtocol.extractQueries(raw);
    if (legacyQueries.isNotEmpty) {
      return [
        AssistantToolCall(
          tool: 'search_text',
          args: {'queries': legacyQueries, 'scope': 'all'},
        ),
      ];
    }
    return const [];
  }

  static AssistantToolCall? _parseSingleCall(dynamic item) {
    if (item is! Map) return null;
    final tool = (item['tool'] ?? item['name'])?.toString().trim() ?? '';
    if (tool.isEmpty) return null;
    final argsRaw = item['args'];
    final args = <String, dynamic>{};
    if (argsRaw is Map) {
      argsRaw.forEach((k, v) => args[k.toString()] = v);
    } else {
      item.forEach((k, v) {
        final key = k.toString();
        if (key != 'tool' && key != 'name') args[key] = v;
      });
    }
    return AssistantToolCall(tool: tool, args: args);
  }

  /// 剥离所有 `zm-tool` 与 `zm-search` 围栏代码块
  static String stripToolBlocks(String raw) => raw
      .replaceAll(_toolFenceRe, '')
      .replaceAll(_searchFenceRe, '')
      .trim();
}

/// 工具批执行回执
class AssistantToolRunResult {
  const AssistantToolRunResult({
    required this.output,
    required this.traceLabels,
    required this.elapsedMs,
  });

  final String output;
  final List<String> traceLabels;
  final int elapsedMs;
}

/// 写作助手本地工具执行器（回合级缓存索引，避免同一轮多工具重复构建索引）
class AssistantToolExecutor {
  AssistantToolExecutor({
    required this.bundle,
    required this.blobStore,
    this.resolveSourceContext,
    this.maxTotalOutputChars = 18000,
  });

  final NovelBundle bundle;
  final BlobStore blobStore;
  final Future<String?> Function(NovelBundle bundle)? resolveSourceContext;
  final int maxTotalOutputChars;

  NovelLocalIndexer? _novelIndexer;
  NovelLocalIndexer? _sourceIndexer;
  bool _loadedSource = false;

  NovelLocalIndexer _getNovelIndexer() {
    if (_novelIndexer != null) return _novelIndexer!;
    final chapters = <IndexedChapter>[];
    var idx = 1;
    for (final ch in bundle.allChaptersInOrder) {
      chapters.add(
        IndexedChapter(
          chapterNo: idx++,
          title: '${ch.volumeName} · ${ch.chapter.title}',
          body: ch.chapter.content,
        ),
      );
    }
    _novelIndexer = NovelLocalIndexer.fromChapters(chapters);
    return _novelIndexer!;
  }

  Future<NovelLocalIndexer?> _getSourceIndexer() async {
    if (_loadedSource) return _sourceIndexer;
    _loadedSource = true;
    final srcId = bundle.novel.sourceProfileId;
    if (srcId == null || srcId.isEmpty) return null;
    final raw = await blobStore.loadText(BlobKinds.continuation, srcId);
    if (raw == null || raw.trim().isEmpty) return null;
    _sourceIndexer = NovelLocalIndexer.fromRawText(raw);
    return _sourceIndexer;
  }

  Future<AssistantToolRunResult> execute(List<AssistantToolCall> calls) async {
    final sw = Stopwatch()..start();
    final traces = <String>[];
    final out = StringBuffer();

    for (final call in calls.take(4)) {
      final res = await _runSingle(call);
      if (res.trace.isNotEmpty) traces.add(res.trace);
      if (out.isNotEmpty) out.writeln('\n');
      out.write(res.text);
      if (out.length >= maxTotalOutputChars) break;
    }

    sw.stop();
    var rendered = out.toString().trim();
    if (rendered.length > maxTotalOutputChars) {
      rendered =
          '${rendered.substring(0, maxTotalOutputChars)}\n\n……（本轮返回总字数已达上限 $maxTotalOutputChars 字，如需剩余部分请缩小范围或分页传 offset 继续查询）';
    }
    return AssistantToolRunResult(
      output: rendered,
      traceLabels: traces,
      elapsedMs: sw.elapsedMilliseconds,
    );
  }

  Future<({String trace, String text})> _runSingle(
    AssistantToolCall call,
  ) async {
    switch (call.tool.trim()) {
      case 'read_volume_outline':
        return _readVolumeOutline(call.args);
      case 'read_chapter':
        return _readChapter(call.args);
      case 'read_bible':
        return _readBible(call.args);
      case 'search_text':
        return _searchText(call.args);
      default:
        return (
          trace: '未知工具(${call.tool})',
          text: '【工具错误】不支持的工具名「${call.tool}」。可用工具：read_volume_outline / read_chapter / read_bible / search_text。',
        );
    }
  }

  ({String trace, String text}) _readVolumeOutline(Map<String, dynamic> args) {
    if (bundle.volumes.isEmpty) {
      return (trace: '查阅卷纲（空）', text: '【卷纲查询】当前作品尚未创建任何卷。');
    }
    final volQuery = (args['volume'] ?? '').toString().trim();
    final includeChapters = args['include_chapters'] != false;
    final includeSceneCards = args['include_scene_cards'] != false;

    if (volQuery.isEmpty || volQuery.toLowerCase() == 'all' || volQuery == '全部') {
      final manyVols = bundle.volumes.length > 6;
      final buf = StringBuffer('【全书各卷完整卷纲（共 ${bundle.volumes.length} 卷）】');
      for (final v in bundle.volumes) {
        buf.writeln('\n\n=== 第${v.volume.sortOrder}卷：${v.volume.name}（${v.chapters.length} 章）===');
        _appendVolumeDetails(
          buf,
          v,
          outlineCap: manyVols ? 1200 : null,
        );
        if (includeChapters && v.chapters.isNotEmpty) {
          buf.writeln('章节清单：');
          for (var i = 0; i < v.chapters.length; i++) {
            final c = v.chapters[i];
            final preview = (c.chapter.detailedOutline ?? '').trim();
            final capped = preview.length > 120
                ? '${preview.substring(0, 120)}…'
                : preview;
            buf.writeln(
              '  ${i + 1}. ${c.chapter.title}${c.chapter.isOriginal ? ' [原作]' : ''}${capped.isEmpty ? '' : '：$capped'}',
            );
          }
        }
      }
      return (trace: '查阅全部卷纲（${bundle.volumes.length}卷）', text: buf.toString());
    }

    final target = AssistantPatch.matchVolume(volQuery, bundle);
    if (target == null) {
      final names = bundle.volumes.map((v) => v.volume.name).join('、');
      return (
        trace: '查阅卷纲失败($volQuery)',
        text: '【卷纲查询】未找到匹配「$volQuery」的卷。现有卷：$names',
      );
    }

    final globalPos = bundle.globalIndexMap();
    final buf = StringBuffer(
      '【第${target.volume.sortOrder}卷完整卷纲：${target.volume.name}（共 ${target.chapters.length} 章）】',
    );
    buf.writeln();
    _appendVolumeDetails(buf, target);

    if (includeChapters) {
      if (target.chapters.isEmpty) {
        buf.writeln('\n（本卷暂无章节）');
      } else {
        buf.writeln('\n【本卷章节细纲与场景卡】');
        for (final ch in target.chapters) {
          final gIdx = globalPos[ch.chapter.id] ?? ch.chapter.sortOrder;
          final tags = <String>[
            if (ch.chapter.isOriginal) '原作',
            '${ch.chapter.wordCount}字',
          ];
          buf.writeln('\n--- 第$gIdx章《${ch.chapter.title}》（${tags.join(' · ')}）---');
          final dOutline = ch.chapter.detailedOutline?.trim() ?? '';
          buf.writeln(dOutline.isEmpty ? '细纲：（未填写）' : '细纲：$dOutline');
          if (includeSceneCards && ch.sceneCards.isNotEmpty) {
            buf.writeln('场景卡：\n${ContextBuilder.renderSceneCards(ch.sceneCards)}');
          }
          if (ch.summary != null && ch.summary!.summaryText.trim().isNotEmpty) {
            buf.writeln('摘要：${ch.summary!.summaryText.trim()}');
          }
        }
      }
    }

    return (
      trace: '读取《${target.volume.name}》完整卷纲',
      text: buf.toString(),
    );
  }

  void _appendVolumeDetails(
    StringBuffer buf,
    VolumeBundle v, {
    int? outlineCap,
  }) {
    var outline = v.volume.outline?.trim() ?? '';
    if (outline.isEmpty) {
      buf.writeln('卷纲：（尚未填写）');
    } else {
      if (outlineCap != null && outline.length > outlineCap) {
        outline = '${outline.substring(0, outlineCap)}…（已截断，指定单卷可看完整版）';
      }
      buf.writeln('卷纲：\n$outline');
    }
    if (v.emotionArc.isNotEmpty) {
      buf.writeln('情绪走向：${v.emotionArc.join(' → ')}');
    }
    if (v.conflictLadder.isNotEmpty) {
      buf.writeln('冲突阶梯：');
      for (final rung in v.conflictLadder) {
        final tp = (rung.turningPoint ?? '').trim();
        buf.writeln(
          '  L${rung.level} 阻力：${rung.obstacle}${tp.isEmpty ? '' : '（转折：$tp）'}',
        );
      }
    }
    final gap = v.infoGap;
    if (gap != null && !gap.isEmpty) {
      buf.writeln('信息差：起点=${gap.start}；终点=${gap.end}');
    }
  }

  Future<({String trace, String text})> _readChapter(
    Map<String, dynamic> args,
  ) async {
    final source = (args['source'] ?? 'novel').toString().trim().toLowerCase();
    final query = (args['chapter'] ?? '').toString().trim();
    final mode = (args['mode'] ?? 'full').toString().trim().toLowerCase();
    final offset = math.max(0, (args['offset'] as num?)?.toInt() ?? 0);
    final rawLimit = (args['limit'] as num?)?.toInt();
    final limit = (rawLimit ?? (mode == 'tail' ? 2500 : 6000)).clamp(500, 12000);

    if (query.isEmpty) {
      return (trace: '读章参数缺失', text: '【读章错误】请提供 chapter 参数（章号、范围如 248-250 或章题）。');
    }

    if (source == 'reference' || source == 'source' || source == '原作') {
      final indexer = await _getSourceIndexer();
      if (indexer == null || indexer.chapters.isEmpty) {
        return (
          trace: '读取原作章节（未关联）',
          text: '【原作读章】当前作品未关联原作原文全文。',
        );
      }
      final targets = _resolveReferenceChapters(indexer, query);
      if (targets.isEmpty) {
        return (
          trace: '未找到原作章节($query)',
          text:
              '【原作读章】未找到匹配「$query」的原作章节（原作共 ${indexer.chapters.length} 章）。',
        );
      }
      final buf = StringBuffer();
      for (final ch in targets) {
        if (buf.isNotEmpty) buf.writeln('\n');
        buf.writeln('【原作 第${ch.chapterNo}章 ${ch.title}（共 ${ch.body.length} 字）】');
        buf.writeln(_sliceText(ch.body, mode: mode, offset: offset, limit: limit));
      }
      final label = targets.length == 1
          ? '读取原作第${targets.first.chapterNo}章'
          : '读取原作${targets.first.chapterNo}-${targets.last.chapterNo}章';
      return (trace: label, text: buf.toString());
    }

    final targets = _resolveNovelChapters(query);
    if (targets.isEmpty) {
      return (
        trace: '未找到本作章节($query)',
        text:
            '【本作读章】未找到匹配「$query」的章节（本作共 ${bundle.allChaptersInOrder.length} 章）。',
      );
    }

    final positions = bundle.globalIndexMap();
    final buf = StringBuffer();
    for (final ch in targets) {
      if (buf.isNotEmpty) buf.writeln('\n');
      final gIdx = positions[ch.chapter.id] ?? ch.chapter.sortOrder;
      buf.writeln(
        '【本作 第$gIdx章《${ch.chapter.title}》（${ch.volumeName} · ${ch.chapter.wordCount} 字${ch.chapter.isOriginal ? ' · 原作' : ''}）】',
      );
      if (mode == 'outline') {
        final co = ch.chapter.detailedOutline?.trim() ?? '';
        buf.writeln(co.isEmpty ? '细纲：（未填写）' : '细纲：\n$co');
        if (ch.sceneCards.isNotEmpty) {
          buf.writeln('场景卡：\n${ContextBuilder.renderSceneCards(ch.sceneCards)}');
        }
        if (ch.summary != null && ch.summary!.summaryText.trim().isNotEmpty) {
          buf.writeln('摘要：${ch.summary!.summaryText.trim()}');
        }
        if (ch.keyFacts.isNotEmpty) {
          buf.writeln('关键事实：${ch.keyFacts.join('；')}');
        }
      } else {
        final content = ch.chapter.content;
        if (content.trim().isEmpty) {
          buf.writeln('（本章尚无正文）');
        } else {
          buf.writeln(
            _sliceText(content, mode: mode, offset: offset, limit: limit),
          );
        }
      }
    }

    final firstNo = positions[targets.first.chapter.id] ?? 1;
    final lastNo = positions[targets.last.chapter.id] ?? firstNo;
    final modeTag = mode == 'outline'
        ? '细纲'
        : mode == 'tail'
        ? '末尾'
        : '原文';
    final trace = targets.length == 1
        ? '读取第$firstNo章《${targets.first.chapter.title}》$modeTag'
        : '读取第$firstNo-$lastNo章$modeTag';
    return (trace: trace, text: buf.toString());
  }

  static String _sliceText(
    String text, {
    required String mode,
    required int offset,
    required int limit,
  }) {
    final total = text.length;
    if (mode == 'tail') {
      final start = math.max(0, total - limit);
      final body = text.substring(start, total);
      return start > 0
          ? '……$body\n（已显示末尾 $start-$total / 共 $total 字）'
          : body;
    }
    if (offset >= total) {
      return '（offset=$offset 已超过总字数 $total）';
    }
    final end = math.min(total, offset + limit);
    final body = text.substring(offset, end);
    if (offset > 0 || end < total) {
      return '$body\n（已显示 $offset-$end / 共 $total 字；如需续读请传 offset: $end）';
    }
    return body;
  }

  static (int start, int end)? _parseRange(String query) {
    final m = RegExp(
      r'^(?:第\s*)?(\d+)\s*(?:章)?\s*[-~到至]\s*(?:第\s*)?(\d+)\s*(?:章)?$',
    ).firstMatch(query.trim());
    if (m == null) return null;
    final a = int.tryParse(m.group(1)!);
    final b = int.tryParse(m.group(2)!);
    if (a == null || b == null) return null;
    final lo = math.min(a, b);
    final hi = math.min(math.max(a, b), lo + 2); // 单次最多连续读 3 章
    return (lo, hi);
  }

  static int? _parseSingleChapterNo(String query) {
    final m = RegExp(r'^(?:第\s*)?(\d+)\s*(?:章)?$').firstMatch(query.trim());
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  List<ChapterBundle> _resolveNovelChapters(String query) {
    final all = bundle.allChaptersInOrder;
    if (all.isEmpty) return const [];
    final range = _parseRange(query);
    if (range != null) {
      return [
        for (var n = range.$1; n <= range.$2; n++)
          if (n >= 1 && n <= all.length) all[n - 1],
      ];
    }
    final singleNo = _parseSingleChapterNo(query);
    if (singleNo != null && singleNo >= 1 && singleNo <= all.length) {
      return [all[singleNo - 1]];
    }
    final matched = AssistantPatch.matchChapter(query, bundle);
    return matched == null ? const [] : [matched];
  }

  List<IndexedChapter> _resolveReferenceChapters(
    NovelLocalIndexer indexer,
    String query,
  ) {
    final all = indexer.chapters;
    final range = _parseRange(query);
    if (range != null) {
      return all
          .where((c) => c.chapterNo >= range.$1 && c.chapterNo <= range.$2)
          .take(3)
          .toList();
    }
    final singleNo = _parseSingleChapterNo(query);
    if (singleNo != null) {
      final hit = all.where((c) => c.chapterNo == singleNo).firstOrNull;
      if (hit != null) return [hit];
    }
    final norm = CreationSessionEngine.stripNameDecoration(query);
    for (final c in all) {
      if (CreationSessionEngine.stripNameDecoration(c.title).contains(norm)) {
        return [c];
      }
    }
    return const [];
  }

  Future<({String trace, String text})> _readBible(
    Map<String, dynamic> args,
  ) async {
    final section = (args['section'] ?? '').toString().trim().toLowerCase();
    final filter = (args['filter'] ?? '').toString().trim();
    final filterLower = filter.toLowerCase();

    switch (section) {
      case 'characters':
      case 'character':
      case '角色':
        final list = bundle.characters.where((c) {
          if (filter.isEmpty) return true;
          final aliases = decodeStringList(c.aliasesJson).join(' ');
          return c.name.contains(filter) ||
              aliases.contains(filter) ||
              (c.personality ?? '').contains(filter) ||
              (c.background ?? '').contains(filter);
        }).toList();
        if (list.isEmpty) {
          return (
            trace: '查阅角色档案（0条）',
            text: '【角色全量档案】未找到匹配「$filter」的角色（全书共 ${bundle.characters.length} 位）。',
          );
        }
        final buf = StringBuffer('【角色全量档案（命中 ${list.length}/${bundle.characters.length} 位）】');
        for (final c in list) {
          final aliases = decodeStringList(c.aliasesJson);
          buf.writeln(
            '\n◆ ${c.name}${aliases.isEmpty ? '' : '（${aliases.join('/')}）'}${c.isSceneRelevant ? '' : ' [当前非活跃]'}',
          );
          if ((c.role ?? '').isNotEmpty) buf.writeln('  定位：${c.role}');
          if ((c.appearance ?? '').isNotEmpty) buf.writeln('  外貌：${c.appearance}');
          if ((c.personality ?? '').isNotEmpty) buf.writeln('  性格：${c.personality}');
          if ((c.background ?? '').isNotEmpty) buf.writeln('  背景：${c.background}');
          if ((c.currentGoal ?? '').isNotEmpty) buf.writeln('  目标：${c.currentGoal}');
          if ((c.currentLocation ?? '').isNotEmpty) {
            buf.writeln('  位置：${c.currentLocation}');
          }
          if ((c.physicalState ?? '').isNotEmpty) {
            buf.writeln('  身体：${c.physicalState}');
          }
          if ((c.mentalState ?? '').isNotEmpty) {
            buf.writeln('  心理：${c.mentalState}');
          }
          if ((c.lastSeenChapterTitle ?? '').isNotEmpty) {
            buf.writeln('  最近出场：${c.lastSeenChapterTitle}');
          }
        }
        return (trace: '查阅全量角色(${list.length})', text: buf.toString());

      case 'world':
      case 'worldbuilding':
      case '世界观':
        final list = bundle.worldEntries.where((w) {
          if (filter.isEmpty) return true;
          return w.category.contains(filter) ||
              w.name.contains(filter) ||
              w.content.contains(filter);
        }).toList();
        if (list.isEmpty) {
          return (
            trace: '查阅世界观（0条）',
            text: '【世界观全量条目】未找到匹配「$filter」的条目（全书共 ${bundle.worldEntries.length} 条）。',
          );
        }
        final buf = StringBuffer('【世界观全量条目（命中 ${list.length}/${bundle.worldEntries.length} 条）】');
        for (final w in list) {
          buf.writeln('\n- [${w.category}] ${w.name}：${w.content}');
        }
        return (trace: '查阅全部世界观(${list.length})', text: buf.toString());

      case 'relations':
      case 'relationship':
      case '人物关系':
        final nameById = {for (final c in bundle.characters) c.id: c.name};
        final list = bundle.relations.where((r) {
          if (filter.isEmpty) return true;
          final a = nameById[r.sourceCharacterId] ?? '';
          final b = nameById[r.targetCharacterId] ?? '';
          return a.contains(filter) ||
              b.contains(filter) ||
              r.label.contains(filter) ||
              r.relationType.contains(filter) ||
              r.description.contains(filter);
        }).toList();
        if (list.isEmpty) {
          return (
            trace: '查阅人物关系（0条）',
            text: '【完整人物关系网】暂无匹配「$filter」的关系记录（共 ${bundle.relations.length} 条）。',
          );
        }
        final buf = StringBuffer('【完整人物关系网（命中 ${list.length} 条）】');
        for (final r in list) {
          final a = nameById[r.sourceCharacterId] ?? r.sourceCharacterId;
          final b = nameById[r.targetCharacterId] ?? r.targetCharacterId;
          final evo = RelationEvolutionPoint.decodeList(r.evolutionJson);
          final desc = r.description.trim().isEmpty ? '' : '（${r.description.trim()}）';
          buf.writeln(
            '\n- $a ↔ $b［${r.relationType}·${r.line}·强度${r.strength}·${r.status}］：${r.label}$desc',
          );
          for (final pt in evo) {
            buf.writeln('    ↳ ${pt.chapterLabel}：${pt.state}');
          }
        }
        return (trace: '查阅人物关系网(${list.length})', text: buf.toString());

      case 'foreshadows':
      case 'foreshadow':
      case '伏笔':
        final list = bundle.foreshadowings.where((f) {
          if (filter.isEmpty) return true;
          if (filterLower == 'open' || filter == '未回收') {
            return f.status == 'open';
          }
          if (filterLower == 'resolved' || filter == '已回收') {
            return f.status == 'resolved';
          }
          if (filterLower == 'abandoned' || filter == '已放弃') {
            return f.status == 'abandoned';
          }
          return f.title.contains(filter) ||
              (f.detail ?? '').contains(filter) ||
              (f.plannedResolve ?? '').contains(filter);
        }).toList();
        if (list.isEmpty) {
          return (
            trace: '查阅伏笔台账（0条）',
            text: '【伏笔台账】暂无匹配「$filter」的伏笔记录（全书共 ${bundle.foreshadowings.length} 条）。',
          );
        }
        final buf = StringBuffer('【伏笔台账（共 ${list.length} 条）】');
        for (final f in list) {
          final statusLabel = switch (f.status) {
            'resolved' => '已回收',
            'abandoned' => '已弃置',
            _ => '未回收',
          };
          final planted = (f.plantedVolumeIndex != null || f.plantedChapterOrder != null)
              ? '第${f.plantedVolumeIndex ?? '?'}卷第${f.plantedChapterOrder ?? '?'}章埋设'
              : '未标注埋设章';
          buf.writeln('\n- [$statusLabel｜$planted] ${f.title}');
          if ((f.detail ?? '').trim().isNotEmpty) {
            buf.writeln('  详情：${f.detail!.trim()}');
          }
          if ((f.plannedResolve ?? '').trim().isNotEmpty) {
            buf.writeln('  计划回收：${f.plannedResolve!.trim()}');
          }
          if (f.suggestedResolved) {
            buf.writeln('  提示：摘要检测疑似已回收，待作者确认');
          }
          if (f.resolvedChapterOrder != null || (f.payoffDetail ?? '').isNotEmpty) {
            buf.writeln(
              '  回收记录：${f.resolvedChapterOrder != null ? '第${f.resolvedChapterOrder}章 ' : ''}${f.payoffDetail ?? ''}',
            );
          }
        }
        return (trace: '查阅伏笔台账(${list.length})', text: buf.toString());

      case 'timeline':
      case '时间线':
        final sorted = [...bundle.timelineEvents]
          ..sort((a, b) {
            final c = (a.chapterOrder ?? 0).compareTo(b.chapterOrder ?? 0);
            return c != 0 ? c : a.sortOrder.compareTo(b.sortOrder);
          });
        final list = sorted.where((e) {
          if (filter.isEmpty) return true;
          return e.title.contains(filter) ||
              e.summary.contains(filter) ||
              (e.inWorldTime ?? '').contains(filter);
        }).toList();
        if (list.isEmpty) {
          return (
            trace: '查阅时间线（0条）',
            text: '【故事时间线】暂无匹配「$filter」的时间线事件（共 ${bundle.timelineEvents.length} 条）。',
          );
        }
        final buf = StringBuffer('【故事时间线（共 ${list.length} 条）】');
        for (final e in list) {
          final chTag = e.chapterRange ??
              (e.chapterOrder != null ? '第${e.chapterOrder}章' : '未定章');
          final timeTag = (e.inWorldTime ?? '').isNotEmpty ? ' | ${e.inWorldTime}' : '';
          buf.writeln('\n- [$chTag$timeTag｜${e.importance}] ${e.title}：${e.summary}');
        }
        return (trace: '查阅故事时间线(${list.length})', text: buf.toString());

      case 'source_profile':
      case 'source':
      case '原作档案':
        final srcCtx = await resolveSourceContext?.call(bundle);
        if (srcCtx == null || srcCtx.trim().isEmpty) {
          return (trace: '查阅原作档案（未关联）', text: '【关联原作档案】当前作品未关联原作档案或原作档案未扫描完成。');
        }
        return (trace: '查阅关联原作档案', text: '【关联原作档案】\n${srcCtx.trim()}');

      default:
        return (
          trace: '未知设定分区($section)',
          text: '【设定查询错误】不支持的 section「$section」。可用值：characters / world / relations / foreshadows / timeline / source_profile。',
        );
    }
  }

  Future<({String trace, String text})> _searchText(
    Map<String, dynamic> args,
  ) async {
    final queriesRaw = args['queries'];
    final queries = <String>[];
    if (queriesRaw is List) {
      for (final q in queriesRaw) {
        final s = q.toString().trim();
        if (s.isNotEmpty && !queries.contains(s)) queries.add(s);
        if (queries.length >= 4) break;
      }
    } else if (args['query'] != null) {
      final s = args['query'].toString().trim();
      if (s.isNotEmpty) queries.add(s);
    }
    if (queries.isEmpty) {
      return (trace: '全文检索参数为空', text: '【全文检索】请提供 queries 数组。');
    }

    final scope = (args['scope'] ?? 'all').toString().trim().toLowerCase();
    final maxHits = ((args['max_hits'] as num?)?.toInt() ?? 3).clamp(1, 6);
    final radius = ((args['radius'] as num?)?.toInt() ?? 260).clamp(100, 600);

    final useNovel = scope != 'reference' && scope != 'source';
    final useRef = scope != 'novel';

    final novelIndexer = useNovel ? _getNovelIndexer() : null;
    final srcIndexer = useRef ? await _getSourceIndexer() : null;

    final out = StringBuffer();
    for (final q in queries) {
      out.writeln('■ 关键词「$q」：');
      final earliest = math.max(1, maxHits ~/ 3);
      final latest = math.max(1, maxHits - earliest);
      final novelHits = novelIndexer == null
          ? const <GrepEvidence>[]
          : _grepExpanded(
              novelIndexer,
              q,
              earliest: earliest,
              latest: latest,
              radius: radius,
            );
      final srcHits = srcIndexer == null
          ? const <GrepEvidence>[]
          : _grepExpanded(
              srcIndexer,
              q,
              earliest: earliest,
              latest: latest,
              radius: radius,
            );
      if (novelHits.isEmpty && srcHits.isEmpty) {
        out.writeln('  （未检出精确匹配）');
      } else {
        for (final h in novelHits) {
          out.writeln('  [本作] ${h.format()}');
        }
        for (final h in srcHits) {
          out.writeln('  [原作] ${h.format()}');
        }
      }
    }
    return (
      trace: '检索「${queries.join('、')}」',
      text: out.toString().trim(),
    );
  }

  static List<GrepEvidence> _grepExpanded(
    NovelLocalIndexer indexer,
    String query, {
    required int earliest,
    required int latest,
    required int radius,
  }) {
    final first = indexer.grep(
      query,
      maxHits: earliest,
      fromEnd: false,
      radiusBefore: radius,
      radiusAfter: radius,
    );
    final last = indexer.grep(
      query,
      maxHits: latest,
      fromEnd: true,
      radiusBefore: radius,
      radiusAfter: radius,
    );
    final seen = <int>{};
    final merged = <GrepEvidence>[];
    for (final item in [...first, ...last]) {
      if (seen.add(item.chapterNo)) merged.add(item);
    }
    return merged;
  }
}

/// 助手多轮对话与工具轮次的消息装配器（严格遵守 Append-Only + 双断点 KV Prefix Cache）：
/// 1. `messages[0]` 永远放置静态规范 + `zm-tool` + `zm-patch` 协议 + 作品静态目录/基座（`cacheControl: true`）；
///    切换只读/可改设定时完全不改动 `messages[0]`，确保 0 缓存穿透；
/// 2. 历史 `user` 消息通过 `sentDynamicPrefixByMsgId` 重放当初发送时的精确文本，保证历史前缀字节级不变；
/// 3. 仅最新一条 `user` 消息在指纹变化时注入精简权限/动态状态头；
/// 4. 历史超过 1 轮时在倒数第 2 条稳定消息追加第二缓存断点；工具循环中将工具结果消息标为新断点。
abstract final class AssistantPromptAssembler {
  static String fingerprintFor(String dynamicState, AssistantAccessMode mode) =>
      '${mode.name}|${dynamicState.hashCode}|${dynamicState.length}';

  static ({
    List<LLMMessage> messages,
    String newDynamicFingerprint,
    String? currentMsgId,
    String? currentDynamicPrefix,
  })
  buildMessages({
    required String systemBase,
    required String rwProtocol,
    String? r18Text,
    String? providerExtra,
    required String staticPrefix,
    required List<({String id, String role, String content})> history,
    required String dynamicState,
    required AssistantAccessMode accessMode,
    required Map<String, String> sentDynamicPrefixByMsgId,
    String? lastSentDynamicFingerprint,
  }) {
    final systemParts = <String>[
      if (systemBase.trim().isNotEmpty) systemBase.trim(),
      AssistantToolProtocol.systemInstruction,
      if (rwProtocol.trim().isNotEmpty) rwProtocol.trim(),
      if (r18Text != null && r18Text.trim().isNotEmpty) r18Text.trim(),
      if (providerExtra != null && providerExtra.trim().isNotEmpty)
        providerExtra.trim(),
      if (staticPrefix.trim().isNotEmpty)
        '【当前作品档案】\n${staticPrefix.trim()}',
    ];

    final msgs = <LLMMessage>[
      LLMMessage(
        role: LLMRole.system,
        content: systemParts.join('\n\n'),
        cacheControl: true,
      ),
    ];

    final lastUserIdx = history.lastIndexWhere((m) => m.role == 'user');
    final newFp = fingerprintFor(dynamicState, accessMode);
    final fpChanged = lastSentDynamicFingerprint != newFp;

    String? currentMsgId;
    String? currentDynamicPrefix;

    for (var i = 0; i < history.length; i++) {
      final m = history[i];
      var content = m.content.length > PromptLimits.historyMessageCap
          ? m.content.substring(0, PromptLimits.historyMessageCap)
          : m.content;

      if (m.role == 'user') {
        if (i < lastUserIdx) {
          // 历史消息严格重放当初发送时的精确前缀，保障 KV 前缀字节级一致
          final savedPrefix = sentDynamicPrefixByMsgId[m.id];
          if (savedPrefix != null && savedPrefix.isNotEmpty) {
            content = '$savedPrefix\n\n$content';
          }
        } else if (i == lastUserIdx) {
          currentMsgId = m.id;
          if (fpChanged) {
            final modeLine = accessMode == AssistantAccessMode.readWrite
                ? '【当前权限】读写模式（仅在作者明确要求修改设定或卷章结构时才可在回复末尾输出 zm-patch；纯咨询严禁输出补丁）'
                : '【当前权限】只读模式（严禁输出 zm-patch 代码块）';
            final prefixParts = <String>[
              modeLine,
              if (dynamicState.trim().isNotEmpty)
                '【实时作品动态状态】\n${dynamicState.trim()}',
            ];
            currentDynamicPrefix = prefixParts.join('\n\n');
            content = '$currentDynamicPrefix\n\n$content';
          } else {
            currentDynamicPrefix = '';
          }
        }
      }

      msgs.add(
        LLMMessage(
          role: m.role == 'user' ? LLMRole.user : LLMRole.assistant,
          content: content,
        ),
      );
    }

    // 若有多轮历史，则在稳定历史尾部（最新 user 之前的最后一条消息）设置第二缓存断点
    if (msgs.length >= 4) {
      final anchorIdx = msgs.length - 2;
      msgs[anchorIdx] = LLMMessage(
        role: msgs[anchorIdx].role,
        content: msgs[anchorIdx].content,
        cacheControl: true,
      );
    }

    return (
      messages: msgs,
      newDynamicFingerprint: newFp,
      currentMsgId: currentMsgId,
      currentDynamicPrefix: currentDynamicPrefix,
    );
  }

  /// 工具循环追加一轮：清理非 system 的旧断点，将最新工具回执设为第二断点，保持整条前缀可缓存。
  static List<LLMMessage> appendToolRound(
    List<LLMMessage> activeMsgs, {
    required String assistantToolCallText,
    required String toolEvidenceText,
  }) {
    final next = <LLMMessage>[
      for (var i = 0; i < activeMsgs.length; i++)
        i == 0
            ? activeMsgs[i]
            : LLMMessage(
                role: activeMsgs[i].role,
                content: activeMsgs[i].content,
                cacheControl: false,
              ),
      LLMMessage(role: LLMRole.assistant, content: assistantToolCallText),
      LLMMessage(
        role: LLMRole.user,
        content:
            '【本地工具查询结果】\n$toolEvidenceText\n\n请基于以上真实资料回答用户问题；如仍缺关键信息可再发一轮 zm-tool，否则请直接给出最终回答。',
        cacheControl: true,
      ),
    ];
    return next;
  }

  static String encodeStableHistoryNote(List<String> traces) =>
      traces.isEmpty ? '' : jsonEncode(traces);
}
