// ignore_for_file: avoid_print
// 一次性探针：对着正在跑的 yinxiad 走一遍真的 L2 下载（核心下载队列 → curl 带
// Authorization → 落盘 → 入库）。跑法（app/ 下，先起 server）：
//   YINXIA_CORE_LIB=... dart run tool/l2_probe.dart <baseUrl> <pairCode>
import 'dart:io';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/download.dart';
import 'package:yinxia/features/downloads/data/download_repository.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/sync/data/sync_server.dart';

Future<void> main(List<String> args) async {
  final base = args[0];
  final code = args[1];
  final server = HttpSyncServer(baseUrl: base);
  await server.checkHealth();
  final paired = await server.pair(code, 'probe');
  final authed = HttpSyncServer(baseUrl: base, token: paired.token);
  final page = await authed.listTracks(limit: 5);
  print('server tracks: ${page.total}');
  if (page.items.isEmpty) return;

  final dir = Directory.systemTemp.createTempSync('yinxia_l2_probe_');
  final core = await FfiCoreClient.init(dataDir: dir.path);
  final downloads = DownloadRepository(core);
  final library = LibraryRepository(core);
  await downloads.configure(const DownloadSettings(dir: null));
  final music = Directory('${dir.path}${Platform.pathSeparator}Music')
    ..createSync();
  await downloads.configure(DownloadSettings(dir: music.path));
  await library.addRoot(music.path);
  final t = page.items.first;
  await downloads.enqueue(DownloadRequest(
    sourceId: 'yinxia-l2',
    remoteId: t['id'] as String,
    url: authed.trackStreamUrl(t['id'] as String),
    format: 'wav',
    title: t['title'] as String?,
    artist: t['artist'] as String?,
    album: t['album'] as String?,
    kind: 'l2',
    headers: authed.authHeaders,
  ));
  final sub = core.events
      .where((e) => e.type == 'download.done' || e.type == 'download.error');
  final event = await sub.first.timeout(const Duration(seconds: 30));
  print('event: ${event.type} ${event.payload}');
  final list = await downloads.list();
  for (final d in list) {
    print('task ${d.state} kind=${d.kind} file=${d.filePath}');
  }
  final tracks = await library.queryTracks();
  print('local tracks: ${tracks.items.length} '
      'first=${tracks.items.isEmpty ? '-' : tracks.items.first.title} src=${tracks.items.isEmpty ? '-' : tracks.items.first.sourceId}');
  final onDisk = music.listSync(recursive: true).whereType<File>().toList();
  print(
      'files: ${onDisk.map((f) => '${f.path.split(Platform.pathSeparator).last}=${f.lengthSync()}')}');
  final sidecars = onDisk.where((f) => f.path.endsWith('.license.json')).length;
  print('license sidecars: $sidecars (expect 0)');
  await core.dispose();
}
