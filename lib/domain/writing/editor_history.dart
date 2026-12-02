import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 单条编辑器撤销/重做历史快照（保留光标选区与时间戳）
class EditorHistoryEntry {
  const EditorHistoryEntry({
    required this.text,
    required this.selection,
    required this.timestamp,
    this.label,
  });

  final String text;
  final TextSelection selection;
  final DateTime timestamp;
  final String? label;

  TextEditingValue toValue() {
    final len = text.length;
    final clampedBase = selection.baseOffset.clamp(0, len);
    final clampedExtent = selection.extentOffset.clamp(0, len);
    return TextEditingValue(
      text: text,
      selection: TextSelection(
        baseOffset: clampedBase,
        extentOffset: clampedExtent,
      ),
    );
  }
}

/// 类 Word 文档的智能合并撤销/重做历史栈：
/// - 连续短时间内同向小步输入或连续小步退格自动合并为 1 步（默认 1.2s 时间窗）；
/// - 停顿超时、方向反转（输入↔删除）、换行（Enter）、大幅增删（>=20 字）或程序化替换强制独立成步；
/// - 回退后若产生新编辑自动裁断重做尾部，上限 [maxEntries] 步。
class EditorHistoryStack {
  EditorHistoryStack({
    this.maxEntries = 100,
    this.coalesceWindow = const Duration(milliseconds: 1200),
  });

  final int maxEntries;
  final Duration coalesceWindow;

  final List<EditorHistoryEntry> _entries = [];
  int _cursor = -1;

  bool get canUndo => _cursor > 0;
  bool get canRedo => _cursor >= 0 && _cursor < _entries.length - 1;
  int get undoDepth => _cursor > 0 ? _cursor : 0;
  int get redoDepth => canRedo ? (_entries.length - 1 - _cursor) : 0;
  String? get currentText => _cursor >= 0 ? _entries[_cursor].text : null;

  void reset(TextEditingValue initial, {DateTime? now}) {
    _entries
      ..clear()
      ..add(
        EditorHistoryEntry(
          text: initial.text,
          selection: initial.selection,
          timestamp: now ?? DateTime.now(),
        ),
      );
    _cursor = 0;
  }

  void record(
    TextEditingValue value, {
    bool forceCheckpoint = false,
    String? label,
    DateTime? now,
  }) {
    final ts = now ?? DateTime.now();
    if (_entries.isEmpty || _cursor < 0) {
      reset(value, now: ts);
      return;
    }

    final current = _entries[_cursor];
    if (value.text == current.text) {
      // 正文未变，仅同步最新选区以便撤销回到该步时恢复光标位置
      _entries[_cursor] = EditorHistoryEntry(
        text: current.text,
        selection: value.selection,
        timestamp: current.timestamp,
        label: current.label,
      );
      return;
    }

    if (_cursor < _entries.length - 1) {
      _entries.removeRange(_cursor + 1, _entries.length);
    }

    final canCoalesce = _shouldCoalesce(
      current: current,
      next: value,
      ts: ts,
      forceCheckpoint: forceCheckpoint,
      label: label,
    );

    if (canCoalesce) {
      _entries[_cursor] = EditorHistoryEntry(
        text: value.text,
        selection: value.selection,
        timestamp: ts,
      );
      return;
    }

    _entries.add(
      EditorHistoryEntry(
        text: value.text,
        selection: value.selection,
        timestamp: ts,
        label: label,
      ),
    );
    _cursor++;
    if (_entries.length > maxEntries) {
      _entries.removeAt(0);
      _cursor--;
    }
  }

  bool _shouldCoalesce({
    required EditorHistoryEntry current,
    required TextEditingValue next,
    required DateTime ts,
    required bool forceCheckpoint,
    required String? label,
  }) {
    if (forceCheckpoint || label != null || _cursor <= 0) return false;
    if (current.label != null) return false;

    final prev = _entries[_cursor - 1];
    final prevDelta = current.text.length - prev.text.length;
    final nextDelta = next.text.length - current.text.length;
    if (prevDelta == 0 || nextDelta == 0) return false;

    // 输入↔删除切换必须切出新步骤
    final sameDirection =
        (prevDelta > 0 && nextDelta > 0) || (prevDelta < 0 && nextDelta < 0);
    if (!sameDirection) return false;

    final deltaAbs = nextDelta.abs();
    if (deltaAbs >= 20) return false;

    if (ts.difference(current.timestamp) > coalesceWindow) return false;

    if (_newlineCount(current.text) != _newlineCount(next.text)) return false;

    return true;
  }

  static int _newlineCount(String s) {
    var count = 0;
    for (var i = 0; i < s.length; i++) {
      if (s.codeUnitAt(i) == 10) count++;
    }
    return count;
  }

  TextEditingValue? undo() {
    if (!canUndo) return null;
    _cursor--;
    return _entries[_cursor].toValue();
  }

  TextEditingValue? redo() {
    if (!canRedo) return null;
    _cursor++;
    return _entries[_cursor].toValue();
  }
}

/// 大幅误删风险检测器
abstract final class DeletionGuardAnalyzer {
  static bool isLargeDeletion({
    required String previousText,
    required String nextText,
  }) {
    final prevLen = previousText.length;
    final deleted = prevLen - nextText.length;
    if (deleted <= 0) return false;
    if (prevLen >= 100 && deleted >= 200) return true;
    if (prevLen >= 80 && deleted >= (prevLen * 0.35).ceil()) return true;
    return false;
  }
}

/// 章节只读保护锁（持久化于 SharedPreferences，防止对已完稿章节误触删改）
abstract final class ChapterLockStore {
  static const String _kLockedChapterIds = 'editor.lockedChapterIds';

  static Future<Set<String>> loadAll() async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(_kLockedChapterIds) ?? const [];
    return list.toSet();
  }

  static Future<bool> isLocked(String chapterId) async {
    final set = await loadAll();
    return set.contains(chapterId);
  }

  static Future<void> setLocked(String chapterId, bool locked) async {
    final prefs = await SharedPreferences.getInstance();
    final set = (prefs.getStringList(_kLockedChapterIds) ?? const []).toSet();
    if (locked) {
      set.add(chapterId);
    } else {
      set.remove(chapterId);
    }
    await prefs.setStringList(_kLockedChapterIds, set.toList());
  }
}
