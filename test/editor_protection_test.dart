import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zhiming/core/database/app_database.dart' hide ScanMeta;
import 'package:zhiming/core/llm/provider_client_factory.dart';
import 'package:zhiming/core/security/api_key_vault.dart';
import 'package:zhiming/core/storage/blob_store.dart';
import 'package:zhiming/domain/writing/editor_history.dart';
import 'package:zhiming/features/editor/chapter_editor_widget.dart';

class _MemBlobStore extends BlobStore {
  final Map<String, String> _data = {};

  @override
  Future<void> saveText(String kind, String id, String text) async =>
      _data['$kind/$id'] = text;

  @override
  Future<String?> loadText(String kind, String id) async => _data['$kind/$id'];

  @override
  Future<bool> exists(String kind, String id) async =>
      _data.containsKey('$kind/$id');

  @override
  Future<void> delete(String kind, String id) async =>
      _data.remove('$kind/$id');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
    await tester.pump(const Duration(milliseconds: 200));
  }

  Future<void> drainAndCloseDb(WidgetTester tester, AppDatabase db) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 60));
    await tester.runAsync(() => db.close());
  }

  group('EditorHistoryStack, DeletionGuardAnalyzer & ChapterLockStore', () {
    test('coalesces rapid small edits, splits on pause/newline/reversal/large delta, and truncates redo on branch', () {
      final t0 = DateTime(2026, 12, 2, 10, 0, 0);
      final stack = EditorHistoryStack(maxEntries: 5);
      stack.reset(
        const TextEditingValue(
          text: '正文起点',
          selection: TextSelection.collapsed(offset: 4),
        ),
        now: t0,
      );
      expect(stack.canUndo, isFalse);
      expect(stack.canRedo, isFalse);

      // First typing creates step 1 (never merged into initial checkpoint 0)
      stack.record(
        const TextEditingValue(
          text: '正文起点A',
          selection: TextSelection.collapsed(offset: 5),
        ),
        now: t0.add(const Duration(milliseconds: 200)),
      );
      expect(stack.undoDepth, 1);

      // Subsequent rapid small typing within coalesceWindow merges into step 1
      stack.record(
        const TextEditingValue(
          text: '正文起点AB',
          selection: TextSelection.collapsed(offset: 6),
        ),
        now: t0.add(const Duration(milliseconds: 400)),
      );
      expect(stack.undoDepth, 1);
      expect(stack.currentText, '正文起点AB');

      // Pause > 1.2s starts a new step
      stack.record(
        const TextEditingValue(
          text: '正文起点ABC',
          selection: TextSelection.collapsed(offset: 7),
        ),
        now: t0.add(const Duration(seconds: 3)),
      );
      expect(stack.undoDepth, 2);

      // Reversal from insert to delete starts a new step
      stack.record(
        const TextEditingValue(
          text: '正文起点AB',
          selection: TextSelection.collapsed(offset: 6),
        ),
        now: t0.add(const Duration(seconds: 3, milliseconds: 200)),
      );
      expect(stack.undoDepth, 3);

      // Newline forces checkpoint even within window
      stack.record(
        const TextEditingValue(
          text: '正文起点AB\n',
          selection: TextSelection.collapsed(offset: 7),
        ),
        now: t0.add(const Duration(seconds: 3, milliseconds: 400)),
      );
      expect(stack.undoDepth, 4);

      // Undo & Redo cycle
      expect(stack.undo()!.text, '正文起点AB');
      expect(stack.undo()!.text, '正文起点ABC');
      expect(stack.redoDepth, 2);
      expect(stack.redo()!.text, '正文起点AB');
      expect(stack.redo()!.text, '正文起点AB\n');
      expect(stack.canRedo, isFalse);

      // Editing after undo discards redo tail
      expect(stack.undo()!.text, '正文起点AB');
      expect(stack.undo()!.text, '正文起点ABC');
      stack.record(
        const TextEditingValue(
          text: '正文起点XYZ',
          selection: TextSelection.collapsed(offset: 7),
        ),
        now: t0.add(const Duration(seconds: 6)),
        forceCheckpoint: true,
      );
      expect(stack.canRedo, isFalse);

      // Respects maxEntries cap cleanly
      for (var i = 0; i < 10; i++) {
        stack.record(
          TextEditingValue(text: '步$i'),
          forceCheckpoint: true,
        );
      }
      expect(stack.undoDepth, 4); // maxEntries == 5 -> indices 0..4
      expect(stack.undo()!.text, '步8');
    });

    test('DeletionGuardAnalyzer detects large deletion thresholds accurately', () {
      final base300 = List.filled(300, '字').join();
      expect(
        DeletionGuardAnalyzer.isLargeDeletion(
          previousText: base300,
          nextText: base300.substring(0, 290), // -10 chars -> small edit
        ),
        isFalse,
      );
      expect(
        DeletionGuardAnalyzer.isLargeDeletion(
          previousText: base300,
          nextText: base300.substring(0, 90), // -210 chars >= 200 -> true
        ),
        isTrue,
      );

      final base100 = List.filled(100, '文').join();
      expect(
        DeletionGuardAnalyzer.isLargeDeletion(
          previousText: base100,
          nextText: base100.substring(0, 60), // -40 chars = 40% of 100 -> true
        ),
        isTrue,
      );

      expect(
        DeletionGuardAnalyzer.isLargeDeletion(
          previousText: '短短十个字的句子内容。',
          nextText: '短短', // short doc < 80 chars -> false
        ),
        isFalse,
      );
    });

    test('ChapterLockStore persists lock states in SharedPreferences', () async {
      SharedPreferences.setMockInitialValues({});
      expect(await ChapterLockStore.isLocked('ch-1'), isFalse);

      await ChapterLockStore.setLocked('ch-1', true);
      await ChapterLockStore.setLocked('ch-2', true);
      expect(await ChapterLockStore.isLocked('ch-1'), isTrue);
      expect(await ChapterLockStore.loadAll(), {'ch-1', 'ch-2'});

      await ChapterLockStore.setLocked('ch-1', false);
      expect(await ChapterLockStore.isLocked('ch-1'), isFalse);
      expect(await ChapterLockStore.isLocked('ch-2'), isTrue);
    });
  });

  group('ChapterEditorWidget Protection Integration', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    testWidgets(
      'supports Undo/Redo, auto deletion-guard snapshots with 1-click restore, and persistent chapter lock',
      (tester) async {
        final db = AppDatabase(NativeDatabase.memory());
        final blobs = _MemBlobStore();
        final vault = InMemoryApiKeyVault();
        final now = DateTime(2026, 12, 2, 20, 0);
        final originalText = List.generate(40, (i) => '第$i句旧日钟楼回响在浓雾里。').join();

        await tester.runAsync(() async {
          await db.upsertNovel(
            NovelsCompanion.insert(
              id: 'n-ed',
              title: '保护测试书',
              createdAt: now,
              updatedAt: now,
            ),
          );
          await db.upsertVolume(
            VolumesCompanion.insert(
              id: 'v1',
              novelId: 'n-ed',
              name: '第一卷',
              sortOrder: 1,
            ),
          );
          await db.upsertChapter(
            ChaptersCompanion.insert(
              id: 'ch-ed',
              volumeId: 'v1',
              title: '第一章 雨夜钟声',
              content: Value(originalText),
              sortOrder: 1,
              wordCount: Value(originalText.length),
              updatedAt: now,
            ),
          );
        });

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              appDatabaseProvider.overrideWithValue(db),
              blobStoreProvider.overrideWithValue(blobs),
              apiKeyVaultProvider.overrideWithValue(vault),
              providersStreamProvider.overrideWith((_) => Stream.value(const [])),
              defaultProviderProvider.overrideWithValue(null),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: ChapterEditorWidget(novelId: 'n-ed', chapterId: 'ch-ed'),
              ),
            ),
          ),
        );
        await flushAsyncAndPump(tester, rounds: 5);

        // 1) Normal edit -> Undo -> Redo
        final editorField = find.byWidgetPredicate(
          (w) => w is TextField && w.expands == true,
        );
        expect(editorField, findsOneWidget);

        await tester.enterText(editorField, '$originalText新增尾部段落。');
        await tester.pump();
        expect(find.textContaining('新增尾部段落。'), findsOneWidget);

        // Tap Undo toolbar button -> reverts back to originalText
        await tester.tap(find.byTooltip('撤销上一步 (Ctrl+Z)'));
        await tester.pump();
        expect(find.textContaining('新增尾部段落。'), findsNothing);
        expect(
          tester.widget<TextField>(editorField).controller!.text,
          originalText,
        );

        // Tap Redo toolbar button -> restores added text
        await tester.tap(find.byTooltip('恢复下一步 (Ctrl+Y)'));
        await tester.pump();
        expect(
          tester.widget<TextField>(editorField).controller!.text,
          '$originalText新增尾部段落。',
        );

        // Undo again back to clean baseline before testing large deletion
        await tester.tap(find.byTooltip('撤销上一步 (Ctrl+Z)'));
        await tester.pump();

        // 2) Accidental large deletion triggers banner + auto_delete_guard snapshot + 1-click restore
        await tester.enterText(editorField, '不小心全删只剩这几个字');
        await flushAsyncAndPump(tester, rounds: 4);

        expect(find.textContaining('检测到正文减少'), findsOneWidget);
        expect(find.text('一键撤回'), findsOneWidget);

        final snaps = await tester.runAsync(() => db.getSnapshots('ch-ed'));
        expect(
          snaps!.any((s) => s.triggerType == 'auto_delete_guard'),
          isTrue,
        );

        await tester.tap(find.text('一键撤回'));
        await tester.pump();
        expect(
          tester.widget<TextField>(editorField).controller!.text,
          originalText,
        );
        expect(find.text('一键撤回'), findsNothing);

        // 3) Ctrl+Z / Ctrl+Y shortcut sanity check
        await tester.enterText(editorField, '${originalText}A');
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(
          tester.widget<TextField>(editorField).controller!.text,
          originalText,
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyY);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(
          tester.widget<TextField>(editorField).controller!.text,
          '${originalText}A',
        );

        // 4) Chapter Lock -> readOnly + locked badge + persisted across rebuild -> Unlock
        await tester.tap(find.byTooltip('锁定防误改'));
        await flushAsyncAndPump(tester, rounds: 3);
        expect(find.text('已锁定'), findsOneWidget);
        expect(tester.widget<TextField>(editorField).readOnly, isTrue);
        expect(find.textContaining('本章已锁定只读'), findsOneWidget);

        // Rebuild widget cleanly and confirm lock is loaded from SharedPreferences
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              appDatabaseProvider.overrideWithValue(db),
              blobStoreProvider.overrideWithValue(blobs),
              apiKeyVaultProvider.overrideWithValue(vault),
              providersStreamProvider.overrideWith((_) => Stream.value(const [])),
              defaultProviderProvider.overrideWithValue(null),
            ],
            child: const MaterialApp(
              home: Scaffold(
                body: ChapterEditorWidget(
                  key: ValueKey('reloaded-locked'),
                  novelId: 'n-ed',
                  chapterId: 'ch-ed',
                ),
              ),
            ),
          ),
        );
        await flushAsyncAndPump(tester, rounds: 4);
        expect(find.text('已锁定'), findsOneWidget);
        expect(tester.widget<TextField>(editorField).readOnly, isTrue);

        // Unlock restores editing
        await tester.tap(find.byTooltip('解锁编辑'));
        await flushAsyncAndPump(tester, rounds: 3);
        expect(find.text('已锁定'), findsNothing);
        expect(tester.widget<TextField>(editorField).readOnly, isFalse);

        await drainAndCloseDb(tester, db);
      },
    );
  });
}
