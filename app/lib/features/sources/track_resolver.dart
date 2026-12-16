// design.md §19.8：本地文件保留原路径，远程文件经本机媒体代理播放。
import 'dart:async';
import 'dart:io';

import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../../l10n/yx_l10n.dart';
import '../../playback/player_service.dart' show PlaybackAuthRequiredException;
import '../library/data/library_repository.dart';
import 'account_repository.dart';
import 'media_proxy.dart';
import 'offline_cache.dart';
import 'storage_provider.dart';

class TrackResolver {
  TrackResolver(this._library, this._accounts, this._cache,
      {this.autoCacheOnPlay, this.onCacheChanged}) {
    _proxy = MediaProxy(_lookup);
  }

  final LibraryRepository _library;
  final AccountRepository _accounts;
  final Future<OfflineCache> _cache;
  final bool Function()? autoCacheOnPlay;
  final void Function()? onCacheChanged;
  late final MediaProxy _proxy;

  Future<String?> resolve(String id, {bool interactive = true}) async {
    try {
      final track = await _library.getTrack(id);
      final roots = await _library.roots();
      final choices = await _library.alternates(id);
      final cache = await _availableCache();
      var sawReauthRemote = false;
      for (final candidate in choices.isEmpty ? [track] : choices) {
        final cached = await _cachedFile(cache, candidate);
        if (cached != null) return cached.path;
        final root = roots.where((r) => r.id == candidate.rootId).firstOrNull;
        if (root == null || !root.enabled) continue;
        if (!root.isRemote) {
          final path = absoluteTrackPath(candidate, roots);
          if (File(path).existsSync()) return path;
          continue;
        }
        if (root.accountId == null) continue;
        if (root.state != 'ready') {
          if (root.state == 'reauth') sawReauthRemote = true;
          continue;
        }
        if (cache != null && (autoCacheOnPlay?.call() ?? false)) {
          unawaited(cache.download(candidate.id).then((stored) {
            if (stored) onCacheChanged?.call();
          }).catchError((_) {}));
        }
        return await _proxy.urlFor(candidate.id);
      }
      if (sawReauthRemote) {
        throw PlaybackAuthRequiredException(
          yxTr('网盘登录已失效，请重新授权后再播放未缓存歌曲'),
          skippable: !interactive,
        );
      }
      return null;
    } on PlaybackAuthRequiredException {
      rethrow;
    } on Object {
      return null;
    }
  }

  Future<OfflineCache?> _availableCache() async {
    try {
      return await _cache;
    } on Object {
      // 缓存盘没挂载时，曲目仍可从本地音乐源或远程源播放。
      return null;
    }
  }

  Future<File?> _cachedFile(OfflineCache? cache, Track track) async {
    try {
      return await cache?.cachedFile(track);
    } on FileSystemException {
      return null;
    }
  }

  Future<RemoteMedia?> _lookup(String id) async {
    final track = await _library.getTrack(id);
    final root =
        (await _library.roots()).where((r) => r.id == track.rootId).firstOrNull;
    if (root == null || !root.enabled || root.state != 'ready') return null;
    return remoteFile(track, root);
  }

  Future<RemoteMedia?> remoteFile(Track track, LibraryRoot root) async {
    final account = root.accountId;
    if (account == null || !root.isRemote) return null;
    final provider = await _accounts.providerFor(account);
    final base = root.locator ?? '';
    final path = base.isEmpty ? track.path : '$base/${track.path}';
    final file = track.size > 0
        ? RemoteEntry(path,
            size: track.size,
            mtimeSec: track.mtime ~/ 1000,
            locator: track.locator)
        : await provider.stat(path);
    if (file == null) return null;
    return (provider: provider, file: file);
  }

  Future<void> close() => _proxy.close();
}
