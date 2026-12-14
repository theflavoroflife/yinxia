// 播放后端的原生实现：media_kit（libmpv）。只有开关文件 audio_backend_factory.dart
// 的 io 那一支指向这里，网页上编不到。
import 'audio_backend.dart';
import 'media_kit_backend.dart';

/// App 运行时用的后端。调用前要先 `MediaKit.ensureInitialized()`（main.dart）。
AudioBackend createAudioBackend() => MediaKitAudioBackend();
