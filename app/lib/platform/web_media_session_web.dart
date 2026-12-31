// 网页端锁屏 / 媒体键桥接（navigator.mediaSession）：
// 让 iOS Safari / Android Chrome / 桌面浏览器在切歌、锁屏、后台播放时，
// 系统媒体卡片同步显示当前曲名、歌手/专辑、封面、进度条，并响应播放/暂停/切歌/拖动。
// 仅依赖 dart:js_interop 与 dart:js_interop_unsafe，dart2wasm 与 dart2js 均可编译。
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

class WebMediaSession {
  WebMediaSession() {
    _active = this;
  }

  static WebMediaSession? _active;

  /// 供 HtmlAudioBackend 在原生 `<audio>` 的 `playing` / `loadedmetadata` 事件里
  /// 同步调用：iOS Safari 要求在音频真正进入播放态时绑定 `previoustrack` /
  /// `nexttrack`，否则锁屏控件会回退成「后退 10 秒 / 前进 10 秒」。
  static void rebindActive() {
    final active = _active;
    if (active == null || !active._attached) return;
    final ms = active._session();
    if (ms == null) return;
    active._bindHandlers(ms);
  }

  JSObject? _session() {
    final nav = globalContext['navigator'];
    if (nav == null || nav.isUndefinedOrNull) return null;
    final ms = (nav as JSObject)['mediaSession'];
    if (ms == null || ms.isUndefinedOrNull) return null;
    return ms as JSObject;
  }

  bool get supported => _session() != null;

  bool _attached = false;
  String _lastMetaKey = '';
  String _lastStatus = '';
  JSFunction? _playFn;
  JSFunction? _pauseFn;
  JSFunction? _prevFn;
  JSFunction? _nextFn;
  JSFunction? _seekToFn;

  void _bindHandlers(JSObject ms) {
    void bind(String action, JSFunction? handler) {
      try {
        ms.callMethod('setActionHandler'.toJS, action.toJS, handler);
      } on Object {
        // 个别浏览器不支持某些 action（如 stop / seekto），忽略即可。
      }
    }

    // iOS Safari 锁屏卡片：显式清掉 seekbackward / seekforward，避免系统把
    // 中间两侧回退成「后退 10 秒 / 前进 10 秒」而不是「上一首 / 下一首」。
    // 也不注册 stop（音乐播放器不需要 stop，部分 WebKit 版本会干扰按钮布局）。
    bind('seekbackward', null);
    bind('seekforward', null);
    bind('stop', null);
    bind('play', _playFn);
    bind('pause', _pauseFn);
    bind('seekto', _seekToFn);
    // previoustrack / nexttrack 放在最后绑定，确保在 iOS NowPlaying 判定中优先生效。
    bind('previoustrack', _prevFn);
    bind('nexttrack', _nextFn);
  }

  void attach({
    required void Function(String button) onButton,
    required void Function(int positionMs) onSeek,
  }) {
    if (_attached) return;
    final ms = _session();
    if (ms == null) return;
    _attached = true;

    _playFn = (() => onButton('play')).toJS;
    _pauseFn = (() => onButton('pause')).toJS;
    _prevFn = (() => onButton('previous')).toJS;
    _nextFn = (() => onButton('next')).toJS;
    _seekToFn = ((JSAny? details) {
      if (details == null || details.isUndefinedOrNull) return;
      final obj = details as JSObject;
      final seekTime = obj['seekTime'];
      if (seekTime != null && seekTime.typeofEquals('number')) {
        final sec = (seekTime as JSNumber).toDartDouble;
        if (sec.isFinite && sec >= 0) {
          onSeek((sec * 1000).round());
        }
      }
    }).toJS;

    _bindHandlers(ms);
  }

  void update(Map<String, Object> state) {
    final ms = _session();
    if (ms == null) return;
    final status = state['status'] as String? ?? 'closed';
    if (status == 'closed') {
      _lastMetaKey = '';
      _lastStatus = '';
      try {
        ms['playbackState'] = 'none'.toJS;
        ms['metadata'] = null;
      } on Object {
        // 忽略个别浏览器只读属性异常。
      }
      return;
    }

    final title = state['title'] as String? ?? '';
    final artist = state['artist'] as String? ?? '';
    final album = state['album'] as String? ?? '';
    final coverPath = state['coverPath'] as String? ?? '';
    final trackId = state['trackId'] as String? ?? '';
    final positionMs = (state['positionMs'] as num?)?.toInt() ?? 0;
    final durationMs = (state['durationMs'] as num?)?.toInt() ?? 0;
    final rate = (state['rate'] as num?)?.toDouble() ?? 1.0;

    try {
      ms['playbackState'] = (status == 'playing' ? 'playing' : 'paused').toJS;
    } on Object {
      // 忽略。
    }

    final displayArtist =
        (artist.isNotEmpty && album.isNotEmpty && album != artist)
            ? '$artist / $album'
            : (artist.isNotEmpty ? artist : album);
    final metaKey = '$trackId|$title|$displayArtist|$album|$coverPath';
    final metaChanged = metaKey != _lastMetaKey;
    final becamePlaying = status == 'playing' && _lastStatus != 'playing';
    _lastStatus = status;
    if (metaChanged) {
      _lastMetaKey = metaKey;
      final ctor = globalContext['MediaMetadata'];
      if (ctor != null && ctor.typeofEquals('function')) {
        final init = JSObject()
          ..['title'] = title.toJS
          ..['artist'] = displayArtist.toJS
          ..['album'] = album.toJS;
        final artworkUrl =
            coverPath.isNotEmpty ? coverPath : 'icons/Icon-512.png';
        final art = JSObject()
          ..['src'] = artworkUrl.toJS
          ..['sizes'] = (coverPath.isNotEmpty ? '320x320' : '512x512').toJS;
        init['artwork'] = <JSObject>[art].toJS;
        try {
          ms['metadata'] =
              (ctor as JSFunction).callAsConstructor<JSObject>(init);
        } on Object {
          // 忽略浏览器构造 MediaMetadata 失败。
        }
      }
    }

    if (durationMs > 0) {
      final durationSec = durationMs / 1000.0;
      final clampedPos = (positionMs / 1000.0).clamp(0.0, durationSec);
      final posState = JSObject()
        ..['duration'] = durationSec.toJS
        ..['playbackRate'] = (rate > 0 ? rate : 1.0).toJS
        ..['position'] = clampedPos.toJS;
      try {
        ms.callMethod('setPositionState'.toJS, posState);
      } on Object {
        // 部分移动端浏览器不支持或不允许在未就绪时设 positionState。
      }
    }

    // iOS Safari 会在切歌 / 开始播放 / 设完 positionState 后丢弃启动阶段注册的
    // MediaSession 处理器，回退成默认「↺10 / ↻10」。放到最后再绑一次确保生效。
    if (_attached && (metaChanged || becamePlaying)) {
      _bindHandlers(ms);
    }
  }

  void dispose() {
    if (identical(_active, this)) _active = null;
    if (!_attached) return;
    _attached = false;
    final ms = _session();
    if (ms == null) return;
    for (final action in const [
      'play',
      'pause',
      'stop',
      'previoustrack',
      'nexttrack',
      'seekbackward',
      'seekforward',
      'seekto',
    ]) {
      try {
        ms.callMethod('setActionHandler'.toJS, action.toJS, null);
      } on Object {
        // 忽略。
      }
    }
    try {
      ms['playbackState'] = 'none'.toJS;
      ms['metadata'] = null;
    } on Object {
      // 忽略。
    }
  }
}
