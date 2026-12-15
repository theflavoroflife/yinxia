// design.md §24.9：浏览器免登录播放本机音频时的纯 Dart 轻量元数据解析器。
//
// 不依赖 dart:io 也不依赖 package:web，可在 Dart VM 单测与 dart2wasm 共享：
//   · 按扩展名识别浏览器常见音频格式；
//   · 从相对路径/文件名拆解默认标题、艺术家、专辑与音轨号；
//   · 解析文件头中的 ID3v2（v2.3 / v2.4）、FLAC（STREAMINFO / VORBIS_COMMENT /
//     PICTURE）和 MP4/M4A（mvhd / ilst）标签、精确时长与内嵌封面。
library;

import 'dart:convert';
import 'dart:typed_data';

const kSupportedLocalAudioExtensions = <String>{
  'mp3',
  'flac',
  'm4a',
  'mp4',
  'aac',
  'ogg',
  'oga',
  'opus',
  'wav',
  'webm',
  'wma',
  'aif',
  'aiff',
};

/// 提取小写扩展名（不含点）。
String audioExtensionOf(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0 || dot >= name.length - 1) return '';
  return name.substring(dot + 1).toLowerCase();
}

/// 判断文件名是否为浏览器本地导入支持的音频文件。
bool isSupportedLocalAudioFile(String name) =>
    kSupportedLocalAudioExtensions.contains(audioExtensionOf(name));

/// 判断文件名是否为 LRC 歌词文件。
bool isLrcFile(String name) => audioExtensionOf(name) == 'lrc';

/// 去掉扩展名并统一 `/` 分隔符的小写路径键，用于同目录 `.lrc` 匹配。
String lrcMatchKey(String relativePath) {
  final normalized = relativePath.replaceAll('\\', '/');
  final dot = normalized.lastIndexOf('.');
  final slash = normalized.lastIndexOf('/');
  final stem =
      (dot > slash && dot > 0) ? normalized.substring(0, dot) : normalized;
  return stem.toLowerCase();
}

class ParsedLocalAudioMeta {
  const ParsedLocalAudioMeta({
    required this.title,
    this.artist = '',
    this.album = '',
    this.trackNo = 0,
    this.durationMs = 0,
    this.format = '',
    this.coverBytes,
    this.coverMime,
  });

  final String title;
  final String artist;
  final String album;
  final int trackNo;
  final int durationMs;
  final String format;
  final Uint8List? coverBytes;
  final String? coverMime;
}

final _leadingTrackNoPattern = RegExp(r'^(\d{1,3})\s*[\.\-_\s]\s*(.+)$');

/// 根据相对路径/文件名兜底提取标题、艺术家、专辑与音轨号。
ParsedLocalAudioMeta parseFilenameMetadata(String relativePath) {
  final normalized = relativePath.replaceAll('\\', '/');
  final parts = normalized.split('/').where((s) => s.isNotEmpty).toList();
  final fileName = parts.isEmpty ? normalized : parts.last;
  final format = audioExtensionOf(fileName);
  final dot = fileName.lastIndexOf('.');
  final stem = (dot > 0 ? fileName.substring(0, dot) : fileName).trim();

  var rest = stem;
  var trackNo = 0;
  final m = _leadingTrackNoPattern.firstMatch(rest);
  if (m != null) {
    final parsedNo = int.tryParse(m.group(1)!) ?? 0;
    final after = m.group(2)!.trim();
    // 避免把 "2024 - 歌名" 当成第 2024 首（正则已限 1-3 位，仍再限 <= 200）。
    if (parsedNo > 0 && parsedNo <= 200 && after.isNotEmpty) {
      trackNo = parsedNo;
      rest = after;
    }
  }

  var artist = '';
  var title = rest.isEmpty ? fileName : rest;
  final sepIdx = rest.indexOf(' - ');
  if (sepIdx > 0 && sepIdx + 3 < rest.length) {
    final left = rest.substring(0, sepIdx).trim();
    final right = rest.substring(sepIdx + 3).trim();
    if (left.isNotEmpty && right.isNotEmpty) {
      artist = left;
      title = right;
    }
  }

  // 如果来自文件夹导入，用紧邻上一层目录名作为默认专辑名。
  final album = parts.length >= 2 ? parts[parts.length - 2].trim() : '';

  return ParsedLocalAudioMeta(
    title: title,
    artist: artist,
    album: album,
    trackNo: trackNo,
    format: format,
  );
}

/// 检查初始头部字节是否不足以覆盖完整的标签区（例如带大尺寸内嵌封面的 MP3/FLAC）。
/// 返回建议读取的总字节数（上限 [maxBytes]）；若当前已够或无法判断则返回 null。
int? probeHeaderBytesNeeded(
  Uint8List initialBytes, {
  int maxBytes = 4 * 1024 * 1024,
}) {
  if (initialBytes.length < 10) return null;
  // ID3v2 header: "ID3" + ver(2) + flags(1) + synchsafe size(4)
  if (initialBytes[0] == 0x49 &&
      initialBytes[1] == 0x44 &&
      initialBytes[2] == 0x33) {
    final tagSize = _readSynchsafe32(initialBytes, 6);
    final totalNeeded = 10 + tagSize;
    if (totalNeeded > initialBytes.length) {
      return totalNeeded > maxBytes ? maxBytes : totalNeeded;
    }
    return null;
  }
  // FLAC: "fLaC" 后跟一系列 metadata block；如果没在初始字节里看到 lastBlock 标志则多读。
  if (initialBytes.length >= 8 &&
      initialBytes[0] == 0x66 &&
      initialBytes[1] == 0x4C &&
      initialBytes[2] == 0x61 &&
      initialBytes[3] == 0x43) {
    var pos = 4;
    while (pos + 4 <= initialBytes.length) {
      final header = initialBytes[pos];
      final isLast = (header & 0x80) != 0;
      final blockLen = (initialBytes[pos + 1] << 16) |
          (initialBytes[pos + 2] << 8) |
          initialBytes[pos + 3];
      final nextPos = pos + 4 + blockLen;
      if (nextPos > initialBytes.length) {
        final desired = nextPos + 64 * 1024;
        return desired > maxBytes ? maxBytes : desired;
      }
      if (isLast) return null;
      pos = nextPos;
    }
  }
  return null;
}

/// 结合文件名兜底与音频文件头字节提取元数据（标题/艺术家/专辑/音轨号/时长/内嵌封面）。
ParsedLocalAudioMeta parseLocalAudioMeta({
  required String relativePath,
  Uint8List? headerBytes,
}) {
  final fallback = parseFilenameMetadata(relativePath);
  if (headerBytes == null || headerBytes.length < 12) return fallback;

  _TagFields? parsed;
  try {
    if (headerBytes[0] == 0x49 &&
        headerBytes[1] == 0x44 &&
        headerBytes[2] == 0x33) {
      parsed = _parseId3v2(headerBytes);
    } else if (headerBytes[0] == 0x66 &&
        headerBytes[1] == 0x4C &&
        headerBytes[2] == 0x61 &&
        headerBytes[3] == 0x43) {
      parsed = _parseFlac(headerBytes);
    } else if (headerBytes.length >= 12 &&
        headerBytes[4] == 0x66 &&
        headerBytes[5] == 0x74 &&
        headerBytes[6] == 0x79 &&
        headerBytes[7] == 0x70) {
      parsed = _parseMp4(headerBytes);
    }
  } on Object {
    // 坏标签或截断文件静默退回文件名解析，不中断导入。
    parsed = null;
  }

  if (parsed == null) return fallback;
  return ParsedLocalAudioMeta(
    title: parsed.title?.isNotEmpty == true ? parsed.title! : fallback.title,
    artist:
        parsed.artist?.isNotEmpty == true ? parsed.artist! : fallback.artist,
    album: parsed.album?.isNotEmpty == true ? parsed.album! : fallback.album,
    trackNo: parsed.trackNo > 0 ? parsed.trackNo : fallback.trackNo,
    durationMs: parsed.durationMs > 0 ? parsed.durationMs : fallback.durationMs,
    format: fallback.format,
    coverBytes: parsed.coverBytes,
    coverMime: parsed.coverMime,
  );
}

class _TagFields {
  String? title;
  String? artist;
  String? album;
  int trackNo = 0;
  int durationMs = 0;
  Uint8List? coverBytes;
  String? coverMime;
}

int _readSynchsafe32(Uint8List b, int offset) =>
    ((b[offset] & 0x7F) << 21) |
    ((b[offset + 1] & 0x7F) << 14) |
    ((b[offset + 2] & 0x7F) << 7) |
    (b[offset + 3] & 0x7F);

int _readUint32BE(Uint8List b, int offset) =>
    (b[offset] << 24) |
    (b[offset + 1] << 16) |
    (b[offset + 2] << 8) |
    b[offset + 3];

int _readUint32LE(Uint8List b, int offset) =>
    b[offset] |
    (b[offset + 1] << 8) |
    (b[offset + 2] << 16) |
    (b[offset + 3] << 24);

int _readUint64BE(Uint8List b, int offset) {
  final hi = _readUint32BE(b, offset);
  final lo = _readUint32BE(b, offset + 4);
  return hi * 0x100000000 + lo;
}

String _ascii(Uint8List b, int start, int end) {
  final sb = StringBuffer();
  for (var i = start; i < end; i++) {
    sb.writeCharCode(b[i]);
  }
  return sb.toString();
}

int _parseTrackNoString(String raw) {
  final slash = raw.indexOf('/');
  final head = (slash >= 0 ? raw.substring(0, slash) : raw).trim();
  return int.tryParse(head) ?? 0;
}

// —— ID3v2 (v2.3 / v2.4) ——

_TagFields _parseId3v2(Uint8List bytes) {
  final out = _TagFields();
  final version = bytes[3];
  if (version != 3 && version != 4) return out;
  final flags = bytes[5];
  final tagSize = _readSynchsafe32(bytes, 6);
  final end = (10 + tagSize) < bytes.length ? (10 + tagSize) : bytes.length;
  var pos = 10;

  // 跳过扩展头（如果有）。
  if ((flags & 0x40) != 0 && pos + 4 <= end) {
    final extSize = version == 4
        ? _readSynchsafe32(bytes, pos)
        : _readUint32BE(bytes, pos) + 4;
    pos += extSize;
  }

  while (pos + 10 <= end) {
    if (bytes[pos] == 0) break; // padding
    final frameId = _ascii(bytes, pos, pos + 4);
    final frameSize = version == 4
        ? _readSynchsafe32(bytes, pos + 4)
        : _readUint32BE(bytes, pos + 4);
    final frameFlags2 = bytes[pos + 9];
    pos += 10;
    if (frameSize <= 0 || pos + frameSize > end) break;
    var payload = Uint8List.sublistView(bytes, pos, pos + frameSize);
    pos += frameSize;

    // ID3v2.4 frame-level unsynchronization 或 data length indicator
    if (version == 4) {
      var dataStart = 0;
      if ((frameFlags2 & 0x01) != 0 && payload.length >= 4) {
        dataStart = 4;
      }
      if (dataStart > 0) {
        payload = Uint8List.sublistView(payload, dataStart);
      }
      if ((frameFlags2 & 0x02) != 0 || (flags & 0x80) != 0) {
        payload = _deunsync(payload);
      }
    } else if ((flags & 0x80) != 0) {
      payload = _deunsync(payload);
    }

    switch (frameId) {
      case 'TIT2':
        out.title ??= _decodeId3Text(payload);
      case 'TPE1':
        out.artist ??= _decodeId3Text(payload);
      case 'TPE2':
        out.artist ??= _decodeId3Text(payload);
      case 'TALB':
        out.album ??= _decodeId3Text(payload);
      case 'TRCK':
        final text = _decodeId3Text(payload);
        if (text != null && out.trackNo == 0) {
          out.trackNo = _parseTrackNoString(text);
        }
      case 'APIC':
        if (out.coverBytes == null) {
          final apic = _parseId3Apic(payload);
          if (apic != null) {
            out.coverBytes = apic.bytes;
            out.coverMime = apic.mime;
          }
        }
    }
  }
  return out;
}

Uint8List _deunsync(Uint8List src) {
  final out = BytesBuilder(copy: false);
  for (var i = 0; i < src.length; i++) {
    out.addByte(src[i]);
    if (src[i] == 0xFF && i + 1 < src.length && src[i + 1] == 0x00) {
      i++;
    }
  }
  return out.takeBytes();
}

String? _decodeId3Text(Uint8List payload) {
  if (payload.isEmpty) return null;
  final encoding = payload[0];
  final body = Uint8List.sublistView(payload, 1);
  final decoded =
      _decodeEncodedBytes(encoding, body).replaceAll('\x00', '').trim();
  return decoded.isEmpty ? null : decoded;
}

String _decodeEncodedBytes(int encoding, Uint8List data) {
  switch (encoding) {
    case 0: // ISO-8859-1 (Latin-1)
      return latin1.decode(data, allowInvalid: true);
    case 1: // UTF-16 with BOM
      if (data.length < 2) return '';
      var offset = 0;
      var littleEndian = false;
      if (data[0] == 0xFF && data[1] == 0xFE) {
        littleEndian = true;
        offset = 2;
      } else if (data[0] == 0xFE && data[1] == 0xFF) {
        littleEndian = false;
        offset = 2;
      }
      return _decodeUtf16(data, offset, littleEndian: littleEndian);
    case 2: // UTF-16BE without BOM
      return _decodeUtf16(data, 0, littleEndian: false);
    case 3: // UTF-8
    default:
      return utf8.decode(data, allowMalformed: true);
  }
}

String _decodeUtf16(Uint8List data, int offset, {required bool littleEndian}) {
  final units = <int>[];
  for (var i = offset; i + 1 < data.length; i += 2) {
    final cu = littleEndian
        ? (data[i] | (data[i + 1] << 8))
        : ((data[i] << 8) | data[i + 1]);
    if (cu == 0) break;
    units.add(cu);
  }
  return String.fromCharCodes(units);
}

({Uint8List bytes, String mime})? _parseId3Apic(Uint8List payload) {
  if (payload.length < 6) return null;
  final encoding = payload[0];
  var pos = 1;
  final mimeEnd = payload.indexOf(0, pos);
  if (mimeEnd < 0 || mimeEnd + 2 >= payload.length) return null;
  var mime = latin1.decode(Uint8List.sublistView(payload, pos, mimeEnd),
      allowInvalid: true);
  if (mime.isEmpty || mime == '-->') return null;
  if (!mime.contains('/')) mime = 'image/$mime';
  pos = mimeEnd + 2; // 跳过 \0 和 picture type (1 byte)

  // 跳过 description（UTF-16 按双零终止，单字节编码按单零终止）。
  if (encoding == 1 || encoding == 2) {
    var found = false;
    while (pos + 1 < payload.length) {
      if (payload[pos] == 0 && payload[pos + 1] == 0) {
        pos += 2;
        found = true;
        break;
      }
      pos += 2;
    }
    if (!found) return null;
  } else {
    final descEnd = payload.indexOf(0, pos);
    if (descEnd < 0) return null;
    pos = descEnd + 1;
  }
  if (pos >= payload.length) return null;
  final img = Uint8List.fromList(Uint8List.sublistView(payload, pos));
  if (img.length < 16) return null;
  return (bytes: img, mime: mime);
}

// —— FLAC ——

_TagFields _parseFlac(Uint8List bytes) {
  final out = _TagFields();
  var pos = 4;
  while (pos + 4 <= bytes.length) {
    final header = bytes[pos];
    final isLast = (header & 0x80) != 0;
    final type = header & 0x7F;
    final len = (bytes[pos + 1] << 16) | (bytes[pos + 2] << 8) | bytes[pos + 3];
    pos += 4;
    if (pos + len > bytes.length) break;
    final block = Uint8List.sublistView(bytes, pos, pos + len);
    pos += len;

    if (type == 0 && block.length >= 18) {
      // STREAMINFO: bytes 10..17 含 sampleRate(20b), channels(3b), bps(5b), totalSamples(36b)
      final sampleRate =
          (block[10] << 12) | (block[11] << 4) | (block[12] >> 4);
      final totalSamples =
          ((block[13] & 0x0F) * 0x100000000) + _readUint32BE(block, 14);
      if (sampleRate > 0 && totalSamples > 0) {
        out.durationMs = ((totalSamples * 1000) / sampleRate).round();
      }
    } else if (type == 4) {
      _parseVorbisComment(block, out);
    } else if (type == 6 && out.coverBytes == null) {
      final pic = _parseFlacPicture(block);
      if (pic != null) {
        out.coverBytes = pic.bytes;
        out.coverMime = pic.mime;
      }
    }
    if (isLast) break;
  }
  return out;
}

void _parseVorbisComment(Uint8List block, _TagFields out) {
  if (block.length < 8) return;
  final vendorLen = _readUint32LE(block, 0);
  var pos = 4 + vendorLen;
  if (pos + 4 > block.length) return;
  final count = _readUint32LE(block, pos);
  pos += 4;
  for (var i = 0; i < count && pos + 4 <= block.length; i++) {
    final entryLen = _readUint32LE(block, pos);
    pos += 4;
    if (entryLen < 0 || pos + entryLen > block.length) break;
    final entry = utf8.decode(
      Uint8List.sublistView(block, pos, pos + entryLen),
      allowMalformed: true,
    );
    pos += entryLen;
    final eq = entry.indexOf('=');
    if (eq <= 0) continue;
    final key = entry.substring(0, eq).trim().toUpperCase();
    final val = entry.substring(eq + 1).trim();
    if (val.isEmpty) continue;
    switch (key) {
      case 'TITLE':
        out.title ??= val;
      case 'ARTIST':
        out.artist ??= val;
      case 'ALBUMARTIST':
        out.artist ??= val;
      case 'ALBUM':
        out.album ??= val;
      case 'TRACKNUMBER':
        if (out.trackNo == 0) out.trackNo = _parseTrackNoString(val);
    }
  }
}

({Uint8List bytes, String mime})? _parseFlacPicture(Uint8List block) {
  if (block.length < 32) return null;
  var pos = 4; // skip picture type
  final mimeLen = _readUint32BE(block, pos);
  pos += 4;
  if (mimeLen < 0 || pos + mimeLen + 4 > block.length) return null;
  final mime = utf8.decode(
    Uint8List.sublistView(block, pos, pos + mimeLen),
    allowMalformed: true,
  );
  pos += mimeLen;
  final descLen = _readUint32BE(block, pos);
  pos += 4 + descLen;
  if (pos + 20 > block.length) return null;
  pos += 16; // width, height, depth, indexed colors
  final dataLen = _readUint32BE(block, pos);
  pos += 4;
  if (dataLen < 16 || pos + dataLen > block.length) return null;
  return (
    bytes: Uint8List.fromList(Uint8List.sublistView(block, pos, pos + dataLen)),
    mime: mime.isEmpty ? 'image/jpeg' : mime,
  );
}

// —— MP4 / M4A ——

_TagFields _parseMp4(Uint8List bytes) {
  final out = _TagFields();
  _scanMp4Boxes(bytes, 0, bytes.length, out);
  return out;
}

void _scanMp4Boxes(Uint8List bytes, int start, int end, _TagFields out) {
  var pos = start;
  while (pos + 8 <= end) {
    var size = _readUint32BE(bytes, pos);
    final type = _ascii(bytes, pos + 4, pos + 8);
    var headerSize = 8;
    if (size == 1) {
      if (pos + 16 > end) break;
      size = _readUint64BE(bytes, pos + 8);
      headerSize = 16;
    } else if (size == 0) {
      size = end - pos;
    }
    if (size < headerSize || pos + size > end) break;
    final boxStart = pos + headerSize;
    final boxEnd = pos + size;

    switch (type) {
      case 'moov':
      case 'udta':
        _scanMp4Boxes(bytes, boxStart, boxEnd, out);
      case 'meta':
        // FullBox: 4 bytes version/flags before children
        if (boxStart + 4 <= boxEnd) {
          _scanMp4Boxes(bytes, boxStart + 4, boxEnd, out);
        }
      case 'ilst':
        _parseMp4Ilst(bytes, boxStart, boxEnd, out);
      case 'mvhd':
        _parseMp4Mvhd(bytes, boxStart, boxEnd, out);
    }
    pos = boxEnd;
  }
}

void _parseMp4Mvhd(Uint8List bytes, int start, int end, _TagFields out) {
  if (start + 20 > end) return;
  final version = bytes[start];
  int timescale;
  int duration;
  if (version == 1) {
    if (start + 32 > end) return;
    timescale = _readUint32BE(bytes, start + 20);
    duration = _readUint64BE(bytes, start + 24);
  } else {
    timescale = _readUint32BE(bytes, start + 12);
    duration = _readUint32BE(bytes, start + 16);
  }
  if (timescale > 0 && duration > 0) {
    out.durationMs = ((duration * 1000) / timescale).round();
  }
}

void _parseMp4Ilst(Uint8List bytes, int start, int end, _TagFields out) {
  var pos = start;
  while (pos + 8 <= end) {
    final size = _readUint32BE(bytes, pos);
    if (size < 8 || pos + size > end) break;
    final type = _ascii(bytes, pos + 4, pos + 8);
    final itemEnd = pos + size;
    // 在 item 里找 `data` 子 box
    var sub = pos + 8;
    while (sub + 16 <= itemEnd) {
      final subSize = _readUint32BE(bytes, sub);
      final subType = _ascii(bytes, sub + 4, sub + 8);
      if (subSize < 16 || sub + subSize > itemEnd) break;
      if (subType == 'data') {
        final dataType = _readUint32BE(bytes, sub + 8);
        final payload = Uint8List.sublistView(bytes, sub + 16, sub + subSize);
        if (type == '\xA9nam') {
          out.title ??= utf8.decode(payload, allowMalformed: true).trim();
        } else if (type == '\xA9ART' || type == 'aART') {
          out.artist ??= utf8.decode(payload, allowMalformed: true).trim();
        } else if (type == '\xA9alb') {
          out.album ??= utf8.decode(payload, allowMalformed: true).trim();
        } else if (type == 'trkn' && payload.length >= 4 && out.trackNo == 0) {
          out.trackNo = (payload[2] << 8) | payload[3];
        } else if (type == 'covr' &&
            out.coverBytes == null &&
            payload.length >= 16) {
          out.coverBytes = Uint8List.fromList(payload);
          out.coverMime = dataType == 14 ? 'image/png' : 'image/jpeg';
        }
        break;
      }
      sub += subSize;
    }
    pos = itemEnd;
  }
}
