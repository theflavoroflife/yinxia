// 启用网盘同步的向导（design.md §19.10.3 / §19.14）：选同步位置 → 看位置上
// 有没有现成的同步库 → 创建（口令输两遍）/ 加入（输它的口令）/ 本机已有库
// 就直接铺过去。
//
// 位置上的 library.json 是明文的，先探一遍再决定走哪条路：
//   · 选的位置上都没有：本机也没加入过 → 创建；本机已加入 → 铺过去（adopt）
//   · 只有一套别人的库 → 加入（口令）；可以改成「创建新的」覆盖它（要确认）
//   · 不止一套 → 提示只留一套，或创建新的全部覆盖
// 「重新创建」（recreate）跳过探测直接走创建。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:yinxia/l10n/yx_l10n.dart';

import '../../features/sources/storage_provider.dart';
import '../../features/sync/mailbox_locations.dart';
import '../../features/sync/mailbox_setup.dart';
import '../../features/sync/providers.dart';
import '../theme/theme.dart';

/// 向导关掉时带回给设置卡的东西。
class SyncWizardResult {
  const SyncWizardResult({
    required this.done,
    this.openSources = false,
    this.note,
  });

  /// 同步库已经建好 / 加入。
  final bool done;

  /// 一个存储账号都没有，用户点了「去连接」。
  final bool openSources;

  /// 做成了但有要说的（哪个位置没铺上）。
  final String? note;
}

enum _Step { locations, passphrase, running }

enum _Path { create, join }

/// 最短口令长度（核心也查）。
const kSyncPassphraseMin = 8;

class SyncWizard extends ConsumerStatefulWidget {
  const SyncWizard({super.key, this.recreate = false});

  /// 「重新创建同步库」（忘了口令）：不探测，直接建一个新的覆盖所选位置。
  final bool recreate;

  @override
  ConsumerState<SyncWizard> createState() => _SyncWizardState();
}

class _SyncWizardState extends ConsumerState<SyncWizard> {
  List<SyncLocation>? _locations;
  bool _loadFailed = false;
  final Set<String> _selected = {};
  String? _error;

  /// 探测结果：位置 id → 那里的 libraryId（null = 没有 library.json）。
  final Map<String, String?> _probed = {};
  final Map<String, String> _probeErrors = {};
  bool _probing = false;
  String? _mineId;

  _Step _step = _Step.locations;
  _Path _path = _Path.create;
  bool _overwriteConfirmed = false;

  late final TextEditingController _pass;
  late final TextEditingController _pass2;
  bool _showPass = false;

  @override
  void initState() {
    super.initState();
    _pass = TextEditingController();
    _pass2 = TextEditingController();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _load();
    });
  }

  @override
  void dispose() {
    _pass.dispose();
    _pass2.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    List<SyncLocation> locations;
    String? mine;
    try {
      final source = ref.read(mailboxLocationsProvider);
      locations = await source.locations(includeUnused: true);
      mine = await ref.read(mailboxSetupProvider).currentLibraryJson();
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _locations = const [];
        _loadFailed = true;
        _error = context.tr('读取存储账号失败：{error}', {'error': _describe(e)});
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _locations = locations;
      _mineId = mine == null ? null : MailboxSetup.libraryIdOf(mine);
      // 默认勾上账号上已经标了「用于同步」的；一个都没有就勾上所有能写的。
      final marked = locations.where((l) => l.useForSync && l.writable);
      for (final loc
          in marked.isNotEmpty ? marked : locations.where((l) => l.writable)) {
        _selected.add(loc.id);
      }
    });
  }

  List<SyncLocation> get _chosen => [
        for (final loc in _locations ?? const <SyncLocation>[])
          if (_selected.contains(loc.id)) loc,
      ];

  void _toggle(SyncLocation loc, bool? value) {
    setState(() {
      if (value == true) {
        _selected.add(loc.id);
      } else {
        _selected.remove(loc.id);
      }
      _error = null;
    });
  }

  /// 「下一步」：把还没探过的位置探一遍，再定走哪条路。
  Future<void> _next() async {
    final setup = ref.read(mailboxSetupProvider);
    setState(() {
      _probing = true;
      _error = null;
    });
    // 上次连不上的这次重试；探到了的不再探。
    for (final loc in _chosen) {
      if (_probed.containsKey(loc.id)) continue;
      _probeErrors.remove(loc.id);
      try {
        final json = await setup.libraryJsonAt(loc);
        _probed[loc.id] = json == null ? null : MailboxSetup.libraryIdOf(json);
      } on Object catch (e) {
        _probeErrors[loc.id] = _describe(e);
      }
    }
    if (!mounted) return;
    // 只看这次选中的位置；没选的不算。
    final foreign = <String>{
      for (final loc in _chosen)
        if (_probed[loc.id] case final id? when id != _mineId) id,
    };
    setState(() => _probing = false);
    if (_chosen.any((l) => _probeErrors.containsKey(l.id))) {
      setState(
          () => _error = context.tr('有同步位置连不上，没法确认上面有没有同步数据。稍后再试，或先取消勾选它。'));
      return;
    }
    if (widget.recreate) {
      _goPassphrase(_Path.create);
      return;
    }
    if (foreign.length > 1) {
      setState(() => _error =
          context.tr('所选位置上的同步库不属于同一套。只保留要加入的那几个再继续；或者创建新的（会覆盖这些位置上已有的同步数据）。'));
      return;
    }
    if (foreign.isNotEmpty) {
      _goPassphrase(_Path.join);
      return;
    }
    if (_mineId != null) {
      await _adopt();
      return;
    }
    _goPassphrase(_Path.create);
  }

  void _goPassphrase(_Path path) {
    setState(() {
      _path = path;
      _step = _Step.passphrase;
      _error = null;
    });
  }

  /// 本机已在库里、位置上没有别的库：把本机那份 library.json 铺过去。
  Future<void> _adopt() async {
    setState(() {
      _step = _Step.running;
      _error = null;
    });
    try {
      final failed =
          await ref.read(mailboxSetupProvider).propagateLibraryJson(_chosen);
      await _persistToggles();
      if (!mounted) return;
      Navigator.pop(
          context,
          SyncWizardResult(
              done: true,
              note: failed.isEmpty
                  ? null
                  : context.tr(
                      '{names}上没有铺上同步库（连不上，或那里是另一套同步数据），暂时不通过它同步',
                      {
                        'names': failed
                            .map((l) =>
                                context.tr('「{name}」', {'name': l.displayName}))
                            .join(context.tr('、')),
                      },
                    )));
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _step = _Step.locations;
        _error = _describe(e);
      });
    }
  }

  /// 口令那一步的「创建 / 加入」。
  Future<void> _finish() async {
    final pass = _pass.text;
    if (_path == _Path.create) {
      if (pass.length < kSyncPassphraseMin) {
        setState(() =>
            _error = context.tr('口令至少 {min} 位', {'min': kSyncPassphraseMin}));
        return;
      }
      if (pass != _pass2.text) {
        setState(() => _error = context.tr('两遍口令不一样'));
        return;
      }
    }
    if (pass.isEmpty) {
      setState(() => _error = context.tr('先输入口令'));
      return;
    }
    final overwrites = _overwritesSomething;
    if (_path == _Path.create && overwrites && !_overwriteConfirmed) {
      setState(() => _error = context.tr('创建新的会覆盖位置上已有的同步数据，先勾上确认'));
      return;
    }
    setState(() {
      _step = _Step.running;
      _error = null;
    });
    try {
      final setup = ref.read(mailboxSetupProvider);
      if (_path == _Path.join) {
        final ok = await setup.join(pass, _chosen);
        if (!ok) {
          if (!mounted) return;
          setState(() {
            _step = _Step.passphrase;
            _error = context.tr('口令不对');
          });
          return;
        }
        // 位置上没库的那些（加入时新勾的）顺手铺上。
        final failed = await setup.propagateLibraryJson(_chosen);
        await _persistToggles();
        if (!mounted) return;
        Navigator.pop(
            context,
            SyncWizardResult(
                done: true,
                note: failed.isEmpty
                    ? null
                    : context.tr('「{names}」暂时没铺上同步库', {
                        'names': failed
                            .map((l) => l.displayName)
                            .join(context.tr('、')),
                      })));
      } else {
        await setup.create(pass, _chosen);
        await _persistToggles();
        if (!mounted) return;
        Navigator.pop(context, const SyncWizardResult(done: true));
      }
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _step = _Step.passphrase;
        _error = _describe(e);
      });
    }
  }

  /// 创建会不会覆盖位置上别人的库（或本机原来的）。
  bool get _overwritesSomething =>
      _chosen.any((l) => (_probed[l.id] ?? '').isNotEmpty) || widget.recreate;

  /// 把勾选写回账号的「用作同步位置」。
  Future<void> _persistToggles() async {
    final toggle = ref.read(syncLocationToggleProvider);
    for (final loc in _locations ?? const <SyncLocation>[]) {
      final want = _selected.contains(loc.id);
      if (want != loc.useForSync) await toggle(loc, want);
    }
  }

  static String _describe(Object e) => switch (e) {
        StorageException(:final message) => message,
        MailboxSetupException(:final message) => message,
        _ => '$e',
      };

  @override
  Widget build(BuildContext context) {
    final secondary = TextStyle(color: YxColors.of(context).textSecondary);
    final danger = TextStyle(color: YxColors.of(context).danger);
    final title = switch (_step) {
      _Step.locations =>
        widget.recreate ? context.tr('重新创建同步库') : context.tr('启用同步'),
      _Step.passphrase => switch (_path) {
          _Path.create => context.tr('创建同步库'),
          _Path.join => context.tr('加入同步库'),
        },
      _Step.running => context.tr('正在设置…'),
    };
    return AlertDialog(
      title: Text(title),
      content: SizedBox(
        width: 480,
        child: switch (_step) {
          _Step.locations => _locationsStep(secondary, danger),
          _Step.passphrase => _passphraseStep(secondary, danger),
          _Step.running => Padding(
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 12),
                  Text(context.tr('正在从口令算出密钥，可能要一两秒…')),
                ],
              ),
            ),
        },
      ),
      actions: [
        TextButton(
          onPressed:
              _step == _Step.running ? null : () => Navigator.pop(context),
          child: Text(context.tr('取消')),
        ),
        if (_step == _Step.locations) ..._locationActions(),
        if (_step == _Step.passphrase) ...[
          TextButton(
            onPressed: _back,
            child: Text(context.tr('上一步')),
          ),
          FilledButton(
            onPressed: _finish,
            child: Text(
                _path == _Path.create ? context.tr('创建') : context.tr('加入')),
          ),
        ],
      ],
    );
  }

  List<Widget> _locationActions() {
    if (_loadFailed) return const [];
    if ((_locations ?? const <SyncLocation>[]).isEmpty) {
      return [
        FilledButton(
          onPressed: () => Navigator.pop(
              context, const SyncWizardResult(done: false, openSources: true)),
          child: Text(context.tr('去连接存储账号')),
        ),
      ];
    }
    return [
      FilledButton(
        onPressed: _selected.isEmpty || _probing ? null : _next,
        child: Text(_probing ? context.tr('正在查看…') : context.tr('下一步')),
      ),
    ];
  }

  void _back() {
    _pass.clear();
    _pass2.clear();
    setState(() {
      _step = _Step.locations;
      _error = null;
    });
  }

  Widget _locationsStep(TextStyle secondary, TextStyle danger) {
    final locations = _locations;
    if (locations == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 16),
        child: CircularProgressIndicator(),
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.recreate
              ? context.tr('会建一个新的同步库并覆盖所选位置上已有的同步数据。其他设备要用新口令重新加入。')
              : context.tr(
                  '选一处或几处网盘 / NAS 放同步数据。每台设备都连这里交换加密的收藏、歌单和播放记录，不经过任何第三方服务器。'),
          style: secondary,
        ),
        const SizedBox(height: 12),
        if (locations.isEmpty && !_loadFailed)
          Text(context.tr('还没有连接存储账号。先在「音乐源」里连接 WebDAV 或 NAS。'),
              style: secondary)
        else if (locations.isNotEmpty)
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final loc in locations)
                    CheckboxListTile(
                      value: _selected.contains(loc.id),
                      // 不能写的网盘（比如升级前连的 Google Drive，要重新授权）
                      // 先勾不了；没在本机授权的也先勾不了。
                      onChanged:
                          loc.writable ? (value) => _toggle(loc, value) : null,
                      controlAffinity: ListTileControlAffinity.leading,
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      secondary: Icon(
                          switch (loc.kind) {
                            'gdrive' => Icons.cloud_outlined,
                            'baidu' => Icons.folder_special_outlined,
                            _ => Icons.dns_outlined,
                          },
                          size: 20,
                          color: YxColors.of(context).textSecondary),
                      title: Text(loc.displayName),
                      subtitle: Text(
                        [
                          switch (loc.kind) {
                            'gdrive' => 'Google Drive',
                            'webdav' => 'WebDAV',
                            'baidu' => context.tr('百度网盘'),
                            _ => context.tr('远程音乐源'),
                          },
                          if (!loc.writable)
                            loc.provider == null
                                ? context.tr('需要先在本机授权')
                                : (loc.provider!.writeBlocked?.message ??
                                    context.tr('这个网盘还不能写入，暂时不能当同步位置'))
                          else if (_probeErrors.containsKey(loc.id))
                            context.tr(
                                '连不上：{error}', {'error': _probeErrors[loc.id]})
                          else if (_probed[loc.id] != null)
                            context.tr('已有同步库')
                          else if (_probed.containsKey(loc.id))
                            context.tr('还没有同步库'),
                        ].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ),
          ),
        if (_probing) ...[
          const SizedBox(height: 8),
          const LinearProgressIndicator(minHeight: 2),
        ],
        if (_error case final message?) ...[
          const SizedBox(height: 8),
          Text(message, style: danger),
        ],
      ],
    );
  }

  Widget _passphraseStep(TextStyle secondary, TextStyle danger) {
    final create = _path == _Path.create;
    final overwrites = _overwritesSomething;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            create
                ? overwrites
                    ? context.tr('所选位置上已经有同步数据。新的同步库会覆盖它；之前用旧口令加入的设备要重新加入。')
                    : context.tr('口令用来加密同步数据，不会上传。其他设备用同一个口令加入。')
                : context.tr('输入这个同步库的口令。'),
            style: secondary,
          ),
          if (!create && _mineId != null) ...[
            const SizedBox(height: 8),
            Text(context.tr('本机已经在另一个同步库里。加入后本机会换到这个库，收藏和歌单本身不变。'),
                style: danger),
          ],
          const SizedBox(height: 12),
          TextField(
            controller: _pass,
            autofocus: true,
            obscureText: !_showPass,
            enabled: _step == _Step.passphrase,
            decoration: InputDecoration(
              labelText: context.tr('口令'),
              isDense: true,
              suffixIcon: IconButton(
                tooltip: _showPass ? context.tr('隐藏口令') : context.tr('显示口令'),
                icon: Icon(_showPass ? Icons.visibility_off : Icons.visibility,
                    size: 18),
                onPressed: () => setState(() => _showPass = !_showPass),
              ),
            ),
            onSubmitted: (_) => _finish(),
          ),
          if (create) ...[
            const SizedBox(height: 8),
            TextField(
              controller: _pass2,
              obscureText: !_showPass,
              enabled: _step == _Step.passphrase,
              decoration:
                  InputDecoration(labelText: context.tr('再输一遍'), isDense: true),
              onSubmitted: (_) => _finish(),
            ),
          ],
          if (create && overwrites) ...[
            const SizedBox(height: 8),
            CheckboxListTile(
              value: _overwriteConfirmed,
              onChanged: (v) => setState(() => _overwriteConfirmed = v == true),
              controlAffinity: ListTileControlAffinity.leading,
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(context.tr('我知道会覆盖这些位置上已有的同步数据')),
            ),
          ],
          if (create) ...[
            const SizedBox(height: 8),
            Text(context.tr('忘了口令只能重新创建同步库。'), style: secondary),
          ],
          if (!create) ...[
            const SizedBox(height: 4),
            TextButton(
              onPressed: () => _goPassphrase(_Path.create),
              child: Text(context.tr('改为创建新的同步库')),
            ),
          ],
          if (_error case final message?) ...[
            const SizedBox(height: 8),
            Text(message, style: danger),
          ],
        ],
      ),
    );
  }
}
