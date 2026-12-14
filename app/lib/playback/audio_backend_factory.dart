// 播放后端的开关（design.md §23.4「三种手法」第 2 条）：网页用 `<audio>` 元素
// （playback/html_audio_backend.dart），原生用 media_kit（libmpv，
// playback/media_kit_backend.dart）。player_providers.dart 只 import 这个文件——
// 它自己要在网页上编得过，不能直接 import 只有一边才编得了的那一份。
//
// 条件 import 的分析器只看写在最前面的那一条地址（design.md §23.4 末尾）：两边对外
// 的东西一样，都只有 createAudioBackend()。
export 'audio_backend_factory_web.dart'
    if (dart.library.io) 'audio_backend_factory_io.dart';
