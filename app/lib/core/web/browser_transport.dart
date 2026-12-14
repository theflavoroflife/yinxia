// design.md §23.4「三种手法」/ §23.8 第 6 步：WebTransport 在浏览器里的那一份——
// fetch 发请求，EventSource 收事件流（SSE）。
//
// 只有网页入口（web_main.dart）import 这个文件：它依赖 package:web，原生端没有
// 这些；用例里对着真服务跑的那一份是 test/features/webservice/io_web_transport.dart。
//
// 会话靠 HttpOnly 的 cookie（配对时服务下的，SameSite=Strict）：网页和接口同源，
// fetch / EventSource 缺省就带上，这里不用管令牌。
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

// package:web 里也有一个 WebTransport（浏览器的 HTTP/3 传输接口），和这里要
// 实现的那个重名，藏掉。
import 'package:web/web.dart' hide WebTransport;

import 'web_core_client.dart';

class BrowserWebTransport implements WebTransport {
  BrowserWebTransport({this.onUnauthorized});

  /// 任何一个请求回了 401（会话没了——最常见的是在电脑那边的设置卡上解除了
  /// 这台浏览器的配对）时调一下。网页入口拿它回到配对页。启动时问「配对过
  /// 没有」那一下也会回 401，入口是问完之后才把它接上的。
  void Function()? onUnauthorized;

  @override
  Future<WebHttpResponse> request(
    String method,
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    String? body,
  }) async {
    // 请求头交给 fetch 的是一个普通的 JS 对象（HeadersInit 认这种写法）。
    final jsHeaders = JSObject();
    headers.forEach((name, value) => jsHeaders[name] = value.toJS);
    final response = await window
        .fetch(
          uri.toString().toJS,
          RequestInit(method: method, headers: jsHeaders, body: body?.toJS),
        )
        .toDart;
    final text = await response.text().toDart;
    if (response.status == 401) onUnauthorized?.call();
    return WebHttpResponse(response.status, text.toDart);
  }

  @override
  Stream<WebStreamEvent> events(Uri uri) {
    // 浏览器的 EventSource 断了会自己重连，重连上了也不告诉调用方。这里一出错
    // 就把它关掉、结束这条流：重连和「重连之后补发事件」都交给 WebCoreClient
    // （它每连上一次都先收到一条 WebStreamConnected）。
    late final EventSource source;
    late final StreamController<WebStreamEvent> controller;
    controller = StreamController<WebStreamEvent>(
      onListen: () {
        source = EventSource(uri.toString());
        source.onopen =
            ((Event _) => controller.add(const WebStreamConnected())).toJS;
        source.onmessage = ((Event event) {
          // SSE 的 data 是一行 JSON（web_service.dart 的 _events）。
          final data = (event as MessageEvent).data.dartify();
          if (data is String) controller.add(WebStreamData(data));
        }).toJS;
        source.onerror = ((Event _) {
          source.close();
          if (!controller.isClosed) controller.close();
        }).toJS;
      },
      onCancel: () => source.close(),
    );
    return controller.stream;
  }
}
