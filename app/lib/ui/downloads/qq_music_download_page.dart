// 跨端内置 QQ 音乐搜索下载页（docs/mobile-downloader-design.md §4.5）：
// PC / Android / iOS 全端统一 Flutter 原生界面，彻底摆脱 Python + node.exe 黑框。
//  - 顶部：登录状态条 + 存储目标栏（本地 / Google Drive，支持浏览与新建文件夹）
//  - 搜索栏 + 音质芯片 + 自动降级 / 歌词 / 仅 Wi-Fi 上传开关
//  - 双 Tab：「搜索结果」（支持单曲点下与批量勾选）与「任务队列」（实时进度/重试/取消）
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../config/providers.dart';
import '../../features/downloads/download_destination.dart';
import '../../features/downloads/providers.dart' show downloadSettingsProvider;
import '../../features/downloads/qq_music_client.dart';
import '../../features/downloads/qq_music_download_queue.dart';
import '../../features/downloads/qq_music_providers.dart';
import '../../features/downloads/qq_music_sign.dart';
import '../../platform/yx_platform.dart';
import '../shell/window_frame.dart'
    show
        CaptionScope,
        ExcludeFromCaption,
        WindowButtons,
        captionRegionsProvider,
        qqDownloadCaptionRouteName,
        windowFrameProvider;
import '../theme/theme.dart';
import 'online_search_widgets.dart';
import 'qq_music_login_dialog.dart';
import 'target_folder_picker.dart';

class QqMusicDownloadPage extends ConsumerStatefulWidget {
  const QqMusicDownloadPage({super.key});

  @override
  ConsumerState<QqMusicDownloadPage> createState() =>
      _QqMusicDownloadPageState();
}

class _QqMusicDownloadPageState extends ConsumerState<QqMusicDownloadPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final _searchCtrl = TextEditingController();
  final _selectedMids = <String>{};

  List<QqSongResult> _results = const [];
  bool _searching = false;
  String? _searchError;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
  }

  @override
  void dispose() {
    _tabs.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  DownloadDestination _currentDestination() {
    final raw = ref.read(appConfigProvider).qqDownloadDestinationJson;
    return DownloadDestination.fromJson(raw);
  }

  Future<void> _pickDestination(String fallbackLocalDir) async {
    final picked = await showTargetFolderPicker(
      context,
      current: _currentDestination(),
      fallbackLocalDir: fallbackLocalDir,
    );
    if (picked == null) return;
    final cfg = ref.read(appConfigProvider);
    cfg.qqDownloadDestinationJson = picked.toJson();
    await cfg.save();
    if (mounted) setState(() {});
  }

  Future<void> _runSearch() async {
    final kw = _searchCtrl.text.trim();
    if (kw.isEmpty) return;
    setState(() {
      _searching = true;
      _searchError = null;
      _selectedMids.clear();
    });
    _tabs.animateTo(0);
    try {
      final cookie = await ref.read(qqMusicCookieProvider.future);
      final songs = await ref
          .read(qqMusicClientProvider)
          .searchSongs(kw, cookie: cookie, limit: 30);
      if (!mounted) return;
      setState(() {
        _results = songs;
        _searching = false;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _searching = false;
        _searchError = e.toString();
      });
    }
  }

  Future<void> _enqueueSongs(List<QqSongResult> songs) async {
    if (songs.isEmpty) return;
    final cookie = await ref.read(qqMusicCookieProvider.future);
    if (!hasQqLoginCredential(cookie)) {
      if (!mounted) return;
      final ok = await showQqMusicLoginDialog(context, ref);
      if (!ok || !mounted) return;
    }
    final cfg = ref.read(appConfigProvider);
    final added = ref.read(qqMusicDownloadQueueProvider).enqueue(
          songs,
          preferredQuality: QqAudioQuality.fromCode(cfg.qqDownloadQuality),
          destination: _currentDestination(),
          autoDowngrade: cfg.qqAutoDowngrade,
          downloadLyrics: cfg.qqDownloadLyrics,
          autoAddDriveSource: cfg.qqAutoAddDriveSource,
        );
    if (!mounted) return;
    setState(() => _selectedMids.clear());
    if (added > 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.tr('已加入 {n} 首到下载队列', {'n': added})),
        ),
      );
      _tabs.animateTo(1);
    }
  }

  static String _fmtDuration(int sec) {
    final m = sec ~/ 60;
    final s = sec % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }

  static String _fmtSize(int bytes) {
    if (bytes <= 0) return '';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final config = ref.watch(appConfigProvider);
    final cookie = ref.watch(qqMusicCookieProvider).valueOrNull ?? '';
    final loggedIn = hasQqLoginCredential(cookie);
    final queue = ref.watch(qqMusicDownloadQueueProvider);
    final fallbackDir =
        ref.watch(downloadSettingsProvider).valueOrNull?.dir ?? '';
    final dest = DownloadDestination.fromJson(config.qqDownloadDestinationJson);
    final quality = QqAudioQuality.fromCode(config.qqDownloadQuality);

    final customFrame = ref.watch(windowFrameProvider);
    final route = ModalRoute.of(context);
    final registerCaption =
        customFrame && route?.settings.name == qqDownloadCaptionRouteName;
    Widget controlsInCaption(Widget child) =>
        registerCaption && route?.animation != null
            ? ListenableBuilder(
                listenable: route!.animation!,
                child: child,
                builder: (context, child) => ExcludeFromCaption(
                  regions: ref.read(captionRegionsProvider),
                  scope: CaptionScope.qqDownload,
                  child: child!,
                ),
              )
            : child;

    final narrow = MediaQuery.of(context).size.width < 600;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: YxShell.topBarHeight,
        automaticallyImplyLeading: false,
        leading: Navigator.of(context).canPop()
            ? controlsInCaption(const BackButton())
            : null,
        title: Text(context.tr('搜索下载（QQ 音乐）')),
        actions: [
          if (narrow)
            controlsInCaption(
              IconButton(
                tooltip: context.tr('保存到：{path}', {
                  'path': dest.displayLabel(fallbackLocalDir: fallbackDir),
                }),
                onPressed: () => _pickDestination(fallbackDir),
                icon: Icon(
                  dest.isGoogleDrive
                      ? Icons.cloud_upload_outlined
                      : Icons.folder_outlined,
                  size: 20,
                  color: colors.primary,
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: controlsInCaption(
              ActionChip(
                avatar: Icon(
                  loggedIn
                      ? Icons.verified_user_outlined
                      : Icons.person_outline,
                  size: 16,
                  color: loggedIn ? colors.primary : colors.textSecondary,
                ),
                label: Text(
                  loggedIn ? context.tr('已登录') : context.tr('登录 QQ 音乐'),
                  style: TextStyle(
                    fontSize: 12,
                    color: loggedIn ? colors.primary : colors.textPrimary,
                  ),
                ),
                onPressed: () => showQqMusicLoginDialog(context, ref),
              ),
            ),
          ),
          if (registerCaption) controlsInCaption(const WindowButtons()),
        ],
      ),
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1080),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 宽屏保留纤细的存储目标选择条；窄屏收进顶栏文件夹图标，与「在线搜歌」一致。
              if (!narrow)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 14, 20, 0),
                  child: Material(
                    color: colors.fill,
                    borderRadius: BorderRadius.circular(10),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(10),
                      onTap: () => _pickDestination(fallbackDir),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 9),
                        child: Row(
                          children: [
                            Icon(
                              dest.isGoogleDrive
                                  ? Icons.cloud_upload_outlined
                                  : Icons.folder_outlined,
                              size: 18,
                              color: colors.primary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                context.tr('保存到：{path}', {
                                  'path': dest.displayLabel(
                                      fallbackLocalDir: fallbackDir),
                                }),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 13),
                              ),
                            ),
                            Text(
                              context.tr('更改'),
                              style: TextStyle(
                                color: colors.primary,
                                fontWeight: FontWeight.w500,
                                fontSize: 13,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              // 搜索框
              Padding(
                padding: EdgeInsets.fromLTRB(
                    narrow ? 16 : 20, narrow ? 10 : 12, narrow ? 16 : 20, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _searchCtrl,
                        textInputAction: TextInputAction.search,
                        onChanged: (_) => setState(() {}),
                        onSubmitted: (_) => _runSearch(),
                        decoration: InputDecoration(
                          hintText: context.tr('输入歌名、歌手或专辑搜索…'),
                          prefixIcon: const Icon(Icons.search, size: 20),
                          suffixIcon: _searchCtrl.text.isEmpty
                              ? null
                              : IconButton(
                                  icon:
                                      const Icon(Icons.close_rounded, size: 18),
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    setState(() {});
                                  },
                                ),
                          isDense: true,
                          filled: true,
                          fillColor: colors.card,
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: colors.divider),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                            borderSide: BorderSide(color: colors.divider),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(76, 42),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      onPressed: _searching ? null : _runSearch,
                      child: Text(context.tr('搜索')),
                    ),
                  ],
                ),
              ),
              // 音质档位（Apple HIG SegmentedButton，宽松清晰不拥挤）
              Padding(
                padding: EdgeInsets.symmetric(horizontal: narrow ? 16 : 20),
                child: SizedBox(
                  width: double.infinity,
                  child: SegmentedButton<QqAudioQuality>(
                    showSelectedIcon: false,
                    style: const ButtonStyle(
                      visualDensity: VisualDensity.compact,
                      tapTargetSize: MaterialTapTargetSize.padded,
                    ),
                    segments: [
                      ButtonSegment(
                        value: QqAudioQuality.flac,
                        label: Text(
                          context.tr('无损 FLAC'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      ButtonSegment(
                        value: QqAudioQuality.mp3320,
                        label: Text(
                          context.tr('高品 320k MP3'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      ButtonSegment(
                        value: QqAudioQuality.m4a128,
                        label: Text(
                          context.tr('标准 128k M4A'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                    selected: {quality},
                    onSelectionChanged: (sel) async {
                      config.qqDownloadQuality = sel.first.code;
                      await config.save();
                      if (mounted) setState(() {});
                    },
                  ),
                ),
              ),
              const SizedBox(height: 8),
              // 下载选项（单行横向滚动，保持视觉整洁）
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: EdgeInsets.symmetric(horizontal: narrow ? 16 : 20),
                child: Row(
                  children: [
                    FilterChip(
                      label: Text(context.tr('自动降级')),
                      selected: config.qqAutoDowngrade,
                      visualDensity: VisualDensity.compact,
                      onSelected: (v) async {
                        config.qqAutoDowngrade = v;
                        await config.save();
                        if (mounted) setState(() {});
                      },
                    ),
                    const SizedBox(width: 8),
                    FilterChip(
                      label: Text(context.tr('歌词')),
                      selected: config.qqDownloadLyrics,
                      visualDensity: VisualDensity.compact,
                      onSelected: (v) async {
                        config.qqDownloadLyrics = v;
                        await config.save();
                        if (mounted) setState(() {});
                      },
                    ),
                    if (YxPlatform.isAndroid || YxPlatform.isIOS) ...[
                      const SizedBox(width: 8),
                      FilterChip(
                        label: Text(context.tr('仅 Wi-Fi 上传')),
                        selected: config.qqWifiOnlyUpload,
                        visualDensity: VisualDensity.compact,
                        onSelected: (v) async {
                          config.qqWifiOnlyUpload = v;
                          await config.save();
                          if (mounted) setState(() {});
                        },
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 8),
              TabBar(
                controller: _tabs,
                tabs: [
                  Tab(text: context.tr('搜索结果（{n}）', {'n': _results.length})),
                  Tab(
                    text: queue.activeCount > 0
                        ? context.tr('任务队列（{n} 进行中）', {'n': queue.activeCount})
                        : context.tr('任务队列（{n}）', {'n': queue.tasks.length}),
                  ),
                ],
              ),
              const Divider(height: 1),
              Expanded(
                child: TabBarView(
                  controller: _tabs,
                  children: [
                    _buildSearchTab(colors, quality),
                    _buildQueueTab(colors, queue),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      bottomNavigationBar: _selectedMids.isEmpty
          ? null
          : SafeArea(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                decoration: BoxDecoration(
                  color: colors.card,
                  border: Border(top: BorderSide(color: colors.divider)),
                ),
                child: Row(
                  children: [
                    Text(context.tr('已选 {n} 首', {'n': _selectedMids.length})),
                    const Spacer(),
                    TextButton(
                      onPressed: () => setState(() => _selectedMids.clear()),
                      child: Text(context.tr('取消')),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      onPressed: () {
                        final list = _results
                            .where((s) => _selectedMids.contains(s.songMid))
                            .toList();
                        _enqueueSongs(list);
                      },
                      icon: const Icon(Icons.download_rounded, size: 18),
                      label: Text(context.tr('批量下载')),
                    ),
                  ],
                ),
              ),
            ),
    );
  }

  Widget _buildSearchTab(YxPalette colors, QqAudioQuality quality) {
    if (_searching) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_searchError != null) {
      return OnlineSearchEmptyView(
        icon: Icons.error_outline_rounded,
        message: _searchError!,
      );
    }
    if (_results.isEmpty) {
      return OnlineSearchEmptyView(
        icon: Icons.search_rounded,
        message: context.tr('输入关键词搜索想下载的歌曲'),
      );
    }
    return ListView.separated(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      itemCount: _results.length,
      separatorBuilder: (_, __) => Divider(
        height: 1,
        indent: 56,
        color: colors.divider.withValues(alpha: 0.5),
      ),
      itemBuilder: (context, index) {
        final song = _results[index];
        final checked = _selectedMids.contains(song.songMid);
        final sizeText = _fmtSize(song.sizeFor(quality));
        final subText = [
          if (song.artist.isNotEmpty) song.artist,
          if (song.album.isNotEmpty) song.album,
          if (sizeText.isNotEmpty) sizeText,
        ].join(' · ');

        void toggle() {
          setState(() {
            if (checked) {
              _selectedMids.remove(song.songMid);
            } else {
              _selectedMids.add(song.songMid);
            }
          });
        }

        return InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: toggle,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
            decoration: checked
                ? BoxDecoration(
                    color: colors.primary.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(8),
                  )
                : null,
            child: Row(
              children: [
                Checkbox(
                  value: checked,
                  onChanged: (_) => toggle(),
                ),
                const SizedBox(width: 4),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              song.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight:
                                    checked ? FontWeight.w600 : FontWeight.w500,
                                color: checked
                                    ? colors.primary
                                    : colors.textPrimary,
                              ),
                            ),
                          ),
                          if (song.sizeFlac > 0) ...[
                            const SizedBox(width: 6),
                            const OnlineQualityBadge(ext: 'FLAC'),
                          ] else if (song.size320 > 0) ...[
                            const SizedBox(width: 6),
                            const OnlineQualityBadge(ext: '320k'),
                          ] else if (song.size128 > 0) ...[
                            const SizedBox(width: 6),
                            const OnlineQualityBadge(ext: '128k'),
                          ],
                        ],
                      ),
                      if (subText.isNotEmpty) ...[
                        const SizedBox(height: 3),
                        Text(
                          subText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: colors.textSecondary,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (song.durationSec > 0) ...[
                  const SizedBox(width: 10),
                  Text(
                    _fmtDuration(song.durationSec),
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.textTertiary,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ],
                const SizedBox(width: 6),
                IconButton(
                  tooltip: context.tr('下载'),
                  visualDensity: VisualDensity.compact,
                  icon: Icon(
                    Icons.download_rounded,
                    size: 20,
                    color: colors.textSecondary,
                  ),
                  onPressed: () => _enqueueSongs([song]),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildQueueTab(YxPalette colors, QqMusicDownloadQueue queue) {
    final tasks = queue.tasks;
    if (tasks.isEmpty) {
      return Center(
        child: Text(
          context.tr('暂无下载任务'),
          style: TextStyle(color: colors.textSecondary),
        ),
      );
    }
    final hasAwaiting =
        tasks.any((t) => t.status == QqDownloadStatus.awaitingUpload);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 4),
          child: Row(
            children: [
              if (hasAwaiting)
                TextButton.icon(
                  onPressed: () =>
                      queue.retryAwaitingUploads(allowMeteredUpload: true),
                  icon: const Icon(Icons.cloud_upload_outlined, size: 16),
                  label: Text(context.tr('用流量上传待传')),
                ),
              const Spacer(),
              TextButton(
                onPressed: queue.clearFinished,
                child: Text(context.tr('清理已完成')),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.separated(
            itemCount: tasks.length,
            separatorBuilder: (_, __) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final task = tasks[index];
              final showBar = task.status == QqDownloadStatus.downloading ||
                  task.status == QqDownloadStatus.uploading;
              return ListTile(
                title: Text(
                  '${task.song.artist} - ${task.song.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      task.displayStatus,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: task.status == QqDownloadStatus.failed
                            ? colors.primary
                            : colors.textSecondary,
                      ),
                    ),
                    if (showBar) ...[
                      const SizedBox(height: 4),
                      LinearProgressIndicator(
                        value: task.progress > 0 ? task.progress : null,
                      ),
                    ],
                  ],
                ),
                trailing: task.isActive
                    ? IconButton(
                        tooltip: context.tr('取消'),
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () => queue.cancel(task.id),
                      )
                    : task.canRetry
                        ? IconButton(
                            tooltip:
                                task.status == QqDownloadStatus.awaitingUpload
                                    ? context.tr('立即上传（允许流量）')
                                    : context.tr('重试'),
                            icon: Icon(
                              task.status == QqDownloadStatus.awaitingUpload
                                  ? Icons.cloud_upload_outlined
                                  : Icons.refresh,
                              size: 18,
                            ),
                            onPressed: () => queue.retry(
                              task.id,
                              allowMeteredUpload: task.status ==
                                  QqDownloadStatus.awaitingUpload,
                            ),
                          )
                        : Icon(
                            task.status == QqDownloadStatus.completed
                                ? Icons.check_circle_outline
                                : Icons.info_outline,
                            size: 18,
                            color: task.status == QqDownloadStatus.completed
                                ? colors.primary
                                : colors.textSecondary,
                          ),
              );
            },
          ),
        ),
      ],
    );
  }
}
