// §7.2 的「设置」页：音乐目录（增删 root + 启动扫描开关）、在线曲源
// （Jamendo clientId）、音质档位、转码（ffmpeg 路径）、日志导出（M7，
// diagnostics.dart）、关于（app.info）。主题/同步跟着各自的里程碑
// （P1/M8）进来，不留「正在开发」的占位行——死设置项比没有更糟。
//
// 注意：config.json 的 AppConfig 是**可变对象**，appConfigProvider 是值
// provider——改它不会触发任何重建。所以下面这几张卡都是 StatefulWidget：
// 改完 setState 自刷，持久化（save）顺带做掉。
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app_version.dart';
import '../../../config/providers.dart';
import '../../config/app_config.dart' show AppLocaleMode, AppThemeMode;
import '../../../core/core_client.dart';
import '../../../core/models/library.dart';
import '../../l10n/yx_l10n.dart';
import '../shell/section.dart' show applyLocaleMode;
import '../../features/backup/backup_repository.dart';
import '../../features/backup/providers.dart';
import '../../../features/discover/data/music_source.dart';
import '../../../features/discover/providers.dart';
import '../../features/downloads/providers.dart' show downloadSettingsProvider;
import '../../../features/library/providers.dart';
import '../../features/sources/offline_cache.dart' show OfflineCache;
import '../../../features/sources/providers.dart'
    show
        accountRepositoryProvider,
        activeOfflineCacheDirProvider,
        cachedTrackIdsProvider,
        offlineCacheProvider,
        offlineCacheStatsProvider,
        storageAccountsProvider,
        streamVariantCatalogProvider;
import '../../features/sources/stream_variant.dart' show StreamVariantStats;
import '../../features/sources/stream_variant_builder_io.dart'
    show
        StreamVariantBuildState,
        StreamVariantBuilder,
        streamVariantBuilderProvider;
import '../../features/transcode/ffmpeg_downloader_io.dart'
    show FfmpegDownloadPhase, FfmpegDownloadState, ffmpegDownloaderProvider;
import '../../../features/settings/providers.dart';
import '../../../features/webservice/web_access.dart' show webAccessSupported;
import '../shell/window_frame.dart' show syncWindowFrame, windowFrameProvider;
import '../../../platform/desktop_host.dart';
import '../../platform/yx_platform.dart';
import '../common/actions.dart';
import '../common/views.dart';
import '../../../platform/ios_files.dart' show iosMusicInFiles;
import '../theme/theme.dart';
import '../transcode/mflac_import_dialog.dart';
import '../transcode/transcode_dialog.dart' show transcodeAvailable;
import 'lyrics_settings_card.dart';
import 'playback_settings_card.dart';
import '../common/isolated_semantics.dart';
import 'sync_settings_card.dart';
import 'sources_page.dart';
import 'web_access_card.dart' show WebAccessCard;

/// 下载与缓存设置共用系统目录选择器，设置页用例可替换为固定路径。
final settingsDirectoryPickerProvider =
    Provider<Future<String?> Function(String?)>(
  (ref) => (initial) => getDirectoryPath(
      initialDirectory: initial, confirmButtonText: yxTr('使用此文件夹')),
);

/// 两个目录字符串指的是不是同一个目录，比这个键：解析符号链接、规整 `..`
/// 和结尾的分隔符，Windows 上再不分大小写。解析不了（目录还不存在）就按字面
/// 规整——还没创建的默认缓存目录也要能比较。
String _directoryKey(String path) {
  final directory = Directory(path).absolute;
  String resolved;
  try {
    resolved = directory.resolveSymbolicLinksSync();
  } on FileSystemException {
    resolved = directory.path;
  }
  final normalized = Directory(resolved)
      .uri
      .normalizePath()
      .toFilePath()
      .replaceFirst(RegExp(r'[/\\]+$'), '');
  return YxPlatform.isWindows ? normalized.toLowerCase() : normalized;
}

bool _showDirectoryConflict(BuildContext context, String download,
    String cacheParent, String? dataDir) {
  if (download.isEmpty) return false;

  final downloadKey = _directoryKey(download);
  final conflicts = cacheParent.isEmpty
      ? dataDir != null &&
          downloadKey == _directoryKey(OfflineCache.legacyDirectory(dataDir))
      : downloadKey == _directoryKey(cacheParent) ||
          downloadKey ==
              _directoryKey(OfflineCache.customDirectory(cacheParent));
  if (conflicts) {
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.tr('下载目录和离线缓存目录不能相同，请选择其他文件夹。'))));
  }
  return conflicts;
}

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key, this.showHeading = false});

  final bool showHeading;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  bool _showSources = false;

  @override
  Widget build(BuildContext context) {
    if (_showSources) {
      void back() => setState(() => _showSources = false);
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) back();
        },
        child: SourcesPage(onBack: back),
      );
    }
    final roots = ref.watch(libraryRootsProvider);
    final stats = ref.watch(libraryStatsProvider);
    final content = ListView(
      key: const PageStorageKey('settings-overview'),
      padding: const EdgeInsets.all(24),
      children: [
        _SectionTitle(context.tr('音乐目录')),
        Card(
          child: Column(
            children: [
              AsyncSectionView(
                async: roots,
                onRetry: () => ref.invalidate(libraryRootsProvider),
                data: (context) => Column(
                  children: [
                    for (final root
                        in roots.requireValue.where((root) => !root.isRemote))
                      _RootRow(root: root),
                    if (roots.requireValue.every((root) => root.isRemote))
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(
                            // iOS 是从「文件」App 导入（design.md §20.5）。
                            YxPlatform.isIOS
                                ? context.tr('还没有音乐。从「文件」App 导入一个文件夹，扫完就能听。')
                                : context.tr('还没有音乐目录。加一个，扫完就能听。'),
                            style: TextStyle(
                                color: YxColors.of(context).textSecondary)),
                      ),
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: OutlinedButton.icon(
                          // 加目录 + 开扫 + 错误 SnackBar：设置页和壳的
                          // Ctrl+O（§7.5）共用一套（ui/common/actions.dart）。
                          onPressed: () => addMusicFolder(context, ref),
                          icon: const Icon(Icons.create_new_folder_outlined),
                          label: Text(addMusicFolderLabel),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              const _ScanOnStartTile(),
              const Divider(height: 1),
              const _WatchFoldersTile(),
            ],
          ),
        ),
        const SizedBox(height: 24),
        Card(
          child: ListTile(
            leading: const Icon(Icons.cloud_outlined),
            title: Text(context.tr('音乐源')),
            subtitle: Text(context.tr('管理 Google Drive、WebDAV 账号和远程文件夹')),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => setState(() => _showSources = true),
          ),
        ),
        const SizedBox(height: 24),
        // 外观与语言（§8.2 theme + locale）：提到靠前位置，手机端无需翻很久。
        _SectionTitle(context.tr('外观')),
        const Card(child: _AppearanceTile()),
        const SizedBox(height: 24),
        _SectionTitle(context.tr('在线曲源')),
        const _SourceCard(),
        const SizedBox(height: 24),
        _SectionTitle(context.tr('音质档位')),
        const _QualityTierCard(),
        const SizedBox(height: 24),
        if (YxPlatform.isWindows) ...[
          _SectionTitle(context.tr('下载目录')),
          const Card(child: _DownloadDirectoryTile()),
          const SizedBox(height: 24),
        ],
        _SectionTitle(context.tr('离线缓存')),
        const _OfflineCacheSettingsCard(),
        const SizedBox(height: 24),
        // 仅 Wi-Fi 下载（§18.9）只在手机上有意义：桌面没有计费网络这回事。
        if (YxPlatform.isAndroid || YxPlatform.isIOS) ...[
          _SectionTitle(context.tr('下载')),
          const Card(child: _WifiOnlyTile()),
          const SizedBox(height: 24),
        ],
        // 转码只在 PC（FR-3.11）；托盘只有桌面有。手机上整节不出。
        if (transcodeAvailable) ...[
          _SectionTitle(context.tr('转码')),
          const _TranscodeCard(),
          const SizedBox(height: 24),
        ],
        if (!YxPlatform.isAndroid && !YxPlatform.isIOS) ...[
          _SectionTitle(context.tr('桌面')),
          const _DesktopCard(),
          const SizedBox(height: 24),
        ],
        // 网页访问（design.md §23.5）：电脑上开一个局域网里的网页服务，手机浏览器
        // 配对之后能在上面浏览和播放。只有 Windows 有。
        if (webAccessSupported) ...[
          _SectionTitle(context.tr('网页访问')),
          const WebAccessCard(),
          const SizedBox(height: 24),
        ],
        // 多端同步（§6.7 / §19.14）：网盘投递箱或局域网里的 yinxiad。
        _SectionTitle(context.tr('同步')),
        SyncSettingsCard(
          onOpenSources: () => setState(() => _showSources = true),
        ),
        const SizedBox(height: 24),
        // 播放（FR-5.7 无缝播放 / FR-5.8 均衡器）。
        _SectionTitle(context.tr('播放')),
        const PlaybackSettingsCard(),
        const SizedBox(height: 24),
        // 歌词（design.md §6.2「在线歌词」）：本地没有带时间轴的歌词时去网上找。
        _SectionTitle(context.tr('歌词')),
        const LyricsSettingsCard(),
        const SizedBox(height: 24),
        // 备份 / 恢复（FR-6.5）。
        _SectionTitle(context.tr('备份与恢复')),
        const _BackupCard(),
        const SizedBox(height: 24),
        _SectionTitle(context.tr('日志')),
        const _LogCard(),
        const SizedBox(height: 24),
        _SectionTitle(context.tr('曲库统计')),
        Card(
          child: stats.maybeWhen(
            data: (s) => Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                context.tr(
                  '{tracks} 首歌曲 · {albums} 张专辑 · {artists} 位艺术家 · 共 {duration} / {size}',
                  {
                    'tracks': s.tracks,
                    'albums': s.albums,
                    'artists': s.artists,
                    'duration': formatDuration(s.durationMs),
                    'size': formatSize(s.sizeBytes),
                  },
                ),
              ),
            ),
            orElse: () => Padding(
              padding: const EdgeInsets.all(16),
              child: Text('…',
                  style: TextStyle(color: YxColors.of(context).textSecondary)),
            ),
          ),
        ),
        const SizedBox(height: 24),
        _SectionTitle(context.tr('关于')),
        const _AboutCard(),
      ],
    );
    if (!widget.showHeading) return content;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 16, 20, 4),
          child: Text(context.tr('设置'),
              style: Theme.of(context).textTheme.titleLarge),
        ),
        Expanded(child: content),
      ],
    );
  }
}

class _DownloadDirectoryTile extends ConsumerStatefulWidget {
  const _DownloadDirectoryTile();

  @override
  ConsumerState<_DownloadDirectoryTile> createState() =>
      _DownloadDirectoryTileState();
}

class _DownloadDirectoryTileState
    extends ConsumerState<_DownloadDirectoryTile> {
  bool _busy = false;

  Future<void> _choose(String? current) async {
    final config = ref.read(appConfigProvider);
    setState(() => _busy = true);
    try {
      final chosen = await ref.read(settingsDirectoryPickerProvider)(current);
      if (chosen == null || !mounted) return;
      bool conflicts() => _showDirectoryConflict(
          context,
          chosen,
          config.offlineCacheDir,
          ref.read(appInfoProvider).valueOrNull?['dataDir'] as String?);
      if (conflicts()) return;
      final check = await Directory(chosen).createTemp('.yinxia-write-');
      await check.delete();
      if (!mounted) return;
      if (conflicts()) return;
      final previous = config.downloadDir;
      config.downloadDir = chosen;
      try {
        await config.save();
      } on Object {
        config.downloadDir = previous;
        rethrow;
      }
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('无法更改下载目录，请检查目录写入权限'))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(appConfigProvider);
    final active = ref.watch(downloadSettingsProvider).valueOrNull?.dir;
    final chosen = config.downloadDir.isEmpty ? null : config.downloadDir;
    final pending = chosen != null && chosen != active;
    return ListTile(
      title: Text(context.tr('普通下载的存放位置')),
      subtitle: Text([
        chosen ?? active ?? context.tr('使用默认下载目录'),
        pending ? context.tr('重启音匣后生效') : context.tr('下载的歌直接进曲库；云端歌曲的离线缓存另存'),
      ].join('\n')),
      trailing: TextButton(
        onPressed: _busy ? null : () => _choose(chosen ?? active),
        child: Text(context.tr('更改目录')),
      ),
    );
  }
}

class _OfflineCacheSettingsCard extends ConsumerStatefulWidget {
  const _OfflineCacheSettingsCard();

  @override
  ConsumerState<_OfflineCacheSettingsCard> createState() =>
      _OfflineCacheSettingsCardState();
}

class _OfflineCacheSettingsCardState
    extends ConsumerState<_OfflineCacheSettingsCard> {
  static const _gib = 1024 * 1024 * 1024;
  double? _draftGb;
  bool _changingDirectory = false;

  Future<void> _changeDirectory(String? initial, {bool reset = false}) async {
    final config = ref.read(appConfigProvider);
    setState(() => _changingDirectory = true);
    try {
      final chosen =
          reset ? '' : await ref.read(settingsDirectoryPickerProvider)(initial);
      if (chosen == null || !mounted || chosen == config.offlineCacheDir) {
        return;
      }
      bool conflicts() => _showDirectoryConflict(
          context,
          config.downloadDir.isNotEmpty
              ? config.downloadDir
              : ref.read(downloadSettingsProvider).valueOrNull?.dir ?? '',
          chosen,
          ref.read(appInfoProvider).valueOrNull?['dataDir'] as String?);
      if (conflicts()) return;
      if (chosen.isNotEmpty) {
        final cacheDir = await Directory(OfflineCache.customDirectory(chosen))
            .create(recursive: true);
        final probe = await cacheDir.createTemp('.yinxia-write-');
        await probe.delete();
      }
      if (!mounted) return;
      if (conflicts()) return;
      final previous = config.offlineCacheDir;
      config.offlineCacheDir = chosen;
      try {
        await config.save();
      } on Object {
        config.offlineCacheDir = previous;
        rethrow;
      }
    } on Object {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('无法更改离线缓存目录，请检查写入权限'))));
      }
    } finally {
      if (mounted) setState(() => _changingDirectory = false);
    }
  }

  Future<void> _save({double? maxGb, bool? autoCache}) async {
    final config = ref.read(appConfigProvider);
    if (maxGb != null) config.cacheMaxBytes = (maxGb * _gib).round();
    if (autoCache != null) config.cacheAutoOnPlay = autoCache;
    await config.save();
    if (!mounted) return;
    if (maxGb != null) {
      final cache = ref.read(offlineCacheProvider).valueOrNull;
      if (cache != null) {
        cache.maxBytes = config.cacheMaxBytes;
        await cache.trim();
      }
    }
    if (!mounted) return;
    ref.invalidate(offlineCacheStatsProvider);
    ref.invalidate(cachedTrackIdsProvider);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(appConfigProvider);
    final current = _draftGb ?? config.cacheMaxBytes / _gib;
    final cache = ref.watch(offlineCacheProvider);
    final activeParent = ref.watch(activeOfflineCacheDirProvider);
    final chosenParent = config.offlineCacheDir;
    final dataDir =
        ref.watch(appInfoProvider).valueOrNull?['dataDir'] as String?;
    final defaultPath =
        dataDir == null ? null : OfflineCache.legacyDirectory(dataDir);
    final activePath = cache.valueOrNull?.directoryPath ??
        (activeParent.isEmpty
            ? defaultPath
            : OfflineCache.customDirectory(activeParent));
    final nextPath = chosenParent.isEmpty
        ? defaultPath ?? context.tr('默认目录')
        : OfflineCache.customDirectory(chosenParent);
    return Card(
      child: Column(
        children: [
          ListTile(
            dense: true,
            title: Text(context.tr('离线缓存目录')),
            subtitle: SelectableText([
              activePath ?? context.tr('使用默认离线缓存目录'),
              if (cache.hasError) context.tr('当前缓存目录不可用'),
              if (chosenParent != activeParent) ...[
                context.tr('重启后使用 {path}', {'path': nextPath}),
                context.tr('已有缓存文件留在原目录。'),
              ],
            ].join('\n')),
            trailing: YxPlatform.isWindows
                ? Wrap(
                    children: [
                      if (chosenParent.isNotEmpty)
                        TextButton(
                          onPressed: _changingDirectory
                              ? null
                              : () => _changeDirectory(null, reset: true),
                          child: Text(context.tr('恢复默认')),
                        ),
                      TextButton(
                        onPressed: _changingDirectory
                            ? null
                            : () => _changeDirectory(chosenParent.isEmpty
                                ? activePath
                                : chosenParent),
                        child: Text(context.tr('更改目录')),
                      ),
                    ],
                  )
                : null,
          ),
          SwitchListTile(
            title: Text(context.tr('播放时自动缓存远程歌曲')),
            subtitle: Text(context.tr('边播边把同一条流写入缓存，不重复消耗流量；之后可离线秒播')),
            value: config.cacheAutoOnPlay,
            onChanged: (value) => _save(autoCache: value),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Row(
              children: [
                Expanded(child: Text(context.tr('缓存上限'))),
                Text('${current.toStringAsFixed(0)} GB'),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: IsolatedSemantics(
              child: Slider(
                min: 1,
                max: 32,
                divisions: 31,
                value: current.clamp(1, 32).toDouble(),
                onChanged: (value) => setState(() => _draftGb = value),
                onChangeEnd: (value) async {
                  await _save(maxGb: value);
                  if (mounted) setState(() => _draftGb = null);
                },
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(context.tr('超出上限时优先清理较久未使用且未钉住的缓存。')),
            ),
          ),
          const _CloudStreamVariantsSection(),
        ],
      ),
    );
  }
}

/// Google Drive 云端省流副本（AAC 192k）管理块：
/// 仅在已连接 Google Drive 账号时显示；PC 端可一键增量生成或清理，移动端只展示状态。
class _CloudStreamVariantsSection extends ConsumerStatefulWidget {
  const _CloudStreamVariantsSection();

  @override
  ConsumerState<_CloudStreamVariantsSection> createState() =>
      _CloudStreamVariantsSectionState();
}

class _CloudStreamVariantsSectionState
    extends ConsumerState<_CloudStreamVariantsSection> {
  StreamVariantStats? _stats;
  String? _statsAccountId;
  bool _loadingStats = false;
  bool _clearing = false;
  String? _localError;

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 MB';
    const gib = 1024 * 1024 * 1024;
    const mib = 1024 * 1024;
    if (bytes >= gib) return '${(bytes / gib).toStringAsFixed(2)} GB';
    return '${(bytes / mib).toStringAsFixed(1)} MB';
  }

  Future<void> _loadStats(String accountId, {bool forceRefresh = false}) async {
    if (_loadingStats) return;
    setState(() {
      _loadingStats = true;
      _statsAccountId = accountId;
      _localError = null;
    });
    try {
      final accounts = ref.read(accountRepositoryProvider);
      final provider = await accounts.providerFor(accountId);
      final builder = await ref.read(streamVariantBuilderProvider.future);
      final tracks = await builder.listDriveTracks(accountId);
      final stats = await ref
          .read(streamVariantCatalogProvider)
          .stats(accountId, provider, tracks, forceRefresh: forceRefresh);
      if (!mounted) return;
      setState(() => _stats = stats);
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _localError = '$e');
    } finally {
      if (mounted) setState(() => _loadingStats = false);
    }
  }

  Future<void> _startBuild(String accountId) async {
    setState(() => _localError = null);
    try {
      final builder = await ref.read(streamVariantBuilderProvider.future);
      if (builder.isRunning(accountId)) return;
      final summary = await builder.buildForAccount(accountId: accountId);
      if (!mounted) return;
      await _loadStats(accountId, forceRefresh: true);
      if (!mounted) return;
      final messenger = ScaffoldMessenger.of(context);
      if (summary.total == 0 && summary.pruned == 0) {
        messenger.showSnackBar(
          SnackBar(content: Text(context.tr('所有无损/高码率曲目都已生成省流副本'))),
        );
      } else if (summary.total == 0 && summary.pruned > 0) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              context.tr('已清理 {pruned} 个失效省流副本', {'pruned': summary.pruned}),
            ),
          ),
        );
      } else {
        final localSuffix = summary.localHits > 0
            ? context.tr('，其中 {n} 首本地零下载直转', {'n': summary.localHits})
            : '';
        final prunedSuffix = summary.pruned > 0
            ? context.tr('，清理失效 {pruned} 首', {'pruned': summary.pruned})
            : '';
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              context.tr(
                '省流副本完成：新增 {done} 首，失败 {failed} 首{local}{pruned}（预计每次播放可省 {saved}）',
                {
                  'done': summary.completed,
                  'failed': summary.failed,
                  'local': localSuffix,
                  'pruned': prunedSuffix,
                  'saved': _formatBytes(summary.savedBytes),
                },
              ),
            ),
          ),
        );
      }
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _localError = '$e');
    }
  }

  Future<void> _pruneOrphans(String accountId) async {
    if (_clearing) return;
    setState(() {
      _clearing = true;
      _localError = null;
    });
    try {
      final builder = await ref.read(streamVariantBuilderProvider.future);
      if (builder.isRunning(accountId)) return;
      final res = await builder.pruneOrphansForAccount(accountId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            res.deleted == 0
                ? context.tr('没有需要清理的失效省流副本')
                : context.tr(
                    '已清理 {count} 个失效省流副本，释放 {bytes}',
                    {
                      'count': res.deleted,
                      'bytes': _formatBytes(res.freedBytes),
                    },
                  ),
          ),
        ),
      );
      await _loadStats(accountId, forceRefresh: true);
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _localError = '$e');
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  Future<void> _clearAll(String accountId) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(ctx.tr('清理云端省流副本？')),
        content: Text(
          ctx.tr('这会删除 Google Drive 应用数据目录里生成的 AAC 省流副本，不会影响你的原始无损音乐文件。'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(ctx.tr('取消')),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(ctx.tr('清理')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _clearing = true;
      _localError = null;
    });
    try {
      final provider =
          await ref.read(accountRepositoryProvider).providerFor(accountId);
      final removed = await ref
          .read(streamVariantCatalogProvider)
          .clearAll(accountId, provider);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.tr('已清理 {count} 个云端省流副本', {'count': removed})),
        ),
      );
      await _loadStats(accountId, forceRefresh: true);
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _localError = '$e');
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final accountsAsync = ref.watch(storageAccountsProvider);
    final gdriveAccount =
        accountsAsync.valueOrNull?.where((a) => a.kind == 'gdrive').firstOrNull;
    if (gdriveAccount == null) return const SizedBox.shrink();

    final accountId = gdriveAccount.id;
    final builder = ref.watch(streamVariantBuilderProvider).valueOrNull;
    if (builder == null) {
      return _buildBody(
        context,
        accountId: accountId,
        builder: null,
        buildState: const StreamVariantBuildState(),
      );
    }
    return ValueListenableBuilder<Map<String, StreamVariantBuildState>>(
      valueListenable: builder.states,
      builder: (context, map, _) => _buildBody(
        context,
        accountId: accountId,
        builder: builder,
        buildState: map[accountId] ?? const StreamVariantBuildState(),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context, {
    required String accountId,
    required StreamVariantBuilder? builder,
    required StreamVariantBuildState buildState,
  }) {
    final config = ref.watch(appConfigProvider);
    final dataDir =
        ref.watch(appInfoProvider).valueOrNull?['dataDir'] as String?;
    final colors = YxColors.of(context);
    final stats = _statsAccountId == accountId ? _stats : null;
    final building = buildState.running;
    final cancelling = buildState.cancelling;
    final progress = buildState.progress;
    final errorText = _localError ?? buildState.error;
    final mobileTranscode = YxPlatform.isAndroid || YxPlatform.isIOS;
    final canBuild = transcodeAvailable || mobileTranscode;
    final ffmpegFound = !YxPlatform.isWindows ||
        StreamVariantBuilder.findFfmpegExecutable(
              configuredPath: config.transcodeFfmpeg,
              dataDir: dataDir,
            ) !=
            null;
    final ffmpegDownloader =
        YxPlatform.isWindows ? ref.watch(ffmpegDownloaderProvider) : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Divider(height: 1),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      context.tr('Google Drive 云端省流副本（AAC 192k）'),
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  TextButton(
                    onPressed: _loadingStats || building
                        ? null
                        : () => _loadStats(accountId, forceRefresh: true),
                    child: Text(
                      _loadingStats
                          ? context.tr('检查中…')
                          : (stats == null
                              ? context.tr('查看状态')
                              : context.tr('刷新')),
                    ),
                  ),
                ],
              ),
              Text(
                transcodeAvailable
                    ? context.tr(
                        '将云端无损 FLAC 增量转码为 192k AAC 存入隐藏应用目录，手机流量或网页省流播放可省约 80%–85% 流量；不产生重复曲目。',
                      )
                    : context.tr(
                        '手机端使用系统自带编码器（不增加安装包体积），连接 Wi-Fi 后即可增量生成 192k AAC 省流副本；整库大量歌曲仍建议在电脑端一键处理。',
                      ),
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: colors.textSecondary),
              ),
              if (stats != null) ...[
                const SizedBox(height: 8),
                Text(
                  context.tr(
                    '已生成 {built} / {eligible} 首高码率曲目 · 占用云端 {bytes}',
                    {
                      'built': stats.builtCount,
                      'eligible': stats.eligibleCount,
                      'bytes': _formatBytes(stats.builtBytes),
                    },
                  ),
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.textPrimary),
                ),
                if (stats.orphanCount > 0) ...[
                  const SizedBox(height: 2),
                  Text(
                    context.tr(
                      '检测到 {count} 个原曲已删除的失效副本（占 {bytes}），生成或点「清理失效副本」可释放空间。',
                      {
                        'count': stats.orphanCount,
                        'bytes': _formatBytes(stats.orphanBytes),
                      },
                    ),
                    style: Theme.of(context)
                        .textTheme
                        .bodySmall
                        ?.copyWith(color: colors.warning),
                  ),
                ],
              ],
              if (building) ...[
                const SizedBox(height: 10),
                LinearProgressIndicator(
                  value: (progress != null && progress.total > 0)
                      ? (progress.completed + progress.failed) / progress.total
                      : null,
                ),
                const SizedBox(height: 6),
                Text(
                  progress == null || progress.currentTitle.isEmpty
                      ? context.tr('正在扫描待生成曲目…')
                      : context.tr(
                          '正在转码并上传 ({done}/{total}，成功 {ok}，失败 {fail})：{title}',
                          {
                            'done': progress.completed + progress.failed,
                            'total': progress.total,
                            'ok': progress.completed,
                            'fail': progress.failed,
                            'title': progress.currentTitle,
                          },
                        ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.textSecondary),
                ),
              ],
              if (errorText != null && errorText.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  errorText,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.danger),
                ),
              ],
              if (ffmpegDownloader != null)
                ValueListenableBuilder<FfmpegDownloadState>(
                  valueListenable: ffmpegDownloader.state,
                  builder: (context, dlState, _) {
                    if (ffmpegFound && !dlState.busy) {
                      return const SizedBox.shrink();
                    }
                    return Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: _FfmpegDownloadStrip(
                        onInstalled: (_) {
                          if (mounted) {
                            setState(() => _localError = null);
                          }
                        },
                      ),
                    );
                  },
                ),
              if (transcodeAvailable) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            context.tr('本地同步原目录（可选，零下载极速直转）'),
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                          const SizedBox(height: 2),
                          Text(
                            config.cacheStreamVariantLocalDir.isEmpty
                                ? context.tr(
                                    '若电脑硬盘已有 Google Drive 同步的音乐文件夹，选上它即可直接读本地无损转码，不产生曲库重复且免去云端下载。',
                                  )
                                : config.cacheStreamVariantLocalDir,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context)
                                .textTheme
                                .bodySmall
                                ?.copyWith(color: colors.textSecondary),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (config.cacheStreamVariantLocalDir.isNotEmpty)
                      TextButton(
                        onPressed: building
                            ? null
                            : () async {
                                config.cacheStreamVariantLocalDir = '';
                                await config.save();
                                if (mounted) setState(() {});
                              },
                        child: Text(context.tr('清除')),
                      ),
                    OutlinedButton(
                      onPressed: building
                          ? null
                          : () async {
                              final picker =
                                  ref.read(settingsDirectoryPickerProvider);
                              final picked = await picker(
                                config.cacheStreamVariantLocalDir.isEmpty
                                    ? null
                                    : config.cacheStreamVariantLocalDir,
                              );
                              if (picked == null || picked.isEmpty) return;
                              config.cacheStreamVariantLocalDir = picked;
                              await config.save();
                              if (mounted) setState(() {});
                            },
                      child: Text(
                        config.cacheStreamVariantLocalDir.isEmpty
                            ? context.tr('选择目录')
                            : context.tr('更换'),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  title: Text(context.tr('扫描网盘后自动增量生成并清理失效副本')),
                  subtitle: Text(
                    context.tr('开启后，每次扫描 Google Drive 结束会在后台自动转码新歌并删除失效副本'),
                  ),
                  value: config.cacheAutoBuildStreamVariants,
                  onChanged: (v) async {
                    config.cacheAutoBuildStreamVariants = v;
                    await config.save();
                    if (mounted) setState(() {});
                  },
                ),
              ],
              if (canBuild) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    if (!building)
                      FilledButton.tonalIcon(
                        onPressed:
                            _clearing ? null : () => _startBuild(accountId),
                        icon: const Icon(Icons.compress_rounded, size: 18),
                        label: Text(
                          stats != null && stats.pendingCount > 0
                              ? context.tr(
                                  '增量生成剩余 {n} 首',
                                  {'n': stats.pendingCount},
                                )
                              : context.tr('生成 / 补齐省流副本'),
                        ),
                      )
                    else
                      OutlinedButton(
                        onPressed: cancelling || builder == null
                            ? null
                            : () => builder.requestCancel(accountId),
                        child: Text(
                          cancelling ? context.tr('正在取消…') : context.tr('取消'),
                        ),
                      ),
                    if (!building && stats != null && stats.orphanCount > 0)
                      OutlinedButton(
                        onPressed:
                            _clearing ? null : () => _pruneOrphans(accountId),
                        child: Text(
                          context.tr(
                            '清理失效副本（{n}）',
                            {'n': stats.orphanCount},
                          ),
                        ),
                      ),
                    if (!building &&
                        (stats == null || stats.totalCloudFiles > 0))
                      TextButton(
                        onPressed:
                            _clearing ? null : () => _clearAll(accountId),
                        child: Text(
                          _clearing ? context.tr('清理中…') : context.tr('清空全部副本'),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// 启动扫描开关（§8.2 scanOnStart，缺省开）。写在「音乐目录」卡里——
/// 它说的就是扫描这些目录。
class _ScanOnStartTile extends ConsumerStatefulWidget {
  const _ScanOnStartTile();

  @override
  ConsumerState<_ScanOnStartTile> createState() => _ScanOnStartTileState();
}

class _ScanOnStartTileState extends ConsumerState<_ScanOnStartTile> {
  @override
  Widget build(BuildContext context) {
    final config = ref.watch(appConfigProvider);
    return SwitchListTile(
      value: config.scanOnStart,
      onChanged: (v) async {
        config.scanOnStart = v;
        await config.save();
        // AppConfig 可变但 provider 是值注入，改完自己刷。
        if (mounted) setState(() {});
      },
      title: Text(context.tr('启动时自动扫描')),
      subtitle: Text(context.tr('追平 App 关着期间外部动过的文件（按修改时间增量）')),
    );
  }
}

/// 监视文件夹（design.md §13.1，`watchFolders`）：文件增删改后等 2 秒自动
/// 增量扫那个根。桌面缺省开、移动端缺省关；改完 invalidate provider，旧表
/// 停、新表起，不用重启。
class _WatchFoldersTile extends ConsumerStatefulWidget {
  const _WatchFoldersTile();

  @override
  ConsumerState<_WatchFoldersTile> createState() => _WatchFoldersTileState();
}

class _WatchFoldersTileState extends ConsumerState<_WatchFoldersTile> {
  @override
  Widget build(BuildContext context) {
    final config = ref.watch(appConfigProvider);
    // 壳已经 watch 着它；这里再 watch 一次：设置页单独 pump 时（用例）它也要起来，
    // invalidate 之后也要能重算。
    ref.watch(folderWatcherProvider);
    return SwitchListTile(
      value: config.watchFoldersEffective,
      onChanged: (v) async {
        config.watchFolders = v;
        await config.save();
        ref.invalidate(folderWatcherProvider);
        if (mounted) setState(() {});
      },
      title: Text(context.tr('监视音乐文件夹')),
      subtitle: Text(context.tr('文件增删改后自动增量扫描（等 2 秒防抖）')),
    );
  }
}

/// 仅 Wi-Fi 下载（§8.2 download.wifiOnly，§18.9，缺省开）。拦的是计费
/// 网络——移动数据和大多数手机热点；拦下来时发现页给「仍要下载」。
class _WifiOnlyTile extends ConsumerStatefulWidget {
  const _WifiOnlyTile();

  @override
  ConsumerState<_WifiOnlyTile> createState() => _WifiOnlyTileState();
}

class _WifiOnlyTileState extends ConsumerState<_WifiOnlyTile> {
  @override
  Widget build(BuildContext context) {
    final config = ref.watch(appConfigProvider);
    return SwitchListTile(
      value: config.downloadWifiOnly,
      onChanged: (v) async {
        config.downloadWifiOnly = v;
        await config.save();
        if (!mounted) return;
        final cache = ref.read(offlineCacheProvider).valueOrNull;
        if (cache != null) cache.wifiOnly = v;
        if (mounted) setState(() {});
      },
      title: Text(context.tr('仅在 Wi-Fi 下下载')),
      subtitle: Text(context.tr('用移动数据或热点时先问一句，免得一首无损吃掉几十 MB 流量')),
    );
  }
}

/// 桌面行为（§7.6 托盘）：关窗缩到托盘。没有托盘（非 Windows）时整卡
/// 不出现——写了也没人消费的设置项比没有更糟。
class _DesktopCard extends ConsumerStatefulWidget {
  const _DesktopCard();

  @override
  ConsumerState<_DesktopCard> createState() => _DesktopCardState();
}

class _DesktopCardState extends ConsumerState<_DesktopCard> {
  @override
  Widget build(BuildContext context) {
    if (!ref.read(desktopHostProvider).supported) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(context.tr('当前平台没有系统托盘。'),
            style: TextStyle(color: YxColors.of(context).textSecondary)),
      );
    }
    final config = ref.watch(appConfigProvider);
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return Card(
      child: Column(
        children: [
          SwitchListTile(
            value: config.closeToTray,
            onChanged: (v) async {
              config.closeToTray = v;
              await config.save();
              if (mounted) setState(() {});
            },
            title: Text(context.tr('关闭窗口时最小化到托盘')),
            subtitle: Text(context.tr('关闭时继续播放；从托盘菜单或 Ctrl+Q 才真正退出')),
          ),
          // 自绘标题栏（design.md §7.1 落地注）：窗口没有系统标题栏，顶栏由
          // App 自己画。拖动、缩放、贴边分屏这些要是出了问题，关掉它就回到
          // 系统标题栏。
          SwitchListTile(
            value: config.desktopCustomTitleBar,
            onChanged: (v) async {
              config.desktopCustomTitleBar = v;
              await config.save();
              final on = await syncWindowFrame(ref);
              if (!mounted) return;
              ref.read(windowFrameProvider.notifier).state = on;
              setState(() {});
            },
            title: Text(context.tr('自绘标题栏')),
            subtitle: Text(
              context.tr('顶栏由音匣自己画：搜索框、主题、设置和窗口按钮在同一条上，按住空白处拖动窗口。关掉回到系统标题栏'),
              style: secondary,
            ),
          ),
        ],
      ),
    );
  }
}

/// 在线曲源（§7.2 的「曲源」）：各源开关 + 优先级（FR-2.7）+ Jamendo 的
/// clientId。改完顺手 invalidate 曲源 provider——发现页的 unconfigured
/// 视图和搜索控制器都挂在它下面。
class _SourceCard extends ConsumerStatefulWidget {
  const _SourceCard();

  @override
  ConsumerState<_SourceCard> createState() => _SourceCardState();
}

class _SourceCardState extends ConsumerState<_SourceCard> {
  late final TextEditingController _clientId =
      TextEditingController(text: ref.read(appConfigProvider).jamendoClientId);

  @override
  void dispose() {
    _clientId.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final config = ref.read(appConfigProvider);
    config.jamendoClientId = _clientId.text.trim();
    await config.save();
    ref.invalidate(jamendoClientIdProvider);
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(context.tr('已保存。发现页可以用曲源了。'))));
  }

  (String, String)? _sourceInfo(BuildContext context, String id) =>
      switch (id) {
        'jamendo' => ('Jamendo', context.tr('独立音乐人的 CC 授权曲库，需要 clientId')),
        'archive' => (
            'Internet Archive',
            context.tr('只取 CC 授权的音频，常有 FLAC；按专辑展示')
          ),
        _ => null,
      };

  Future<void> _toggle(String id, bool value) async {
    final config = ref.read(appConfigProvider);
    config.setSourceEnabled(id, value);
    await config.save();
    ref.invalidate(musicSourceProvider);
    if (mounted) setState(() {});
  }

  /// 上移一位（FR-2.7 优先级）。两个源用不着拖拽，一个箭头够了。
  Future<void> _moveUp(String id) async {
    final config = ref.read(appConfigProvider);
    final order = config.sourceOrder;
    final i = order.indexOf(id);
    if (i <= 0) return;
    order
      ..removeAt(i)
      ..insert(i - 1, id);
    config.sourceOrder = order;
    await config.save();
    ref.invalidate(musicSourceProvider);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(appConfigProvider);
    final order = config.sourceOrder;
    return Card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 开关 + 优先级（FR-2.7）：发现页按这个顺序轮流合并各源结果。
          for (var i = 0; i < order.length; i++)
            SwitchListTile(
              key: ValueKey('source-${order[i]}'),
              value: config.sourceEnabled(order[i]),
              onChanged: (v) => _toggle(order[i], v),
              title: Text(_sourceInfo(context, order[i])?.$1 ?? order[i]),
              subtitle: Text(_sourceInfo(context, order[i])?.$2 ?? ''),
              secondary: IconButton(
                icon: const Icon(Icons.arrow_upward, size: 18),
                tooltip: context.tr('提高优先级'),
                onPressed: i == 0 ? null : () => _moveUp(order[i]),
              ),
            ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Jamendo clientId',
                    style: Theme.of(context).textTheme.bodyMedium),
                const SizedBox(height: 4),
                Text(
                  context.tr('开放曲库的免费 key（jamendo.com/dev 注册就有）。不填就只用其他曲源。'),
                  style: TextStyle(color: YxColors.of(context).textSecondary),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _clientId,
                        decoration: const InputDecoration(
                          labelText: 'clientId',
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _save,
                      child: Text(context.tr('保存')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 音质档位（§7.2 / §4.4 三档）：发现页「下载」按钮按这里选的档位解析
/// 下载地址（discover_page 的 resolveDownload）。
class _QualityTierCard extends ConsumerStatefulWidget {
  const _QualityTierCard();

  @override
  ConsumerState<_QualityTierCard> createState() => _QualityTierCardState();
}

class _QualityTierCardState extends ConsumerState<_QualityTierCard> {
  (String, String) _tierLabel(BuildContext context, QualityTier tier) =>
      switch (tier) {
        QualityTier.losslessFirst => (
            context.tr('优先无损'),
            context.tr('FLAC 优先，没有无损的曲目退回有损'),
          ),
        QualityTier.compact => (
            context.tr('紧凑'),
            context.tr('有损小文件，省流量省磁盘'),
          ),
        QualityTier.auto => (
            context.tr('跟随曲源'),
            context.tr('曲源给哪档用哪档'),
          ),
      };

  @override
  Widget build(BuildContext context) {
    final config = ref.watch(appConfigProvider);
    final tier = QualityTier.parse(config.downloadQualityTier);
    // 3.50 起 RadioListTile 的 groupValue/onChanged 弃用，改用 RadioGroup
    // 祖先统一管组。
    return Card(
      child: RadioGroup<QualityTier>(
        groupValue: tier,
        onChanged: (v) async {
          if (v == null) return;
          config.downloadQualityTier = v.wireName;
          await config.save();
          if (mounted) setState(() {});
        },
        child: Column(
          children: [
            for (final t in QualityTier.values)
              RadioListTile<QualityTier>(
                value: t,
                title: Text(_tierLabel(context, t).$1),
                subtitle: Text(_tierLabel(context, t).$2),
                dense: true,
              ),
          ],
        ),
      ),
    );
  }
}

/// 转码（§7.2 的「转码参数」）和 Windows 的 MFLAC 导入。格式/质量的默认值走
/// 「转换格式…」对话框自己记住上次的选择（§8.2 transcode.format/
/// quality），不在设置页重复摆一份——两处入口只会打架。
class _TranscodeCard extends ConsumerStatefulWidget {
  const _TranscodeCard();

  @override
  ConsumerState<_TranscodeCard> createState() => _TranscodeCardState();
}

class _TranscodeCardState extends ConsumerState<_TranscodeCard> {
  late final TextEditingController _ffmpeg =
      TextEditingController(text: ref.read(appConfigProvider).transcodeFfmpeg);

  @override
  void dispose() {
    _ffmpeg.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final config = ref.read(appConfigProvider);
    config.transcodeFfmpeg = _ffmpeg.text.trim();
    await config.save();
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(context.tr('已保存'))));
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(context.tr('ffmpeg 位置'),
                style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              context.tr(
                  '转码（「转换格式…」）靠 ffmpeg。装了但不在 PATH 里、或想指定版本时填完整路径；留空 = 自动查找。'),
              style: TextStyle(color: YxColors.of(context).textSecondary),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _ffmpeg,
                    decoration: InputDecoration(
                      labelText: context.tr('ffmpeg.exe 完整路径'),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _save,
                  child: Text(context.tr('保存')),
                ),
              ],
            ),
            if (YxPlatform.isWindows) ...[
              const SizedBox(height: 12),
              _FfmpegDownloadStrip(
                onInstalled: (path) {
                  _ffmpeg.text = path;
                  if (mounted) setState(() {});
                },
              ),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => showMflacImportDialog(context),
                icon: const Icon(Icons.library_music_outlined),
                label: Text(context.tr('导入 MFLAC…')),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Windows 按需在线下载 FFmpeg 条：走音匣内置代理、校验 SHA-256、
/// 解压到便携目录或数据目录并自动写入 `config.transcodeFfmpeg` 立刻生效。
class _FfmpegDownloadStrip extends ConsumerWidget {
  const _FfmpegDownloadStrip({this.onInstalled});

  final ValueChanged<String>? onInstalled;

  String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final downloader = ref.watch(ffmpegDownloaderProvider);
    final colors = YxColors.of(context);
    return ValueListenableBuilder<FfmpegDownloadState>(
      valueListenable: downloader.state,
      builder: (context, s, _) {
        if (s.busy) {
          final status = switch (s.phase) {
            FfmpegDownloadPhase.downloading => s.totalBytes > 0
                ? context.tr(
                    '正在下载 FFmpeg（{got} / {total}）…',
                    {'got': _mb(s.receivedBytes), 'total': _mb(s.totalBytes)},
                  )
                : context.tr(
                    '正在下载 FFmpeg（已下载 {got}）…',
                    {'got': _mb(s.receivedBytes)},
                  ),
            FfmpegDownloadPhase.verifying => context.tr('正在校验 SHA-256…'),
            FfmpegDownloadPhase.extracting => context.tr('正在解压 ffmpeg.exe…'),
            _ => '',
          };
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              LinearProgressIndicator(value: s.progress),
              const SizedBox(height: 6),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      status,
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: colors.textSecondary),
                    ),
                  ),
                  TextButton(
                    onPressed: downloader.requestCancel,
                    child: Text(context.tr('取消')),
                  ),
                ],
              ),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: () async {
                    try {
                      final path = await downloader.downloadAndInstall();
                      final config = ref.read(appConfigProvider);
                      config.transcodeFfmpeg = path;
                      await config.save();
                      onInstalled?.call(path);
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              context.tr('FFmpeg 已就绪：{path}', {'path': path}),
                            ),
                          ),
                        );
                      }
                    } on Object {
                      // 错误文案已写入 downloader.state.error 并在下方展示。
                    }
                  },
                  icon: const Icon(Icons.download_rounded, size: 18),
                  label: Text(context.tr('一键在线下载 FFmpeg')),
                ),
                Text(
                  context.tr('约 114 MB，自动校验并配置，无需重启'),
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.textSecondary),
                ),
              ],
            ),
            if (s.phase == FfmpegDownloadPhase.failed &&
                s.error != null &&
                s.error!.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                s.error!,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: colors.danger),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// 「日志导出」（M7，§7.2/§7.4）：把 §8.1 的诊断文件（logs\ 的轮转日志 +
/// crash\ 的崩溃记录）拷到用户选的目录，排障时发回来。dataDir 从 app.info
/// 来——main 传给核心的就是这个值，logs\ / crash\ 都在它下面。
class _LogCard extends ConsumerWidget {
  const _LogCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final info = ref.watch(appInfoProvider);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: info.maybeWhen(
          data: (data) => _body(context, data['dataDir']?.toString() ?? ''),
          // 拿不到 dataDir（核心没起来 / 还在加载）：给按钮，禁用着。
          orElse: () => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(context.tr('运行日志与崩溃记录'),
                  style: Theme.of(context).textTheme.bodyMedium),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: null,
                icon: const Icon(Icons.save_alt_outlined),
                label: Text(context.tr('导出日志…')),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _body(BuildContext context, String dataDir) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(context.tr('运行日志与崩溃记录'),
            style: Theme.of(context).textTheme.bodyMedium),
        const SizedBox(height: 4),
        Text(
          context.tr('核心日志按大小轮转（最多 5×2MB），异常退出会留一份崩溃记录。遇到问题时导出发回来。'),
          style: TextStyle(color: YxColors.of(context).textSecondary),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          // 选目录 → exportLogs → SnackBar：和启动崩溃提示（§7.4）共用
          // exportDiagnostics（ui/common/actions.dart）。
          onPressed: dataDir.isEmpty
              ? null
              : () => exportDiagnostics(context, dataDir),
          icon: const Icon(Icons.save_alt_outlined),
          label: Text(context.tr('导出日志…')),
        ),
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 8),
        child: Text(text, style: Theme.of(context).textTheme.titleMedium),
      );
}

class _RootRow extends ConsumerWidget {
  const _RootRow({required this.root});

  final LibraryRoot root;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // 下载目录不在任何音乐目录之下时，核心自己把它登记成库根（FR-3.1，
    // design.md §18.8 落地注）。这一行标出来，并且不给「移除」：移掉了，下次
    // 下载 / 下次启动又会登记回来；想换位置去改「普通下载的存放位置」。
    final downloadDir = ref.watch(downloadSettingsProvider).valueOrNull?.dir;
    final isDownloadDir = downloadDir != null &&
        downloadDir.isNotEmpty &&
        _directoryKey(downloadDir) == _directoryKey(root.path);
    return ListTile(
      leading: Icon(isDownloadDir
          ? Icons.cloud_download_outlined
          : Icons.folder_outlined),
      title: Text(_rootLabel(root.path),
          maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        [
          if (isDownloadDir) context.tr('下载目录'),
          // iOS 上的目录都是从「文件」App 复制进来的（design.md §20.5）。
          if (YxPlatform.isIOS && !isDownloadDir)
            context.tr('导入的副本 · 在{location} 里', {'location': iosMusicInFiles}),
          if (!root.enabled) context.tr('已停用'),
          context.tr('{count} 首', {'count': root.trackCount}),
        ].join(' · '),
        style: TextStyle(color: YxColors.of(context).textSecondary),
      ),
      trailing: isDownloadDir
          ? null
          : IconButton(
              icon: const Icon(Icons.delete_outline),
              tooltip: context.tr('移除目录'),
              onPressed: () => _confirmRemove(context, ref),
            ),
    );
  }

  /// 这一行（和移除对话框）里目录怎么写。桌面 / Android 给完整路径；iOS 的
  /// 路径是 /var/mobile/Containers/Data/Application/<UUID>/Documents/Music/…，
  /// 又长、每次重装还变，只写 Documents 以下的那一段（Music/<文件夹>）——
  /// 和「文件」App 里看到的层级对得上。
  static String _rootLabel(String path) {
    if (!YxPlatform.isIOS) return path;
    const marker = '/Documents/';
    final at = path.indexOf(marker);
    return at < 0 ? path : path.substring(at + marker.length);
  }

  Future<void> _confirmRemove(BuildContext context, WidgetRef ref) async {
    // 两个选项都会让这个目录下的歌从本机曲库里消失（`tracks.root_id` 是
    // NOT NULL 外键，根一删曲目跟着删；硬盘上的文件不动），区别只在要不要
    // 同步给其他设备——核心 `library.removeRoot` 的 `deleteTracks`，design.md
    // §6.1 的补充说明。以前这里写的是「保留曲目：已入库的歌还在」，和实际
    // 行为对不上（2026-12-08 改）。
    final count = root.trackCount;
    final summary = count == 0
        ? context.tr('这个目录下没有已入库的歌，移除后不会再扫描它。')
        : YxPlatform.isIOS
            ? context.tr(
                '这个目录下的 {count} 首歌会从这台设备的曲库里移除，导入时复制进{location} 的文件不会被删除，不需要的话可以在「文件」App 里删掉。',
                {
                    'count': count,
                    'location': iosMusicInFiles
                  })
            : context.tr(
                '这个目录下的 {count} 首歌会从这台设备的曲库里移除，硬盘上的文件不会被删除。', {'count': count});
    final deleteTracks = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.tr('移除音乐目录')),
        content: Text(
          context.tr(
            '「{path}」\n\n{summary}\n\n仅本机移除：其他同步设备上的歌不受影响。\n所有设备移除：其他同步设备上，这个目录里的歌也一并移除。',
            {'path': _rootLabel(root.path), 'summary': summary},
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.tr('取消'))),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.tr('仅本机移除')),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: YxColors.of(context).danger,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.tr('所有设备移除')),
          ),
        ],
      ),
    );
    if (deleteTracks == null) return; // 取消。
    try {
      await ref
          .read(libraryRepositoryProvider)
          .removeRoot(root.id, deleteTracks: deleteTracks);
      // 主动刷新一次，防止事件延迟或丢失时这一行仍留在列表里可被重复点击。
      ref.invalidate(libraryRootsProvider);
      ref.invalidate(libraryStatsProvider);
    } on CoreException catch (e) {
      if (e.code == 'not_found') {
        // 核心里已经没有这条根目录（多半是已移除但界面尚未刷新），直接刷新列表收尾。
        ref.invalidate(libraryRootsProvider);
        ref.invalidate(libraryStatsProvider);
        return;
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('移除失败：{error}', {'error': e}))));
      }
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('移除失败：{error}', {'error': e}))));
      }
    }
  }
}

/// app.info 卡片。字段是核心实际返回的那四个（dispatch.cpp 的 handleAppInfo）。
class _AboutCard extends ConsumerWidget {
  const _AboutCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final info = ref.watch(appInfoProvider);
    final theme = Theme.of(context);
    return Card(
      child: info.when(
        loading: () => Padding(
          padding: const EdgeInsets.all(16),
          child: Text('…',
              style: TextStyle(color: YxColors.of(context).textSecondary)),
        ),
        error: (e, _) => Padding(
          padding: const EdgeInsets.all(16),
          child: Text(context.tr('app.info 失败：{error}', {'error': e}),
              style: TextStyle(color: theme.colorScheme.error)),
        ),
        data: (data) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (label, value) in [
                (
                  context.tr('应用'),
                  context.tr('音匣 {version}', {'version': appVersion})
                ),
                (context.tr('核心'), data['name']?.toString() ?? '—'),
                ('ABI', data['abiVersion']?.toString() ?? '—'),
                (context.tr('数据目录'), data['dataDir']?.toString() ?? '—'),
                (context.tr('数据库'), data['dbPath']?.toString() ?? '—'),
              ])
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 72,
                        child: Text(label, style: theme.textTheme.bodySmall),
                      ),
                      Expanded(
                        child: Text(value, style: theme.textTheme.bodySmall),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 「外观」（§8.2 theme + locale）：深色 / 浅色 / 跟随系统，以及多语言切换。
/// 改 StateProvider 让 MaterialApp 立刻重建，再写回 config.json。
class _AppearanceTile extends ConsumerWidget {
  const _AppearanceTile();

  Future<void> _pickLanguage(
    BuildContext context,
    WidgetRef ref,
    AppLocaleMode current,
  ) async {
    final picked = await showModalBottomSheet<AppLocaleMode>(
      context: context,
      showDragHandle: true,
      builder: (sheetContext) {
        final colors = YxColors.of(sheetContext);
        return SafeArea(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.65,
            ),
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.only(bottom: 12),
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
                  child: Text(
                    sheetContext.tr('语言'),
                    style: Theme.of(sheetContext).textTheme.titleMedium,
                  ),
                ),
                const Divider(height: 1),
                for (final m in AppLocaleMode.values)
                  ListTile(
                    title: Text(YxL10n.modeLabel(m, sheetContext)),
                    trailing: m == current
                        ? Icon(Icons.check_rounded, color: colors.primary)
                        : null,
                    onTap: () => Navigator.pop(sheetContext, m),
                  ),
              ],
            ),
          ),
        );
      },
    );
    if (picked != null && picked != current) {
      await applyLocaleMode(ref, picked);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(themeModeProvider);
    final localeMode = ref.watch(localeModeProvider);
    final colors = YxColors.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 16,
            runSpacing: 8,
            children: [
              Text(context.tr('主题')),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SegmentedButton<AppThemeMode>(
                  segments: [
                    ButtonSegment(
                        value: AppThemeMode.dark,
                        label: Text(context.tr('深色')),
                        icon: const Icon(Icons.dark_mode_outlined, size: 18)),
                    ButtonSegment(
                        value: AppThemeMode.light,
                        label: Text(context.tr('浅色')),
                        icon: const Icon(Icons.light_mode_outlined, size: 18)),
                    ButtonSegment(
                        value: AppThemeMode.system,
                        label: Text(context.tr('跟随系统'))),
                  ],
                  selected: {mode},
                  onSelectionChanged: (selection) async {
                    final next = selection.first;
                    ref.read(themeModeProvider.notifier).state = next;
                    final config = ref.read(appConfigProvider);
                    config.theme = next;
                    await config.save();
                  },
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        ListTile(
          leading: const Icon(Icons.language_outlined),
          title: Text(context.tr('语言')),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                YxL10n.modeLabel(localeMode, context),
                style: Theme.of(context)
                    .textTheme
                    .bodyMedium
                    ?.copyWith(color: colors.textSecondary),
              ),
              const SizedBox(width: 4),
              Icon(Icons.chevron_right_rounded, color: colors.textTertiary),
            ],
          ),
          onTap: () => _pickLanguage(context, ref, localeMode),
        ),
      ],
    );
  }
}

/// 均衡器预设（FR-5.8）：按 [kEqBands] 顺序的 dB。数值是各家播放器的通行
/// 取法，不是精确的录音学结论——用户会自己再拧。
/// 「备份与恢复」（FR-6.5，design.md §6.9）：把收藏 / 歌单 / 历史 / 进度导出成一个
/// JSON，或从 JSON 合并回来（不删现有数据）。文件路径走系统对话框
/// （backupFilesProvider，用例换成临时文件）。
class _BackupCard extends ConsumerWidget {
  const _BackupCard();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final messenger = ScaffoldMessenger.of(context);
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(context.tr('用户资料备份'),
                style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              context.tr(
                  '备份收藏、歌单、播放历史和进度（不含音乐文件本身）。恢复是合并：本机已有的不会被删，同一项两边都改过时以时间晚的为准。'),
              style: secondary,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.upload_file_outlined, size: 18),
                  label: Text(context.tr('导出备份…')),
                  onPressed: () async {
                    try {
                      final path = await ref
                          .read(backupRepositoryProvider)
                          .exportToFile();
                      if (path != null) {
                        messenger.showSnackBar(SnackBar(
                            content:
                                Text(yxTr('已备份到 {path}', {'path': path}))));
                      }
                    } on Object catch (e) {
                      messenger.showSnackBar(SnackBar(
                          content: Text(yxTr('导出失败：{error}', {'error': e}))));
                    }
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.restore_from_trash_outlined, size: 18),
                  label: Text(context.tr('从备份恢复…')),
                  onPressed: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: Text(dialogContext.tr('从备份恢复？')),
                        content: Text(dialogContext
                            .tr('把备份里的收藏、歌单、历史和进度合并进当前曲库。不会删除本机已有的任何东西。')),
                        actions: [
                          TextButton(
                              onPressed: () =>
                                  Navigator.pop(dialogContext, false),
                              child: Text(dialogContext.tr('取消'))),
                          FilledButton(
                              onPressed: () =>
                                  Navigator.pop(dialogContext, true),
                              child: Text(dialogContext.tr('选择文件…'))),
                        ],
                      ),
                    );
                    if (ok != true || !context.mounted) return;
                    try {
                      final report = await ref
                          .read(backupRepositoryProvider)
                          .importFromFile();
                      if (report != null) {
                        messenger.showSnackBar(
                            SnackBar(content: Text(report.summary())));
                      }
                    } on BackupFormatException catch (e) {
                      messenger
                          .showSnackBar(SnackBar(content: Text(e.message)));
                    } on CoreException catch (e) {
                      messenger.showSnackBar(SnackBar(
                          content: Text(yxTr(
                              '这不是音匣的备份（{error}）', {'error': e.message}))));
                    } on Object catch (e) {
                      messenger.showSnackBar(SnackBar(
                          content: Text(yxTr('恢复失败：{error}', {'error': e}))));
                    }
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
