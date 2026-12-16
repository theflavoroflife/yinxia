// design.md §24.9：静态网页版（GitHub Pages）主界面顶栏 / 窄屏音乐库标题栏的
// 免登录本地导入入口与 Google Drive 登录状态胶囊。
//
// 纯 Flutter + Riverpod，不 import package:web，可在 Dart VM 跑 widget 单测。
// 当 [webCloudActionsProvider] 为 null（原生端、电脑网页服务模式）时返回空占位，
// 对其他端零影响。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../features/webcloud/web_cloud_session.dart';
import '../theme/theme.dart';

enum _LocalMenuAction { pickFolder, pickFiles, clearLocal }

enum _CloudMenuAction { syncNow, scanDrive, signOut }

class WebCloudTopBarControls extends ConsumerWidget {
  const WebCloudTopBarControls({super.key, this.compact = false});

  /// 宽屏顶栏用完整胶囊按钮（false），窄屏音乐库页头用紧凑图标按钮（true）。
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final actions = ref.watch(webCloudActionsProvider);
    if (actions == null) return const SizedBox.shrink();
    final session = ref.watch(webCloudSessionProvider);
    final colors = YxColors.of(context);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _LocalMusicMenuButton(
          compact: compact,
          importing: session.importingLocal,
          localCount: session.localTrackCount,
          actions: actions,
          colors: colors,
        ),
        SizedBox(width: compact ? 4 : 8),
        _CloudStatusButton(
          compact: compact,
          session: session,
          actions: actions,
          colors: colors,
        ),
      ],
    );
  }
}

class _LocalMusicMenuButton extends StatelessWidget {
  const _LocalMusicMenuButton({
    required this.compact,
    required this.importing,
    required this.localCount,
    required this.actions,
    required this.colors,
  });

  final bool compact;
  final bool importing;
  final int localCount;
  final WebCloudActions actions;
  final YxPalette colors;

  Future<void> _onSelected(
      BuildContext context, _LocalMenuAction action) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      switch (action) {
        case _LocalMenuAction.pickFolder:
          final added = await actions.pickLocalFolder();
          if (added > 0) {
            messenger?.showSnackBar(
              SnackBar(content: Text('已导入 $added 首本地音乐')),
            );
          }
        case _LocalMenuAction.pickFiles:
          final added = await actions.pickLocalFiles();
          if (added > 0) {
            messenger?.showSnackBar(
              SnackBar(content: Text('已导入 $added 首本地音乐')),
            );
          }
        case _LocalMenuAction.clearLocal:
          await actions.clearLocalTracks();
          messenger?.showSnackBar(
            const SnackBar(content: Text('已清空本次导入的本地音乐')),
          );
      }
    } on Object catch (e) {
      messenger?.showSnackBar(SnackBar(content: Text('导入本地音乐失败：$e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<_LocalMenuAction>(
      tooltip: '导入本机音乐（免登录直接播放）',
      enabled: !importing,
      onSelected: (a) => _onSelected(context, a),
      itemBuilder: (_) => [
        const PopupMenuItem(
          value: _LocalMenuAction.pickFolder,
          child: Row(
            children: [
              Icon(Icons.folder_open_outlined, size: 18),
              SizedBox(width: 10),
              Text('打开本地文件夹'),
            ],
          ),
        ),
        const PopupMenuItem(
          value: _LocalMenuAction.pickFiles,
          child: Row(
            children: [
              Icon(Icons.audio_file_outlined, size: 18),
              SizedBox(width: 10),
              Text('选择本地音频文件'),
            ],
          ),
        ),
        if (localCount > 0) ...[
          const PopupMenuDivider(),
          PopupMenuItem(
            value: _LocalMenuAction.clearLocal,
            child: Row(
              children: [
                Icon(Icons.delete_outline, size: 18, color: colors.danger),
                const SizedBox(width: 10),
                Text(
                  '清空已导入本地音乐（$localCount 首）',
                  style: TextStyle(color: colors.danger),
                ),
              ],
            ),
          ),
        ],
      ],
      child: compact
          ? Padding(
              padding: const EdgeInsets.all(6),
              child: importing
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Icon(
                      Icons.folder_open_outlined,
                      size: 20,
                      color: localCount > 0
                          ? colors.primary
                          : colors.textSecondary,
                    ),
            )
          : Container(
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(15),
                border: Border.all(
                  color: localCount > 0
                      ? colors.primary.withValues(alpha: 0.45)
                      : colors.divider,
                ),
                color: localCount > 0
                    ? colors.primary.withValues(alpha: 0.08)
                    : Colors.transparent,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (importing)
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  else
                    Icon(
                      Icons.folder_open_outlined,
                      size: 15,
                      color: localCount > 0
                          ? colors.primary
                          : colors.textSecondary,
                    ),
                  const SizedBox(width: 5),
                  Text(
                    importing
                        ? '导入中…'
                        : (localCount > 0 ? '本地音乐 ($localCount)' : '本地音乐'),
                    style: TextStyle(
                      fontSize: 12,
                      color: localCount > 0
                          ? colors.primary
                          : colors.textSecondary,
                      fontWeight:
                          localCount > 0 ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ],
              ),
            ),
    );
  }
}

class _CloudStatusButton extends StatelessWidget {
  const _CloudStatusButton({
    required this.compact,
    required this.session,
    required this.actions,
    required this.colors,
  });

  final bool compact;
  final WebCloudSessionState session;
  final WebCloudActions actions;
  final YxPalette colors;

  Future<void> _onCloudAction(
      BuildContext context, _CloudMenuAction action) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    switch (action) {
      case _CloudMenuAction.syncNow:
        try {
          await actions.syncNow(context);
          messenger?.showSnackBar(
            const SnackBar(content: Text('已与 Google Drive 完成同步并检查新歌')),
          );
        } on Object catch (e) {
          messenger?.showSnackBar(SnackBar(content: Text('同步失败：$e')));
        }
      case _CloudMenuAction.scanDrive:
        final scan = actions.scanDriveFolders;
        if (scan == null) return;
        try {
          final summary = await scan(context);
          if (summary != null && summary.isNotEmpty) {
            messenger?.showSnackBar(SnackBar(content: Text(summary)));
          }
        } on Object catch (e) {
          messenger?.showSnackBar(SnackBar(content: Text('扫描 Drive 新歌失败：$e')));
        }
      case _CloudMenuAction.signOut:
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('退出 Google Drive？'),
            content: const Text(
              '会清除本机浏览器记住的同步密钥与云端缓存，但不会影响云端文件，也不会清除已导入的本地音乐。',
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
    }
  }

  @override
  Widget build(BuildContext context) {
    if (session.status == WebCloudStatus.connected) {
      final busy = session.syncing || session.scanningDrive;
      return PopupMenuButton<_CloudMenuAction>(
        tooltip: session.scanningDrive
            ? '正在扫描 Google Drive 音乐文件夹…'
            : (session.syncing ? '正在与 Google Drive 同步…' : 'Google Drive 已连接'),
        onSelected: (a) => _onCloudAction(context, a),
        itemBuilder: (_) => [
          const PopupMenuItem(
            value: _CloudMenuAction.syncNow,
            child: Row(
              children: [
                Icon(Icons.sync_outlined, size: 18),
                SizedBox(width: 10),
                Text('立即同步曲库'),
              ],
            ),
          ),
          if (actions.scanDriveFolders != null)
            const PopupMenuItem(
              value: _CloudMenuAction.scanDrive,
              child: Row(
                children: [
                  Icon(Icons.manage_search_outlined, size: 18),
                  SizedBox(width: 10),
                  Text('扫描 Drive 新歌'),
                ],
              ),
            ),
          const PopupMenuDivider(),
          PopupMenuItem(
            value: _CloudMenuAction.signOut,
            child: Row(
              children: [
                Icon(Icons.logout_outlined, size: 18, color: colors.danger),
                const SizedBox(width: 10),
                Text('退出 Google Drive', style: TextStyle(color: colors.danger)),
              ],
            ),
          ),
        ],
        child: compact
            ? Padding(
                padding: const EdgeInsets.all(6),
                child: busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(Icons.cloud_done_outlined,
                        size: 20, color: colors.link),
              )
            : Container(
                height: 30,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(15),
                  border: Border.all(color: colors.divider),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (busy)
                      const SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    else
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: colors.link,
                          shape: BoxShape.circle,
                        ),
                      ),
                    const SizedBox(width: 6),
                    Text(
                      session.scanningDrive
                          ? '扫描中…'
                          : (session.syncing ? '同步中…' : 'Google Drive'),
                      style:
                          TextStyle(fontSize: 12, color: colors.textSecondary),
                    ),
                  ],
                ),
              ),
      );
    }

    final connecting = session.status == WebCloudStatus.connecting;
    final needsPass = session.status == WebCloudStatus.needsPassphrase;
    final label = connecting ? '连接中…' : (needsPass ? '输入同步口令' : '登录云盘');

    if (compact) {
      return IconButton(
        tooltip: needsPass ? '输入同步口令解锁 Google Drive' : '登录 Google Drive',
        icon: connecting
            ? const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(
                needsPass ? Icons.lock_open_outlined : Icons.cloud_outlined,
                size: 20,
                color: colors.primary,
              ),
        onPressed: connecting ? null : () => actions.openSignInDialog(context),
      );
    }

    return Tooltip(
      message: needsPass
          ? '已登录 Google Drive，点击输入同步口令'
          : (session.hasCachedCloudTracks
              ? '当前为离线缓存预览，点击登录 Google Drive 以播放云端音乐和同步'
              : '登录 Google Drive 流式播放你的云端曲库'),
      child: InkWell(
        onTap: connecting ? null : () => actions.openSignInDialog(context),
        borderRadius: BorderRadius.circular(15),
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: colors.primary.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: colors.primary.withValues(alpha: 0.45),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (connecting)
                const SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  needsPass ? Icons.lock_open_outlined : Icons.cloud_outlined,
                  size: 15,
                  color: colors.primary,
                ),
              const SizedBox(width: 5),
              Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: colors.primary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
