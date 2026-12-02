import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_windows/webview_flutter_windows.dart'
    as win_wv;

import '../../core/widgets/zm_widgets.dart';
import '../../domain/writing/zhuque_detector_service.dart';

/// 构造用于承载腾讯验证码（TCaptcha）的受控内嵌 HTML。
///
/// 该页面仅加载官方 `https://captcha.gtimg.com/TCaptcha.js`，供用户手动完成交互验证，
/// 不做任何自动识别、脚本绕过或打码逻辑。
String buildZhuqueCaptchaHtml({
  required bool darkMode,
  String appId = ZhuqueDetectorService.tcaptchaAppId,
}) {
  final bgHex = darkMode ? '#141218' : '#F8F7FA';
  final fgHex = darkMode ? '#EAE6F0' : '#1E1B24';
  final mutedHex = darkMode ? '#AAA3B4' : '#655F70';
  final btnBg = darkMode ? '#332C40' : '#ECE7F5';

  return '''<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no">
<title>朱雀安全验证</title>
<style>
  html, body {
    margin: 0;
    padding: 0;
    width: 100%;
    height: 100%;
    background: $bgHex;
    color: $fgHex;
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", "PingFang SC", "Microsoft YaHei", sans-serif;
    display: flex;
    align-items: center;
    justify-content: center;
  }
  .box {
    text-align: center;
    padding: 20px;
    max-width: 320px;
  }
  .hint {
    font-size: 13px;
    line-height: 1.5;
    color: $mutedHex;
    margin-bottom: 14px;
  }
  button {
    border: none;
    border-radius: 10px;
    padding: 10px 18px;
    font-size: 14px;
    font-weight: 600;
    background: $btnBg;
    color: $fgHex;
    cursor: pointer;
  }
</style>
</head>
<body>
<div class="box">
  <div id="status" class="hint">正在加载腾讯安全验证…</div>
  <button id="retryBtn" type="button" onclick="launchCaptcha()" style="display:none;">重新弹出验证框</button>
</div>
<script>
function sendToFlutter(payload) {
  var msg = JSON.stringify(payload);
  try {
    if (window.ZmCaptcha && typeof window.ZmCaptcha.postMessage === 'function') {
      window.ZmCaptcha.postMessage(msg);
      return;
    }
  } catch (_) {}
  try {
    if (window.chrome && window.chrome.webview && typeof window.chrome.webview.postMessage === 'function') {
      window.chrome.webview.postMessage(msg);
    }
  } catch (_) {}
}

function setStatus(txt, showBtn) {
  var s = document.getElementById('status');
  var b = document.getElementById('retryBtn');
  if (s) s.textContent = txt;
  if (b) b.style.display = showBtn ? 'inline-block' : 'none';
}

function launchCaptcha() {
  if (typeof window.TencentCaptcha === 'undefined') {
    onLoadErr();
    return;
  }
  setStatus('请在弹出的安全验证框中完成手动验证…', false);
  try {
    var captcha = new window.TencentCaptcha('$appId', function(res) {
      if (res && res.ret === 0 && res.ticket) {
        setStatus('验证已通过，正在返回…', false);
        sendToFlutter({
          type: 'captcha',
          ret: 0,
          ticket: res.ticket || '',
          randstr: res.randstr || ''
        });
      } else if (res && res.ret === 2) {
        setStatus('验证窗口已关闭，可点击下方按钮重试', true);
        sendToFlutter({
          type: 'captcha',
          ret: 2,
          ticket: '',
          randstr: ''
        });
      } else {
        setStatus('验证未完成，请点击重试', true);
        sendToFlutter({
          type: 'captcha',
          ret: (res && typeof res.ret === 'number') ? res.ret : -1,
          errorCode: (res && res.errorCode) ? res.errorCode : 0,
          errorMessage: (res && res.errorMessage) ? res.errorMessage : ''
        });
      }
    }, {
      needFeedBack: true,
      loading: true,
      enableDarkMode: ${darkMode ? 'true' : 'false'}
    });
    captcha.show();
  } catch (e) {
    setStatus('验证码初始化失败：' + (e && e.message ? e.message : e), true);
    sendToFlutter({ type: 'captcha', ret: -1, errorMessage: String(e) });
  }
}

function onLoadErr() {
  setStatus('未能加载腾讯安全验证脚本，请检查网络或代理设置后重试', true);
  sendToFlutter({ type: 'captcha', ret: -1, errorMessage: 'TCaptcha script load failed' });
}

function clearWebStorage(done) {
  var finished = false;
  function finish() {
    if (finished) return;
    finished = true;
    done();
  }
  var timer = setTimeout(finish, 600);
  try { window.localStorage && window.localStorage.clear(); } catch (_) {}
  try { window.sessionStorage && window.sessionStorage.clear(); } catch (_) {}

  var tasks = [];
  try {
    if (window.caches && typeof window.caches.keys === 'function') {
      tasks.push(window.caches.keys().then(function(keys) {
        return Promise.all((keys || []).map(function(k) {
          return window.caches.delete(k);
        }));
      }).catch(function() {}));
    }
  } catch (_) {}

  try {
    if (window.indexedDB && typeof window.indexedDB.databases === 'function') {
      tasks.push(window.indexedDB.databases().then(function(dbs) {
        return Promise.all((dbs || []).map(function(db) {
          if (!db || !db.name) return Promise.resolve();
          return new Promise(function(resolve) {
            try {
              var req = window.indexedDB.deleteDatabase(db.name);
              req.onsuccess = resolve;
              req.onerror = resolve;
              req.onblocked = resolve;
            } catch (_) {
              resolve();
            }
          });
        }));
      }).catch(function() {}));
    }
  } catch (_) {}

  if (tasks.length === 0) {
    clearTimeout(timer);
    finish();
    return;
  }
  Promise.all(tasks).then(function() {
    clearTimeout(timer);
    finish();
  }, function() {
    clearTimeout(timer);
    finish();
  });
}

function bootCaptchaScript() {
  clearWebStorage(function() {
    var s = document.createElement('script');
    s.src = 'https://captcha.gtimg.com/TCaptcha.js?_t=' + Date.now();
    s.onload = launchCaptcha;
    s.onerror = onLoadErr;
    document.body.appendChild(s);
  });
}

bootCaptchaScript();
</script>
</body>
</html>
''';
}

/// 弹出可见内嵌 WebView，引导用户手动完成腾讯朱雀安全验证码。
Future<ZhuqueCaptchaResult?> showZhuqueCaptchaDialog(
  BuildContext context, {
  String? textToCopyForFallback,
}) {
  return showDialog<ZhuqueCaptchaResult?>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) =>
        _ZhuqueCaptchaDialog(textToCopyForFallback: textToCopyForFallback),
  );
}

class _ZhuqueCaptchaDialog extends StatefulWidget {
  const _ZhuqueCaptchaDialog({this.textToCopyForFallback});

  final String? textToCopyForFallback;

  @override
  State<_ZhuqueCaptchaDialog> createState() => _ZhuqueCaptchaDialogState();
}

class _ZhuqueCaptchaDialogState extends State<_ZhuqueCaptchaDialog> {
  bool _completed = false;
  String? _errorText;
  int _reloadSeed = 0;

  void _finish(ZhuqueCaptchaResult? result) {
    if (_completed || !mounted) return;
    _completed = true;
    Navigator.of(context).pop(result);
  }

  void _handleBridgeMessage(dynamic raw) {
    Map<String, dynamic>? data;
    try {
      if (raw is String) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          data = Map<String, dynamic>.from(decoded);
        }
      } else if (raw is Map) {
        data = Map<String, dynamic>.from(raw);
      }
    } catch (_) {
      return;
    }
    if (data == null || data['type'] != 'captcha') return;
    final ret = (data['ret'] as num?)?.toInt() ?? -1;
    final ticket = (data['ticket'] ?? '').toString();
    final randstr = (data['randstr'] ?? '').toString();

    if (ret == 0 && ticket.isNotEmpty) {
      _finish(ZhuqueCaptchaResult(ticket: ticket, randstr: randstr));
      return;
    }
    if (ret == -1 && mounted) {
      setState(() {
        _errorText =
            (data?['errorMessage']?.toString().isNotEmpty ?? false)
                ? data!['errorMessage'].toString()
                : '验证码加载异常，请检查网络连接后重试';
      });
    }
  }

  Future<void> _copyAndOpenBrowser() async {
    final text = widget.textToCopyForFallback;
    if (text != null && text.isNotEmpty) {
      await Clipboard.setData(ClipboardData(text: text));
    }
    if (Platform.isWindows) {
      await Process.start('cmd', <String>[
        '/c',
        'start',
        '',
        ZhuqueDetectorService.refererBaseUrl,
      ]);
    }
    if (mounted) {
      showZmSnackBar(
        context,
        text != null && text.isNotEmpty
            ? '已复制正文并准备打开朱雀官网（matrix.tencent.com/ai-detect/ai_gen）'
            : '请访问 matrix.tencent.com/ai-detect/ai_gen',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final darkMode = Theme.of(context).brightness == Brightness.dark;
    final cs = Theme.of(context).colorScheme;
    final width = math.min(420.0, math.max(280.0, size.width - 24));
    final height = math.min(500.0, math.max(320.0, size.height - 64));
    final html = buildZhuqueCaptchaHtml(darkMode: darkMode);

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 20),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: width,
        height: height,
        child: Column(
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                border: Border(
                  bottom: BorderSide(
                    color: cs.outlineVariant.withValues(alpha: 0.4),
                  ),
                ),
              ),
              child: Row(
                children: [
                  Icon(Icons.verified_user_outlined, size: 18, color: cs.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Text(
                          '人机安全验证 · 腾讯朱雀',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          '请手动完成滑块/图形验证，通过后自动提交检测',
                          style: TextStyle(
                            fontSize: 11.5,
                            color: cs.onSurfaceVariant,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '刷新验证',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    onPressed: () {
                      setState(() {
                        _errorText = null;
                        _reloadSeed++;
                      });
                    },
                  ),
                  IconButton(
                    tooltip: '取消',
                    visualDensity: VisualDensity.compact,
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () => _finish(null),
                  ),
                ],
              ),
            ),
            if (_errorText != null)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                color: cs.errorContainer.withValues(alpha: 0.5),
                child: Text(
                  _errorText!,
                  style: TextStyle(fontSize: 12, color: cs.onErrorContainer),
                ),
              ),
            Expanded(
              child: _buildPlatformWebView(
                html: html,
                darkMode: darkMode,
                reloadSeed: _reloadSeed,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPlatformWebView({
    required String html,
    required bool darkMode,
    required int reloadSeed,
  }) {
    if (Platform.isIOS || Platform.isMacOS || Platform.isAndroid) {
      return _MobileCaptchaWebView(
        key: ValueKey('mobile_cap_$reloadSeed'),
        html: html,
        backgroundColor: darkMode
            ? const Color(0xFF141218)
            : const Color(0xFFF8F7FA),
        onMessage: _handleBridgeMessage,
      );
    }
    if (Platform.isWindows) {
      return _WindowsCaptchaWebView(
        key: ValueKey('win_cap_$reloadSeed'),
        html: html,
        backgroundColor: darkMode
            ? const Color(0xFF141218)
            : const Color(0xFFF8F7FA),
        onMessage: _handleBridgeMessage,
        onCopyAndOpenBrowser: _copyAndOpenBrowser,
      );
    }
    return _FallbackBrowserView(onCopyAndOpenBrowser: _copyAndOpenBrowser);
  }
}

class _MobileCaptchaWebView extends StatefulWidget {
  const _MobileCaptchaWebView({
    super.key,
    required this.html,
    required this.backgroundColor,
    required this.onMessage,
  });

  final String html;
  final Color backgroundColor;
  final ValueChanged<dynamic> onMessage;

  @override
  State<_MobileCaptchaWebView> createState() => _MobileCaptchaWebViewState();
}

class _MobileCaptchaWebViewState extends State<_MobileCaptchaWebView> {
  late final WebViewController _controller;
  bool _ready = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(widget.backgroundColor)
      ..addJavaScriptChannel(
        'ZmCaptcha',
        onMessageReceived: (msg) => widget.onMessage(msg.message),
      );
    unawaited(_init());
  }

  Future<void> _clearAllStorage() async {
    try {
      await WebViewCookieManager().clearCookies();
    } catch (_) {}
    try {
      await _controller.clearCache();
    } catch (_) {}
    try {
      await _controller.clearLocalStorage();
    } catch (_) {}
  }

  Future<void> _init() async {
    await _clearAllStorage();
    await _controller.loadHtmlString(
      widget.html,
      baseUrl: ZhuqueDetectorService.refererBaseUrl,
    );
    if (mounted) {
      setState(() => _ready = true);
    }
  }

  @override
  void dispose() {
    unawaited(_clearAllStorage());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(strokeWidth: 2.5),
            SizedBox(height: 12),
            Text('正在准备独立安全验证环境…', style: TextStyle(fontSize: 13)),
          ],
        ),
      );
    }
    return WebViewWidget(controller: _controller);
  }
}

class _WindowsCaptchaWebView extends StatefulWidget {
  const _WindowsCaptchaWebView({
    super.key,
    required this.html,
    required this.backgroundColor,
    required this.onMessage,
    required this.onCopyAndOpenBrowser,
  });

  final String html;
  final Color backgroundColor;
  final ValueChanged<dynamic> onMessage;
  final VoidCallback onCopyAndOpenBrowser;

  @override
  State<_WindowsCaptchaWebView> createState() => _WindowsCaptchaWebViewState();
}

class _WindowsCaptchaWebViewState extends State<_WindowsCaptchaWebView> {
  final _controller = win_wv.WebviewController();
  StreamSubscription<dynamic>? _msgSub;
  Directory? _virtualRoot;
  bool _ready = false;
  String? _initError;

  @override
  void initState() {
    super.initState();
    unawaited(_init());
  }

  Future<void> _init() async {
    try {
      await _controller.initialize();
      await _controller.setBackgroundColor(widget.backgroundColor);
      await _controller.setPopupWindowPolicy(
        win_wv.WebviewPopupWindowPolicy.allow,
      );
      try {
        await _controller.setCacheDisabled(true);
      } catch (_) {}
      try {
        await _controller.clearCookies();
      } catch (_) {}
      try {
        await _controller.clearCache();
      } catch (_) {}

      final root = await Directory.systemTemp.createTemp('zm_zhuque_cap_');
      _virtualRoot = root;
      final targetDir = Directory('${root.path}\\ai-detect\\ai_gen');
      await targetDir.create(recursive: true);
      final indexFile = File('${targetDir.path}\\index.html');
      await indexFile.writeAsString(widget.html, flush: true);

      await _controller.addVirtualHostNameMapping(
        'matrix.tencent.com',
        root.path,
        win_wv.WebviewHostResourceAccessKind.allow,
      );

      _msgSub = _controller.webMessage.listen(widget.onMessage);
      await _controller.loadUrl(
        'https://matrix.tencent.com/ai-detect/ai_gen/index.html',
      );
      if (mounted) {
        setState(() => _ready = true);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _initError = 'Windows WebView2 初始化失败：$e');
      }
    }
  }

  @override
  void dispose() {
    unawaited(_cleanup());
    super.dispose();
  }

  Future<void> _cleanup() async {
    await _msgSub?.cancel();
    try {
      await _controller.clearCookies();
    } catch (_) {}
    try {
      await _controller.clearCache();
    } catch (_) {}
    try {
      await _controller.removeVirtualHostNameMapping('matrix.tencent.com');
    } catch (_) {}
    try {
      await _controller.dispose();
    } catch (_) {}
    final root = _virtualRoot;
    if (root != null) {
      try {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      } catch (_) {}
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_initError != null) {
      return _FallbackBrowserView(
        errorMessage: _initError,
        onCopyAndOpenBrowser: widget.onCopyAndOpenBrowser,
      );
    }
    if (!_ready) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            CircularProgressIndicator(strokeWidth: 2.5),
            SizedBox(height: 12),
            Text('正在启动安全验证视图…', style: TextStyle(fontSize: 13)),
          ],
        ),
      );
    }
    return win_wv.Webview(_controller);
  }
}

class _FallbackBrowserView extends StatelessWidget {
  const _FallbackBrowserView({
    this.errorMessage,
    required this.onCopyAndOpenBrowser,
  });

  final String? errorMessage;
  final VoidCallback onCopyAndOpenBrowser;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.web_asset_off_rounded, size: 36, color: cs.error),
            const SizedBox(height: 10),
            Text(
              errorMessage ?? '当前环境未启用内嵌安全验证组件',
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13),
            ),
            const SizedBox(height: 8),
            Text(
              '请确认系统已安装 Microsoft Edge WebView2 Runtime，或点击下方按钮在浏览器中打开腾讯朱雀官网检测。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
            ),
            const SizedBox(height: 14),
            FilledButton.tonalIcon(
              onPressed: onCopyAndOpenBrowser,
              icon: const Icon(Icons.open_in_new_rounded, size: 18),
              label: const Text('复制正文并打开朱雀官网'),
            ),
          ],
        ),
      ),
    );
  }
}
