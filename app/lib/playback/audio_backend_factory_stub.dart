// 播放后端的网页那一支——还没有（design.md §23.4 的 html_audio_backend.dart，
// §23.8 第 6 步）。先占着名字，让开关文件两边一致、共用的代码（player_providers.dart）
// 在网页上编得过。
import 'audio_backend.dart';

AudioBackend createAudioBackend() =>
    throw UnsupportedError('网页上的播放后端还没有接（design.md §23.8 第 6 步）');
