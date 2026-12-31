import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sources/media_proxy.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

class _MemStorage extends StorageProvider {
  _MemStorage(this.bytes);

  final Uint8List bytes;

  @override
  String get kind => 'fake';

  @override
  StorageCaps get caps => const StorageCaps(
        canWrite: false,
        rangeRead: true,
        maxConcurrent: 2,
        requestsPerSec: 10,
      );

  @override
  Future<void> ensureAuthorized() async {}

  @override
  Future<List<RemoteEntry>> list(String dir, {String? dirLocator}) async =>
      const [];

  @override
  Future<RemoteEntry?> stat(String path) async => RemoteEntry(
        path,
        size: bytes.length,
        mtimeSec: 1,
        etag: 'e1',
      );

  @override
  Future<RemoteBody> openRead(
    RemoteEntry file, {
    int? start,
    int? endInclusive,
  }) async {
    final s = start ?? 0;
    final e = endInclusive ?? (bytes.length - 1);
    final slice = bytes.sublist(s, e + 1);
    return RemoteBody(
      Stream.value(slice),
      totalLength: bytes.length,
      contentLength: slice.length,
      contentType: 'audio/flac',
    );
  }

  @override
  Future<void> writeFile(String path, Uint8List data) =>
      throw UnimplementedError();

  @override
  Future<void> delete(String path) => throw UnimplementedError();

  @override
  Future<void> mkdirs(String dir) => throw UnimplementedError();
}

Future<List<int>> _getBytes(String url) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(Uri.parse(url));
    final res = await req.close();
    expect(res.statusCode, HttpStatus.ok);
    return await res.expand((c) => c).toList();
  } finally {
    client.close(force: true);
  }
}

void main() {
  test('MediaProxy 在 close 后再次调用 urlFor 会重新绑定并正常提供音频', () async {
    final data = Uint8List.fromList(List.generate(64, (i) => i));
    final proxy = MediaProxy((id) async => (
          file: RemoteEntry(
            '/demo.flac',
            size: data.length,
            mtimeSec: 1,
            etag: 'e1',
          ),
          provider: _MemStorage(data),
        ));
    addTearDown(proxy.close);

    final url1 = await proxy.urlFor('t1');
    expect(await _getBytes(url1), data);

    await proxy.close();
    final url2 = await proxy.urlFor('t1');
    expect(await _getBytes(url2), data);
  });

  test('MediaProxy 底层监听被外部关闭（模拟 iOS 挂起回收）后自动探活重绑新端口', () async {
    final data = Uint8List.fromList(List.generate(32, (i) => 100 - i));
    final proxy = MediaProxy((id) async => (
          file: RemoteEntry(
            '/demo.flac',
            size: data.length,
            mtimeSec: 1,
            etag: 'e1',
          ),
          provider: _MemStorage(data),
        ));
    addTearDown(proxy.close);

    final url1 = await proxy.urlFor('t1');
    expect(await _getBytes(url1), data);

    // 模拟 iOS 系统直接回收底层监听 socket。
    final deadServer = proxy.debugActiveServer;
    expect(deadServer, isNotNull);
    await deadServer!.close(force: true);

    final url2 = await proxy.urlFor('t1');
    expect(await _getBytes(url2), data);
  });
}
