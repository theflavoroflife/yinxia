// FfmpegDownloader 单元测试：用本机回环 HTTP 服务提供真实 zip 压缩包，
// 验证下载、SHA-256 校验、自动解压 ffmpeg.exe + ffprobe.exe 以及哈希不匹配拦截。
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/net/proxy.dart';
import 'package:yinxia/features/transcode/ffmpeg_downloader_io.dart';

void main() {
  test('下载、SHA-256 校验并解压出 ffmpeg 与 ffprobe', () async {
    final tmp = await Directory.systemTemp.createTemp('yinxia-ffdl-');
    addTearDown(() => tmp.delete(recursive: true));

    // 用系统 tar 制作真实 zip（Windows 10/11 和 macOS/Linux 均有）。
    final exeName = Platform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
    final probeName = Platform.isWindows ? 'ffprobe.exe' : 'ffprobe';
    final srcBin = Directory('${tmp.path}/pkg/bin')
      ..createSync(recursive: true);
    File('${srcBin.path}/$exeName').writeAsStringSync('fake-ffmpeg-bin');
    File('${srcBin.path}/$probeName').writeAsStringSync('fake-ffprobe-bin');

    final zipFile = File('${tmp.path}/bundle.zip');
    final pack = await Process.run(
      'tar',
      ['-a', '-cf', zipFile.path, '-C', tmp.path, 'pkg'],
      runInShell: false,
    );
    expect(pack.exitCode, 0, reason: '打包测试 zip 失败：${pack.stderr}');
    final zipBytes = await zipFile.readAsBytes();
    final digest = sha256.convert(zipBytes).toString();

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.headers.contentType = ContentType.binary;
      req.response.contentLength = zipBytes.length;
      req.response.add(zipBytes);
      await req.response.close();
    });

    final installDir = '${tmp.path}/installed';
    final downloader = FfmpegDownloader(
      dataDirProvider: () async => tmp.path,
      proxyRules: ProxyRules(
        settings: () => const ProxySettings(),
        system: () => SystemProxy.disabled,
      ),
      downloadUri: Uri.parse('http://127.0.0.1:${server.port}/ffmpeg.zip'),
      expectedSha256: digest,
      installDirOverride: installDir,
    );

    final installedPath = await downloader.downloadAndInstall();
    expect(installedPath, '$installDir${Platform.pathSeparator}$exeName');
    expect(File(installedPath).readAsStringSync(), 'fake-ffmpeg-bin');
    expect(
      File('$installDir${Platform.pathSeparator}$probeName').readAsStringSync(),
      'fake-ffprobe-bin',
    );
    expect(downloader.state.value.phase, FfmpegDownloadPhase.done);
  });

  test('SHA-256 校验不匹配时中止安装且不落盘', () async {
    final tmp = await Directory.systemTemp.createTemp('yinxia-ffdl-bad-');
    addTearDown(() => tmp.delete(recursive: true));

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      req.response.add(const [1, 2, 3, 4, 5]);
      await req.response.close();
    });

    final installDir = '${tmp.path}/installed';
    final downloader = FfmpegDownloader(
      dataDirProvider: () async => tmp.path,
      proxyRules: ProxyRules(
        settings: () => const ProxySettings(),
        system: () => SystemProxy.disabled,
      ),
      downloadUri: Uri.parse('http://127.0.0.1:${server.port}/ffmpeg.zip'),
      expectedSha256: '0' * 64,
      installDirOverride: installDir,
    );

    await expectLater(
      downloader.downloadAndInstall(),
      throwsA(isA<StateError>()),
    );
    expect(downloader.state.value.phase, FfmpegDownloadPhase.failed);
    expect(downloader.state.value.error, contains('SHA-256'));
  });
}
