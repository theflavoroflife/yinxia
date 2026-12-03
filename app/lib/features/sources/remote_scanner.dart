// design.md §19.7：分页比对、有限的标签探针和保守的扫描结束。
import 'dart:io';
import 'dart:math';

import '../../core/ffi/core_client.dart';
import '../../core/ffi/core_methods.dart';
import '../../core/models/library.dart';
import 'storage_provider.dart';

class RemoteScanner {
  RemoteScanner(this._core, this._dataDir);
  final CoreClient _core;
  final String _dataDir;
  static const _budget = 8 * 1024 * 1024;

  Future<Map<String, dynamic>> scan(
      LibraryRoot root, StorageProvider provider) async {
    final begin =
        await _core.call(CoreMethods.libraryRemoteBegin, {'rootId': root.id});
    final session = begin['sessionId'] as String;
    final scratch = Directory('$_dataDir/cache/probe/$session');
    var complete = false;
    var entries = 0;
    var folders = 0;
    var audio = 0;
    Map<String, dynamic>? result;
    try {
      await scratch.create(recursive: true);
      final supported = await _core.call(CoreMethods.libraryScanExtensions);
      final extensions =
          (supported['extensions'] as List).cast<String>().toSet();
      final base = root.locator ?? '';
      final prefix = base.isEmpty ? '' : '$base/';
      final batch = <String, RemoteEntry>{};
      final covers = <String, RemoteEntry>{};
      Future<void> flush() async {
        if (batch.isEmpty) return;
        final diff = await _core.call(CoreMethods.libraryRemoteDiff, {
          'sessionId': session,
          'entries': [
            for (final e in batch.entries) _attributes(e.key, e.value),
          ],
        });
        final changed = (diff['changed'] as List).cast<Map<String, dynamic>>();
        final concurrency = max(1, provider.caps.maxConcurrent);
        for (var i = 0; i < changed.length; i += concurrency) {
          await Future.wait([
            for (var j = i; j < min(changed.length, i + concurrency); j++)
              _probe(session, scratch, changed[j]['path'] as String,
                  batch[changed[j]['path']]!, provider),
          ]);
        }
        batch.clear();
      }

      await for (final entry in provider.walk(base, dirLocator: root.locator)) {
        if (!entry.path.startsWith(prefix)) continue;
        if (entry.isDir) {
          folders++;
          continue;
        }
        entries++;
        final relative = entry.path.substring(prefix.length);
        final dot = entry.name.lastIndexOf('.');
        final ext = dot <= 0 ? '' : entry.name.substring(dot + 1).toLowerCase();
        if (extensions.contains(ext)) {
          audio++;
          batch[relative] = entry;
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
      for (final entry in covers.entries) {
        final file = File('${scratch.path}/cover.bin');
        await file.writeAsBytes(
            await provider.readRange(entry.value, 0, entry.value.size));
        await _core.call(CoreMethods.libraryRemoteFolderCover, {
          'sessionId': session,
          'dir': entry.key,
          'file': file.absolute.path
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
    Future<void> read(int offset, int length) async {
      if (length <= 0 || received + length > _budget) return;
      final bytes = await provider.readRange(entry, offset, length);
      final file = File('${scratch.path}/$key-${files.length}.bin').absolute;
      files.add(file);
      await file.writeAsBytes(bytes);
      chunks.add({'offset': offset, 'file': file.path});
      received += bytes.length;
    }

    try {
      final head = min(entry.size, 512 * 1024);
      final tail = max(head, entry.size - 64 * 1024);
      await read(0, head);
      await read(tail, entry.size - tail);
      for (var round = 1; round <= 3; round++) {
        final response = await _core.call(CoreMethods.libraryRemoteParse, {
          'sessionId': session,
          ..._attributes(path, entry),
          'round': round,
          'chunks': chunks,
        });
        if (response['status'] != 'need') return;
        for (final range in (response['ranges'] as List).cast<List>()) {
          await read(range[0] as int, range[1] as int);
        }
      }
    } finally {
      for (final file in files) {
        if (await file.exists()) await file.delete();
      }
    }
  }

  int _nextProbe = 0;
}
