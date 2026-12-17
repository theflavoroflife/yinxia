// App 图标生成器（§9.2 图标）：纯 Dart、零依赖，画出来的产物进仓库，
// 构建时不跑它——改了造型才需要重跑：
//
//   cd app && dart run tool/gen_icon.dart
//
// 产物：
//  · windows/runner/resources/app_icon.ico —— exe 图标、窗口图标、托盘
//    图标（runner 按 SM_CXSMICON 取小号）、安装包图标都是这一份。
//    16–64 是经典 32 位 DIB 条目（老 API 只认这个），256 是 PNG 条目
//    （Vista 起的约定，体积小一个量级）。
//  · android/app/src/main/res/mipmap-*/ic_launcher.png —— 五档密度（旧版兼容）。
//  · android/app/src/main/res/mipmap-*/ic_launcher_round.png —— 圆形桌面图标（API 25+）。
//  · android/app/src/main/res/mipmap-*/ic_launcher_foreground.png —— Android 8.0+
//    自适应图标前景层（108dp 规格：108–432px，透明底 + 安全区内白色均衡器竖条），
//    搭配 mipmap-anydpi-v26/ic_launcher*.xml 与 drawable/ic_launcher_background.xml。
//  · ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-*.png —— iOS 全套
//    15 张不透明直角方图（24 位 RGB，无 alpha 通道；iOS 系统自裁圆角，透明角会
//    被填黑且会被商店拒审）。
//  · web/icons/Icon-192.png、Icon-512.png —— 网页端加到桌面 / 书签用的图标
//    （design.md §23.5），和桌面/移动端同一个红色渐变圆角方块。
//  · web/icons/Icon-maskable-192.png、Icon-maskable-512.png —— maskable 版：
//    满铺的直角方块（系统自己裁圆角），竖条缩到中间安全区里。
//  · web/favicon.png —— 浏览器标签页上的图标，32px。
//
// 造型：全端（Windows / Android / iOS / Web）统一红色渐变背景 + 白色均衡器
// 竖条，和侧边栏 leading 的 Icons.graphic_eq 一个意思。≤24px 只画 3 根粗条
// ——5 根在 16px 上每根不到 1.5px，糊成一片。
// 抗锯齿靠每像素超采样（<512px 8×8，≥512px 4×4），形状都是解析式（圆角矩形），
// 不需要光栅库。
import 'dart:io';
import 'dart:typed_data';

const _brandBackground = (top: [0xFF, 0x3A, 0x3A], bottom: [0xC7, 0x19, 0x37]);

void main() {
  final root = File.fromUri(Platform.script).parent.parent.path;

  const icoSizes = [16, 20, 24, 32, 40, 48, 64, 256];
  final ico =
      _buildIco([for (final size in icoSizes) _render(size, _brandBackground)]);
  _write('$root/windows/runner/resources/app_icon.ico', ico);

  const android = {
    'mdpi': 48,
    'hdpi': 72,
    'xhdpi': 96,
    'xxhdpi': 144,
    'xxxhdpi': 192,
  };
  for (final e in android.entries) {
    final dir = '$root/android/app/src/main/res/mipmap-${e.key}';
    _write(
        '$dir/ic_launcher.png', _encodePng(_render(e.value, _brandBackground)));
    _write(
        '$dir/ic_launcher_round.png',
        _encodePng(_render(e.value, _brandBackground,
            circular: true, barScale: 0.86)));
    // Android 自适应图标规范画布为 108dp（legacy 48dp 的 2.25 倍），核心视觉留在 66dp 安全圆内。
    final fgSize = (e.value * 9) ~/ 4;
    _write(
        '$dir/ic_launcher_foreground.png',
        _encodePng(_render(fgSize, _brandBackground,
            foregroundOnly: true, barScale: 0.62)));
  }

  // iOS 全套 AppIcon：满铺直角方图 + 无 alpha 通道 RGB PNG，竖条略缩到 0.90 留足呼吸感。
  const iosIcons = {
    'Icon-App-20x20@1x.png': 20,
    'Icon-App-20x20@2x.png': 40,
    'Icon-App-20x20@3x.png': 60,
    'Icon-App-29x29@1x.png': 29,
    'Icon-App-29x29@2x.png': 58,
    'Icon-App-29x29@3x.png': 87,
    'Icon-App-40x40@1x.png': 40,
    'Icon-App-40x40@2x.png': 80,
    'Icon-App-40x40@3x.png': 120,
    'Icon-App-60x60@2x.png': 120,
    'Icon-App-60x60@3x.png': 180,
    'Icon-App-76x76@1x.png': 76,
    'Icon-App-76x76@2x.png': 152,
    'Icon-App-83.5x83.5@2x.png': 167,
    'Icon-App-1024x1024@1x.png': 1024,
  };
  final iosDir = '$root/ios/Runner/Assets.xcassets/AppIcon.appiconset';
  final iosCache = <int, List<int>>{};
  for (final e in iosIcons.entries) {
    final bytes = iosCache.putIfAbsent(
      e.value,
      () => _encodePng(
        _render(e.value, _brandBackground, fullBleed: true, barScale: 0.90),
        opaque: true,
      ),
    );
    _write('$iosDir/${e.key}', bytes);
  }

  for (final size in [192, 512]) {
    _write('$root/web/icons/Icon-$size.png',
        _encodePng(_render(size, _brandBackground)));
    _write(
        '$root/web/icons/Icon-maskable-$size.png',
        _encodePng(
            _render(size, _brandBackground, fullBleed: true, barScale: 0.78)));
  }
  _write('$root/web/favicon.png', _encodePng(_render(32, _brandBackground)));
}

void _write(String path, List<int> bytes) {
  File(path).writeAsBytesSync(bytes);
  stdout.writeln('${bytes.length.toString().padLeft(7)}  $path');
}

/// 一张 RGBA 图（非预乘，行优先，自上而下）。
class _Image {
  _Image(this.size) : rgba = Uint8List(size * size * 4);
  final int size;
  final Uint8List rgba;
}

/// 单位坐标系（0..1）里的圆角矩形。
class _RRect {
  const _RRect(this.l, this.t, this.r, this.b, this.radius);
  final double l, t, r, b, radius;

  bool contains(double x, double y) {
    if (x < l || x > r || y < t || y > b) return false;
    final lowX = l + radius;
    final highX = r - radius;
    final cx = lowX >= highX ? (l + r) / 2 : x.clamp(lowX, highX);
    final lowY = t + radius;
    final highY = b - radius;
    final cy = lowY >= highY ? (t + b) / 2 : y.clamp(lowY, highY);
    final dx = x - cx, dy = y - cy;
    return dx * dx + dy * dy <= radius * radius;
  }
}

/// [fullBleed]：满铺直角方块（无透明圆角），用于 iOS AppIcon 和网页 maskable
/// 图标——系统按自己的形状裁圆角。
/// [circular]：圆形裁切，用于 Android `ic_launcher_round.png`。
/// [foregroundOnly]：仅输出透明底白色竖条前景，用于 Android 自适应图标。
/// [barScale]：竖条整体缩放（maskable 需缩到 0.78 留在 80% 安全圆内，iOS 用 0.90，
/// Android 自适应前景用 0.62 留在 66/108 安全区内）。
_Image _render(int size, ({List<int> top, List<int> bottom}) background,
    {bool fullBleed = false,
    bool circular = false,
    bool foregroundOnly = false,
    double barScale = 1.0}) {
  // 背景：小尺寸满铺（16px 上留边就只剩 14px 了），大尺寸留一点边，和
  // 系统图标的视觉重量对齐。
  final inset = fullBleed || foregroundOnly || size <= 32 ? 0.0 : 0.04;
  final bgRadius = fullBleed ? 0.0 : (circular ? (1 - inset * 2) / 2 : 0.22);
  final bg = _RRect(inset, inset, 1 - inset, 1 - inset, bgRadius);

  // 均衡器竖条：以中线为轴上下对称，高度是背景边长的比例。
  final scale = barScale;
  final heights = [
    for (final h in size <= 24
        ? const [0.40, 0.66, 0.50]
        : const [0.32, 0.58, 0.44, 0.68, 0.38])
      h * scale,
  ];
  final barWidth = (size <= 24 ? 0.16 : 0.085) * scale;
  final gap = (size <= 24 ? 0.10 : 0.06) * scale;
  final total = heights.length * barWidth + (heights.length - 1) * gap;
  final bars = <_RRect>[];
  for (var i = 0; i < heights.length; i++) {
    final l = (1 - total) / 2 + i * (barWidth + gap);
    final h = heights[i];
    bars.add(_RRect(l, 0.5 - h / 2, l + barWidth, 0.5 + h / 2, barWidth / 2));
  }

  final (:top, :bottom) = background;
  final ss = size >= 512 ? 4 : 8;
  final img = _Image(size);
  for (var py = 0; py < size; py++) {
    for (var px = 0; px < size; px++) {
      // 预乘累加：边缘像素一半背景一半透明时颜色不发灰。
      var r = 0.0, g = 0.0, b = 0.0, a = 0.0;
      for (var sy = 0; sy < ss; sy++) {
        for (var sx = 0; sx < ss; sx++) {
          final x = (px + (sx + 0.5) / ss) / size;
          final y = (py + (sy + 0.5) / ss) / size;
          final inBar = bars.any((bar) => bar.contains(x, y));
          if (foregroundOnly) {
            if (!inBar) continue;
            r += 255;
            g += 255;
            b += 255;
            a += 1;
            continue;
          }
          if (!bg.contains(x, y)) continue;
          if (inBar) {
            r += 255;
            g += 255;
            b += 255;
          } else {
            final t = (y - bg.t) / (bg.b - bg.t);
            r += top[0] + (bottom[0] - top[0]) * t;
            g += top[1] + (bottom[1] - top[1]) * t;
            b += top[2] + (bottom[2] - top[2]) * t;
          }
          a += 1;
        }
      }
      final o = (py * size + px) * 4;
      if (a == 0) continue;
      img.rgba[o] = (r / a).round();
      img.rgba[o + 1] = (g / a).round();
      img.rgba[o + 2] = (b / a).round();
      img.rgba[o + 3] = (a / (ss * ss) * 255).round();
    }
  }
  return img;
}

// —— ICO 容器 ——

List<int> _buildIco(List<_Image> images) {
  final entries = [
    for (final img in images)
      img.size >= 256 ? _encodePng(img) : _encodeDib(img),
  ];
  final out = BytesBuilder();
  final header = ByteData(6)
    ..setUint16(0, 0, Endian.little) // reserved
    ..setUint16(2, 1, Endian.little) // type = icon
    ..setUint16(4, images.length, Endian.little);
  out.add(header.buffer.asUint8List());
  var offset = 6 + 16 * images.length;
  for (var i = 0; i < images.length; i++) {
    final s = images[i].size;
    final dir = ByteData(16)
      ..setUint8(0, s >= 256 ? 0 : s) // 0 表示 256
      ..setUint8(1, s >= 256 ? 0 : s)
      ..setUint8(2, 0) // 调色板数
      ..setUint8(3, 0)
      ..setUint16(4, 1, Endian.little) // planes
      ..setUint16(6, 32, Endian.little) // bpp
      ..setUint32(8, entries[i].length, Endian.little)
      ..setUint32(12, offset, Endian.little);
    out.add(dir.buffer.asUint8List());
    offset += entries[i].length;
  }
  for (final e in entries) {
    out.add(e);
  }
  return out.toBytes();
}

/// ICO 里的 DIB 条目：BITMAPINFOHEADER（高度写两倍：XOR + AND 两张）+
/// 自下而上的 BGRA + 全零 AND 掩码（32 位图标靠 alpha，掩码只是占位）。
List<int> _encodeDib(_Image img) {
  final s = img.size;
  final maskStride = ((s + 31) ~/ 32) * 4;
  final header = ByteData(40)
    ..setUint32(0, 40, Endian.little)
    ..setInt32(4, s, Endian.little)
    ..setInt32(8, s * 2, Endian.little)
    ..setUint16(12, 1, Endian.little)
    ..setUint16(14, 32, Endian.little)
    ..setUint32(16, 0, Endian.little) // BI_RGB
    ..setUint32(20, s * s * 4 + maskStride * s, Endian.little);
  final out = BytesBuilder()..add(header.buffer.asUint8List());
  final row = Uint8List(s * 4);
  for (var y = s - 1; y >= 0; y--) {
    for (var x = 0; x < s; x++) {
      final o = (y * s + x) * 4;
      row[x * 4] = img.rgba[o + 2];
      row[x * 4 + 1] = img.rgba[o + 1];
      row[x * 4 + 2] = img.rgba[o];
      row[x * 4 + 3] = img.rgba[o + 3];
    }
    out.add(row);
  }
  out.add(Uint8List(maskStride * s));
  return out.toBytes();
}

// —— PNG ——

/// [opaque] 为 true 时输出 24 位 RGB（colorType = 2，无 alpha 通道），满足 iOS
/// AppIcon 规范；否则输出 32 位 RGBA（colorType = 6）。
List<int> _encodePng(_Image img, {bool opaque = false}) {
  final s = img.size;
  // 每行前缀一个 filter 字节（0 = None）。图标就几十 KB，不值得挑滤波器。
  final raw = BytesBuilder();
  if (opaque) {
    final row = Uint8List(s * 3);
    for (var y = 0; y < s; y++) {
      raw.addByte(0);
      for (var x = 0; x < s; x++) {
        final o = (y * s + x) * 4;
        row[x * 3] = img.rgba[o];
        row[x * 3 + 1] = img.rgba[o + 1];
        row[x * 3 + 2] = img.rgba[o + 2];
      }
      raw.add(row);
    }
  } else {
    for (var y = 0; y < s; y++) {
      raw.addByte(0);
      raw.add(Uint8List.sublistView(img.rgba, y * s * 4, (y + 1) * s * 4));
    }
  }
  final ihdr = ByteData(13)
    ..setUint32(0, s)
    ..setUint32(4, s)
    ..setUint8(8, 8) // bit depth
    ..setUint8(9, opaque ? 2 : 6) // RGB / RGBA
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);
  final out = BytesBuilder()
    ..add(const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  _chunk(out, 'IHDR', ihdr.buffer.asUint8List());
  _chunk(out, 'IDAT', ZLibEncoder(level: 9).convert(raw.toBytes()));
  _chunk(out, 'IEND', const []);
  return out.toBytes();
}

void _chunk(BytesBuilder out, String type, List<int> data) {
  final body = [...type.codeUnits, ...data];
  out
    ..add((ByteData(4)..setUint32(0, data.length)).buffer.asUint8List())
    ..add(body)
    ..add((ByteData(4)..setUint32(0, _crc32(body))).buffer.asUint8List());
}

final _crcTable = List<int>.generate(256, (n) {
  var c = n;
  for (var k = 0; k < 8; k++) {
    c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
  }
  return c;
});

int _crc32(List<int> bytes) {
  var c = 0xFFFFFFFF;
  for (final b in bytes) {
    c = _crcTable[(c ^ b) & 0xFF] ^ (c >> 8);
  }
  return c ^ 0xFFFFFFFF;
}
