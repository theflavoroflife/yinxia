// 播放后端的开关（design.md §23.4「三种手法」第 2 条）：原生用 media_kit（libmpv，
// playback/media_kit_backend.dart）；网页那一支（`<audio>` 元素，
// playback/html_audio_backend.dart）到第 6 步再接，现在 stub 里直接抛。
// player_providers.dart 只 import 这个文件——它自己要在网页上编得过，不能直接
// import media_kit。
export 'audio_backend_factory_stub.dart'
    if (dart.library.io) 'audio_backend_factory_io.dart';
