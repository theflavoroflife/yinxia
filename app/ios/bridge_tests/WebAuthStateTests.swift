// Runner/WebAuthState.swift 的用例（入口在 main.swift）：系统授权窗口一次调用的参数
// 校验、窗口怎么结束的归成哪一种结局。

import Foundation

func testWebAuthRequest() throws {
  let page = "https://accounts.google.com/o/oauth2/v2/auth?client_id=x&code_challenge=y"
  let ok = try WebAuthRequest.parse(["url": page, "scheme": "http"])
  expectEqual(ok.url.absoluteString, page, "授权页地址原样")
  expectEqual(ok.callbackScheme, "http", "回调 scheme")
  let upper = try WebAuthRequest.parse(["url": "https://accounts.google.com/", "scheme": "HTTP"])
  expectEqual(upper.callbackScheme, "http", "scheme 统一成小写")
  expectEqual(
    try WebAuthRequest.parse(["url": "https://accounts.google.com/", "scheme": "app.yinxia.com"])
      .callbackScheme,
    "app.yinxia.com", "自定义 scheme 也认")

  func expectRejected(_ arguments: Any?, _ what: String) {
    do {
      _ = try WebAuthRequest.parse(arguments)
      expect(false, "\(what)：应该拒绝")
    } catch let failure as WebAuthRequest.Failure {
      expectEqual(failure.code, "bad_args", "\(what)的错误码")
    } catch {
      expect(false, "\(what)：抛的不是 WebAuthRequest.Failure（\(error)）")
    }
  }

  expectRejected(nil, "没有参数")
  expectRejected(["scheme": "http"], "没给授权页")
  expectRejected(["url": page], "没给回调 scheme")
  expectRejected(["url": "http://accounts.google.com/", "scheme": "http"], "授权页不是 https")
  expectRejected(["url": "http://127.0.0.1:52341/start", "scheme": "http"], "回环地址不当第一页")
  expectRejected(["url": "accounts.google.com/", "scheme": "http"], "授权页没有 scheme")
  expectRejected(["url": "https://", "scheme": "http"], "授权页没有主机名")
  expectRejected(["url": page, "scheme": ""], "scheme 是空的")
  expectRejected(["url": page, "scheme": "http:"], "scheme 里带冒号")
  expectRejected(["url": page, "scheme": "1http"], "scheme 不是字母开头")
  expectRejected(["url": page, "scheme": 1], "scheme 不是字符串")
  expectRejected(["url": 1, "scheme": "http"], "授权页不是字符串")
}

func testWebAuthReply() throws {
  let callback = URL(string: "http://127.0.0.1:1234/callback?code=a%2Bb&state=s")!
  expectEqual(
    WebAuthReply.finish(callback: callback, presentationFailed: false), .callback(callback),
    "跳回来了")
  expectEqual(
    WebAuthReply.finish(callback: callback, presentationFailed: true), .callback(callback),
    "地址在手就以它为准")
  expectEqual(
    WebAuthReply.finish(callback: nil, presentationFailed: false), .cancelled, "用户点了取消")
  expectEqual(
    WebAuthReply.finish(callback: nil, presentationFailed: true), .unavailable, "窗口没弹出来")
  expectEqual(WebAuthReply.cancelled.errorCode, "cancelled", "取消的错误码")
  expectEqual(WebAuthReply.unavailable.errorCode, "unavailable", "弹不出来的错误码")
  expectEqual(WebAuthReply.busy.errorCode, "busy", "重入的错误码")
  expectEqual(WebAuthReply.callback(callback).errorCode, nil, "成功没有错误码")
}
