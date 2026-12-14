// CoreClient 对着**真的核心库**跑：ABI 检查、信封、事件流、dispose。
// 没构建过核心的机器上整组跳过（见 core_test_util.dart）。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/bindings.dart';
import 'package:yinxia/core/core_client.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/ffi/core_methods.dart';
import 'package:yinxia/core/ffi/library_loader.dart';

import '../../core_test_util.dart';

void main() {
  group('CoreClient', skip: coreLibraryAvailable ? null : kNoCoreLibraryReason, () {
    test('reports the ABI version it was built against', () {
      final bindings = YinxiaCoreBindings(openCoreLibrary());
      expect(bindings.yxAbiVersion(), kExpectedAbiVersion);
    });

    test('app.info comes back through the envelope', () async {
      final f = await CoreFixture.open();
      final info = await f.core.call(CoreMethods.appInfo);
      expect(info['name'], 'yinxia');
      expect(info['abiVersion'], kExpectedAbiVersion);
      expect(info['dataDir'], f.dir.path);
    });

    test('init creates the database under dataDir', () async {
      final f = await CoreFixture.open();
      final info = await f.core.call(CoreMethods.appInfo);
      expect(File(info['dbPath'] as String).existsSync(), isTrue);
    });

    test('init without a dataDir fails instead of returning a dead client', () async {
      // yx_init 里连不上库就整体失败——一个开不了库的 ctx 没有任何方法能用。
      await expectLater(
        FfiCoreClient.init(dataDir: ''),
        throwsA(isA<CoreException>()),
      );
    });

    test('an unknown method surfaces as method_not_found', () async {
      final f = await CoreFixture.open();
      await expectLater(
        f.core.call('no.such.method'),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.methodNotFound)),
      );
    });

    test('a bad argument surfaces as invalid_arg', () async {
      final f = await CoreFixture.open();
      await expectLater(
        f.core.call(CoreMethods.libraryTracksGet, const {}),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.invalidArg)),
      );
    });

    test('a missing resource surfaces as not_found', () async {
      final f = await CoreFixture.open();
      await expectLater(
        f.core.call(CoreMethods.libraryTracksGet, const {'id': 'nope'}),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.notFound)),
      );
    });

    test('calls stay serialized under concurrent callers', () async {
      // 核心的 dispatch 自己有一把粗锁，这里要的是"Dart 侧并发调进去不会
      // 把指针用错、结果不会串台"。
      final f = await CoreFixture.open();
      final ids = await Future.wait([
        for (var i = 0; i < 20; i++)
          f.core.call(CoreMethods.playlistCreate, {'name': 'p$i'}),
      ]);
      final unique = ids.map((e) => e['id'] as String).toSet();
      expect(unique, hasLength(20));
    });

    test('an exception in one call does not wedge the queue', () async {
      final f = await CoreFixture.open();
      await expectLater(f.core.call('no.such.method'), throwsA(isA<CoreException>()));
      // 上一个 call 抛了异常，串行队列还得能继续转。
      expect((await f.core.call(CoreMethods.appInfo))['name'], 'yinxia');
    });

    test('calling after dispose throws instead of touching a freed ctx', () async {
      final dir = Directory.systemTemp.createTempSync('yinxia_dispose_');
      final core = await FfiCoreClient.init(dataDir: dir.path);
      await core.dispose();
      await expectLater(core.call(CoreMethods.appInfo), throwsA(isA<StateError>()));
      // 重复 dispose 不该二次 yx_shutdown（那是 double free）。
      await core.dispose();
      try {
        dir.deleteSync(recursive: true);
      } on FileSystemException {
        // ignore
      }
    });

    test('events arrive as a decoded stream', () async {
      // 这条同时验了 yx/ffi.h 的所有权契约：NativeCallable.listener 是异步的，
      // 核心要是传了一个局部字符串的指针，这里解析出来的就是垃圾。
      final f = await CoreFixture.open();
      final music = f.sub('music');
      writeWav('$music${Platform.pathSeparator}01.wav');

      final done = f.core.events
          .where((e) => e.type == CoreEvents.scanDone)
          .first
          .timeout(const Duration(seconds: 20));

      await f.core.call(CoreMethods.libraryAddRoot, {'path': music});
      final start = await f.core.call(CoreMethods.libraryScanStart);

      final event = await done;
      expect(event.payload['type'], CoreEvents.scanDone);
      expect(event.payload['scanId'], start['scanId']);
      expect(event.payload['added'], 1);
    });
  });
}
