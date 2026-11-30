// §6.3 的媒体后端抽象：PlayerService 只认这一层接口，不直接碰
// media_kit——media_kit 的 `Player` 要加载 libmpv 原生库，widget/纯逻辑
// 用例里起不来（和 CoreClient 不建 fake 的立场不同：那边分歧风险在
// 「Dart 与 C++ 的理解是否一致」，这边的分歧风险在「状态机/队列规则
// 是否按 §6.3 走」，后者不依赖真解码器，用假后端全测掉）。
//
// 真实现是 [MediaKitAudioBackend]（App 运行时用）；用例里用假实现
// （test/playback/fake_audio_backend.dart）。
library;

import 'package:media_kit/media_kit.dart';

/// 后端约定：
///  · `open` 是异步的——文件拉不开、解码不了这类失败**优先走 [errors]
///    流**（media_kit 把 open 的失败也发在 stream.error 上），open 自身
///    的 Future 只承载「请求已提交」；
///  · 音量在这层是**线性 0..1**，感知映射（v²）由 PlayerService 做，
///    因为持久化存的是线性值（§6.3），映射是播放器侧的事；
///  · 所有流都是 broadcast：谁订阅谁收，先后顺序由订阅方保证。
abstract class AudioBackend {
  /// 打开并（autoPlay 时）开始播放。URI 兼容 http(s)——试听（§6.4）与
  /// 本地文件走同一入口。
  Future<void> open(String uri, {required bool autoPlay});

  Future<void> play();
  Future<void> pause();

  /// 跳到位置（毫秒）。
  Future<void> seek(int positionMs);

  /// 0..1 的增益（PlayerService 已做过 v² 映射）。各后端自己换算到
  /// 底层的量程。
  Future<void> setVolume(double linear);

  /// 播放速度（1.0 = 原速，FR-5.3）。变速不变调；换曲后沿用。
  Future<void> setRate(double rate);

  Future<void> dispose();

  /// 当前位置（毫秒），节流由后端定（media_kit 大约每 100ms 一条）。
  Stream<int> get positionMs;

  /// 总时长（毫秒）。还没拿到时长时是 0。
  Stream<int> get durationMs;

  /// 当前曲目自然播完。手动 next 不走这条。
  Stream<bool> get completed;

  /// 播放中与否（含 open 后的自动播）。
  Stream<bool> get playing;

  /// 打开/解码失败的描述。发到这条流的错误会让 PlayerService 走
  /// 「通知用户 + 自动下一首」（§6.3 的错误分支）。
  Stream<String> get errors;
}

/// media_kit（libmpv）的真实现。一个 App 一个实例就够了：切换曲目
/// 复用同一个 `Player`（open 会替换当前源），不销毁重建。
class MediaKitAudioBackend implements AudioBackend {
  MediaKitAudioBackend() : _player = Player();

  final Player _player;

  @override
  Future<void> open(String uri, {required bool autoPlay}) =>
      _player.open(Media(uri), play: autoPlay);

  @override
  Future<void> play() => _player.play();

  @override
  Future<void> pause() => _player.pause();

  @override
  Future<void> seek(int positionMs) async {
    // open 返回时 mpv 还没真载入文件：这时的 seek 被静默丢掉（启动恢复
    // 断点就是这么丢的——暂停着 open 完立刻 seek，按播放从 0 开始）。
    // 时长出来 = 文件载入完，等到它再 seek；直播流没有时长，等不到就算了。
    if (_player.state.duration == Duration.zero) {
      try {
        await _player.stream.duration
            .firstWhere((d) => d > Duration.zero)
            .timeout(_loadTimeout);
      } on Object {
        // 超时 / 流关了：照旧 seek 一次，丢了也只是从头播。
      }
    }
    await _player.seek(Duration(milliseconds: positionMs));
  }

  static const _loadTimeout = Duration(seconds: 5);

  @override
  Future<void> setVolume(double linear) =>
      // mpv 的 volume 属性是 0..100（media_kit 原样透传），直接给 0..1
      // 就是「几乎静音」。
      _player.setVolume(linear * 100);

  @override
  Future<void> setRate(double rate) =>
      // mpv 的 speed 属性：audio-pitch-correction 缺省开（scaletempo2），
      // 变速不变调。它是播放器级属性，open 换曲不会重置。
      _player.setRate(rate);

  @override
  Future<void> dispose() => _player.dispose();

  @override
  Stream<int> get positionMs =>
      _player.stream.position.map((d) => d.inMilliseconds);

  @override
  Stream<int> get durationMs =>
      _player.stream.duration.map((d) => d.inMilliseconds);

  @override
  Stream<bool> get completed => _player.stream.completed;

  @override
  Stream<bool> get playing => _player.stream.playing;

  @override
  Stream<String> get errors => _player.stream.error;
}
