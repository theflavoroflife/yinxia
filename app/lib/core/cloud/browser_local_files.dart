// design.md §24.9：浏览器侧免登录导入本机音乐文件夹与音频文件。
//
// 依赖 package:web（dart:js_interop），只有 web_main.dart 导入它；
// 所有纯逻辑（文件名拆解、ID3v2 / FLAC / MP4 元数据与封面解析）都在
// `local_audio_metadata.dart` 中，可在 Dart VM 单测。
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart';

import 'cloud_library_store.dart';
import 'local_audio_metadata.dart';

const _kInitialProbeBytes = 256 * 1024;
const _kMaxProbeBytes = 4 * 1024 * 1024;
const _kAudioAccept =
    'audio/*,.mp3,.flac,.m4a,.mp4,.aac,.ogg,.oga,.opus,.wav,.webm,.wma,.aif,.aiff,.lrc';

class _PickedRawFile {
  const _PickedRawFile({required this.relativePath, required this.file});

  final String relativePath;
  final File file;
}

/// 选择本机音乐文件夹并解析其中的音频与同目录 `.lrc` 歌词。
/// 优先用 File System Access API（`showDirectoryPicker`），不支持的浏览器自动退回
/// `<input type="file" webkitdirectory multiple>`。用户取消返回空列表。
Future<List<LocalBrowserTrackInput>> pickLocalAudioFolder() async {
  final raw = await _pickFolderRawFiles();
  if (raw.isEmpty) return const [];
  return _buildLocalTracks(raw);
}

/// 选择一个或多个本机音频文件（可同时勾选同名 `.lrc` 歌词）。用户取消返回空列表。
Future<List<LocalBrowserTrackInput>> pickLocalAudioFiles() async {
  final raw = await _pickWithInput(directory: false);
  if (raw.isEmpty) return const [];
  return _buildLocalTracks(raw);
}

/// 释放由 `URL.createObjectURL` 生成的音频或封面 Blob URL。
void revokeObjectUrl(String url) {
  if (url.isEmpty) return;
  try {
    URL.revokeObjectURL(url);
  } on Object {
    // ignore
  }
}

/// 后台异步探测尚未从文件头拿到时长的本地音频时长（毫秒），超时或失败返回 0。
Future<int> probeAudioDurationMs(String audioUrl) {
  final completer = Completer<int>();
  final audio = HTMLAudioElement()
    ..preload = 'metadata'
    ..src = audioUrl;

  Timer? timer;
  void finish(int ms) {
    if (completer.isCompleted) return;
    timer?.cancel();
    audio.onloadedmetadata = null;
    audio.onerror = null;
    audio.src = '';
    try {
      audio.load();
    } on Object {
      // ignore
    }
    completer.complete(ms);
  }

  timer = Timer(const Duration(seconds: 5), () => finish(0));
  audio.onloadedmetadata = ((JSAny? _) {
    final sec = audio.duration;
    if (sec.isFinite && sec > 0) {
      finish((sec * 1000).round());
    } else {
      finish(0);
    }
  }).toJS;
  audio.onerror = ((JSAny? _) => finish(0)).toJS;

  return completer.future;
}

Future<List<_PickedRawFile>> _pickFolderRawFiles() async {
  final winObj = window as JSObject;
  final hasPicker = winObj.hasProperty('showDirectoryPicker'.toJS).toDart;
  if (hasPicker) {
    try {
      final opts = JSObject()..setProperty('mode'.toJS, 'read'.toJS);
      final promise = winObj.callMethod<JSPromise<JSAny?>>(
        'showDirectoryPicker'.toJS,
        opts,
      );
      final dirHandle = (await promise.toDart) as JSObject?;
      if (dirHandle == null) return const [];
      final rootName = _jsStringProp(dirHandle, 'name');
      final out = <_PickedRawFile>[];
      await _walkDirectoryHandle(dirHandle, rootName, out);
      return out;
    } on Object catch (e) {
      final msg = '$e';
      // 用户主动取消选择对话框：不要再弹回退框。
      if (msg.contains('AbortError') || msg.contains('aborted')) {
        return const [];
      }
      // 某些受限上下文（非安全源/iframe）不支持目录 API，回退到 input。
    }
  }
  return _pickWithInput(directory: true);
}

Future<void> _walkDirectoryHandle(
  JSObject dirHandle,
  String prefix,
  List<_PickedRawFile> out,
) async {
  final iter = dirHandle.callMethod<JSObject>('values'.toJS);
  while (true) {
    final step = (await iter.callMethod<JSPromise<JSAny?>>('next'.toJS).toDart)
        as JSObject?;
    if (step == null) break;
    final done = _jsBoolProp(step, 'done');
    if (done) break;
    final handle = step.getProperty<JSAny?>('value'.toJS) as JSObject?;
    if (handle == null) continue;
    final kind = _jsStringProp(handle, 'kind');
    final name = _jsStringProp(handle, 'name');
    if (name.isEmpty || name.startsWith('.')) continue;
    final rel = prefix.isEmpty ? name : '$prefix/$name';
    if (kind == 'directory') {
      await _walkDirectoryHandle(handle, rel, out);
    } else if (kind == 'file') {
      if (!isSupportedLocalAudioFile(name) && !isLrcFile(name)) continue;
      try {
        final fAny =
            await handle.callMethod<JSPromise<JSAny?>>('getFile'.toJS).toDart;
        if (fAny != null) {
          out.add(_PickedRawFile(relativePath: rel, file: fAny as File));
        }
      } on Object {
        // 单个不可读文件跳过，不中断其余曲目。
      }
    }
  }
}

Future<List<_PickedRawFile>> _pickWithInput({required bool directory}) {
  final completer = Completer<List<_PickedRawFile>>();
  final input = HTMLInputElement()
    ..type = 'file'
    ..multiple = true
    ..style.display = 'none';
  if (directory) {
    input.setAttribute('webkitdirectory', '');
    input.setAttribute('directory', '');
  } else {
    input.accept = _kAudioAccept;
  }

  document.body?.append(input);

  var settled = false;
  late final JSFunction onWindowFocus;

  void finish(List<_PickedRawFile> files) {
    if (settled) return;
    settled = true;
    window.removeEventListener('focus', onWindowFocus);
    input.remove();
    completer.complete(files);
  }

  onWindowFocus = ((Event _) {
    // Safari / 旧浏览器没有 input cancel 事件：文件对话框关闭后窗口重新获焦，
    // 等一个短暂窗口若仍未触发 change，则视为用户取消。
    Timer(const Duration(milliseconds: 600), () {
      if (!settled) {
        final list = input.files;
        if (list == null || list.length == 0) {
          finish(const []);
        }
      }
    });
  }).toJS;

  input.onchange = ((Event _) {
    final list = input.files;
    final out = <_PickedRawFile>[];
    if (list != null) {
      for (var i = 0; i < list.length; i++) {
        final f = list.item(i);
        if (f == null) continue;
        final relProp = _jsStringProp(f as JSObject, 'webkitRelativePath');
        final rel = relProp.isNotEmpty ? relProp : f.name;
        if (isSupportedLocalAudioFile(rel) || isLrcFile(rel)) {
          out.add(_PickedRawFile(relativePath: rel, file: f));
        }
      }
    }
    finish(out);
  }).toJS;

  input.addEventListener(
    'cancel',
    ((Event _) => finish(const [])).toJS,
  );
  window.addEventListener('focus', onWindowFocus);

  input.click();
  return completer.future;
}

Future<List<LocalBrowserTrackInput>> _buildLocalTracks(
  List<_PickedRawFile> rawFiles,
) async {
  final lrcByStem = <String, String>{};
  final audioFiles = <_PickedRawFile>[];

  for (final item in rawFiles) {
    if (isLrcFile(item.relativePath)) {
      if (item.file.size <= 512 * 1024) {
        try {
          final text = (await item.file.text().toDart).toDart;
          if (text.trim().isNotEmpty) {
            lrcByStem[lrcMatchKey(item.relativePath)] = text;
          }
        } on Object {
          // 跳过坏的 .lrc
        }
      }
    } else if (isSupportedLocalAudioFile(item.relativePath)) {
      audioFiles.add(item);
    }
  }

  if (audioFiles.isEmpty) return const [];

  // 按相对路径排好序，再并发（4 路）读文件头解析标签与封面。
  audioFiles.sort((a, b) => a.relativePath.compareTo(b.relativePath));
  final out = List<LocalBrowserTrackInput?>.filled(audioFiles.length, null);
  var next = 0;
  final workers = audioFiles.length < 4 ? audioFiles.length : 4;

  await Future.wait([
    for (var w = 0; w < workers; w++)
      () async {
        while (true) {
          final idx = next++;
          if (idx >= audioFiles.length) break;
          out[idx] = await _parseOneAudio(audioFiles[idx], lrcByStem);
        }
      }(),
  ]);

  return [
    for (final item in out)
      if (item != null) item
  ];
}

Future<LocalBrowserTrackInput?> _parseOneAudio(
  _PickedRawFile picked,
  Map<String, String> lrcByStem,
) async {
  try {
    final file = picked.file;
    Uint8List? header = await _readSlice(file, _kInitialProbeBytes);
    if (header != null) {
      final needed = probeHeaderBytesNeeded(header, maxBytes: _kMaxProbeBytes);
      if (needed != null && needed > header.length) {
        final expanded = await _readSlice(file, needed);
        if (expanded != null) header = expanded;
      }
    }
    final meta = parseLocalAudioMeta(
      relativePath: picked.relativePath,
      headerBytes: header,
    );
    final audioUrl = URL.createObjectURL(file);
    String? coverUrl;
    if (meta.coverBytes != null && meta.coverBytes!.isNotEmpty) {
      try {
        final copy = Uint8List.fromList(meta.coverBytes!);
        final blob = Blob(
          <JSAny>[copy.toJS].toJS,
          BlobPropertyBag(type: meta.coverMime ?? 'image/jpeg'),
        );
        coverUrl = URL.createObjectURL(blob);
      } on Object {
        coverUrl = null;
      }
    }
    final lrc = lrcByStem[lrcMatchKey(picked.relativePath)];
    return LocalBrowserTrackInput(
      relativePath: picked.relativePath,
      audioUrl: audioUrl,
      title: meta.title,
      artist: meta.artist,
      album: meta.album,
      trackNo: meta.trackNo,
      durationMs: meta.durationMs,
      format: meta.format,
      size: file.size,
      mtime: file.lastModified,
      coverUrl: coverUrl,
      lrcText: lrc,
    );
  } on Object {
    return null;
  }
}

Future<Uint8List?> _readSlice(File file, int maxBytes) async {
  try {
    final end = file.size < maxBytes ? file.size : maxBytes;
    if (end <= 0) return null;
    final slice = file.slice(0, end);
    final buf = await slice.arrayBuffer().toDart;
    return buf.toDart.asUint8List();
  } on Object {
    return null;
  }
}

String _jsStringProp(JSObject obj, String name) {
  final v = obj.getProperty<JSAny?>(name.toJS);
  if (v == null || v.isUndefinedOrNull) return '';
  return (v as JSString).toDart;
}

bool _jsBoolProp(JSObject obj, String name) {
  final v = obj.getProperty<JSAny?>(name.toJS);
  if (v == null || v.isUndefinedOrNull) return false;
  return (v as JSBoolean).toDart;
}
