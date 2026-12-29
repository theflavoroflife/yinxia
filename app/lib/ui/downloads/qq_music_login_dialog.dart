// QQ 音乐账号登录对话框（docs/mobile-downloader-design.md §4.2）：
//  - Android / iOS：优先唤起原生系统 WebView 登录 `y.qq.com` 自动读取 Cookie；
//  - Windows / 兜底：支持手动粘贴 Cookie 并即时调用 vkey 校验有效性。
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/downloads/qq_music_providers.dart';
import '../../features/downloads/qq_music_sign.dart';
import '../../platform/qq_web_login.dart';
import '../theme/theme.dart';

Future<bool> showQqMusicLoginDialog(BuildContext context, WidgetRef ref) async {
  final saved = await showDialog<bool>(
    context: context,
    builder: (_) => const _QqMusicLoginDialog(),
  );
  return saved == true;
}

class _QqMusicLoginDialog extends ConsumerStatefulWidget {
  const _QqMusicLoginDialog();

  @override
  ConsumerState<_QqMusicLoginDialog> createState() =>
      _QqMusicLoginDialogState();
}

class _QqMusicLoginDialogState extends ConsumerState<_QqMusicLoginDialog> {
  final _controller = TextEditingController();
  bool _busy = false;
  bool _showManual = !QqWebLoginBridge.supported;
  String? _error;

  @override
  void initState() {
    super.initState();
    final existing = ref.read(qqMusicCookieProvider).valueOrNull ?? '';
    if (existing.isNotEmpty && _showManual) {
      _controller.text = existing;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _webLogin() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final cookie = await QqWebLoginBridge.login();
      if (!mounted) return;
      if (cookie == null || cookie.isEmpty) {
        setState(() => _busy = false);
        return;
      }
      await _saveCookie(cookie);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.toString();
        });
      }
    }
  }

  Future<void> _saveManual() async {
    final raw = cleanQqCookie(_controller.text);
    if (!hasQqLoginCredential(raw)) {
      setState(() =>
          _error = context.tr('未检测到有效的 uin 或 qqmusic_key，请确认已完整复制登录后的 Cookie'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    await _saveCookie(raw);
  }

  Future<void> _saveCookie(String cookie) async {
    try {
      final client = ref.read(qqMusicClientProvider);
      final valid = await client.validateCookie(cookie);
      if (!valid) {
        if (mounted) {
          setState(() {
            _busy = false;
            _error = context.tr('Cookie 验证未通过或已过期，请重新登录');
          });
        }
        return;
      }
      await ref.read(qqMusicCookieProvider.notifier).save(cookie);
      if (mounted) Navigator.pop(context, true);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = e.toString();
        });
      }
    }
  }

  Future<void> _logout() async {
    setState(() => _busy = true);
    await ref.read(qqMusicCookieProvider.notifier).clear();
    if (mounted) Navigator.pop(context, false);
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final currentCookie = ref.watch(qqMusicCookieProvider).valueOrNull ?? '';
    final loggedIn = hasQqLoginCredential(currentCookie);
    final uin = loggedIn ? normalizeQqUin(currentCookie) : '';

    return AlertDialog(
      title: Text(context.tr('登录 QQ 音乐')),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (loggedIn) ...[
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: colors.fill,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(Icons.verified_user_outlined,
                          size: 18, color: colors.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          uin != '0'
                              ? context.tr('当前已登录账号：{uin}', {'uin': uin})
                              : context.tr('当前已保存登录凭证'),
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (QqWebLoginBridge.supported) ...[
                FilledButton.icon(
                  onPressed: _busy ? null : _webLogin,
                  icon: const Icon(Icons.login_rounded, size: 18),
                  label: Text(
                    loggedIn
                        ? context.tr('重新登录 QQ 音乐')
                        : context.tr('打开 QQ 音乐网页登录'),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  context.tr('在弹出的官方页面完成登录后，音匣会自动读取凭证并仅保存在本机。'),
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.textSecondary),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: _busy
                      ? null
                      : () => setState(() => _showManual = !_showManual),
                  child: Text(
                    _showManual
                        ? context.tr('收起手动粘贴 Cookie')
                        : context.tr('手动粘贴 Cookie（备用）'),
                  ),
                ),
              ],
              if (_showManual) ...[
                const SizedBox(height: 6),
                Text(
                  context.tr(
                      '在浏览器打开 y.qq.com 登录账号 → 按 F12 → 网络请求里复制 Cookie 粘贴到下方：'),
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.textSecondary),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _controller,
                  maxLines: 4,
                  minLines: 2,
                  decoration: const InputDecoration(
                    hintText: 'uin=o...; qqmusic_key=...',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
                const SizedBox(height: 10),
                FilledButton(
                  onPressed: _busy ? null : _saveManual,
                  child: Text(context.tr('验证并保存 Cookie')),
                ),
              ],
              if (_busy) ...[
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
              ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: colors.primary),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        if (loggedIn)
          TextButton(
            onPressed: _busy ? null : _logout,
            child: Text(context.tr('退出登录')),
          ),
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context, false),
          child: Text(context.tr('取消')),
        ),
      ],
    );
  }
}
