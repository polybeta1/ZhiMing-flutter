import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

/// 腾讯朱雀文本 AI 检测模型与协议错误类型。
enum ZhuqueErrorCode {
  textTooShort,
  captchaCancelled,
  captchaFailed,
  quotaExceeded,
  timeout,
  connectionFailed,
  serverFailed,
}

/// 腾讯朱雀文本 AI 检测异常，包含对外友好的中文提示。
class ZhuqueException implements Exception {
  const ZhuqueException(this.code, this.message);

  final ZhuqueErrorCode code;
  final String message;

  @override
  String toString() => message;
}

/// 腾讯朱雀人机验证码（TCaptcha）前端回调凭证。
class ZhuqueCaptchaResult {
  const ZhuqueCaptchaResult({required this.ticket, required this.randstr});

  final String ticket;
  final String randstr;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'ticket': ticket,
    'randstr': randstr,
  };
}

/// 朱雀检测结果中的单段标注信息（`segment_labels`）。
class ZhuqueSegmentLabel {
  const ZhuqueSegmentLabel({
    required this.text,
    required this.label,
    required this.conf,
    required this.order,
    required this.startPos,
    required this.endPos,
  });

  final String text;

  /// `0` = 人工特征（非AI），`1` = AI特征，`2` = 疑似AI。
  final int label;
  final double conf;
  final int order;
  final int startPos;
  final int endPos;

  bool get isHuman => label == 0;
  bool get isHighAi => label == 1;
  bool get isSuspectedAi => label == 2;
  bool get isAiRisk => label == 1 || label == 2;

  String get labelText => switch (label) {
    1 => 'AI特征',
    2 => '疑似AI',
    _ => '人工特征',
  };

  String get explanation => switch (label) {
    1 => '该片段内容在多个维度上与 AI 文本特征相符，如语言模式化、结构高度规整、情感色彩相对较弱等。',
    2 => '该片段内容有部分表达模式与 AI 文本相似，仍需结合语境综合判断，非确定结果。',
    _ => '该片段内容在语言表达、思维逻辑和细节把握等方面，更符合人类创作习惯。',
  };

  Map<String, dynamic> toJson() => <String, dynamic>{
    'text': text,
    'label': label,
    'conf': conf,
    'order': order,
    'position': <int>[startPos, endPos],
  };

  factory ZhuqueSegmentLabel.fromJson(Map<String, dynamic> json) {
    final pos = json['position'];
    var start = 0;
    var end = 0;
    if (pos is List && pos.length >= 2) {
      start = (pos[0] as num?)?.toInt() ?? 0;
      end = (pos[1] as num?)?.toInt() ?? 0;
    }
    return ZhuqueSegmentLabel(
      text: (json['text'] ?? '').toString(),
      label: (json['label'] as num?)?.toInt() ?? 0,
      conf: (json['conf'] as num?)?.toDouble() ?? 0.0,
      order: (json['order'] as num?)?.toInt() ?? 0,
      startPos: start,
      endPos: end,
    );
  }
}

/// 腾讯朱雀文本 AI 检测完整报告。
class ZhuqueDetectionResult {
  const ZhuqueDetectionResult({
    required this.confidence,
    required this.humanRatio,
    required this.aiRatio,
    required this.suspectedAiRatio,
    required this.segments,
    required this.contentType,
    this.availableUses,
    this.feedbackToken,
    required this.detectedAt,
    required this.analyzedUnits,
  });

  final double confidence;
  final double humanRatio;
  final double aiRatio;
  final double suspectedAiRatio;
  final List<ZhuqueSegmentLabel> segments;
  final int contentType;
  final int? availableUses;
  final String? feedbackToken;
  final DateTime detectedAt;
  final int analyzedUnits;

  int get aiPercent => (confidence * 100).round().clamp(0, 100);

  String get verdictTitle {
    if (aiPercent == 100) return '未发现明显的人工创作特征';
    if (aiPercent >= 50) return '人工创作特征较弱';
    return '人工创作特征显著';
  }

  String get riskTag {
    if (aiPercent >= 70) return '高AI浓度';
    if (aiPercent >= 40) return '中AI浓度';
    return '低AI浓度';
  }

  List<ZhuqueSegmentLabel> get riskSegments =>
      segments.where((s) => s.isAiRisk).toList();

  List<ZhuqueSegmentLabel> get highAiSegments =>
      segments.where((s) => s.isHighAi).toList();

  Map<String, dynamic> toJson() => <String, dynamic>{
    'confidence': confidence,
    'labels_ratio': <String, double>{
      '0': humanRatio,
      '1': aiRatio,
      '2': suspectedAiRatio,
    },
    'segment_labels': segments.map((e) => e.toJson()).toList(),
    'content_type': contentType,
    if (availableUses != null) 'availableUses': availableUses,
    if (feedbackToken != null) 'feedback_token': feedbackToken,
    'detected_at': detectedAt.toIso8601String(),
    'analyzed_units': analyzedUnits,
  };

  factory ZhuqueDetectionResult.fromJson(Map<String, dynamic> json) {
    final ratios = json['labels_ratio'];
    var human = 0.0;
    var ai = 0.0;
    var suspected = 0.0;
    if (ratios is Map) {
      human = (ratios['0'] as num?)?.toDouble() ?? 0.0;
      ai = (ratios['1'] as num?)?.toDouble() ?? 0.0;
      suspected = (ratios['2'] as num?)?.toDouble() ?? 0.0;
    }
    final rawSegments = json['segment_labels'];
    final parsedSegments = <ZhuqueSegmentLabel>[];
    if (rawSegments is List) {
      for (final item in rawSegments) {
        if (item is Map<String, dynamic>) {
          parsedSegments.add(ZhuqueSegmentLabel.fromJson(item));
        } else if (item is Map) {
          parsedSegments.add(
            ZhuqueSegmentLabel.fromJson(Map<String, dynamic>.from(item)),
          );
        }
      }
    }
    final rawTime = json['detected_at']?.toString();
    final detectedAt =
        (rawTime != null ? DateTime.tryParse(rawTime) : null) ?? DateTime.now();

    return ZhuqueDetectionResult(
      confidence: (json['confidence'] as num?)?.toDouble() ?? 0.0,
      humanRatio: human,
      aiRatio: ai,
      suspectedAiRatio: suspected,
      segments: parsedSegments,
      contentType: (json['content_type'] as num?)?.toInt() ?? 0,
      availableUses: (json['availableUses'] as num?)?.toInt(),
      feedbackToken: json['feedback_token']?.toString(),
      detectedAt: detectedAt,
      analyzedUnits: (json['analyzed_units'] as num?)?.toInt() ?? 0,
    );
  }

  factory ZhuqueDetectionResult.fromServerJson(
    Map<String, dynamic> map, {
    required int analyzedUnits,
    DateTime? detectedAt,
  }) {
    final normalized = Map<String, dynamic>.from(map);
    normalized['detected_at'] = (detectedAt ?? DateTime.now())
        .toIso8601String();
    normalized['analyzed_units'] = analyzedUnits;
    return ZhuqueDetectionResult.fromJson(normalized);
  }
}

/// 朱雀检测实时阶段状态。
enum ZhuqueDetectionPhase {
  connecting,
  handshaked,
  waitingCaptcha,
  verifyingCaptcha,
  analyzing,
  queued,
  completed,
}

/// 朱雀检测实时进度事件。
class ZhuqueProgressEvent {
  const ZhuqueProgressEvent({
    required this.phase,
    this.message,
    this.availableUses,
    this.queueRemaining,
  });

  final ZhuqueDetectionPhase phase;
  final String? message;
  final int? availableUses;
  final int? queueRemaining;
}

/// 可注入的 WebSocket 连接抽象（便于在纯 Dart 测试中模拟 HAR 帧流）。
abstract class ZhuqueWsConnection {
  Stream<String> get messages;
  void sendText(String payload);
  Future<void> close();
  bool get isClosed;
}

typedef ZhuqueWsConnector =
    Future<ZhuqueWsConnection> Function(Uri uri, Map<String, dynamic> headers);

class _IoZhuqueWsConnection implements ZhuqueWsConnection {
  _IoZhuqueWsConnection(this._socket) {
    _socket.pingInterval = const Duration(seconds: 20);
    _sub = _socket.listen(
      (event) {
        if (event is String && !_controller.isClosed) {
          _controller.add(event);
        } else if (event is List<int> && !_controller.isClosed) {
          _controller.add(utf8.decode(event, allowMalformed: true));
        }
      },
      onError: (Object err, StackTrace st) {
        if (!_controller.isClosed) {
          _controller.addError(err, st);
        }
      },
      onDone: () {
        _closed = true;
        if (!_controller.isClosed) {
          unawaited(_controller.close());
        }
      },
    );
  }

  final WebSocket _socket;
  final _controller = StreamController<String>.broadcast();
  late final StreamSubscription<dynamic> _sub;
  bool _closed = false;

  @override
  Stream<String> get messages => _controller.stream;

  @override
  bool get isClosed => _closed || _socket.readyState != WebSocket.open;

  @override
  void sendText(String payload) {
    if (_closed) {
      throw const ZhuqueException(
        ZhuqueErrorCode.connectionFailed,
        'WebSocket 连接已关闭',
      );
    }
    _socket.add(payload);
  }

  @override
  Future<void> close() async {
    _closed = true;
    await _sub.cancel();
    try {
      await _socket.close();
    } catch (_) {}
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}

/// 腾讯朱雀文本 AI 检测客户端（协议与 `matrix.tencent.com/ai-detect/ai_gen` 一致）。
///
/// 严格交互协议（基于真实 HAR 抓包及前端逻辑）：
/// 1. 校验字数 >= 350（中文按字、英文连续单词按 1 计）。
/// 2. 建立 `wss://matrix.tencent.com/ai_gen_txt_server/getClassify`。
/// 3. 发送 `{"fp": <32位指纹>}`，接收 `{"status": "success", "availableUses": ...}`。
/// 4. 挂起等待用户在可见 WebView 中手动完成 `TencentCaptcha`（AppId `2089775896`）。
/// 5. 如等待验证码期间连接断开，自动重连并重发 `{"fp": ...}` 握手。
/// 6. 发送 `{"ticket": ..., "randstr": ...}`，校验服务端返回 `code == "1" && evil_level == "0"`。
/// 7. 发送 `{"text": ...}`，处理可能的 `waiting` 排队帧直至 `status == "success"` 含 `confidence`。
class ZhuqueDetectorService {
  ZhuqueDetectorService({
    ZhuqueWsConnector? connector,
    this.handshakeTimeout = const Duration(seconds: 15),
    this.detectTimeout = const Duration(seconds: 45),
  }) : _connector = connector ?? _defaultConnect;

  static const String wsEndpoint =
      'wss://matrix.tencent.com/ai_gen_txt_server/getClassify';
  static const String origin = 'https://matrix.tencent.com';
  static const String refererBaseUrl =
      'https://matrix.tencent.com/ai-detect/ai_gen';
  static const String tcaptchaAppId = '2089775896';
  static const int minTextUnits = 350;
  static const String defaultUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  final ZhuqueWsConnector _connector;
  final Duration handshakeTimeout;
  final Duration detectTimeout;

  static Future<ZhuqueWsConnection> _defaultConnect(
    Uri uri,
    Map<String, dynamic> headers,
  ) async {
    final socket = await WebSocket.connect(
      uri.toString(),
      headers: headers,
    ).timeout(const Duration(seconds: 15));
    return _IoZhuqueWsConnection(socket);
  }

  /// 与朱雀前端 `getTextLength` 完全一致的计数口径：
  /// 按空白符分词，纯英文字母序列记作 1 个词，其余字符按字数累加。
  static int countTextUnits(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return 0;
    final tokens = trimmed.split(RegExp(r'\s+'));
    final asciiWord = RegExp(r'^[a-zA-Z]+$');
    var total = 0;
    for (final token in tokens) {
      if (token.isEmpty) continue;
      total += asciiWord.hasMatch(token) ? 1 : token.length;
    }
    return total;
  }

  Future<ZhuqueDetectionResult> detect({
    required String text,
    required String fp,
    required Future<ZhuqueCaptchaResult?> Function() requestCaptcha,
    void Function(ZhuqueProgressEvent event)? onProgress,
  }) async {
    final units = countTextUnits(text);
    if (units < minTextUnits) {
      throw ZhuqueException(
        ZhuqueErrorCode.textTooShort,
        '腾讯朱雀检测要求文本长度至少 $minTextUnits 字（当前 $units 字）',
      );
    }

    onProgress?.call(
      const ZhuqueProgressEvent(
        phase: ZhuqueDetectionPhase.connecting,
        message: '正在连接朱雀检测服务…',
      ),
    );

    _WsJsonReader? reader;
    try {
      reader = await _connectAndHandshake(fp);
      final availableUses = reader.lastAvailableUses;
      if (availableUses != null && availableUses <= 0) {
        throw const ZhuqueException(
          ZhuqueErrorCode.quotaExceeded,
          '今日朱雀免费检测次数已用完，请明日再试',
        );
      }

      onProgress?.call(
        ZhuqueProgressEvent(
          phase: ZhuqueDetectionPhase.handshaked,
          message: availableUses != null
              ? '已连接（今日剩余 $availableUses 次）'
              : '已连接朱雀服务',
          availableUses: availableUses,
        ),
      );

      onProgress?.call(
        ZhuqueProgressEvent(
          phase: ZhuqueDetectionPhase.waitingCaptcha,
          message: '请手动完成人机验证…',
          availableUses: availableUses,
        ),
      );

      final captcha = await requestCaptcha();
      if (captcha == null || captcha.ticket.trim().isEmpty) {
        throw const ZhuqueException(
          ZhuqueErrorCode.captchaCancelled,
          '已取消人机验证',
        );
      }

      onProgress?.call(
        ZhuqueProgressEvent(
          phase: ZhuqueDetectionPhase.verifyingCaptcha,
          message: '正在核验人机凭证…',
          availableUses: availableUses,
        ),
      );

      if (reader.isClosed) {
        await reader.dispose();
        reader = await _connectAndHandshake(fp);
      }

      reader.sendJson(<String, dynamic>{
        'ticket': captcha.ticket,
        'randstr': captcha.randstr,
      });

      final verifyFrame = await reader.nextJson(timeout: handshakeTimeout);
      final statusAfterVerify = verifyFrame['status']?.toString();
      if (statusAfterVerify == 'limited') {
        throw const ZhuqueException(
          ZhuqueErrorCode.quotaExceeded,
          '今日朱雀免费检测次数已用完，请明日再试',
        );
      }
      final code = verifyFrame['code']?.toString();
      final evilLevel = verifyFrame['evil_level']?.toString();
      if (code != '1' || evilLevel != '0') {
        final errMsg = verifyFrame['msg']?.toString();
        throw ZhuqueException(
          ZhuqueErrorCode.captchaFailed,
          (errMsg != null && errMsg.isNotEmpty && errMsg != 'OK')
              ? '人机验证未通过：$errMsg'
              : '人机验证未通过，请重试',
        );
      }

      onProgress?.call(
        ZhuqueProgressEvent(
          phase: ZhuqueDetectionPhase.analyzing,
          message: '验证通过，正在提交分析正文…',
          availableUses: availableUses,
        ),
      );

      reader.sendJson(<String, dynamic>{'text': text});

      while (true) {
        final frame = await reader.nextJson(timeout: detectTimeout);
        final status = frame['status']?.toString();
        if (status == 'waiting') {
          final remaining = (frame['remaining'] as num?)?.toInt() ?? 0;
          onProgress?.call(
            ZhuqueProgressEvent(
              phase: ZhuqueDetectionPhase.queued,
              message: remaining > 0 ? '排队中，前方还有 $remaining 个任务…' : '正在排队分析…',
              availableUses: availableUses,
              queueRemaining: remaining,
            ),
          );
          continue;
        }
        if (status == 'limited') {
          throw const ZhuqueException(
            ZhuqueErrorCode.quotaExceeded,
            '今日朱雀免费检测次数已用完，请明日再试',
          );
        }
        if (status == 'failed') {
          throw ZhuqueException(
            ZhuqueErrorCode.serverFailed,
            frame['msg']?.toString() ?? '朱雀检测失败，请稍后重试',
          );
        }
        if (status == 'success' && frame['confidence'] != null) {
          final result = ZhuqueDetectionResult.fromServerJson(
            frame,
            analyzedUnits: units,
          );
          onProgress?.call(
            ZhuqueProgressEvent(
              phase: ZhuqueDetectionPhase.completed,
              message: '检测完成',
              availableUses: result.availableUses ?? availableUses,
            ),
          );
          return result;
        }
        if (frame.containsKey('code') && frame['code']?.toString() != '1') {
          throw ZhuqueException(
            ZhuqueErrorCode.serverFailed,
            frame['msg']?.toString() ?? '朱雀检测返回异常状态',
          );
        }
      }
    } on ZhuqueException {
      rethrow;
    } on TimeoutException {
      throw const ZhuqueException(
        ZhuqueErrorCode.timeout,
        '朱雀检测等待超时，请检查网络后重试',
      );
    } on SocketException catch (e) {
      throw ZhuqueException(
        ZhuqueErrorCode.connectionFailed,
        '无法连接到朱雀服务器：${e.message}',
      );
    } on WebSocketException catch (e) {
      throw ZhuqueException(
        ZhuqueErrorCode.connectionFailed,
        'WebSocket 连接异常：${e.message}',
      );
    } catch (e) {
      throw ZhuqueException(
        ZhuqueErrorCode.connectionFailed,
        '朱雀检测请求失败：$e',
      );
    } finally {
      await reader?.dispose();
    }
  }

  Future<_WsJsonReader> _connectAndHandshake(String fp) async {
    final headers = <String, dynamic>{
      'Origin': origin,
      'User-Agent': defaultUserAgent,
    };
    final conn = await _connector(Uri.parse(wsEndpoint), headers);
    final reader = _WsJsonReader(conn);
    try {
      reader.sendJson(<String, dynamic>{'fp': fp});
      final hello = await reader.nextJson(timeout: handshakeTimeout);
      final status = hello['status']?.toString();
      if (status == 'limited') {
        throw const ZhuqueException(
          ZhuqueErrorCode.quotaExceeded,
          '今日朱雀免费检测次数已用完，请明日再试',
        );
      }
      if (status == 'failed') {
        throw ZhuqueException(
          ZhuqueErrorCode.serverFailed,
          hello['msg']?.toString() ?? '朱雀服务初始化失败',
        );
      }
      reader.lastAvailableUses = (hello['availableUses'] as num?)?.toInt();
      return reader;
    } catch (_) {
      await reader.dispose();
      rethrow;
    }
  }
}

class _WsJsonReader {
  _WsJsonReader(this._conn) {
    _sub = _conn.messages.listen(
      _onData,
      onError: _onError,
      onDone: _onDone,
      cancelOnError: false,
    );
  }

  final ZhuqueWsConnection _conn;
  late final StreamSubscription<String> _sub;
  final Queue<Map<String, dynamic>> _buffer = Queue<Map<String, dynamic>>();
  Completer<Map<String, dynamic>>? _waiter;
  Object? _terminalError;
  int? lastAvailableUses;

  bool get isClosed => _conn.isClosed || _terminalError != null;

  void sendJson(Map<String, dynamic> map) {
    _conn.sendText(jsonEncode(map));
  }

  void _onData(String raw) {
    Map<String, dynamic>? decoded;
    try {
      final obj = jsonDecode(raw);
      if (obj is Map<String, dynamic>) {
        decoded = obj;
      } else if (obj is Map) {
        decoded = Map<String, dynamic>.from(obj);
      }
    } catch (_) {
      return;
    }
    if (decoded == null) return;
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      _waiter = null;
      waiter.complete(decoded);
    } else {
      _buffer.addLast(decoded);
    }
  }

  void _onError(Object err, StackTrace st) {
    _terminalError = err;
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      _waiter = null;
      waiter.completeError(err, st);
    }
  }

  void _onDone() {
    _terminalError ??= const ZhuqueException(
      ZhuqueErrorCode.connectionFailed,
      '朱雀服务连接已断开，请重试',
    );
    final waiter = _waiter;
    if (waiter != null && !waiter.isCompleted) {
      _waiter = null;
      waiter.completeError(_terminalError!);
    }
  }

  Future<Map<String, dynamic>> nextJson({required Duration timeout}) {
    if (_buffer.isNotEmpty) {
      return Future<Map<String, dynamic>>.value(_buffer.removeFirst());
    }
    if (_terminalError != null) {
      return Future<Map<String, dynamic>>.error(_terminalError!);
    }
    final completer = Completer<Map<String, dynamic>>();
    _waiter = completer;
    return completer.future.timeout(timeout).whenComplete(() {
      if (identical(_waiter, completer)) {
        _waiter = null;
      }
    });
  }

  Future<void> dispose() async {
    await _sub.cancel();
    await _conn.close();
  }
}

/// 本地持久化朱雀设备指纹、今日剩余额度估算以及最近一次章节检测报告缓存。
class ZhuqueLocalStore {
  static const String _fpKey = 'zm_zhuque_fp_v1';
  static const String _quotaDateKey = 'zm_zhuque_quota_date_v1';
  static const String _quotaRemKey = 'zm_zhuque_quota_rem_v1';
  static const String _reportPrefix = 'zm_zhuque_report_';

  /// 获取或生成稳定的 32 位十六进制指纹（仅用于匿名频控计数）。
  static Future<String> getOrCreateFp(SharedPreferences prefs) async {
    final existing = prefs.getString(_fpKey);
    if (existing != null &&
        existing.length == 32 &&
        RegExp(r'^[0-9a-f]{32}$').hasMatch(existing)) {
      return existing;
    }
    final rng = Random.secure();
    final buf = StringBuffer();
    for (var i = 0; i < 16; i++) {
      buf.write(rng.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    final generated = buf.toString();
    await prefs.setString(_fpKey, generated);
    return generated;
  }

  static String _todayKey(DateTime now) {
    final y = now.year.toString().padLeft(4, '0');
    final m = now.month.toString().padLeft(2, '0');
    final d = now.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }

  static int? loadTodayRemainingUses(
    SharedPreferences prefs, {
    DateTime? now,
  }) {
    final today = _todayKey(now ?? DateTime.now());
    if (prefs.getString(_quotaDateKey) != today) {
      return null;
    }
    return prefs.getInt(_quotaRemKey);
  }

  static Future<void> saveTodayRemainingUses(
    SharedPreferences prefs,
    int count, {
    DateTime? now,
  }) async {
    final today = _todayKey(now ?? DateTime.now());
    await prefs.setString(_quotaDateKey, today);
    await prefs.setInt(_quotaRemKey, count);
  }

  /// 64 位 FNV-1a 内容指纹（避免额外引入 crypto 依赖）。
  static String contentFingerprint(String text) {
    var hash = 0xcbf29ce484222325;
    const fnvPrime = 0x100000001b3;
    const mask64 = 0xFFFFFFFFFFFFFFFF;
    final bytes = utf8.encode(text);
    for (final b in bytes) {
      hash ^= b;
      hash = (hash * fnvPrime) & mask64;
    }
    final hi = ((hash >> 32) & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0');
    final lo = (hash & 0xFFFFFFFF).toRadixString(16).padLeft(8, '0');
    return '$hi$lo';
  }

  static Future<void> saveChapterResult(
    SharedPreferences prefs, {
    required String chapterId,
    required String textHash,
    required ZhuqueDetectionResult result,
  }) async {
    final payload = <String, dynamic>{
      'text_hash': textHash,
      'result': result.toJson(),
    };
    await prefs.setString('$_reportPrefix$chapterId', jsonEncode(payload));
  }

  static ({ZhuqueDetectionResult result, bool isStale})? loadChapterResult(
    SharedPreferences prefs, {
    required String chapterId,
    required String currentTextHash,
  }) {
    final raw = prefs.getString('$_reportPrefix$chapterId');
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final savedHash = decoded['text_hash']?.toString() ?? '';
      final rawResult = decoded['result'];
      if (rawResult is! Map) return null;
      final result = ZhuqueDetectionResult.fromJson(
        Map<String, dynamic>.from(rawResult),
      );
      return (result: result, isStale: savedHash != currentTextHash);
    } catch (_) {
      return null;
    }
  }
}
