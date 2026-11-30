// §18.8 Android 选目录：权限 → 选择器 → 真实路径的三种结局。原生那一半
// （StorageBridge.kt 的 URI → 路径还原）要在设备上验，这里只测 Dart 的分支。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:yinxia/platform/android_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('yinxia/storage');
  late List<String> calls;

  void answer({bool granted = true, Object? picked}) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return switch (call.method) {
        'requestAudioPermission' => granted,
        'pickMusicFolder' => picked,
        _ => null,
      };
    });
  }

  setUp(() => calls = []);
  tearDown(() => TestDefaultBinaryMessengerBinding
      .instance.defaultBinaryMessenger
      .setMockMethodCallHandler(channel, null));

  test('有权限、选到本机目录：拿真实路径', () async {
    answer(picked: {
      'uri':
          'content://com.android.externalstorage.documents/tree/primary%3AMusic',
      'path': '/storage/emulated/0/Music',
    });
    final r = await AndroidStorage().pickMusicFolder();
    expect(r, isA<FolderPicked>());
    expect((r as FolderPicked).path, '/storage/emulated/0/Music');
    expect(calls, ['requestAudioPermission', 'pickMusicFolder']);
  });

  test('没给权限：不弹选择器，直接说明去哪开', () async {
    answer(granted: false);
    final r = await AndroidStorage().pickMusicFolder();
    expect(r, isA<FolderPickRejected>());
    expect((r as FolderPickRejected).message, contains('音乐和音频'));
    expect(calls, ['requestAudioPermission']);
  });

  test('选择器里点返回：取消', () async {
    answer();
    expect(
        await AndroidStorage().pickMusicFolder(), isA<FolderPickCancelled>());
  });

  test('选到云盘之类还原不出路径的：拒绝并说明', () async {
    answer(picked: {
      'uri': 'content://com.google.android.apps.docs/tree/x',
      'path': null
    });
    final r = await AndroidStorage().pickMusicFolder();
    expect(r, isA<FolderPickRejected>());
    expect((r as FolderPickRejected).message, contains('SD 卡'));
  });

  test('shareFiles：路径表和标题原样交给原生（导出日志）', () async {
    Object? args;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      args = call.arguments;
      return true;
    });
    await AndroidStorage().shareFiles(
        ['/f/log-export/yinxia.log', '/f/log-export/crash/a.txt'],
        title: '音匣日志');
    expect(calls, ['shareFiles']);
    expect(args, {
      'paths': ['/f/log-export/yinxia.log', '/f/log-export/crash/a.txt'],
      'title': '音匣日志',
    });
  });

  test('isMeteredNetwork：原生说计费就是计费', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call.method);
      return call.method == 'isMeteredNetwork';
    });
    expect(await AndroidStorage().isMeteredNetwork(), isTrue);
    expect(calls, ['isMeteredNetwork']);
  });

  test('isMeteredNetwork：原生没接/出错一律当不计费（不挡下载）', () async {
    // 没装 handler = MissingPluginException。
    expect(await AndroidStorage().isMeteredNetwork(), isFalse);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'boom');
    });
    expect(await AndroidStorage().isMeteredNetwork(), isFalse);
  });
}
