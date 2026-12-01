// §7.2 的「专辑」页：封面网格（160–220px 自适应）。封面走 coverId 直取
// （cover.get 的 coverId 分支，providers.dart 的 albumCoverProvider），
// 拿不到就落回 §6.2 的第四级占位图。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/models/library.dart';
import '../../../features/library/providers.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import 'album_detail_page.dart';

class AlbumsPage extends ConsumerWidget {
  const AlbumsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(albumsProvider);
    return AsyncSectionView(
      async: albums,
      onRetry: () => ref.invalidate(albumsProvider),
      data: (context) {
        final page = albums.requireValue;
        if (page.isEmpty) return const _NoAlbumsView();
        return CustomScrollView(
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.all(16),
              sliver: SliverGrid(
                // 160–220px 的自适应：按可用宽度和期望 180px 算列数，
                // 列宽被 clamp 在这个区间里。格子比宽高（0.78）留出
                // 封面 ≈ 正方形 + 两行字；封面是 Expanded，字号放大时
                // 它让出高度而不是把卡片撑爆（之前 1.05 + 正方形封面
                // 在手机上溢出 67px）。
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 220,
                  mainAxisSpacing: 12,
                  crossAxisSpacing: 12,
                  childAspectRatio: 0.78,
                ),
                delegate: SliverChildBuilderDelegate(
                  (context, i) => _AlbumCard(album: page.items[i]),
                  childCount: page.items.length,
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

class _AlbumCard extends ConsumerWidget {
  const _AlbumCard({required this.album});

  final Album album;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => AlbumDetailPage(album: album),
        )),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: _AlbumCover(coverId: album.coverId)),
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    // 没专辑标签的散曲聚成一张空名专辑：和详情页一样叫
                    // 「未知专辑」，别留一行空白。
                    album.album.isEmpty ? '未知专辑' : album.album,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '${album.albumArtist.isEmpty ? '未知艺术家' : album.albumArtist}'
                    ' · ${album.trackCount} 首',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: YxColors.of(context).textSecondary),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 封面位：coverId 为 null（全专辑没封面）直接占位；有 id 则取 160px
/// 缩略图，加载中/失败也落回占位——封面是锦上添花，不该把网格卡红。
class _AlbumCover extends ConsumerWidget {
  const _AlbumCover({required this.coverId});

  final String? coverId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (coverId == null) return const _CoverPlaceholder();
    final path = ref.watch(albumCoverProvider(coverId!)).valueOrNull;
    if (path == null) return const _CoverPlaceholder();
    return Image.file(
      File(path),
      fit: BoxFit.cover,
      errorBuilder: (_, __, ___) => const _CoverPlaceholder(),
    );
  }
}

class _CoverPlaceholder extends StatelessWidget {
  const _CoverPlaceholder();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      color: theme.colorScheme.surfaceContainerHighest,
      child: Icon(
        Icons.album_outlined,
        size: 56,
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }
}

class _NoAlbumsView extends StatelessWidget {
  const _NoAlbumsView();

  @override
  Widget build(BuildContext context) => const _EmptyHint(text: '还没有专辑');
}

class _EmptyHint extends StatelessWidget {
  const _EmptyHint({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Text(
        text,
        style: theme.textTheme.bodyMedium
            ?.copyWith(color: YxColors.of(context).textSecondary),
      ),
    );
  }
}
