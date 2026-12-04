// design.md §19.6 Android 那一支：GooglePlayAuth 对着假的 yinxia/google_auth
// 通道跑——令牌和有效期、clearToken 的传参、原生错误码到 StorageException 的
// 映射、通道不在时的兜底、revoke 的尽力而为。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sources/google_auth.dart';
import 'package:yinxia/features/sources/storage_provider.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('yinxia/google_auth');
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

  Future<StorageException> failure(
      {required bool forceRefresh, String? staleToken}) async {
    try {
      await GooglePlayAuth()
          .token(forceRefresh: forceRefresh, staleToken: staleToken);
    } on StorageException catch (e) {
      return e;
    }
    fail('应当抛 StorageException');
  }

  test('authorize 回来的令牌按五十分钟算过期', () async {
    reply = {'accessToken': 'ya29.a'};
    final before = DateTime.now();
    final token = await GooglePlayAuth().token(forceRefresh: false);
    expect(token.accessToken, 'ya29.a');
    // 按秒比：中间隔着一次 await，毫秒位会多出来一点。
    expect(token.expires.difference(before).inSeconds,
        GooglePlayAuth.tokenLifetime.inSeconds);
    expect(calls.single.method, 'authorize');
    expect(calls.single.arguments, isEmpty);
  });

  test('手里有旧令牌时把它当 clearToken 传过去，让原生侧先清缓存', () async {
    reply = {'accessToken': 'ya29.b'};
    final token =
        await GooglePlayAuth().token(forceRefresh: true, staleToken: 'ya29.a');
    expect(token.accessToken, 'ya29.b');
    expect(calls.single.arguments, {'clearToken': 'ya29.a'});
  });

  test('原生没给令牌算协议错误', () async {
    expect(
        (await failure(forceRefresh: false)).code, StorageErrorCode.protocol);
    calls = [];
    reply = {'accessToken': ''};
    expect(
        (await failure(forceRefresh: false)).code, StorageErrorCode.protocol);
  });

  test('原生错误码映射成 StorageException 的码和文案', () async {
    final cases = <String, (StorageErrorCode, String)>{
      'cancelled': (StorageErrorCode.authRequired, '已取消 Google 授权'),
      'network': (StorageErrorCode.offline, '无法连接 Google Play 服务，请检查网络后重试'),
      'update': (
        StorageErrorCode.authRequired,
        'Google Play 服务版本太旧，请先更新再连接 Google Drive'
      ),
      'unavailable': (
        StorageErrorCode.unsupported,
        '这台设备没有 Google Play 服务，无法连接 Google Drive'
      ),
      'developer': (
        StorageErrorCode.authRequired,
        '此安装包的包名或签名没有在 Google Cloud 注册，无法连接 Google Drive'
      ),
    };
    for (final entry in cases.entries) {
      reply = PlatformException(code: entry.key);
      final error = await failure(forceRefresh: false);
      expect(error.code, entry.value.$1, reason: entry.key);
      expect(error.message, entry.value.$2, reason: entry.key);
    }
    reply = PlatformException(code: 'failed', message: 'no access token');
    final error = await failure(forceRefresh: false);
    expect(error.code, StorageErrorCode.authRequired);
    expect(error.message, 'Google 授权失败（no access token）');
  });

  test('通道不存在时是 authRequired，不是未捕获的 MissingPluginException', () async {
    messenger.setMockMethodCallHandler(channel, null);
    final error = await failure(forceRefresh: false);
    expect(error.code, StorageErrorCode.authRequired);
    expect(error.message, 'Google Play 服务接口不可用');
  });

  test('available 问原生有没有 Google Play 服务；问不到算没有', () async {
    reply = true;
    expect(await GooglePlayAuth().available(), isTrue);
    expect(calls.single.method, 'available');
    reply = false;
    expect(await GooglePlayAuth().available(), isFalse);
    reply = PlatformException(code: 'failed');
    expect(await GooglePlayAuth().available(), isFalse);
    messenger.setMockMethodCallHandler(channel, null);
    expect(await GooglePlayAuth().available(), isFalse);
  });

  test('revoke 把账号传过去；原生失败也当成功', () async {
    await GooglePlayAuth().revoke('a@gmail.com');
    expect(calls.single.method, 'revoke');
    expect(calls.single.arguments, {'account': 'a@gmail.com'});

    calls = [];
    reply = PlatformException(code: 'failed');
    await GooglePlayAuth().revoke(null);
    expect(calls.single.arguments, {'account': null});
  });
}
