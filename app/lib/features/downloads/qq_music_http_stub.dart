// 网页端占位：网页版不内置 QQ 音乐下载器。
library;

import '../../core/net/proxy.dart';
import 'qq_music_client.dart';

class QqMusicHttpTransport {
  QqMusicHttpTransport();

  factory QqMusicHttpTransport.proxied({
    required ProxySettings Function() settings,
  }) =>
      QqMusicHttpTransport();
  Future<({int statusCode, String body})> post(
    Uri uri,
    Map<String, String> headers,
    String body,
  ) =>
      throw UnsupportedError('网页端不支持内置下载');

  Future<({int statusCode, String body})> get(
    Uri uri,
    Map<String, String> headers,
  ) =>
      throw UnsupportedError('网页端不支持内置下载');

  void close() {}
}

bool isCancelledDownloadError(Object error) => false;

QqMusicClient createDefaultQqMusicClient() {
  final transport = QqMusicHttpTransport();
  return QqMusicClient(post: transport.post, get: transport.get);
}
