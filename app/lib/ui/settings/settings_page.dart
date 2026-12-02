// §7.2 的「设置」页：音乐目录（增删 root + 启动扫描开关）、在线曲源
// （Jamendo clientId）、音质档位、转码（ffmpeg 路径）、日志导出（M7，
// diagnostics.dart）、关于（app.info）。主题/同步跟着各自的里程碑
// （P1/M8）进来，不留「正在开发」的占位行——死设置项比没有更糟。
//
// 注意：config.json 的 AppConfig 是**可变对象**，appConfigProvider 是值
// provider——改它不会触发任何重建。所以下面这几张卡都是 StatefulWidget：
// 改完 setState 自刷，持久化（save）顺带做掉。
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app_version.dart';
import '../../../config/providers.dart';
import '../../../config/app_config.dart';
import '../../../core/ffi/core_client.dart';
import '../../../core/models/library.dart';
import '../../features/backup/backup_repository.dart';
import '../../features/backup/providers.dart';
import '../../../features/discover/data/music_source.dart';
import '../../../features/discover/providers.dart';
import '../../../features/library/providers.dart';
import '../../../features/lyrics/providers.dart';
import '../../../features/settings/providers.dart';
import '../../features/sync/data/sync_server.dart';
import '../../features/sync/mdns_discovery.dart';
import '../../features/sync/providers.dart';
import '../shell/window_frame.dart' show syncWindowFrame, windowFrameProvider;
import '../../../playback/audio_backend.dart' show kEqBands, kEqGainLimit;
import '../../../playback/player_providers.dart';
import '../../../platform/desktop_host.dart';
import '../../playback/floating_lyrics.dart'
    show setFloatingLyrics, setFloatingLyricsLocked;
import '../common/actions.dart';
import '../common/isolated_semantics.dart';
import '../common/views.dart';
import '../theme/theme.dart';
import '../transcode/transcode_dialog.dart' show transcodeAvailable;

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final roots = ref.watch(libraryRootsProvider);
    final stats = ref.watch(libraryStatsProvider);
    return ListView(
      padding: const EdgeInsets.all(24),
      children: [
        const _SectionTitle('音乐目录'),
        Card(
          child: Column(
            children: [
              AsyncSectionView(
                async: roots,
                onRetry: () => ref.invalidate(libraryRootsProvider),
                data: (context) => Column(
                  children: [
                    for (final root in roots.requireValue) _RootRow(root: root),
                    if (roots.requireValue.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text('还没有音乐目录。加一个，扫完就能听。',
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
                          label: const Text('添加音乐文件夹'),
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
        const _SectionTitle('在线曲源'),
        const _SourceCard(),
        const SizedBox(height: 24),
        const _SectionTitle('音质档位'),
        const _QualityTierCard(),
        const SizedBox(height: 24),
        // 仅 Wi-Fi 下载（§18.9）只在手机上有意义：桌面没有计费网络这回事。
        if (Platform.isAndroid || Platform.isIOS) ...[
          const _SectionTitle('下载'),
          const Card(child: _WifiOnlyTile()),
          const SizedBox(height: 24),
        ],
        // 转码只在 PC（FR-3.11）；托盘只有桌面有。手机上整节不出。
        if (transcodeAvailable) ...[
          const _SectionTitle('转码'),
          const _TranscodeCard(),
          const SizedBox(height: 24),
        ],
        if (!Platform.isAndroid && !Platform.isIOS) ...[
          const _SectionTitle('桌面'),
          const _DesktopCard(),
          const SizedBox(height: 24),
        ],
        // 多端同步（§6.7，P1）：收藏 / 歌单经局域网里的 yinxiad 同步。
        const _SectionTitle('同步'),
        const _SyncCard(),
        const SizedBox(height: 24),
        // 播放（FR-5.7 无缝播放 / FR-5.8 均衡器）。
        const _SectionTitle('播放'),
        const _PlaybackCard(),
        const SizedBox(height: 24),
        // 歌词（design.md §6.2「在线歌词」）：本地没有带时间轴的歌词时去网上找。
        const _SectionTitle('歌词'),
        const _LyricsCard(),
        const SizedBox(height: 24),
        // 外观（§8.2 theme）：深 / 浅 / 跟随系统。
        const _SectionTitle('外观'),
        const Card(child: _AppearanceTile()),
        const SizedBox(height: 24),
        // 备份 / 恢复（FR-6.5）。
        const _SectionTitle('备份与恢复'),
        const _BackupCard(),
        const SizedBox(height: 24),
        const _SectionTitle('日志'),
        const _LogCard(),
        const SizedBox(height: 24),
        const _SectionTitle('曲库统计'),
        Card(
          child: stats.maybeWhen(
            data: (s) => Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                '${s.tracks} 首歌曲 · ${s.albums} 张专辑 · ${s.artists} 位艺术家 · '
                '共 ${formatDuration(s.durationMs)} / ${formatSize(s.sizeBytes)}',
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
        const _SectionTitle('关于'),
        const _AboutCard(),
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
      title: const Text('启动时自动扫描'),
      subtitle: const Text('追平 App 关着期间外部动过的文件（按修改时间增量）'),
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
      title: const Text('监视音乐文件夹'),
      subtitle: const Text('文件增删改后自动增量扫描（等 2 秒防抖）'),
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
        if (mounted) setState(() {});
      },
      title: const Text('仅在 Wi-Fi 下下载'),
      subtitle: const Text('用移动数据或热点时先问一句，免得一首无损吃掉几十 MB 流量'),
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
        child: Text('当前平台没有系统托盘。',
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
            title: const Text('关闭窗口时最小化到托盘'),
            subtitle: const Text('关闭时继续播放；从托盘菜单或 Ctrl+Q 才真正退出'),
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
            title: const Text('自绘标题栏'),
            subtitle: Text(
              '顶栏由音匣自己画：搜索框、主题、设置和窗口按钮在同一条上，'
              '按住空白处拖动窗口。关掉回到系统标题栏',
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
        .showSnackBar(const SnackBar(content: Text('已保存。发现页可以用曲源了。')));
  }

  static const _names = {
    'jamendo': ('Jamendo', '独立音乐人的 CC 授权曲库，需要 clientId'),
    'archive': ('Internet Archive', '只取 CC 授权的音频，常有 FLAC；按专辑展示'),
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
              title: Text(_names[order[i]]?.$1 ?? order[i]),
              subtitle: Text(_names[order[i]]?.$2 ?? ''),
              secondary: IconButton(
                icon: const Icon(Icons.arrow_upward, size: 18),
                tooltip: '提高优先级',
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
                  '开放曲库的免费 key（jamendo.com/dev 注册就有）。不填就只用其他曲源。',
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
                      child: const Text('保存'),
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
  static const _labels = {
    QualityTier.losslessFirst: ('优先无损', 'FLAC 优先，没有无损的曲目退回有损'),
    QualityTier.compact: ('紧凑', '有损小文件，省流量省磁盘'),
    QualityTier.auto: ('跟随曲源', '曲源给哪档用哪档'),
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
                title: Text(_labels[t]!.$1),
                subtitle: Text(_labels[t]!.$2),
                dense: true,
              ),
          ],
        ),
      ),
    );
  }
}

/// 转码（§7.2 的「转码参数」v1 只摆 ffmpeg 路径）：格式/质量的默认值走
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
        .showSnackBar(const SnackBar(content: Text('已保存')));
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('ffmpeg 位置', style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              '转码（「转换格式…」）靠 ffmpeg。装了但不在 PATH 里、或想指定版本时'
              '填完整路径；留空 = 自动查找。',
              style: TextStyle(color: YxColors.of(context).textSecondary),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _ffmpeg,
                    decoration: const InputDecoration(
                      labelText: 'ffmpeg.exe 完整路径',
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton(
                  onPressed: _save,
                  child: const Text('保存'),
                ),
              ],
            ),
          ],
        ),
      ),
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
              Text('运行日志与崩溃记录', style: Theme.of(context).textTheme.bodyMedium),
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: null,
                icon: const Icon(Icons.save_alt_outlined),
                label: const Text('导出日志…'),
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
        Text('运行日志与崩溃记录', style: Theme.of(context).textTheme.bodyMedium),
        const SizedBox(height: 4),
        Text(
          '核心日志按大小轮转（最多 5×2MB），异常退出会留一份崩溃记录。'
          '遇到问题时导出发回来。',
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
          label: const Text('导出日志…'),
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
    return ListTile(
      leading: const Icon(Icons.folder_outlined),
      title: Text(root.path, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        root.enabled ? '${root.trackCount} 首' : '已停用 · ${root.trackCount} 首',
        style: TextStyle(color: YxColors.of(context).textSecondary),
      ),
      trailing: IconButton(
        icon: const Icon(Icons.delete_outline),
        tooltip: '移除目录',
        onPressed: () => _confirmRemove(context, ref),
      ),
    );
  }

  Future<void> _confirmRemove(BuildContext context, WidgetRef ref) async {
    final deleteTracks = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('移除音乐目录'),
        content: Text(
          '「${root.path}」\n\n'
          '保留曲目：只是不再扫描这个目录，已入库的歌还在。\n'
          '删除曲目：连同它下面的 ${root.trackCount} 首一起移除。',
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('保留曲目'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: YxColors.of(context).danger,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除曲目'),
          ),
        ],
      ),
    );
    if (deleteTracks == null) return; // 取消。
    try {
      await ref
          .read(libraryRepositoryProvider)
          .removeRoot(root.id, deleteTracks: deleteTracks);
      // removeRoot 会发 library.changed，列表自己刷新。
    } on Object catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('移除失败：$e')));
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
          child: Text('app.info 失败：$e',
              style: TextStyle(color: theme.colorScheme.error)),
        ),
        data: (data) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (final (label, value) in [
                ('应用', '音匣 $appVersion'),
                ('核心', data['name']?.toString() ?? '—'),
                ('ABI', data['abiVersion']?.toString() ?? '—'),
                ('数据目录', data['dataDir']?.toString() ?? '—'),
                ('数据库', data['dbPath']?.toString() ?? '—'),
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

/// 「同步」（design.md §6.7）：收藏 / 歌单经局域网里的 yinxiad 在各设备间同步。
/// 没配对时：服务器地址 + 配对码 + 设备名；配对后：状态行 + 立即同步 / 解除配对。
/// AppConfig 是可变对象、provider 不会自己重建，所以配对 / 解除之后要
/// invalidate（providers.dart 文件头）；本卡自己 setState 刷新。
class _SyncCard extends ConsumerStatefulWidget {
  const _SyncCard();

  @override
  ConsumerState<_SyncCard> createState() => _SyncCardState();
}

class _SyncCardState extends ConsumerState<_SyncCard> {
  // 在 initState 里建，不用 late final 的惰性初始化：配对态下设备名那个框
  // 根本不 build，惰性字段到 dispose 时才第一次求值，那时 ref 已经不能用了
  // （设置页用例里炸过 "Cannot use ref after the widget was disposed"）。
  late final TextEditingController _server;
  late final TextEditingController _code;
  late final TextEditingController _deviceName;
  bool _busy = false;

  /// mDNS 发现（design.md §6.8）：没配对时自动找一轮，也可以手动刷新。
  List<DiscoveredServer>? _found;
  bool _discovering = false;

  Future<void> _discover() async {
    setState(() {
      _discovering = true;
      _found = null;
    });
    List<DiscoveredServer> found;
    try {
      found = await ref.read(syncDiscoveryProvider)();
    } on Object {
      // 没有多播路由 / 权限：当成没找到，手填地址照旧。
      found = const [];
    }
    if (!mounted) return;
    setState(() {
      _discovering = false;
      _found = found;
    });
  }

  /// 「发现的同步服务器」：一行刷新按钮 + 列表；点一条把地址填进上面的框。
  Widget _discoveryList(TextStyle secondary) {
    final found = _found;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Text(_discovering ? '正在局域网里找服务器…' : '发现的同步服务器', style: secondary),
            const Spacer(),
            IconButton(
              icon: _discovering
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.refresh, size: 18),
              tooltip: '重新找',
              onPressed: _discovering ? null : _discover,
            ),
          ],
        ),
        if (found != null && found.isEmpty)
          Text('没找到。确认 NAS 上的 yinxiad 在跑（没加 --no-mdns），或者手填地址。',
              style: secondary),
        for (final s in found ?? const <DiscoveredServer>[])
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(s.tls ? Icons.lock_outline : Icons.lock_open_outlined,
                size: 18, color: YxColors.of(context).textSecondary),
            title: Text(s.label, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              [
                s.version.isEmpty ? '' : 'v${s.version}',
                s.tls ? 'HTTPS' : 'HTTP（明文）',
                if (s.fingerprint.isNotEmpty)
                  // 指纹只露前三组，够和 NAS 终端上的对一眼。
                  '指纹 ${s.fingerprint.split(':').take(3).join(':')}…',
              ].where((e) => e.isNotEmpty).join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: secondary,
            ),
            onTap: () => setState(() {
              _server.text = s.baseUrl;
            }),
          ),
      ],
    );
  }

  @override
  void initState() {
    super.initState();
    final config = ref.read(appConfigProvider);
    _server = TextEditingController(text: config.syncServer);
    _code = TextEditingController();
    _deviceName = TextEditingController(text: config.syncDeviceName);
    // 没配对就先找一轮（2 秒窗口，不挡界面）。
    if (config.syncToken.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _discover();
      });
    }
  }

  @override
  void dispose() {
    _server.dispose();
    _code.dispose();
    _deviceName.dispose();
    super.dispose();
  }

  AppConfig get _config => ref.read(appConfigProvider);

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _run(Future<void> Function() op) async {
    setState(() => _busy = true);
    try {
      await op();
    } on SyncServerException catch (e) {
      _toast(e.message);
    } on Object catch (e) {
      _toast('同步失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _saveServer() async {
    _config.syncServer = _server.text.trim();
    _config.syncDeviceName = _deviceName.text.trim();
    await _config.save();
    ref.invalidate(syncServerProvider);
    ref.invalidate(syncEngineProvider);
    if (!mounted) return;
    setState(() {});
    _toast('已保存');
  }

  Future<void> _pair() async {
    final code = _code.text.trim();
    if (code.isEmpty) {
      _toast('先填 NAS 上显示的 6 位配对码');
      return;
    }
    await _run(() async {
      _config.syncServer = _server.text.trim();
      _config.syncDeviceName = _deviceName.text.trim();
      final server = ref.read(syncServerFactoryProvider)(_config.syncServer);
      final r = await server.pair(code, _config.syncDeviceName);
      _config.syncToken = r.token;
      _config.syncFingerprint = r.fingerprint;
      await _config.save();
      ref.invalidate(syncServerProvider);
      ref.invalidate(syncEngineProvider);
      ref.invalidate(syncSchedulerProvider);
      if (!mounted) return;
      _code.clear();
      setState(() {});
      _toast('已配对。点「立即同步」把收藏和歌单同步过来。');
    });
  }

  Future<void> _syncNow() async {
    final engine = ref.read(syncEngineProvider);
    if (engine == null) return;
    await _run(() async {
      final report = await engine.syncOnce();
      if (!mounted) return;
      setState(() {});
      _toast(report.summary());
    });
  }

  Future<void> _unpair() async {
    final engine = ref.read(syncEngineProvider);
    await _run(() async {
      await engine?.unpair();
      ref.invalidate(syncServerProvider);
      ref.invalidate(syncEngineProvider);
      ref.invalidate(syncSchedulerProvider);
      if (!mounted) return;
      setState(() {});
      _toast('已解除配对。本机的收藏和歌单保留。');
    });
  }

  Future<void> _setAutoSync(bool value) async {
    _config.syncAutoSync = value;
    await _config.save();
    ref.invalidate(syncSchedulerProvider);
    if (mounted) setState(() {});
  }

  Future<void> _setAutoSyncMinutes(int? value) async {
    if (value == null) return;
    _config.syncAutoSyncMinutes = value;
    await _config.save();
    ref.invalidate(syncSchedulerProvider);
    if (mounted) setState(() {});
  }

  /// 指纹只露前 4 组，够和 NAS 终端上的那串对一眼。
  String _shortFingerprint(String fp) {
    final groups = fp.split(':');
    return groups.length <= 4 ? fp : '${groups.take(4).join(':')}…';
  }

  String _lastSyncText(int ms) {
    if (ms == 0) return '从未同步';
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final sameDay =
        t.year == now.year && t.month == now.month && t.day == now.day;
    final hh = t.hour.toString().padLeft(2, '0');
    final mm = t.minute.toString().padLeft(2, '0');
    return sameDay ? '今天 $hh:$mm' : '${t.year}-${t.month}-${t.day} $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    // 壳已经 watch 着它；这里再 watch 一次是为了用例只 pump 这张卡时调度器
    // 也能起来（test/ui/settings_page_test.dart 的自动同步那条）。
    ref.watch(syncSchedulerProvider);
    final paired = _config.syncToken.isNotEmpty;
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('多端同步', style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              paired
                  ? '已配对 · 上次同步：${_lastSyncText(_config.syncLastSyncAt)}'
                      '${_config.syncFingerprint.isEmpty ? '' : '\n证书指纹 ${_shortFingerprint(_config.syncFingerprint)}（和 NAS 终端打的对得上就对）'}'
                  : '在 NAS 上运行 yinxiad，输入它显示的配对码。收藏、歌单会在'
                      '各设备间同步；只在局域网内，不走任何第三方服务器。',
              style: secondary,
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _server,
                    enabled: !paired && !_busy,
                    decoration: const InputDecoration(
                      labelText: '服务器地址（如 http://nas:8720）',
                      isDense: true,
                    ),
                  ),
                ),
                if (!paired) ...[
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _busy ? null : _saveServer,
                    child: const Text('保存'),
                  ),
                ],
              ],
            ),
            if (!paired) ...[
              const SizedBox(height: 12),
              _discoveryList(secondary),
              const SizedBox(height: 12),
              Row(
                children: [
                  SizedBox(
                    width: 120,
                    child: TextField(
                      controller: _code,
                      enabled: !_busy,
                      keyboardType: TextInputType.number,
                      decoration: const InputDecoration(
                          labelText: '配对码', isDense: true),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: TextField(
                      controller: _deviceName,
                      enabled: !_busy,
                      decoration: const InputDecoration(
                          labelText: '本机名称', isDense: true),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: _busy ? null : _pair,
                    icon: const Icon(Icons.link, size: 18),
                    label: const Text('配对'),
                  ),
                ],
              ),
            ] else ...[
              const SizedBox(height: 12),
              Row(
                children: [
                  FilledButton.icon(
                    onPressed: _busy ? null : _syncNow,
                    icon: _busy
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.sync, size: 18),
                    label: const Text('立即同步'),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: _busy ? null : _unpair,
                    child: const Text('解除配对'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              // 自动同步（§6.7 补遗）：开关 + 间隔。改完 invalidate 调度器。
              Row(
                children: [
                  const Text('自动同步'),
                  const Spacer(),
                  DropdownButton<int>(
                    value: _config.syncAutoSyncMinutes,
                    onChanged: _busy ? null : _setAutoSyncMinutes,
                    items: [
                      for (final m in const [15, 30, 60, 180])
                        DropdownMenuItem(value: m, child: Text('每 $m 分钟')),
                    ],
                  ),
                  const SizedBox(width: 8),
                  Switch(
                    value: _config.syncAutoSync,
                    onChanged: _busy ? null : _setAutoSync,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 「外观」（§8.2 theme）：深色 / 浅色 / 跟随系统。改 StateProvider 让 MaterialApp
/// 立刻重建，再写回 config.json。
class _AppearanceTile extends ConsumerWidget {
  const _AppearanceTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(themeModeProvider);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Row(
        children: [
          const Text('主题'),
          const SizedBox(width: 16),
          SegmentedButton<AppThemeMode>(
            segments: const [
              ButtonSegment(
                  value: AppThemeMode.dark,
                  label: Text('深色'),
                  icon: Icon(Icons.dark_mode_outlined, size: 18)),
              ButtonSegment(
                  value: AppThemeMode.light,
                  label: Text('浅色'),
                  icon: Icon(Icons.light_mode_outlined, size: 18)),
              ButtonSegment(value: AppThemeMode.system, label: Text('跟随系统')),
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
        ],
      ),
    );
  }
}

/// 均衡器预设（FR-5.8）：按 [kEqBands] 顺序的 dB。数值是各家播放器的通行
/// 取法，不是精确的录音学结论——用户会自己再拧。
const kEqPresets = <String, List<double>>{
  '平直': [0, 0, 0, 0, 0, 0, 0],
  '流行': [4, 3, 1, 0, -1, -1, 1],
  '摇滚': [5, 4, 0, -2, -3, -2, 3],
  '爵士': [3, 2, 0, 1, -1, -1, 0],
  '古典': [3, 2, 0, -1, -1, -1, -2],
  '低音增强': [6, 4, 2, 0, 0, 0, 0],
  '高音增强': [0, 0, 0, 0, 1, 3, 5],
  '人声': [-2, -1, 0, 2, 3, 2, 0],
};

/// 「播放」（FR-5.7 无缝播放 / FR-5.8 均衡器）：开关 + 预设 + 7 段滑块。
/// 改完立刻经 PlayerService 打到后端，并写回 config.json。
class _PlaybackCard extends ConsumerStatefulWidget {
  const _PlaybackCard();

  @override
  ConsumerState<_PlaybackCard> createState() => _PlaybackCardState();
}

class _PlaybackCardState extends ConsumerState<_PlaybackCard> {
  StreamSubscription<bool>? _eqSupportSub;
  bool _eqSupported = true;

  AppConfig get _config => ref.read(appConfigProvider);

  @override
  void initState() {
    super.initState();
    // 均衡器滤镜在实际出声那一刻才初始化，缺席时后端从 mpv 日志里报出来。
    _eqSupportSub = ref
        .read(playerServiceProvider)
        .equalizerSupported
        .listen((ok) => setState(() => _eqSupported = ok));
  }

  @override
  void dispose() {
    _eqSupportSub?.cancel();
    super.dispose();
  }

  Future<void> _apply() async {
    final config = _config;
    final service = ref.read(playerServiceProvider);
    unawaited(service.setGapless(config.playbackGapless));
    unawaited(service.setFade(config.playbackFade));
    unawaited(service.setEqualizer(config.eqEnabled ? config.eqGains : null));
    await config.save();
  }

  @override
  Widget build(BuildContext context) {
    final config = _config;
    final gains = config.eqGains;
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('无缝播放'),
              subtitle: Text('切歌时不留静音间隙（同一首歌分开录的音轨连着放）', style: secondary),
              value: config.playbackGapless,
              onChanged: (v) async {
                config.playbackGapless = v;
                setState(() {});
                await _apply();
              },
            ),
            // 淡入淡出（FR-5.7）：音量斜坡，不是两首叠着放的交叉淡化。
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('淡入淡出'),
              subtitle: Text('开头淡入、结尾淡出（各 0.6 秒 / 1.5 秒）', style: secondary),
              value: config.playbackFade,
              onChanged: (v) async {
                config.playbackFade = v;
                setState(() {});
                await _apply();
              },
            ),
            // FR-5.6：只有 Windows 发「默认输出设备变了」的通知，别的平台整行不出。
            if (Platform.isWindows)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('拔耳机时暂停'),
                subtitle: Text('默认音频输出设备断开或切换时暂停播放', style: secondary),
                value: config.playbackPauseOnUnplug,
                onChanged: (v) async {
                  config.playbackPauseOnUnplug = v;
                  setState(() {});
                  await config.save();
                },
              ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('均衡器'),
              subtitle: Text(
                _eqSupported ? '7 段，拖到哪算哪；关掉就是原声' : '这个版本的解码库没带均衡器滤镜，开了也不起作用',
                style: secondary,
              ),
              value: config.eqEnabled,
              onChanged: (v) async {
                config.eqEnabled = v;
                setState(() {});
                await _apply();
              },
            ),
            if (config.eqEnabled) ...[
              if (_eqSupported) ...[
                Wrap(
                  spacing: 8,
                  children: [
                    for (final e in kEqPresets.entries)
                      ChoiceChip(
                        label: Text(e.key),
                        // 当前增益正好等于这个预设时选中。
                        selected: List.generate(
                                gains.length, (i) => gains[i] == e.value[i])
                            .every((b) => b),
                        onSelected: (_) async {
                          config.eqGains = List<double>.of(e.value);
                          setState(() {});
                          await _apply();
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    const Text('-12'),
                    Expanded(
                      child: Row(
                        children: [
                          for (var i = 0; i < kEqBands.length; i++)
                            Expanded(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                      '${gains[i] > 0 ? '+' : ''}${gains[i].toStringAsFixed(0)}',
                                      style: secondary),
                                  RotatedBox(
                                    quarterTurns: 3,
                                    // IsolatedSemantics：均衡器一排滑块，每个
                                    // 都要各占一个语义节点（见它的文件头）。
                                    child: IsolatedSemantics(
                                      child: Slider(
                                        value: gains[i],
                                        min: -kEqGainLimit,
                                        max: kEqGainLimit,
                                        divisions: (kEqGainLimit * 2).round(),
                                        label:
                                            '${gains[i].toStringAsFixed(0)} dB',
                                        onChanged: (v) {
                                          config.eqGains = [
                                            for (var j = 0;
                                                j < gains.length;
                                                j++)
                                              j == i ? v : gains[j]
                                          ];
                                          setState(() {});
                                        },
                                        onChangeEnd: (_) => _apply(),
                                      ),
                                    ),
                                  ),
                                  Text(_bandLabel(kEqBands[i]),
                                      style: secondary),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ),
                    const Text('+12'),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  static String _bandLabel(double hz) =>
      hz >= 1000 ? '${(hz / 1000).round()}k' : '${hz.round()}';
}

/// 「备份与恢复」（FR-6.5，design.md §6.9）：把收藏 / 歌单 / 历史 / 进度导出成一个
/// JSON，或从 JSON 合并回来（不删现有数据）。文件路径走系统对话框
/// （backupFilesProvider，用例换成临时文件）。
/// 歌词（design.md §6.2「在线歌词」）：在线歌词的开关 + 用哪几家。关着的时候
/// 只看本地的 .lrc 和内嵌歌词。顺序固定（QQ 音乐 → LRCLIB），不做拖拽——
/// 两家而已，前面那家中文歌覆盖面好，后面那家兜底。
class _LyricsCard extends ConsumerStatefulWidget {
  const _LyricsCard();

  @override
  ConsumerState<_LyricsCard> createState() => _LyricsCardState();
}

class _LyricsCardState extends ConsumerState<_LyricsCard> {
  AppConfig get _config => ref.read(appConfigProvider);

  static const _notes = {
    'qq': '中文歌覆盖面最好，原文和译文都有；先问这家',
    'lrclib': '开放社区维护的歌词库，欧美 / 独立音乐为主，一部分带逐字时间',
  };

  Future<void> _setOnline(bool value) async {
    final config = _config;
    config.lyricsOnline = value;
    await config.save();
    // AppConfig 是可变对象，读它的两个 provider 不会自己重算。
    ref.invalidate(lyricsOnlineProvider);
    ref.invalidate(lyricsServiceProvider);
    if (mounted) setState(() {});
  }

  Future<void> _toggleSource(String id, bool value) async {
    final config = _config;
    config.setLyricsProviderEnabled(id, value);
    await config.save();
    ref.invalidate(lyricsServiceProvider);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final config = _config;
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('在线歌词'),
              subtitle: Text(
                '本地没有带时间轴的歌词时，拿歌名、歌手和时长去网上找；会把这三样发给下面的歌词接口',
                style: secondary,
              ),
              value: config.lyricsOnline,
              onChanged: _setOnline,
            ),
            // 桌面悬浮歌词（design.md §7.8）：只有 Windows 的原生端有。
            if (ref.watch(desktopHostProvider).supported) ...[
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('桌面悬浮歌词'),
                subtitle: Text(
                  '在所有窗口之上显示正在唱的歌词，可以拖着走；在它上面右键能锁定、切换单 / 双行、调字号',
                  style: secondary,
                ),
                value: config.lyricsFloating,
                onChanged: (v) async {
                  await setFloatingLyrics(ref, v);
                  if (mounted) setState(() {});
                },
              ),
              // 锁定之后那个窗口鼠标点不到，解锁得从这里（或播放页的锁）来。
              if (config.lyricsFloating)
                SwitchListTile(
                  key: const ValueKey('floating-lyrics-lock'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('锁定桌面歌词'),
                  subtitle: Text(
                    '锁定后鼠标点不到悬浮歌词，直接点到后面的窗口；要拖动它先在这里解开',
                    style: secondary,
                  ),
                  value: config.lyricsFloatingLocked,
                  onChanged: (v) async {
                    await setFloatingLyricsLocked(ref, v);
                    if (mounted) setState(() {});
                  },
                ),
            ],
            if (config.lyricsOnline)
              for (final id in AppConfig.knownLyricsProviders)
                SwitchListTile(
                  key: ValueKey('lyrics-source-$id'),
                  contentPadding: EdgeInsets.zero,
                  title: Text(AppConfig.lyricsProviderNames[id] ?? id),
                  subtitle: Text(_notes[id] ?? '', style: secondary),
                  value: config.lyricsProviderEnabled(id),
                  onChanged: (v) => _toggleSource(id, v),
                ),
          ],
        ),
      ),
    );
  }
}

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
            Text('用户资料备份', style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              '备份收藏、歌单、播放历史和进度（不含音乐文件本身）。恢复是合并：'
              '本机已有的不会被删，同一项两边都改过时以时间晚的为准。',
              style: secondary,
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.upload_file_outlined, size: 18),
                  label: const Text('导出备份…'),
                  onPressed: () async {
                    try {
                      final path = await ref
                          .read(backupRepositoryProvider)
                          .exportToFile();
                      if (path != null) {
                        messenger.showSnackBar(
                            SnackBar(content: Text('已备份到 $path')));
                      }
                    } on Object catch (e) {
                      messenger
                          .showSnackBar(SnackBar(content: Text('导出失败：$e')));
                    }
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.restore_from_trash_outlined, size: 18),
                  label: const Text('从备份恢复…'),
                  onPressed: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (dialogContext) => AlertDialog(
                        title: const Text('从备份恢复？'),
                        content: const Text('把备份里的收藏、歌单、历史和进度合并进当前曲库。'
                            '不会删除本机已有的任何东西。'),
                        actions: [
                          TextButton(
                              onPressed: () =>
                                  Navigator.pop(dialogContext, false),
                              child: const Text('取消')),
                          FilledButton(
                              onPressed: () =>
                                  Navigator.pop(dialogContext, true),
                              child: const Text('选择文件…')),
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
                      messenger.showSnackBar(
                          SnackBar(content: Text('这不是音匣的备份（${e.message}）')));
                    } on Object catch (e) {
                      messenger
                          .showSnackBar(SnackBar(content: Text('恢复失败：$e')));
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
