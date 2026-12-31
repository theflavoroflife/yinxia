// AudioBackend 在网页上的实现（design.md §23.4「播放后端」、§23.8 第 6 步）：一个
// `<audio>` 元素，地址是网页服务的 `/api/audio/{id}`（同源，Range 请求由服务端回）。
//
// 只有开关文件 audio_backend_factory.dart 在网页那一档指向这里；它依赖 package:web，
// 原生端编不过，所以原生端的用例也编不到这个文件——它在网页上编得过靠 CI 的
// `flutter build web --wasm`，真能出声要到浏览器里看（design.md §23.8 第 8 步）。
// 错误文案那一段是纯的（html_media_errors.dart，有它的用例）。
//
// 网页上不做的：无缝播放、WASAPI 独占（返回「不支持」）。均衡器走浏览器原生的
// Web Audio API（`AudioContext` + `MediaElementAudioSourceNode` + 7 级 peaking
// `BiquadFilterNode`，中心频点与 Q=1.0 和 libmpv 保持一致）。为避免关着均衡器时
// 徒增开销或受自动播放策略干扰，`AudioContext` 惰性创建：仅在开启均衡器且正在播放
// 或按下播放（用户手势内）时挂接，关闭时把 7 段增益平滑归零。交叉淡化要两个后端
// 同时出声，player_providers.dart 没有为网页另写一份，备用的那一个也会是这里的后端
// ——交叉淡化的设置项在网页上不显示、缺省关着，走不到。
//
// 和 media_kit 那一份的几处差别（都是 `<audio>` 的脾气，见各处的注释）：
//  · `play()` 不等它落定——它要到真的开始出声才落定；
//  · 位置一边听 `timeupdate`、一边每 100 毫秒读一次 `currentTime`；
//  · 刚换了 src 时 `seek` 要先等元数据到了再跳。
import 'dart:async';
import 'dart:js_interop';
import 'dart:math' as math;

import 'package:web/web.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../platform/web_media_session.dart';
import 'audio_backend.dart';
import 'html_media_errors.dart';

class HtmlAudioBackend implements AudioBackend {
  /// 可选（静态云端模式注入）：当 Service Worker 音频路径播放失败时，先按真实上游
  /// 状态（401 强制续期令牌、省流副本回退原文件、iOS WKWebView 降级 Blob）尝试恢复；
  /// 恢复不了时可返回更准确的人话 `error`，避免统一误报成「不支持这个格式」。
  static Future<({String? uri, String? error})?> Function(String failedUri)?
      fallbackUriResolver;

  HtmlAudioBackend() : _element = HTMLAudioElement() {
    // 只先取时长这些信息，不预取整段：每首歌都从头流着取。
    _element.preload = 'metadata';
    // iOS WKWebView（如 iPhone Chrome）对不带 crossorigin 的同源媒体请求可能绕过
    // Service Worker 拦截；补 anonymous 并加 playsinline 提高移动端兼容性。
    _element.crossOrigin = 'anonymous';
    _element.setAttribute('playsinline', '');
    _element.onplay = ((Event _) {
      if (_pendingEqGains != null && _audioContext == null) {
        if (_ensureEqGraph()) _applyFilterGains(_pendingEqGains);
      }
      _resumeAudioContext();
      _startPolling();
      _playing.add(true);
      WebMediaSession.rebindActive();
    }).toJS;
    _element.onplaying = ((Event _) {
      WebMediaSession.rebindActive();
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
        // 若走 SW 代理首播即失败且未尝试过降级，先尝试按真实原因恢复（401 续期重试、
        // 省流副本回退原文件、或单次 Blob 降级）。
        final resolver = fallbackUriResolver;
        if (!_retriedFallback &&
            resolver != null &&
            src.contains('/drive-audio/')) {
          _retriedFallback = true;
          final expectedSerial = _serial;
          final shouldAutoPlay = _lastAutoPlay;
          unawaited(() async {
            String? explicitError;
            try {
              final outcome = await resolver(src);
              if (expectedSerial != _serial || _errors.isClosed) return;
              final nextUri = outcome?.uri;
              explicitError = outcome?.error;
              if (nextUri != null && nextUri.isNotEmpty) {
                console.warn(
                    '[Yinxia Audio] SW playback failed, retrying via fallback URI'
                        .toJS);
                _currentUri = nextUri;
                _element.pause();
                _element.src = nextUri;
                _element.load();
                if (shouldAutoPlay) await play();
                return;
              }
            } on Object catch (e) {
              console.error('[Yinxia Audio] fallback recovery failed: $e'.toJS);
            }
            if (expectedSerial != _serial || _errors.isClosed) return;
            if (explicitError != null && explicitError.isNotEmpty) {
              _errors.add(explicitError);
              return;
            }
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

  /// Web Audio API 7 段均衡器节点链（惰性创建，见文件头）。
  AudioContext? _audioContext;
  MediaElementAudioSourceNode? _mediaSource;
  List<BiquadFilterNode>? _eqFilters;
  List<double>? _pendingEqGains;
  bool _eqFailed = false;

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
  final _eqSupported = StreamController<bool>.broadcast();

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
    // 换曲先停掉旧音频，避免浏览器加载新地址期间继续吐出旧曲缓冲区里的声音。
    _element.pause();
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
    // 在用户点击播放的手势内挂接或唤醒 AudioContext，避免 Chrome/Safari 自动播放策略把
    // 均衡器上下文卡在 suspended。
    if (_pendingEqGains != null && _audioContext == null) {
      if (_ensureEqGraph()) _applyFilterGains(_pendingEqGains);
    }
    _resumeAudioContext();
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
  Future<bool> setEqualizer(List<double>? gainsDb) async {
    if (_eqFailed) return false;
    if (gainsDb == null || gainsDb.isEmpty) {
      _pendingEqGains = null;
      if (_eqFilters != null) {
        _applyFilterGains(null);
      }
      return true;
    }
    final normalized = List<double>.generate(
      kEqBands.length,
      (i) => i < gainsDb.length
          ? gainsDb[i].clamp(-kEqGainLimit, kEqGainLimit).toDouble()
          : 0.0,
      growable: false,
    );
    _pendingEqGains = normalized;
    // 已经建好图，或当前正在播放（用户手势内改预设/滑块）：立刻建图并实时生效；
    // 还没开播（如启动恢复配置）则先记下增益，等 play() 时在用户手势里建图。
    if (_audioContext != null || !_element.paused) {
      if (!_ensureEqGraph()) return false;
      _applyFilterGains(normalized);
      _resumeAudioContext();
    }
    return true;
  }

  @override
  Stream<bool> get equalizerSupported => _eqSupported.stream;

  bool _ensureEqGraph() {
    if (_eqFailed) return false;
    if (_audioContext != null && _eqFilters != null) return true;
    try {
      final ctx = AudioContext();
      final source = ctx.createMediaElementSource(_element);
      // 极低采样率设备（如部分蓝牙通话模式）下把滤波中心频点压在奈奎斯特频率以内。
      final maxFreq = ctx.sampleRate * 0.45;
      final filters = <BiquadFilterNode>[];
      AudioNode prev = source;
      for (final hz in kEqBands) {
        final filter = ctx.createBiquadFilter();
        filter.type = 'peaking';
        filter.frequency.value = math.min(hz, maxFreq);
        filter.Q.value = 1.0;
        filter.gain.value = 0.0;
        prev.connect(filter);
        prev = filter;
        filters.add(filter);
      }
      prev.connect(ctx.destination);
      _audioContext = ctx;
      _mediaSource = source;
      _eqFilters = filters;
      return true;
    } on Object catch (e) {
      _eqFailed = true;
      console.warn('[Yinxia Audio] Web Audio EQ init failed: $e'.toJS);
      if (!_eqSupported.isClosed) _eqSupported.add(false);
      return false;
    }
  }

  void _applyFilterGains(List<double>? gainsDb) {
    final ctx = _audioContext;
    final filters = _eqFilters;
    if (ctx == null || filters == null) return;
    final running = ctx.state == 'running';
    final now = ctx.currentTime;
    for (var i = 0; i < filters.length; i++) {
      final target = (gainsDb != null && i < gainsDb.length)
          ? gainsDb[i].clamp(-kEqGainLimit, kEqGainLimit).toDouble()
          : 0.0;
      if (running) {
        // 15ms 指数平滑过渡，切预设或开关均衡器时不会产生爆音。
        filters[i].gain.setTargetAtTime(target, now, 0.015);
      } else {
        filters[i].gain.value = target;
      }
    }
  }

  void _resumeAudioContext() {
    final ctx = _audioContext;
    if (ctx == null || ctx.state == 'running') return;
    unawaited(
        ctx.resume().toDart.then<Object?>((_) => null, onError: (_) => null));
  }

  @override
  Future<void> dispose() async {
    _serial++;
    _stopPolling();
    _metadata = null;
    _pendingEqGains = null;
    try {
      _mediaSource?.disconnect();
      final filters = _eqFilters;
      if (filters != null) {
        for (final f in filters) {
          f.disconnect();
        }
      }
    } on Object {
      // 忽略清理期间的浏览器节点异常。
    }
    _mediaSource = null;
    _eqFilters = null;
    final ctx = _audioContext;
    _audioContext = null;
    if (ctx != null) {
      unawaited(
          ctx.close().toDart.then<Object?>((_) => null, onError: (_) => null));
    }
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
    await _eqSupported.close();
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
