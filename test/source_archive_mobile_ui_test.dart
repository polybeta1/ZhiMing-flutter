import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:zhiming/core/database/app_database.dart' hide ScanMeta;
import 'package:zhiming/core/storage/blob_store.dart';
import 'package:zhiming/domain/models/source_profile_models.dart';
import 'package:zhiming/features/source_archive/source_library_page.dart';
import 'package:zhiming/features/source_archive/source_profile_detail_dialog.dart';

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

  @override
  Future<T> withTemporarilyRemoved<T>(
    List<(String, String)> references,
    Future<T> Function() action,
  ) async {
    final removed = <String, String>{};
    for (final (kind, id) in references) {
      final k = _key(kind, id);
      if (_data.containsKey(k)) {
        removed[k] = _data.remove(k)!;
      }
    }
    try {
      return await action();
    } catch (_) {
      _data.addAll(removed);
      rethrow;
    }
  }
}

void main() {
  testWidgets(
    'SourceProfileDetailDialog lays out cleanly on 375x667 without text crushing or overflow',
    (tester) async {
      tester.view.physicalSize = const Size(375, 667);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final profile = SourceNovelProfileData(
        id: 'sp-mobile',
        title: '诡异降临：开局白捡一只可爱血族少女',
        author: '测试作者',
        meta: const ScanMeta(totalChapters: 250),
        scanState: const ScanState(
          totalChunks: 3,
          doneChunks: 3,
          tokensIn: 27300,
          tokensOut: 6800,
        ),
        characters: const [
          CanonCharacter(
            name: '莫烬',
            aliases: ['姓莫的', '狼人青年', '新晋进化者', '小偷（爱丽丝称呼）'],
            oneLine: '男，失忆重生的生者行商，被爱丽丝追猎的“小偷”。',
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => SourceProfileDetailDialog(
                  initialProfile: profile,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);

      final statsFinder = find.text('3 块 · Token 27.3k 入 / 6.8k 出');
      expect(statsFinder, findsOneWidget);
      expect(tester.getSize(statsFinder).width, greaterThan(120));

      for (final finder in [
        find.text('绑定文风'),
        find.text('同人立项'),
        find.text('以此续写'),
        find.byTooltip('删除档案'),
        find.byTooltip('关闭'),
        find.byTooltip('删除人物'),
      ]) {
        expect(finder, findsOneWidget);
        final center = tester.getCenter(finder);
        expect(center.dx, greaterThan(0));
        expect(center.dx, lessThan(375));
      }
    },
  );

  testWidgets(
    'SourceLibraryPage exposes direct delete button on mobile cards and deletes profile cleanly',
    (tester) async {
      tester.view.physicalSize = const Size(375, 667);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase(NativeDatabase.memory());
      final blobs = _MemoryBlobStore();

      final p1 = SourceNovelProfileData(
        id: 'sp-1',
        title: '诡异降临：开局白捡一只可爱血族少女',
        meta: const ScanMeta(totalChapters: 250),
        scanState: const ScanState(tokensIn: 27300, tokensOut: 6800),
      );
      final p2 = SourceNovelProfileData(
        id: 'sp-2',
        title: '第二本原作测试档案',
        meta: const ScanMeta(totalChapters: 120),
        scanState: const ScanState(tokensIn: 12000, tokensOut: 4000),
      );
      await db.upsertSourceProfile(
        SourceProfilesCompanion.insert(
          id: p1.id,
          title: p1.title,
          author: const Value('作者甲'),
          payloadJson: p1.toJsonString(),
          createdAt: DateTime(2026, 11, 28, 12, 0),
        ),
      );
      await db.upsertSourceProfile(
        SourceProfilesCompanion.insert(
          id: p2.id,
          title: p2.title,
          author: const Value('作者乙'),
          payloadJson: p2.toJsonString(),
          createdAt: DateTime(2026, 11, 28, 13, 0),
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            appDatabaseProvider.overrideWithValue(db),
            blobStoreProvider.overrideWithValue(blobs),
          ],
          child: const MaterialApp(home: SourceLibraryPage()),
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.text('原作库'), findsOneWidget);
      expect(find.byTooltip('删除档案'), findsNWidgets(2));

      await tester.tap(find.byTooltip('删除档案').first);
      await tester.pumpAndSettle();
      expect(find.textContaining('原作档案？'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();

      expect(find.byTooltip('删除档案'), findsOneWidget);
      final remaining = await db.getSourceProfiles();
      expect(remaining.length, 1);
      expect(remaining.single.id, 'sp-1');
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 50));
      await db.close();
    },
  );
}
