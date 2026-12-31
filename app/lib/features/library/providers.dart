// §15.6：Repository 用 Riverpod 暴露给 UI。这一层管三件事——
//   1. CoreClient 怎么进来（main 里 override，测试里也 override）；
//   2. 「事件到了 → 哪些数据要重查」的联动（scan.done / library.changed）；
//   3. 歌曲/专辑/艺术家查询的分页 + 排序 + 搜索状态（列表页共用）。
//
// 状态类手写 copyWith 不上 freezed：和 §15.5 同一个立场，这里的状态
// 就四五个字段，为它引 build_runner 不值。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/core_client.dart';
import '../../../core/models/json.dart';
import '../../../core/models/library.dart';
import '../../../core/models/track.dart';
import '../../../config/providers.dart' show appConfigProvider;
import 'data/library_repository.dart';

// 监视文件夹按平台各一份（design.md §23.4）：这里只转出，用它的地方不用改。
export 'folder_watch.dart' show folderWatcherProvider;

/// 由 main 启动时 override 注入；测试里 override 成真核心（临时目录）
/// 或者一个会抛错的替身（「核心没起来」的用例）。直接读它等于拿到
/// 一个未注入的说明错误，而不是 NoSuchMethodError 之类的迷雾。
final coreClientProvider = Provider<CoreClient>((ref) {
  throw StateError('coreClientProvider 没有 override：main 应该在启动成功后注入。');
});

final libraryRepositoryProvider = Provider<LibraryRepository>(
  (ref) => LibraryRepository(ref.watch(coreClientProvider)),
);

/// `library.changed` 事件流（§4.3）。别的地方 watch 这个 provider，
/// 事件一到它们自动重查——这是「扫描完列表自己刷新」的全部机制。
final libraryChangedProvider = StreamProvider.autoDispose<String>((ref) {
  return ref.watch(libraryRepositoryProvider).libraryChanged;
});

/// 根目录列表。扫描结束（library.changed）会自动重查。
final libraryRootsProvider =
    FutureProvider.autoDispose<List<LibraryRoot>>((ref) async {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryRepositoryProvider).roots();
});

/// 全库统计，同上自动刷新。
final libraryStatsProvider =
    FutureProvider.autoDispose<LibraryStats>((ref) async {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryRepositoryProvider).stats();
});

/// 扫描状态流：先吐一次当前状态（App 半路启动时扫描可能已经在跑），
/// 然后 scan.progress（核心已节流到 250ms 一条）→ scan.done。
///
/// scan.done 的 payload 字段和 `library.scan.status` 的返回不是一套
/// （见 scanner.cpp 的 emitProgress/emit），所以 done 之后**重查一次
/// status** 而不是拿 payload 拼——一份真相，少一处字段映射要维护。
final scanStatusProvider = StreamProvider.autoDispose<ScanStatus>((ref) {
  final repo = ref.watch(libraryRepositoryProvider);
  final out = StreamController<ScanStatus>.broadcast();
  final subs = <StreamSubscription<dynamic>>[];
  var disposed = false;

  Future<void> prime() async {
    final initial = await repo.scanStatus();
    // dispose 抢在初始化完成之前发生了：out 已经 close，再 add 会抛。
    if (disposed) return;
    out.add(initial);
    subs.add(repo.scanProgress.listen((p) {
      // progress 事件只带 {scanId, scanned, total, file}：足够画进度条，
      // 计数（added/updated/…）留给 done 之后的那次 status 重查。
      out.add(ScanStatus(
        running: true,
        state: 'running',
        scanId: asString(p['scanId']),
        total: asInt(p['total']),
        scanned: asInt(p['scanned']),
        currentFile: asString(p['file']),
        added: 0,
        updated: 0,
        removed: 0,
        skipped: 0,
        skippedEncrypted: 0,
        needsMeta: 0,
        startedAt: 0,
        finishedAt: 0,
        error: '',
      ));
    }));
    subs.add(repo.scanDone.listen((_) async {
      try {
        final status = await repo.scanStatus();
        if (!disposed) out.add(status);
      } on Object {
        // done 都到了 status 却查挂了：别让这条流死掉，下次事件还有机会。
      }
    }));
  }

  // 同步返回 stream，异步初始化。错误（核心没了）也走流，让 UI 显示。
  unawaited(prime().onError((Object e, StackTrace st) {
    if (!disposed) out.addError(e, st);
  }));
  ref.onDispose(() {
    disposed = true;
    for (final s in subs) {
      s.cancel();
    }
    unawaited(out.close());
  });
  return out.stream;
});

/// 专辑聚合（§7.2 专辑页）。
final albumsProvider = FutureProvider.autoDispose<Page<Album>>((ref) async {
  ref.watch(libraryChangedProvider);
  final repo = ref.watch(libraryRepositoryProvider);
  final dedupe = ref.watch(appConfigProvider).mergeDuplicateTracks;
  return _fetchAll(
      (offset) => repo.queryAlbums(offset: offset, limit: 500, dedupe: dedupe));
});

/// 把聚合查询翻到底。专辑/艺术家网格是一次性渲染（不做分页状态机），
/// 但不能停在第一页：500 张以上专辑的库会悄无声息地少一截。按 total
/// 一页页补，空页兜底防死循环（total 是查询时刻的数，可能过期）。
Future<Page<T>> _fetchAll<T>(Future<Page<T>> Function(int offset) fetch) async {
  final items = <T>[];
  var total = 0;
  while (true) {
    final page = await fetch(items.length);
    total = page.total;
    items.addAll(page.items);
    if (page.items.isEmpty || items.length >= total) break;
  }
  return Page(total: total, items: items);
}

/// 专辑网格的封面路径，family 参数是 `Album.coverId`。null（没有封面 /
/// 缓存缺文件）就是占位图，不进错误态。`keepAlive` 不设：网格滚出屏幕
/// 封面就释放，滚回来重查一次也就一次 FFI 往返。
final albumCoverProvider =
    FutureProvider.autoDispose.family<String?, String>((ref, coverId) async {
  return ref.watch(libraryRepositoryProvider).coverPathById(coverId, px: 160);
});

/// 详情页的大头图（§7.2）：同一批 coverId，取 320 那档。缩略图档位是
/// 核心定的两档（cover_cache.h），网格 160 / 详情 320 各取所需。
final albumDetailCoverProvider =
    FutureProvider.autoDispose.family<String?, String>((ref, coverId) async {
  return ref.watch(libraryRepositoryProvider).coverPathById(coverId, px: 320);
});

/// 专辑详情页的曲目列表，family 参数是专辑身份键。专辑不是表里的实体
/// （§5.2），身份就是 (albumArtist, album) 这对组合，所以 family 参数
/// 得自己带 == / hashCode。
class AlbumKey {
  const AlbumKey({required this.album, required this.albumArtist});
  final String album;
  final String albumArtist;

  @override
  bool operator ==(Object other) =>
      other is AlbumKey &&
      other.album == album &&
      other.albumArtist == albumArtist;

  @override
  int get hashCode => Object.hash(album, albumArtist);

  @override
  String toString() => 'AlbumKey($albumArtist / $album)';
}

/// 专辑详情页的曲目（§7.2 大头图 + 曲目表）。列表就一屏几百首封顶，
/// 不做分页状态机——`limit: 500` 和专辑/艺术家网格同一个取整口径。
final albumTracksProvider =
    FutureProvider.autoDispose.family<Page<Track>, AlbumKey>((ref, key) async {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryRepositoryProvider).queryTracks(
        filter: TrackFilter(album: key.album, albumArtist: key.albumArtist),
        sort: const TrackSort(field: TrackSortField.title),
        dedupe: ref.watch(appConfigProvider).mergeDuplicateTracks,
        limit: 500,
      );
});

/// 艺术家详情页的曲目。artist 是聚合键（和 artists.query 一致）。
final artistTracksProvider =
    FutureProvider.autoDispose.family<Page<Track>, String>((ref, artist) async {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryRepositoryProvider).queryTracks(
        filter: TrackFilter(artist: artist),
        sort: const TrackSort(field: TrackSortField.album),
        dedupe: ref.watch(appConfigProvider).mergeDuplicateTracks,
        limit: 500,
      );
});

/// 艺术家聚合（§7.2 艺术家页）。
final artistsProvider = FutureProvider.autoDispose<Page<Artist>>((ref) async {
  ref.watch(libraryChangedProvider);
  final repo = ref.watch(libraryRepositoryProvider);
  final dedupe = ref.watch(appConfigProvider).mergeDuplicateTracks;
  return _fetchAll((offset) =>
      repo.queryArtists(offset: offset, limit: 500, dedupe: dedupe));
});

/// 某个 root 的目录树（§7.2 文件夹页，桌面端浏览）。family 参数是 rootId。
final foldersProvider =
    FutureProvider.autoDispose.family<FolderNode, String>((ref, rootId) async {
  ref.watch(libraryChangedProvider);
  return ref.watch(libraryRepositoryProvider).folders(rootId);
});

// —— 歌曲：分页 + 排序 + 搜索的状态机（§7.2 表格式列表） ——

/// 查询状态。copyWith 手写，字段就这几个。
class TrackQueryState {
  const TrackQueryState({
    this.filter = const TrackFilter(),
    this.sort =
        const TrackSort(field: TrackSortField.addedAt, descending: true),
    this.items = const <Track>[],
    this.total = 0,
    this.loading = false,
    this.error,
  });

  final TrackFilter filter;
  final TrackSort sort;

  /// 已加载的曲目（首页 200 条，滚动到底再补）。
  final List<Track> items;

  /// 过滤后的总数，来自 Page.total——能直接判断还有没有下一页。
  final int total;
  final bool loading;

  /// 加载失败的原因（CoreException 之类）。加载中/成功时为 null。
  final Object? error;

  bool get hasMore => items.length < total;

  TrackQueryState copyWith({
    TrackFilter? filter,
    TrackSort? sort,
    List<Track>? items,
    int? total,
    bool? loading,
    Object? error,
  }) =>
      TrackQueryState(
        filter: filter ?? this.filter,
        sort: sort ?? this.sort,
        items: items ?? this.items,
        total: total ?? this.total,
        loading: loading ?? this.loading,
        error: error,
      );
}

/// 歌曲列表的查询控制器。`_request` 是竞态令牌：用户连点排序/搜索时，
/// 慢的旧响应回来那一刻请求号已经变了，直接丢弃，不然先发的旧结果
/// 会把新结果盖掉（列表闪回旧内容）。
class TrackQueryController extends StateNotifier<TrackQueryState> {
  TrackQueryController(
    this._repo, {
    required bool dedupe,
    bool initialDailyRandom = false,
    Future<void> Function(bool enabled)? onDailyRandomChanged,
    DateTime Function()? now,
  })  : _dedupe = dedupe,
        _onDailyRandomChanged = onDailyRandomChanged,
        _now = now ?? DateTime.now,
        super(TrackQueryState(
          sort: initialDailyRandom
              ? TrackSort(
                  field: TrackSortField.random,
                  seed: dailyRandomSeed((now ?? DateTime.now)()),
                )
              : const TrackSort(
                  field: TrackSortField.addedAt, descending: true),
        ));

  final LibraryRepository _repo;
  final bool _dedupe;
  final Future<void> Function(bool enabled)? _onDailyRandomChanged;
  final DateTime Function() _now;
  int _request = 0;

  /// 搜索词。null/空串清掉过滤。防抖在页面做（Timer 是 UI 关心的事）。
  Future<void> setSearch(String? search) async {
    final s = (search == null || search.trim().isEmpty) ? null : search.trim();
    if (s == state.filter.search) return;
    await _load(
      state.copyWith(
        filter: TrackFilter(
          rootId: state.filter.rootId,
          sourceKind: state.filter.sourceKind,
          search: s,
        ),
      ),
      append: false,
    );
  }

  /// 按音乐来源筛选（null = 全部，`local` / `gdrive` / `webdav` / `baidu`）。
  Future<void> setSourceKind(String? sourceKind) async {
    final normalized =
        (sourceKind == null || sourceKind.isEmpty) ? null : sourceKind;
    if (normalized == state.filter.sourceKind) return;
    await _load(
      state.copyWith(
        filter: TrackFilter(
          rootId: state.filter.rootId,
          sourceKind: normalized,
          search: state.filter.search,
        ),
      ),
      append: false,
    );
  }

  /// 切换「每日随机」顺序（以当天 0 点为随机种子）：打开时按今天种子随机排，
  /// 关闭时回到默认的「添加时间倒序」。
  Future<void> toggleDailyRandom() async {
    final enable = !state.sort.isRandom;
    final next = enable
        ? TrackSort(
            field: TrackSortField.random,
            seed: dailyRandomSeed(_now()),
          )
        : const TrackSort(field: TrackSortField.addedAt, descending: true);
    await _onDailyRandomChanged?.call(enable);
    await _load(state.copyWith(sort: next), append: false);
  }

  /// 点表头换排序。同字段再点一次 = 切换升降序（§7.2 表格式交互）；
  /// 选 [TrackSortField.random] 等价于切换「每日随机」。
  Future<void> setSort(TrackSortField field) async {
    if (field == TrackSortField.random) {
      await toggleDailyRandom();
      return;
    }
    final current = state.sort;
    final next = current.field == field
        ? TrackSort(field: field, descending: !current.descending)
        : TrackSort(field: field, descending: false);
    if (next.field == current.field && next.descending == current.descending) {
      return;
    }
    if (current.isRandom) {
      await _onDailyRandomChanged?.call(false);
    }
    await _load(state.copyWith(sort: next), append: false);
  }

  /// 滚动到底部补一页。没有更多时是空操作。
  Future<void> loadMore() async {
    if (state.loading || !state.hasMore) return;
    await _load(state, append: true);
  }

  /// 全量重查（比如 library.changed 之后由 ref.invalidate 触发重建）。
  /// 跨零点刷新时同步更新当天的随机种子。
  Future<void> refresh() {
    final next = state.sort.isRandom
        ? state.copyWith(
            sort: TrackSort(
              field: TrackSortField.random,
              seed: dailyRandomSeed(_now()),
            ),
          )
        : state;
    return _load(next, append: false);
  }

  Future<void> _load(TrackQueryState next, {required bool append}) async {
    final request = ++_request;
    state = next.copyWith(
      loading: true,
      items: append ? state.items : next.items,
      error: null,
    );
    try {
      final page = await _repo.queryTracks(
        filter: next.filter,
        sort: next.sort,
        dedupe: _dedupe,
        offset: append ? state.items.length : 0,
        limit: 200,
      );
      if (request != _request) return; // 过期响应，丢弃。
      state = next.copyWith(
        items: append ? [...state.items, ...page.items] : page.items,
        total: page.total,
        loading: false,
      );
    } on Object catch (e) {
      if (request != _request) return;
      state = next.copyWith(loading: false, error: e);
    }
  }
}

/// 歌曲列表。autoDispose + keepAlive 由页面挂载决定；重建时用
/// refresh() 重新查（library.changed 事件会让 roots/stats 失效，但
/// 歌曲列表自己监听的是这个 provider 的重建）。
final trackQueryProvider =
    StateNotifierProvider.autoDispose<TrackQueryController, TrackQueryState>(
  (ref) {
    final config = ref.watch(appConfigProvider);
    final controller = TrackQueryController(
      ref.watch(libraryRepositoryProvider),
      dedupe: config.mergeDuplicateTracks,
      initialDailyRandom: config.libraryDailyRandom,
      onDailyRandomChanged: (enabled) async {
        config.libraryDailyRandom = enabled;
        await config.save();
      },
    );
    // library.changed → 曲库内容变了：整页重查。
    ref.listen(libraryChangedProvider, (_, __) => controller.refresh());
    controller.refresh();
    return controller;
  },
);
