// design.md §19.7：分页比对、有限的标签探针和保守的扫描结束。
import 'dart:io';
import 'dart:math';

import '../../core/core_client.dart';
import '../../core/ffi/core_methods.dart';
import '../../core/models/library.dart';
import 'storage_provider.dart';

/// 远程扫描过程中的实时阶段快照，供音乐源页展示进度（不再只转圈）。
class RemoteScanProgress {
  const RemoteScanProgress({
    required this.stage,
    required this.folders,
    required this.audioFiles,
    required this.parsed,
    required this.totalToParse,
  });

  /// `walk`（浏览目录）| `probe`（并发解析标签）| `covers`（拉取目录封面）。
  final String stage;
  final int folders;
  final int audioFiles;
  final int parsed;
  final int totalToParse;
}

class RemoteScanner {
  RemoteScanner(this._core, this._dataDir);
  final CoreClient _core;
  final String _dataDir;
  static const _budget = 8 * 1024 * 1024;

  Future<Map<String, dynamic>> scan(
    LibraryRoot root,
    StorageProvider provider, {
    void Function(RemoteScanProgress progress)? onProgress,
  }) async {
    final begin =
        await _core.call(CoreMethods.libraryRemoteBegin, {'rootId': root.id});
    final session = begin['sessionId'] as String;
    final scratch = Directory('$_dataDir/cache/probe/$session');
    var complete = false;
    var entries = 0;
    var folders = 0;
    var audio = 0;
    var parsedTotal = 0;
    var toParseTotal = 0;
    Map<String, dynamic>? result;

    void report(String stage) {
      onProgress?.call(RemoteScanProgress(
        stage: stage,
        folders: folders,
        audioFiles: audio,
        parsed: parsedTotal,
        totalToParse: toParseTotal,
      ));
    }

    try {
      await scratch.create(recursive: true);
      final supported = await _core.call(CoreMethods.libraryScanExtensions);
      final extensions =
          (supported['extensions'] as List).cast<String>().toSet();
      final base = root.locator ?? '';
      final prefix = base.isEmpty ? '' : '$base/';
      final batch = <String, RemoteEntry>{};
      final covers = <String, RemoteEntry>{};
      final concurrency = max(1, provider.caps.maxConcurrent);
      report('walk');

      Future<void> flush() async {
        if (batch.isEmpty) return;
        final diff = await _core.call(CoreMethods.libraryRemoteDiff, {
          'sessionId': session,
          'entries': [
            for (final e in batch.entries) _attributes(e.key, e.value),
          ],
        });
        final changed = (diff['changed'] as List).cast<Map<String, dynamic>>();
        if (changed.isNotEmpty) {
          toParseTotal += changed.length;
          report('probe');
          // 滑动窗口并发池：任意一首解析完立刻接下一首，消除按批等待的木桶效应。
          await _runPool(changed, concurrency, (item) async {
            final path = item['path'] as String;
            await _probe(session, scratch, path, batch[path]!, provider);
            parsedTotal++;
            report('probe');
          });
        }
        batch.clear();
      }

      await for (final entry in provider.walk(base, dirLocator: root.locator)) {
        if (!entry.path.startsWith(prefix)) continue;
        if (entry.isDir) {
          folders++;
          if (folders % 5 == 0) report('walk');
          continue;
        }
        entries++;
        final relative = entry.path.substring(prefix.length);
        final dot = entry.name.lastIndexOf('.');
        final ext = dot <= 0 ? '' : entry.name.substring(dot + 1).toLowerCase();
        if (extensions.contains(ext)) {
          audio++;
          batch[relative] = entry;
          if (audio % 25 == 0) report('walk');
          if (batch.length == 500) await flush();
        } else if (entry.size > 0 &&
            entry.size <= 2 * 1024 * 1024 &&
            _coverNames.contains(entry.name.toLowerCase())) {
          final slash = relative.lastIndexOf('/');
          final dir = slash < 0 ? '' : relative.substring(0, slash);
          final previous = covers[dir];
          if (previous == null ||
              _coverNames.indexOf(entry.name.toLowerCase()) <
                  _coverNames.indexOf(previous.name.toLowerCase())) {
            covers[dir] = entry;
          }
        }
      }
      await flush();
      if (covers.isNotEmpty) {
        report('covers');
        final coverItems = covers.entries.toList();
        var coverIdx = 0;
        await _runPool(coverItems, concurrency, (entry) async {
          final file = File('${scratch.path}/cover-${coverIdx++}.bin');
          try {
            await file.writeAsBytes(
                await provider.readRange(entry.value, 0, entry.value.size));
            await _core.call(CoreMethods.libraryRemoteFolderCover, {
              'sessionId': session,
              'dir': entry.key,
              'file': file.absolute.path
            });
          } finally {
            if (await file.exists()) await file.delete();
          }
        });
      }
      complete = true;
    } on CoreException catch (error) {
      if (error.code != CoreErrorCodes.cancelled) rethrow;
    } finally {
      try {
        result = await _core.call(CoreMethods.libraryRemoteFinish,
            {'sessionId': session, 'complete': complete});
      } finally {
        if (await scratch.exists()) await scratch.delete(recursive: true);
      }
    }
    return {
      ...result,
      'folders': folders,
      'files': entries,
      'audioFiles': audio
    };
  }

  /// 有限并发 worker 池：任一 worker 出错时停止派发新任务并把第一个错误抛回调用方。
  static Future<void> _runPool<T>(
    List<T> items,
    int concurrency,
    Future<void> Function(T item) task,
  ) async {
    if (items.isEmpty) return;
    final workers = min(max(1, concurrency), items.length);
    var next = 0;
    Object? firstError;
    StackTrace? firstStack;

    Future<void> worker() async {
      while (firstError == null && next < items.length) {
        final item = items[next++];
        try {
          await task(item);
        } catch (e, st) {
          firstError ??= e;
          firstStack ??= st;
          return;
        }
      }
    }

    await Future.wait([for (var i = 0; i < workers; i++) worker()]);
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStack!);
    }
  }

  static const _coverNames = [
    'cover.jpg',
    'folder.jpg',
    'front.jpg',
    'cover.png'
  ];

  Map<String, Object?> _attributes(String path, RemoteEntry entry) => {
        'path': path,
        'size': entry.size,
        'mtime': entry.mtimeSec * 1000,
        if (entry.locator != null) 'locator': entry.locator,
      };

  Future<void> _probe(String session, Directory scratch, String path,
      RemoteEntry entry, StorageProvider provider) async {
    final chunks = <Map<String, Object>>[];
    final files = <File>[];
    final key = _nextProbe++;
    var received = 0;

    /// 并发拉取一批区间并按原顺序落盘登记，减少单曲串行 RTT。
    Future<void> readMany(List<({int offset, int length})> ranges) async {
      final planned = <({int offset, int length})>[];
      var plannedBytes = received;
      for (final r in ranges) {
        if (r.length <= 0 || plannedBytes + r.length > _budget) continue;
        planned.add(r);
        plannedBytes += r.length;
      }
      if (planned.isEmpty) return;
      final fetched = await Future.wait([
        for (final r in planned) provider.readRange(entry, r.offset, r.length),
      ]);
      for (var i = 0; i < planned.length; i++) {
        final bytes = fetched[i];
        final file = File('${scratch.path}/$key-${files.length}.bin').absolute;
        files.add(file);
        await file.writeAsBytes(bytes);
        chunks.add({'offset': planned[i].offset, 'file': file.path});
        received += bytes.length;
      }
    }

    try {
      final head = min(entry.size, 512 * 1024);
      final tail = max(head, entry.size - 64 * 1024);
      await readMany([
        (offset: 0, length: head),
        if (entry.size > tail) (offset: tail, length: entry.size - tail),
      ]);
      for (var round = 1; round <= 3; round++) {
        final response = await _core.call(CoreMethods.libraryRemoteParse, {
          'sessionId': session,
          ..._attributes(path, entry),
          'round': round,
          'chunks': chunks,
        });
        if (response['status'] != 'need') return;
        final ranges = [
          for (final range in (response['ranges'] as List).cast<List>())
            (offset: range[0] as int, length: range[1] as int),
        ];
        await readMany(ranges);
      }
    } finally {
      for (final file in files) {
        if (await file.exists()) await file.delete();
      }
    }
  }

  int _nextProbe = 0;
}
