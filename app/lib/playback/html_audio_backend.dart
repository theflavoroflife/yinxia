// AudioBackend 在网页上的实现（design.md §23.4「播放后端」、§23.8 第 6 步）：一个
// `<audio>` 元素，地址是网页服务的 `/api/audio/{id}`（同源，Range 请求由服务端回）。
//
// 只有开关文件 audio_backend_factory.dart 在网页那一档指向这里；它依赖 package:web，
// 原生端编不过，所以原生端的用例也编不到这个文件——它在网页上编得过靠 CI 的
// `flutter build web --wasm`，真能出声要到浏览器里看（design.md §23.8 第 8 步）。
// 错误文案那一段是纯的（html_media_errors.dart，有它的用例）。
//
// 网页上不做的：无缝播放、均衡器（两个 set 都返回「不支持」）。交叉淡化要两个后端
// 同时出声，player_providers.dart 没有为网页另写一份，备用的那一个也会是这里的后端
// ——交叉淡化的设置项在网页上不显示、缺省关着，走不到。
//
// 和 media_kit 那一份的几处差别（都是 `<audio>` 的脾气，见各处的注释）：
//  · `play()` 不等它落定——它要到真的开始出声才落定；
//  · 位置一边听 `timeupdate`、一边每 100 毫秒读一次 `currentTime`；
//  · 刚换了 src 时 `seek` 要先等元数据到了再跳。
import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import 'audio_backend.dart';
import 'html_media_errors.dart';

class HtmlAudioBackend implements AudioBackend {
  /// 可选（静态云端模式注入）：当 Service Worker 音频路径在 iOS WKWebView 等环境
  /// 首次起播即报错时，原地无缝降级为 Blob URL 再试一次。
  static Future<String?> Function(String failedUri)? fallbackUriResolver;

  HtmlAudioBackend() : _element = HTMLAudioElement() {
    // 只先取时长这些信息，不预取整段：每首歌都从头流着取。
    _element.preload = 'metadata';
    // iOS WKWebView（如 iPhone Chrome）对不带 crossorigin 的同源媒体请求可能绕过
    // Service Worker 拦截；补 anonymous 并加 playsinline 提高移动端兼容性。
    _element.crossOrigin = 'anonymous';
    _element.setAttribute('playsinline', '');
    _element.onplay = ((Event _) {
      _startPolling();
      _playing.add(true);
    }).toJS;
    _element.onpause = ((Event _) {
      _stopPolling();
      _pushPosition();
      _playing.add(false);
    }).toJS;
    _element.onended = ((Event _) {
      _stopPolling();
      _pushPosition();
      _playing.add(false);
      _completed.add(true);
    }).toJS;
    // 浏览器的 timeupdate 大约 250 毫秒才来一次，暂停着拖进度时也来。播放中的
    // 位置靠下面的轮询（100 毫秒），歌词跟着走才不卡。
    _element.ontimeupdate = ((Event _) => _pushPosition()).toJS;
    _element.onseeked = ((Event _) => _pushPosition()).toJS;
    _element.onloadedmetadata = ((Event _) {
      final metadata = _metadata;
      if (metadata != null && !metadata.isCompleted) metadata.complete();
      _pushDuration();
    }).toJS;
    _element.ondurationchange = ((Event _) => _pushDuration()).toJS;
    // 用 addEventListener('error', Event)：HTMLMediaElement 的 error 事件只传 1 个
    // Event 参数；挂 5 参的 onerror 回调在 dart2wasm 下会直接抛 WebAssembly.Exception，
    // 导致错误吞掉、播放栏卡在 00:00。
    _element.addEventListener(
      'error',
      ((Event _) {
        final err = _element.error;
        final code = err?.code;
        final detail = err?.message ?? '';
        final src =
            _element.currentSrc.isNotEmpty ? _element.currentSrc : _currentUri;
        console.error(
            '[Yinxia Audio] error code=$code message=$detail src=$src'.toJS);
        // 若走 SW 代理首播即失败且未尝试过降级，原地自动切 Blob URL 重试一次（兼容
        // iOS Chrome WKWebView 绕过 SW 或个别流式 206 兼容问题）。
        final resolver = fallbackUriResolver;
        if (!_retriedFallback &&
            resolver != null &&
            src.contains('/drive-audio/')) {
          _retriedFallback = true;
          final expectedSerial = _serial;
          final shouldAutoPlay = _lastAutoPlay;
          unawaited(() async {
            try {
              final nextUri = await resolver(src);
              if (expectedSerial != _serial || _errors.isClosed) return;
              if (nextUri != null && nextUri.isNotEmpty) {
                console.warn(
                    '[Yinxia Audio] SW playback failed, retrying via Blob fallback'
                        .toJS);
                _currentUri = nextUri;
                _element.src = nextUri;
                _element.load();
                if (shouldAutoPlay) await play();
                return;
              }
            } on Object catch (e) {
              console.error('[Yinxia Audio] Blob fallback failed: $e'.toJS);
            }
            if (expectedSerial != _serial || _errors.isClosed) return;
            final base = code == null ? null : htmlMediaErrorMessage(code);
            if (base != null) {
              _errors.add(detail.isNotEmpty ? '$base [$detail]' : base);
            }
          }());
          return;
        }
        final base = code == null ? null : htmlMediaErrorMessage(code);
        if (base != null && !_errors.isClosed) {
          _errors.add(detail.isNotEmpty ? '$base [$detail]' : base);
        }
      }).toJS,
    );
  }

  final HTMLAudioElement _element;

  /// 每发一条命令（open / play / pause）加一。`play()` 落定时拿它认「这中间有没有
  /// 别的命令插进来」——被插进来打断的那一次不算播放失败。
  int _serial = 0;
  String _currentUri = '';
  bool _lastAutoPlay = false;
  bool _retriedFallback = false;

  /// 这一次 open 的元数据到了没有（seek 要等它）。
  Completer<void>? _metadata;

  Timer? _poll;

  final _position = StreamController<int>.broadcast();
  final _duration = StreamController<int>.broadcast();
  final _completed = StreamController<bool>.broadcast();
  final _playing = StreamController<bool>.broadcast();
  final _errors = StreamController<String>.broadcast();

  /// 等 open 之后的元数据最多等这么久（和 media_kit 那一份一样）。
  static const _loadTimeout = Duration(seconds: 5);

  @override
  Future<void> open(String uri, {required bool autoPlay}) async {
    _serial++;
    _currentUri = uri;
    _lastAutoPlay = autoPlay;
    _retriedFallback = false;
    _stopPolling();
    _metadata = Completer<void>();
    // 新的一曲：时长和位置都还不知道，先归零。
    _duration.add(0);
    _position.add(0);
    _element.src = uri;
    _element.load();
    if (autoPlay) await play();
  }

  @override
  Future<void> play() async {
    final serial = ++_serial;
    // 不等 play() 落定：它要到真的开始出声才落定（取数据慢时会等一会儿），这期间
    // 的暂停、换曲不该排在它后面。落定了也不一定是成了——没成的在这里处理。
    unawaited(_element.play().toDart.then<Object?>((_) => null,
        onError: (Object error) {
      // 被后来的暂停 / 换曲打断的不算错；文件取不到、格式放不了走的是 error 事件。
      if (serial != _serial || _element.error != null || _errors.isClosed) {
        return null;
      }
      // 走到这儿多半是浏览器不让出声：页面上还一次都没点过。报出去，让界面别停在
      // 「加载中」（design.md §23.9）。
      _errors.add(yxTr('浏览器不让出声：在页面上点一下再按播放'));
      return null;
    }));
  }

  @override
  Future<void> pause() async {
    _serial++;
    _element.pause();
  }

  @override
  Future<void> seek(int positionMs) async {
    final serial = _serial;
    final metadata = _metadata;
    // 时长还不知道（刚换了 src，元数据在路上）时没法跳：等元数据到了再跳，最多
    // 等这么久——等不到也照旧设一次，丢了也只是从头播。
    if (_element.readyState < HTMLMediaElement.HAVE_METADATA &&
        metadata != null) {
      try {
        await metadata.future.timeout(_loadTimeout);
      } on Object {
        // 超时：照旧设一次。
      }
    }
    // 等的这会儿换了曲：别把新的一曲跳到旧位置上。
    if (serial != _serial) return;
    _element.currentTime = positionMs / 1000;
  }

  @override
  Future<void> setVolume(double level) async {
    // 按 v^1.5 心理声学曲线换算成线性振幅（和 PC 端 media_kit_backend 一致），
    // 50% 滑块时振幅 0.354（-9 dB）清晰可闻。iPhone / iPad 上浏览器不归网页管
    // 音量（设了不生效），是已知局限（design.md §23.4）。
    _element.volume = volumeControlToAmplitude(level);
  }

  @override
  Future<void> setRate(double rate) async {
    // 浏览器缺省变速不变调（preservesPitch）；换曲不会把它重置。
    _element.playbackRate = rate;
  }

  @override
  Future<bool> setGapless(bool enabled) async => false;

  @override
  Future<bool> setAudioExclusive(bool enabled) async => false;

  @override
  Future<bool> setEqualizer(List<double>? gainsDb) async => false;

  @override
  Stream<bool> get equalizerSupported => const Stream.empty();

  @override
  Future<void> dispose() async {
    _serial++;
    _stopPolling();
    _metadata = null;
    _element.onplay = null;
    _element.onpause = null;
    _element.onended = null;
    _element.ontimeupdate = null;
    _element.onseeked = null;
    _element.onloadedmetadata = null;
    _element.ondurationchange = null;
    _element.onerror = null;
    // 按 HTML 标准的规矩放开这一路：去掉 src 再 load() 一次，浏览器才断开连接。
    _element.removeAttribute('src');
    _element.load();
    await _position.close();
    await _duration.close();
    await _completed.close();
    await _playing.close();
    await _errors.close();
  }

  void _startPolling() {
    _poll ??= Timer.periodic(const Duration(milliseconds: 100), (_) {
      _pushPosition();
    });
  }

  void _stopPolling() {
    _poll?.cancel();
    _poll = null;
  }

  void _pushPosition() {
    if (_position.isClosed) return;
    _position.add((_element.currentTime * 1000).round());
  }

  void _pushDuration() {
    final duration = _element.duration;
    // 直播流这类没有时长的，浏览器给的是 NaN / 无穷。
    if (!duration.isFinite) return;
    if (!_duration.isClosed) _duration.add((duration * 1000).round());
  }

  @override
  Stream<int> get positionMs => _position.stream;

  @override
  Stream<int> get durationMs => _duration.stream;

  @override
  Stream<bool> get completed => _completed.stream;

  @override
  Stream<bool> get playing => _playing.stream;

  @override
  Stream<String> get errors => _errors.stream;
}
