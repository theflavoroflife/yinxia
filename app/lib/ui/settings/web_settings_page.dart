// 网页那一支的设置页（design.md §23.4「网页上有什么」）：只有外观、解除配对、
// 关于三块。桌面那一支（settings_page.dart）一路 import 到 dart:io、下载器、
// 转码对话框，网页（WASM）编不过；那些事也不在网页的范围内（D15：网页只管
// 浏览和播放，下载 / 转码在电脑上做）。
//
// 这个文件不 import package:web，用例才在原生端跑得起来（test/ui/settings/
// web_settings_page_test.dart）。「解除配对」要做的事（向电脑上的音匣作废这台
// 浏览器的会话、重新进一次页面）由网页入口接进 [unpairProvider]。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app_version.dart';
import '../../config/app_config.dart' show AppThemeMode;
import '../../config/providers.dart';
import '../../core/cloud/web_audio_cache_index.dart'
    show
        effectiveWebAudioCacheLimit,
        formatCacheBytes,
        formatCacheLimitLabel,
        kWebAudioCacheLimitPresets;
import '../../features/settings/providers.dart' show appInfoProvider;
import '../../features/webcloud/web_cloud_session.dart';
import '../shell/section.dart' show applyThemeMode;
import '../theme/theme.dart';

/// 设置页「解除配对」按钮做的事：向电脑上的音匣作废这台浏览器的会话，然后重新
/// 进一次页面（回到配对页）；云端模式下是退出 Google Drive 并清掉已保存密钥。
final unpairProvider = Provider<Future<void> Function()>(
    (ref) => () async => throw StateError('unpairProvider 没有接上：应在网页入口里换掉'));

/// 云端模式（design.md §24）下注入：立刻从 Google Drive 拉取最新投递箱并推送本地改动。
/// 电脑网页服务模式下为 null（页面只展示配对卡）。
final webCloudSyncNowProvider = Provider<Future<void> Function()?>(
  (ref) => null,
);

/// 网页上的设置页。构造函数和原生那一支一致（宽屏从侧栏进来时带标题）。
class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key, this.showHeading = false});

  final bool showHeading;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final webCloud = ref.watch(webCloudActionsProvider);
    final content = ListView(
      key: const PageStorageKey('web-settings-overview'),
      padding: const EdgeInsets.all(24),
      children: [
        const _SectionTitle('外观'),
        const Card(child: _AppearanceTile()),
        const SizedBox(height: 24),
        if (webCloud != null) ...[
          const _SectionTitle('本机音乐（免登录）'),
          _WebLocalMusicCard(actions: webCloud),
          const SizedBox(height: 24),
          const _SectionTitle('音频本地缓存'),
          _WebAudioCacheCard(actions: webCloud),
          const SizedBox(height: 24),
          const _SectionTitle('Google Drive 云端曲库'),
          _WebCloudAccountCard(actions: webCloud),
        ] else ...[
          const _SectionTitle('网页访问'),
          const _UnpairCard(),
        ],
        const SizedBox(height: 24),
        const _SectionTitle('关于'),
        const Card(child: _AboutTile()),
      ],
    );
    if (!showHeading) return content;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(28, 16, 20, 4),
          child: Text('设置', style: Theme.of(context).textTheme.titleLarge),
        ),
        Expanded(child: content),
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

/// 「外观」：深色 / 浅色 / 跟随系统，和桌面设置页、顶栏的那一份是同一个动作
/// （[applyThemeMode]）。配置存在这台浏览器里。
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
            onSelectionChanged: (selection) =>
                applyThemeMode(ref, selection.first),
          ),
        ],
      ),
    );
  }
}

/// 静态网页版的本机本地音乐导入卡（免登录直接播放）。
class _WebLocalMusicCard extends ConsumerWidget {
  const _WebLocalMusicCard({required this.actions});

  final WebCloudActions actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(webCloudSessionProvider);
    final colors = YxColors.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              session.localTrackCount > 0
                  ? '本次已导入 ${session.localTrackCount} 首本机音频'
                  : '无需登录即可直接播放本机音乐',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 4),
            Text(
              '文件仅在当前浏览器本地读取和播放，不会上传到任何服务器，也不会同步到 Google Drive；刷新页面后会自动清空。',
              style: TextStyle(color: colors.textSecondary),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: session.importingLocal
                      ? null
                      : () async {
                          final messenger = ScaffoldMessenger.maybeOf(context);
                          final added = await actions.pickLocalFolder();
                          if (added > 0) {
                            messenger?.showSnackBar(
                              SnackBar(content: Text('已导入 $added 首本地音乐')),
                            );
                          }
                        },
                  icon: session.importingLocal
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.folder_open_outlined, size: 18),
                  label: Text(session.importingLocal ? '正在导入…' : '选择本地文件夹'),
                ),
                OutlinedButton.icon(
                  onPressed: session.importingLocal
                      ? null
                      : () async {
                          final messenger = ScaffoldMessenger.maybeOf(context);
                          final added = await actions.pickLocalFiles();
                          if (added > 0) {
                            messenger?.showSnackBar(
                              SnackBar(content: Text('已导入 $added 首本地音乐')),
                            );
                          }
                        },
                  icon: const Icon(Icons.audio_file_outlined, size: 18),
                  label: const Text('选择音频文件'),
                ),
                if (session.localTrackCount > 0)
                  OutlinedButton.icon(
                    onPressed: session.importingLocal
                        ? null
                        : () async {
                            final messenger =
                                ScaffoldMessenger.maybeOf(context);
                            await actions.clearLocalTracks();
                            messenger?.showSnackBar(
                              const SnackBar(content: Text('已清空本地音乐')),
                            );
                          },
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: const Text('清空本地曲目'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 静态网页版的浏览器本地音频缓存管理卡（默认 2 GB，支持按 LRU 自动淘汰）。
class _WebAudioCacheCard extends ConsumerStatefulWidget {
  const _WebAudioCacheCard({required this.actions});

  final WebCloudActions actions;

  @override
  ConsumerState<_WebAudioCacheCard> createState() => _WebAudioCacheCardState();
}

class _WebAudioCacheCardState extends ConsumerState<_WebAudioCacheCard> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(webCloudSessionProvider);
    final colors = YxColors.of(context);
    final limit = session.audioCacheLimitBytes;
    final quota = session.browserQuotaBytes;
    final effective = effectiveWebAudioCacheLimit(
      configuredLimitBytes: limit,
      browserQuotaBytes: quota,
    );
    final statusLine = limit <= 0
        ? '已关闭音频本地缓存（每次播放都从 Google Drive 实时拉取）'
        : '已缓存 ${session.cachedAudioCount} 首 · 占用 ${formatCacheBytes(session.cachedAudioBytes)} / 上限 ${formatCacheBytes(effective)}';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(statusLine, style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              quota != null && quota > 0
                  ? '听过的云端歌曲会自动保存在浏览器本地（再次播放 0 流量秒开，未登录也能直接播）；当前浏览器总可用空间约 ${formatCacheBytes(quota)}，超出上限自动清理最久未听的歌曲。'
                  : '听过的云端歌曲会自动保存在浏览器本地（再次播放 0 流量秒开，未登录也能直接播）；超出上限自动清理最久未听的歌曲。',
              style: TextStyle(color: colors.textSecondary),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final preset in kWebAudioCacheLimitPresets)
                  ChoiceChip(
                    label: Text(formatCacheLimitLabel(preset)),
                    selected: limit == preset,
                    onSelected: _busy ||
                            widget.actions.setAudioCacheLimit == null
                        ? null
                        : (selected) async {
                            if (!selected || preset == limit) return;
                            final messenger =
                                ScaffoldMessenger.maybeOf(context);
                            setState(() => _busy = true);
                            try {
                              await widget.actions.setAudioCacheLimit!(preset);
                              messenger?.showSnackBar(
                                SnackBar(
                                  content: Text(
                                    preset <= 0
                                        ? '已关闭并清空音频本地缓存'
                                        : '音频本地缓存上限已设为 ${formatCacheLimitLabel(preset)}',
                                  ),
                                ),
                              );
                            } finally {
                              if (mounted) setState(() => _busy = false);
                            }
                          },
                  ),
              ],
            ),
            if (session.cachedAudioCount > 0 &&
                widget.actions.clearAudioCache != null) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: _busy
                    ? null
                    : () async {
                        final messenger = ScaffoldMessenger.maybeOf(context);
                        setState(() => _busy = true);
                        try {
                          await widget.actions.clearAudioCache!();
                          messenger?.showSnackBar(
                            const SnackBar(content: Text('已清空浏览器音频缓存')),
                          );
                        } finally {
                          if (mounted) setState(() => _busy = false);
                        }
                      },
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                label: const Text('清空音频缓存'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 静态网页版的 Google Drive 连接卡：支持未登录 / 连接中 / 待输口令 / 已连接四种状态。
class _WebCloudAccountCard extends ConsumerWidget {
  const _WebCloudAccountCard({required this.actions});

  final WebCloudActions actions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final session = ref.watch(webCloudSessionProvider);
    final colors = YxColors.of(context);
    final connected = session.status == WebCloudStatus.connected;
    final connecting = session.status == WebCloudStatus.connecting;
    final needsPass = session.status == WebCloudStatus.needsPassphrase;

    final title = switch (session.status) {
      WebCloudStatus.connected => '已直连 Google Drive 曲库（无后台服务器）',
      WebCloudStatus.connecting => '正在恢复 Google Drive 会话…',
      WebCloudStatus.needsPassphrase => '已登录 Google Drive，需要输入同步口令解锁',
      WebCloudStatus.signedOut => session.hasCachedCloudTracks
          ? '未登录（当前正在展示本机缓存的云端曲库预览）'
          : '未登录 Google Drive',
    };
    final desc = connected
        ? '音乐和同步数据都存在你自己的 Google Drive 里。退出后会清除本机浏览器记住的同步密钥与云端缓存，不影响云端文件，也不影响已导入的本地音乐。'
        : '登录后可流式播放 Google Drive 中的歌曲，并与电脑、手机双向同步收藏和歌单。';

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(desc, style: TextStyle(color: colors.textSecondary)),
            if (session.lastError != null && session.lastError!.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                session.lastError!,
                style: Theme.of(context)
                    .textTheme
                    .bodySmall
                    ?.copyWith(color: colors.danger),
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                if (!connected)
                  FilledButton.icon(
                    onPressed: connecting
                        ? null
                        : () => actions.openSignInDialog(context),
                    icon: connecting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(
                            needsPass
                                ? Icons.lock_open_outlined
                                : Icons.cloud_outlined,
                            size: 18,
                          ),
                    label: Text(connecting
                        ? '正在连接…'
                        : (needsPass ? '输入同步口令…' : '登录 Google Drive…')),
                  )
                else ...[
                  FilledButton.icon(
                    onPressed: (session.syncing || session.scanningDrive)
                        ? null
                        : () async {
                            final messenger =
                                ScaffoldMessenger.maybeOf(context);
                            try {
                              await actions.syncNow(context);
                              messenger?.showSnackBar(
                                const SnackBar(
                                    content: Text('已与 Google Drive 完成同步并检查新歌')),
                              );
                            } on Object catch (e) {
                              messenger?.showSnackBar(
                                SnackBar(content: Text('同步失败：$e')),
                              );
                            }
                          },
                    icon: session.syncing
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync_outlined, size: 18),
                    label: Text(session.syncing ? '正在同步…' : '立即同步'),
                  ),
                  if (actions.scanDriveFolders != null)
                    OutlinedButton.icon(
                      onPressed: (session.syncing || session.scanningDrive)
                          ? null
                          : () async {
                              final messenger =
                                  ScaffoldMessenger.maybeOf(context);
                              try {
                                final summary =
                                    await actions.scanDriveFolders!(context);
                                if (summary != null && summary.isNotEmpty) {
                                  messenger?.showSnackBar(
                                    SnackBar(content: Text(summary)),
                                  );
                                }
                              } on Object catch (e) {
                                messenger?.showSnackBar(
                                  SnackBar(content: Text('扫描新歌失败：$e')),
                                );
                              }
                            },
                      icon: session.scanningDrive
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.manage_search_outlined, size: 18),
                      label:
                          Text(session.scanningDrive ? '正在扫描…' : '扫描 Drive 新歌'),
                    ),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.maybeOf(context);
                      final confirmed = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: const Text('退出 Google Drive？'),
                          content: const Text(
                            '会清除本机浏览器记住的同步密钥与云端缓存，不影响云端文件，也不会清除已导入的本地音乐。',
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: const Text('取消'),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(ctx, true),
                              child: const Text('退出'),
                            ),
                          ],
                        ),
                      );
                      if (confirmed == true) {
                        await actions.signOut();
                        messenger?.showSnackBar(
                          const SnackBar(content: Text('已退出 Google Drive')),
                        );
                      }
                    },
                    icon: const Icon(Icons.link_off_outlined, size: 18),
                    label: const Text('退出 Google Drive…'),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// 解除配对：先问一句，再交给 [unpairProvider]。收藏、歌单、播放记录都在电脑上，
/// 解除配对不动它们。
class _UnpairCard extends ConsumerStatefulWidget {
  const _UnpairCard();

  @override
  ConsumerState<_UnpairCard> createState() => _UnpairCardState();
}

class _UnpairCardState extends ConsumerState<_UnpairCard> {
  bool _syncing = false;

  @override
  Widget build(BuildContext context) {
    final syncNow = ref.watch(webCloudSyncNowProvider);
    final isCloud = syncNow != null;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(isCloud ? '已直连 Google Drive 曲库（无后台服务器）' : '这台浏览器已和电脑上的音匣配对',
                style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              isCloud
                  ? '音乐和同步数据都存在你自己的 Google Drive 里。'
                      '退出后会清除本机浏览器记住的同步密钥，不影响云端文件。'
                  : '解除配对之后，要重新输入配对码才能再连上电脑。'
                      '收藏、歌单和播放记录都存在电脑上，不受影响。',
              style: TextStyle(color: YxColors.of(context).textSecondary),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                if (syncNow != null)
                  FilledButton.icon(
                    onPressed: _syncing ? null : () => _sync(syncNow),
                    icon: _syncing
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync_outlined, size: 18),
                    label: Text(_syncing ? '正在同步…' : '立即同步'),
                  ),
                OutlinedButton.icon(
                  onPressed: () => _confirmUnpair(context, ref, isCloud),
                  icon: const Icon(Icons.link_off_outlined, size: 18),
                  label: Text(isCloud ? '退出 Google Drive…' : '解除配对…'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _sync(Future<void> Function() syncNow) async {
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _syncing = true);
    try {
      await syncNow();
      if (!mounted) return;
      messenger
          .showSnackBar(const SnackBar(content: Text('已与 Google Drive 完成同步')));
    } on Object catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(SnackBar(content: Text('同步失败：$e')));
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _confirmUnpair(
      BuildContext context, WidgetRef ref, bool isCloud) async {
    // 过了 await 再用 context 之前先把 messenger 拿好。
    final messenger = ScaffoldMessenger.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(isCloud ? '退出 Google Drive？' : '解除配对？'),
        content: Text(isCloud
            ? '会清除本机浏览器记住的同步密钥，下次需要重新登录 Google Drive 并输入口令。'
            : '这台浏览器要重新输入配对码才能再连上电脑上的音匣。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(isCloud ? '退出' : '解除配对')),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await ref.read(unpairProvider)();
    } on Object catch (e) {
      messenger.showSnackBar(SnackBar(content: Text('解除配对失败：$e')));
    }
  }
}

/// 关于：应用、电脑上那个核心的名字和 ABI 版本。数据目录、数据库在电脑上，
/// 网页上不列。
class _AboutTile extends ConsumerWidget {
  const _AboutTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final info = ref.watch(appInfoProvider);
    final theme = Theme.of(context);
    return info.when(
      loading: () => Padding(
        padding: const EdgeInsets.all(16),
        child: Text('…',
            style: TextStyle(color: YxColors.of(context).textSecondary)),
      ),
      error: (e, _) => Padding(
        padding: const EdgeInsets.all(16),
        child: Text('app.info 失败：$e',
            style: TextStyle(color: YxColors.of(context).danger)),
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
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Text('音乐、收藏和歌单都在电脑上的音匣里。',
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: YxColors.of(context).textSecondary)),
            ),
          ],
        ),
      ),
    );
  }
}
