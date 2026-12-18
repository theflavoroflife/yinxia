// design.md §19.8：本地文件保留原路径，远程文件经本机媒体代理播放。
import 'dart:async';
import 'dart:io';

import '../../config/app_config.dart' show StreamQualityMode;
import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../../l10n/yx_l10n.dart';
import '../../playback/player_service.dart' show PlaybackAuthRequiredException;
import '../library/data/library_repository.dart';
import 'account_repository.dart';
import 'media_proxy.dart';
import 'offline_cache.dart';
import 'storage_provider.dart';
import 'stream_variant.dart';

class TrackResolver {
  TrackResolver(
    this._library,
    this._accounts,
    this._cache, {
    this.autoCacheOnPlay,
    this.onCacheChanged,
    StreamVariantCatalog? variants,
    StreamQualityMode Function()? qualityMode,
    Future<bool> Function()? isMetered,
  })  : _variants = variants,
        _qualityMode = qualityMode ?? (() => StreamQualityMode.auto),
        _isMetered = isMetered ?? (() async => false) {
    _proxy = MediaProxy(_lookup, openCacheTee: _openCacheTee);
  }

  final LibraryRepository _library;
  final AccountRepository _accounts;
  final Future<OfflineCache> _cache;
  final bool Function()? autoCacheOnPlay;
  final void Function()? onCacheChanged;
  final StreamVariantCatalog? _variants;
  final StreamQualityMode Function() _qualityMode;
  final Future<bool> Function() _isMetered;
  late final MediaProxy _proxy;

  Future<String?> resolve(String id, {bool interactive = true}) async {
    try {
      final track = await _library.getTrack(id);
      final roots = await _library.roots();
      final choices = await _library.alternates(id);
      final cache = await _availableCache();
      var sawReauthRemote = false;
      final mode = _qualityMode();
      for (final candidate in choices.isEmpty ? [track] : choices) {
        final cached = await _cachedFile(cache, candidate);
        if (cached != null &&
            isCachedFileAcceptableForQuality(
              track: candidate,
              cachedFileName: cached.uri.pathSegments.last,
              mode: mode,
            )) {
          return cached.path;
        }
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
        // 边播边缓存不再另起第二条下载连接：改为由 MediaProxy 在同一条流上
        // 通过 _openCacheTee 边播边落盘，避免同一首歌消耗两倍流量。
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

  Future<MediaStreamTee?> _openCacheTee(String id, RemoteEntry file) async {
    if (!(autoCacheOnPlay?.call() ?? false)) return null;
    final cache = await _availableCache();
    if (cache == null) return null;
    final track = await _library.getTrack(id);
    final extDot = file.name.lastIndexOf('.');
    final ext = extDot >= 0 && extDot + 1 < file.name.length
        ? file.name.substring(extDot + 1)
        : null;
    return cache.openStreamTee(
      track,
      extOverride: ext,
      onCommitted: onCacheChanged,
    );
  }

  Future<RemoteMedia?> remoteFile(Track track, LibraryRoot root) async {
    final account = root.accountId;
    if (account == null || !root.isRemote) return null;
    final provider = await _accounts.providerFor(account);
    final variants = _variants;
    if (variants != null &&
        root.kind == 'gdrive' &&
        track.locator != null &&
        track.locator!.isNotEmpty) {
      final mode = _qualityMode();
      final metered =
          mode == StreamQualityMode.auto ? await _isMetered() : false;
      if (shouldUseStreamVariant(mode: mode, isMetered: metered)) {
        try {
          final variant =
              await variants.lookup(account, provider, track.locator!);
          if (variant != null) {
            return (provider: provider, file: variant);
          }
        } on Object {
          // 查省流副本异常时静默回退原文件，不阻塞播放。
        }
      }
    }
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
