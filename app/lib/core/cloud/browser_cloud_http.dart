// design.md §24.3：浏览器侧的 CloudHttpClient——用 window.fetch 读写二进制和文本。
// 只有 web_main.dart 导入它（依赖 package:web）。
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' hide WebTransport;

import 'drive_web_api.dart';

class BrowserCloudHttpClient implements CloudHttpClient {
  const BrowserCloudHttpClient();

  @override
  Future<CloudHttpResponse> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Uint8List? bodyBytes,
  }) async {
    final jsHeaders = JSObject();
    headers.forEach((name, value) => jsHeaders[name] = value.toJS);
    final init = bodyBytes != null
        ? RequestInit(
            method: method,
            headers: jsHeaders,
            body: bodyBytes.toJS,
          )
        : RequestInit(method: method, headers: jsHeaders);
    final response = await window.fetch(uri.toString().toJS, init).toDart;
    final buffer = await response.arrayBuffer().toDart;
    final bytes = buffer.toDart.asUint8List();
    final outHeaders = <String, String>{};
    for (final k in const ['content-type', 'content-length', 'content-range']) {
      final v = response.headers.get(k);
      if (v != null) outHeaders[k] = v;
    }
    return CloudHttpResponse(
      status: response.status,
      bodyBytes: bytes,
      headers: outHeaders,
    );
  }
}
