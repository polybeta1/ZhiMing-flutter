import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:zhiming/domain/writing/zhuque_detector_service.dart';
import 'package:zhiming/features/editor/zhuque_captcha_dialog.dart';
import 'package:zhiming/features/editor/zhuque_detect_sheet.dart';

class _FakeWsConnection implements ZhuqueWsConnection {
  _FakeWsConnection({required this.onClientMessage});

  final FutureOr<void> Function(
    _FakeWsConnection conn,
    Map<String, dynamic> msg,
  )
  onClientMessage;

  final _controller = StreamController<String>.broadcast();
  final List<Map<String, dynamic>> sentMessages = [];
  bool _closed = false;

  @override
  Stream<String> get messages => _controller.stream;

  @override
  bool get isClosed => _closed;

  @override
  void sendText(String payload) {
    final decoded = Map<String, dynamic>.from(jsonDecode(payload) as Map);
    sentMessages.add(decoded);
    unawaited(Future<void>.microtask(() => onClientMessage(this, decoded)));
  }

  void pushJson(Map<String, dynamic> payload) {
    if (!_closed && !_controller.isClosed) {
      _controller.add(jsonEncode(payload));
    }
  }

  void simulateServerClose() {
    _closed = true;
    if (!_controller.isClosed) {
      unawaited(_controller.close());
    }
  }

  @override
  Future<void> close() async {
    _closed = true;
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}

String _longSampleText([int length = 380]) {
  const unit = '夜雨落在青石巷口，旧灯笼在风里轻晃着。';
  final buf = StringBuffer();
  while (buf.length < length) {
    buf.write(unit);
  }
  return buf.toString();
}

void main() {
  group('ZhuqueDetectorService unit tests', () {
    test('countTextUnits matches Zhuque JS word/char counting', () {
      expect(ZhuqueDetectorService.countTextUnits(''), 0);
      expect(ZhuqueDetectorService.countTextUnits('   \n\t '), 0);
      expect(ZhuqueDetectorService.countTextUnits('Hello world Transformer'), 3);
      expect(ZhuqueDetectorService.countTextUnits('中文十个字测试统计哦'), 10);
      expect(ZhuqueDetectorService.countTextUnits('测试 Transformer 模型'), 5);
    });

    test('rejects text shorter than 350 units before opening WebSocket', () async {
      var connectCalled = false;
      final service = ZhuqueDetectorService(
        connector: (uri, headers) async {
          connectCalled = true;
          throw UnimplementedError();
        },
      );

      await expectLater(
        () => service.detect(
          text: '太短了不足三百五十字',
          fp: 'a' * 32,
          requestCaptcha: () async =>
              const ZhuqueCaptchaResult(ticket: 't', randstr: 'r'),
        ),
        throwsA(
          isA<ZhuqueException>().having(
            (e) => e.code,
            'code',
            ZhuqueErrorCode.textTooShort,
          ),
        ),
      );
      expect(connectCalled, isFalse);
    });

    test('runs full HAR WebSocket protocol including queue frame', () async {
      late _FakeWsConnection conn;
      Uri? connectedUri;
      Map<String, dynamic>? connectedHeaders;
      final phases = <ZhuqueDetectionPhase>[];
      final sampleText = _longSampleText(400);

      final service = ZhuqueDetectorService(
        connector: (uri, headers) async {
          connectedUri = uri;
          connectedHeaders = headers;
          conn = _FakeWsConnection(
            onClientMessage: (c, msg) async {
              if (msg.containsKey('fp')) {
                c.pushJson({'status': 'success', 'availableUses': 19});
              } else if (msg.containsKey('ticket')) {
                c.pushJson({'code': '1', 'evil_level': '0', 'msg': 'OK'});
              } else if (msg.containsKey('text')) {
                c.pushJson({'status': 'waiting', 'remaining': 2});
                await Future<void>.delayed(const Duration(milliseconds: 10));
                c.pushJson({
                  'status': 'success',
                  'confidence': 0.78,
                  'labels_ratio': {'0': 0.22, '1': 0.58, '2': 0.20},
                  'segment_labels': [
                    {
                      'text': sampleText.substring(0, 120),
                      'label': 1,
                      'conf': 0.96,
                      'order': 1,
                      'position': [0, 120],
                    },
                    {
                      'text': sampleText.substring(120, 240),
                      'label': 2,
                      'conf': 0.62,
                      'order': 2,
                      'position': [120, 240],
                    },
                    {
                      'text': sampleText.substring(240),
                      'label': 0,
                      'conf': 0.12,
                      'order': 3,
                      'position': [240, sampleText.length],
                    },
                  ],
                  'content_type': 0,
                  'availableUses': 18,
                  'feedback_token': 'tok-1',
                });
              }
            },
          );
          return conn;
        },
      );

      final res = await service.detect(
        text: sampleText,
        fp: '0123456789abcdef0123456789abcdef',
        requestCaptcha: () async =>
            const ZhuqueCaptchaResult(ticket: 't03abc', randstr: '@xyz'),
        onProgress: (ev) => phases.add(ev.phase),
      );

      expect(connectedUri.toString(), ZhuqueDetectorService.wsEndpoint);
      expect(connectedHeaders?['Origin'], ZhuqueDetectorService.origin);
      expect(conn.sentMessages.length, 3);
      expect(conn.sentMessages[0]['fp'], '0123456789abcdef0123456789abcdef');
      expect(conn.sentMessages[1]['ticket'], 't03abc');
      expect(conn.sentMessages[1]['randstr'], '@xyz');
      expect(conn.sentMessages[2]['text'], sampleText);

      expect(res.aiPercent, 78);
      expect(res.verdictTitle, '人工创作特征较弱');
      expect(res.riskTag, '高AI浓度');
      expect(res.availableUses, 18);
      expect(res.segments.length, 3);
      expect(res.riskSegments.length, 2);
      expect(res.highAiSegments.length, 1);
      expect(phases, containsAllInOrder([
        ZhuqueDetectionPhase.connecting,
        ZhuqueDetectionPhase.handshaked,
        ZhuqueDetectionPhase.waitingCaptcha,
        ZhuqueDetectionPhase.verifyingCaptcha,
        ZhuqueDetectionPhase.analyzing,
        ZhuqueDetectionPhase.queued,
        ZhuqueDetectionPhase.completed,
      ]));
    });

    test('stops before captcha when quota is 0', () async {
      var captchaCalled = false;
      final service = ZhuqueDetectorService(
        connector: (uri, headers) async => _FakeWsConnection(
          onClientMessage: (c, msg) {
            c.pushJson({'status': 'limited', 'availableUses': 0});
          },
        ),
      );

      await expectLater(
        () => service.detect(
          text: _longSampleText(),
          fp: 'b' * 32,
          requestCaptcha: () async {
            captchaCalled = true;
            return const ZhuqueCaptchaResult(ticket: 't', randstr: 'r');
          },
        ),
        throwsA(
          isA<ZhuqueException>().having(
            (e) => e.code,
            'code',
            ZhuqueErrorCode.quotaExceeded,
          ),
        ),
      );
      expect(captchaCalled, isFalse);
    });

    test('reconnects automatically if socket closes while user completes captcha', () async {
      var connectCount = 0;
      late _FakeWsConnection firstConn;
      final service = ZhuqueDetectorService(
        connector: (uri, headers) async {
          connectCount++;
          final c = _FakeWsConnection(
            onClientMessage: (conn, msg) {
              if (msg.containsKey('fp')) {
                conn.pushJson({'status': 'success', 'availableUses': 5});
              } else if (msg.containsKey('ticket')) {
                conn.pushJson({'code': '1', 'evil_level': '0', 'msg': 'OK'});
              } else if (msg.containsKey('text')) {
                conn.pushJson({
                  'status': 'success',
                  'confidence': 0.2,
                  'labels_ratio': {'0': 0.8, '1': 0.1, '2': 0.1},
                  'segment_labels': [],
                  'content_type': 0,
                  'availableUses': 4,
                });
              }
            },
          );
          if (connectCount == 1) firstConn = c;
          return c;
        },
      );

      final res = await service.detect(
        text: _longSampleText(),
        fp: 'c' * 32,
        requestCaptcha: () async {
          firstConn.simulateServerClose();
          return const ZhuqueCaptchaResult(ticket: 't2', randstr: '@r2');
        },
      );

      expect(connectCount, 2);
      expect(res.aiPercent, 20);
      expect(res.availableUses, 4);
    });

    test('throws captchaFailed when server rejects ticket', () async {
      final service = ZhuqueDetectorService(
        connector: (uri, headers) async => _FakeWsConnection(
          onClientMessage: (c, msg) {
            if (msg.containsKey('fp')) {
              c.pushJson({'status': 'success', 'availableUses': 5});
            } else if (msg.containsKey('ticket')) {
              c.pushJson({'code': '0', 'evil_level': '100', 'msg': 'invalid'});
            }
          },
        ),
      );

      await expectLater(
        () => service.detect(
          text: _longSampleText(),
          fp: 'd' * 32,
          requestCaptcha: () async =>
              const ZhuqueCaptchaResult(ticket: 'bad', randstr: '@bad'),
        ),
        throwsA(
          isA<ZhuqueException>().having(
            (e) => e.code,
            'code',
            ZhuqueErrorCode.captchaFailed,
          ),
        ),
      );
    });

    test('ZhuqueLocalStore persists fp, quota, and stale chapter cache', () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();

      final fp1 = await ZhuqueLocalStore.getOrCreateFp(prefs);
      final fp2 = await ZhuqueLocalStore.getOrCreateFp(prefs);
      expect(fp1.length, 32);
      expect(fp1, fp2);

      await ZhuqueLocalStore.saveTodayRemainingUses(prefs, 14);
      expect(ZhuqueLocalStore.loadTodayRemainingUses(prefs), 14);

      final result = ZhuqueDetectionResult(
        confidence: 0.55,
        humanRatio: 0.45,
        aiRatio: 0.35,
        suspectedAiRatio: 0.20,
        segments: const [],
        contentType: 0,
        availableUses: 14,
        detectedAt: DateTime(2026, 12, 2, 23, 30),
        analyzedUnits: 410,
      );
      final h1 = ZhuqueLocalStore.contentFingerprint('原文版本一');
      final h2 = ZhuqueLocalStore.contentFingerprint('原文版本二');
      await ZhuqueLocalStore.saveChapterResult(
        prefs,
        chapterId: 'ch-1',
        textHash: h1,
        result: result,
      );

      final same = ZhuqueLocalStore.loadChapterResult(
        prefs,
        chapterId: 'ch-1',
        currentTextHash: h1,
      );
      expect(same, isNotNull);
      expect(same!.isStale, isFalse);
      expect(same.result.aiPercent, 55);

      final edited = ZhuqueLocalStore.loadChapterResult(
        prefs,
        chapterId: 'ch-1',
        currentTextHash: h2,
      );
      expect(edited, isNotNull);
      expect(edited!.isStale, isTrue);
    });

    test('buildZhuqueCaptchaHtml clears web storage/indexedDB before loading TCaptcha', () {
      final html = buildZhuqueCaptchaHtml(darkMode: true);
      expect(html, contains(ZhuqueDetectorService.tcaptchaAppId));
      expect(html, contains('https://captcha.gtimg.com/TCaptcha.js'));
      expect(html, contains('ZmCaptcha'));
      expect(html, contains('chrome.webview'));
      expect(html, contains('localStorage.clear()'));
      expect(html, contains('sessionStorage.clear()'));
      expect(html, contains('indexedDB.deleteDatabase'));
      expect(html.indexOf('clearWebStorage'), lessThan(html.indexOf('TCaptcha.js')));
    });
  });

  group('ZhuqueDetectSheet widget tests', () {
    testWidgets('short text disables submit button and warns < 350 units', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: ZhuqueDetectSheet(
              chapterId: 'ch-short',
              chapterTitle: '第1章 短章',
              fullText: '不到三百五十字的测试文本',
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.textContaining('需 ≥ 350 字'), findsOneWidget);
      final btn = tester.widget<FilledButton>(
        find.ancestor(
          of: find.text('开始检测（需手动验证）'),
          matching: find.byWidgetPredicate((w) => w is FilledButton),
        ),
      );
      expect(btn.onPressed, isNull);
    });

    testWidgets('renders detection result, filters segments, and triggers de-AI callback', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final fullText = _longSampleText(400);
      ZhuqueSegmentLabel? located;
      ZhuqueSegmentLabel? deAied;

      final fakeService = ZhuqueDetectorService(
        connector: (uri, headers) async => _FakeWsConnection(
          onClientMessage: (c, msg) {
            if (msg.containsKey('fp')) {
              c.pushJson({'status': 'success', 'availableUses': 12});
            } else if (msg.containsKey('ticket')) {
              c.pushJson({'code': '1', 'evil_level': '0', 'msg': 'OK'});
            } else if (msg.containsKey('text')) {
              c.pushJson({
                'status': 'success',
                'confidence': 0.78,
                'labels_ratio': {'0': 0.22, '1': 0.58, '2': 0.20},
                'segment_labels': [
                  {
                    'text': fullText.substring(0, 100),
                    'label': 1,
                    'conf': 0.94,
                    'order': 1,
                    'position': [0, 100],
                  },
                  {
                    'text': fullText.substring(100, 220),
                    'label': 2,
                    'conf': 0.55,
                    'order': 2,
                    'position': [100, 220],
                  },
                  {
                    'text': fullText.substring(220),
                    'label': 0,
                    'conf': 0.08,
                    'order': 3,
                    'position': [220, fullText.length],
                  },
                ],
                'content_type': 0,
                'availableUses': 11,
              });
            }
          },
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Center(
                child: ElevatedButton(
                  onPressed: () {
                    showZhuqueDetectSheet(
                      ctx,
                      chapterId: 'ch-widget-1',
                      chapterTitle: '第1章 雨夜来客',
                      fullText: fullText,
                      detectorService: fakeService,
                      captchaRunner: (_) async => const ZhuqueCaptchaResult(
                        ticket: 't-ok',
                        randstr: '@ok',
                      ),
                      onLocateSegment: (s) => located = s,
                      onDeAiSegment: (s) => deAied = s,
                    );
                  },
                  child: const Text('open'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('开始检测（需手动验证）'));
      for (var i = 0; i < 10; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('78%'), findsOneWidget);
      expect(find.text('高AI浓度'), findsOneWidget);
      expect(find.text('今日剩余 11 次'), findsOneWidget);
      expect(find.text('全部 (3)'), findsOneWidget);
      expect(find.text('AI风险 (2)'), findsOneWidget);
      expect(find.text('高危AI (1)'), findsOneWidget);

      await tester.tap(find.text('高危AI (1)'));
      await tester.pump();
      expect(find.text('#1'), findsOneWidget);
      expect(find.text('#3'), findsNothing);

      await tester.drag(find.byType(ListView), const Offset(0, -350));
      await tester.pump();
      await tester.ensureVisible(find.text('一键去AI味'));
      await tester.pump();
      await tester.tap(find.text('一键去AI味'));
      await tester.pumpAndSettle();
      expect(deAied?.order, 1);
      expect(located, isNull);
    });
  });
}
