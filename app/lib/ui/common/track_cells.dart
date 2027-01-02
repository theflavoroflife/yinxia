// 歌曲行上的几个小件（§7.3 落地注，2026-12-02），歌曲页、播放栏、各曲目
// 列表共用：红心、行尾 ⋯ 菜单、右键菜单（2026-12-10）、「正在播放」的小
// 音柱。两个菜单的项是同一份（[trackMenuItems]），只是右键多「播放」和
// 「收藏」两头。多选时右键菜单对整份选中生效（2026-12-10，§7.2 落地注
// 「键盘和多选」）；行尾的 ⋯ 和红心永远只管自己这一行。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/models/library.dart';
import '../../core/models/track.dart';
import '../../features/library/data/library_repository.dart'
    show absoluteTrackPath;
import '../../features/library/providers.dart';
import '../../features/playlist/providers.dart';
import '../../features/sources/cached_ids.dart' show cachedTrackIdsProvider;
import '../playlist/add_to_playlist_dialog.dart';
import '../theme/theme.dart';
import 'track_cache_actions.dart';
import 'track_file_actions.dart';

/// 这首曲子的来源：来源名、在不在远程音乐源上、有没有缓存到本机。宽布局
/// 标题下的小字（[trackSourceCaption]）、窄屏曲目行的来源标签（track_table.dart）
/// 和两个菜单（[trackLocation]）都从这里取。[watch] 为 true 用在 build 里
/// （跟着变），否则用 read（点下去那一刻才算）。
({String name, bool remote, bool cached}) trackSource(
  WidgetRef ref,
  Track track, {
  required bool watch,
}) {
  final roots =
      (watch ? ref.watch(libraryRootsProvider) : ref.read(libraryRootsProvider))
          .valueOrNull;
  final root = roots?.where((root) => root.id == track.rootId).firstOrNull;
  if (root == null) return (name: '', remote: false, cached: false);
  final cachedIds = (watch
          ? ref.watch(cachedTrackIdsProvider)
          : ref.read(cachedTrackIdsProvider))
      .valueOrNull;
  return (
    name: switch (root.kind) {
      'local' => yxTr('本机'),
      'gdrive' => 'Google Drive',
      'webdav' => 'WebDAV',
      'synology' => yxTr('群晖 NAS'),
      'icloud' => 'iCloud Drive',
      'baidu' => yxTr('百度网盘'),
      _ => yxTr('远程音乐源'),
    },
    remote: root.isRemote,
    cached: cachedIds?.contains(track.id) ?? false,
  );
}

/// 曲目来源与离线状态分别显示。云端曲目缓存后仍标原来的来源。
String trackSourceCaption(WidgetRef ref, Track track) {
  final (:name, :remote, :cached) = trackSource(ref, track, watch: true);
  if (name.isEmpty) return '';
  return remote && cached ? yxTr('{name} · 已缓存', {'name': name}) : name;
}

/// 红心：点亮 = 收藏，再点取消。favorite.set 幂等，连点无害；这组 FFI 不发
/// 事件（features/playlist/providers.dart 文件头），改完手动失效。
class FavoriteButton extends ConsumerWidget {
  const FavoriteButton({
    super.key,
    required this.trackId,
    this.size = 16,
    this.tooltip = true,
  });

  final String trackId;
  final double size;

  /// 列表行里每行一个红心，几十个 tooltip 一晃而过太吵；列表里关掉，
  /// 播放栏那种孤零零的一个留着。
  final bool tooltip;

  static Future<void> toggle(WidgetRef ref, String trackId) async {
    final favored =
        ref.read(favoriteIdsProvider).valueOrNull?.contains(trackId) ?? false;
    await ref.read(playlistRepositoryProvider).setFavorite(trackId, !favored);
    ref.invalidate(favoriteIdsProvider);
    ref.invalidate(favoriteTracksProvider);
  }

  /// 多首一起收藏 / 取消收藏（多选时的右键菜单）。`favorite.set` 一次只收
  /// 一个曲目 id，一首一首设；改完统一失效一次。
  static Future<void> setMany(
      WidgetRef ref, Iterable<String> trackIds, bool value) async {
    final repo = ref.read(playlistRepositoryProvider);
    for (final id in trackIds) {
      await repo.setFavorite(id, value);
    }
    ref.invalidate(favoriteIdsProvider);
    ref.invalidate(favoriteTracksProvider);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final favored =
        ref.watch(favoriteIdsProvider).valueOrNull?.contains(trackId) ?? false;
    final colors = YxColors.of(context);
    return IconButton(
      tooltip:
          tooltip ? (favored ? context.tr('取消收藏') : context.tr('收藏')) : null,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints.tightFor(width: 32, height: 32),
      iconSize: size,
      icon: favored
          ? Icon(Icons.favorite, color: colors.primary)
          : Icon(Icons.favorite_outline,
              color: favored ? colors.primary : null),
      onPressed: () => toggle(ref, trackId),
    );
  }
}

/// 这首在不在远程音乐源上、有没有缓存到本机：决定菜单里给「缓存到本机 /
/// 移除离线缓存」还是「编辑标签… / 转换格式…」。行尾 ⋯ 在 build 里取
/// （[watch] 为 true，变了跟着重建）；右键菜单是点下去那一刻才算，用 read。
({bool remote, bool cached}) trackLocation(
  WidgetRef ref,
  Track track, {
  required bool watch,
}) {
  // 只取两个字段时不能按形状解构（三字段的记录对不上两字段的模式），整个
  // 接下来再挑。
  final source = trackSource(ref, track, watch: watch);
  return (remote: source.remote, cached: source.cached);
}

/// 行尾 ⋯ 和右键菜单共用的菜单项：「加入歌单」（M4）、「缓存到本机 /
/// 移除离线缓存」、「编辑标签…」（FR-1.9）、「转换格式…」（M6，§6.6 的单
/// 文件入口）。右键菜单多两头：最上面「播放」、后面「收藏 / 取消收藏」
/// （[play] / [favorite]）；[extra] 是这一行特有的项（歌单详情的「从歌单
/// 移除」），隔一条线排在最后。这一首的来源（[remote] / [cached]）决定
/// 缓存那一对和「编辑标签…」出不出现；多选时看 [batchTrackMenuItems]。
List<PopupMenuEntry<String>> trackMenuItems({
  BuildContext? context,
  required bool remote,
  bool cached = false,
  bool favored = false,
  bool play = false,
  bool favorite = false,
  List<PopupMenuEntry<String>> extra = const [],
}) =>
    batchTrackMenuItems(
      context: context,
      canCache: remote && !cached,
      canUncache: remote && cached,
      canEditTags: !remote,
      favored: favored,
      play: play,
      favorite: favorite,
      extra: extra,
    );

/// 一首或多首的右键菜单。[canCache] / [canUncache] / [canEditTags]：这些歌
/// 里有没有「能缓存的 / 能移除缓存的 / 在本机上的」，有一首就列出这一项，
/// 点下去只对适用的那些生效（[runTrackMenuAction]）。「收藏」那一项的字看
/// [favored]：选中的全都收藏了才是「取消收藏」。
List<PopupMenuEntry<String>> batchTrackMenuItems({
  BuildContext? context,
  required bool canCache,
  required bool canUncache,
  required bool canEditTags,
  bool favored = false,
  bool play = false,
  bool favorite = false,
  List<PopupMenuEntry<String>> extra = const [],
}) {
  final l10n = context != null ? YxL10n.of(context) : YxL10n.current;
  return [
    if (play) PopupMenuItem(value: 'play', child: Text(l10n.tr('播放'))),
    if (play || favorite) const PopupMenuDivider(),
    if (favorite)
      PopupMenuItem(
          value: 'favorite',
          child: Text(favored ? l10n.tr('取消收藏') : l10n.tr('收藏'))),
    PopupMenuItem(value: 'playlist', child: Text(l10n.tr('加入歌单…'))),
    // 缓存那一对只在原生上有（网页上不做缓存，design.md §23.4）。
    if (trackCacheSupported && canCache)
      PopupMenuItem(value: 'cache', child: Text(l10n.tr('缓存到本机'))),
    if (trackCacheSupported && canUncache)
      PopupMenuItem(value: 'uncache', child: Text(l10n.tr('移除离线缓存'))),
    // 改标签、转换格式只在原生上有（网页上都不做，design.md §23.4）。
    if (tagEditSupported && canEditTags)
      PopupMenuItem(value: 'tags', child: Text(l10n.tr('编辑标签…'))),
    if (transcodeAvailable && canEditTags)
      PopupMenuItem(value: 'transcode', child: Text(l10n.tr('转换格式…'))),
    if (extra.isNotEmpty) ...[const PopupMenuDivider(), ...extra],
  ];
}

/// 右键菜单里这一行（或这批选中的行）特有的项被选中。
typedef TrackExtraMenuHandler = void Function(
    String action, List<Track> tracks);

/// 两个菜单里共用项的去处，对 [tracks]（一首或多首）一起做：「加入歌单…」
/// 把全部加进去；「缓存 / 移除离线缓存」只动远程音乐源上适用的那些，
/// 「编辑标签…」「转换格式…」只动本机上的那些。[action] 不是共用项
/// （`play` / `favorite` 和 [trackMenuItems] 的 `extra`）时什么都不做，
/// 由调用方处理。
Future<void> runTrackMenuAction(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks,
  String action,
) async {
  if (action == 'playlist') {
    await showAddToPlaylistDialog(
        context, ref, [for (final track in tracks) track.id]);
  } else if (action == 'cache' || action == 'uncache') {
    await cacheTracks(context, ref, tracks, remove: action == 'uncache');
  } else if (action == 'tags') {
    // FR-1.9：多首时是专辑级的那几个字段（专辑 / 艺术家 / 年份 / 风格），
    // 只改填的和现在不一样的项；文件和曲库一起改，改完核心发 library.changed。
    final local = _localTracks(ref, tracks);
    if (local.isEmpty) return;
    await showTagEditDialog(context, ref, tracks: local);
  } else if (action == 'transcode') {
    // Track.path 是相对 root 的：转码要绝对路径，得对回 root 拼接。
    final local = _localTracks(ref, tracks);
    if (local.isEmpty) return;
    final roots =
        ref.read(libraryRootsProvider).valueOrNull ?? const <LibraryRoot>[];
    await showTranscodeDialog(context,
        inputs: [for (final track in local) absoluteTrackPath(track, roots)],
        title: local.length == 1
            ? local.first.title
            : context.tr('{count} 首', {'count': local.length}));
  }
}

/// [tracks] 里在本机音乐目录上的那些（能改标签、能转码的）。
List<Track> _localTracks(WidgetRef ref, List<Track> tracks) => [
      for (final track in tracks)
        if (!trackLocation(ref, track, watch: false).remote) track,
    ];

/// 行尾 ⋯。项见 [trackMenuItems]。
class TrackRowMenu extends ConsumerWidget {
  const TrackRowMenu({super.key, required this.track});

  final Track track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (:remote, :cached) = trackLocation(ref, track, watch: true);
    return PopupMenuButton<String>(
      icon: const Icon(Icons.more_vert, size: 18),
      tooltip: context.tr('更多'),
      itemBuilder: (context) =>
          trackMenuItems(context: context, remote: remote, cached: cached),
      onSelected: (action) => runTrackMenuAction(context, ref, [track], action),
    );
  }
}

/// 右键菜单（桌面，§7.2 落地注「单击选中 / 双击播放 / 右键菜单」）：在
/// [position]（全局坐标）弹出，对 [tracks] 生效——右键点在没有选中的行上
/// 就是这一行，点在选中的行上就是整份选中（§7.2 落地注「键盘和多选」）。
/// 「播放」交给 [onPlay]（从右键点的那一行放起）；[extra] 里选中的连同
/// [tracks] 交给 [onExtra]；其余共用项走 [runTrackMenuAction]。
Future<void> showTrackContextMenu(
  BuildContext context,
  WidgetRef ref, {
  required List<Track> tracks,
  required Offset position,
  required VoidCallback onPlay,
  List<PopupMenuEntry<String>> extra = const [],
  TrackExtraMenuHandler? onExtra,
}) async {
  // showMenu 把菜单开在离 context 最近的 Navigator 那一层（它的
  // useRootNavigator 缺省是 false），位置按那一层的 overlay 算：手机上曲目
  // 行在内容区自己的 Navigator 里（app_shell.dart 的落地注「手机的二级
  // 页」），它的 overlay 比整窗小一圈、不从 (0,0) 开始，按「从 (0,0) 开始
  // 的整窗」算菜单位置就偏了。
  final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
  // 哪几项出现：这些歌里有一首适用就列出来，点下去只对适用的那些生效。
  var canCache = false, canUncache = false, canEditTags = false;
  for (final track in tracks) {
    final (:remote, :cached) = trackLocation(ref, track, watch: false);
    canCache = canCache || (remote && !cached);
    canUncache = canUncache || (remote && cached);
    canEditTags = canEditTags || !remote;
  }
  final favoredIds = ref.read(favoriteIdsProvider).valueOrNull;
  final allFavored =
      tracks.every((track) => favoredIds?.contains(track.id) ?? false);
  final action = await showMenu<String>(
    context: context,
    // 菜单的左上角贴着鼠标；靠边时 showMenu 自己往回收。
    position: RelativeRect.fromRect(
      Rect.fromPoints(position, position),
      overlay == null
          ? Rect.zero
          : overlay.localToGlobal(Offset.zero) & overlay.size,
    ),
    items: batchTrackMenuItems(
      context: context,
      canCache: canCache,
      canUncache: canUncache,
      canEditTags: canEditTags,
      favored: allFavored,
      play: true,
      favorite: true,
      extra: extra,
    ),
  );
  if (action == null || !context.mounted) return;
  switch (action) {
    case 'play':
      onPlay();
    case 'favorite':
      await FavoriteButton.setMany(
          ref, tracks.map((track) => track.id), !allFavored);
    default:
      if (extra.any(
          (item) => item is PopupMenuItem<String> && item.value == action)) {
        onExtra?.call(action, tracks);
      } else {
        await runTrackMenuAction(context, ref, tracks, action);
      }
  }
}

/// 「正在播放」的小音柱：三根高低不齐的竖条。不做动画——列表里挂一个
/// 永不停的 Ticker，用例里的 pumpAndSettle 就再也停不下来（§15.7）。
class PlayingBars extends StatelessWidget {
  const PlayingBars({super.key, this.size = 14, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: Size.square(size),
        painter: _BarsPainter(color ?? YxColors.of(context).primary),
      );
}

class _BarsPainter extends CustomPainter {
  const _BarsPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const heights = [0.45, 1.0, 0.7];
    final barWidth = size.width / 5;
    final paint = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < 3; i++) {
      final x = barWidth * (i * 2 + 0.5);
      final h = size.height * heights[i];
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, (size.height - h) / 2, barWidth, h),
          Radius.circular(barWidth / 2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_BarsPainter old) => old.color != color;
}
