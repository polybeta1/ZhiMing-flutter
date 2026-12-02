import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart' show Value;
import 'package:uuid/uuid.dart';

import '../../core/database/app_database.dart';
import '../creation/creation_session_engine.dart';
import '../models/novel_domain.dart';

enum AssistantAccessMode {
  readOnly('只读'),
  readWrite('读写');

  const AssistantAccessMode(this.label);
  final String label;
}

class PatchCharUpdate {
  const PatchCharUpdate({required this.find, required this.setFields});
  final String find;
  final Map<String, String> setFields;
}

class PatchCharAdd {
  const PatchCharAdd({
    required this.name,
    this.aliases = const [],
    this.appearance,
    this.personality,
    this.background,
    this.currentGoal,
    this.currentLocation,
    this.physicalState,
    this.mentalState,
  });

  final String name;
  final List<String> aliases;
  final String? appearance;
  final String? personality;
  final String? background;
  final String? currentGoal;
  final String? currentLocation;
  final String? physicalState;
  final String? mentalState;
}

class PatchWorldUpsert {
  const PatchWorldUpsert({
    this.category,
    required this.name,
    required this.content,
  });

  final String? category;
  final String name;
  final String content;
}

class PatchNameRename {
  const PatchNameRename({required this.find, required this.to});
  final String find;
  final String to;
}

class PatchSceneCardDto {
  const PatchSceneCardDto({this.index, this.goal, this.obstacle, this.hook});
  final int? index;
  final String? goal;
  final String? obstacle;
  final String? hook;

  SceneCard? get asCard {
    final g = (goal ?? '').trim();
    final o = (obstacle ?? '').trim();
    final h = (hook ?? '').trim();
    if (g.isEmpty && o.isEmpty && h.isEmpty) return null;
    return SceneCard(goal: g, obstacle: o, hook: h);
  }
}

class PatchSceneCardsOp {
  const PatchSceneCardsOp({
    required this.chapter,
    this.replace = const [],
    this.update = const [],
    this.add = const [],
    this.remove = const [],
  });

  final String chapter;
  final List<PatchSceneCardDto> replace;
  final List<PatchSceneCardDto> update;
  final List<PatchSceneCardDto> add;
  final List<int> remove;
}

class PatchNovelUpdates {
  const PatchNovelUpdates({this.synopsis, this.perspective, this.styleGuide});
  final String? synopsis;
  final String? perspective;
  final String? styleGuide;
}

class PatchChapterSpec {
  const PatchChapterSpec({
    required this.title,
    this.detailedOutline,
    this.sceneCards = const [],
  });

  final String title;
  final String? detailedOutline;
  final List<SceneCard> sceneCards;
}

class PatchVolumeAdd {
  const PatchVolumeAdd({
    required this.name,
    this.outline,
    this.emotionArc = const [],
    this.conflictLadder = const [],
    this.infoGap,
    this.chapters = const [],
  });

  final String name;
  final String? outline;
  final List<String> emotionArc;
  final List<ConflictRung> conflictLadder;
  final InfoGap? infoGap;
  final List<PatchChapterSpec> chapters;
}

class PatchVolumeUpdate {
  const PatchVolumeUpdate({
    required this.find,
    this.name,
    this.outline,
    this.emotionArc,
    this.conflictLadder,
    this.infoGap,
  });

  final String find;
  final String? name;
  final String? outline;
  final List<String>? emotionArc;
  final List<ConflictRung>? conflictLadder;
  final InfoGap? infoGap;
}

class PatchChapterAdd {
  const PatchChapterAdd({
    required this.volume,
    required this.title,
    this.detailedOutline,
    this.sceneCards = const [],
  });

  final String volume;
  final String title;
  final String? detailedOutline;
  final List<SceneCard> sceneCards;
}

class PatchChapterUpdate {
  const PatchChapterUpdate({
    required this.find,
    this.title,
    this.detailedOutline,
    this.sceneCards,
  });

  final String find;
  final String? title;
  final String? detailedOutline;
  final List<SceneCard>? sceneCards;
}

class PatchForeshadowUpsert {
  const PatchForeshadowUpsert({
    required this.title,
    this.detail,
    this.status,
    this.plantedVolumeIndex,
    this.plantedChapterOrder,
    this.plannedResolve,
    this.resolvedChapterOrder,
    this.payoffDetail,
  });

  final String title;
  final String? detail;
  final String? status;
  final int? plantedVolumeIndex;
  final int? plantedChapterOrder;
  final String? plannedResolve;
  final int? resolvedChapterOrder;
  final String? payoffDetail;
}

class PatchRelationUpsert {
  const PatchRelationUpsert({
    required this.source,
    required this.target,
    this.relationType,
    this.label,
    this.description,
    this.strength,
    this.line,
    this.status,
    this.evolutionNote,
    this.evolutionChapterLabel,
  });

  final String source;
  final String target;
  final String? relationType;
  final String? label;
  final String? description;
  final int? strength;
  final String? line;
  final String? status;
  final String? evolutionNote;
  final String? evolutionChapterLabel;
}

class PatchTimelineAdd {
  const PatchTimelineAdd({
    required this.title,
    this.summary = '',
    this.chapterOrder,
    this.chapterRange,
    this.inWorldTime,
    this.importance,
  });

  final String title;
  final String summary;
  final int? chapterOrder;
  final String? chapterRange;
  final String? inWorldTime;
  final String? importance;
}

/// 逐项确认卡条目（支持勾选与展开详情）
class AssistantPatchPreviewItem {
  const AssistantPatchPreviewItem({
    required this.id,
    required this.title,
    this.detail,
    this.isWarning = false,
  });

  final String id;
  final String title;
  final String? detail;
  final bool isWarning;
}

/// 写作助手 `zm-patch` v2 补丁协议：提取、逐项预览描述、局部勾选与事务安全落库。
class AssistantPatch {
  const AssistantPatch({
    this.summary,
    this.characterUpdates = const [],
    this.characterAdds = const [],
    this.worldUpserts = const [],
    this.novelUpdates,
    this.volumeRenames = const [],
    this.chapterRenames = const [],
    this.sceneCards = const [],
    this.volumeAdds = const [],
    this.volumeUpdates = const [],
    this.chapterAdds = const [],
    this.chapterUpdates = const [],
    this.foreshadowUpserts = const [],
    this.relationUpserts = const [],
    this.timelineAdds = const [],
  });

  final String? summary;
  final List<PatchCharUpdate> characterUpdates;
  final List<PatchCharAdd> characterAdds;
  final List<PatchWorldUpsert> worldUpserts;
  final PatchNovelUpdates? novelUpdates;
  final List<PatchNameRename> volumeRenames;
  final List<PatchNameRename> chapterRenames;
  final List<PatchSceneCardsOp> sceneCards;
  final List<PatchVolumeAdd> volumeAdds;
  final List<PatchVolumeUpdate> volumeUpdates;
  final List<PatchChapterAdd> chapterAdds;
  final List<PatchChapterUpdate> chapterUpdates;
  final List<PatchForeshadowUpsert> foreshadowUpserts;
  final List<PatchRelationUpsert> relationUpserts;
  final List<PatchTimelineAdd> timelineAdds;

  bool get isEmpty =>
      characterUpdates.isEmpty &&
      characterAdds.isEmpty &&
      worldUpserts.isEmpty &&
      novelUpdates == null &&
      volumeRenames.isEmpty &&
      chapterRenames.isEmpty &&
      sceneCards.isEmpty &&
      volumeAdds.isEmpty &&
      volumeUpdates.isEmpty &&
      chapterAdds.isEmpty &&
      chapterUpdates.isEmpty &&
      foreshadowUpserts.isEmpty &&
      relationUpserts.isEmpty &&
      timelineAdds.isEmpty;

  static ({AssistantPatch? patch, String cleanedText}) extract(String text) {
    final fenceRe = RegExp(r'```[^\n]*\n([\s\S]*?)```');
    for (final m in fenceRe.allMatches(text)) {
      final payload = m.group(1) ?? '';
      final patch = _decode(payload);
      if (patch != null && !patch.isEmpty) {
        final cleaned = text.replaceRange(m.start, m.end, '').trim();
        return (patch: patch, cleanedText: cleaned);
      }
    }
    final firstBrace = text.indexOf('{');
    final lastBrace = text.lastIndexOf('}');
    if (firstBrace != -1 && lastBrace > firstBrace) {
      final raw = text.substring(firstBrace, lastBrace + 1);
      final patch = _decode(raw);
      if (patch != null && !patch.isEmpty) {
        final cleaned = text.replaceRange(firstBrace, lastBrace + 1, '').trim();
        return (patch: patch, cleanedText: cleaned);
      }
    }
    return (patch: null, cleanedText: text);
  }

  static List<SceneCard> _parseSceneCardList(dynamic raw) {
    if (raw is! List) return const [];
    return raw.map(SceneCard.fromJson).where((c) => !c.isEmpty).toList();
  }

  static List<ConflictRung> _parseConflictLadder(dynamic raw) {
    if (raw is! List) return const [];
    return [
      for (var i = 0; i < raw.length; i++)
        ConflictRung.fromJson(raw[i], fallbackLevel: i + 1),
    ];
  }

  static AssistantPatch? _decode(String source) {
    dynamic raw;
    try {
      raw = jsonDecode(source.trim());
    } catch (_) {
      return null;
    }
    if (raw is! Map<String, dynamic>) return null;

    final charUpdates = <PatchCharUpdate>[];
    if (raw['character_updates'] is List) {
      for (final item in raw['character_updates'] as List) {
        if (item is Map && item['find'] is String && item['set'] is Map) {
          final map = <String, String>{};
          (item['set'] as Map).forEach(
            (k, v) => map[k.toString()] = v.toString(),
          );
          charUpdates.add(
            PatchCharUpdate(find: item['find'] as String, setFields: map),
          );
        }
      }
    }

    final charAdds = <PatchCharAdd>[];
    if (raw['character_adds'] is List) {
      for (final item in raw['character_adds'] as List) {
        if (item is Map && item['name'] is String) {
          final aliases = item['aliases'] is List
              ? (item['aliases'] as List).map((e) => e.toString()).toList()
              : <String>[];
          charAdds.add(
            PatchCharAdd(
              name: item['name'] as String,
              aliases: aliases,
              appearance: item['appearance']?.toString(),
              personality: item['personality']?.toString(),
              background: item['background']?.toString(),
              currentGoal: (item['currentGoal'] ?? item['current_goal'])
                  ?.toString(),
              currentLocation:
                  (item['currentLocation'] ?? item['current_location'])
                      ?.toString(),
              physicalState: (item['physicalState'] ?? item['physical_state'])
                  ?.toString(),
              mentalState: (item['mentalState'] ?? item['mental_state'])
                  ?.toString(),
            ),
          );
        }
      }
    }

    final worlds = <PatchWorldUpsert>[];
    if (raw['world_upserts'] is List) {
      for (final item in raw['world_upserts'] as List) {
        if (item is Map && item['name'] is String) {
          worlds.add(
            PatchWorldUpsert(
              category: item['category']?.toString(),
              name: item['name'] as String,
              content: item['content']?.toString() ?? '',
            ),
          );
        }
      }
    }

    PatchNovelUpdates? novelUpd;
    if (raw['novel_updates'] is Map) {
      final m = raw['novel_updates'] as Map;
      final syn = m['synopsis']?.toString();
      final per = m['perspective']?.toString();
      final sg = (m['styleGuide'] ?? m['style_guide'])?.toString();
      if ((syn ?? '').trim().isNotEmpty ||
          (per ?? '').trim().isNotEmpty ||
          (sg ?? '').trim().isNotEmpty) {
        novelUpd = PatchNovelUpdates(
          synopsis: syn,
          perspective: per,
          styleGuide: sg,
        );
      }
    }

    List<PatchNameRename> parseRenames(dynamic list) {
      if (list is! List) return const [];
      return [
        for (final item in list)
          if (item is Map && item['find'] is String && item['to'] is String)
            PatchNameRename(
              find: item['find'] as String,
              to: item['to'] as String,
            ),
      ];
    }

    PatchSceneCardDto parseCardDto(dynamic item) {
      if (item is! Map) return const PatchSceneCardDto();
      return PatchSceneCardDto(
        index: (item['index'] as num?)?.toInt(),
        goal: item['goal']?.toString(),
        obstacle: item['obstacle']?.toString(),
        hook: item['hook']?.toString(),
      );
    }

    final sceneOps = <PatchSceneCardsOp>[];
    if (raw['scene_cards'] is List) {
      for (final item in raw['scene_cards'] as List) {
        if (item is Map && item['chapter'] is String) {
          sceneOps.add(
            PatchSceneCardsOp(
              chapter: item['chapter'] as String,
              replace: item['replace'] is List
                  ? (item['replace'] as List).map(parseCardDto).toList()
                  : const [],
              update: item['update'] is List
                  ? (item['update'] as List).map(parseCardDto).toList()
                  : const [],
              add: item['add'] is List
                  ? (item['add'] as List).map(parseCardDto).toList()
                  : const [],
              remove: item['remove'] is List
                  ? (item['remove'] as List)
                        .map((e) => (e as num?)?.toInt())
                        .whereType<int>()
                        .toList()
                  : const [],
            ),
          );
        }
      }
    }

    final volumeAdds = <PatchVolumeAdd>[];
    if (raw['volume_adds'] is List) {
      for (final item in raw['volume_adds'] as List) {
        if (item is! Map || item['name'] is! String) continue;
        final name = (item['name'] as String).trim();
        if (name.isEmpty) continue;
        final arcRaw = item['emotion_arc'] ?? item['emotionArc'];
        final ladderRaw = item['conflict_ladder'] ?? item['conflictLadder'];
        final gapRaw = item['info_gap'] ?? item['infoGap'];
        final chSpecs = <PatchChapterSpec>[];
        if (item['chapters'] is List) {
          for (final ch in item['chapters'] as List) {
            if (ch is String && ch.trim().isNotEmpty) {
              chSpecs.add(PatchChapterSpec(title: ch.trim()));
            } else if (ch is Map && ch['title'] is String) {
              chSpecs.add(
                PatchChapterSpec(
                  title: (ch['title'] as String).trim(),
                  detailedOutline:
                      (ch['detailed_outline'] ?? ch['detailedOutline'])
                          ?.toString(),
                  sceneCards: _parseSceneCardList(
                    ch['scene_cards'] ?? ch['sceneCards'],
                  ),
                ),
              );
            }
          }
        }
        volumeAdds.add(
          PatchVolumeAdd(
            name: name,
            outline: item['outline']?.toString(),
            emotionArc: arcRaw is List
                ? arcRaw
                      .map((e) => e.toString().trim())
                      .where((e) => e.isNotEmpty)
                      .toList()
                : const [],
            conflictLadder: _parseConflictLadder(ladderRaw),
            infoGap: gapRaw != null ? InfoGap.fromJson(gapRaw) : null,
            chapters: chSpecs,
          ),
        );
      }
    }

    final volumeUpdates = <PatchVolumeUpdate>[];
    if (raw['volume_updates'] is List) {
      for (final item in raw['volume_updates'] as List) {
        if (item is! Map || item['find'] is! String) continue;
        final arcRaw = item['emotion_arc'] ?? item['emotionArc'];
        final ladderRaw = item['conflict_ladder'] ?? item['conflictLadder'];
        final gapRaw = item['info_gap'] ?? item['infoGap'];
        volumeUpdates.add(
          PatchVolumeUpdate(
            find: item['find'] as String,
            name: item['name']?.toString(),
            outline: item['outline']?.toString(),
            emotionArc: arcRaw is List
                ? arcRaw
                      .map((e) => e.toString().trim())
                      .where((e) => e.isNotEmpty)
                      .toList()
                : null,
            conflictLadder: ladderRaw is List
                ? _parseConflictLadder(ladderRaw)
                : null,
            infoGap: gapRaw != null ? InfoGap.fromJson(gapRaw) : null,
          ),
        );
      }
    }

    final chapterAdds = <PatchChapterAdd>[];
    if (raw['chapter_adds'] is List) {
      for (final item in raw['chapter_adds'] as List) {
        if (item is! Map) continue;
        final volume = (item['volume'] ?? '').toString().trim();
        final title = (item['title'] ?? '').toString().trim();
        if (volume.isEmpty || title.isEmpty) continue;
        chapterAdds.add(
          PatchChapterAdd(
            volume: volume,
            title: title,
            detailedOutline:
                (item['detailed_outline'] ?? item['detailedOutline'])
                    ?.toString(),
            sceneCards: _parseSceneCardList(
              item['scene_cards'] ?? item['sceneCards'],
            ),
          ),
        );
      }
    }

    final chapterUpdates = <PatchChapterUpdate>[];
    if (raw['chapter_updates'] is List) {
      for (final item in raw['chapter_updates'] as List) {
        if (item is! Map || item['find'] is! String) continue;
        final cardsRaw = item['scene_cards'] ?? item['sceneCards'];
        chapterUpdates.add(
          PatchChapterUpdate(
            find: item['find'] as String,
            title: item['title']?.toString(),
            detailedOutline:
                (item['detailed_outline'] ?? item['detailedOutline'])
                    ?.toString(),
            sceneCards: cardsRaw is List ? _parseSceneCardList(cardsRaw) : null,
          ),
        );
      }
    }

    final foreshadowUpserts = <PatchForeshadowUpsert>[];
    if (raw['foreshadow_upserts'] is List) {
      for (final item in raw['foreshadow_upserts'] as List) {
        if (item is! Map || item['title'] is! String) continue;
        final title = (item['title'] as String).trim();
        if (title.isEmpty) continue;
        foreshadowUpserts.add(
          PatchForeshadowUpsert(
            title: title,
            detail: item['detail']?.toString(),
            status: item['status']?.toString(),
            plantedVolumeIndex:
                ((item['planted_volume'] ?? item['plantedVolumeIndex']) as num?)
                    ?.toInt(),
            plantedChapterOrder:
                ((item['planted_chapter'] ?? item['plantedChapterOrder'])
                        as num?)
                    ?.toInt(),
            plannedResolve: (item['planned_resolve'] ?? item['plannedResolve'])
                ?.toString(),
            resolvedChapterOrder:
                ((item['resolved_chapter'] ?? item['resolvedChapterOrder'])
                        as num?)
                    ?.toInt(),
            payoffDetail: (item['payoff_detail'] ?? item['payoffDetail'])
                ?.toString(),
          ),
        );
      }
    }

    final relationUpserts = <PatchRelationUpsert>[];
    if (raw['relation_upserts'] is List) {
      for (final item in raw['relation_upserts'] as List) {
        if (item is! Map) continue;
        final src = (item['source'] ?? '').toString().trim();
        final tgt = (item['target'] ?? '').toString().trim();
        if (src.isEmpty || tgt.isEmpty) continue;
        relationUpserts.add(
          PatchRelationUpsert(
            source: src,
            target: tgt,
            relationType: (item['relation_type'] ?? item['relationType'])
                ?.toString(),
            label: item['label']?.toString(),
            description: item['description']?.toString(),
            strength: (item['strength'] as num?)?.toInt(),
            line: item['line']?.toString(),
            status: item['status']?.toString(),
            evolutionNote: (item['evolution_note'] ?? item['evolutionNote'])
                ?.toString(),
            evolutionChapterLabel:
                (item['evolution_chapter'] ?? item['evolutionChapterLabel'])
                    ?.toString(),
          ),
        );
      }
    }

    final timelineAdds = <PatchTimelineAdd>[];
    if (raw['timeline_adds'] is List) {
      for (final item in raw['timeline_adds'] as List) {
        if (item is! Map || item['title'] is! String) continue;
        final title = (item['title'] as String).trim();
        if (title.isEmpty) continue;
        timelineAdds.add(
          PatchTimelineAdd(
            title: title,
            summary: item['summary']?.toString() ?? '',
            chapterOrder:
                ((item['chapter_order'] ?? item['chapterOrder']) as num?)
                    ?.toInt(),
            chapterRange: (item['chapter_range'] ?? item['chapterRange'])
                ?.toString(),
            inWorldTime: (item['in_world_time'] ?? item['inWorldTime'])
                ?.toString(),
            importance: item['importance']?.toString(),
          ),
        );
      }
    }

    return AssistantPatch(
      summary: raw['summary']?.toString(),
      characterUpdates: charUpdates,
      characterAdds: charAdds,
      worldUpserts: worlds,
      novelUpdates: novelUpd,
      volumeRenames: parseRenames(raw['volume_renames']),
      chapterRenames: parseRenames(raw['chapter_renames']),
      sceneCards: sceneOps,
      volumeAdds: volumeAdds,
      volumeUpdates: volumeUpdates,
      chapterAdds: chapterAdds,
      chapterUpdates: chapterUpdates,
      foreshadowUpserts: foreshadowUpserts,
      relationUpserts: relationUpserts,
      timelineAdds: timelineAdds,
    );
  }

  // ---- 目标匹配 ----

  static Character? matchCharacter(String query, NovelBundle bundle) {
    final kw = query.trim();
    if (kw.isEmpty) return null;
    for (final c in bundle.characters) {
      if (c.name == kw || decodeStringList(c.aliasesJson).contains(kw)) {
        return c;
      }
    }
    for (final c in bundle.characters) {
      if (c.name.contains(kw) || kw.contains(c.name)) return c;
    }
    return null;
  }

  static VolumeBundle? matchVolume(String query, NovelBundle bundle) {
    final kw = query.trim();
    if (kw.isEmpty) return null;
    for (final v in bundle.volumes) {
      if (v.volume.name == kw) return v;
    }
    final numMatch = RegExp(r'第\s*(\d+)\s*卷').firstMatch(kw);
    if (numMatch != null) {
      final order = int.tryParse(numMatch.group(1)!);
      for (final v in bundle.volumes) {
        if (v.volume.sortOrder == order) return v;
      }
    }
    for (final v in bundle.volumes) {
      if (v.volume.name.contains(kw) || kw.contains(v.volume.name)) return v;
    }
    return null;
  }

  static ChapterBundle? matchChapter(String query, NovelBundle bundle) {
    final kw = query.trim();
    if (kw.isEmpty) return null;
    List<ChapterBundle> candidates;
    var titleKey = kw;
    if (kw.contains('/')) {
      final idx = kw.indexOf('/');
      final volKey = kw.substring(0, idx).trim();
      titleKey = kw.substring(idx + 1).trim();
      candidates =
          matchVolume(volKey, bundle)?.chapters ?? bundle.allChaptersInOrder;
    } else {
      candidates = bundle.allChaptersInOrder;
    }
    for (final c in candidates) {
      if (c.chapter.title == titleKey) return c;
    }
    for (final c in candidates) {
      if (c.chapter.title.contains(titleKey) ||
          titleKey.contains(c.chapter.title)) {
        return c;
      }
    }
    return null;
  }

  /// 带 ID 与可展开详情的逐项预览清单（供确认卡勾选与展开预览）
  List<AssistantPatchPreviewItem> previewItems(NovelBundle bundle) {
    final items = <AssistantPatchPreviewItem>[];

    for (var i = 0; i < volumeAdds.length; i++) {
      final v = volumeAdds[i];
      final detailLines = <String>[
        if ((v.outline ?? '').trim().isNotEmpty) '卷纲：${v.outline!.trim()}',
        if (v.emotionArc.isNotEmpty) '情绪曲线：${v.emotionArc.join(' → ')}',
        if (v.chapters.isNotEmpty)
          '章节规划（${v.chapters.length} 章）：${v.chapters.map((c) => c.title).join('、')}',
      ];
      items.add(
        AssistantPatchPreviewItem(
          id: 'vol_add:$i',
          title: '新建卷「${v.name}」（含 ${v.chapters.length} 章）',
          detail: detailLines.isEmpty ? null : detailLines.join('\n'),
        ),
      );
    }

    for (var i = 0; i < volumeUpdates.length; i++) {
      final v = volumeUpdates[i];
      final target = matchVolume(v.find, bundle);
      if (target == null) {
        items.add(
          AssistantPatchPreviewItem(
            id: 'vol_upd:$i',
            title: '⚠️ 未找到卷「${v.find}」（将跳过）',
            isWarning: true,
          ),
        );
      } else {
        final parts = <String>[
          if ((v.name ?? '').trim().isNotEmpty) '改名→${v.name!.trim()}',
          if ((v.outline ?? '').trim().isNotEmpty) '卷纲',
          if (v.emotionArc != null) '情绪走势',
          if (v.conflictLadder != null) '冲突阶梯',
          if (v.infoGap != null) '信息差',
        ];
        items.add(
          AssistantPatchPreviewItem(
            id: 'vol_upd:$i',
            title: '更新卷「${target.volume.name}」：${parts.join('、')}',
            detail: (v.outline ?? '').trim().isEmpty ? null : v.outline!.trim(),
          ),
        );
      }
    }

    final pendingAddedVolNames = {
      for (final v in volumeAdds)
        CreationSessionEngine.stripNameDecoration(v.name),
    };
    for (var i = 0; i < chapterAdds.length; i++) {
      final c = chapterAdds[i];
      final volMatched =
          matchVolume(c.volume, bundle) != null ||
          pendingAddedVolNames.contains(
            CreationSessionEngine.stripNameDecoration(c.volume),
          );
      items.add(
        AssistantPatchPreviewItem(
          id: 'ch_add:$i',
          title: volMatched
              ? '在「${c.volume}」新增章《${c.title}》'
              : '⚠️ 未找到卷「${c.volume}」，无法新增《${c.title}》',
          detail: (c.detailedOutline ?? '').trim().isEmpty
              ? null
              : '细纲：${c.detailedOutline!.trim()}',
          isWarning: !volMatched,
        ),
      );
    }

    for (var i = 0; i < chapterUpdates.length; i++) {
      final c = chapterUpdates[i];
      final target = matchChapter(c.find, bundle);
      if (target == null) {
        items.add(
          AssistantPatchPreviewItem(
            id: 'ch_upd:$i',
            title: '⚠️ 未找到章节「${c.find}」（将跳过）',
            isWarning: true,
          ),
        );
      } else {
        final fields = <String>[
          if ((c.title ?? '').trim().isNotEmpty) '标题',
          if ((c.detailedOutline ?? '').trim().isNotEmpty) '细纲',
          if (c.sceneCards != null) '场景卡(${c.sceneCards!.length})',
        ];
        items.add(
          AssistantPatchPreviewItem(
            id: 'ch_upd:$i',
            title: '更新《${target.chapter.title}》${fields.join('、')}',
            detail: (c.detailedOutline ?? '').trim().isEmpty
                ? null
                : c.detailedOutline!.trim(),
          ),
        );
      }
    }

    for (var i = 0; i < characterUpdates.length; i++) {
      final u = characterUpdates[i];
      final target = matchCharacter(u.find, bundle);
      if (target != null) {
        final keys = (u.setFields.keys.toList()..sort()).join('、');
        items.add(
          AssistantPatchPreviewItem(
            id: 'char_upd:$i',
            title: '角色「${target.name}」更新：$keys',
          ),
        );
      } else {
        items.add(
          AssistantPatchPreviewItem(
            id: 'char_upd:$i',
            title: '⚠️ 未找到角色「${u.find}」（应用时将跳过）',
            isWarning: true,
          ),
        );
      }
    }

    for (var i = 0; i < characterAdds.length; i++) {
      final a = characterAdds[i];
      if (a.name.trim().isNotEmpty) {
        items.add(
          AssistantPatchPreviewItem(
            id: 'char_add:$i',
            title: '新增角色「${a.name.trim()}」',
            detail: [
              if ((a.personality ?? '').isNotEmpty) '性格：${a.personality}',
              if ((a.currentGoal ?? '').isNotEmpty) '目标：${a.currentGoal}',
            ].join('；'),
          ),
        );
      }
    }

    for (var i = 0; i < worldUpserts.length; i++) {
      final w = worldUpserts[i];
      final name = w.name.trim();
      if (name.isEmpty) continue;
      final exists = bundle.worldEntries.any((e) => e.name == name);
      items.add(
        AssistantPatchPreviewItem(
          id: 'world:$i',
          title: '${exists ? '更新' : '新增'}世界观「$name」',
          detail: w.content.trim().isEmpty ? null : w.content.trim(),
        ),
      );
    }

    for (var i = 0; i < foreshadowUpserts.length; i++) {
      final f = foreshadowUpserts[i];
      final norm = CreationSessionEngine.stripNameDecoration(f.title);
      final exists = bundle.foreshadowings.any(
        (e) => CreationSessionEngine.stripNameDecoration(e.title) == norm,
      );
      final statusHint = f.status == 'resolved' ? ' → 标记已回收' : '';
      items.add(
        AssistantPatchPreviewItem(
          id: 'fs:$i',
          title: '${exists ? '更新' : '登记'}伏笔「${f.title}」$statusHint',
          detail: f.detail?.trim() ?? f.payoffDetail?.trim(),
        ),
      );
    }

    for (var i = 0; i < relationUpserts.length; i++) {
      final r = relationUpserts[i];
      items.add(
        AssistantPatchPreviewItem(
          id: 'rel:$i',
          title: '人物关系「${r.source} ↔ ${r.target}」${r.label ?? ''}',
          detail: r.evolutionNote ?? r.description,
        ),
      );
    }

    for (var i = 0; i < timelineAdds.length; i++) {
      final t = timelineAdds[i];
      items.add(
        AssistantPatchPreviewItem(
          id: 'tl:$i',
          title: '新增时间线事件「${t.title}」',
          detail: t.summary.trim().isEmpty ? null : t.summary.trim(),
        ),
      );
    }

    for (var i = 0; i < volumeRenames.length; i++) {
      final r = volumeRenames[i];
      final target = matchVolume(r.find, bundle);
      if (target != null) {
        items.add(
          AssistantPatchPreviewItem(
            id: 'vol_ren:$i',
            title: '卷「${target.volume.name}」重命名为「${r.to.trim()}」',
          ),
        );
      } else {
        items.add(
          AssistantPatchPreviewItem(
            id: 'vol_ren:$i',
            title: '⚠️ 未找到卷「${r.find}」（将跳过）',
            isWarning: true,
          ),
        );
      }
    }

    for (var i = 0; i < chapterRenames.length; i++) {
      final r = chapterRenames[i];
      final target = matchChapter(r.find, bundle);
      if (target != null) {
        items.add(
          AssistantPatchPreviewItem(
            id: 'ch_ren:$i',
            title: '章节「${target.chapter.title}」重命名为「${r.to.trim()}」',
          ),
        );
      } else {
        items.add(
          AssistantPatchPreviewItem(
            id: 'ch_ren:$i',
            title: '⚠️ 未找到章节「${r.find}」（将跳过）',
            isWarning: true,
          ),
        );
      }
    }

    for (var i = 0; i < sceneCards.length; i++) {
      final op = sceneCards[i];
      final ch = matchChapter(op.chapter, bundle);
      if (ch == null) {
        items.add(
          AssistantPatchPreviewItem(
            id: 'sc:$i',
            title: '⚠️ 未找到章节「${op.chapter}」（场景卡变更将跳过）',
            isWarning: true,
          ),
        );
        continue;
      }
      final parts = <String>[];
      if (op.replace.isNotEmpty) parts.add('整组替换 ${op.replace.length} 张');
      if (op.update.isNotEmpty) parts.add('更新 ${op.update.length} 处');
      if (op.add.isNotEmpty) parts.add('新增 ${op.add.length} 张');
      if (op.remove.isNotEmpty) parts.add('删除 ${op.remove.length} 张');
      if (parts.isNotEmpty) {
        items.add(
          AssistantPatchPreviewItem(
            id: 'sc:$i',
            title: '《${ch.chapter.title}》场景卡：${parts.join('、')}',
          ),
        );
      }
    }

    if (novelUpdates != null) {
      final parts = <String>[];
      if ((novelUpdates!.synopsis ?? '').trim().isNotEmpty) parts.add('更新作品梗概');
      if ((novelUpdates!.perspective ?? '').trim().isNotEmpty) {
        parts.add('更新叙事视角');
      }
      if ((novelUpdates!.styleGuide ?? '').trim().isNotEmpty) {
        parts.add('更新风格约束');
      }
      if (parts.isNotEmpty) {
        items.add(
          AssistantPatchPreviewItem(id: 'novel:0', title: parts.join('、')),
        );
      }
    }

    return items;
  }

  /// 人可读拟议变更清单（保留原方法兼容既有调用与测试）
  List<String> describe(NovelBundle bundle) =>
      previewItems(bundle).map((e) => e.title).toList();

  /// 事务应用到 SQLite（支持局部勾选 [selectedItemIds]），绝不删除已有记录或覆盖正文，返回逐条执行回执
  Future<List<String>> applyToDb({
    required AppDatabase db,
    required NovelBundle bundle,
    Set<String>? selectedItemIds,
  }) async {
    bool isSelected(String id) =>
        selectedItemIds == null || selectedItemIds.contains(id);

    const uuid = Uuid();
    final results = <String>[];
    final novelId = bundle.novel.id;
    final now = DateTime.now();

    await db.transaction(() async {
      final addedCharsByName = <String, String>{};
      final addedVolumesByName = <String, String>{};
      final nextChapterOrderByVolumeId = <String, int>{};

      for (var i = 0; i < characterUpdates.length; i++) {
        if (!isSelected('char_upd:$i')) continue;
        final u = characterUpdates[i];
        final target = matchCharacter(u.find, bundle);
        if (target == null) {
          results.add('⚠️ 未找到角色「${u.find}」，已跳过');
          continue;
        }
        var comp = const CharactersCompanion();
        final changed = <String>[];
        u.setFields.forEach((field, rawVal) {
          final v = rawVal.trim();
          if (v.isEmpty) return;
          switch (field) {
            case 'name':
              comp = comp.copyWith(name: Value(v));
              changed.add(field);
            case 'aliases':
              final list = v
                  .split(RegExp(r'[,，、]'))
                  .map((e) => e.trim())
                  .where((e) => e.isNotEmpty)
                  .toList();
              comp = comp.copyWith(aliasesJson: Value(encodeStringList(list)));
              changed.add(field);
            case 'appearance':
              comp = comp.copyWith(appearance: Value(v));
              changed.add(field);
            case 'personality':
              comp = comp.copyWith(personality: Value(v));
              changed.add(field);
            case 'background':
              comp = comp.copyWith(background: Value(v));
              changed.add(field);
            case 'currentGoal':
              comp = comp.copyWith(currentGoal: Value(v));
              changed.add(field);
            case 'currentLocation':
              comp = comp.copyWith(currentLocation: Value(v));
              changed.add(field);
            case 'physicalState':
              comp = comp.copyWith(physicalState: Value(v));
              changed.add(field);
            case 'mentalState':
              comp = comp.copyWith(mentalState: Value(v));
              changed.add(field);
            case 'isSceneRelevant':
              final b = v.toLowerCase() == 'true' || v == '1';
              comp = comp.copyWith(isSceneRelevant: Value(b));
              changed.add(field);
          }
        });
        if (changed.isNotEmpty) {
          await (db.update(
            db.characters,
          )..where((t) => t.id.equals(target.id))).write(comp);
          changed.sort();
          results.add('✅ 角色「${target.name}」：${changed.join('、')}');
        }
      }

      for (var i = 0; i < characterAdds.length; i++) {
        if (!isSelected('char_add:$i')) continue;
        final a = characterAdds[i];
        final name = a.name.trim();
        if (name.isEmpty) continue;
        final charId = uuid.v4();
        await db.upsertCharacter(
          CharactersCompanion.insert(
            id: charId,
            novelId: novelId,
            name: name,
            aliasesJson: Value(encodeStringList(a.aliases)),
            appearance: Value(a.appearance),
            personality: Value(a.personality),
            background: Value(a.background),
            currentGoal: Value(a.currentGoal),
            currentLocation: Value(a.currentLocation),
            physicalState: Value(a.physicalState),
            mentalState: Value(a.mentalState),
          ),
        );
        addedCharsByName[CreationSessionEngine.stripNameDecoration(name)] =
            charId;
        results.add('✅ 新增角色「$name」');
      }

      for (var i = 0; i < worldUpserts.length; i++) {
        if (!isSelected('world:$i')) continue;
        final w = worldUpserts[i];
        final name = w.name.trim();
        if (name.isEmpty) continue;
        final existing = bundle.worldEntries
            .where((e) => e.name == name)
            .firstOrNull;
        if (existing != null) {
          await (db.update(db.worldEntries)
                ..where((t) => t.id.equals(existing.id)))
              .write(WorldEntriesCompanion(content: Value(w.content)));
          results.add('✅ 更新世界观「$name」');
        } else {
          final cat = WorldCategories.all.contains(w.category)
              ? w.category!
              : '其他';
          await db.upsertWorldEntry(
            WorldEntriesCompanion.insert(
              id: uuid.v4(),
              novelId: novelId,
              category: cat,
              name: name,
              content: Value(w.content),
            ),
          );
          results.add('✅ 新增世界观「$name」');
        }
      }

      // ---- 卷增改 ----
      if (volumeAdds.isNotEmpty) {
        final existingVols = await db.getVolumes(novelId);
        var nextVolOrder = existingVols.isEmpty
            ? 1
            : existingVols.map((v) => v.sortOrder).reduce(math.max) + 1;

        for (var i = 0; i < volumeAdds.length; i++) {
          if (!isSelected('vol_add:$i')) continue;
          final v = volumeAdds[i];
          final volId = uuid.v4();
          final order = nextVolOrder++;
          await db.upsertVolume(
            VolumesCompanion.insert(
              id: volId,
              novelId: novelId,
              name: v.name,
              outline: Value(_emptyToNull(v.outline)),
              emotionArcJson: Value(
                v.emotionArc.isEmpty ? null : encodeStringList(v.emotionArc),
              ),
              conflictLadderJson: Value(
                v.conflictLadder.isEmpty
                    ? null
                    : ConflictRung.encodeList(v.conflictLadder),
              ),
              infoGapJson: Value(InfoGap.encode(v.infoGap)),
              sortOrder: order,
            ),
          );
          addedVolumesByName[CreationSessionEngine.stripNameDecoration(v.name)] =
              volId;
          for (var cIdx = 0; cIdx < v.chapters.length; cIdx++) {
            final spec = v.chapters[cIdx];
            await db.upsertChapter(
              ChaptersCompanion.insert(
                id: uuid.v4(),
                volumeId: volId,
                title: spec.title.isEmpty ? '第${cIdx + 1}章' : spec.title,
                detailedOutline: Value(_emptyToNull(spec.detailedOutline)),
                sceneCardsJson: Value(
                  spec.sceneCards.isEmpty
                      ? null
                      : SceneCard.encodeList(spec.sceneCards),
                ),
                sortOrder: cIdx + 1,
                updatedAt: now,
              ),
            );
          }
          nextChapterOrderByVolumeId[volId] = v.chapters.length + 1;
          results.add('✅ 新建卷「${v.name}」（含 ${v.chapters.length} 章）');
        }
      }

      for (var i = 0; i < volumeUpdates.length; i++) {
        if (!isSelected('vol_upd:$i')) continue;
        final v = volumeUpdates[i];
        final target = matchVolume(v.find, bundle);
        if (target == null) {
          results.add('⚠️ 未找到卷「${v.find}」，已跳过');
          continue;
        }
        await (db.update(
          db.volumes,
        )..where((t) => t.id.equals(target.volume.id))).write(
          VolumesCompanion(
            name: (v.name ?? '').trim().isNotEmpty
                ? Value(v.name!.trim())
                : const Value.absent(),
            outline: v.outline != null
                ? Value(_emptyToNull(v.outline))
                : const Value.absent(),
            emotionArcJson: v.emotionArc != null
                ? Value(
                    v.emotionArc!.isEmpty
                        ? null
                        : encodeStringList(v.emotionArc!),
                  )
                : const Value.absent(),
            conflictLadderJson: v.conflictLadder != null
                ? Value(ConflictRung.encodeList(v.conflictLadder!))
                : const Value.absent(),
            infoGapJson: v.infoGap != null
                ? Value(InfoGap.encode(v.infoGap))
                : const Value.absent(),
          ),
        );
        results.add('✅ 更新卷「${target.volume.name}」');
      }

      // ---- 章节增改（严格不覆写正文 content） ----
      for (var i = 0; i < chapterAdds.length; i++) {
        if (!isSelected('ch_add:$i')) continue;
        final c = chapterAdds[i];
        final normVol = CreationSessionEngine.stripNameDecoration(c.volume);
        final volId =
            addedVolumesByName[normVol] ?? matchVolume(c.volume, bundle)?.volume.id;
        if (volId == null) {
          results.add('⚠️ 未找到卷「${c.volume}」，章节《${c.title}》已跳过');
          continue;
        }
        var nextSort = nextChapterOrderByVolumeId[volId];
        if (nextSort == null) {
          final existingChs = await db.getChaptersByVolume(volId);
          nextSort = existingChs.isEmpty
              ? 1
              : existingChs.map((e) => e.sortOrder).reduce(math.max) + 1;
        }
        nextChapterOrderByVolumeId[volId] = nextSort + 1;

        await db.upsertChapter(
          ChaptersCompanion.insert(
            id: uuid.v4(),
            volumeId: volId,
            title: c.title,
            detailedOutline: Value(_emptyToNull(c.detailedOutline)),
            sceneCardsJson: Value(
              c.sceneCards.isEmpty ? null : SceneCard.encodeList(c.sceneCards),
            ),
            sortOrder: nextSort,
            updatedAt: now,
          ),
        );
        results.add('✅ 新增章节《${c.title}》');
      }

      for (var i = 0; i < chapterUpdates.length; i++) {
        if (!isSelected('ch_upd:$i')) continue;
        final c = chapterUpdates[i];
        final target = matchChapter(c.find, bundle);
        if (target == null) {
          results.add('⚠️ 未找到章节「${c.find}」，已跳过');
          continue;
        }
        await (db.update(
          db.chapters,
        )..where((t) => t.id.equals(target.chapter.id))).write(
          ChaptersCompanion(
            title: (c.title ?? '').trim().isNotEmpty
                ? Value(c.title!.trim())
                : const Value.absent(),
            detailedOutline: c.detailedOutline != null
                ? Value(_emptyToNull(c.detailedOutline))
                : const Value.absent(),
            sceneCardsJson: c.sceneCards != null
                ? Value(SceneCard.encodeList(c.sceneCards!))
                : const Value.absent(),
            updatedAt: Value(now),
          ),
        );
        results.add('✅ 更新《${target.chapter.title}》细纲/场景卡');
      }

      // ---- 伏笔台账 ----
      for (var i = 0; i < foreshadowUpserts.length; i++) {
        if (!isSelected('fs:$i')) continue;
        final f = foreshadowUpserts[i];
        final norm = CreationSessionEngine.stripNameDecoration(f.title);
        final existing = bundle.foreshadowings
            .where(
              (e) => CreationSessionEngine.stripNameDecoration(e.title) == norm,
            )
            .firstOrNull;
        if (existing != null) {
          final status = _validForeshadowStatus(f.status);
          await (db.update(
            db.foreshadowings,
          )..where((t) => t.id.equals(existing.id))).write(
            ForeshadowingsCompanion(
              detail: f.detail != null
                  ? Value(_emptyToNull(f.detail))
                  : const Value.absent(),
              status: status != null ? Value(status) : const Value.absent(),
              plannedResolve: f.plannedResolve != null
                  ? Value(_emptyToNull(f.plannedResolve))
                  : const Value.absent(),
              resolvedChapterOrder: f.resolvedChapterOrder != null
                  ? Value(f.resolvedChapterOrder)
                  : const Value.absent(),
              payoffDetail: f.payoffDetail != null
                  ? Value(_emptyToNull(f.payoffDetail))
                  : const Value.absent(),
              suggestedResolved: status == 'resolved'
                  ? const Value(false)
                  : const Value.absent(),
            ),
          );
          results.add('✅ 更新伏笔「${existing.title}」');
        } else {
          final status = _validForeshadowStatus(f.status) ?? 'open';
          await db.upsertForeshadowing(
            ForeshadowingsCompanion.insert(
              id: uuid.v4(),
              novelId: novelId,
              title: f.title,
              detail: Value(_emptyToNull(f.detail)),
              plantedVolumeIndex: Value(f.plantedVolumeIndex),
              plantedChapterOrder: Value(f.plantedChapterOrder),
              plannedResolve: Value(_emptyToNull(f.plannedResolve)),
              status: Value(status),
              resolvedChapterOrder: Value(f.resolvedChapterOrder),
              payoffDetail: Value(_emptyToNull(f.payoffDetail)),
              createdAt: now,
            ),
          );
          results.add('✅ 新增伏笔「${f.title}」');
        }
      }

      // ---- 人物关系网 ----
      final localRelations = List<CharacterRelation>.from(bundle.relations);
      for (var i = 0; i < relationUpserts.length; i++) {
        if (!isSelected('rel:$i')) continue;
        final r = relationUpserts[i];
        final srcId =
            addedCharsByName[CreationSessionEngine.stripNameDecoration(
              r.source,
            )] ??
            matchCharacter(r.source, bundle)?.id;
        final tgtId =
            addedCharsByName[CreationSessionEngine.stripNameDecoration(
              r.target,
            )] ??
            matchCharacter(r.target, bundle)?.id;
        if (srcId == null || tgtId == null || srcId == tgtId) {
          results.add('⚠️ 人物关系「${r.source} ↔ ${r.target}」角色未匹配，已跳过');
          continue;
        }
        final existing = localRelations.where(
          (rel) =>
              (rel.sourceCharacterId == srcId &&
                  rel.targetCharacterId == tgtId) ||
              (rel.sourceCharacterId == tgtId &&
                  rel.targetCharacterId == srcId),
        ).firstOrNull;
        if (existing != null) {
          final evo = RelationEvolutionPoint.decodeList(existing.evolutionJson);
          if ((r.evolutionNote ?? '').trim().isNotEmpty) {
            evo.add(
              RelationEvolutionPoint(
                chapterLabel: (r.evolutionChapterLabel ?? '').trim().isEmpty
                    ? '助手修订'
                    : r.evolutionChapterLabel!.trim(),
                state: r.evolutionNote!.trim(),
              ),
            );
          }
          await (db.update(
            db.characterRelations,
          )..where((t) => t.id.equals(existing.id))).write(
            CharacterRelationsCompanion(
              relationType: (r.relationType ?? '').trim().isNotEmpty
                  ? Value(r.relationType!.trim())
                  : const Value.absent(),
              label: (r.label ?? '').trim().isNotEmpty
                  ? Value(r.label!.trim())
                  : const Value.absent(),
              description: r.description != null
                  ? Value(r.description!.trim())
                  : const Value.absent(),
              strength: r.strength != null
                  ? Value(r.strength!.clamp(1, 5))
                  : const Value.absent(),
              line: (r.line ?? '').trim().isNotEmpty
                  ? Value(r.line!.trim())
                  : const Value.absent(),
              status: (r.status ?? '').trim().isNotEmpty
                  ? Value(r.status!.trim())
                  : const Value.absent(),
              evolutionJson: Value(RelationEvolutionPoint.encodeList(evo)),
              updatedAt: Value(now),
            ),
          );
          results.add('✅ 更新人物关系「${r.source} ↔ ${r.target}」');
        } else {
          final evo = (r.evolutionNote ?? '').trim().isNotEmpty
              ? [
                  RelationEvolutionPoint(
                    chapterLabel: (r.evolutionChapterLabel ?? '').trim().isEmpty
                        ? '初始设定'
                        : r.evolutionChapterLabel!.trim(),
                    state: r.evolutionNote!.trim(),
                  ),
                ]
              : const <RelationEvolutionPoint>[];
          final relId = uuid.v4();
          final label = (r.label ?? '').trim().isNotEmpty
              ? r.label!.trim()
              : (r.relationType ?? '关联');
          await db.upsertCharacterRelation(
            CharacterRelationsCompanion.insert(
              id: relId,
              novelId: novelId,
              sourceCharacterId: srcId,
              targetCharacterId: tgtId,
              relationType: Value(
                (r.relationType ?? '').trim().isNotEmpty
                    ? r.relationType!.trim()
                    : '未知',
              ),
              label: label,
              description: Value(r.description?.trim() ?? ''),
              strength: Value((r.strength ?? 3).clamp(1, 5)),
              line: Value(
                (r.line ?? '').trim().isNotEmpty ? r.line!.trim() : '明线',
              ),
              status: Value(
                (r.status ?? '').trim().isNotEmpty
                    ? r.status!.trim()
                    : 'active',
              ),
              evolutionJson: Value(RelationEvolutionPoint.encodeList(evo)),
              updatedAt: now,
            ),
          );
          localRelations.add(
            CharacterRelation(
              id: relId,
              novelId: novelId,
              sourceCharacterId: srcId,
              targetCharacterId: tgtId,
              relationType: r.relationType ?? '未知',
              label: label,
              description: r.description ?? '',
              strength: (r.strength ?? 3).clamp(1, 5),
              line: r.line ?? '明线',
              status: r.status ?? 'active',
              evolutionJson: RelationEvolutionPoint.encodeList(evo),
              updatedAt: now,
            ),
          );
          results.add('✅ 新增人物关系「${r.source} ↔ ${r.target}」');
        }
      }

      // ---- 故事时间线 ----
      if (timelineAdds.isNotEmpty) {
        var nextTlSort = bundle.timelineEvents.isEmpty
            ? 0
            : bundle.timelineEvents.map((e) => e.sortOrder).reduce(math.max) +
                  1;
        for (var i = 0; i < timelineAdds.length; i++) {
          if (!isSelected('tl:$i')) continue;
          final t = timelineAdds[i];
          await db.upsertTimelineEvent(
            TimelineEventsCompanion.insert(
              id: uuid.v4(),
              novelId: novelId,
              title: t.title,
              summary: Value(t.summary.trim()),
              chapterOrder: Value(t.chapterOrder),
              chapterRange: Value(_emptyToNull(t.chapterRange)),
              inWorldTime: Value(_emptyToNull(t.inWorldTime)),
              importance: Value(
                t.importance == 'major' ? 'major' : 'normal',
              ),
              sortOrder: Value(nextTlSort++),
              createdAt: now,
            ),
          );
          results.add('✅ 新增时间线事件「${t.title}」');
        }
      }

      for (var i = 0; i < volumeRenames.length; i++) {
        if (!isSelected('vol_ren:$i')) continue;
        final r = volumeRenames[i];
        final to = r.to.trim();
        if (to.isEmpty) continue;
        final target = matchVolume(r.find, bundle);
        if (target == null) {
          results.add('⚠️ 未找到卷「${r.find}」，已跳过');
          continue;
        }
        await (db.update(
          db.volumes,
        )..where((t) => t.id.equals(target.volume.id))).write(
          VolumesCompanion(name: Value(to)),
        );
        results.add('✅ 卷「${target.volume.name}」→「$to」');
      }

      for (var i = 0; i < chapterRenames.length; i++) {
        if (!isSelected('ch_ren:$i')) continue;
        final r = chapterRenames[i];
        final to = r.to.trim();
        if (to.isEmpty) continue;
        final target = matchChapter(r.find, bundle);
        if (target == null) {
          results.add('⚠️ 未找到章节「${r.find}」，已跳过');
          continue;
        }
        await (db.update(
          db.chapters,
        )..where((t) => t.id.equals(target.chapter.id))).write(
          ChaptersCompanion(title: Value(to)),
        );
        results.add('✅ 章节「${target.chapter.title}」→「$to」');
      }

      for (var i = 0; i < sceneCards.length; i++) {
        if (!isSelected('sc:$i')) continue;
        final op = sceneCards[i];
        final target = matchChapter(op.chapter, bundle);
        if (target == null) {
          results.add('⚠️ 未找到章节「${op.chapter}」，场景卡变更已跳过');
          continue;
        }
        var cards = List<SceneCard>.from(target.sceneCards);
        final actions = <String>[];
        if (op.replace.isNotEmpty) {
          cards = op.replace.map((d) => d.asCard).whereType<SceneCard>().toList();
          actions.add('整组替换为 ${cards.length} 张');
        } else {
          var touched = 0;
          for (final dto in op.update) {
            final idx = (dto.index ?? 0) - 1;
            if (idx < 0 || idx >= cards.length) continue;
            final cur = cards[idx];
            cards[idx] = SceneCard(
              goal: (dto.goal ?? '').trim().isNotEmpty
                  ? dto.goal!.trim()
                  : cur.goal,
              obstacle: (dto.obstacle ?? '').trim().isNotEmpty
                  ? dto.obstacle!.trim()
                  : cur.obstacle,
              hook: (dto.hook ?? '').trim().isNotEmpty
                  ? dto.hook!.trim()
                  : cur.hook,
            );
            touched++;
          }
          if (touched > 0) actions.add('更新 $touched 处');

          final validRem = op.remove
              .where((idx) => idx >= 1 && idx <= cards.length)
              .toList()
            ..sort((a, b) => b.compareTo(a));
          for (final idx in validRem) {
            cards.removeAt(idx - 1);
          }
          if (validRem.isNotEmpty) actions.add('删除 ${validRem.length} 张');

          final added = op.add.map((d) => d.asCard).whereType<SceneCard>().toList();
          cards.addAll(added);
          if (added.isNotEmpty) actions.add('新增 ${added.length} 张');
        }
        await (db.update(
          db.chapters,
        )..where((t) => t.id.equals(target.chapter.id))).write(
          ChaptersCompanion(
            sceneCardsJson: Value(SceneCard.encodeList(cards)),
          ),
        );
        results.add('✅ 《${target.chapter.title}》场景卡：${actions.join('、')}');
      }

      if (novelUpdates != null && isSelected('novel:0')) {
        var comp = const NovelsCompanion();
        if ((novelUpdates!.synopsis ?? '').trim().isNotEmpty) {
          comp = comp.copyWith(synopsis: Value(novelUpdates!.synopsis!.trim()));
          results.add('✅ 更新作品梗概');
        }
        if ((novelUpdates!.perspective ?? '').trim().isNotEmpty) {
          comp = comp.copyWith(
            perspective: Value(novelUpdates!.perspective!.trim()),
          );
          results.add('✅ 更新叙事视角');
        }
        if ((novelUpdates!.styleGuide ?? '').trim().isNotEmpty) {
          comp = comp.copyWith(
            styleGuide: Value(novelUpdates!.styleGuide!.trim()),
          );
          results.add('✅ 更新风格约束');
        }
        await (db.update(
          db.novels,
        )..where((t) => t.id.equals(novelId))).write(comp);
      }

      await (db.update(db.novels)..where((t) => t.id.equals(novelId))).write(
        NovelsCompanion(updatedAt: Value(now)),
      );
    });
    return results;
  }

  static String? _emptyToNull(String? v) {
    final s = v?.trim() ?? '';
    return s.isEmpty ? null : s;
  }

  static String? _validForeshadowStatus(String? raw) => switch (raw?.trim()) {
    'open' || 'resolved' || 'abandoned' => raw!.trim(),
    _ => null,
  };
}
