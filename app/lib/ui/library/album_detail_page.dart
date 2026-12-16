// §7.2 的专辑详情页：大头图（320px 封面）+ 曲目表。从专辑网格点进来，
// 曲目按标题序（专辑内的曲目顺序没有音轨号可用，标签里 disc/track
// 还没进 schema——落了它再换成「音轨序」）。
//
// 2026-12-10（§7.3 落地注「窄屏的列表头」）：页头多了「▶ 播放全部」；窄屏
// 的页头换成共用的 TrackListHeader（封面 + 名字在一行里），AppBar 只留返回
// 和编辑 / 转码，不再重复写专辑名。
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../core/models/library.dart';
import '../../../core/models/track.dart';
import '../../../features/library/data/library_repository.dart'
    show absoluteTrackPath;
import '../../../features/library/providers.dart';
import '../../../playback/player_providers.dart';
import '../common/cover_image.dart';
import '../common/track_file_actions.dart';
import '../common/track_selection.dart';
import '../common/track_table.dart';
import '../common/views.dart';
import '../theme/theme.dart';

class AlbumDetailPage extends ConsumerWidget {
  const AlbumDetailPage({super.key, required this.album});

  final Album album;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final key = AlbumKey(album: album.album, albumArtist: album.albumArtist);
    final tracks = ref.watch(albumTracksProvider(key));
    final remoteRoots = ref
            .watch(libraryRootsProvider)
            .valueOrNull
            ?.where((root) => root.isRemote)
            .map((root) => root.id)
            .toSet() ??
        const <String>{};
    final remoteAlbum = tracks.valueOrNull?.items
            .any((track) => remoteRoots.contains(track.rootId)) ??
        false;

    // §7.2 专辑详情的操作排：转码入口（§6.6）。「下载/加入歌单」加进来
    // 时同一个 actions 里续。
    Future<void> transcodeAll() async {
      final items = tracks.valueOrNull?.items ?? const <Track>[];
      if (items.isEmpty) return;
      // Track.path 相对 root：转码输入要绝对路径（absoluteTrackPath 注释）。
      final roots =
          ref.read(libraryRootsProvider).valueOrNull ?? const <LibraryRoot>[];
      await showTranscodeDialog(context,
          inputs: [for (final t in items) absoluteTrackPath(t, roots)],
          title: album.album.isEmpty ? context.tr('未知专辑') : album.album);
    }

    // 窄屏的页头是共用的列表头（名字就在封面旁边），AppBar 不再重复写标题
    // （2026-12-10，§7.3 落地注「窄屏的列表头」）。
    final narrow = MediaQuery.of(context).size.width < trackTableMinWidth;

    return Scaffold(
      appBar: AppBar(
        title: narrow
            ? null
            : Text(album.album.isEmpty ? context.tr('未知专辑') : album.album),
        actions: [
          // FR-1.9：整张专辑的专辑级字段一起改（各首原本不同的值会保留）。
          // 改标签、转换格式只在原生上有（网页上都不做，design.md §23.4）。
          if (tagEditSupported && !remoteAlbum)
            IconButton(
              icon: const Icon(Icons.edit_outlined),
              tooltip: context.tr('编辑专辑信息…'),
              onPressed: () async {
                final items = tracks.valueOrNull?.items ?? const <Track>[];
                if (items.isEmpty) return;
                await showTagEditDialog(context, ref,
                    tracks: items,
                    title:
                        album.album.isEmpty ? context.tr('未知专辑') : album.album);
              },
            ),
          if (transcodeAvailable && !remoteAlbum)
            IconButton(
              icon: const Icon(Icons.output),
              tooltip: context.tr('转换格式…'),
              onPressed: transcodeAll,
            ),
        ],
      ),
      body: AsyncSectionView(
        async: tracks,
        onRetry: () => ref.invalidate(albumTracksProvider(key)),
        data: (context) {
          final page = tracks.requireValue;
          // 多选和键盘（common/track_selection.dart）：整个滚动区包在里面，
          // 点到页头的空白处也算取消选中。
          return SelectableTrackList(
            tracks: page.items,
            onPlay: (i) => unawaited(playTrackList(ref, page.items, i)),
            child: CustomScrollView(
              slivers: [
                // 窄屏的页头自带留白，宽屏的在这里给。
                SliverPadding(
                  padding: narrow
                      ? EdgeInsets.zero
                      : const EdgeInsets.fromLTRB(24, 16, 24, 8),
                  sliver: SliverToBoxAdapter(
                      child: _Header(album: album, tracks: page.items)),
                ),
                _TrackSliver(album: album, tracks: page.items),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// 头部：封面 + 名称 + 元信息 + 「播放全部」。桌面横排（280 的封面）；窄屏
/// 换成共用的列表头（track_table.dart 的 [TrackListHeader]：小封面 + 名字 +
/// 操作排，2026-12-10 §7.3 落地注「窄屏的列表头」）。
class _Header extends ConsumerWidget {
  const _Header({required this.album, required this.tracks});

  final Album album;

  /// 整张专辑的曲目（「播放全部」用）。
  final List<Track> tracks;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final name = album.album.isEmpty ? context.tr('未知专辑') : album.album;
    final artist =
        album.albumArtist.isEmpty ? context.tr('未知艺术家') : album.albumArtist;

    final meta = [
      if (album.year != null) '${album.year}',
      context.tr('{count} 首', {'count': album.trackCount}),
      formatDuration(album.durationMs),
    ].join(' · ');

    final playAll = PlayAllButton(
      // 整张专辑从头播：专辑曲序整体入队（§6.3）。
      onPressed: tracks.isEmpty
          ? null
          : () =>
              unawaited(playTrackList(ref, tracks, 0, skipUnavailable: true)),
    );

    if (MediaQuery.of(context).size.width < trackTableMinWidth) {
      return TrackListHeader(
        title: name,
        icon: Icons.album_outlined,
        meta: '$artist · $meta',
        actions: [playAll],
        cover: album.coverId == null
            ? const _CoverPlaceholder(size: TrackListHeader.narrowCoverSize)
            : _DetailCover(
                coverId: album.coverId!, size: TrackListHeader.narrowCoverSize),
      );
    }

    final cover = album.coverId == null
        ? const _CoverPlaceholder(size: 280)
        : _DetailCover(coverId: album.coverId!, size: 280);

    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          name,
          style: theme.textTheme.headlineSmall,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 8),
        Text(
          artist,
          style: theme.textTheme.titleMedium
              ?.copyWith(color: colors.textSecondary),
        ),
        const SizedBox(height: 12),
        Text(meta,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: colors.textSecondary)),
        const SizedBox(height: 18),
        Row(mainAxisSize: MainAxisSize.min, children: [playAll]),
      ],
    );

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        cover,
        const SizedBox(width: 24),
        Expanded(child: info),
      ],
    );
  }
}

/// 详情页大头图：封面取 320px 档，按 [size] 画（桌面 280，窄屏
/// [TrackListHeader.narrowCoverSize]）；取不到（没封面/缓存缺文件）落占位图。
class _DetailCover extends ConsumerWidget {
  const _DetailCover({required this.coverId, this.size = 280});

  final String coverId;
  final double size;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final path = ref.watch(albumDetailCoverProvider(coverId)).valueOrNull;
    return path == null
        ? _CoverPlaceholder(size: size)
        : ClipRRect(
            borderRadius: const BorderRadius.all(YxRadii.cover),
            child: coverImage(
              path,
              width: size,
              height: size,
              errorBuilder: (_, __, ___) => _CoverPlaceholder(size: size),
            ),
          );
  }
}

class _CoverPlaceholder extends StatelessWidget {
  const _CoverPlaceholder({required this.size});

  final double size;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: const BorderRadius.all(YxRadii.cover),
      ),
      child: Icon(Icons.album_outlined,
          size: size / 2, color: theme.colorScheme.onSurfaceVariant),
    );
  }
}

/// 曲目表：共用的那张（track_table.dart）——序号 / 小封面 + 标题 / 艺术家 /
/// 专辑 / 时长。专辑页里艺术家、专辑两列和别处一样照常显示（整列同一个值
/// 也不碍事）；特征曲（artist 与专辑艺术家不同的那几首）把名字带到标题
/// 下方，窄屏紧凑行的第二行不重复专辑名（compactAlbum）。行尾不放按钮：
/// 专辑级的操作（编辑信息 / 转码）在 AppBar 上。
class _TrackSliver extends ConsumerWidget {
  const _TrackSliver({required this.album, required this.tracks});

  final Album album;
  final List<Track> tracks;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return SliverPadding(
      // 行自带 16 的左右留白，这里只补上下的。
      padding: const EdgeInsets.fromLTRB(0, 4, 0, 24),
      sliver: SliverList.builder(
        itemCount: tracks.length,
        itemBuilder: (context, i) {
          final t = tracks[i];
          final showsArtist =
              t.artist.isNotEmpty && t.artist != album.albumArtist;
          return TrackRow(
            track: t,
            index: i,
            subtitle: showsArtist ? t.artist : null,
            // 窄屏的第二行不重复专辑名（整页都是这一张）。
            compactAlbum: false,
            // 点行播放：专辑曲序整体入队，从该行开始（§6.3）。
            onTap: () => unawaited(playTrackList(ref, tracks, i)),
          );
        },
      ),
    );
  }
}
