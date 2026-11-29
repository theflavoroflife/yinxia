// TranscodeRepository 对着真核心跑一遍（design.md §6.6）。
//
// 和 core/tests/test_ffi_transcode.cpp 测的是同一组方法，但这边验的是 Dart
// 这一层：枚举有没有拼对线上值、事件有没有解析成对的模型、`run()` 会不会
// 因为"先 start 后订阅"而偶发挂死。
//
// 真正的 ffmpeg 不参与：用的是构建树里那个假的（见 core_test_util 的
// fakeFfmpegPath），所以这组用例在没装 ffmpeg 的机器上也跑得起来。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/transcode.dart';
import 'package:yinxia/features/transcode/data/transcode_repository.dart';

import '../core_test_util.dart';

void main() {
  final fakeFfmpeg = fakeFfmpegPath;
  final skipReason = !coreLibraryAvailable
      ? kNoCoreLibraryReason
      : fakeFfmpeg == null
          ? '没找到构建树里的假 ffmpeg，先 `cmake --build build`'
          : null;

  group('TranscodeRepository', skip: skipReason, () {
    final sep = Platform.pathSeparator;

    /// 一个装着 [count] 个假音频的目录 + 一个开好的 repo。
    Future<(TranscodeRepository, CoreFixture, String, String)> fixture({
      int count = 2,
    }) async {
      final f = await CoreFixture.open();
      final input = f.sub('in');
      for (var i = 0; i < count; i++) {
        writeFakeAudio('$input$sep${i.toString().padLeft(2, '0')}.wav');
      }
      return (TranscodeRepository(f.core), f, input, f.sub('out'));
    }

    TranscodeRequest request(String input, String out, {String? preset}) =>
        TranscodeRequest(
          inputs: [input],
          outDir: out,
          ffmpeg: fakeFfmpeg,
          preset: preset == null
              ? null
              : TranscodePreset.values.firstWhere((p) => p.wireName == preset),
        );

    test('a job runs to completion and reports its summary', () async {
      final (repo, _, input, out) = await fixture();

      final result = await repo.run(request(input, out));
      expect(result.state, TranscodeJobState.done);
      expect(result.done, 2);
      expect(result.failed, 0);
      expect(result.total, 2);
      expect(result.allSucceeded, isTrue);
      expect(result.outDir, out);
      expect(File('$out${sep}00.flac').existsSync(), isTrue);
      expect(File('$out${sep}01.flac').existsSync(), isTrue);
    });

    test('list and get see the finished job', () async {
      final (repo, _, input, out) = await fixture();
      final result = await repo.run(request(input, out));

      final all = await repo.list();
      expect(all, hasLength(1));
      expect(all.single.jobId, result.jobId);
      expect(all.single.state, TranscodeJobState.done);
      expect(all.single.format, 'flac');
      expect(all.single.processed, 2);
      // 结束之后不该还挂着"正在转 xxx"。
      expect(all.single.currentFile, isEmpty);

      final one = await repo.get(result.jobId);
      expect(one?.jobId, result.jobId);
      // 不认识的 id 是 null，不是异常——轮询一个被清理掉的任务很常见。
      expect(await repo.get('no-such-job'), isNull);
    });

    test('an empty input list is rejected before anything is queued', () async {
      final (repo, _, _, out) = await fixture();
      await expectLater(
        repo.start(TranscodeRequest(inputs: const [], outDir: out)),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.invalidArg)),
      );
      expect(await repo.list(), isEmpty);
    });

    test('an out-of-range option is rejected with the core message', () async {
      final (repo, _, input, out) = await fixture();
      await expectLater(
        repo.start(TranscodeRequest(
          inputs: [input],
          outDir: out,
          ffmpeg: fakeFfmpeg,
          flacLevel: 9,
        )),
        throwsA(isA<CoreException>()
            .having((e) => e.code, 'code', CoreErrorCodes.invalidArg)
            // 校验只有一份（核心的 options.cpp），消息也是它给的那句。
            .having((e) => e.message, 'message', contains('flac-level'))),
      );
    });

    test('a bad path fails the job rather than the call', () async {
      // 路径合不合法要碰文件系统才知道，而 start 必须立刻返回。所以它表现为
      // 一个立刻失败的任务，不是一个抛出来的异常。
      final (repo, _, _, out) = await fixture();
      final result = await repo.run(TranscodeRequest(
        inputs: const ['Z:/definitely/not/here'],
        outDir: out,
        ffmpeg: fakeFfmpeg,
      ));
      expect(result.state, TranscodeJobState.failed);
      expect(result.allSucceeded, isFalse);
      expect(result.error, startsWith('input_error:'));
    });

    test('a missing ffmpeg fails the job with a readable reason', () async {
      final (repo, _, input, out) = await fixture();
      final result = await repo.run(TranscodeRequest(
        inputs: [input],
        outDir: out,
        ffmpeg: 'Z:/nope/ffmpeg.exe',
      ));
      expect(result.state, TranscodeJobState.failed);
      expect(result.error, startsWith('ffmpeg_missing:'));
    });

    test('one broken file does not fail the job', () async {
      final f = await CoreFixture.open();
      final input = f.sub('in');
      final out = f.sub('out');
      writeFakeAudio('$input${sep}ok.wav');
      // 文件名里带 fail 的那个会让假 ffmpeg 以 1 退出（见 fake_ffmpeg.cpp）。
      writeFakeAudio('$input${sep}fail-bad.wav');
      final repo = TranscodeRepository(f.core);

      final result = await repo.run(request(input, out));
      // 部分失败不是任务失败——否则用户会以为一首都没转出来。
      expect(result.state, TranscodeJobState.done);
      expect(result.done, 1);
      expect(result.failed, 1);
      expect(result.allSucceeded, isFalse);
      expect(result.errors, hasLength(1));
      expect(result.errors.single.file, 'fail-bad.wav');
      expect(result.errors.single.code, 'decode_failed');
      expect(result.errors.single.message, isNotEmpty);
    });

    test('progress events carry the job id and the file', () async {
      final (repo, _, input, out) = await fixture(count: 8);
      final seen = <TranscodeProgress>[];
      final sub = repo.progress.listen(seen.add);
      addTearDown(sub.cancel);

      final result = await repo.run(request(input, out));
      expect(result.done, 8);
      // 进度事件在核心侧节流到 250ms 一条，所以 8 个文件可能只发出一两条——
      // 能断言的只有"发出来的那些格式对、id 对"。
      for (final p in seen) {
        expect(p.jobId, result.jobId);
        expect(p.total, 8);
        expect(p.file, isNotEmpty);
      }
    });

    test('cancelling a queued job finishes it as cancelled', () async {
      // 任务队列是串行的，所以第二个任务在第一个跑完前一直排队。
      final (repo, f, input, _) = await fixture(count: 60);
      final first = await repo.start(request(input, f.sub('d1')));
      final second = await repo.start(request(input, f.sub('d2')));
      expect(second, isNot(first));

      expect(await repo.cancel(jobId: second), isTrue);
      final info = await repo.get(second);
      expect(info?.state, TranscodeJobState.cancelled);
      expect(info?.done, 0);

      // 收尾：别让第一个任务拖着整组用例。
      await repo.cancel(jobId: first);
    });

    test('cancelling nothing is not an error', () async {
      final (repo, _, input, out) = await fixture();
      expect(await repo.cancel(jobId: 'no-such-job'), isFalse);
      expect(await repo.cancel(), isFalse);

      final result = await repo.run(request(input, out));
      // 已经结束的任务也取消不了，但同样不是错误。
      expect(await repo.cancel(jobId: result.jobId), isFalse);
    });

    test('options reach the core: preset, dry run and overwrite', () async {
      final f = await CoreFixture.open();
      final input = f.sub('in');
      final out = f.sub('out');
      writeFakeAudio('$input${sep}a.wav');
      final repo = TranscodeRepository(f.core);

      final dry = await repo.run(TranscodeRequest(
        inputs: [input],
        outDir: out,
        ffmpeg: fakeFfmpeg,
        dryRun: true,
      ));
      // dry-run 下每个文件算 skipped 而不是 done：事件类型是闭集合，没有
      // "计划"这一种，硬塞一条 done 会让人以为文件已经在那儿了。
      expect(dry.done, 0);
      expect(dry.skipped, 1);
      expect(File('$out${sep}a.flac').existsSync(), isFalse);

      final real = await repo.run(request(input, out));
      expect(real.done, 1);

      // 默认重跑跳过已存在的。
      final again = await repo.run(request(input, out));
      expect(again.done, 0);
      expect(again.skipped, 1);

      // overwrite 重新转一遍。
      final forced = await repo.run(TranscodeRequest(
        inputs: [input],
        outDir: out,
        ffmpeg: fakeFfmpeg,
        overwrite: true,
      ));
      expect(forced.done, 1);
      expect(forced.skipped, 0);
    });

    test('the format and quality enums match the core wire names', () async {
      // 枚举拼错在编译期发现不了，只会在运行期变成 invalid_arg。这条用例
      // 把每个值都真的发一次。
      final (repo, f, input, _) = await fixture(count: 1);
      var n = 0;
      for (final format in TranscodeFormat.values) {
        for (final quality in TranscodeQuality.values) {
          // vbr0 只对 mp3 有效，这是核心的规则，不在 Dart 这边重复判断。
          if (quality == TranscodeQuality.vbr0 && format != TranscodeFormat.mp3) {
            continue;
          }
          final result = await repo.run(TranscodeRequest(
            inputs: [input],
            outDir: f.sub('out${n++}'),
            ffmpeg: fakeFfmpeg,
            format: format,
            quality: quality,
          ));
          expect(result.state, TranscodeJobState.done, reason: '$format/$quality');
        }
      }

      for (final structure in TranscodeStructure.values) {
        final result = await repo.run(TranscodeRequest(
          inputs: [input],
          outDir: f.sub('out${n++}'),
          ffmpeg: fakeFfmpeg,
          structure: structure,
        ));
        expect(result.state, TranscodeJobState.done, reason: '$structure');
      }

      for (final preset in TranscodePreset.values) {
        final result = await repo.run(TranscodeRequest(
          inputs: [input],
          outDir: f.sub('out${n++}'),
          ffmpeg: fakeFfmpeg,
          preset: preset,
        ));
        expect(result.state, TranscodeJobState.done, reason: '$preset');
        final info = await repo.get(result.jobId);
        expect(info?.preset, preset.wireName);
      }
    });
  });
}
