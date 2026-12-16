// design.md §24.9：静态网页版（GitHub Pages）的按需 Google Drive 登录与口令解锁弹窗。
//
// 不再在启动时用整页登录墙挡住用户：用户打开网页直接进入主界面，点击「登录 Google
// Drive」、点击同步，或点击播放 Google Drive 缓存曲目时再按需弹出这个对话框。
// 纯 Flutter，不依赖 package:web，可在 Dart VM 跑 widget 单测。
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/cloud/cloud_mode.dart';
import '../theme/theme.dart';
import 'cloud_setup_page.dart' show CloudSignInResult;

/// 弹出 Google Drive 登录与同步口令解锁对话框。
/// 返回 true 表示已完成登录与解锁（云端曲库已连接），false 表示用户取消。
Future<bool> showCloudSignInDialog(
  BuildContext context, {
  required String initialClientId,
  required bool clientIdFromBuild,
  String initialWorkerUrl = '',
  bool workerUrlFromBuild = false,
  bool initialSignedIn = false,
  String? reason,
  String? initialError,
  required Future<CloudSignInResult> Function(String clientId) onSignIn,
  Future<bool> Function(String workerUrl)? onSignInWithWorker,
  required Future<String?> Function(String passphrase, bool rememberKey)
      onUnlock,
}) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => _CloudSignInDialog(
      initialClientId: initialClientId,
      clientIdFromBuild: clientIdFromBuild,
      initialWorkerUrl: initialWorkerUrl,
      workerUrlFromBuild: workerUrlFromBuild,
      initialSignedIn: initialSignedIn,
      reason: reason,
      initialError: initialError,
      onSignIn: onSignIn,
      onSignInWithWorker: onSignInWithWorker,
      onUnlock: onUnlock,
    ),
  );
  return ok == true;
}

class _CloudSignInDialog extends StatefulWidget {
  const _CloudSignInDialog({
    required this.initialClientId,
    required this.clientIdFromBuild,
    required this.initialWorkerUrl,
    required this.workerUrlFromBuild,
    required this.initialSignedIn,
    required this.reason,
    required this.initialError,
    required this.onSignIn,
    required this.onSignInWithWorker,
    required this.onUnlock,
  });

  final String initialClientId;
  final bool clientIdFromBuild;
  final String initialWorkerUrl;
  final bool workerUrlFromBuild;
  final bool initialSignedIn;
  final String? reason;
  final String? initialError;
  final Future<CloudSignInResult> Function(String clientId) onSignIn;
  final Future<bool> Function(String workerUrl)? onSignInWithWorker;
  final Future<String?> Function(String passphrase, bool rememberKey) onUnlock;

  @override
  State<_CloudSignInDialog> createState() => _CloudSignInDialogState();
}

class _CloudSignInDialogState extends State<_CloudSignInDialog> {
  late final TextEditingController _clientId =
      TextEditingController(text: widget.initialClientId);
  late final TextEditingController _workerUrl =
      TextEditingController(text: widget.initialWorkerUrl);
  final _passphrase = TextEditingController();

  late bool _signedIn = widget.initialSignedIn;
  bool _rememberKey = true;
  bool _busy = false;
  bool _showConfig = false;
  late String? _error = widget.initialError;

  bool get _hasConfiguredAuth {
    if (!widget.workerUrlFromBuild &&
        widget.initialWorkerUrl.trim().isNotEmpty) {
      return false;
    }
    return (widget.workerUrlFromBuild &&
            widget.initialWorkerUrl.trim().isNotEmpty) ||
        (widget.clientIdFromBuild && widget.initialClientId.trim().isNotEmpty);
  }

  @override
  void initState() {
    super.initState();
    _showConfig = !_hasConfiguredAuth;
  }

  @override
  void dispose() {
    _clientId.dispose();
    _workerUrl.dispose();
    _passphrase.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    final workerRaw = _workerUrl.text.trim();
    final cid = _clientId.text.trim();
    if (workerRaw.isNotEmpty && widget.onSignInWithWorker != null) {
      final normalized = normalizeWorkerBaseUri(workerRaw);
      if (normalized == null) {
        setState(() => _error =
            context.tr('Cloudflare Worker 地址格式不正确，请填写以 https:// 开头的地址'));
        return;
      }
      setState(() {
        _busy = true;
        _error = null;
      });
      try {
        final redirected =
            await widget.onSignInWithWorker!(normalized.toString());
        if (redirected) return;
        if (cid.isEmpty) {
          if (!mounted) return;
          setState(() {
            _busy = false;
            _error = context.tr(
              '当前网络无法连接 Cloudflare Worker，且未填写 Google Web Client ID 无法降级直连登录。',
            );
          });
          return;
        }
      } on Object catch (e) {
        if (!mounted) return;
        setState(() {
          _busy = false;
          _error = '$e';
        });
        return;
      }
    }

    if (cid.isEmpty) {
      setState(() => _error =
          context.tr('请填写 Google Web Client ID，或填写 Cloudflare Worker 地址'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await widget.onSignIn(cid);
      if (!mounted) return;
      if (res.autoUnlocked) {
        Navigator.of(context).pop(true);
        return;
      }
      if (res.error != null) {
        setState(() {
          _busy = false;
          _error = res.error;
        });
        return;
      }
      if (!res.libraryFound) {
        setState(() {
          _busy = false;
          _error = context.tr(
            'Google Drive 里还没有音匣同步库。'
            '请先在电脑或手机版音匣的「设置 → 同步」里启用 Google Drive 网盘同步并跑完一轮。',
          );
        });
        return;
      }
      setState(() {
        _busy = false;
        _signedIn = true;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  Future<void> _unlock() async {
    final pass = _passphrase.text;
    if (pass.isEmpty || _busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final err = await widget.onUnlock(pass, _rememberKey);
      if (!mounted) return;
      if (err != null) {
        setState(() {
          _busy = false;
          _error = err;
        });
        return;
      }
      Navigator.of(context).pop(true);
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final theme = Theme.of(context);
    final usingWorker =
        _workerUrl.text.trim().isNotEmpty && widget.onSignInWithWorker != null;

    return AlertDialog(
      title: Text(
          _signedIn ? context.tr('输入同步口令') : context.tr('登录 Google Drive')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 440),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.reason ??
                    (_signedIn
                        ? context.tr('已登录 Google Drive，请输入同步口令以解密并同步你的云端曲库。')
                        : context.tr(
                            '登录后可流式播放你 Google Drive 中的音乐，并与电脑/手机双向同步收藏和歌单。不登录也能直接播放本机音频。')),
                style: theme.textTheme.bodyMedium
                    ?.copyWith(color: colors.textSecondary),
              ),
              const SizedBox(height: 16),
              if (!_signedIn) ...[
                if (_showConfig) ...[
                  if (!usingWorker) ...[
                    TextField(
                      controller: _clientId,
                      enabled: !_busy,
                      decoration: InputDecoration(
                        labelText: 'Google Web Client ID',
                        hintText: 'xxxx.apps.googleusercontent.com',
                        helperText:
                            context.tr('未配置 Worker 时必填；刷新后 1 小时内自动保持登录'),
                      ),
                      onSubmitted: (_) => _signIn(),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (widget.onSignInWithWorker != null) ...[
                    TextField(
                      controller: _workerUrl,
                      enabled: !_busy,
                      onChanged: (_) => setState(() {}),
                      decoration: InputDecoration(
                        labelText: context.tr('Cloudflare Worker 地址（可选）'),
                        hintText: 'https://yinxia-oauth.xxx.workers.dev',
                        helperText: context.tr('填写后支持跨天自动续期'),
                      ),
                      onSubmitted: (_) => _signIn(),
                    ),
                    const SizedBox(height: 8),
                  ],
                ] else ...[
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: _busy
                          ? null
                          : () => setState(() => _showConfig = true),
                      child: Text(context.tr('修改登录配置')),
                    ),
                  ),
                ],
              ] else ...[
                TextField(
                  controller: _passphrase,
                  enabled: !_busy,
                  obscureText: true,
                  autofocus: true,
                  decoration: InputDecoration(
                    labelText: context.tr('同步口令'),
                    hintText: context.tr('与电脑 / 手机端一致的同步口令'),
                  ),
                  onSubmitted: (_) => _unlock(),
                ),
                const SizedBox(height: 8),
                CheckboxListTile(
                  value: _rememberKey,
                  onChanged: _busy
                      ? null
                      : (v) => setState(() => _rememberKey = v ?? true),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(context.tr('在这台浏览器记住密钥（下次免输口令）')),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Text(
                  _error!,
                  style:
                      theme.textTheme.bodySmall?.copyWith(color: colors.danger),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.of(context).pop(false),
          child: Text(context.tr('暂不登录')),
        ),
        if (!_signedIn)
          FilledButton.icon(
            onPressed: _busy ? null : _signIn,
            icon: _busy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.cloud_outlined, size: 18),
            label: Text(_busy
                ? context.tr('正在连接…')
                : (usingWorker
                    ? context.tr('登录（自动续期）')
                    : context.tr('登录 Google Drive'))),
          )
        else
          FilledButton(
            onPressed: _busy ? null : _unlock,
            child: _busy
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : Text(context.tr('解锁并同步')),
          ),
      ],
    );
  }
}
