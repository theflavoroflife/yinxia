// §7.2 的专辑详情页：大头图（320px 封面）+ 曲目表。从专辑网格点进来，
// 曲目按标题序（专辑内的曲目顺序没有音轨号可用，标签里 disc/track
// 还没进 schema——落了它再换成「音轨序」）。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/models/library.dart';
import '../../../core/models/track.dart';
import '../../../features/library/data/library_repository.dart'
    show absoluteTrackPath;
import '../../../features/library/providers.dart';
import '../../../playback/player_providers.dart';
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
          if (transcodeAvailable)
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

/// 曲目表：详情页不重复歌曲页那套全列——这里序号/标题/时长就够，艺术家
/// 列在专辑页天然冗余（特征曲会在标题下以小字带出）。
class _TrackSliver extends ConsumerWidget {
  const _TrackSliver({required this.album, required this.tracks});

  final Album album;
  final List<Track> tracks;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      sliver: SliverList.builder(
        itemCount: tracks.length,
        itemBuilder: (context, i) {
          final t = tracks[i];
          // 特征曲：artist 与专辑艺术家不同的那几首，把名字带到标题
          // 下方，不另起一列。艺术家名为空的（未知）不显示，避免整页
          // 「未知艺术家」刷屏。
          final showsArtist =
              t.artist.isNotEmpty && t.artist != album.albumArtist;
          return InkWell(
            // 点行播放：专辑曲序整体入队，从该行开始（§6.3）。
            onTap: () => playTrackList(ref, tracks, i),
            child: SizedBox(
              // 没有 itemExtent（特征曲两行高），行高交给内容自撑，普通行
              // 用 SizedBox 钉在 §7.3 的 40。
              height: showsArtist ? null : 40,
              child: Row(
                children: [
                  SizedBox(
                    width: 40,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text('${i + 1}',
                          style: theme.textTheme.bodySmall?.copyWith(
                              color: YxColors.of(context).textSecondary)),
                    ),
                  ),
                  Expanded(
                    flex: 3,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(t.title,
                              maxLines: 1, overflow: TextOverflow.ellipsis),
                          if (showsArtist)
                            Text(
                              t.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                  color: YxColors.of(context).textSecondary),
                            ),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 64,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Text(
                        formatDuration(t.durationMs),
                        style: theme.textTheme.bodySmall?.copyWith(
                            color: YxColors.of(context).textSecondary),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
}
