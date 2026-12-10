// 歌单封面（§7.2 落地注「歌单封面」，2026-12-09）：歌单、「我喜欢的」的头部
// 不再画渐变块，而是把歌单里头几首的封面拼成一张——网易云的歌单头就是这样
// （新歌单的封面取自头几首歌的专辑封面）。
//
// 不生成合成图、不往数据目录里写文件：每一格直接画一张 160 档的缩略图
// （trackCoverPathProvider，和列表里的小封面同一个 provider、同一批文件），
// 歌单一改界面自己跟着变，也没有「缓存什么时候失效」的问题。以后要把它
// 导出成一张图（分享、交给系统的媒体通知）再在核心里加合成。
//
// 取哪几张：按歌单顺序看开头 kCollageScanLimit 首，去掉没有封面的，同一张
// 封面只取一次，最多 kCollageTiles 张。去重是为了整张歌单都来自同一张专辑时
// 不会画出四格一样的图。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../theme/theme.dart';
import 'track_cover.dart';

/// 拼图最多几格。
const int kCollageTiles = 4;

/// 为了凑齐几格，最多看歌单开头多少首。每首一次库查询，不把整张歌单查一遍。
const int kCollageScanLimit = 16;

/// 从一串封面路径（可以夹着 null = 这首没有封面）里挑出拼图用的几张：按
/// 出现顺序，同一张只取一次，最多 [kCollageTiles] 张。
List<String> pickCollageCovers(Iterable<String?> paths) {
  final picked = <String>[];
  for (final path in paths) {
    if (path == null || picked.contains(path)) continue;
    picked.add(path);
    if (picked.length == kCollageTiles) break;
  }
  return picked;
}

/// [tiles] 格（1–4）拼图在边长 [size] 的正方形里各占的位置：1 张铺满，2 张
/// 左右各半，3 张左边一张高的 + 右边上下两张，4 张四宫格。格子之间不留缝。
List<Rect> collageLayout(int tiles, double size) {
  final half = size / 2;
  switch (tiles) {
    case 1:
      return [Rect.fromLTWH(0, 0, size, size)];
    case 2:
      return [
        Rect.fromLTWH(0, 0, half, size),
        Rect.fromLTWH(half, 0, half, size),
      ];
    case 3:
      return [
        Rect.fromLTWH(0, 0, half, size),
        Rect.fromLTWH(half, 0, half, half),
        Rect.fromLTWH(half, half, half, half),
      ];
    default:
      return [
        Rect.fromLTWH(0, 0, half, half),
        Rect.fromLTWH(half, 0, half, half),
        Rect.fromLTWH(0, half, half, half),
        Rect.fromLTWH(half, half, half, half),
      ];
  }
}

/// 头部的占位封面：渐变块 + 图标（`TrackListHeader` 不给封面时画的、
/// `PlaylistCover` 一张封面都找不到时退回的，是同一个）。仅本机的歌单由调用方
/// 把 [icon] 换成小锁（角上不再叠一个）。
class CoverPlaceholder extends StatelessWidget {
  const CoverPlaceholder({super.key, required this.icon, this.size = 160});

  final IconData icon;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(gradient: YxColors.of(context).primaryGradient),
      // 160 的封面上图标是 64；歌单列表里 46 的小封面跟着缩。
      child: Icon(icon, size: size * .4, color: Colors.white),
    );
  }
}

/// 仅本机的歌单封面右下角的小锁（§19.14）。底下垫一块半透明的深色圆片：
/// 封面什么颜色都有，白图标直接压在浅色封面上看不清。160 的封面上圆片 28、
/// 离角 6；歌单列表里的小封面按比例缩，最小 18。
class PlaylistLockBadge extends StatelessWidget {
  const PlaylistLockBadge({super.key, required this.coverSize});

  final double coverSize;

  @override
  Widget build(BuildContext context) {
    final disc = (coverSize * 28 / 160).clamp(18.0, 28.0);
    return Positioned(
      right: disc * 6 / 28,
      bottom: disc * 6 / 28,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.45),
          shape: BoxShape.circle,
        ),
        child: SizedBox.square(
          dimension: disc,
          child: Icon(
            Icons.phonelink_lock_outlined,
            size: disc * 16 / 28,
            color: Colors.white,
          ),
        ),
      ),
    );
  }
}

/// 歌单封面：[trackIds] 按歌单顺序给曲目 id，取头几首的封面拼图；一张封面
/// 都没有（空歌单、里面的歌都没有封面）时退回渐变块 + [icon]。
class PlaylistCover extends ConsumerWidget {
  const PlaylistCover({
    super.key,
    required this.trackIds,
    required this.icon,
    this.size = 160,
    this.locked = false,
  });

  final List<String> trackIds;
  final IconData icon;
  final double size;

  /// 仅本机的歌单（§19.14）：封面右下角画一把小锁，接替原来画在渐变块上的
  /// 那把。
  final bool locked;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final paths = <String?>[];
    var loading = false;
    for (final id in trackIds.take(kCollageScanLimit)) {
      final cover = ref.watch(trackCoverPathProvider(id));
      loading = loading || cover.isLoading;
      paths.add(cover.valueOrNull);
    }
    final tiles = pickCollageCovers(paths);
    // 头几首还没查完先画占位，免得拼图先出两格、再跳成四格。
    if (loading || tiles.isEmpty) {
      return CoverPlaceholder(icon: icon, size: size);
    }
    return CoverCollage(paths: tiles, size: size, locked: locked);
  }
}

/// 把几张封面文件拼成一张（[paths] 1–4 个，顺序就是格子顺序）。
class CoverCollage extends StatelessWidget {
  const CoverCollage({
    super.key,
    required this.paths,
    this.size = 160,
    this.locked = false,
  });

  final List<String> paths;
  final double size;
  final bool locked;

  @override
  Widget build(BuildContext context) {
    final fill = YxColors.of(context).fill;
    final rects = collageLayout(paths.length, size);
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // 格子和格子之间要是露出一线，露出来的是这块底色，不是卡片的底色。
          ColoredBox(color: fill),
          for (var i = 0; i < paths.length; i++)
            Positioned.fromRect(
              rect: rects[i],
              child: Image.file(
                File(paths[i]),
                fit: BoxFit.cover,
                // 缩略图文件没了（封面缓存被清）就画底色，不画红屏。
                errorBuilder: (_, __, ___) => ColoredBox(color: fill),
              ),
            ),
          if (locked) PlaylistLockBadge(coverSize: size),
        ],
      ),
    );
  }
}
