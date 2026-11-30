// §7.2 的「发现」页：搜索框 + 风格标签 + 结果列表（§13.2 的 SourceTrack
// 渲染规则：许可必须展示、下载按钮按 canDownload 置灰）。
//
// 三个有意为之的缺口：
//   · 试听按钮是占位——流交给 media_kit 是 M3 的事，先把按钮摆出来灰着；
//   · 「查看来源」和许可徽标点开是系统浏览器（和转码对话框的「打开输出
//     目录」同一个 Process.run 套路）；
//   · 下载不弹窗：resolveDownload → enqueue → snackbar，进度都在下载页。
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../config/providers.dart';
import '../../core/models/download.dart';
import '../../features/discover/data/jamendo_source.dart';
import '../../features/discover/data/music_source.dart';
import '../../features/discover/providers.dart';
import '../../features/downloads/providers.dart';
import '../../platform/android_storage.dart';
import '../../playback/player_providers.dart';
import '../common/search_focus.dart';
import '../common/views.dart';
import '../theme/theme.dart';

class DiscoverPage extends ConsumerStatefulWidget {
  const DiscoverPage({super.key});

  @override
  ConsumerState<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends ConsumerState<DiscoverPage> {
  final _search = TextEditingController();
  Timer? _debounce;

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    // 防抖同歌曲页：用户还在打字时别每次按键都打一轮 HTTP。
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 300), () {
      ref.read(discoverQueryProvider.notifier).setSearch(value);
    });
  }

  @override
  Widget build(BuildContext context) {
    final source = ref.watch(musicSourceProvider);

    // clientId 没配：整块不展示（§6.4 的 unconfigured 决策），给一段怎么
    // 配的指引而不是等搜索报错。
    if (source is JamendoSource && !source.configured) {
      return const _UnconfiguredView();
    }

    final query = ref.watch(discoverQueryProvider);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          // Esc 清空 + 壳的 Ctrl+F 聚焦（ui/common/search_focus.dart），
          // 同歌曲页的搜索框。
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): () {
                _search.clear();
                _onSearchChanged('');
              },
            },
            child: TextField(
              controller: _search,
              focusNode: ref.watch(searchFocusProvider),
              onChanged: _onSearchChanged,
              decoration: const InputDecoration(
                prefixIcon: Icon(Icons.search, size: 20),
                hintText: '搜索开放曲库（Jamendo）',
              ),
            ),
          ),
        ),
        _TagChips(tag: query.tag, onSelected: (tag) {
          // 换标签 = 退出搜索：搜索框里的字也清掉，两边别各说各话。
          _search.clear();
          ref.read(discoverQueryProvider.notifier).setTag(tag);
        }),
        Expanded(child: _Body(query: query)),
      ],
    );
  }
}

/// 风格标签条（§7.2）。横向滚动，含「推荐」这一项（tag = null）。
class _TagChips extends StatelessWidget {
  const _TagChips({required this.tag, required this.onSelected});

  final String? tag;
  final ValueChanged<String?> onSelected;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 44,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        children: [
          _chip(context, null, '推荐'),
          for (final (value, label) in kDiscoverTags)
            _chip(context, value, label),
        ],
      ),
    );
  }

  Widget _chip(BuildContext context, String? value, String label) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(label),
        selected: tag == value,
        onSelected: (_) => onSelected(value),
        selectedColor: theme.colorScheme.primaryContainer,
        labelStyle: tag == value
            ? TextStyle(color: theme.colorScheme.onPrimaryContainer)
            : null,
      ),
    );
  }
}

/// 结果区三态。错误态给曲源错误码的降级文案（§6.4：network → 曲源暂不
/// 可用、quota → 今日额度用尽）——本地库功能不受影响这话不用说两遍，
/// 重试按钮够了。
class _Body extends ConsumerWidget {
  const _Body({required this.query});

  final DiscoverQueryState query;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (query.error != null) {
      return ErrorView(
        error: query.error!,
        onRetry: () => ref.read(discoverQueryProvider.notifier).refresh(),
      );
    }
    if (query.items.isEmpty && query.loading) return const LoadingView();
    if (query.items.isEmpty) {
      final theme = Theme.of(context);
      return Center(
        child: Text(
          query.query.isEmpty ? '这一版没有内容' : '没有匹配的曲目',
          style: theme.textTheme.bodyMedium
              ?.copyWith(color: YxColors.textSecondary),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 24),
      itemCount: query.items.length + (query.hasMore ? 1 : 0),
      itemBuilder: (context, i) {
        if (i >= query.items.length) {
          // 触底加载由这一行露头驱动，别等滚动监听。
          WidgetsBinding.instance.addPostFrameCallback((_) =>
              ref.read(discoverQueryProvider.notifier).loadMore());
          return const SizedBox(
            height: 48,
            child: Center(
              child: SizedBox(
                width: 18, height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          );
        }
        return _ResultRow(track: query.items[i]);
      },
    );
  }
}

/// 一条结果：封面缩略图 + 标题/艺术家/专辑 + 许可徽标 + 试听/下载。
class _ResultRow extends ConsumerWidget {
  const _ResultRow({required this.track});

  final SourceTrack track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    return ListTile(
      leading: _Cover(url: track.coverUrl),
      title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          if (track.artist.isNotEmpty) track.artist,
          if (track.album.isNotEmpty) track.album,
          formatDuration(track.durationMs),
          if (track.licenseShort != null) track.licenseShort!,
        ].join(' · '),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall
            ?.copyWith(color: YxColors.textSecondary),
      ),
      // 许可必须展示（FR-2.2），但一行的位置有限：徽标压缩到副标题里，
      // 行尾给「查看来源」（pageUrl）一个正式的出口。
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (track.pageUrl != null)
            IconButton(
              icon: const Icon(Icons.open_in_new, size: 18),
              tooltip: '查看来源',
              onPressed: () => _openUrl(track.pageUrl!),
            ),
          IconButton(
            icon: const Icon(Icons.play_arrow, size: 22),
            tooltip: '试听',
            // §6.4 试听：流地址直接交给播放器（playStream 不走队列/历史/
            // 断点——那是本地库的曲才有的待遇）。
            onPressed: () => unawaited(
                ref.read(playerServiceProvider).playStream(track.streamUrl)),
          ),
          track.canDownload
              ? IconButton(
                  icon: const Icon(Icons.download, size: 20),
                  tooltip: '下载',
                  onPressed: () => _download(context, ref),
                )
              : IconButton(
                  // §13.2：audiodownload_allowed=false 时置灰并说明仅可试听。
                  icon: Icon(Icons.download_outlined,
                      size: 20, color: theme.disabledColor),
                  tooltip: '该曲目不提供下载，仅可试听',
                  onPressed: null,
                ),
        ],
      ),
    );
  }

  Future<void> _download(BuildContext context, WidgetRef ref,
      {bool allowMetered = false}) async {
    final source = ref.read(musicSourceProvider);
    final config = ref.read(appConfigProvider);
    // §18.9 仅 Wi-Fi 下载：走移动数据时先拦一下，给个「仍要下载」——
    // 只管这一次，不去改设置。
    if (!allowMetered &&
        config.downloadWifiOnly &&
        await ref.read(meteredNetworkProvider)()) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: const Text('正在用移动数据，已设为仅 Wi-Fi 下载'),
        action: SnackBarAction(
          label: '仍要下载',
          onPressed: () => _download(context, ref, allowMetered: true),
        ),
      ));
      return;
    }
    final repo = ref.read(downloadRepositoryProvider);
    // 先把结局收成一句话再碰 context：await 之后 context 得重新过
    // mounted 检查，收口到一处比三个分支各查一遍清爽。
    String message;
    try {
      // 音质档位来自设置页「音质档位」（config.json §8.2 download.
      // qualityTier，设置页写、这里读；缺省/坏值由 parse 收成默认档）。
      final spec = await source
          .resolveDownload(track, QualityTier.parse(config.downloadQualityTier));
      await repo.enqueue(DownloadRequest(
        sourceId: track.sourceId,
        remoteId: track.remoteId,
        url: spec.url,
        format: spec.format,
        title: track.title,
        artist: track.artist,
        album: track.album,
        quality: spec.quality,
        // 许可与来源页必须跟着任务走（§6.5 sidecar 存档）。
        license: track.license,
        pageUrl: track.pageUrl,
        coverUrl: track.coverUrl,
      ));
      ref.invalidate(downloadsProvider);
      message = '已加入下载队列：${track.title}';
    } on SourceException catch (e) {
      message = sourceErrorText(e);
    } on Object catch (e) {
      message = '下载没成：$e';
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}

/// 曲源错误的降级文案（§6.4）。认不出的码原样带出——验收期把错误藏起来
/// 等于把 bug 藏起来（views.dart 的立场）。
String sourceErrorText(SourceException e) {
  switch (e.code) {
    case SourceException.network:
      return '曲源暂不可用，稍后再试';
    case SourceException.quota:
      return '今日额度用尽，明天再试';
    case SourceException.notDownloadable:
      return '该曲目不提供下载，仅可试听';
    case SourceException.unconfigured:
      return '曲源还没配置';
    default:
      return '$e';
  }
}

/// 点开系统浏览器。和 transcode_dialog 的「打开输出目录」同一个套路；
/// 退出码不检查（explorer 那条注释的原因在这里同样成立）。
Future<void> _openUrl(String url) async {
  if (Platform.isWindows) {
    // URL 里的 & 对 cmd 是控制符，包一层引号防拆。
    await Process.run('cmd', ['/c', 'start', '', '"$url"']);
  } else if (Platform.isLinux) {
    await Process.run('xdg-open', [url]);
  } else if (Platform.isMacOS) {
    await Process.run('open', [url]);
  }
}

class _Cover extends StatelessWidget {
  const _Cover({required this.url});

  final String? url;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget placeholder = Container(
      width: 48,
      height: 48,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: const BorderRadius.all(YxRadii.cover),
      ),
      child: Icon(Icons.music_note_outlined,
          size: 24, color: theme.colorScheme.onSurfaceVariant),
    );
    if (url == null || url!.isEmpty) return placeholder;
    return ClipRRect(
      borderRadius: const BorderRadius.all(YxRadii.cover),
      child: Image.network(
        url!,
        width: 48,
        height: 48,
        fit: BoxFit.cover,
        errorBuilder: (_, __, ___) => placeholder,
      ),
    );
  }
}

/// clientId 没配的指引（§6.4：发现页整块不展示）。文案给出解法而不是
/// 报错码：常规通路是设置页「在线曲源」卡片（M5 起支持）；
/// --dart-define 仍可用（开发者盖板，优先级在 config 之上）。
class _UnconfiguredView extends StatelessWidget {
  const _UnconfiguredView();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasEnvId =
        const String.fromEnvironment('YINXIA_JAMENDO_CLIENT_ID').isNotEmpty;
    final hint = hasEnvId
        ? '本地音乐库不受影响。'
        : '到「设置 → 在线曲源」里填一个免费的 Jamendo clientId 就能用了。'
            '本地音乐库不受影响。';
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.travel_explore_outlined,
                size: 72, color: theme.colorScheme.primary),
            const SizedBox(height: 16),
            Text('在线曲库还没配置', style: theme.textTheme.titleLarge),
            const SizedBox(height: 8),
            Text(
              '发现页从开放授权曲库（Jamendo）取内容，$hint',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodyMedium
                  ?.copyWith(color: YxColors.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}
