// 设置页「网页访问」卡（design.md §23.3、§23.5；§23.8 第 7 步）：开关、端口、
// 可以打开的地址、配对码、配过对的浏览器。只在 Windows 上摆进设置页（经开关
// 文件 web_access_card.dart）。改设置都走 WebAccessController（它写配置、落盘、
// 现开现关），卡片只看它的状态——所以这里没有自己的 StatefulWidget 之类的状态，
// 配对码的倒计时那一块除外。
import 'dart:async';

import 'package:flutter/services.dart'
    show FilteringTextInputFormatter, LengthLimitingTextInputFormatter;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/webservice/web_access_controller.dart';
import '../../features/webservice/web_access_io.dart'
    show webAccessControllerProvider;
import '../theme/theme.dart';

class WebAccessCard extends ConsumerWidget {
  const WebAccessCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final controller = ref.watch(webAccessControllerProvider);
    if (controller == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => _WebAccessPane(controller: controller),
    );
  }
}

class _WebAccessPane extends StatelessWidget {
  const _WebAccessPane({required this.controller});

  final WebAccessController controller;

  Future<void> _run(BuildContext context, Future<void> Function() op) async {
    try {
      await op();
    } on Object catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('网页访问：{error}', {'error': e}))));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Column(
        children: [
          SwitchListTile(
            value: controller.enabled,
            // 打开：立刻监听（配置里的端口）；关掉：停。重启音匣后照配置里
            // 的开关决定开不开（design.md §23.5「什么时候开」）。
            onChanged: (value) =>
                _run(context, () => controller.setEnabled(value)),
            title: Text(context.tr('网页访问')),
            subtitle: Text(
                context.tr('在同一个局域网里的手机、平板上用浏览器打开音匣：浏览曲库、播放。电脑上的音匣开着时才可用')),
          ),
          if (controller.enabled) ...[
            const Divider(height: 1),
            _status(context),
            _portTile(context),
            _PairingTile(
                controller: controller, onAction: (op) => _run(context, op)),
            ..._clients(context),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              child: Text(
                context.tr('只在家庭局域网里使用，不要把这个端口开放到互联网（没有 HTTPS）。'),
                style: TextStyle(color: YxColors.of(context).textSecondary),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _status(BuildContext context) {
    final colors = YxColors.of(context);
    final secondary = TextStyle(color: colors.textSecondary);
    if (controller.starting) {
      return ListTile(
        dense: true,
        leading: const SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 2)),
        title: Text(context.tr('正在启动…'), style: secondary),
      );
    }
    final problem = controller.problem;
    if (problem != null) {
      return ListTile(
        dense: true,
        leading: Icon(Icons.error_outline, color: colors.danger),
        title: Text(problem, style: TextStyle(color: colors.danger)),
        subtitle: Text(context.tr('换一个端口，或者把开关关掉再打开。'), style: secondary),
      );
    }
    final port = controller.port;
    if (port == null) {
      return ListTile(
        dense: true,
        leading: Icon(Icons.info_outline, color: colors.textSecondary),
        title: Text(context.tr('没有在运行。把开关关掉再打开试一次。'), style: secondary),
      );
    }
    final addresses = controller.addresses;
    return ListTile(
      dense: true,
      leading: Icon(Icons.check_circle_outline, color: colors.primary),
      title: Text(addresses.isEmpty
          ? context.tr('已启动（端口 {port}），但没有找到局域网地址', {'port': port})
          : context.tr('已启动（端口 {port}）。在手机浏览器里打开：', {'port': port})),
      subtitle: addresses.isEmpty
          ? null
          : SelectableText(
              [for (final a in addresses) 'http://$a:$port'].join('\n'),
              style: const TextStyle(fontFamily: 'monospace'),
            ),
    );
  }

  Widget _portTile(BuildContext context) {
    final port = controller.configuredPort;
    return ListTile(
      dense: true,
      title: Text(context.tr('端口')),
      subtitle: Text(
        controller.isRunning
            ? context.tr('改了之后服务换到新端口上重开。')
            : context.tr('1024–65535。'),
        style: TextStyle(color: YxColors.of(context).textSecondary),
      ),
      trailing: SizedBox(
        width: 104,
        child: TextFormField(
          // 端口变了就重建，框里显示的才是夹过范围的值。
          key: ValueKey(port),
          initialValue: '$port',
          keyboardType: TextInputType.number,
          textAlign: TextAlign.right,
          inputFormatters: [
            FilteringTextInputFormatter.digitsOnly,
            LengthLimitingTextInputFormatter(5),
          ],
          decoration: const InputDecoration(
            isDense: true,
            border: OutlineInputBorder(),
            contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          ),
          onFieldSubmitted: (text) {
            final value = int.tryParse(text);
            if (value == null || value == port) return;
            _run(context, () => controller.setPort(value));
          },
        ),
      ),
    );
  }

  List<Widget> _clients(BuildContext context) {
    final clients = controller.clients;
    if (clients.isEmpty) return const [];
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    return [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: Text(context.tr('已配对的浏览器'), style: secondary),
      ),
      for (final client in clients)
        ListTile(
          dense: true,
          leading: const Icon(Icons.devices),
          title: Text(client.name),
          subtitle: Text(
              context.tr('配对于 {time}', {'time': _when(client.pairedAt)}),
              style: secondary),
          trailing: TextButton(
            onPressed: () =>
                _run(context, () => controller.revoke(client.token)),
            child: Text(context.tr('解除')),
          ),
        ),
    ];
  }

  static String _when(DateTime t) {
    final hh = t.hour.toString().padLeft(2, '0');
    final mm = t.minute.toString().padLeft(2, '0');
    return '${t.year}-${t.month}-${t.day} $hh:$mm';
  }
}

/// 配对那一块：没出码时是「出配对码」按钮；出了码显示 6 位数字和倒计时，
/// 到期自动回到按钮（每秒重画一次算剩余时间）。
class _PairingTile extends StatefulWidget {
  const _PairingTile({required this.controller, required this.onAction});

  final WebAccessController controller;
  final Future<void> Function(Future<void> Function()) onAction;

  @override
  State<_PairingTile> createState() => _PairingTileState();
}

class _PairingTileState extends State<_PairingTile> {
  Timer? _ticker;

  WebAccessController get controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _PairingTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTicker();
  }

  /// 有码在显示时每秒重画（倒计时）；没码时不停表。
  void _syncTicker() {
    if (controller.pairingCode != null && _ticker == null) {
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        // 到点了：控制器那边再读就是 null，这一块回到按钮的样子。
        setState(() {});
        if (controller.pairingCode == null) _stopTicker();
      });
    } else if (controller.pairingCode == null) {
      _stopTicker();
    }
  }

  void _stopTicker() {
    _ticker?.cancel();
    _ticker = null;
  }

  @override
  void dispose() {
    _stopTicker();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = YxColors.of(context);
    final secondary = TextStyle(color: colors.textSecondary);
    final code = controller.pairingCode;
    if (code == null) {
      return ListTile(
        dense: true,
        leading: const Icon(Icons.phonelink_setup_outlined),
        title: Text(context.tr('配对新设备')),
        subtitle: Text(
          controller.isRunning
              ? context.tr('手机浏览器打开上面的地址之后，要输入电脑上出的配对码')
              : context.tr('服务开着才能出配对码'),
          style: secondary,
        ),
        trailing: TextButton(
          onPressed: controller.isRunning
              ? () => widget.onAction(() async {
                    controller.issuePairingCode();
                  })
              : null,
          child: Text(context.tr('出配对码')),
        ),
      );
    }
    final left = controller.pairingCodeRemaining ?? Duration.zero;
    final seconds = left.isNegative ? 0 : left.inSeconds;
    final shown = '${code.substring(0, 3)} ${code.substring(3)}';
    return ListTile(
      dense: true,
      leading: const Icon(Icons.phonelink_setup_outlined),
      title: Text(shown,
          style: const TextStyle(
              fontSize: 22, fontWeight: FontWeight.w600, letterSpacing: 2)),
      subtitle: Text(
          context.tr('在手机上输入这个配对码 · {time} 后失效', {
            'time':
                '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}',
          }),
          style: secondary),
      trailing: TextButton(
        onPressed: () => widget.onAction(() async {
          controller.issuePairingCode();
        }),
        child: Text(context.tr('换一个')),
      ),
    );
  }
}
