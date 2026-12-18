// 网页端系统媒体控制（navigator.mediaSession）的开关文件（design.md §23.4）。
// 原生端走 MethodChannel（Windows SMTC / Android MediaSession / iOS MPNowPlaying），
// 网页端走浏览器 Media Session API，让手机浏览器与桌面浏览器的锁屏卡片和媒体键
// 也能随切歌实时更新。
export 'web_media_session_stub.dart'
    if (dart.library.js_interop) 'web_media_session_web.dart';
