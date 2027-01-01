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
import '../../config/app_config.dart'
    show AppLocaleMode, AppThemeMode, StreamQualityMode;
import '../../config/providers.dart';
import '../../core/cloud/web_audio_cache_index.dart'
    show
        effectiveWebAudioCacheLimit,
        formatCacheBytes,
        formatCacheLimitLabel,
        kWebAudioCacheLimitPresets;
import '../../features/settings/providers.dart' show appInfoProvider;
import '../../features/webcloud/web_cloud_session.dart';
import '../../l10n/yx_l10n.dart';
import '../../playback/player_providers.dart'
    show SleepTimerController, kIdlePausePresets, sleepTimerProvider;
import '../shell/section.dart' show applyLocaleMode, applyThemeMode;
import '../theme/theme.dart';
import 'playback_settings_card.dart' show EqualizerControls;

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
        _SectionTitle(context.tr('外观')),
        const Card(child: _AppearanceTile()),
        const SizedBox(height: 24),
        // 播放 / 云端音质与均衡器（FR-5.8）：浏览器通过 Web Audio API 7 段峰值滤波器实时处理，
        // 预设与配置结构与桌面/移动端一致，保存在当前浏览器 localStorage 中。
        _SectionTitle(context.tr('播放')),
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (webCloud != null) ...[
                  const _WebStreamQualityTile(),
                  const Divider(height: 24),
                ],
                const _WebIdlePauseTile(),
                const Divider(height: 24),
                const EqualizerControls(),
              ],
            ),
          ),
        ),
        const SizedBox(height: 24),
        if (webCloud != null) ...[
          _SectionTitle(context.tr('本机音乐（免登录）')),
          _WebLocalMusicCard(actions: webCloud),
          const SizedBox(height: 24),
          _SectionTitle(context.tr('音频本地缓存')),
          _WebAudioCacheCard(actions: webCloud),
          const SizedBox(height: 24),
          _SectionTitle(context.tr('Google Drive 云端曲库')),
          _WebCloudAccountCard(actions: webCloud),
        ] else ...[
          _SectionTitle(context.tr('网页访问')),
          const _UnpairCard(),
        ],
        const SizedBox(height: 24),
        _SectionTitle(context.tr('关于')),
        const Card(child: _AboutTile()),
      ],
    );
    if (!showHeading) return content;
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

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 8),
        child: Text(text, style: Theme.of(context).textTheme.titleMedium),
      );
}

/// 「外观」：深色 / 浅色 / 跟随系统 + 界面语言，和桌面设置页、顶栏是同一组动作
/// （[applyThemeMode] / [applyLocaleMode]）。配置存在这台浏览器里。
class _AppearanceTile extends ConsumerWidget {
  const _AppearanceTile();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mode = ref.watch(themeModeProvider);
    final localeMode = ref.watch(localeModeProvider);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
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
                  onSelectionChanged: (selection) =>
                      applyThemeMode(ref, selection.first),
                ),
              ),
            ],
          ),
          const Divider(height: 24),
          Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 16,
            runSpacing: 8,
            children: [
              Text(context.tr('语言')),
              DropdownButton<AppLocaleMode>(
                value: localeMode,
                underline: const SizedBox.shrink(),
                borderRadius: BorderRadius.circular(8),
                items: [
                  for (final m in AppLocaleMode.values)
                    DropdownMenuItem(
                      value: m,
                      child: Text(YxL10n.modeLabel(m, context)),
                    ),
                ],
                onChanged: (next) {
                  if (next != null) {
                    applyLocaleMode(ref, next);
                  }
                },
              ),
            ],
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
                  ? context.tr(
                      '本次已导入 {count} 首本机音频', {'count': session.localTrackCount})
                  : context.tr('无需登录即可直接播放本机音乐'),
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 4),
            Text(
              context.tr(
                  '文件仅在当前浏览器本地读取和播放，不会上传到任何服务器，也不会同步到 Google Drive；刷新页面后会自动清空。'),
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
                              SnackBar(
                                  content: Text(yxTr(
                                      '已导入 {count} 首本地音乐', {'count': added}))),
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
                  label: Text(session.importingLocal
                      ? context.tr('正在导入…')
                      : context.tr('选择本地文件夹')),
                ),
                OutlinedButton.icon(
                  onPressed: session.importingLocal
                      ? null
                      : () async {
                          final messenger = ScaffoldMessenger.maybeOf(context);
                          final added = await actions.pickLocalFiles();
                          if (added > 0) {
                            messenger?.showSnackBar(
                              SnackBar(
                                  content: Text(yxTr(
                                      '已导入 {count} 首本地音乐', {'count': added}))),
                            );
                          }
                        },
                  icon: const Icon(Icons.audio_file_outlined, size: 18),
                  label: Text(context.tr('选择音频文件')),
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
                              SnackBar(content: Text(yxTr('已清空本地音乐'))),
                            );
                          },
                    icon: const Icon(Icons.delete_outline, size: 18),
                    label: Text(context.tr('清空本地曲目')),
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
        ? context.tr('已关闭音频本地缓存（每次播放都从 Google Drive 实时拉取）')
        : context.tr('已缓存 {count} 首 · 占用 {used} / 上限 {limit}', {
            'count': session.cachedAudioCount,
            'used': formatCacheBytes(session.cachedAudioBytes),
            'limit': formatCacheBytes(effective),
          });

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
                  ? context.tr(
                      '听过的云端歌曲会自动保存在浏览器本地（再次播放 0 流量秒开，未登录也能直接播）；当前浏览器总可用空间约 {quota}，超出上限自动清理最久未听的歌曲。',
                      {
                          'quota': formatCacheBytes(quota)
                        })
                  : context.tr(
                      '听过的云端歌曲会自动保存在浏览器本地（再次播放 0 流量秒开，未登录也能直接播）；超出上限自动清理最久未听的歌曲。'),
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
                                        ? yxTr('已关闭并清空音频本地缓存')
                                        : yxTr('音频本地缓存上限已设为 {limit}', {
                                            'limit':
                                                formatCacheLimitLabel(preset)
                                          }),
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
                            SnackBar(content: Text(yxTr('已清空浏览器音频缓存'))),
                          );
                        } finally {
                          if (mounted) setState(() => _busy = false);
                        }
                      },
                icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                label: Text(context.tr('清空音频缓存')),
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
      WebCloudStatus.connected => context.tr('已直连 Google Drive 曲库（无后台服务器）'),
      WebCloudStatus.connecting => context.tr('正在恢复 Google Drive 会话…'),
      WebCloudStatus.needsPassphrase =>
        context.tr('已登录 Google Drive，需要输入同步口令解锁'),
      WebCloudStatus.signedOut => session.hasCachedCloudTracks
          ? context.tr('未登录（当前正在展示本机缓存的云端曲库预览）')
          : context.tr('未登录 Google Drive'),
    };
    final desc = connected
        ? context.tr(
            '音乐和同步数据都存在你自己的 Google Drive 里。退出后会清除本机浏览器记住的同步密钥与云端缓存，不影响云端文件，也不影响已导入的本地音乐。')
        : context.tr('登录后可流式播放 Google Drive 中的歌曲，并与电脑、手机双向同步收藏和歌单。');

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
                        ? context.tr('正在连接…')
                        : (needsPass
                            ? context.tr('输入同步口令…')
                            : context.tr('登录 Google Drive…'))),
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
                                SnackBar(
                                    content: Text(
                                        yxTr('已与 Google Drive 完成同步并检查新歌'))),
                              );
                            } on Object catch (e) {
                              messenger?.showSnackBar(
                                SnackBar(
                                    content: Text(
                                        yxTr('同步失败：{error}', {'error': e}))),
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
                    label: Text(session.syncing
                        ? context.tr('正在同步…')
                        : context.tr('立即同步')),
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
                                  SnackBar(
                                      content: Text(yxTr(
                                          '扫描新歌失败：{error}', {'error': e}))),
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
                      label: Text(session.scanningDrive
                          ? context.tr('正在扫描…')
                          : context.tr('扫描 Drive 新歌')),
                    ),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.maybeOf(context);
                      final confirmed = await showDialog<bool>(
                        context: context,
                        builder: (ctx) => AlertDialog(
                          title: Text(ctx.tr('退出 Google Drive？')),
                          content: Text(
                            ctx.tr(
                                '会清除本机浏览器记住的同步密钥与云端缓存，不影响云端文件，也不会清除已导入的本地音乐。'),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(ctx, false),
                              child: Text(ctx.tr('取消')),
                            ),
                            FilledButton(
                              onPressed: () => Navigator.pop(ctx, true),
                              child: Text(ctx.tr('退出')),
                            ),
                          ],
                        ),
                      );
                      if (confirmed == true) {
                        await actions.signOut();
                        messenger?.showSnackBar(
                          SnackBar(content: Text(yxTr('已退出 Google Drive'))),
                        );
                      }
                    },
                    icon: const Icon(Icons.link_off_outlined, size: 18),
                    label: Text(context.tr('退出 Google Drive…')),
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
            Text(
                isCloud
                    ? context.tr('已直连 Google Drive 曲库（无后台服务器）')
                    : context.tr('这台浏览器已和电脑上的音匣配对'),
                style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 4),
            Text(
              isCloud
                  ? context.tr(
                      '音乐和同步数据都存在你自己的 Google Drive 里。退出后会清除本机浏览器记住的同步密钥，不影响云端文件。')
                  : context.tr('解除配对之后，要重新输入配对码才能再连上电脑。收藏、歌单和播放记录都存在电脑上，不受影响。'),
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
                    label: Text(
                        _syncing ? context.tr('正在同步…') : context.tr('立即同步')),
                  ),
                OutlinedButton.icon(
                  onPressed: () => _confirmUnpair(context, ref, isCloud),
                  icon: const Icon(Icons.link_off_outlined, size: 18),
                  label: Text(isCloud
                      ? context.tr('退出 Google Drive…')
                      : context.tr('解除配对…')),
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
      messenger.showSnackBar(
          SnackBar(content: Text(context.tr('已与 Google Drive 完成同步'))));
    } on Object catch (e) {
      if (!mounted) return;
      messenger.showSnackBar(
          SnackBar(content: Text(context.tr('同步失败：{error}', {'error': e}))));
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
        title: Text(
            isCloud ? context.tr('退出 Google Drive？') : context.tr('解除配对？')),
        content: Text(isCloud
            ? context.tr('会清除本机浏览器记住的同步密钥，下次需要重新登录 Google Drive 并输入口令。')
            : context.tr('这台浏览器要重新输入配对码才能再连上电脑上的音匣。')),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.tr('取消'))),
          FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(isCloud ? context.tr('退出') : context.tr('解除配对'))),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await ref.read(unpairProvider)();
    } on Object catch (e) {
      messenger.showSnackBar(
          SnackBar(content: Text(yxTr('解除配对失败：{error}', {'error': e}))));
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
        child: Text(context.tr('app.info 失败：{error}', {'error': e}),
            style: TextStyle(color: YxColors.of(context).danger)),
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
              child: Text(context.tr('音乐、收藏和歌单都在电脑上的音匣里。'),
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: YxColors.of(context).textSecondary)),
            ),
          ],
        ),
      ),
    );
  }
}

class _WebIdlePauseTile extends ConsumerStatefulWidget {
  const _WebIdlePauseTile();

  @override
  ConsumerState<_WebIdlePauseTile> createState() => _WebIdlePauseTileState();
}

class _WebIdlePauseTileState extends ConsumerState<_WebIdlePauseTile> {
  @override
  Widget build(BuildContext context) {
    final config = ref.watch(appConfigProvider);
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    final current = config.playbackIdlePauseMinutes;
    final items = {...kIdlePausePresets, current}.toList()..sort();
    return ListTile(
      contentPadding: EdgeInsets.zero,
      title: Text(context.tr('无操作自动暂停')),
      subtitle: Text(
        context.tr('连续播放期间无切歌、调音量等手动操作满设定时长后渐弱暂停（网页默认 2 小时）'),
        style: secondary,
      ),
      trailing: DropdownButton<int>(
        value: current,
        onChanged: (value) async {
          if (value == null) return;
          config.playbackIdlePauseMinutes = value;
          ref.read(sleepTimerProvider).setIdlePauseMinutes(value);
          setState(() {});
          await config.save();
        },
        items: [
          for (final m in items)
            DropdownMenuItem(
              value: m,
              child: Text(SleepTimerController.formatDurationMinutes(m)),
            ),
        ],
      ),
    );
  }
}

/// 网页端云端播放音质设置（自动 / 省流优先 / 原音质）。
class _WebStreamQualityTile extends ConsumerStatefulWidget {
  const _WebStreamQualityTile();

  @override
  ConsumerState<_WebStreamQualityTile> createState() =>
      _WebStreamQualityTileState();
}

class _WebStreamQualityTileState extends ConsumerState<_WebStreamQualityTile> {
  @override
  Widget build(BuildContext context) {
    final config = ref.watch(appConfigProvider);
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          context.tr('云端播放音质'),
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 4),
        Text(
          context.tr(
              '在电脑端生成 Google Drive 省流副本（AAC 192k）后，手机浏览器或省流模式下可省约 80% 流量；未生成时自动回退原文件。'),
          style: Theme.of(context).textTheme.bodySmall?.merge(secondary),
        ),
        const SizedBox(height: 10),
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<StreamQualityMode>(
            style: const ButtonStyle(
              visualDensity: VisualDensity.compact,
              padding: WidgetStatePropertyAll(
                EdgeInsets.symmetric(horizontal: 8),
              ),
            ),
            segments: [
              ButtonSegment(
                value: StreamQualityMode.auto,
                label: Text(
                  context.tr('自动'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              ButtonSegment(
                value: StreamQualityMode.saver,
                label: Text(
                  context.tr('省流优先'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              ButtonSegment(
                value: StreamQualityMode.original,
                label: Text(
                  context.tr('原音质'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
            selected: {config.playbackStreamQuality},
            onSelectionChanged: (sel) async {
              config.playbackStreamQuality = sel.first;
              setState(() {});
              await config.save();
            },
          ),
        ),
      ],
    );
  }
}
