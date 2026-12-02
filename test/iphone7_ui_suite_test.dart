import 'dart:convert';

import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zhiming/core/database/app_database.dart' hide ScanMeta;
import 'package:zhiming/core/llm/provider_client_factory.dart';
import 'package:zhiming/core/platform/background_keep_alive.dart';
import 'package:zhiming/core/security/api_key_vault.dart';
import 'package:zhiming/core/storage/blob_store.dart';
import 'package:zhiming/core/theme/app_theme.dart';
import 'package:zhiming/domain/models/blueprint_models.dart';
import 'package:zhiming/domain/models/style_models.dart';
import 'package:zhiming/domain/writing/zhuque_detector_service.dart';
import 'package:zhiming/features/assistant/assistant_chat_view.dart';
import 'package:zhiming/features/editor/chapter_editor_widget.dart';
import 'package:zhiming/features/editor/zhuque_detect_sheet.dart';
import 'package:zhiming/features/library/library_page.dart';
import 'package:zhiming/features/outline/outline_and_foreshadow_view.dart';
import 'package:zhiming/features/settings_book/book_settings_view.dart';
import 'package:zhiming/features/style_studio/style_library_page.dart';
import 'package:zhiming/features/workspace/novel_workspace_page.dart';

class _MemoryBlobStore extends BlobStore {
  final Map<String, String> _data = {};

  String _key(String kind, String id) => '$kind/$id';

  @override
  Future<void> saveText(String kind, String id, String text) async {
    _data[_key(kind, id)] = text;
  }

  @override
  Future<String?> loadText(String kind, String id) async =>
      _data[_key(kind, id)];

  @override
  Future<bool> exists(String kind, String id) async =>
      _data.containsKey(_key(kind, id));

  @override
  Future<void> delete(String kind, String id) async {
    _data.remove(_key(kind, id));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const double iPhone7Width = 375.0;
  const double iPhone7Height = 667.0;

  Future<void> flushAsyncAndPump(
    WidgetTester tester, {
    int rounds = 4,
  }) async {
    for (var i = 0; i < rounds; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pump(const Duration(milliseconds: 250));
  }

  Future<void> drainAndCloseDb(WidgetTester tester, AppDatabase db) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 60));
    await tester.runAsync(() => db.close());
  }

  void configureIPhone7(WidgetTester tester) {
    tester.view.physicalSize = const Size(750, 1334); // iPhone 7 @2x -> 375x667
    tester.view.devicePixelRatio = 2.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });
  }

  ProviderRecord sampleProvider() => ProviderRecord(
    id: 'prov-1',
    name: '测试节点',
    baseUrl: 'https://example.com/v1',
    apiKeyId: 'k1',
    modelName: 'deepseek-v4.1-flash',
    temperature: 0.7,
    maxTokens: 4096,
    contextBudgetChars: 64000,
    isDefault: true,
    createdAt: DateTime(2026, 11, 1),
  );

  Widget wrapIPhone7({
    required AppDatabase db,
    required BlobStore blobs,
    required InMemoryApiKeyVault vault,
    required Widget home,
    ProviderRecord? provider,
    double keyboardHeight = 0,
  }) {
    final p = provider ?? sampleProvider();
    return ProviderScope(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        blobStoreProvider.overrideWithValue(blobs),
        apiKeyVaultProvider.overrideWithValue(vault),
        providersStreamProvider.overrideWith((_) => Stream.value([p])),
        defaultProviderProvider.overrideWithValue(p),
      ],
      child: MaterialApp(
        theme: AppThemeBuilder.build(
          const Color(0xFFD4957A),
          Brightness.dark,
          platform: TargetPlatform.iOS,
        ),
        home: MediaQuery(
          data: MediaQueryData(
            size: const Size(iPhone7Width, iPhone7Height),
            devicePixelRatio: 2.0,
            padding: const EdgeInsets.only(top: 20),
            viewPadding: const EdgeInsets.only(top: 20),
            viewInsets: EdgeInsets.only(bottom: keyboardHeight),
          ),
          child: home,
        ),
      ),
    );
  }

  Future<List<FlutterErrorDetails>> captureLayoutErrors(
    Future<void> Function() body,
  ) async {
    final errors = <FlutterErrorDetails>[];
    final prev = FlutterError.onError;
    FlutterError.onError = (details) {
      errors.add(details);
    };
    try {
      await body();
    } finally {
      FlutterError.onError = prev;
    }
    return errors;
  }

  group('iPhone 7 (iOS 15, 375x667) UI Suite', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      BackgroundKeepAliveService.instance.resetForTest();
    });

    testWidgets(
      'AssistantChatView proposal & blueprint cards scroll without squeezing input box even with keyboard open',
      (tester) async {
        configureIPhone7(tester);
        final db = AppDatabase(NativeDatabase.memory());
        final blobs = _MemoryBlobStore();
        final vault = InMemoryApiKeyVault();
        final now = DateTime(2026, 11, 30, 23, 0);

        await tester.runAsync(() async {
          await db.upsertNovel(
            NovelsCompanion.insert(
              id: 'n-prop',
              title: '我希望可以写一个中篇小说关于战败CG的故事',
              synopsis: const Value('单女主双人格中篇'),
              createdAt: now,
              updatedAt: now,
            ),
          );
          await db.upsertChatThread(
            ChatThreadsCompanion.insert(
              id: 't-prop',
              novelId: 'n-prop',
              purpose: 'creation',
              createdAt: now,
            ),
          );
          await db.insertChatMessage(
            ChatMessagesCompanion.insert(
              id: 'm1',
              threadId: 't-prop',
              role: 'user',
              content: '我希望写一个中篇小说，擦边色气为主。',
              createdAt: now,
            ),
          );
          await db.insertChatMessage(
            ChatMessagesCompanion.insert(
              id: 'm2',
              threadId: 't-prop',
              role: 'assistant',
              content: '已收到需求，为你规划了四卷共 66 章的结构提案，请审阅。',
              createdAt: now.add(const Duration(seconds: 2)),
            ),
          );

          final proposingState = CreationSessionState(
            phase: CreationPhase.proposing,
            brief: '我希望写一个中篇小说',
            proposal: StructureProposal(
              concept: '擦边色气（擦边即可）。\n\n## 感情线设定\n'
                  '林安×渊璃为单女主线（绛夜是渊璃分裂体，可视为同一人，姐妹关系）；'
                  '合体状态下可与林安五五开，存在“战败CG”增添情趣；'
                  '林安在恢复期被女主与女二联手压制时，恋爱主动权由二人占据。\n'
                  '第三段补充设定确保概念区在 375x667 小屏上触发滚动限制而不是无限撑爆布局。',
              volumes: [
                ProposedVolume(name: '第一卷：副本地狱与满级之路', chapterCount: 18),
                ProposedVolume(name: '第二卷：S级秘境与雌小鬼龙娘', chapterCount: 18),
                ProposedVolume(name: '第三卷：失落的半身与讨伐之路', chapterCount: 18),
                ProposedVolume(name: '第四卷：终战与甜蜜日常', chapterCount: 12),
              ],
            ),
          );
          await db.saveCreationCache(
            't-prop',
            jsonEncode(proposingState.toJson()),
          );
        });

        final errors = await captureLayoutErrors(() async {
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              home: NovelWorkspacePage(
                novelId: 'n-prop',
                assistantBuilder: (_, nid) => AssistantChatView(novelId: nid),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 5);

          // Proposal card is rendered inside scrollable region, and input bar remains visible & editable!
          expect(find.text('卷章结构提案'), findsOneWidget);
          expect(find.text('确认结构，生成蓝图'), findsOneWidget);

          final inputFinder = find.byType(TextField);
          expect(inputFinder, findsOneWidget);
          final inputRect = tester.getRect(inputFinder);
          expect(inputRect.top, greaterThan(0));
          expect(inputRect.bottom, lessThanOrEqualTo(iPhone7Height));

          final sendRect = tester.getRect(find.byTooltip('发送'));
          expect(sendRect.right, lessThanOrEqualTo(iPhone7Width));
          expect(sendRect.bottom, lessThanOrEqualTo(iPhone7Height));

          // Simulate iOS 15 software keyboard (260pt) open
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              keyboardHeight: 260,
              home: Scaffold(
                resizeToAvoidBottomInset: true,
                appBar: AppBar(title: const Text('立项测试')),
                body: const AssistantChatView(novelId: 'n-prop'),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 4);

          final kbInputRect = tester.getRect(find.byType(TextField));
          expect(kbInputRect.top, greaterThan(0));
          expect(kbInputRect.bottom, lessThanOrEqualTo(iPhone7Height - 260));
          await tester.enterText(find.byType(TextField), '第二卷增加温泉互动剧情');
          await tester.pump();
          expect(find.text('第二卷增加温泉互动剧情'), findsOneWidget);

          // Switch state to blueprintReady and verify BlueprintActionPanel also keeps input box reachable
          final bpState = CreationSessionState(
            phase: CreationPhase.blueprintReady,
            brief: '我希望写一个中篇小说',
            blueprint: NovelBlueprint(
              titleSuggestion: '绯月与双生半身',
              characters: [
                BlueprintCharacter(name: '林安', role: '主角'),
                BlueprintCharacter(name: '渊璃', role: '女主'),
              ],
              volumes: [
                BlueprintVolume(
                  name: '第一卷：副本地狱与满级之路',
                  chapters: [BlueprintChapter(title: '第一章 初入副本')],
                ),
              ],
            ),
          );
          await tester.runAsync(() async {
            await db.saveCreationCache('t-prop', jsonEncode(bpState.toJson()));
          });
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              home: Scaffold(
                appBar: AppBar(title: const Text('蓝图阶段测试')),
                body: const AssistantChatView(
                  key: ValueKey('bp-stage'),
                  novelId: 'n-prop',
                ),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 5);

          expect(find.text('创建作品落库'), findsOneWidget);
          final bpInputRect = tester.getRect(find.byType(TextField));
          expect(bpInputRect.bottom, lessThanOrEqualTo(iPhone7Height));
        });

        expect(errors, isEmpty);
        await drainAndCloseDb(tester, db);
      },
    );

    testWidgets(
      'BookSettingsView top segments, character aliases/badges, and R18 controls fit 375x667 without overflow',
      (tester) async {
        configureIPhone7(tester);
        final db = AppDatabase(NativeDatabase.memory());
        final blobs = _MemoryBlobStore();
        final vault = InMemoryApiKeyVault();
        final now = DateTime(2026, 11, 30, 23, 0);

        await tester.runAsync(() async {
          await db.upsertNovel(
            NovelsCompanion.insert(
              id: 'n-set',
              title: '《诡异降临：开局白捡一只可爱血族少女》',
              synopsis: const Value('都市怪谈冒险故事'),
              r18Enabled: const Value(true),
              createdAt: now,
              updatedAt: now,
            ),
          );
          for (final c in const [
            (
              id: 'c1',
              name: '莫烬',
              aliases: ['狼人', '狼人形态', '莫离', '行商', '狼人莫烬', '狼骑士'],
              personality: '意志坚韧、冷静务实，胆大直觉敏锐，偶有无赖中二一面',
            ),
            (
              id: 'c2',
              name: '小糖果',
              aliases: ['糖果魔女', '小红帽', '大小姐', '糖果', '糖糖', '丫头'],
              personality: '傲娇怕死、嘴硬心软，领地意识强又护家，记仇爱撒娇',
            ),
            (
              id: 'c3',
              name: '妃莉娅',
              aliases: ['白发红瞳女孩', '公主', '白发女孩虚影', '精灵少女', '圣女大人'],
              personality: '温柔善良、受市民尊敬，烂好人从不吞噬灵魂',
            ),
            (
              id: 'c4',
              name: '月莲',
              aliases: ['素莹', '堕落的月莲国公主', '编号15', '公主殿下', '姑奶奶'],
              personality: '傲慢毒舌，残忍享受征服，又对自身变化迷茫',
            ),
          ]) {
            await db.upsertCharacter(
              CharactersCompanion.insert(
                id: c.id,
                novelId: 'n-set',
                name: c.name,
                aliasesJson: Value(jsonEncode(c.aliases)),
                personality: Value(c.personality),
                isSceneRelevant: const Value(true),
              ),
            );
          }
          await db.upsertCharacterRelation(
            CharacterRelationsCompanion.insert(
              id: 'r1',
              novelId: 'n-set',
              sourceCharacterId: 'c1',
              targetCharacterId: 'c2',
              relationType: const Value('盟友'),
              label: '同行护卫',
              updatedAt: now,
            ),
          );
          await db.upsertWorldEntry(
            WorldEntriesCompanion.insert(
              id: 'w1',
              novelId: 'n-set',
              category: '规则',
              name: '血月潮汐与夜魇契约禁忌规则（极长世界观词条测试标题不换行验证）',
              content: const Value('每逢满月，古城街巷禁行。'),
              isAlwaysOn: const Value(true),
            ),
          );
        });

        final errors = await captureLayoutErrors(() async {
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              home: Scaffold(
                appBar: AppBar(title: const Text('设定集测试')),
                body: const BookSettingsView(novelId: 'n-set'),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 5);

          // All 4 segmented tabs fit within 375px width
          for (final label in const ['作品信息', '角色卡', '关系图谱', '世界观']) {
            final finder = find.text(label);
            expect(finder, findsOneWidget);
            final rect = tester.getRect(finder);
            expect(rect.left, greaterThan(0));
            expect(rect.right, lessThan(iPhone7Width));
          }

          // Switch to 角色卡 tab
          await tester.tap(find.text('角色卡'));
          await flushAsyncAndPump(tester, rounds: 3);

          expect(find.text('莫烬'), findsOneWidget);
          expect(find.text('小糖果'), findsOneWidget);
          for (final rect in [
            tester.getRect(find.text('近期活跃').first),
            tester.getRect(find.byTooltip('删除角色').first),
          ]) {
            expect(rect.left, greaterThanOrEqualTo(0));
            expect(rect.right, lessThanOrEqualTo(iPhone7Width));
          }

          // Switch to 关系图谱 tab
          await tester.tap(find.text('关系图谱'));
          await flushAsyncAndPump(tester, rounds: 3);

          // Switch to 世界观 tab
          await tester.tap(find.text('世界观'));
          await flushAsyncAndPump(tester, rounds: 3);
          expect(find.text('常驻'), findsOneWidget);
        });

        expect(errors, isEmpty);
        await drainAndCloseDb(tester, db);
      },
    );

    testWidgets(
      'OutlineAndForeshadowView, ChapterEditorWidget, StyleLibraryPage & LibraryPage fit 375x667 without overflow',
      (tester) async {
        configureIPhone7(tester);
        final db = AppDatabase(NativeDatabase.memory());
        final blobs = _MemoryBlobStore();
        final vault = InMemoryApiKeyVault();
        final now = DateTime(2026, 11, 30, 23, 0);

        await tester.runAsync(() async {
          await db.upsertNovel(
            NovelsCompanion.insert(
              id: 'n-out',
              title: '《超长作品名验证在iPhone7导航与列表卡片中的省略显示表现》',
              r18Enabled: const Value(true),
              createdAt: now,
              updatedAt: now,
            ),
          );
          await db.upsertVolume(
            VolumesCompanion.insert(
              id: 'v1',
              novelId: 'n-out',
              name: '第一卷：副本地狱与满级之路（超长卷标题测试）',
              sortOrder: 1,
            ),
          );
          await db.upsertChapter(
            ChaptersCompanion.insert(
              id: 'ch1',
              volumeId: 'v1',
              title: '第一章 雨夜敲门的少女',
              content: const Value('雨滴砸在窗棂上，莫烬推开门看见了走廊尽头的提灯人。'),
              sortOrder: 1,
              wordCount: const Value(27),
              updatedAt: now,
            ),
          );
          await db.upsertForeshadowing(
            ForeshadowingsCompanion.insert(
              id: 'fs1',
              novelId: 'n-out',
              title: '青铜怀表背后的血族古篆刻痕到底属于哪一位亲王的遗物',
              status: const Value('open'),
              suggestedResolved: const Value(true),
              createdAt: now,
            ),
          );
          await db.upsertStyleProfile(
            StyleProfilesCompanion.insert(
              id: 'st1',
              name: '暗黑冷冽群像高节奏文风模板（超长档案名防溢出测试）',
              payloadJson: StyleProfileData(
                id: 'st1',
                name: '暗黑冷冽群像高节奏文风模板（超长档案名防溢出测试）',
                confidence: 'high',
                fingerprintSummary: '短句推进，零心理独白，动作先于台词。',
                tags: ['冷冽', '动作驱动', '零说教'],
              ).toJsonString(),
              updatedAt: now,
            ),
          );
        });

        final errors = await captureLayoutErrors(() async {
          // 1) OutlineAndForeshadowView across all 3 tabs + AI 规划新卷 button
          var planTapped = 0;
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              home: Scaffold(
                appBar: AppBar(title: const Text('大纲测试')),
                body: OutlineAndForeshadowView(
                  novelId: 'n-out',
                  onPlanNewVolume: () => planTapped++,
                ),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 4);

          expect(find.text('AI 规划新卷'), findsOneWidget);
          await tester.tap(find.text('AI 规划新卷'));
          await tester.pump();
          expect(planTapped, 1);

          for (final label in const ['卷章大纲', '伏笔台账', '故事时间线']) {
            final rect = tester.getRect(find.text(label));
            expect(rect.left, greaterThan(0));
            expect(rect.right, lessThan(iPhone7Width));
          }
          await tester.tap(find.text('伏笔台账'));
          await flushAsyncAndPump(tester, rounds: 3);
          expect(find.text('疑似已回收 · 点此确认'), findsOneWidget);
          await tester.tap(find.text('故事时间线'));
          await flushAsyncAndPump(tester, rounds: 3);

          // 2) ChapterEditorWidget + 260pt keyboard + protection toolbar & deletion recovery banner
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              keyboardHeight: 260,
              home: const Scaffold(
                body: ChapterEditorWidget(novelId: 'n-out', chapterId: 'ch1'),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 4);
          expect(find.text('AI 续写'), findsOneWidget);
          expect(find.byTooltip('撤销上一步 (Ctrl+Z)'), findsOneWidget);
          expect(find.byTooltip('恢复下一步 (Ctrl+Y)'), findsOneWidget);
          expect(find.byTooltip('锁定防误改'), findsOneWidget);

          // 3) StyleLibraryPage & LibraryPage
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              home: const StyleLibraryPage(),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 4);
          expect(find.textContaining('暗黑冷冽群像高节奏'), findsOneWidget);

          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              home: const LibraryPage(),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 4);
          expect(find.textContaining('超长作品名验证'), findsOneWidget);
        });

        expect(errors, isEmpty);
        await drainAndCloseDb(tester, db);
      },
    );

    testWidgets(
      'AssistantChatView writing quick-actions & on-demand arc_expansion flow fit 375x667 without overflow',
      (tester) async {
        configureIPhone7(tester);
        final db = AppDatabase(NativeDatabase.memory());
        final blobs = _MemoryBlobStore();
        final vault = InMemoryApiKeyVault();
        final now = DateTime(2026, 12, 1, 22, 0);

        await tester.runAsync(() async {
          await db.upsertNovel(
            NovelsCompanion.insert(
              id: 'n-exp',
              title: '《长篇续写作品测试新卷共创与快捷引用栏》',
              synopsis: const Value('都市幻想续写'),
              createdAt: now,
              updatedAt: now,
            ),
          );
          await db.upsertVolume(
            VolumesCompanion.insert(
              id: 'v1',
              novelId: 'n-exp',
              name: '第一卷：雾起',
              outline: const Value('第一卷卷纲'),
              sortOrder: 1,
            ),
          );
          await db.upsertChapter(
            ChaptersCompanion.insert(
              id: 'ch1',
              volumeId: 'v1',
              title: '第1章 初遇',
              content: const Value('已有正文'),
              sortOrder: 1,
              updatedAt: now,
            ),
          );
        });

        final errors = await captureLayoutErrors(() async {
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              home: Scaffold(
                appBar: AppBar(title: const Text('助手增强测试')),
                body: const AssistantChatView(novelId: 'n-exp'),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 5);

          // Writing mode shows quick-action chips & top-bar arc planning chip
          expect(find.text('查卷纲'), findsOneWidget);
          expect(find.text('查原文'), findsOneWidget);
          expect(find.text('巡检伏笔'), findsOneWidget);
          expect(find.text('规划新卷'), findsOneWidget);

          // Tap '规划新卷' in top bar to launch on-demand arc_expansion mode
          await tester.tap(find.text('规划新卷'));
          await flushAsyncAndPump(tester, rounds: 4);

          expect(find.text('新卷共创'), findsOneWidget);
          expect(find.text('新卷增量共创已就绪'), findsOneWidget);
          expect(find.text('返回助手'), findsOneWidget);
          expect(find.text('跳过问答直接规划结构'), findsOneWidget);

          final inputRect = tester.getRect(find.byType(TextField));
          expect(inputRect.bottom, lessThanOrEqualTo(iPhone7Height));

          // Keyboard open (260pt) in writing mode keeps TextField visible above keyboard
          await tester.tap(find.text('返回助手'));
          await flushAsyncAndPump(tester, rounds: 4);
          expect(find.text('写作助手'), findsOneWidget);

          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              keyboardHeight: 260,
              home: Scaffold(
                resizeToAvoidBottomInset: true,
                appBar: AppBar(title: const Text('助手键盘测试')),
                body: const AssistantChatView(novelId: 'n-exp'),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 4);
          final kbInput = tester.getRect(find.byType(TextField));
          expect(kbInput.bottom, lessThanOrEqualTo(iPhone7Height - 260));
        });

        expect(errors, isEmpty);
        await drainAndCloseDb(tester, db);
      },
    );

    testWidgets(
      'ChapterEditorWidget undo/redo, deletion-guard banner & locked state fit 375x667 without overflow',
      (tester) async {
        configureIPhone7(tester);
        final db = AppDatabase(NativeDatabase.memory());
        final blobs = _MemoryBlobStore();
        final vault = InMemoryApiKeyVault();
        final now = DateTime(2026, 12, 2, 21, 0);
        final longContent = List.generate(30, (i) => '第$i段旧章正文在灯火下平静铺陈。').join();

        await tester.runAsync(() async {
          await db.upsertNovel(
            NovelsCompanion.insert(
              id: 'n-prot',
              title: '《章节保护小屏适配测试》',
              createdAt: now,
              updatedAt: now,
            ),
          );
          await db.upsertVolume(
            VolumesCompanion.insert(
              id: 'v1',
              novelId: 'n-prot',
              name: '第一卷',
              sortOrder: 1,
            ),
          );
          await db.upsertChapter(
            ChaptersCompanion.insert(
              id: 'ch-prot',
              volumeId: 'v1',
              title: '第1章 防误删小屏测试',
              content: Value(longContent),
              sortOrder: 1,
              wordCount: Value(longContent.length),
              updatedAt: now,
            ),
          );
        });

        final errors = await captureLayoutErrors(() async {
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              home: const Scaffold(
                body: ChapterEditorWidget(
                  novelId: 'n-prot',
                  chapterId: 'ch-prot',
                ),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 4);

          final editorField = find.byWidgetPredicate(
            (w) => w is TextField && w.expands == true,
          );
          await tester.enterText(editorField, '误删残余');
          await flushAsyncAndPump(tester, rounds: 3);
          expect(find.text('一键撤回'), findsOneWidget);
          final btnRect = tester.getRect(find.text('一键撤回'));
          expect(btnRect.right, lessThanOrEqualTo(iPhone7Width));

          await tester.tap(find.text('一键撤回'));
          await tester.pump();
          expect(
            tester.widget<TextField>(editorField).controller!.text,
            longContent,
          );

          await tester.tap(find.byTooltip('锁定防误改'));
          await flushAsyncAndPump(tester, rounds: 3);
          expect(find.text('已锁定'), findsOneWidget);
        });

        expect(errors, isEmpty);
        await drainAndCloseDb(tester, db);
      },
    );

    testWidgets(
      '10. 腾讯朱雀 AI 检测按钮与结果面板在 375x667 下无溢出且可切换筛选',
      (tester) async {
        configureIPhone7(tester);
        SharedPreferences.setMockInitialValues({});
        final db = AppDatabase(NativeDatabase.memory());
        final blobs = _MemoryBlobStore();
        final vault = InMemoryApiKeyVault();
        final now = DateTime(2026, 12, 2, 23, 30);
        final longContent = List.filled(
          25,
          '夜色低垂，旧铁门在风里发出细碎的嘎吱声。他停下脚步，确认四周无人。',
        ).join();

        final cachedReport = ZhuqueDetectionResult(
          confidence: 0.72,
          humanRatio: 0.28,
          aiRatio: 0.48,
          suspectedAiRatio: 0.24,
          segments: [
            ZhuqueSegmentLabel(
              text: longContent.substring(0, 120),
              label: 1,
              conf: 0.91,
              order: 1,
              startPos: 0,
              endPos: 120,
            ),
            ZhuqueSegmentLabel(
              text: longContent.substring(120, 260),
              label: 2,
              conf: 0.56,
              order: 2,
              startPos: 120,
              endPos: 260,
            ),
            ZhuqueSegmentLabel(
              text: longContent.substring(260),
              label: 0,
              conf: 0.14,
              order: 3,
              startPos: 260,
              endPos: longContent.length,
            ),
          ],
          contentType: 0,
          availableUses: 9,
          detectedAt: now,
          analyzedUnits: longContent.length,
        );

        await tester.runAsync(() async {
          final prefs = await SharedPreferences.getInstance();
          await ZhuqueLocalStore.saveTodayRemainingUses(prefs, 9, now: now);
          await ZhuqueLocalStore.saveChapterResult(
            prefs,
            chapterId: 'ch-zq',
            textHash: ZhuqueLocalStore.contentFingerprint(longContent),
            result: cachedReport,
          );
          await db.upsertNovel(
            NovelsCompanion.insert(
              id: 'n-zq',
              title: '朱雀测试小说',
              genre: const Value('悬疑'),
              createdAt: now,
              updatedAt: now,
            ),
          );
          await db.upsertVolume(
            VolumesCompanion.insert(
              id: 'v-zq',
              novelId: 'n-zq',
              name: '第一卷',
              sortOrder: 1,
            ),
          );
          await db.upsertChapter(
            ChaptersCompanion.insert(
              id: 'ch-zq',
              volumeId: 'v-zq',
              title: '第1章 朱雀小屏验证',
              content: Value(longContent),
              sortOrder: 1,
              wordCount: Value(longContent.length),
              updatedAt: now,
            ),
          );
        });

        final errors = await captureLayoutErrors(() async {
          await tester.pumpWidget(
            wrapIPhone7(
              db: db,
              blobs: blobs,
              vault: vault,
              home: const Scaffold(
                body: ChapterEditorWidget(
                  novelId: 'n-zq',
                  chapterId: 'ch-zq',
                ),
              ),
            ),
          );
          await flushAsyncAndPump(tester, rounds: 4);

          expect(find.text('朱雀检测'), findsOneWidget);
          final zqRect = tester.getRect(find.text('朱雀检测'));
          expect(zqRect.right, lessThanOrEqualTo(iPhone7Width));

          await tester.ensureVisible(find.text('朱雀检测'));
          await tester.tap(find.text('朱雀检测'));
          await flushAsyncAndPump(tester, rounds: 4);

          expect(find.byType(ZhuqueDetectSheet), findsOneWidget);
          expect(find.text('72%'), findsOneWidget);
          expect(find.text('全部 (3)'), findsOneWidget);

          await tester.tap(find.text('高危AI (1)'));
          await tester.pump();
          expect(find.text('#1'), findsOneWidget);
          expect(find.text('#3'), findsNothing);
        });

        expect(errors, isEmpty);
        await drainAndCloseDb(tester, db);
      },
    );
  });
}
