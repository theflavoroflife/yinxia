// 播放后端的网页那一支：一个 `<audio>` 元素（playback/html_audio_backend.dart）。只有
// 开关文件 audio_backend_factory.dart 在非 io 的那一档指向这里，原生端编不到。
import 'audio_backend.dart';
import 'html_audio_backend.dart';

AudioBackend createAudioBackend() => HtmlAudioBackend();
