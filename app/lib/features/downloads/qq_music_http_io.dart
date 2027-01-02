// 原生端 QQ 音乐 HTTP 传输层（走 dart:io HttpClient，复用应用代理配置）。
library;

import 'dart:convert';
import 'dart:io';

import '../../core/net/proxy.dart';
import '../../platform/system_proxy.dart' show readSystemProxy;
import '../sources/http_factory.dart';
import 'qq_music_client.dart';

class QqMusicHttpTransport {
  QqMusicHttpTransport({HttpClient? client})
      : _client = client ?? storageHttpClient();

  /// 走全局「网络代理」设置的传输层（供 YouTube Music 等需要代理的海外源使用）。
  factory QqMusicHttpTransport.proxied({
    required ProxySettings Function() settings,
  }) {
    final rules = ProxyRules(settings: settings, system: readSystemProxy);
    return QqMusicHttpTransport(
      client: storageHttpClient(findProxy: rules.findProxy),
    );
  }

  final HttpClient _client;
  static const _timeout = Duration(seconds: 25);

  Future<({int statusCode, String body})> post(
    Uri uri,
    Map<String, String> headers,
    String body,
  ) async {
    final request = await _client.postUrl(uri).timeout(_timeout);
    headers.forEach(request.headers.set);
    final bytes = utf8.encode(body);
    request.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close().timeout(_timeout);
    final text = await _readTextBody(response);
    return (statusCode: response.statusCode, body: text);
  }

  Future<({int statusCode, String body})> get(
    Uri uri,
    Map<String, String> headers,
  ) async {
    final request = await _client.getUrl(uri).timeout(_timeout);
    headers.forEach(request.headers.set);
    final response = await request.close().timeout(_timeout);
    final text = await _readTextBody(response);
    return (statusCode: response.statusCode, body: text);
  }

  /// 读取文本/JSON 响应体：storageHttpClient 默认关闭了 autoUncompress（保护网盘 Range 字节流），
  /// 但 QQ / 网易云 / 酷狗 / 酷我接口常直接返回 gzip，这里按响应头或魔数统一解压。
  Future<String> _readTextBody(HttpClientResponse response) async {
    final encoding =
        (response.headers.value(HttpHeaders.contentEncodingHeader) ?? '')
            .trim()
            .toLowerCase();
    final bytes = <int>[];
    await for (final chunk in response.timeout(_timeout)) {
      bytes.addAll(chunk);
    }
    List<int> decoded = bytes;
    if (encoding.contains('gzip') ||
        (bytes.length >= 2 && bytes[0] == 0x1f && bytes[1] == 0x8b)) {
      decoded = gzip.decode(bytes);
    } else if (encoding.contains('deflate')) {
      decoded = zlib.decode(bytes);
    }
    return utf8.decode(decoded, allowMalformed: true);
  }

  /// 流式下载音频文件到 [targetFile]，通过 [onProgress] 回报 `(received, total)`。
  Future<int> downloadToFile(
    Uri uri,
    File targetFile, {
    Map<String, String> headers = const {},
    void Function(int received, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final request = await _client.getUrl(uri).timeout(_timeout);
    headers.forEach(request.headers.set);
    final response = await request.close().timeout(const Duration(seconds: 40));
    if (response.statusCode != 200) {
      await response.drain<void>();
      throw HttpException('HTTP ${response.statusCode}', uri: uri);
    }
    final total = response.contentLength;
    await targetFile.parent.create(recursive: true);
    final sink = targetFile.openWrite();
    var received = 0;
    try {
      await for (final chunk in response) {
        if (isCancelled?.call() == true) {
          throw const CancelledDownloadException();
        }
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
      await sink.close();
      if (received <= 0) {
        throw const HttpException('Empty audio response');
      }
      return received;
    } on Object {
      try {
        await sink.close();
      } on Object {
        // 忽略关闭异常。
      }
      if (await targetFile.exists()) {
        try {
          await targetFile.delete();
        } on Object {
          // 忽略清理异常。
        }
      }
      rethrow;
    }
  }

  void close() => _client.close(force: true);
}

class CancelledDownloadException implements Exception {
  const CancelledDownloadException();
}

bool isCancelledDownloadError(Object error) =>
    error is CancelledDownloadException;

QqMusicClient createDefaultQqMusicClient({HttpClient? client}) {
  final transport = QqMusicHttpTransport(client: client);
  return QqMusicClient(post: transport.post, get: transport.get);
}
