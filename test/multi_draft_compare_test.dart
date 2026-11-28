import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zhiming/core/llm/llm_types.dart';
import 'package:zhiming/core/storage/blob_store.dart';
import 'package:zhiming/domain/writing/draft_candidates.dart';
import 'package:zhiming/features/editor/draft_compare_dialog.dart';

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
  group('temperatureForVariant & draftVariantLabel', () {
    test('offsets temperature smoothly and clamps appropriately', () {
      expect(temperatureForVariant(0.7, 0), 0.7);
      expect(temperatureForVariant(0.7, 1), 0.78);
      expect(temperatureForVariant(0.7, 2), 0.85);
      expect(temperatureForVariant(1.45, 1), 1.5);
      expect(temperatureForVariant(1.45, 2), 1.5);
      expect(temperatureForVariant(1.8, 0), 1.8);
      expect(temperatureForVariant(1.8, 1), 1.8);
      expect(temperatureForVariant(2.5, 0), 2.0);
    });

    test('produces readable Chinese variant labels', () {
      expect(draftVariantLabel(0), '版本 A');
      expect(draftVariantLabel(1), '版本 B');
      expect(draftVariantLabel(2), '版本 C');
      expect(draftVariantLabel(26), '版本 27');
    });
  });

  group('DraftQualityMetrics', () {
    test('analyzes clean prose vs AI-cliche prose and cache hit percent', () {
      const cleanProse =
          '青石板被夜雨敲得发亮，阿砚把油纸伞收在廊下，抖落肩头水珠，转身推开吱呀作响的木门，屋内炭盆还留着半炉暗红的余烬，案几上那封未拆的火漆信静静躺着。';
      final cleanMetrics = DraftQualityMetrics.analyze(
        cleanProse,
        usage: const UsageReport(
          promptTokens: 1000,
          completionTokens: 200,
          cachedTokens: 820,
        ),
      );
      expect(cleanMetrics.proseIssueCount, 0);
      expect(cleanMetrics.charCount, cleanProse.length);
      expect(cleanMetrics.cacheHitPercent, 82);

      const clicheProse =
          '他瞳孔骤然一缩，空气仿佛凝固。这并不是偶然，而是早已注定的安排。众人望着远方缓缓转动的命运的齿轮，夜色渐渐淹没了整座古城的轮廓。';
      final clicheMetrics = DraftQualityMetrics.analyze(clicheProse);
      expect(clicheMetrics.proseIssueCount, greaterThanOrEqualTo(3));
      expect(clicheMetrics.cacheHitPercent, isNull);
    });
  });

  group('DraftBranchStore', () {
    late Directory tempDir;
    late BlobStore blobStore;
    late DraftBranchStore store;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('zhiming_branch_test_');
      blobStore = BlobStore(baseDirOverride: tempDir);
      store = DraftBranchStore(blobStore);
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    ArchivedDraftBranch makeBranch(
      String id, {
      String? content,
      String? reasoning,
      DateTime? createdAt,
    }) {
      return ArchivedDraftBranch(
        id: id,
        chapterId: 'ch-1',
        label: '分支 $id',
        content: content ?? '这是第 $id 版分支的完整测试正文，保留足够的字符长度。',
        sourceMode: 'continue',
        modelName: 'deepseek-chat',
        temperature: 0.78,
        effortLabel: 'Medium',
        reasoningText: reasoning,
        cacheHitPercent: 75,
        proseIssueCount: 1,
        createdAt: createdAt ?? DateTime(2026, 11, 28, 12, 0),
      );
    }

    test('saves, loads newest-first, and truncates huge reasoning', () async {
      final hugeReasoning = '思' * (ArchivedDraftBranch.maxSavedReasoningChars + 500);
      await store.addBranches('ch-1', [
        makeBranch('1', createdAt: DateTime(2026, 11, 28, 10, 0)),
        makeBranch(
          '2',
          reasoning: hugeReasoning,
          createdAt: DateTime(2026, 11, 28, 11, 0),
        ),
      ]);

      final loaded = await store.loadForChapter('ch-1');
      expect(loaded.length, 2);
      expect(loaded.first.id, '2');
      expect(loaded.last.id, '1');
      expect(
        loaded.first.reasoningText!.length,
        lessThanOrEqualTo(ArchivedDraftBranch.maxSavedReasoningChars + 32),
      );
      expect(loaded.first.modelName, 'deepseek-chat');
      expect(loaded.first.cacheHitPercent, 75);
    });

    test('deduplicates trimmed content and caps at 20 per chapter', () async {
      await store.addBranches('ch-1', [
        makeBranch(
          'old',
          content: '相同的分支内容',
          createdAt: DateTime(2026, 11, 28, 9, 0),
        ),
      ]);
      await store.addBranches('ch-1', [
        makeBranch(
          'new',
          content: '  相同的分支内容  ',
          createdAt: DateTime(2026, 11, 28, 10, 0),
        ),
      ]);

      var loaded = await store.loadForChapter('ch-1');
      expect(loaded.length, 1);
      expect(loaded.first.id, 'new');

      final many = [
        for (var i = 0; i < 25; i++)
          makeBranch(
            'b-$i',
            content: '第 $i 条独一无二的分支剧情内容',
            createdAt: DateTime(2026, 11, 28, 12, i),
          ),
      ];
      loaded = await store.addBranches('ch-1', many);
      expect(loaded.length, DraftBranchStore.maxBranchesPerChapter);
      expect(loaded.first.id, 'b-24');
    });

    test('deleting last branch removes underlying blob file', () async {
      await store.addBranches('ch-1', [makeBranch('only')]);
      expect(await blobStore.exists(BlobKinds.draftBranches, 'ch-1'), isTrue);

      final afterDelete = await store.deleteBranch('ch-1', 'only');
      expect(afterDelete, isEmpty);
      expect(await blobStore.exists(BlobKinds.draftBranches, 'ch-1'), isFalse);
    });

    test('corrupt JSON returns empty list gracefully', () async {
      await blobStore.saveText(BlobKinds.draftBranches, 'ch-bad', '{not-json');
      final loaded = await store.loadForChapter('ch-bad');
      expect(loaded, isEmpty);
    });
  });

  group('DraftCompareDialog & DraftBranchArchiveSheet', () {
    List<DraftCandidate> buildTwoCandidates() {
      const textA =
          '他瞳孔骤然一缩，空气仿佛凝固。这并不是巧合，而是命运的齿轮开始转动了，让人不禁心中涌起一股难以言喻的情绪波动，整个大厅的氛围显得格外沉重而压抑。';
      const textB =
          '石阶湿滑，顾言攥紧半截断剑，指节发白。檐角铜铃在穿堂风里叮当撞响，院门外忽然传来马蹄急停的闷声，门栓跟着轻震了一下。';
      final a = DraftCandidate(
        index: 0,
        id: 'cand-a',
        temperature: 0.70,
        modelName: 'test-model',
        text: textA,
        usage: const UsageReport(
          promptTokens: 1000,
          completionTokens: 120,
          cachedTokens: 0,
        ),
      );
      final b = DraftCandidate(
        index: 1,
        id: 'cand-b',
        temperature: 0.78,
        modelName: 'test-model',
        text: textB,
        usage: const UsageReport(
          promptTokens: 1000,
          completionTokens: 140,
          cachedTokens: 900,
        ),
      );
      return [a, b];
    }

    testWidgets(
      'wide desktop viewport renders side-by-side comparison and accepts B',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final candidates = buildTwoCandidates();
        addTearDown(() {
          for (final c in candidates) {
            c.dispose();
          }
        });

        DraftCompareAction? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      result = await showDraftCompareDialog(
                        context,
                        candidates: candidates,
                        isRewrite: false,
                      );
                    },
                    child: const Text('打开对比'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开对比'));
        await tester.pumpAndSettle();

        expect(find.text('多版候选稿对比'), findsOneWidget);
        expect(find.text('版本 A'), findsOneWidget);
        expect(find.text('版本 B'), findsOneWidget);
        expect(find.text('缓存 90%'), findsOneWidget);
        expect(find.text('AI味 0'), findsOneWidget);

        final issuePill = find.textContaining('AI味 ').first;
        await tester.tap(issuePill);
        await tester.pumpAndSettle();
        expect(find.textContaining('• '), findsWidgets);

        final acceptButtons = find.widgetWithText(FilledButton, '采纳此版');
        expect(acceptButtons, findsNWidgets(2));
        await tester.tap(acceptButtons.at(1));
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.kind, DraftCompareActionKind.accept);
        expect(result!.candidateIndex, 1);
        expect(result!.archiveOthers, isTrue);
      },
    );

    testWidgets(
      'narrow mobile viewport switches tabs cleanly with zero overflow',
      (tester) async {
        tester.view.physicalSize = const Size(375, 667);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final candidates = buildTwoCandidates();
        addTearDown(() {
          for (final c in candidates) {
            c.dispose();
          }
        });

        DraftCompareAction? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () async {
                      result = await showDraftCompareDialog(
                        context,
                        candidates: candidates,
                        isRewrite: true,
                        rewriteMode: '润色',
                      );
                    },
                    child: const Text('打开对比'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开对比'));
        await tester.pumpAndSettle();

        expect(find.text('精修候选稿对比（润色）'), findsOneWidget);
        expect(find.widgetWithText(FilledButton, '采纳此版'), findsOneWidget);

        await tester.tap(find.textContaining('版本 B ·'));
        await tester.pumpAndSettle();
        expect(find.text('缓存 90%'), findsOneWidget);

        await tester.tap(find.widgetWithText(TextButton, '存为废稿'));
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.kind, DraftCompareActionKind.archiveSingle);
        expect(result!.candidateIndex, 1);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'DraftBranchArchiveSheet lists, expands, deletes, and appends branches',
      (tester) async {
        final store = DraftBranchStore(_MemoryBlobStore());
        await store.addBranches('ch-sheet', [
          ArchivedDraftBranch(
            id: 'br-1',
            chapterId: 'ch-sheet',
            label: '版本 A · 续写',
            content: '第一条废稿内容，夜雨打在瓦檐上。',
            sourceMode: 'continue',
            reasoningText: '分支思考记录：保持雨夜压抑感。',
            proseIssueCount: 0,
            createdAt: DateTime(2026, 11, 28, 10, 0),
          ),
          ArchivedDraftBranch(
            id: 'br-2',
            chapterId: 'ch-sheet',
            label: '版本 B · 续写',
            content: '第二条 IF 线剧情，主角直接翻墙离开。',
            sourceMode: 'continue',
            proseIssueCount: 0,
            createdAt: DateTime(2026, 11, 28, 11, 0),
          ),
        ]);

        ArchivedDraftBranch? appended;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      showDraftBranchArchiveSheet(
                        context,
                        chapterId: 'ch-sheet',
                        chapterTitle: '第七章 雨夜决断',
                        isOriginal: false,
                        store: store,
                        onAppend: (b) async {
                          appended = b;
                        },
                        onReplaceWithDiff: (_) async {},
                      );
                    },
                    child: const Text('打开废稿箱'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('打开废稿箱'));
        await tester.pumpAndSettle();

        expect(find.text('废稿 / IF 线'), findsOneWidget);
        expect(find.text('版本 B · 续写'), findsOneWidget);
        expect(find.text('版本 A · 续写'), findsOneWidget);

        await tester.tap(find.widgetWithText(TextButton, '展开全文').at(1));
        await tester.pumpAndSettle();
        expect(find.textContaining('思考过程'), findsOneWidget);

        await tester.tap(find.widgetWithText(TextButton, '删除').first);
        await tester.pumpAndSettle();
        final remaining = await store.loadForChapter('ch-sheet');
        expect(remaining.length, 1);
        expect(remaining.first.id, 'br-1');

        await tester.tap(find.widgetWithText(OutlinedButton, '追加到正文'));
        await tester.pumpAndSettle();
        expect(appended?.id, 'br-1');
      },
    );
  });
}
