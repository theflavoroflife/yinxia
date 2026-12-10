// §6.3 / §10.2 的「队列/播放模式」用例清单：四种模式的 next/previous、
// 随机可回退、首曲 previous 环绕、3 秒规则。纯逻辑，不碰 DLL 也不碰
// media_kit——PlayerService 的行为测试在它落地时另算。
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';

import 'package:yinxia/playback/playback_queue.dart';

void main() {
  group('PlaybackQueue', () {
    test('playQueue 从点击的那行开始（§6.3 整视图入队）', () {
      final q = PlaybackQueue();
      q.playQueue(['a', 'b', 'c'], startIndex: 1);
      expect(q.currentId, 'b');
      expect(q.ids, ['a', 'b', 'c']); // 入队顺序即视图顺序。
    });

    test('空队列 next/previous 都安全', () {
      final q = PlaybackQueue();
      expect(q.currentId, isNull);
      expect(q.next(), isFalse);
      expect(q.previous(), PreviousOutcome.restartedCurrent);
    });

    test('sequential：播到末尾 next 返回 false 且停在末曲', () {
      final q = PlaybackQueue()..playQueue(['a', 'b']);
      expect(q.currentId, 'a');
      expect(q.next(), isTrue);
      expect(q.currentId, 'b');
      expect(q.next(), isFalse);
      expect(q.currentId, 'b'); // 没动，等 PlayerService 停播。
    });

    test('sequential：previous 在队首回本曲开头（不环绕）', () {
      final q = PlaybackQueue()..playQueue(['a', 'b']);
      expect(q.previous(), PreviousOutcome.restartedCurrent);
      expect(q.currentId, 'a');
    });

    test('repeatAll：末尾 next 环绕回首曲', () {
      final q = PlaybackQueue()
        ..mode = PlayMode.repeatAll
        ..playQueue(['a', 'b']);
      q.next();
      expect(q.currentId, 'b');
      expect(q.next(), isTrue);
      expect(q.currentId, 'a');
    });

    test('repeatAll：首曲 previous 环绕到末曲（§10.2）', () {
      final q = PlaybackQueue()
        ..mode = PlayMode.repeatAll
        ..playQueue(['a', 'b', 'c']);
      expect(q.previous(), PreviousOutcome.steppedToEarlier);
      expect(q.currentId, 'c');
    });

    test('repeatOne：自然播完重播本曲，手动 next 前进', () {
      final q = PlaybackQueue()
        ..mode = PlayMode.repeatOne
        ..playQueue(['a', 'b']);
      expect(q.next(auto: true), isTrue);
      expect(q.currentId, 'a'); // 单曲循环，还是它。
      expect(q.next(), isTrue);
      expect(q.currentId, 'b'); // 手动 ⏭ 总是前进。
      expect(q.next(auto: true), isTrue);
      expect(q.currentId, 'b'); // 到 b 了照样循环 b。
      // 末曲 + 循环模式：继续环绕。
      expect(q.next(), isTrue);
      expect(q.currentId, 'a');
    });

    test('shuffle：序列保存、previous 原路回退（随机可回退，§10.2）', () {
      // 固定种子：洗牌序确定，断言才有意义。种子只影响顺序，不影响
      // 「可回退」这条性质本身。
      final q = PlaybackQueue(random: Random(42))
        ..mode = PlayMode.shuffle
        ..playQueue(['a', 'b', 'c', 'd', 'e']);
      final first = q.currentId!;
      // 先沿序列前进几步，记下路径。
      final path = <String>[first];
      for (var i = 0; i < 4; i++) {
        expect(q.next(), isTrue);
        path.add(q.currentId!);
      }
      // 原路退回：每一步 previous 都踩回来时的脚印。
      for (var i = path.length - 2; i >= 0; i--) {
        expect(q.previous(), PreviousOutcome.steppedToEarlier);
        expect(q.currentId, path[i]);
      }
      expect(q.currentId, first);
    });

    test('shuffle：切到洗牌时当前曲保持在序列首位（不打断）', () {
      final q = PlaybackQueue()..playQueue(['a', 'b', 'c', 'd', 'e']);
      q.next();
      q.next(); // 播到 c。
      expect(q.currentId, 'c');
      q.mode = PlayMode.shuffle;
      expect(q.currentId, 'c', reason: '切模式不能换掉正在播的歌');
      // 序列首位确实是当前曲：队首 previous 环绕到序列末尾后，一路
      // previous 退回队首应回到 c（注意从末尾再 next 会触发「一轮播完
      // 重洗」，那条路不归这个用例管）。
      expect(q.previous(), PreviousOutcome.steppedToEarlier); // 环绕到末尾。
      for (var i = 0; i < 4; i++) {
        expect(q.previous(), PreviousOutcome.steppedToEarlier);
      }
      expect(q.currentId, 'c');
    });

    test('shuffle：一轮播完重新洗牌继续（不重复首曲豁免逻辑除外）', () {
      final q = PlaybackQueue(random: Random(7))
        ..mode = PlayMode.shuffle
        ..playQueue(['a', 'b', 'c']);
      final played = <String>{};
      for (var i = 0; i < 6; i++) {
        played.add(q.currentId!);
        expect(q.next(auto: true), isTrue);
      }
      // 三首都播过（第一轮覆盖全列表）。
      expect(played, containsAll(['a', 'b', 'c']));
    });

    test('shuffle 切回 sequential：回列表顺序，当前曲不变', () {
      final q = PlaybackQueue(random: Random(1))
        ..mode = PlayMode.shuffle
        ..playQueue(['a', 'b', 'c', 'd', 'e']);
      q.next(); // 序列第 2 首（洗牌后的）。
      final current = q.currentId!;
      q.mode = PlayMode.sequential;
      expect(q.currentId, current);
      // 之后的前进按列表顺序走。不赌 Random(1) 的具体洗牌序：只断言
      // 「有下一首就前进到列表里的下一首，末尾就停」。
      final list = ['a', 'b', 'c', 'd', 'e'];
      final i = list.indexOf(current);
      final hasNext = i + 1 < list.length;
      expect(q.next(), hasNext);
      expect(q.currentId, hasNext ? list[i + 1] : current);
    });

    test('存在重复曲目时切换播放模式保留当前条目位置', () {
      final q = PlaybackQueue()
        ..playQueue(['a', 'b', 'a', 'c'], startIndex: 2)
        ..mode = PlayMode.shuffle
        ..mode = PlayMode.sequential;

      expect(q.currentId, 'a');
      expect(q.next(), isTrue);
      expect(q.currentId, 'c');
    });

    test('3 秒规则：播放超过 3 秒 previous 只回本曲开头（§6.3）', () {
      final q = PlaybackQueue()..playQueue(['a', 'b', 'c']);
      q.next();
      expect(q.currentId, 'b');
      // 不足 3 秒：真退一首。
      expect(q.requestPrevious(2500), PreviousOutcome.steppedToEarlier);
      expect(q.currentId, 'a');
      // 超过 3 秒：只回开头，曲目不动。
      q.next();
      expect(q.currentId, 'b');
      expect(q.requestPrevious(3001), PreviousOutcome.restartedCurrent);
      expect(q.currentId, 'b');
      // 恰好 3 秒算「未超过」。
      expect(q.requestPrevious(3000), PreviousOutcome.steppedToEarlier);
      expect(q.currentId, 'a');
    });

    test('peekNext：答得出下一首的四种情形，而且只看不动', () {
      // 顺序播放的中间：下一首；末曲：播完即停，答 null。
      final seq = PlaybackQueue()..playQueue(['a', 'b', 'c']);
      expect(seq.peekNext(auto: true), 'b');
      expect(seq.peekNext(), 'b');
      seq.next();
      seq.next();
      expect(seq.currentId, 'c');
      expect(seq.peekNext(auto: true), isNull);
      // 列表循环的末曲：环绕回首曲。
      seq.mode = PlayMode.repeatAll;
      expect(seq.peekNext(auto: true), 'a');
      // 单曲循环：自然播完重播本曲，没有可叠的下一首；手动 ⏭ 照样前进。
      seq.mode = PlayMode.repeatOne;
      expect(seq.peekNext(auto: true), isNull);
      expect(seq.peekNext(), 'a');
      // 洗牌一轮播完要重洗才知道下一首；一轮之内答得出。
      final sh = PlaybackQueue(random: Random(42))
        ..mode = PlayMode.shuffle
        ..playQueue(['a', 'b', 'c', 'd', 'e']);
      final path = [sh.currentId!];
      for (var i = 0; i < 4; i++) {
        expect(sh.peekNext(auto: true), isNotNull);
        expect(sh.peekNext(auto: true), isNot(sh.currentId));
        sh.next();
        path.add(sh.currentId!);
      }
      expect(path.toSet(), {'a', 'b', 'c', 'd', 'e'});
      expect(sh.peekNext(auto: true), isNull); // 一轮播完。
      // 空队列 / 没开始。
      expect(PlaybackQueue().peekNext(), isNull);
    });

    test('peekNext 之后 next 真的落到它说的那一首上', () {
      final q = PlaybackQueue()..playQueue(['a', 'b', 'c']);
      while (true) {
        final peeked = q.peekNext(auto: true);
        if (peeked == null) break;
        expect(q.next(auto: true), isTrue);
        expect(q.currentId, peeked);
      }
    });

    test('playQueue 越界 startIndex 被钳制而不是炸', () {
      final q = PlaybackQueue();
      q.playQueue(['a', 'b'], startIndex: 99);
      expect(q.currentId, 'b');
      q.playQueue(['a', 'b'], startIndex: -5);
      expect(q.currentId, 'a');
      q.playQueue([], startIndex: 3);
      expect(q.currentId, isNull);
    });
  });
}
