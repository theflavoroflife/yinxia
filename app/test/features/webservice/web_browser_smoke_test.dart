// design.md §23.8 第 8 步：网页端在**真的浏览器**里对着真的网页服务走一遍——
// 配对 → 进曲库 → 点一首歌 → 浏览器取到音频。协议逻辑有用例（web_service_test、
// web_session_test），但有几样东西只有到了浏览器里才算数：EventSource 对分块传输
// 的反应、<audio> 对 /api/audio 的区间请求、fetch 带会话 cookie、WASM 产物能不能起
// （design.md §23.7「没验的」）。两个场景：桌面宽度（鼠标双击播放）和手机宽度
// （手指点一下播放；底部是手机那一套布局，网页上只有「音乐库」「我的」两个 Tab）。
//
// 缺省跳过。要跑的话：
//   1. 先编好网页端（在 app/ 下）：
//        flutter build web --wasm --release -t lib/web_main.dart --no-web-resources-cdn
//   2. 设 YINXIA_WEB_SMOKE_CHROME 指到 Chrome / Edge 的 exe，单跑这个文件：
//        YINXIA_WEB_SMOKE_CHROME='C:/Program Files/Google/Chrome/Application/chrome.exe' \
//          flutter test test/features/webservice/web_browser_smoke_test.dart
//   可选：YINXIA_WEB_SMOKE_SHOTS=<目录>，把每一步的截图存进去（给人看的，用例
//   不断言图片）。
//
// 走的是真实路径：无头 Chrome 打开网页，经 DevTools 协议发**真的**鼠标、触摸和
// 键盘输入；点哪儿、在哪个框里打字，从 Flutter 的无障碍树里按文字找——无障碍树要
// 先打开 semantics 才有（引擎在 body 里放了一个占位元素，点它一下就开，读屏软件
// 就是这样进来的）。不出声（--mute-audio，而且是无头窗口，桌面上什么都看不到）。
//
// 四件在浏览器里才看得出的事：
//   - 网页播放后端的 <audio> 不挂在 DOM 里（HtmlAudioBackend 直接 new 出来用），
//     `document.querySelector('audio')` 找不到它。「在播」只能从界面上看：播放栏
//     的进度往前走（桌面是 mm:ss 的时间，手机迷你栏是进度条的百分比）、标题是
//     点的那一首。
//   - 中文字体不在包里：引擎启动后从 fonts.gstatic.com 取 Noto Sans SC 的分片
//     （十来个 woff2）。取不到的时候中文全是方框，界面照常能用。设
//     YINXIA_WEB_SMOKE_BLOCK_FONTS=1 可以让 Chrome 取不到字体，用来看没网时的样子
//     （用例只要求界面照常走得通）。
//   - 页面打开后要等到 load 事件再去页面里求值，不然求值会落在上一份页面
//     （about:blank）上：那儿什么都没有，「等某样东西出现」会一直等下去。
//   - 在输入框里打字，引擎有两种做法，按「先要输入焦点」还是「先开无障碍树」定：
//     前一种在文字编辑宿主（flt-text-editing-host）里放一个 <input>，后一种直接用
//     无障碍节点里的 <input>。两种顺序在测试机上都出现过（机器慢的时候无障碍树
//     先开），所以找输入框一律找无障碍节点里的那一个——它在两种做法里都有
//     （见 _Browser.clickEditingField）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/webservice/web_service.dart';

import '../../core_test_util.dart';

const _kSkipReason = '没设 YINXIA_WEB_SMOKE_CHROME（Chrome / Edge 的 exe），或者'
    ' app/build/web 里没有编好的网页端。';

void main() {
  final chrome = Platform.environment['YINXIA_WEB_SMOKE_CHROME'];
  final shots = Platform.environment['YINXIA_WEB_SMOKE_SHOTS'];
  final blockFonts =
      Platform.environment['YINXIA_WEB_SMOKE_BLOCK_FONTS'] == '1';
  final hasWeb = File('build/web/index.html').existsSync() &&
      File('build/web/main.dart.wasm').existsSync();
  final enabled = coreLibraryAvailable &&
      chrome != null &&
      chrome.isNotEmpty &&
      File(chrome).existsSync() &&
      hasWeb;

  test('无头 Chrome（桌面宽度）：配对 → 进曲库 → 双击一首歌 → 浏览器取到音频并在播', () async {
    final rig = await _Rig.open(
        chrome: chrome!, shotsDir: shots, blockFonts: blockFonts);
    // 桌面上鼠标单击是选中、双击才是播放。
    await rig.pairAndPlay('Smoke One',
        play: (browser) => browser.clickText('Smoke One', clicks: 2));
    rig.expectTraffic();
  },
      skip: enabled ? null : _kSkipReason,
      timeout: const Timeout(Duration(minutes: 4)));

  test('无头 Chrome（手机宽度，先开无障碍树）：配对 → 进曲库 → 点一下一首歌 → 浏览器取到音频并在播', () async {
    final rig = await _Rig.open(
        chrome: chrome!,
        shotsDir: shots,
        blockFonts: blockFonts,
        phone: true,
        // 这个场景固定走「无障碍树先开」那一种打字的做法（文件头第四条）：不固定
        // 的话走哪一种看机器快慢，两种做法就都没人盯着。
        semanticsFirst: true);
    // 手机上没有鼠标：手指点一下一首歌就是播放。
    await rig.pairAndPlay('Smoke One',
        play: (browser) => browser.tapText('Smoke One'));
    rig.expectTraffic();
  },
      skip: enabled ? null : _kSkipReason,
      timeout: const Timeout(Duration(minutes: 4)));
}

/// 一个场景要用的全部东西：临时曲库（两首 8 秒的歌）、真的网页服务（只听
/// 127.0.0.1，端口随机）、一个无头 Chrome，还有浏览器发出去的请求。
class _Rig {
  _Rig._(this.origin, this.service, this.browser, this.shotsPrefix) {
    // 请求和响应各记一行「方法 / 状态 + 路径」（不带主机名，端口每次都不一样）。
    browser.onRequest =
        (method, url) => requests.add('$method ${Uri.parse(url).path}');
    browser.onResponse = (url, status, type) =>
        responses.add('$status $type ${Uri.parse(url).path}');
    // 回完了的请求（按地址记）。事件流是一直开着的分块传输，它不该出现在这里。
    final urlById = <String, String>{};
    browser.onRequestWithId = (id, url) => urlById[id] = Uri.parse(url).path;
    browser.onFinished = (id) {
      final url = urlById[id];
      if (url != null) finished.add(url);
    };
  }

  /// 网页和接口的地址（http://127.0.0.1:<随机端口>）。
  final String origin;
  final WebService service;
  final _Browser browser;

  /// 截图文件名的前缀（desktop / phone）。
  final String shotsPrefix;
  final requests = <String>[];
  final responses = <String>[];
  final finished = <String>[];

  static Future<_Rig> open({
    required String chrome,
    String? shotsDir,
    bool blockFonts = false,
    bool phone = false,
    bool semanticsFirst = false,
  }) async {
    final fixture = await CoreFixture.open();
    final music = fixture.sub('music');
    writeWav('$music/Ann/One/Smoke One.wav', durationMs: 8000);
    writeWav('$music/Ann/Two/Smoke Two.wav', durationMs: 8000);
    final repo = LibraryRepository(fixture.core);
    await repo.addRoot(music);
    await repo.startScan();
    await waitForScan(fixture.core);

    final service = WebService(
      core: fixture.core,
      dataDir: fixture.sub('web-data'),
      appVersion: '0.0.0-smoke',
      webRoot: 'build/web',
      // 和桌面播放同一套解析（TrackResolver.resolve 对本机歌做的就是这一步）。
      audio: (trackId) async =>
          absoluteTrackPath(await repo.getTrack(trackId), await repo.roots()),
    );
    final port = await service.start(host: '127.0.0.1', port: 0);
    addTearDown(service.stop);

    final browser = await _Browser.launch(chrome,
        shotsDir: shotsDir,
        blockFonts: blockFonts,
        phone: phone,
        semanticsFirst: semanticsFirst);
    addTearDown(browser.close);
    return _Rig._('http://127.0.0.1:$port', service, browser,
        phone ? 'phone' : 'desktop');
  }

  /// 打开网页 → 填配对码 → 进曲库 → 用 [play] 把歌点起来，等到它在播。
  Future<void> pairAndPlay(String title,
      {required Future<void> Function(_Browser browser) play}) async {
    final browser = this.browser;
    try {
      await browser.goto('$origin/');
      await browser.waitAppStarted();
      await browser.shot('$shotsPrefix-01-pairing');

      await browser.enableSemantics();
      await browser.waitText('和电脑上的音匣配对');
      await browser.shot('$shotsPrefix-02-pairing-semantics');

      // 点进配对码框、打字、回车。配好了页面会整页重新进来（design.md §13.1），
      // 无障碍树要重新打开。
      await browser.clickEditingField('6 位配对码');
      await browser.type(service.issuePairingCode());
      await browser.shot('$shotsPrefix-03-pairing-typed');
      final firstOrigin = await browser.timeOrigin();
      await browser.pressEnter();
      await browser.waitReload(firstOrigin);
      await browser.waitAppStarted();
      await browser.enableSemantics();
      await browser.waitText(title, timeout: const Duration(seconds: 60));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await browser.shot('$shotsPrefix-04-library');

      await play(browser);
      await browser.waitPlaying();
      // 播放栏上显示的是点的那一首。
      await browser.waitTitleOnBar(title);
      await browser.shot('$shotsPrefix-05-playing');
    } on Object {
      // 没走通：把请求、无障碍树和输入框留下来，好对着看是卡在哪一步。
      stdout.writeln('---- api requests ----');
      requests.where((r) => r.contains('/api/')).forEach(stdout.writeln);
      stdout.writeln('---- api responses ----');
      responses.where((r) => r.contains('/api/')).forEach(stdout.writeln);
      stdout.writeln('---- 媒体错误 ----');
      stdout.writeln('${browser.mediaErrors}');
      stdout.writeln('---- 页面 ----');
      stdout.writeln(
          '${await browser.eval('JSON.stringify({href: location.href, state: document.readyState, '
              'title: document.title, html: document.body ? document.body.innerHTML.substring(0, 400) : null})')}');
      await browser.dumpSemantics('failure');
      await browser.dumpInputs();
      await browser.shot('$shotsPrefix-99-failure');
      rethrow;
    }

    // 看请求：配对、会话、事件流、接口调用、音频都要真的发出去过。
    stdout.writeln('---- api requests ----');
    requests.where((r) => r.contains('/api/')).forEach(stdout.writeln);
    stdout.writeln('---- api responses ----');
    responses.where((r) => r.contains('/api/')).forEach(stdout.writeln);
  }

  /// 配对、会话、事件流、接口调用、音频都要真的发出去过，而且都对得上。
  void expectTraffic() {
    final api = requests.where((r) => r.contains('/api/')).toList();
    expect(api.where((r) => r.startsWith('GET /api/session')), isNotEmpty);
    expect(api.where((r) => r.startsWith('POST /api/pair')), isNotEmpty);
    expect(api.where((r) => r.startsWith('GET /api/events')), isNotEmpty);
    expect(api.where((r) => r.startsWith('POST /api/call')), isNotEmpty);
    expect(
        responses
            .where((r) => r.contains('/api/audio/') && r.startsWith('206')),
        isNotEmpty,
        reason: '<audio> 取音频要按区间来（206）');
    expect(finished.where((u) => u.contains('/api/audio/')), isNotEmpty,
        reason: '音频的区间请求要回得完');
    expect(finished.where((u) => u.contains('/api/events')), isEmpty,
        reason: '事件流是一直开着的分块传输，不该「回完了」');
    expect(service.openEventStreams, greaterThanOrEqualTo(1),
        reason: '服务这边要有一条开着的事件流');
  }
}

/// 一个开着的无头 Chrome + DevTools 协议连接。
class _Browser {
  _Browser._(this._process, this._ws, this._profile, this._shotsDir) {
    _sub = _ws.listen(_onMessage,
        onError: (Object e) => stdout.writeln('ws error $e'));
  }

  final Process _process;
  final WebSocket _ws;
  final Directory _profile;
  final String? _shotsDir;
  late final StreamSubscription<dynamic> _sub;
  int _id = 0;
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  Completer<void>? _loadEvent;
  void Function(String method, String url)? onRequest;
  void Function(String url, int status, String type)? onResponse;
  void Function(String requestId)? onFinished;
  void Function(String requestId, String url)? onRequestWithId;
  final mediaErrors = <String>[];

  /// [phone]：手机的样子——390×844 的窗口，按手机处理（触摸可用）。
  /// [blockFonts]：让 Chrome 解析不了 fonts.gstatic.com，相当于电脑没连外网
  /// （局域网照常）。
  /// [semanticsFirst]：每份页面一建出来就打开无障碍树（见文件头第四条），相当于
  /// 开着读屏软件进来。
  static Future<_Browser> launch(String chrome,
      {String? shotsDir,
      bool blockFonts = false,
      bool phone = false,
      bool semanticsFirst = false}) async {
    final profile = Directory.systemTemp.createTempSync('yx_web_smoke_');
    final process = await Process.start(chrome, [
      '--headless=new',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-extensions',
      '--mute-audio',
      if (blockFonts) '--host-resolver-rules=MAP fonts.gstatic.com ~NOTFOUND',
      '--user-data-dir=${profile.path}',
      '--remote-debugging-port=0',
      '--window-size=${phone ? '390,844' : '1280,800'}',
      'about:blank',
    ]);
    // Chrome 把调试端口写在 <user-data-dir>/DevToolsActivePort 的第一行。文件是
    // 先建出来再往里写的：刚出现的那一下读它会撞上「另一个程序正在使用」，
    // 读到一行数字为止。
    final portFile =
        File('${profile.path}${Platform.pathSeparator}DevToolsActivePort');
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    int? port;
    while (port == null) {
      if (DateTime.now().isAfter(deadline)) {
        process.kill();
        throw TimeoutException('Chrome 没有写出 DevToolsActivePort');
      }
      try {
        final first = portFile.readAsLinesSync().first.trim();
        if (first.isNotEmpty) port = int.parse(first);
      } on Object {
        // 还没写完，等一下再读。
      }
      if (port == null) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    final client = HttpClient();
    final list = await (await client
            .getUrl(Uri.parse('http://127.0.0.1:$port/json/list')))
        .close();
    final targets = jsonDecode(await utf8.decoder.bind(list).join()) as List;
    client.close(force: true);
    final page = targets.cast<Map>().firstWhere((t) => t['type'] == 'page');
    final ws = await WebSocket.connect(page['webSocketDebuggerUrl'] as String);
    final browser = _Browser._(process, ws, profile, shotsDir);
    await browser.send('Page.enable');
    await browser.send('Runtime.enable');
    await browser.send('Network.enable');
    // 媒体那一栏：页面里的 <audio>（网页播放后端用的，不挂在 DOM 里）出了错
    // 会从这里报出来。
    await browser.send('Media.enable');
    // 无头窗口不在前台，页面自己觉得「没有焦点」；打字要真的进到输入框里，
    // 得让页面以为自己在前台、有焦点。
    await browser.send('Page.bringToFront');
    await browser.send('Emulation.setFocusEmulationEnabled', {'enabled': true});
    if (phone) {
      await browser.send('Emulation.setDeviceMetricsOverride', {
        'width': 390,
        'height': 844,
        'deviceScaleFactor': 2,
        'mobile': true,
      });
      await browser.send('Emulation.setTouchEmulationEnabled',
          {'enabled': true, 'maxTouchPoints': 5});
    }
    if (semanticsFirst) {
      // 引擎把占位元素放进 body 要一点时间，所以是轮询着点，不等 load 事件。
      await browser.send('Page.addScriptToEvaluateOnNewDocument', {
        'source': r'''
          (function () {
            var timer = setInterval(function () {
              var p = document.querySelector('flt-semantics-placeholder');
              if (p) { clearInterval(timer); p.click(); }
            }, 2);
          })();
        ''',
      });
    }
    return browser;
  }

  Future<Map<String, dynamic>> send(String method,
      [Map<String, Object?> params = const {}]) {
    final id = ++_id;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    _ws.add(jsonEncode({'id': id, 'method': method, 'params': params}));
    return completer.future;
  }

  void _onMessage(dynamic data) {
    final Map<String, dynamic> message = jsonDecode(data as String);
    final id = message['id'];
    if (id != null) {
      final completer = _pending.remove(id as int);
      if (message.containsKey('error')) {
        completer?.completeError(StateError('CDP ${message['error']}'));
      } else {
        completer?.complete(message['result'] as Map<String, dynamic>);
      }
      return;
    }
    final method = message['method'] as String?;
    final params = message['params'] as Map? ?? const {};
    switch (method) {
      case 'Network.requestWillBeSent':
        final request = params['request'] as Map;
        onRequest?.call(request['method'] as String, request['url'] as String);
        onRequestWithId?.call(
            params['requestId'] as String, request['url'] as String);
      case 'Network.responseReceived':
        final response = params['response'] as Map;
        onResponse?.call(response['url'] as String, response['status'] as int,
            response['mimeType'] as String);
      case 'Network.loadingFinished':
        onFinished?.call(params['requestId'] as String);
      case 'Page.loadEventFired':
        _loadEvent?.complete();
        _loadEvent = null;
      case 'Media.playerErrorsRaised':
        final errors = (params['errors'] as List).cast<Map>();
        mediaErrors
            .add(errors.map((e) => '${e['errorType']}:${e['code']}').join(','));
    }
  }

  /// 在页面里求值（按值返回）。
  Future<Object?> eval(String expression) async {
    final result = await send('Runtime.evaluate', {
      'expression': expression,
      'returnByValue': true,
      'awaitPromise': true,
    });
    final wrapper = result['result'] as Map;
    final exception = result['exceptionDetails'];
    if (exception != null) {
      throw StateError('页面里的表达式出错：${jsonEncode(exception)}');
    }
    return wrapper['value'];
  }

  /// 打开 [url]，等到页面加载完（load 事件）。不等的话接下来的求值可能落在
  /// 上一份页面（about:blank）上。
  Future<void> goto(String url) async {
    final loaded = _loadEvent = Completer<void>();
    final result = await send('Page.navigate', {'url': url});
    final errorText = result['errorText'];
    if (errorText != null) {
      throw StateError('页面打不开：$errorText');
    }
    await loaded.future.timeout(const Duration(seconds: 30),
        onTimeout: () => throw TimeoutException('等页面加载超时：$url'));
  }

  /// 等到启动脚本把「正在加载音匣…」删掉（界面起来了）；写的是加载失败的原因就
  /// 直接报出来。
  Future<void> waitAppStarted(
      {Duration timeout = const Duration(seconds: 60)}) async {
    await pollUntil(() async {
      final loading = await eval(
          'var l = document.getElementById("yx-loading"); l ? l.textContent : null');
      if (loading == null) return true;
      if ((loading as String).contains('没能加载')) {
        throw StateError('网页端没有加载起来：$loading');
      }
      return null;
    }, timeout: timeout, what: '界面起来');
  }

  /// 打开 Flutter 的无障碍树（点引擎放的占位元素），等它出来；已经开着就
  /// 直接过。
  Future<void> enableSemantics() async {
    await pollUntil(() async {
      final r = await eval('''
        (function () {
          var p = document.querySelector('flt-semantics-placeholder');
          if (p) { p.click(); return 'clicked'; }
          return document.querySelectorAll('flt-semantics').length > 0 ? 'open' : null;
        })()
      ''');
      return r != null ? true : null;
    }, what: '无障碍树');
  }

  /// 这一份页面是什么时候开始的（performance.timeOrigin）；页面整页重新进来
  /// 之后它会变。
  Future<Object?> timeOrigin() => eval('performance.timeOrigin');

  Future<void> waitReload(Object? previous,
      {Duration timeout = const Duration(seconds: 30)}) async {
    await pollUntil(() async {
      final now = await timeOrigin();
      return now != previous ? true : null;
    }, timeout: timeout, what: '页面重新进来');
  }

  /// 等页面上（无障碍树里）出现 [text]。
  Future<void> waitText(String text,
      {Duration timeout = const Duration(seconds: 30)}) async {
    await pollUntil(() async {
      for (final node in await _semantics()) {
        if ((node['label'] as String? ?? '').contains(text) ||
            (node['text'] as String? ?? '').contains(text)) {
          return true;
        }
      }
      return null;
    }, timeout: timeout, what: '页面上出现「$text」');
  }

  /// 等播放栏上显示的是 [title]：桌面播放栏的标题自己是一个节点（说明正好是
  /// 标题）；手机迷你栏没有单独的标题，进度条的说明是「标题 + 百分比」。列表里
  /// 那一行的说明还带着序号、来源和时长，不会算进来。
  Future<void> waitTitleOnBar(String title,
      {Duration timeout = const Duration(seconds: 10)}) async {
    await pollUntil(() async {
      for (final node in await _semantics()) {
        final label = node['label'] as String? ?? '';
        if (label == title) return true;
        if (node['role'] == 'progressbar' && label.startsWith(title)) {
          return true;
        }
      }
      return null;
    }, timeout: timeout, what: '播放栏上显示「$title」');
  }

  /// 把无障碍树里有字的东西打出来（调的时候看）。
  Future<void> dumpSemantics(String stage) async {
    final nodes = await _semantics();
    stdout.writeln('---- semantics ($stage): ${nodes.length} ----');
    for (final n in nodes.take(80)) {
      stdout.writeln(n);
    }
  }

  /// 把页面上所有输入框各打一行（在哪、多大、提示文字、焦点在谁身上）。输入框
  /// 出问题的时候对着看。
  Future<void> dumpInputs() async {
    final lines = await eval(r'''
      (function () {
        var out = [];
        var all = document.querySelectorAll('input, textarea');
        for (var i = 0; i < all.length; i++) {
          var e = all[i], r = e.getBoundingClientRect();
          out.push(e.tagName + '.' + e.className +
                    ' placeholder=' + e.placeholder +
                    ' aria-label=' + (e.getAttribute('aria-label') || '') +
                    ' rect=' + [r.left, r.top, r.width, r.height].map(Math.round).join(',') +
                    ' parent=' + (e.parentElement ? e.parentElement.tagName : ''));
        }
        var a = document.activeElement;
        out.push('焦点在：' + (a ? a.tagName + '.' + a.className : '没有'));
        return out;
      })()
    ''');
    stdout.writeln('---- 输入框（出问题时）----');
    for (final line in (lines as List).cast<String>()) {
      stdout.writeln(line);
    }
  }

  Future<List<Map<String, Object?>>> _semantics() async {
    // 原样交给浏览器的脚本（原始字符串：里面正则的 \s 不能让 Dart 吃掉）。
    final raw = await eval(r'''
      (function () {
        var out = [];
        document.querySelectorAll('flt-semantics').forEach(function (e) {
          var r = e.getBoundingClientRect();
          var label = e.getAttribute('aria-label') || '';
          var text = (e.textContent || '').trim().replace(/\s+/g, ' ').slice(0, 80);
          if (!label && !text) return;
          if (r.width < 1 || r.height < 1) return;
          out.push({role: e.getAttribute('role') || '', label: label.slice(0, 80),
                    text: text, x: r.left, y: r.top, w: r.width, h: r.height});
        });
        return out;
      })()
    ''');
    return (raw as List).cast<Map<String, Object?>>();
  }

  /// 真的鼠标点一下页面里 [selector] 选中的第一个元素的中心。
  Future<void> clickSelector(String selector, {int clicks = 1}) async {
    final rect = await eval('''
      (function () {
        var e = document.querySelector(${jsonEncode(selector)});
        if (!e) return null;
        var r = e.getBoundingClientRect();
        return {x: r.left + r.width / 2, y: r.top + r.height / 2};
      })()
    ''');
    if (rect == null) {
      throw StateError('页面上没有 $selector');
    }
    await clickAt((rect as Map)['x'] as num, rect['y'] as num, clicks: clicks);
  }

  Future<void> clickAt(num x, num y, {int clicks = 1}) async {
    await send('Input.dispatchMouseEvent', {
      'type': 'mouseMoved',
      'x': x,
      'y': y,
    });
    for (var i = 1; i <= clicks; i++) {
      await send('Input.dispatchMouseEvent', {
        'type': 'mousePressed',
        'x': x,
        'y': y,
        'button': 'left',
        'buttons': 1,
        'clickCount': i,
      });
      await send('Input.dispatchMouseEvent', {
        'type': 'mouseReleased',
        'x': x,
        'y': y,
        'button': 'left',
        'buttons': 0,
        'clickCount': i,
      });
      if (i < clicks) {
        // 落在 Flutter DoubleTapGestureRecognizer 的 [40ms, 300ms] 窗口正中，
        // 避免机器卡帧把两下并进同一帧（<40ms）而被当作误触丢掉。
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  /// 手指在 (x, y) 点一下（触摸事件）：Flutter 按「不是鼠标」处理，点一下一首歌
  /// 就是播放。
  Future<void> tapAt(num x, num y) async {
    await send('Input.dispatchTouchEvent', {
      'type': 'touchStart',
      'touchPoints': [
        {'x': x, 'y': y, 'radiusX': 1, 'radiusY': 1, 'force': 1, 'id': 1},
      ],
    });
    await send('Input.dispatchTouchEvent', {
      'type': 'touchEnd',
      'touchPoints': <Object>[],
    });
  }

  /// 点进页面上某个输入框（[label] 是它在无障碍树里的名字），之后打字才进得去。
  ///
  /// 找的是无障碍节点里的那个 <input>：无障碍树一开，引擎就给界面上每个输入框在
  /// 它的节点里放一个透明的 <input>。**不找文字编辑宿主
  /// （flt-text-editing-host）里的那一个**：它只在「界面先要了输入焦点、之后才开
  /// 无障碍树」时才有。顺序反过来的话（机器慢的时候开无障碍树的点击会赶在界面
  /// 要焦点之前——2026-12-14 CI 上就撞上过），引擎直接拿无障碍节点里的 <input>
  /// 打字，宿主里没有带提示文字的输入框，等它就是白等。
  Future<void> clickEditingField(String label) async {
    final selector =
        'flt-semantics input[data-semantics-role="text-field"][aria-label=${jsonEncode(label)}]';
    await pollUntil(() async {
      final ready = await eval('''
        (function () {
          var e = document.querySelector(${jsonEncode(selector)});
          if (!e) return null;
          return e.getBoundingClientRect().width > 0 ? true : null;
        })()
      ''');
      return ready == true ? true : null;
    }, what: '输入框「$label」');
    // 这一份页面走的是哪一种做法，记一行：两个场景各固定走一种（见文件头第四条），
    // 日志里对得上才算两种都验过。
    final hostInput = await eval(
        'document.querySelector("flt-text-editing-host input.flt-text-editing") !== null');
    stdout.writeln(
        '打字走的做法：${hostInput == true ? '文字编辑宿主里有输入框（界面先要的焦点）' : '只有无障碍节点里的输入框（无障碍树先开）'}');
    await clickSelector(selector);
    // Flutter 把焦点交给输入框要到下一帧。
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }

  /// 在有光标的输入框里打字（真的键盘输入，不是改 DOM）。
  Future<void> type(String text) async {
    await send('Input.insertText', {'text': text});
  }

  Future<void> pressEnter() async {
    await send('Input.dispatchKeyEvent', {
      'type': 'keyDown',
      'key': 'Enter',
      'code': 'Enter',
      'windowsVirtualKeyCode': 13,
      'nativeVirtualKeyCode': 13,
      'text': '\r',
      'unmodifiedText': '\r',
    });
    await send('Input.dispatchKeyEvent', {
      'type': 'keyUp',
      'key': 'Enter',
      'code': 'Enter',
      'windowsVirtualKeyCode': 13,
      'nativeVirtualKeyCode': 13,
    });
  }

  /// 无障碍树里文字含 [text] 的那一个的中心（一行歌的说明是「序号、标题、
  /// 来源、时长」拼成的，所以是「含」；几个都匹配时取最小的那个）。
  Future<({num x, num y})> _centerOfText(String text) async {
    final nodes = await _semantics();
    Map<String, Object?>? best;
    for (final node in nodes) {
      final label = (node['label'] as String? ?? '');
      final content = (node['text'] as String? ?? '');
      if (!label.contains(text) && !content.contains(text)) continue;
      if (best == null ||
          (node['w'] as num) * (node['h'] as num) <
              (best['w'] as num) * (best['h'] as num)) {
        best = node;
      }
    }
    if (best == null) {
      throw StateError('页面上找不到「$text」可以点的东西');
    }
    return (
      x: (best['x'] as num) + (best['w'] as num) / 2,
      y: (best['y'] as num) + (best['h'] as num) / 2,
    );
  }

  /// 鼠标点击：无障碍树里文字含 [text] 的那一个，按下、抬起 [clicks] 次
  /// （双击 = 2）。
  Future<void> clickText(String text, {int clicks = 1}) async {
    final center = await _centerOfText(text);
    await clickAt(center.x, center.y, clicks: clicks);
  }

  /// 手指点一下：无障碍树里文字含 [text] 的那一个。
  Future<void> tapText(String text) async {
    final center = await _centerOfText(text);
    await tapAt(center.x, center.y);
  }

  /// 等播放栏上的「播到哪儿了」真的往前走（网页上的 <audio> 不挂在 DOM 里，从
  /// 外面摸不到它；播放栏上的数是定时从它的 currentTime 读出来的，动了就是在
  /// 放）。顺带盯着浏览器有没有报媒体错误。
  Future<void> waitPlaying(
      {Duration timeout = const Duration(seconds: 20)}) async {
    num? first;
    await pollUntil(() async {
      if (mediaErrors.isNotEmpty) {
        throw StateError('浏览器报了媒体错误：$mediaErrors');
      }
      final now = await _playhead();
      if (now == null || now == 0) return null;
      final base = first;
      if (base == null) {
        first = now;
        return null;
      }
      return now > base ? true : null;
    }, timeout: timeout, what: '播放栏上的进度往前走');
  }

  static final _mmss = RegExp(r'\b(\d{2}):(\d{2})\b');
  static final _trailingNumber = RegExp(r'(\d+)\s*$');

  /// 播放栏上读得到的「播到哪儿了」：桌面播放栏的时间写成 mm:ss（「00:03」），
  /// 位置比总时长小，取最小的那个（列表里的时长写成 m:ss，不会混进来）；手机
  /// 迷你栏没有时间，读进度条说明末尾的百分比。都没有就回 null。
  Future<num?> _playhead() async {
    num? seconds;
    num? percent;
    for (final node in await _semantics()) {
      final label = node['label'] as String? ?? '';
      for (final match in _mmss.allMatches(label)) {
        final value =
            int.parse(match.group(1)!) * 60 + int.parse(match.group(2)!);
        if (seconds == null || value < seconds) seconds = value;
      }
      if (node['role'] == 'progressbar') {
        final match = _trailingNumber.firstMatch(label.trim());
        if (match != null) percent = num.parse(match.group(1)!);
      }
    }
    return seconds ?? percent;
  }

  Future<void> shot(String name) async {
    final dir = _shotsDir;
    if (dir == null) return;
    final result = await send('Page.captureScreenshot', {'format': 'png'});
    Directory(dir).createSync(recursive: true);
    File('$dir${Platform.pathSeparator}$name.png')
        .writeAsBytesSync(base64Decode(result['data'] as String));
  }

  Future<void> close() async {
    try {
      _ws.close();
    } on Object {
      // 已经断了就算了。
    }
    await _sub.cancel();
    _process.kill();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    deleteTempDir(_profile);
  }
}

/// 每 100 毫秒问一次 [probe]，回非 null 就算好了；超过 [timeout] 报
/// 「等 [what] 超时」。
Future<void> pollUntil(Future<Object?> Function() probe,
    {Duration timeout = const Duration(seconds: 30),
    required String what}) async {
  final deadline = DateTime.now().add(timeout);
  while (true) {
    final value = await probe();
    if (value != null) return;
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('等「$what」超时（${timeout.inSeconds} 秒）');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}
