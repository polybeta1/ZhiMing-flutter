import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zhiming/core/database/app_database.dart';
import 'package:zhiming/core/database/novel_repository.dart';
import 'package:zhiming/core/llm/llm_types.dart';
import 'package:zhiming/core/prompts/prompt_library.dart';
import 'package:zhiming/core/prompts/prompt_templates.dart';
import 'package:zhiming/core/storage/blob_store.dart';
import 'package:zhiming/domain/creation/creation_session_engine.dart';
import 'package:zhiming/domain/models/blueprint_models.dart';
import 'package:zhiming/domain/models/novel_domain.dart';
import 'package:zhiming/domain/writing/assistant_patch.dart';
import 'package:zhiming/domain/writing/assistant_tools.dart';

class _InMemoryBlobStore extends BlobStore {
  final Map<String, String> _store = {};

  @override
  Future<void> saveText(String kind, String id, String text) async {
    _store['$kind/$id'] = text;
  }

  @override
  Future<String?> loadText(String kind, String id) async =>
      _store['$kind/$id'];

  @override
  Future<bool> exists(String kind, String id) async =>
      _store.containsKey('$kind/$id');

  @override
  Future<void> delete(String kind, String id) async {
    _store.remove('$kind/$id');
  }
}

void main() {
  group('AssistantToolProtocol & AssistantToolExecutor', () {
    test('parses multi-call zm-tool, single-call zm-tool, and legacy zm-search', () {
      const multi = '''好的，我先查阅一下。
```zm-tool
{"calls":[
  {"tool":"read_volume_outline","args":{"volume":"第二卷","include_chapters":true}},
  {"tool":"read_chapter","args":{"source":"reference","chapter":"248-250","mode":"full"}}
]}
```''';
      final parsedMulti = AssistantToolProtocol.extractCalls(multi);
      expect(parsedMulti, hasLength(2));
      expect(parsedMulti[0].tool, 'read_volume_outline');
      expect(parsedMulti[0].args['volume'], '第二卷');
      expect(parsedMulti[1].tool, 'read_chapter');
      expect(parsedMulti[1].args['source'], 'reference');
      expect(AssistantToolProtocol.stripToolBlocks(multi), '好的，我先查阅一下。');

      const single = '''```zm-tool
{"tool":"read_bible","args":{"section":"foreshadows","filter":"open"}}
```''';
      final parsedSingle = AssistantToolProtocol.extractCalls(single);
      expect(parsedSingle, hasLength(1));
      expect(parsedSingle.single.tool, 'read_bible');
      expect(parsedSingle.single.args['section'], 'foreshadows');

      const legacy = '''```zm-search
{"queries":["银色怀表","守夜人"]}
```''';
      final parsedLegacy = AssistantToolProtocol.extractCalls(legacy);
      expect(parsedLegacy, hasLength(1));
      expect(parsedLegacy.single.tool, 'search_text');
      expect(parsedLegacy.single.args['queries'], ['银色怀表', '守夜人']);
      expect(AssistantToolProtocol.stripToolBlocks(legacy), isEmpty);
    });

    test('executes read_volume_outline, read_chapter (with pagination & reference), read_bible, and search_text', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final blobs = _InMemoryBlobStore();
      final repo = NovelRepository(db);
      final now = DateTime(2026, 12, 1);

      final novelId = await repo.createBlankNovel(title: '夜雾迷航', synopsis: '跨城追案');
      await db.upsertNovel(
        NovelsCompanion(
          id: Value(novelId),
          title: const Value('夜雾迷航'),
          synopsis: const Value('跨城追案'),
          sourceProfileId: const Value('src-1'),
          createdAt: Value(now),
          updatedAt: Value(now),
        ),
      );
      await blobs.saveText(
        BlobKinds.continuation,
        'src-1',
        '第1章 钟声初响\n原作主角罗娜站在老钟楼前，手里握着银色怀表。\n\n第2章 雾港密会\n爱丽丝递出密信，上面写着群星之城的暗号。',
      );

      final v1 = (await db.getVolumes(novelId)).first;
      await (db.update(db.volumes)..where((t) => t.id.equals(v1.id))).write(
        VolumesCompanion(
          name: const Value('第一卷：钟楼雾起'),
          outline: const Value('第一卷完整卷纲内容：追查失踪档案与银色怀表线索。'),
          emotionArcJson: Value(encodeStringList(['压抑试探', '险境反转'])),
          conflictLadderJson: Value(
            ConflictRung.encodeList([
              const ConflictRung(level: 1, obstacle: '戒严封港', turningPoint: '取得密信'),
            ]),
          ),
          infoGapJson: Value(InfoGap.encode(const InfoGap(start: '未知凶手', end: '锁定内鬼'))),
        ),
      );
      final ch1 = (await db.getChaptersByVolume(v1.id)).first;
      final longBody = List.generate(400, (i) => '第${i + 1}步雨滴敲打青石街角，莫烬压低帽檐。').join();
      await (db.update(db.chapters)..where((t) => t.id.equals(ch1.id))).write(
        ChaptersCompanion(
          title: const Value('雾夜启程'),
          detailedOutline: const Value('莫烬夜探码头仓库'),
          sceneCardsJson: Value(
            SceneCard.encodeList([
              const SceneCard(goal: '潜入仓库', obstacle: '铁门上锁', hook: '远处汽笛'),
            ]),
          ),
          content: Value(longBody),
          wordCount: Value(longBody.length),
        ),
      );

      // 角色（含非活跃）
      await db.upsertCharacter(
        CharactersCompanion.insert(
          id: 'c-active',
          novelId: novelId,
          name: '莫烬',
          personality: const Value('沉稳冷峻'),
          isSceneRelevant: const Value(true),
        ),
      );
      await db.upsertCharacter(
        CharactersCompanion.insert(
          id: 'c-idle',
          novelId: novelId,
          name: '老修表匠',
          personality: const Value('守口如瓶'),
          isSceneRelevant: const Value(false),
        ),
      );

      // > 8 世界观条目验证全量查阅不被 8 条上限截断
      for (var i = 0; i < 10; i++) {
        await db.upsertWorldEntry(
          WorldEntriesCompanion.insert(
            id: 'w-$i',
            novelId: novelId,
            category: '规则',
            name: '禁忌条款$i',
            content: Value('规则内容$i'),
            sortOrder: Value(i),
          ),
        );
      }

      // 关系 + 伏笔 + 时间线
      await db.upsertCharacterRelation(
        CharacterRelationsCompanion.insert(
          id: 'rel-1',
          novelId: novelId,
          sourceCharacterId: 'c-active',
          targetCharacterId: 'c-idle',
          label: '旧日委托人',
          evolutionJson: Value(
            RelationEvolutionPoint.encodeList([
              const RelationEvolutionPoint(chapterLabel: '第1章', state: '重新接头'),
            ]),
          ),
          updatedAt: now,
        ),
      );
      await db.upsertForeshadowing(
        ForeshadowingsCompanion.insert(
          id: 'fs-open',
          novelId: novelId,
          title: '银色怀表缺口',
          detail: const Value('表盖内侧少了一颗红宝石'),
          status: const Value('open'),
          createdAt: now,
        ),
      );
      await db.upsertForeshadowing(
        ForeshadowingsCompanion.insert(
          id: 'fs-done',
          novelId: novelId,
          title: '假通行证',
          status: const Value('resolved'),
          createdAt: now,
        ),
      );
      await db.upsertTimelineEvent(
        TimelineEventsCompanion.insert(
          id: 'tl-1',
          novelId: novelId,
          chapterOrder: const Value(1),
          title: '老码头火起',
          summary: const Value('走私船被炸毁'),
          createdAt: now,
        ),
      );

      final bundle = (await repo.loadBundle(novelId))!;
      final executor = AssistantToolExecutor(
        bundle: bundle,
        blobStore: blobs,
        resolveSourceContext: (_) async => '【原作核心档案】群星之城编年史',
      );

      final resVol = await executor.execute([
        const AssistantToolCall(
          tool: 'read_volume_outline',
          args: {'volume': '第1卷', 'include_chapters': true, 'include_scene_cards': true},
        ),
      ]);
      expect(resVol.output, contains('第一卷完整卷纲内容'));
      expect(resVol.output, contains('冲突阶梯'));
      expect(resVol.output, contains('莫烬夜探码头仓库'));
      expect(resVol.output, contains('潜入仓库'));

      final resPage1 = await executor.execute([
        const AssistantToolCall(
          tool: 'read_chapter',
          args: {'source': 'novel', 'chapter': '1', 'mode': 'full', 'offset': 0, 'limit': 1200},
        ),
      ]);
      expect(resPage1.output, contains('第1步雨滴'));
      expect(resPage1.output, contains('offset: 1200'));

      final resRef = await executor.execute([
        const AssistantToolCall(
          tool: 'read_chapter',
          args: {'source': 'reference', 'chapter': '1-2', 'mode': 'full'},
        ),
      ]);
      expect(resRef.output, contains('手里握着银色怀表'));
      expect(resRef.output, contains('群星之城的暗号'));

      final resBible = await executor.execute([
        const AssistantToolCall(tool: 'read_bible', args: {'section': 'characters'}),
        const AssistantToolCall(tool: 'read_bible', args: {'section': 'world'}),
        const AssistantToolCall(tool: 'read_bible', args: {'section': 'foreshadows', 'filter': 'open'}),
        const AssistantToolCall(tool: 'read_bible', args: {'section': 'relations'}),
      ]);
      expect(resBible.output, contains('老修表匠'));
      expect(resBible.output, contains('禁忌条款9'));
      expect(resBible.output, contains('银色怀表缺口'));
      expect(resBible.output, isNot(contains('假通行证')));
      expect(resBible.output, contains('旧日委托人'));

      final resBibleMore = await executor.execute([
        const AssistantToolCall(tool: 'read_bible', args: {'section': 'timeline'}),
        const AssistantToolCall(tool: 'read_bible', args: {'section': 'source_profile'}),
      ]);
      expect(resBibleMore.output, contains('老码头火起'));
      expect(resBibleMore.output, contains('群星之城编年史'));

      final resSearch = await executor.execute([
        const AssistantToolCall(
          tool: 'search_text',
          args: {'queries': ['群星之城'], 'scope': 'reference'},
        ),
      ]);
      expect(resSearch.output, contains('[原作]'));
      expect(resSearch.output, contains('群星之城'));
    });
  });

  group('KV Prefix Cache Invariants', () {
    test('AssistantPromptAssembler keeps system & historical prefix byte-identical across turns and mode switches', () {
      final sentPrefixes = <String, String>{};
      String? lastFp;

      // Turn 1 in readOnly
      final t1History = [
        (id: 'u1', role: 'user', content: '第一轮问题'),
      ];
      final r1 = AssistantPromptAssembler.buildMessages(
        systemBase: '你是写作助手',
        rwProtocol: '【读写协议常量】',
        staticPrefix: '【静态目录索引】第1卷',
        history: t1History,
        dynamicState: '角色现状A',
        accessMode: AssistantAccessMode.readOnly,
        sentDynamicPrefixByMsgId: sentPrefixes,
        lastSentDynamicFingerprint: lastFp,
      );
      sentPrefixes[r1.currentMsgId!] = r1.currentDynamicPrefix!;
      lastFp = r1.newDynamicFingerprint;

      expect(r1.messages[0].cacheControl, isTrue);
      expect(r1.messages[0].content, contains('【读写协议常量】'));
      expect(r1.messages[1].content, contains('只读模式'));
      expect(r1.messages[1].content, contains('角色现状A'));

      // Turn 2 switches to readWrite and mutates dynamicState — system & Turn 1 history MUST remain byte-identical!
      final t2History = [
        (id: 'u1', role: 'user', content: '第一轮问题'),
        (id: 'a1', role: 'assistant', content: '第一轮回答'),
        (id: 'u2', role: 'user', content: '请新建第二卷'),
      ];
      final r2 = AssistantPromptAssembler.buildMessages(
        systemBase: '你是写作助手',
        rwProtocol: '【读写协议常量】',
        staticPrefix: '【静态目录索引】第1卷',
        history: t2History,
        dynamicState: '角色现状B',
        accessMode: AssistantAccessMode.readWrite,
        sentDynamicPrefixByMsgId: sentPrefixes,
        lastSentDynamicFingerprint: lastFp,
      );

      expect(r2.messages[0].content, equals(r1.messages[0].content));
      expect(r2.messages[1].content, equals(r1.messages[1].content));
      // Second breakpoint anchored on messages[messages.length - 2] (a1)
      expect(r2.messages[2].cacheControl, isTrue);
      expect(r2.messages[3].content, contains('读写模式'));
      expect(r2.messages[3].content, contains('角色现状B'));

      // Tool round sets breakpoint on tool result & clears non-system anchors
      final round1 = AssistantPromptAssembler.appendToolRound(
        r2.messages,
        assistantToolCallText: '```zm-tool\n{"tool":"read_bible","args":{"section":"world"}}\n```',
        toolEvidenceText: '世界观证据内容',
      );
      expect(round1[0].cacheControl, isTrue);
      expect(round1[2].cacheControl, isFalse);
      expect(round1.last.role, LLMRole.user);
      expect(round1.last.cacheControl, isTrue);
    });

    test('creationVolumeBatch & creationChapterBatch keep system KV prefix identical across batches', () {
      const lib = PromptLibraryState();
      const staticCtx = '【书名】夜雾\n【全书结构】第1卷\n第2卷';
      final b1 = PromptTemplates.creationChapterBatch(
        library: lib,
        staticContext: staticCtx,
        context: '【最近已生成】无',
        targets: const ['第1章', '第2章'],
      );
      final b2 = PromptTemplates.creationChapterBatch(
        library: lib,
        staticContext: staticCtx,
        context: '【最近已生成】第1章、第2章',
        targets: const ['第3章', '第4章'],
      );
      expect(b1[0].cacheControl, isTrue);
      expect(b2[0].cacheControl, isTrue);
      expect(b1[0].content, equals(b2[0].content));
      expect(b1[1].content, isNot(equals(b2[1].content)));
    });
  });

  group('zm-patch v2 & CreationSessionEngine Arc Expansion', () {
    test('zm-patch v2 adds volumes/chapters, updates outlines without overwriting prose, manages foreshadow/relation/timeline, and respects selection', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final repo = NovelRepository(db);
      final novelId = await repo.createBlankNovel(title: '雾都档案');
      final v1 = (await db.getVolumes(novelId)).first;
      final ch1 = (await db.getChaptersByVolume(v1.id)).first;
      await (db.update(db.chapters)..where((t) => t.id.equals(ch1.id))).write(
        const ChaptersCompanion(
          content: Value('绝不能被覆盖的珍贵正文段落'),
          wordCount: Value(13),
        ),
      );
      await db.upsertCharacter(
        CharactersCompanion.insert(id: 'c-hero', novelId: novelId, name: '林安'),
      );
      await db.upsertForeshadowing(
        ForeshadowingsCompanion.insert(
          id: 'fs-old',
          novelId: novelId,
          title: '旧怀表',
          status: const Value('open'),
          suggestedResolved: const Value(true),
          createdAt: DateTime(2026, 12, 1),
        ),
      );

      const reply = '''已经规划好了下一卷与相关设定调整，请确认：
```zm-patch
{
  "summary": "扩充第一卷、新建第二卷并登记伏笔关系",
  "character_adds": [{"name": "渊璃", "personality": "冷静敏锐", "currentGoal": "夺回核心"}],
  "volume_updates": [{"find": "第一卷", "outline": "第一卷修订后完整卷纲", "emotion_arc": ["紧张", "爆发"]}],
  "chapter_adds": [{"volume": "第一卷", "title": "第二章 地下通道", "detailed_outline": "林安潜入地下通道"}],
  "chapter_updates": [{"find": "第一章", "detailed_outline": "第一章新细纲", "scene_cards": [{"goal": "侦查", "obstacle": "守卫", "hook": "暗门"}]}],
  "volume_adds": [{
    "name": "第二卷：群星秘境",
    "outline": "第二卷核心冲突围绕秘境钥匙展开",
    "emotion_arc": ["探索", "决战"],
    "chapters": [{"title": "第一章 进入秘境", "detailed_outline": "开启秘境大门"}]
  }],
  "foreshadow_upserts": [
    {"title": "旧怀表", "status": "resolved", "resolved_chapter": 2, "payoff_detail": "在通道内打开夹层"},
    {"title": "秘境残片", "detail": "散落的三枚碎石", "status": "open", "planted_volume": 2, "planted_chapter": 1}
  ],
  "relation_upserts": [
    {"source": "林安", "target": "渊璃", "relation_type": "搭档", "label": "生死同盟", "strength": 5, "line": "明线", "evolution_note": "正式结盟", "evolution_chapter": "第2章"}
  ],
  "timeline_adds": [
    {"title": "群星秘境开启", "summary": "双方携手破阵", "chapter_order": 3, "in_world_time": "寒冬子夜", "importance": "major"}
  ]
}
```''';

      final extracted = AssistantPatch.extract(reply);
      expect(extracted.patch, isNotNull);
      final patch = extracted.patch!;
      final beforeBundle = (await repo.loadBundle(novelId))!;
      final preview = patch.previewItems(beforeBundle);
      expect(preview.any((p) => p.title.contains('新建卷「第二卷：群星秘境」')), isTrue);
      expect(preview.any((p) => p.title.contains('标记已回收')), isTrue);

      // Selective apply test: omit timeline_adds (`tl:0`), apply everything else
      final selected = preview
          .where((p) => !p.isWarning && p.id != 'tl:0')
          .map((p) => p.id)
          .toSet();
      final results = await patch.applyToDb(
        db: db,
        bundle: beforeBundle,
        selectedItemIds: selected,
      );
      expect(results.every((l) => l.startsWith('✅')), isTrue);

      final after = (await repo.loadBundle(novelId))!;
      expect(after.volumes, hasLength(2));
      expect(after.volumes[0].volume.outline, '第一卷修订后完整卷纲');
      expect(after.volumes[0].chapters, hasLength(2));
      expect(after.volumes[0].chapters[0].chapter.detailedOutline, '第一章新细纲');
      // Prose MUST remain untouched!
      expect(after.volumes[0].chapters[0].chapter.content, '绝不能被覆盖的珍贵正文段落');
      expect(after.volumes[0].chapters[1].chapter.title, '第二章 地下通道');
      expect(after.volumes[1].volume.name, '第二卷：群星秘境');
      expect(after.volumes[1].volume.sortOrder, 2);
      expect(after.volumes[1].chapters.single.chapter.title, '第一章 进入秘境');

      final resolvedOld = after.foreshadowings.firstWhere((f) => f.title == '旧怀表');
      expect(resolvedOld.status, 'resolved');
      expect(resolvedOld.suggestedResolved, isFalse);
      expect(after.foreshadowings.any((f) => f.title == '秘境残片'), isTrue);

      // Relation created between existing hero and character added in the same patch!
      expect(after.relations, hasLength(1));
      expect(after.relations.single.label, '生死同盟');
      // Timeline was excluded by selective filter
      expect(after.timelineEvents, isEmpty);
    });

    test('CreationSessionEngine arcExpansion anchor & persistExpansionToDb append safely without deleting existing data', () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final repo = NovelRepository(db);
      final novelId = await repo.createBlankNovel(title: '原有长篇', synopsis: '已有梗概');
      final v1 = (await db.getVolumes(novelId)).first;
      await (db.update(db.volumes)..where((t) => t.id.equals(v1.id))).write(
        const VolumesCompanion(outline: Value('第一卷已定稿卷纲')),
      );
      await db.upsertCharacter(
        CharactersCompanion.insert(
          id: 'c-old',
          novelId: novelId,
          name: '莫烬',
          personality: const Value('冷峻'),
        ),
      );
      await db.upsertWorldEntry(
        WorldEntriesCompanion.insert(
          id: 'w-old',
          novelId: novelId,
          category: '地点',
          name: '旧钟楼',
          content: const Value('城东最高建筑'),
        ),
      );

      final before = (await repo.loadBundle(novelId))!;
      final anchor = CreationSessionEngine.buildExpansionAnchor(before);
      expect(anchor, contains('《原有长篇》'));
      expect(anchor, contains('第一卷已定稿卷纲'));
      expect(anchor, contains('莫烬'));

      final state = CreationSessionState(
        mode: CreationSessionMode.arcExpansion,
        existingBookAnchor: anchor,
        brief: '规划第二卷：深海秘境',
      );
      final restored = CreationSessionState.fromJson(state.toJson());
      expect(restored.mode, CreationSessionMode.arcExpansion);
      expect(restored.existingBookAnchor, equals(anchor));

      final bp = NovelBlueprint(
        titleSuggestion: '不会被改掉的标题',
        characters: [
          BlueprintCharacter(name: '莫烬', role: '主角', goal: '追查秘境'),
          BlueprintCharacter(name: '绯月', role: '新队友', personality: '直爽'),
        ],
        worldbuilding: [
          BlueprintWorld(category: '地点', name: '旧钟楼', content: '不应覆盖手写'),
          BlueprintWorld(category: '地点', name: '深海神殿', content: '潮汐退却时显现'),
        ],
        volumes: [
          BlueprintVolume(
            name: '第二卷：深海秘境',
            outline: '探访沉没神殿的真相',
            chapters: [
              BlueprintChapter(
                title: '第1章 潜航出发',
                detailedOutline: '登上潜航艇',
                foreshadowings: [
                  BlueprintForeshadow(title: '神殿青铜门', detail: '门上有双子星纹章'),
                ],
              ),
            ],
          ),
        ],
      );

      final summary = await CreationSessionEngine.persistExpansionToDb(
        db: db,
        novelId: novelId,
        blueprint: bp,
      );
      expect(summary.volumes, 1);
      expect(summary.chapters, 1);
      expect(summary.characters, 1);
      expect(summary.worldEntries, 1);
      expect(summary.foreshadowings, 1);

      final after = (await repo.loadBundle(novelId))!;
      // Existing title, volume 1, world entry, and character preserved!
      expect(after.novel.title, '原有长篇');
      expect(after.volumes, hasLength(2));
      expect(after.volumes[0].volume.name, '第一卷');
      expect(after.volumes[1].volume.name, '第二卷：深海秘境');
      expect(after.volumes[1].volume.sortOrder, 2);
      expect(after.characters.map((c) => c.name), containsAll(['莫烬', '绯月']));
      expect(
        after.characters.firstWhere((c) => c.name == '莫烬').currentGoal,
        '追查秘境',
      );
      expect(
        after.worldEntries.firstWhere((w) => w.name == '旧钟楼').content,
        '城东最高建筑',
      );
      expect(
        after.foreshadowings.single.plantedVolumeIndex,
        2,
      );
    });
  });
}
