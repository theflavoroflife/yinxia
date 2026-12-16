// design.md §24.3 / §24.5 / §24.8：静态网页端（GitHub Pages + Google Drive）的
// 登录与同步口令解锁页。支持纯前端 GIS（1 小时内刷新免重登）与 Cloudflare Worker
// （长期静默续期，刷新 / 跨天均免重登）两种模式。
// 纯 Flutter，不依赖 package:web，可在 VM 上写 widget 单测。
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/cloud/cloud_mode.dart';
import '../theme/theme.dart';

/// 登录 Google 后拿到的状态：是否找到同步库、是否已用浏览器里存的密钥自动解锁。
class CloudSignInResult {
  const CloudSignInResult({
    required this.libraryFound,
    this.autoUnlocked = false,
    this.error,
  });

  final bool libraryFound;
  final bool autoUnlocked;
  final String? error;
}

class CloudSetupPage extends StatefulWidget {
  const CloudSetupPage({
    super.key,
    required this.initialClientId,
    required this.clientIdFromBuild,
    required this.onSignIn,
    required this.onUnlock,
    this.initialWorkerUrl = '',
    this.workerUrlFromBuild = false,
    this.onSignInWithWorker,
    this.initialSignedIn = false,
    this.initialError,
    this.onSwitchToLocal,
  });

  /// 预填的 Google Web Client ID（来自编译期常量或上次保存的 localStorage）。
  final String initialClientId;

  /// 是否已由构建期注入 Client ID（是则收起高级配置框，用户直接点登录）。
  final bool clientIdFromBuild;

  /// 预填的 Cloudflare Worker 地址（来自编译期常量或上次保存的 localStorage）。
  final String initialWorkerUrl;

  /// 是否已由构建期注入 Worker 地址（是则默认隐藏配置框，一键跳转登录）。
  final bool workerUrlFromBuild;

  /// 点「登录 Google Drive」（纯前端 GIS 模式）时调：完成 OAuth、读 `library.json`、
  /// 尝试用已存密钥自动解锁。若 [CloudSignInResult.autoUnlocked] 为真，调用方会直接进主界面。
  final Future<CloudSignInResult> Function(String clientId) onSignIn;

  /// 配了 Cloudflare Worker 时点「登录 Google Drive」调：发起同页 OAuth 重定向。
  final Future<void> Function(String workerUrl)? onSignInWithWorker;

  /// 提交同步口令：返回 null 表示解锁并同步成功（调用方进入主界面），非空为错误文案。
  final Future<String?> Function(String passphrase, bool rememberKey) onUnlock;

  /// 已完成 Google 登录（如 Worker 回调回来但浏览器未保存同步密钥）时直接进输口令步骤。
  final bool initialSignedIn;

  /// 启动自动恢复或 OAuth 回调带来的初始错误提示。
  final String? initialError;

  /// 可选：切回本地电脑网页服务配对模式（非 github.io 自托管时提供）。
  final VoidCallback? onSwitchToLocal;

  @override
  State<CloudSetupPage> createState() => _CloudSetupPageState();
}

class _CloudSetupPageState extends State<CloudSetupPage> {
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
    // 如果 localStorage 里保存了手动填过的 Worker 地址（非编译期注入），始终展开配置框，
    // 方便用户在 Worker 不通时一眼看到并清空它。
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
    if (workerRaw.isNotEmpty && widget.onSignInWithWorker != null) {
      final normalized = normalizeWorkerBaseUri(workerRaw);
      if (normalized == null) {
        setState(() => _error = context.tr(
            'Cloudflare Worker 地址格式不正确，请填写以 https:// 开头的地址（如 https://yinxia-oauth.xxx.workers.dev）'));
        return;
      }
      setState(() {
        _busy = true;
        _error = null;
      });
      try {
        await widget.onSignInWithWorker!(normalized.toString());
      } on Object catch (e) {
        if (!mounted) return;
        setState(() {
          _busy = false;
          _error = '$e';
        });
      }
      return;
    }

    final cid = _clientId.text.trim();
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
      if (res.autoUnlocked) return;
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
      }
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
    return Scaffold(
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 460),
            child: Card(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(context.tr('音匣 · Google Drive 网页播放'),
                        style: theme.textTheme.titleLarge),
                    const SizedBox(height: 8),
                    Text(
                      context.tr(
                        '不需要后台服务器，也不用开着电脑。登录后浏览器直接解密你的 Google Drive '
                        '同步库并流式播放音乐，收藏与歌单修改会同步回电脑和手机。',
                      ),
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(color: colors.textSecondary),
                    ),
                    const SizedBox(height: 20),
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
                              labelText: context
                                  .tr('Cloudflare Worker 地址（可选，长期免重复登录）'),
                              hintText: 'https://yinxia-oauth.xxx.workers.dev',
                              helperText: context.tr(
                                  '填写后由 Worker 静默续期 Google 令牌，刷新和跨天均无需重登（不需要填 Client ID）'),
                            ),
                            onSubmitted: (_) => _signIn(),
                          ),
                          const SizedBox(height: 16),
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
                      FilledButton.icon(
                        onPressed: _busy ? null : _signIn,
                        icon: _busy
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child:
                                    CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.cloud_outlined, size: 18),
                        label: Text(_busy
                            ? context.tr('正在连接…')
                            : (usingWorker
                                ? context.tr('登录 Google Drive（自动续期）')
                                : context.tr('登录 Google Drive'))),
                      ),
                    ] else ...[
                      Text(context.tr('已登录 Google Drive，请输入同步口令解锁曲库：'),
                          style: theme.textTheme.bodyMedium),
                      const SizedBox(height: 12),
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
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          FilledButton(
                            onPressed: _busy ? null : _unlock,
                            child: _busy
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                        strokeWidth: 2),
                                  )
                                : Text(context.tr('解锁并进入音匣')),
                          ),
                          const SizedBox(width: 12),
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => setState(() {
                                      _signedIn = false;
                                      _error = null;
                                    }),
                            child: Text(context.tr('返回')),
                          ),
                        ],
                      ),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 16),
                      Text(
                        _error!,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: colors.danger),
                      ),
                    ],
                    if (widget.onSwitchToLocal != null) ...[
                      const SizedBox(height: 16),
                      const Divider(),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          onPressed: _busy ? null : widget.onSwitchToLocal,
                          child: Text(context.tr('改连电脑上的音匣（局域网配对）')),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
