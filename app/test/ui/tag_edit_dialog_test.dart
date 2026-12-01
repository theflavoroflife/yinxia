// FR-1.9「编辑标签」对话框的表单逻辑：只发改过的字段、空 = 清掉、数字校验、
// 多首只有专辑级字段。仓库换成假的记参数；真写文件在
// test/features/tag_edit_repository_test.dart 对着真核心验。
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:yinxia/core/ffi/core_client.dart';
import 'package:yinxia/core/models/track.dart';
import 'package:yinxia/features/library/data/library_repository.dart';
import 'package:yinxia/features/library/providers.dart';
import 'package:yinxia/ui/library/tag_edit_dialog.dart';

class _FakeRepo extends LibraryRepository {
  _FakeRepo() : super(_NoCore());

  final calls = <(List<String>, Map<String, Object?>, bool)>[];
  CoreException? throwNext;

  @override
  Future<List<({String id, bool fileWritten})>> updateTags(
    List<String> ids,
    Map<String, Object?> fields, {
    bool writeFile = true,
  }) async {
    calls.add((ids, fields, writeFile));
    if (throwNext != null) {
      final e = throwNext!;
      throwNext = null;
      throw e;
    }
    return [for (final id in ids) (id: id, fileWritten: writeFile)];
  }
}

class _NoCore implements CoreClient {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

Track _track(String id,
    {String title = 'Song', String album = 'Album', int? trackNo = 1}) {
  return Track(
    id: id,
    rootId: 'r1',
    path: '$id.wav',
    contentId: null,
    title: title,
    artist: 'Ann',
    album: album,
    albumArtist: 'Ann',
    trackNo: trackNo,
    discNo: null,
    year: 2001,
    genre: 'Rock',
    durationMs: 1000,
    bitrate: null,
    sampleRate: null,
    channels: null,
    format: 'wav',
    size: 100,
    mtime: 0,
    coverId: null,
    sourceId: null,
    remoteId: null,
    addedAt: 0,
    rev: 0,
    updatedAt: 0,
    deletedAt: null,
  );
}

void main() {
  late _FakeRepo repo;

  Future<void> open(WidgetTester tester, List<Track> tracks) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [libraryRepositoryProvider.overrideWithValue(repo)],
      child: MaterialApp(
        home: Scaffold(
          body: Consumer(
            builder: (context, ref, _) => Center(
              child: FilledButton(
                onPressed: () =>
                    showTagEditDialog(context, ref, tracks: tracks),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Finder field(String label) => find.widgetWithText(TextField, label);

  testWidgets('单曲：只发改过的字段，留空的数字 = 清掉', (tester) async {
    repo = _FakeRepo();
    await open(tester, [_track('a')]);
    expect(find.text('编辑标签'), findsOneWidget);
    expect(field('音轨号'), findsOneWidget); // 单曲有逐首字段

    await tester.enterText(field('标题'), 'New title');
    await tester.enterText(field('音轨号'), ''); // 清掉
    await tester.enterText(field('年份'), '1999');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(repo.calls, hasLength(1));
    final (ids, fields, writeFile) = repo.calls.single;
    expect(ids, ['a']);
    // 艺术家 / 专辑 / 专辑艺术家 / 风格没动 → 不在字段里。
    expect(fields, {'title': 'New title', 'trackNo': null, 'year': 1999});
    expect(writeFile, isTrue);
    expect(find.textContaining('已保存，文件也更新了'), findsOneWidget);
  });

  testWidgets('多首：只有专辑级字段，各首不同的值不动', (tester) async {
    repo = _FakeRepo();
    await open(tester, [_track('a'), _track('b', title: 'Other')]);
    expect(find.text('编辑专辑信息'), findsOneWidget);
    expect(field('标题'), findsNothing);
    expect(field('音轨号'), findsNothing);

    await tester.enterText(field('专辑'), 'Collection');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    final (ids, fields, _) = repo.calls.single;
    expect(ids, ['a', 'b']);
    expect(fields, {'album': 'Collection'});
  });

  testWidgets('数字字段填了非数字：提示、不发', (tester) async {
    repo = _FakeRepo();
    await open(tester, [_track('a')]);
    await tester.enterText(field('音轨号'), 'seven');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pump();
    expect(find.textContaining('要填数字'), findsOneWidget);
    expect(repo.calls, isEmpty);
    expect(find.text('编辑标签'), findsOneWidget); // 对话框还开着
  });

  testWidgets('核心报 io_error：对话框不关，提示没保存', (tester) async {
    repo = _FakeRepo()
      ..throwNext = CoreException('io_error', 'cannot replace a.wav');
    await open(tester, [_track('a')]);
    await tester.enterText(field('标题'), 'x');
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('写文件失败'), findsOneWidget);
    expect(find.text('编辑标签'), findsOneWidget);
  });
}
