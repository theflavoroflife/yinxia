// design.md §20.4 落地注：iOS 的系统授权窗口（SystemAuthorization）对着假的
// yinxia/web_auth 通道跑——传给原生的参数、截下来的回调地址怎么交回去、窗口没截住时
// 和这一轮没等到回调就收场时怎么关窗口、原生错误码到 StorageException 的映射、通道不在
// 时的兜底；选 OAuth JSON 的类型组在 iOS 上要带 UTI。
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sources/google_auth.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('yinxia/web_auth');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Object? reply;

  setUp(() {
    calls = [];
    reply = null;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      final value = reply;
      if (value is PlatformException) throw value;
      return value;
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  final authorization =
      Uri.parse('https://accounts.google.com/o/oauth2/v2/auth?state=s');
  final redirect = Uri.parse('http://127.0.0.1:4321/callback');

  GoogleAuthorizationRequest request({void Function(Uri)? intercepted}) =>
      GoogleAuthorizationRequest(
        authorization: authorization,
        redirect: redirect,
        intercepted: intercepted ?? (_) {},
      );

  Future<StorageException> failure() async {
    try {
      await SystemAuthorization().present(request());
    } on StorageException catch (e) {
      return e;
    }
    fail('应当抛 StorageException');
  }

  test('交给原生的是授权页和回调 scheme；截下来的地址原样交给 intercepted', () async {
    reply = 'http://127.0.0.1:4321/callback?code=a%2Bb&state=s';
    final taken = <Uri>[];
    await SystemAuthorization().present(request(intercepted: taken.add));
    expect(calls.single.method, 'present');
    expect(calls.single.arguments, {
      'url': 'https://accounts.google.com/o/oauth2/v2/auth?state=s',
      'scheme': 'http',
    });
    expect(taken.single.queryParameters, {'code': 'a+b', 'state': 's'});
  });

  test('回调从回环端口收到了：叫 dismiss 把窗口关掉', () async {
    // 这是 iOS 上的主路：原生那边先不回话（窗口开着），回调从回环端口来。
    final window = Completer<Object?>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'present' ? window.future : null;
    });
    final pending = request();
    var ended = false;
    final presenting =
        SystemAuthorization().present(pending).whenComplete(() => ended = true);
    await Future<void>.delayed(Duration.zero);
    expect(calls.map((call) => call.method), ['present']);
    // 回环端口收到了回调：真实流程里是 GoogleDesktopAuth 叫的。
    pending.notifyFinished();
    await Future<void>.delayed(Duration.zero);
    expect(calls.map((call) => call.method), ['present', 'dismiss']);
    expect(ended, isFalse, reason: '回调到手之后不必等窗口回话');
    // 窗口被关掉后原生报的是取消：present 抛错，GoogleDesktopAuth 不当成失败。
    window.completeError(PlatformException(code: 'cancelled'));
    await expectLater(
        presenting,
        throwsA(isA<StorageException>()
            .having((e) => e.message, 'message', '已取消 Google 授权')));
  });

  test('这一轮授权没等到回调就收场：也叫 dismiss 把窗口关掉', () async {
    // 超时、换令牌失败都会走到这里：回环端口已经关了，窗口还开着的话下一次点「连接」
    // 原生会回 busy。真实流程里是 GoogleDesktopAuth 在收场时叫 notifyEnded。
    final window = Completer<Object?>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'present' ? window.future : null;
    });
    final pending = request();
    final presenting = SystemAuthorization().present(pending);
    await Future<void>.delayed(Duration.zero);
    pending.notifyEnded();
    await Future<void>.delayed(Duration.zero);
    expect(calls.map((call) => call.method), ['present', 'dismiss']);
    // 窗口关掉后原生报取消；这一轮早就以别的理由收场了，这里抛的错没人当回事。
    window.completeError(PlatformException(code: 'cancelled'));
    await expectLater(presenting, throwsA(isA<StorageException>()));
  });

  test('选 OAuth JSON 的类型组带着 UTI 和 MIME：兼容 iOS 与旧版 Android 文件选择器', () {
    // file_selector_ios 遇到只有 extensions 的类型组会抛 ArgumentError；
    // 旧版 Android 的 MimeTypeMap 缺少 json 映射，同时给出常用 MIME。
    expect(googleOAuthJsonType.extensions, ['json']);
    expect(
        googleOAuthJsonType.mimeTypes,
        containsAll(
            ['application/json', 'text/plain', 'application/octet-stream']));
    expect(googleOAuthJsonType.uniformTypeIdentifiers, ['public.json']);
    expect(googleOAuthJsonType.allowsAny, isFalse);
  });

  test('原生没说为什么就关了：当没完成授权', () async {
    reply = null;
    final error = await failure();
    expect(error.code, StorageErrorCode.authRequired);
    expect(error.message, 'Google 授权未完成');
  });

  test('原生错误码映射成 StorageException 的码和文案', () async {
    final cases = <String, (StorageErrorCode, String)>{
      'cancelled': (StorageErrorCode.authRequired, '已取消 Google 授权'),
      'unavailable': (StorageErrorCode.unsupported, '无法弹出 Google 授权窗口'),
      'busy': (StorageErrorCode.authRequired, 'Google 授权窗口已经开着'),
    };
    for (final entry in cases.entries) {
      reply = PlatformException(code: entry.key);
      final error = await failure();
      expect(error.code, entry.value.$1, reason: entry.key);
      expect(error.message, entry.value.$2, reason: entry.key);
    }
    reply = PlatformException(code: 'bad_args', message: 'expected {url…}');
    final error = await failure();
    expect(error.code, StorageErrorCode.authRequired);
    expect(error.message, 'Google 授权失败（expected {url…}）');
  });

  test('通道不存在时是 authRequired，不是未捕获的 MissingPluginException', () async {
    messenger.setMockMethodCallHandler(channel, null);
    final error = await failure();
    expect(error.code, StorageErrorCode.authRequired);
    expect(error.message, '系统授权窗口接口不可用');
  });
}
