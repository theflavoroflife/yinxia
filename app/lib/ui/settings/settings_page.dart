// §7.2 的「设置」页：音乐目录（增删 root + 启动扫描开关）、在线曲源
// （Jamendo clientId）、音质档位、转码（ffmpeg 路径）、日志导出（M7，
// diagnostics.dart）、关于（app.info）。主题/同步跟着各自的里程碑
// （P1/M8）进来，不留「正在开发」的占位行——死设置项比没有更糟。
//
// 注意：config.json 的 AppConfig 是**可变对象**，appConfigProvider 是值
// provider——改它不会触发任何重建。所以下面这几张卡都是 StatefulWidget：
// 改完 setState 自刷，持久化（save）顺带做掉。
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app_version.dart';
import '../../../config/providers.dart';
import '../../../core/models/library.dart';
import '../../../features/discover/data/music_source.dart';
import '../../../features/discover/providers.dart';
import '../../../features/library/providers.dart';
import '../../../features/settings/providers.dart';
import '../../../platform/desktop_host.dart';
import '../common/actions.dart';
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
                      const Padding(
                        padding: EdgeInsets.all(16),
                        child: Text('还没有音乐目录。加一个，扫完就能听。',
                            style: TextStyle(color: YxColors.textSecondary)),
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
            orElse: () => const Padding(
              padding: EdgeInsets.all(16),
              child: Text('…', style: TextStyle(color: YxColors.textSecondary)),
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
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Text('当前平台没有系统托盘。',
            style: TextStyle(color: YxColors.textSecondary)),
      );
    }
    final config = ref.watch(appConfigProvider);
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
                const Text(
                  '开放曲库的免费 key（jamendo.com/dev 注册就有）。不填就只用其他曲源。',
                  style: TextStyle(color: YxColors.textSecondary),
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
            const Text(
              '转码（「转换格式…」）靠 ffmpeg。装了但不在 PATH 里、或想指定版本时'
              '填完整路径；留空 = 自动查找。',
              style: TextStyle(color: YxColors.textSecondary),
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
        const Text(
          '核心日志按大小轮转（最多 5×2MB），异常退出会留一份崩溃记录。'
          '遇到问题时导出发回来。',
          style: TextStyle(color: YxColors.textSecondary),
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
        style: const TextStyle(color: YxColors.textSecondary),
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
              backgroundColor: YxColors.danger,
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
        loading: () => const Padding(
          padding: EdgeInsets.all(16),
          child: Text('…', style: TextStyle(color: YxColors.textSecondary)),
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
