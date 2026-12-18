// 网页端锁屏 / 媒体键桥接（navigator.mediaSession）：
// 让 iOS Safari / Android Chrome / 桌面浏览器在切歌、锁屏、后台播放时，
// 系统媒体卡片同步显示当前曲名、歌手/专辑、封面、进度条，并响应播放/暂停/切歌/拖动。
// 仅依赖 dart:js_interop 与 dart:js_interop_unsafe，dart2wasm 与 dart2js 均可编译。
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

class WebMediaSession {
  WebMediaSession();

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

  void attach({
    required void Function(String button) onButton,
    required void Function(int positionMs) onSeek,
  }) {
    if (_attached) return;
    final ms = _session();
    if (ms == null) return;
    _attached = true;

    void bind(String action, JSFunction? handler) {
      try {
        ms.callMethod('setActionHandler'.toJS, action.toJS, handler);
      } on Object {
        // 个别浏览器不支持某些 action（如 stop / seekto），忽略即可。
      }
    }

    bind('play', (() => onButton('play')).toJS);
    bind('pause', (() => onButton('pause')).toJS);
    bind('stop', (() => onButton('stop')).toJS);
    bind('previoustrack', (() => onButton('previous')).toJS);
    bind('nexttrack', (() => onButton('next')).toJS);
    bind(
      'seekto',
      ((JSAny? details) {
        if (details == null || details.isUndefinedOrNull) return;
        final obj = details as JSObject;
        final seekTime = obj['seekTime'];
        if (seekTime != null && seekTime.typeofEquals('number')) {
          final sec = (seekTime as JSNumber).toDartDouble;
          if (sec.isFinite && sec >= 0) {
            onSeek((sec * 1000).round());
          }
        }
      }).toJS,
    );
  }

  void update(Map<String, Object> state) {
    final ms = _session();
    if (ms == null) return;
    final status = state['status'] as String? ?? 'closed';
    if (status == 'closed') {
      _lastMetaKey = '';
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
    if (metaKey != _lastMetaKey) {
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
  }

  void dispose() {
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
