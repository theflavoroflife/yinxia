// §7.2 的专辑详情页：大头图（320px 封面）+ 曲目表。从专辑网格点进来，
// 曲目按标题序（专辑内的曲目顺序没有音轨号可用，标签里 disc/track
// 还没进 schema——落了它再换成「音轨序」）。
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/models/library.dart';
import '../../../core/models/track.dart';
import '../../../features/library/data/library_repository.dart'
    show absoluteTrackPath;
import '../../../features/library/providers.dart';
import '../../../playback/player_providers.dart';
import '../common/track_table.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import '../transcode/transcode_dialog.dart';
import 'tag_edit_dialog.dart';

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
          title: album.album.isEmpty ? '未知专辑' : album.album);
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(album.album.isEmpty ? '未知专辑' : album.album),
        actions: [
          // FR-1.9：整张专辑的专辑级字段一起改（各首原本不同的值会保留）。
          if (!remoteAlbum)
            IconButton(
              icon: const Icon(Icons.edit_outlined),
              tooltip: '编辑专辑信息…',
              onPressed: () async {
                final items = tracks.valueOrNull?.items ?? const <Track>[];
                if (items.isEmpty) return;
                await showTagEditDialog(context, ref,
                    tracks: items,
                    title: album.album.isEmpty ? '未知专辑' : album.album);
              },
            ),
          if (transcodeAvailable && !remoteAlbum)
            IconButton(
              icon: const Icon(Icons.output),
              tooltip: '转换格式…',
              onPressed: transcodeAll,
            ),
        ],
      ),
      body: AsyncSectionView(
        async: tracks,
        onRetry: () => ref.invalidate(albumTracksProvider(key)),
        data: (context) {
          final page = tracks.requireValue;
          return CustomScrollView(
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
                sliver: SliverToBoxAdapter(child: _Header(album: album)),
              ),
              _TrackSliver(album: album, tracks: page.items),
            ],
          );
        },
      ),
    );
  }
}

/// 头部：封面 + 名称 + 元信息。桌面横排，窄屏上下排。
class _Header extends StatelessWidget {
  const _Header({required this.album});

  final Album album;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final wide = MediaQuery.of(context).size.width >= 720;

    final cover = album.coverId == null
        ? const _CoverPlaceholder(size: 280)
        : _DetailCover(coverId: album.coverId!);

    final meta = [
      if (album.year != null) '${album.year}',
      '${album.trackCount} 首',
      formatDuration(album.durationMs),
    ].join(' · ');

    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          album.album.isEmpty ? '未知专辑' : album.album,
          style: theme.textTheme.headlineSmall,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        const SizedBox(height: 8),
        Text(
          album.albumArtist.isEmpty ? '未知艺术家' : album.albumArtist,
          style: theme.textTheme.titleMedium
              ?.copyWith(color: YxColors.of(context).textSecondary),
        ),
        const SizedBox(height: 12),
        Text(meta,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: YxColors.of(context).textSecondary)),
      ],
    );

    return wide
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              cover,
              const SizedBox(width: 24),
              Expanded(child: info),
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [Center(child: cover), const SizedBox(height: 16), info],
          );
  }
}

/// 详情页大头图：320px 档，取不到（没封面/缓存缺文件）落占位图。
class _DetailCover extends ConsumerWidget {
  const _DetailCover({required this.coverId});

  final String coverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final path = ref.watch(albumDetailCoverProvider(coverId)).valueOrNull;
    return path == null
        ? const _CoverPlaceholder(size: 280)
        : ClipRRect(
            borderRadius: const BorderRadius.all(YxRadii.cover),
            child: Image.file(
              File(path),
              width: 280,
              height: 280,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const _CoverPlaceholder(size: 280),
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
/// 下方。行尾不放按钮：专辑级的操作（编辑信息 / 转码）在 AppBar 上。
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
            // 点行播放：专辑曲序整体入队，从该行开始（§6.3）。
            onTap: () => unawaited(playTrackList(ref, tracks, i)),
          );
        },
      ),
    );
  }
}
