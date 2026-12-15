// design.md §24.3 / §24.5：静态网页端（GitHub Pages + Google Drive）的登录与
// 同步口令解锁页。纯 Flutter，不依赖 package:web，可在 VM 上写 widget 单测。
import 'package:material_ui/material_ui.dart';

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
    this.onSwitchToLocal,
  });

  /// 预填的 Google Web Client ID（来自编译期常量或上次保存的 localStorage）。
  final String initialClientId;

  /// 是否已由构建期注入 Client ID（是则收起高级配置框，用户直接点登录）。
  final bool clientIdFromBuild;

  /// 点「登录 Google Drive」时调：完成 OAuth、读 `library.json`、尝试用已存密钥自动解锁。
  /// 若 [CloudSignInResult.autoUnlocked] 为真，调用方会直接切换进主界面。
  final Future<CloudSignInResult> Function(String clientId) onSignIn;

  /// 提交同步口令：返回 null 表示解锁并同步成功（调用方进入主界面），非空为错误文案。
  final Future<String?> Function(String passphrase, bool rememberKey) onUnlock;

  /// 可选：切回本地电脑网页服务配对模式（非 github.io 自托管时提供）。
  final VoidCallback? onSwitchToLocal;

  @override
  State<CloudSetupPage> createState() => _CloudSetupPageState();
}

class _CloudSetupPageState extends State<CloudSetupPage> {
  late final TextEditingController _clientId =
      TextEditingController(text: widget.initialClientId);
  final _passphrase = TextEditingController();

  bool _signedIn = false;
  bool _rememberKey = true;
  bool _busy = false;
  bool _showClientId = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _showClientId =
        !widget.clientIdFromBuild || widget.initialClientId.trim().isEmpty;
  }

  @override
  void dispose() {
    _clientId.dispose();
    _passphrase.dispose();
    super.dispose();
  }

  Future<void> _signIn() async {
    final cid = _clientId.text.trim();
    if (cid.isEmpty) {
      setState(() => _error = '请先填写 Google OAuth「Web 应用」Client ID');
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
          _error = 'Google Drive 里还没有音匣同步库。'
              '请先在电脑或手机版音匣的「设置 → 同步」里启用 Google Drive 网盘同步并跑完一轮。';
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
                    Text('音匣 · Google Drive 网页播放',
                        style: theme.textTheme.titleLarge),
                    const SizedBox(height: 8),
                    Text(
                      '不需要后台服务器，也不用开着电脑。登录后浏览器直接解密你的 Google Drive '
                      '同步库并流式播放音乐，收藏与歌单修改会同步回电脑和手机。',
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(color: colors.textSecondary),
                    ),
                    const SizedBox(height: 20),
                    if (!_signedIn) ...[
                      if (_showClientId) ...[
                        TextField(
                          controller: _clientId,
                          enabled: !_busy,
                          decoration: const InputDecoration(
                            labelText: 'Google Web Client ID',
                            hintText: 'xxxx.apps.googleusercontent.com',
                            helperText: '在 Google Cloud 控制台创建「Web 应用」OAuth 客户端，'
                                '并把当前站点来源加入「已获授权的 JavaScript 来源」',
                          ),
                          onSubmitted: (_) => _signIn(),
                        ),
                        const SizedBox(height: 16),
                      ] else ...[
                        Align(
                          alignment: Alignment.centerRight,
                          child: TextButton(
                            onPressed: _busy
                                ? null
                                : () => setState(() => _showClientId = true),
                            child: const Text('修改 Client ID'),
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
                        label: Text(_busy ? '正在连接…' : '登录 Google Drive'),
                      ),
                    ] else ...[
                      Text('已登录 Google Drive，请输入同步口令解锁曲库：',
                          style: theme.textTheme.bodyMedium),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _passphrase,
                        enabled: !_busy,
                        obscureText: true,
                        autofocus: true,
                        decoration: const InputDecoration(
                          labelText: '同步口令',
                          hintText: '与电脑 / 手机端一致的同步口令',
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
                        title: const Text('在这台浏览器记住密钥（下次免输口令）'),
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
                                : const Text('解锁并进入音匣'),
                          ),
                          const SizedBox(width: 12),
                          TextButton(
                            onPressed: _busy
                                ? null
                                : () => setState(() {
                                      _signedIn = false;
                                      _error = null;
                                    }),
                            child: const Text('返回'),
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
                          child: const Text('改连电脑上的音匣（局域网配对）'),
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
