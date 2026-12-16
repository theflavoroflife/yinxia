// 网页入口在主界面之前可能要先给的两页（design.md §23.3「配对」、§23.4「网页入口
// 怎么起来」）：配对页、连不上电脑的页。
//
// 只管界面。做了什么由交进来的回调决定（提交配对码、配好了 / 重试时重新进一次
// 页面），网页入口（web_main.dart）把它们接到配对协议上；用例里给假的回调
// （test/ui/web/startup_pages_test.dart）。
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/l10n/yx_l10n.dart';

import '../../core/web/web_session.dart';
import '../theme/theme.dart';

/// 配对页：把电脑上的音匣给出的 6 位配对码填进来。
class PairingPage extends StatefulWidget {
  const PairingPage({
    super.key,
    required this.address,
    required this.onSubmit,
    required this.reload,
    this.autofocus = true,
  });

  /// 现在连的是哪台电脑的哪个端口（如 `192.168.1.5:8730`），写在页面上——地址栏
  /// 里敲错了的时候，用户得知道自己连的是哪里。
  final String address;

  /// 拿配对码换会话。[name] 是这台浏览器在电脑那边「已配对的浏览器」名单里的
  /// 名字（空串 = 让那一头用它的缺省）。
  final Future<PairOutcome> Function(String code, String name) onSubmit;

  /// 配好了之后调：重新进一次页面（这时会话的 cookie 已经有了，进来就是主界面）。
  final VoidCallback reload;

  /// 光标一开始就在配对码框里。用例里关掉（用不着，也省得和焦点纠缠）。
  final bool autofocus;

  @override
  State<PairingPage> createState() => _PairingPageState();
}

class _PairingPageState extends State<PairingPage> {
  final _code = TextEditingController();
  final _name = TextEditingController();

  bool _busy = false;
  PairOutcome? _outcome;

  @override
  void dispose() {
    _code.dispose();
    _name.dispose();
    super.dispose();
  }

  bool get _codeReady => pairingCodePattern.hasMatch(_code.text);

  Future<void> _submit() async {
    if (!_codeReady || _busy) return;
    setState(() {
      _busy = true;
      _outcome = null;
    });
    final outcome = await widget.onSubmit(_code.text, _name.text.trim());
    if (!mounted) return;
    if (outcome == PairOutcome.ok) {
      // 这台浏览器配对好了：重新进来就是主界面（网页入口启动时再问一次
      // 「配对过没有」）。
      widget.reload();
      return;
    }
    setState(() {
      _busy = false;
      _outcome = outcome;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final theme = Theme.of(context);
    return _GatewayFrame(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(context.tr('和电脑上的音匣配对'), style: theme.textTheme.titleLarge),
          const SizedBox(height: 12),
          Text(
            context.tr(
              '在电脑上的音匣里打开「设置 → 网页访问 → 配对新设备」，'
              '把那里的 6 位数字填进来。配对码 5 分钟内有效。',
            ),
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: colors.textSecondary),
          ),
          const SizedBox(height: 20),
          TextField(
            controller: _code,
            autofocus: widget.autofocus,
            keyboardType: TextInputType.number,
            textAlign: TextAlign.center,
            style: theme.textTheme.headlineSmall
                ?.copyWith(letterSpacing: 8, fontWeight: FontWeight.w600),
            inputFormatters: [
              FilteringTextInputFormatter.digitsOnly,
              LengthLimitingTextInputFormatter(6),
            ],
            decoration: InputDecoration(hintText: context.tr('6 位配对码')),
            onSubmitted: (_) => _submit(),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _name,
            decoration: InputDecoration(
              labelText: context.tr('这台设备的名字（可选）'),
              helperText: context.tr('显示在电脑上「已配对的浏览器」的名单里'),
              hintText: context.tr('浏览器'),
            ),
            onSubmitted: (_) => _submit(),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              FilledButton(
                onPressed: _codeReady && !_busy ? _submit : null,
                child: _busy
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(context.tr('配对')),
              ),
              const SizedBox(width: 16),
              Expanded(child: _outcomeMessage(colors)),
            ],
          ),
          const SizedBox(height: 20),
          Text(context.tr('现在连的是：{address}', {'address': widget.address}),
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: colors.textTertiary)),
        ],
      ),
    );
  }

  /// 没配成的几种原因（[PairOutcome]）。提交中和配好了的时候没有话说。
  Widget _outcomeMessage(YxPalette colors) {
    final outcome = _outcome;
    if (outcome == null || _busy) return const SizedBox.shrink();
    final (String text, bool isBlast) = switch (outcome) {
      PairOutcome.rejected => (
          context.tr('配对码不对，或者已经过期。在电脑上出一个新的再试。'),
          true,
        ),
      PairOutcome.blocked => (context.tr('输错的次数太多了，一分钟后再试。'), true),
      PairOutcome.failed || PairOutcome.ok => (
          context.tr('没配成：连不上电脑上的音匣。'),
          false
        ),
    };
    return Text(
      text,
      style: Theme.of(context)
          .textTheme
          .bodySmall
          ?.copyWith(color: isBlast ? colors.danger : colors.textSecondary),
    );
  }
}

/// 连不上电脑上的音匣：电脑没开、「网页访问」没打开、不在这个网络上，或者那个
/// 地址上开的不是音匣。
class UnreachablePage extends StatelessWidget {
  const UnreachablePage({
    super.key,
    required this.address,
    required this.onRetry,
    this.onUseGoogleDrive,
  });

  /// 见 [PairingPage.address]。
  final String address;

  /// 「重试」：重新进一次页面。
  final VoidCallback onRetry;

  /// 可选：切到「Google Drive 静态云端模式」（design.md §24.5）。
  final VoidCallback? onUseGoogleDrive;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final theme = Theme.of(context);
    return _GatewayFrame(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(context.tr('连不上电脑上的音匣'), style: theme.textTheme.titleLarge),
          const SizedBox(height: 12),
          Text(
            context.tr(
              '确认这几件事：电脑上的音匣开着；它的设置里「网页访问」是打开的；'
              '这台设备和电脑在同一个网络里。',
            ),
            style: theme.textTheme.bodyMedium
                ?.copyWith(color: colors.textSecondary),
          ),
          const SizedBox(height: 8),
          Text(context.tr('现在连的是：{address}', {'address': address}),
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: colors.textTertiary)),
          const SizedBox(height: 20),
          Wrap(
            spacing: 12,
            runSpacing: 8,
            children: [
              FilledButton(onPressed: onRetry, child: Text(context.tr('重试'))),
              if (onUseGoogleDrive != null)
                OutlinedButton(
                  onPressed: onUseGoogleDrive,
                  child: Text(context.tr('直连 Google Drive 曲库')),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 两页共用的样子：底色上居中一张卡片，手机上贴边留白，宽屏上最宽 400。
class _GatewayFrame extends StatelessWidget {
  const _GatewayFrame({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    return Scaffold(
      backgroundColor: colors.background,
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Card(
              color: colors.card,
              elevation: 0,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(color: colors.divider),
              ),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: child,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
