// design.md §19.8：本地文件保留原路径，远程文件经本机媒体代理播放。
import 'dart:async';
import 'dart:io';

import '../../config/app_config.dart' show StreamQualityMode;
import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../../l10n/yx_l10n.dart';
import '../../playback/player_service.dart' show PlaybackAuthRequiredException;
import '../../playback/smart_playback_router.dart';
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
    SmartPlaybackRouter? smartRouter,
    bool Function()? preferOnlineSources,
    Set<String> Function()? forceOriginalIds,
    void Function(ActivePlaybackSource source)? onSourceResolved,
  })  : _variants = variants,
        _qualityMode = qualityMode ?? (() => StreamQualityMode.auto),
        _isMetered = isMetered ?? (() async => false),
        _smartRouter = smartRouter,
        _preferOnlineSources = preferOnlineSources ?? (() => false),
        _forceOriginalIds = forceOriginalIds ?? (() => const {}),
        _onSourceResolved = onSourceResolved {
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
  final SmartPlaybackRouter? _smartRouter;
  final bool Function() _preferOnlineSources;
  final Set<String> Function() _forceOriginalIds;
  final void Function(ActivePlaybackSource source)? _onSourceResolved;
  late final MediaProxy _proxy;

  /// 移动流量下若下一首没有省流副本且原文件超过 12 MB，不提前预取以免白烧流量。
  static const _meteredPrefetchMaxBytes = 12 * 1024 * 1024;
  int _prefetchGen = 0;
  StreamIterator<List<int>>? _prefetchStream;
  final Set<String> _lastServedVariantTrackIds = {};
  final Set<String> _bypassedVariantTrackIds = {};

  /// 若 [trackId] 上一次实际播的是云端省流 `.m4a` 副本（含本地缓存里的 `.m4a`），
  /// 将其标记为绕过省流并强制回退原始音质。仅首次标记返回 true，防死循环。
  bool bypassVariantForTrack(String trackId) {
    if (trackId.isEmpty) return false;
    if (_smartRouter?.bypassOnlineForTrack(trackId) ?? false) {
      return true;
    }
    if (!_lastServedVariantTrackIds.remove(trackId)) return false;
    return _bypassedVariantTrackIds.add(trackId);
  }

  /// 取消正在进行的后台下一首预缓存（用户切到别的歌、改模式或退出时调用）。
  void cancelPrefetch() {
    _prefetchGen++;
    final active = _prefetchStream;
    _prefetchStream = null;
    if (active != null) {
      unawaited(active.cancel().catchError((Object _) {}));
    }
  }

  /// 纯本地检测某曲目当前是否无需网络即可离线播放（本地文件存在或已命中离线缓存）。
  /// 供连续播放失败后的离线回退使用，绝不触发任何网络请求。
  Future<bool> isPlayableOffline(String id) async {
    if (id.isEmpty) return false;
    try {
      final track = await _library.getTrack(id);
      final roots = await _library.roots();
      final cache = await _availableCache();
      final choices = await _library.alternates(id);
      for (final candidate in choices.isEmpty ? [track] : choices) {
        final root = roots.where((r) => r.id == candidate.rootId).firstOrNull;
        if (root == null || !root.enabled) continue;
        if (!root.isRemote) {
          final path = absoluteTrackPath(candidate, roots);
          if (File(path).existsSync()) return true;
          continue;
        }
        if (cache != null) {
          final cached = await _cachedFile(cache, candidate);
          if (cached != null) return true;
        }
      }
      return false;
    } on Object {
      return false;
    }
  }

  /// 后台静默预缓存队列里的下一首：
  ///  · 本地文件或已命中合格离线缓存 → 直接跳过（0 流量）；
  ///  · 移动流量下自动优先拉省流 `.m4a` 副本；若无副本且原无损 > 12 MB 则放弃预取；
  ///  · 复用 `OfflineCache.openStreamTee` 原子落盘，中途切歌或出错即清理 `.part`。
  Future<void> prefetch(String id) async {
    if (id.isEmpty) return;
    if (!(autoCacheOnPlay?.call() ?? false)) return;
    final gen = ++_prefetchGen;
    final prevStream = _prefetchStream;
    _prefetchStream = null;
    if (prevStream != null) {
      unawaited(prevStream.cancel().catchError((Object _) {}));
    }

    MediaStreamTee? tee;
    StreamIterator<List<int>>? input;
    var committed = false;
    try {
      final cache = await _availableCache();
      if (cache == null || cache.maxBytes <= 0 || gen != _prefetchGen) return;
      final track = await _library.getTrack(id);
      if (gen != _prefetchGen) return;
      final roots = await _library.roots();
      if (gen != _prefetchGen) return;
      final choices = await _library.alternates(id);
      if (gen != _prefetchGen) return;
      final mode = _qualityMode();

      Track? remoteTrack;
      LibraryRoot? remoteRoot;
      for (final candidate in choices.isEmpty ? [track] : choices) {
        final cached = await _cachedFile(cache, candidate);
        if (cached != null &&
            isCachedFileAcceptableForQuality(
              track: candidate,
              cachedFileName: cached.uri.pathSegments.last,
              mode: mode,
            )) {
          return; // 已经缓存好，切歌直接秒播。
        }
        final root = roots.where((r) => r.id == candidate.rootId).firstOrNull;
        if (root == null || !root.enabled) continue;
        if (!root.isRemote) {
          final path = absoluteTrackPath(candidate, roots);
          if (File(path).existsSync()) return; // 本机硬盘已有，无需预下载。
          continue;
        }
        if (root.accountId != null && root.state == 'ready') {
          remoteTrack ??= candidate;
          remoteRoot ??= root;
        }
      }
      if (remoteTrack == null || remoteRoot == null || gen != _prefetchGen) {
        return;
      }

      final remote = await remoteFile(remoteTrack, remoteRoot);
      if (remote == null || gen != _prefetchGen) return;

      final metered = await _isMetered();
      if (gen != _prefetchGen) return;
      if (metered &&
          remote.file.size > _meteredPrefetchMaxBytes &&
          mode != StreamQualityMode.saver) {
        return; // 移动流量下不预取超大无损原文件。
      }

      final extDot = remote.file.name.lastIndexOf('.');
      final ext = extDot >= 0 && extDot + 1 < remote.file.name.length
          ? remote.file.name.substring(extDot + 1)
          : null;
      tee = await cache.openStreamTee(
        remoteTrack,
        extOverride: ext,
        onCommitted: onCacheChanged,
      );
      if (tee == null || gen != _prefetchGen) return;

      final body = await remote.provider.openRead(remote.file);
      if (gen != _prefetchGen) return;
      input = _prefetchStream = StreamIterator(body.stream);
      var bytesRead = 0;
      while (await input.moveNext()) {
        if (gen != _prefetchGen) return;
        final chunk = input.current;
        bytesRead += chunk.length;
        tee.onChunk(chunk);
      }
      if (gen != _prefetchGen) return;
      final expected =
          body.totalLength ?? body.contentLength ?? remote.file.size;
      if (expected <= 0 || bytesRead == expected) {
        committed = true;
        await tee.commit(expected);
      }
    } on Object {
      // 预缓存失败完全静默，不影响当前播放。
    } finally {
      if (identical(_prefetchStream, input)) _prefetchStream = null;
      if (input != null) {
        unawaited(input.cancel().catchError((Object _) {}));
      }
      if (tee != null && !committed) {
        try {
          await tee.abort();
        } on Object {
          // 忽略清理异常。
        }
      }
    }
  }

  Future<String?> resolve(String id, {bool interactive = true}) async {
    try {
      final track = await _library.getTrack(id);
      final roots = await _library.roots();
      final choices = await _library.alternates(id);
      final cache = await _availableCache();
      var sawReauthRemote = false;
      final mode = _qualityMode();
      // 1) L1：优先命中本机文件或已离线缓存（0 流量、秒播）。
      for (final candidate in choices.isEmpty ? [track] : choices) {
        final cached = await _cachedFile(cache, candidate);
        final effectiveMode = _bypassedVariantTrackIds.contains(candidate.id)
            ? StreamQualityMode.original
            : mode;
        if (cached != null &&
            isCachedFileAcceptableForQuality(
              track: candidate,
              cachedFileName: cached.uri.pathSegments.last,
              mode: effectiveMode,
            )) {
          final fileName = cached.uri.pathSegments.last.toLowerCase();
          if (needsStreamVariant(candidate) &&
              fileName.endsWith('.$kStreamVariantExt')) {
            _lastServedVariantTrackIds.add(candidate.id);
          } else {
            _lastServedVariantTrackIds.remove(candidate.id);
          }
          _onSourceResolved?.call(ActivePlaybackSource(
            trackId: id,
            label: yxTr('离线缓存'),
            isOnlineFallback: false,
          ));
          return cached.path;
        }
        final root = roots.where((r) => r.id == candidate.rootId).firstOrNull;
        if (root == null || !root.enabled) continue;
        if (!root.isRemote) {
          final path = absoluteTrackPath(candidate, roots);
          if (File(path).existsSync()) {
            _onSourceResolved?.call(ActivePlaybackSource(
              trackId: id,
              label: yxTr('本地'),
              isOnlineFallback: false,
            ));
            return path;
          }
        }
      }

      // 2) L2/L3：开启「省 VPN 流量智能播放路由」且未锁定原文件时，
      //    优先尝试免登录国内在线源 → QQ Cookie 登录源。
      final router = _smartRouter;
      if (router != null &&
          _preferOnlineSources() &&
          !_forceOriginalIds().contains(id)) {
        final hit = await router.resolveDomestic(track);
        if (hit != null) {
          _onSourceResolved?.call(ActivePlaybackSource(
            trackId: id,
            label: hit.label,
            isOnlineFallback: true,
          ));
          return hit.url;
        }
      }

      // 3) L4/L5：回退远程原文件（Google Drive 优先于群晖，避免频繁唤醒休眠中的 NAS）。
      final remoteCandidates = [
        for (final candidate in choices.isEmpty ? [track] : choices) candidate,
      ];
      int remoteOrder(Track t) {
        final kind =
            roots.where((r) => r.id == t.rootId).firstOrNull?.kind ?? '';
        return switch (kind) {
          'icloud' => 0,
          'gdrive' => 1,
          'webdav' => 2,
          'baidu' => 3,
          'synology' => 4,
          _ => 5,
        };
      }

      remoteCandidates.sort((a, b) => remoteOrder(a).compareTo(remoteOrder(b)));
      for (final candidate in remoteCandidates) {
        final root = roots.where((r) => r.id == candidate.rootId).firstOrNull;
        if (root == null || !root.enabled || !root.isRemote) continue;
        if (root.accountId == null) continue;
        if (root.state != 'ready') {
          if (root.state == 'reauth') sawReauthRemote = true;
          continue;
        }
        final label = switch (root.kind) {
          'gdrive' => 'Google Drive',
          'synology' => yxTr('群晖 NAS'),
          'icloud' => 'iCloud Drive',
          'webdav' => 'WebDAV',
          'baidu' => yxTr('百度网盘'),
          _ => yxTr('远程音乐源'),
        };
        _onSourceResolved?.call(ActivePlaybackSource(
          trackId: id,
          label: label,
          isOnlineFallback: false,
        ));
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
        track.locator!.isNotEmpty &&
        !_bypassedVariantTrackIds.contains(track.id)) {
      final mode = _qualityMode();
      final metered =
          mode == StreamQualityMode.auto ? await _isMetered() : false;
      if (shouldUseStreamVariant(mode: mode, isMetered: metered)) {
        try {
          final variant =
              await variants.lookup(account, provider, track.locator!);
          if (variant != null) {
            _lastServedVariantTrackIds.add(track.id);
            return (provider: provider, file: variant);
          }
        } on Object {
          // 查省流副本异常时静默回退原文件，不阻塞播放。
        }
      }
    }
    _lastServedVariantTrackIds.remove(track.id);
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

  Future<void> close() {
    cancelPrefetch();
    return _proxy.close();
  }
}
