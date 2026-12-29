// 网页端占位：网页版不内置 QQ 音乐下载器。
library;

class QqMusicCredentialStore {
  QqMusicCredentialStore({required String dataDir});

  Future<String> load() async => '';
  Future<void> save(String cookie) async {}
  Future<void> clear() async {}
}
