// PC 端按需在线下载官方 FFmpeg 静态构建（ffmpeg.exe + ffprobe.exe）：
//   · 不把大体积二进制打进安装包，也不要求用户手动找路径；
//   · 下载走音匣内置网络代理配置（ProxyRules），支持实时进度、取消与 SHA-256 校验；
//   · Windows 便携版优先安装到 `<yinxia.exe 目录>/tools/ffmpeg`（不占 C 盘），
//     安装目录不可写时回落到 `<dataDir>/tools/ffmpeg`。
// 仅在原生设置页（settings_page.dart，位于 dart.library.io 分支）与单测引入。
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../config/providers.dart' show appConfigProvider;
import '../../core/net/proxy.dart';
import '../../platform/system_proxy.dart' show readSystemProxy;
import '../../platform/yx_platform.dart';
import '../settings/providers.dart' show appInfoProvider;
import '../sources/http_factory.dart' show storageHttpClient;

/// 官方固定版本 Windows x64 FFmpeg 静态压缩包（GyanD/codexffmpeg 9.1 essentials）。
const kWindowsFfmpegZipUrl =
    'https://github.com/GyanD/codexffmpeg/releases/download/9.1/ffmpeg-9.1-essentials_build.zip';
const kWindowsFfmpegZipSha256 =
    'b9bbbb3acece000cbeec994f856649354e52c773807841e78908374b24d658fd';

enum FfmpegDownloadPhase {
  idle,
  downloading,
  verifying,
  extracting,
  done,
  failed
}

class FfmpegDownloadState {
  const FfmpegDownloadState({
    this.phase = FfmpegDownloadPhase.idle,
    this.receivedBytes = 0,
    this.totalBytes = 0,
    this.installedPath,
    this.error,
  });

  final FfmpegDownloadPhase phase;
  final int receivedBytes;
  final int totalBytes;
  final String? installedPath;
  final String? error;

  bool get busy =>
      phase == FfmpegDownloadPhase.downloading ||
      phase == FfmpegDownloadPhase.verifying ||
      phase == FfmpegDownloadPhase.extracting;

  double? get progress =>
      totalBytes > 0 ? (receivedBytes / totalBytes).clamp(0.0, 1.0) : null;
}

final ffmpegDownloaderProvider = Provider<FfmpegDownloader>((ref) {
  final config = ref.watch(appConfigProvider);
  return FfmpegDownloader(
    dataDirProvider: () async {
      final info = await ref.read(appInfoProvider.future);
      return info['dataDir'] as String;
    },
    proxySettings: () => config.proxySettings,
  );
});

class FfmpegDownloader {
  FfmpegDownloader({
    required Future<String> Function() dataDirProvider,
    ProxyRules? proxyRules,
    ProxySettings Function()? proxySettings,
    Uri? downloadUri,
    String? expectedSha256,
    String? installDirOverride,
  })  : _dataDirProvider = dataDirProvider,
        _proxy = proxyRules ??
            ProxyRules(
              settings: proxySettings ?? () => const ProxySettings(),
              system: readSystemProxy,
            ),
        _downloadUri = downloadUri ?? Uri.parse(kWindowsFfmpegZipUrl),
        _expectedSha256 = expectedSha256 ?? kWindowsFfmpegZipSha256,
        _installDirOverride = installDirOverride;

  final Future<String> Function() _dataDirProvider;
  final ProxyRules _proxy;
  final Uri _downloadUri;
  final String _expectedSha256;
  final String? _installDirOverride;

  final state = ValueNotifier<FfmpegDownloadState>(const FfmpegDownloadState());
  Future<String>? _inFlight;
  bool _cancelled = false;
  HttpClient? _activeClient;

  void requestCancel() {
    if (_inFlight == null) return;
    _cancelled = true;
    _activeClient?.close(force: true);
    _activeClient = null;
  }

  /// 选择最佳安装目录：优先便携目录 `<exeDir>/tools/ffmpeg`（不占 C 盘），
  /// 不可写时回落到 `<dataDir>/tools/ffmpeg`。
  Future<Directory> resolveInstallDir() async {
    final override = _installDirOverride;
    if (override != null && override.isNotEmpty) {
      return Directory(override);
    }
    if (YxPlatform.isWindows) {
      try {
        final exeDir = File(YxPlatform.resolvedExecutable).parent;
        final portable = Directory(
            '${exeDir.path}${YxPlatform.pathSeparator}tools${YxPlatform.pathSeparator}ffmpeg');
        await portable.create(recursive: true);
        final probe =
            File('${portable.path}${YxPlatform.pathSeparator}.write_probe');
        await probe.writeAsString('ok');
        await probe.delete();
        return portable;
      } on Object {
        // Program Files 等受保护目录不可写时回落到用户数据目录。
      }
    }
    final dataDir = await _dataDirProvider();
    return Directory(
      '$dataDir${YxPlatform.pathSeparator}tools${YxPlatform.pathSeparator}ffmpeg',
    );
  }

  /// 下载、校验并解压出 `ffmpeg.exe`（与同包 `ffprobe.exe`），返回 `ffmpeg.exe` 绝对路径。
  Future<String> downloadAndInstall() {
    final active = _inFlight;
    if (active != null) return active;
    _cancelled = false;
    final future = _run().whenComplete(() {
      _inFlight = null;
      _activeClient?.close(force: true);
      _activeClient = null;
    });
    _inFlight = future;
    return future;
  }

  Future<String> _run() async {
    final installDir = await resolveInstallDir();
    await installDir.create(recursive: true);
    final stageDir = await installDir.createTemp('stage-');
    final zipFile =
        File('${stageDir.path}${YxPlatform.pathSeparator}ffmpeg.zip');

    try {
      state.value = const FfmpegDownloadState(
        phase: FfmpegDownloadPhase.downloading,
      );

      final client = storageHttpClient(
        findProxy: _proxy.findProxy,
      )..connectionTimeout = const Duration(seconds: 30);
      _activeClient = client;

      final response = await _openFollowingRedirects(client, _downloadUri);
      final total = response.contentLength > 0 ? response.contentLength : 0;
      final sink = zipFile.openWrite();
      final digestSink = _SingleDigestSink();
      final shaInput = sha256.startChunkedConversion(digestSink);
      var received = 0;
      var lastEmitMs = 0;

      try {
        await for (final chunk in response) {
          if (_cancelled) {
            throw StateError('已取消下载 FFmpeg');
          }
          sink.add(chunk);
          shaInput.add(chunk);
          received += chunk.length;
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs - lastEmitMs >= 120 || (total > 0 && received >= total)) {
            lastEmitMs = nowMs;
            state.value = FfmpegDownloadState(
              phase: FfmpegDownloadPhase.downloading,
              receivedBytes: received,
              totalBytes: total,
            );
          }
        }
        await sink.flush();
        await sink.close();
      } on Object {
        await sink.close();
        rethrow;
      }

      if (_cancelled) throw StateError('已取消下载 FFmpeg');

      state.value = FfmpegDownloadState(
        phase: FfmpegDownloadPhase.verifying,
        receivedBytes: received,
        totalBytes: total > 0 ? total : received,
      );
      shaInput.close();
      final actualHash = digestSink.digest.toString().toLowerCase();
      if (_expectedSha256.isNotEmpty &&
          actualHash != _expectedSha256.toLowerCase()) {
        throw StateError('FFmpeg 压缩包 SHA-256 校验失败，已中止安装');
      }

      if (_cancelled) throw StateError('已取消下载 FFmpeg');

      state.value = FfmpegDownloadState(
        phase: FfmpegDownloadPhase.extracting,
        receivedBytes: received,
        totalBytes: total > 0 ? total : received,
      );

      final extractDir =
          Directory('${stageDir.path}${YxPlatform.pathSeparator}extracted');
      await extractDir.create(recursive: true);
      await _extractZip(zipFile, extractDir);

      final exeName = YxPlatform.isWindows ? 'ffmpeg.exe' : 'ffmpeg';
      final probeName = YxPlatform.isWindows ? 'ffprobe.exe' : 'ffprobe';
      File? foundFfmpeg;
      File? foundFfprobe;
      await for (final entity in extractDir.list(recursive: true)) {
        if (entity is! File) continue;
        final base = entity.uri.pathSegments.last.toLowerCase();
        if (base == exeName) foundFfmpeg = entity;
        if (base == probeName) foundFfprobe = entity;
      }
      if (foundFfmpeg == null) {
        throw StateError('下载的压缩包中未找到 $exeName');
      }

      final destFfmpeg =
          File('${installDir.path}${YxPlatform.pathSeparator}$exeName');
      if (await destFfmpeg.exists()) await destFfmpeg.delete();
      await foundFfmpeg.copy(destFfmpeg.path);

      if (foundFfprobe != null) {
        final destProbe =
            File('${installDir.path}${YxPlatform.pathSeparator}$probeName');
        if (await destProbe.exists()) await destProbe.delete();
        await foundFfprobe.copy(destProbe.path);
      }

      state.value = FfmpegDownloadState(
        phase: FfmpegDownloadPhase.done,
        receivedBytes: received,
        totalBytes: total > 0 ? total : received,
        installedPath: destFfmpeg.path,
      );
      return destFfmpeg.path;
    } on Object catch (e) {
      state.value = FfmpegDownloadState(
        phase: FfmpegDownloadPhase.failed,
        error: _cancelled ? '已取消下载' : '$e',
      );
      rethrow;
    } finally {
      try {
        await stageDir.delete(recursive: true);
      } on Object {
        // 清理临时目录失败不影响结果。
      }
    }
  }

  Future<HttpClientResponse> _openFollowingRedirects(
    HttpClient client,
    Uri initial,
  ) async {
    var uri = initial;
    for (var hops = 0; hops < 8; hops++) {
      final req = await client.getUrl(uri).timeout(const Duration(seconds: 30));
      req.followRedirects = false;
      req.headers.set(HttpHeaders.userAgentHeader, 'Yinxia-Desktop');
      final res = await req.close().timeout(const Duration(seconds: 30));
      if (res.statusCode >= 300 && res.statusCode < 400) {
        final loc = res.headers.value(HttpHeaders.locationHeader);
        await res.drain<void>();
        if (loc == null || loc.isEmpty) {
          throw StateError('下载跳转地址缺失（HTTP ${res.statusCode}）');
        }
        uri = uri.resolve(loc);
        continue;
      }
      if (res.statusCode != 200) {
        await res.drain<void>();
        throw StateError('下载 FFmpeg 失败（HTTP ${res.statusCode}）');
      }
      return res;
    }
    throw StateError('下载 FFmpeg 跳转次数过多');
  }

  Future<void> _extractZip(File zipFile, Directory outDir) async {
    // Windows 10/11 内置 bsdtar（System32\tar.exe）解压 zip 速度快且零依赖；
    // 不可用时回落到 PowerShell Expand-Archive。
    final tar = await Process.run(
      'tar',
      ['-xf', zipFile.path, '-C', outDir.path],
      runInShell: false,
    );
    if (tar.exitCode == 0) return;

    if (YxPlatform.isWindows) {
      final escapedZip = zipFile.path.replaceAll("'", "''");
      final escapedOut = outDir.path.replaceAll("'", "''");
      final ps = await Process.run(
        'powershell',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          "Expand-Archive -LiteralPath '$escapedZip' -DestinationPath '$escapedOut' -Force",
        ],
        runInShell: false,
      );
      if (ps.exitCode == 0) return;
      throw StateError('解压 FFmpeg 失败：${ps.stderr}');
    }
    throw StateError('解压 FFmpeg 失败：${tar.stderr}');
  }
}

class _SingleDigestSink implements Sink<Digest> {
  Digest? _digest;
  Digest get digest => _digest!;

  @override
  void add(Digest data) => _digest = data;

  @override
  void close() {}
}
