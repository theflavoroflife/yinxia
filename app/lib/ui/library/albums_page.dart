// §7.2 的「专辑」页（宽屏是「音乐库」的「专辑」标签）：封面网格
// （160–220px 自适应）。封面走 coverId 直取（cover.get 的 coverId 分支，
// providers.dart 的 albumCoverProvider），拿不到就落回 §6.2 的第四级占位图。
//
// 2026-12-02 按网易云的卡片重排（design.md §7.3 落地注）：不套卡片底，
// 封面圆角 10 直接摆在内容区底色上，下面一行专辑名（14 / 500）、一行
// 「艺术家 · N 首」（12 次级色）；鼠标移上去封面右下角浮出一个主色的
// 播放按钮，封面带一圈阴影。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../../core/models/library.dart';
import '../../../features/library/providers.dart';
import '../common/cover_image.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import 'album_detail_page.dart';

class AlbumsPage extends ConsumerWidget {
  const AlbumsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final albums = ref.watch(albumsProvider);
    final wide = MediaQuery.of(context).size.width >= 900;
    return AsyncSectionView(
      async: albums,
      onRetry: () => ref.invalidate(albumsProvider),
      data: (context) {
        final page = albums.requireValue;
        if (page.isEmpty) return const _NoAlbumsView();
        return CustomScrollView(
          slivers: [
            SliverPadding(
              padding:
                  EdgeInsets.fromLTRB(wide ? 20 : 16, 8, wide ? 20 : 16, 24),
              sliver: SliverGrid(
                // 160–220px 的自适应：按可用宽度和期望 180px 算列数，
                // 列宽被 clamp 在这个区间里。格子比宽高（0.78）留出
                // 封面 ≈ 正方形 + 两行字；封面是 Expanded，字号放大时
                // 它让出高度而不是把卡片撑爆（之前 1.05 + 正方形封面
                // 在手机上溢出 67px）。
                gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: 220,
                  mainAxisSpacing: 20,
                  crossAxisSpacing: 20,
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

class _AlbumCard extends ConsumerStatefulWidget {
  const _AlbumCard({required this.album});

  final Album album;

  @override
  ConsumerState<_AlbumCard> createState() => _AlbumCardState();
}

class _AlbumCardState extends ConsumerState<_AlbumCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = YxColors.of(context);
    final album = widget.album;
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: InkWell(
        hoverColor: Colors.transparent,
        highlightColor: Colors.transparent,
        onTap: () => Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => AlbumDetailPage(album: album),
        )),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: const BorderRadius.all(YxRadii.cover),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black
                          .withValues(alpha: _hovered ? 0.18 : 0.08),
                      blurRadius: _hovered ? 16 : 8,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: const BorderRadius.all(YxRadii.cover),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      _AlbumCover(coverId: album.coverId),
                      // 悬停：右下角浮出主色的播放按钮。
                      Positioned(
                        right: 10,
                        bottom: 10,
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 160),
                          opacity: _hovered ? 1 : 0,
                          child: Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              gradient: colors.primaryGradient,
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                    color:
                                        colors.primary.withValues(alpha: 0.35),
                                    blurRadius: 10),
                              ],
                            ),
                            child: const Icon(Icons.play_arrow,
                                size: 22, color: Colors.white),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    // 没专辑标签的散曲聚成一张空名专辑：和详情页一样叫
                    // 「未知专辑」，别留一行空白。
                    album.album.isEmpty ? context.tr('未知专辑') : album.album,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodyLarge
                        ?.copyWith(fontWeight: FontWeight.w500),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    context.tr('{artist} · {count} 首', {
                      'artist': album.albumArtist.isEmpty
                          ? context.tr('未知艺术家')
                          : album.albumArtist,
                      'count': album.trackCount,
                    }),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: colors.textSecondary),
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
    return coverImage(
      path,
      // 网格里一屏几十张，按格子大小解码，别按原图。
      cacheWidth: 440,
      errorBuilder: (_, __, ___) => const _CoverPlaceholder(),
    );
  }
}

class _CoverPlaceholder extends StatelessWidget {
  const _CoverPlaceholder();

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return Container(
      color: colors.fill,
      child: Icon(Icons.album_outlined, size: 56, color: colors.textTertiary),
    );
  }
}

class _NoAlbumsView extends StatelessWidget {
  const _NoAlbumsView();

  @override
  Widget build(BuildContext context) => _EmptyHint(text: context.tr('还没有专辑'));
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
