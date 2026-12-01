// §7.7 系统媒体控制：播放器状态 → MediaState 的映射与推送节流、媒体键 /
// 浮窗按钮 → 播放器动作、浮窗拖进度、封面查询的换曲竞态。原生那一半
// （media_session.cpp 的 SMTC）不在这里测——它只是把字段搬给 WinRT。
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/platform/desktop_host.dart';
import 'package:yinxia/platform/media_controls.dart';
import 'package:yinxia/playback/player_service.dart';

import '../fake_desktop_host.dart';
import '../playback/fake_audio_backend.dart';

Track _track(String id, String title,
        {String artist = '', String album = ''}) =>
    Track(
      id: id,
      rootId: 'r',
      path: '$id.flac',
      contentId: null,
      title: title,
      artist: artist,
      album: album,
      albumArtist: '',
      trackNo: null,
      discNo: null,
      year: null,
      genre: null,
      durationMs: 0,
      bitrate: null,
      sampleRate: null,
      channels: null,
      format: 'flac',
      size: 0,
      mtime: 0,
      coverId: null,
      sourceId: null,
      remoteId: null,
      addedAt: 0,
      rev: 0,
      updatedAt: 0,
      deletedAt: null,
    );

Future<void> _settle() => Future<void>.delayed(Duration.zero);

void main() {
  // FakeDesktopHost 继承真 DesktopHost，构造时挂 MethodCallHandler。
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeDesktopHost host;
  late FakeAudioBackend backend;
  late PlayerService player;
  late Map<String, Future<String?> Function()> covers;

  MediaControlsController build() => MediaControlsController(
        host: host,
        player: player,
        coverPath: (t) => (covers[t.id] ?? () async => null)(),
      );

  setUp(() {
    host = FakeDesktopHost();
    backend = FakeAudioBackend();
    covers = {};
    player = PlayerService(
      backend: backend,
      recordPlay: (_) async {},
      savePosition: (_, __) async {},
      persistSession: (_, __) async {},
      resolvePath: (id) async => '/music/$id.flac',
    );
  });

  tearDown(() async {
    player.dispose();
    await backend.close();
    await host.close();
  });

  test('启动时没东西可播：推一次 closed（媒体键不占着）', () async {
    final media = build();
    await media.start();
    expect(host.media, [MediaState.closed]);
    expect(media.closed, isTrue);
  });

  test('开播后推 playing + 曲目信息 + 封面 + 能切歌', () async {
    covers['a'] = () async => r'C:\covers\a.jpg';
    final media = build();
    await media.start();
    await player.playQueue(['a', 'b']);
    await media.setNowPlaying(_track('a', '晴天', artist: '周杰伦', album: '叶惠美'));
    await _settle();

    final s = host.media.last;
    expect(s.status, MediaStatus.playing);
    expect(s.title, '晴天');
    expect(s.artist, '周杰伦');
    expect(s.album, '叶惠美');
    expect(s.coverPath, r'C:\covers\a.jpg');
    expect(s.canNext, isTrue);
    expect(s.canPrevious, isTrue);
    expect(s.durationMs, 200000);

    await player.toggle();
    await _settle();
    expect(host.media.last.status, MediaStatus.paused);
  });

  test('线上格式：toMap 的键齐全，状态按枚举名', () {
    const s = MediaState(
      status: MediaStatus.paused,
      title: 't',
      artist: 'a',
      album: 'al',
      coverPath: 'c',
      canPrevious: true,
      canNext: false,
      positionMs: 1,
      durationMs: 2,
      rate: 1.5,
    );
    expect(s.toMap(), {
      'status': 'paused',
      'title': 't',
      'artist': 'a',
      'album': 'al',
      'coverPath': 'c',
      'canPrevious': true,
      'canNext': false,
      'positionMs': 1,
      'durationMs': 2,
      'rate': 1.5,
    });
  });

  test('进度 tick 节流：小步不推，满 5s 校一次，跳变立刻推', () async {
    final media = build();
    await media.start();
    await player.playQueue(['a']);
    await _settle();
    final base = host.media.length;

    for (var ms = 250; ms <= 2000; ms += 250) {
      backend.tick(ms);
    }
    await _settle();
    expect(host.media.length, base, reason: '2s 以内的正常前进不跨 channel');

    for (var ms = 2250; ms <= timelineRefreshMs; ms += 250) {
      backend.tick(ms);
    }
    await _settle();
    expect(host.media.length, base + 1, reason: '离上次推送满 5s 校一次');
    expect(host.media.last.positionMs, timelineRefreshMs);

    backend.tick(60000); // seek 前进
    await _settle();
    expect(host.media.length, base + 2);
    expect(host.media.last.positionMs, 60000);

    backend.tick(1000); // seek 倒退
    await _settle();
    expect(host.media.length, base + 3);
  });

  test('启动恢复停在断点：浮窗进度是断点而不是 0（后端不回报位置也一样）', () async {
    final media = build();
    await media.start();
    await player.restoreSession('a', 45000);
    await _settle();
    expect(host.media.last.status, MediaStatus.paused);
    expect(host.media.last.positionMs, 45000);
  });

  test('相邻 tick 恰好前进 seekJumpMs 也算跳变', () async {
    final media = build();
    await media.start();
    await player.playQueue(['a']);
    await _settle();
    final base = host.media.length;
    backend.tick(seekJumpMs);
    await _settle();
    expect(host.media.length, base + 1);
    expect(host.media.last.positionMs, seekJumpMs);
  });

  test('暂停中不按时间校进度', () async {
    final media = build();
    await media.start();
    await player.playQueue(['a']);
    await player.toggle(); // 暂停
    await _settle();
    final base = host.media.length;
    // 暂停时 tick 不该来，真来了（比如后端补报）也只在跳变时推。
    for (var ms = 500; ms <= 8000; ms += 500) {
      backend.tick(ms);
    }
    await _settle();
    expect(host.media.length, base);
  });

  test('媒体键：play/pause 按目标状态判，连按不抖', () async {
    final media = build();
    await media.start();
    await player.playQueue(['a', 'b']);
    await _settle();
    expect(player.status, PlayerStatus.playing);

    host.press(MediaButton.play); // 已经在播：不动
    await _settle();
    expect(player.status, PlayerStatus.playing);

    host.press(MediaButton.pause);
    await _settle();
    expect(player.status, PlayerStatus.paused);

    host.press(MediaButton.pause); // 已经暂停：不动
    await _settle();
    expect(player.status, PlayerStatus.paused);

    host.press(MediaButton.play);
    await _settle();
    expect(player.status, PlayerStatus.playing);

    host.press(MediaButton.stop);
    await _settle();
    expect(player.status, PlayerStatus.paused, reason: 'stop 当暂停（不丢队列）');
  });

  test('媒体键：下一首 / 上一首', () async {
    final media = build();
    await media.start();
    await player.playQueue(['a', 'b']);
    await _settle();

    host.press(MediaButton.next);
    await _settle();
    expect(backend.opened.last, '/music/b.flac');

    host.press(MediaButton.previous);
    await _settle();
    expect(backend.opened.last, '/music/a.flac');
  });

  test('浮窗拖进度：钳在 0..duration；时长未知时忽略', () async {
    final media = build();
    await media.start();

    host.seekTo(1000); // 还没开播，duration 0
    await _settle();
    expect(backend.seeks, isEmpty);

    await player.playQueue(['a']);
    await _settle();
    host.seekTo(30000);
    host.seekTo(999999999);
    host.seekTo(-5);
    await _settle();
    expect(backend.seeks, [30000, 200000, 0]);
  });

  test('封面查得慢时换了曲：旧结果丢掉，不把 A 的封面挂到 B 上', () async {
    final slow = Completer<String?>();
    covers['a'] = () => slow.future;
    covers['b'] = () async => 'b.jpg';
    final media = build();
    await media.start();
    await player.playQueue(['a', 'b']);

    final first = media.setNowPlaying(_track('a', 'A'));
    await media.setNowPlaying(_track('b', 'B'));
    slow.complete('a.jpg');
    await first;
    await _settle();

    expect(host.media.last.title, 'B');
    expect(host.media.last.coverPath, 'b.jpg');
    expect(host.media.where((m) => m.title == 'A'), isEmpty);
  });

  test('封面查询抛错：照常上标题，封面留空', () async {
    covers['a'] = () async => throw StateError('core down');
    final media = build();
    await media.start();
    await player.playQueue(['a']);
    await media.setNowPlaying(_track('a', 'A'));
    expect(host.media.last.title, 'A');
    expect(host.media.last.coverPath, '');
  });

  test('试听（没有库里的曲目）也有个名字', () async {
    final media = build();
    await media.start();
    await player.playStream('http://example.com/x.mp3');
    await _settle();
    // 试听会清空队列——status playing 但 queue 空：能播不能切。
    final s = host.media.last;
    expect(s.status, MediaStatus.playing);
    expect(s.title, '音匣');
    expect(s.canNext, isFalse);
  });

  test('dispose 撤下会话并断开按钮订阅', () async {
    final media = build();
    await media.start();
    await player.playQueue(['a']);
    await _settle();
    await media.dispose();
    expect(host.media.last, MediaState.closed);

    host.press(MediaButton.pause);
    await _settle();
    expect(player.status, PlayerStatus.playing);

    final n = host.media.length;
    await media.dispose(); // 二次 dispose 不重复推
    expect(host.media.length, n);
  });

  test('平台不支持时一切空操作', () async {
    final unsupported = FakeDesktopHost(supported: false);
    addTearDown(unsupported.close);
    final media = MediaControlsController(
        host: unsupported, player: player, coverPath: (_) async => null);
    await media.start();
    await media.setNowPlaying(_track('a', 'A'));
    await media.dispose();
    expect(unsupported.calls, isEmpty);
  });

  // FR-5.6：默认输出设备变了（拔耳机）→ 播放中暂停；没在播不动；开关关着不动。
  test('拔耳机：播放中暂停，暂停时不受影响', () async {
    final media = build();
    await media.start();
    await player.playQueue(['a']);
    expect(player.status, PlayerStatus.playing);

    host.unplugAudio();
    await pumpEventQueue();
    expect(player.status, PlayerStatus.paused);

    // 已经暂停：再插拔一次也不恢复。
    host.unplugAudio();
    await pumpEventQueue();
    expect(player.status, PlayerStatus.paused);
    await media.dispose();
  });

  test('拔耳机暂停可以在设置里关掉', () async {
    var enabled = false;
    final media = MediaControlsController(
      host: host,
      player: player,
      coverPath: (_) async => null,
      pauseOnDeviceChange: () => enabled,
    );
    await media.start();
    await player.playQueue(['a']);
    host.unplugAudio();
    await pumpEventQueue();
    expect(player.status, PlayerStatus.playing); // 关着：不暂停

    enabled = true;
    host.unplugAudio();
    await pumpEventQueue();
    expect(player.status, PlayerStatus.paused);
    await media.dispose();
  });
}
