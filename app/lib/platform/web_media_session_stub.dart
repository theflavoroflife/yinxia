// 原生端（Windows / Android / iOS / Dart VM 测试）的网页媒体会话替身：全部空操作。

class WebMediaSession {
  WebMediaSession();

  static void rebindActive() {}

  bool get supported => false;

  void attach({
    required void Function(String button) onButton,
    required void Function(int positionMs) onSeek,
  }) {}

  void update(Map<String, Object> state) {}

  void dispose() {}
}
