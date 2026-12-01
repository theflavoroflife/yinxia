// mDNS 发现局域网里的 yinxiad（design.md §6.8 / §17.5）：把 PTR 查询发到
// 224.0.0.251:5353，yinxiad **单播**答回我们的临时端口（server/src/mdns.cpp 文件头），
// 所以这边不用加入组、也不用绑 5353，更不用 Android 的 MulticastLock。
//
// 自己写这一百来行而不引 multicast_dns 包：只问一个问题、只认四种记录，引个包
// 不划算；而且应答是单播的，主机地址直接取数据报的来源，省掉 A 记录那一跳。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// 一台被发现的服务器。[host] 是应答数据报的来源地址。
class DiscoveredServer {
  const DiscoveredServer({
    required this.host,
    required this.port,
    required this.name,
    required this.version,
    required this.tls,
    required this.fingerprint,
    this.id = '',
  });

  /// `http://host:port` 或 `https://host:port`。
  String get baseUrl => '${tls ? 'https' : 'http'}://$host:$port';

  /// 设置页列表里显示的「名字 · 地址」。
  String get label => '$name · $host:$port';

  final String host;
  final int port;
  final String name;
  final String version;

  /// TXT 里 tls=yes（服务器带 --tls 跑的）。
  final bool tls;

  /// TXT 里 fp=（服务器证书指纹；明文 HTTP 的是空串）。
  final String fingerprint;
  final String id;

  @override
  bool operator ==(Object other) =>
      other is DiscoveredServer && other.host == host && other.port == port;

  @override
  int get hashCode => Object.hash(host, port);
}

/// 服务类型（RFC 6762 的 `_服务._tcp.local`）。
const kSyncServiceName = '_yinxia._tcp.local';

const _kMdnsGroup = '224.0.0.251';
const _kMdnsPort = 5353;
const _kTypePTR = 12;
const _kTypeTXT = 16;
const _kTypeSRV = 33;

/// 发一轮查询，收 [timeout] 这么久（每 600ms 重发一次），返回去重后的服务器。
/// [group] / [port] 给用例指到本机的假应答器。查询发到多播地址，应答单播回来，
/// 所以 socket 绑临时端口就够。
Future<List<DiscoveredServer>> discoverSyncServers({
  Duration timeout = const Duration(seconds: 2),
  String group = _kMdnsGroup,
  int port = _kMdnsPort,
}) async {
  final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0,
      reuseAddress: true);
  final query = buildPtrQuery(kSyncServiceName);
  final destination = InternetAddress(group);
  final found = <DiscoveredServer>{};
  final deadline = DateTime.now().add(timeout);
  // 每 600ms 重发一次（有人没听见），直到窗口结束。
  final resend = Timer.periodic(const Duration(milliseconds: 600), (_) {
    sock.send(query, destination, port);
  });
  sock.send(query, destination, port);
  final events = StreamIterator<RawSocketEvent>(sock);
  try {
    while (DateTime.now().isBefore(deadline)) {
      final remaining = deadline.difference(DateTime.now());
      // 等下一个事件；窗口到了就不再等（moveNext 还挂着也没事，cancel 会收）。
      if (!await events.moveNext().timeout(remaining, onTimeout: () => false)) {
        break;
      }
      final event = events.current;
      if (event == RawSocketEvent.read) {
        while (true) {
          final datagram = sock.receive();
          if (datagram == null) break;
          final server =
              parseMdnsResponse(datagram.data, datagram.address.address);
          if (server != null) found.add(server);
        }
      } else if (event == RawSocketEvent.closed ||
          event == RawSocketEvent.readClosed) {
        break;
      }
    }
  } finally {
    resend.cancel();
    await events.cancel();
    sock.close();
  }
  return found.toList()..sort((a, b) => a.label.compareTo(b.label));
}

/// 标准的 PTR 查询：事务 id 随机、一个问题。
Uint8List buildPtrQuery(String serviceName, {int? transactionId}) {
  final out = BytesBuilder();
  final id = transactionId ?? (DateTime.now().microsecondsSinceEpoch & 0xffff);
  out.add([(id >> 8) & 0xff, id & 0xff]);
  out.add([0, 0, 0, 1, 0, 0, 0, 0, 0, 0]); // flags / QD=1 / AN / NS / AR
  _putName(out, serviceName);
  out.add([0, _kTypePTR, 0, 1]); // PTR, IN
  return out.takeBytes();
}

/// 解析一份应答：认 PTR / SRV / TXT，其余记录跳过。[sourceHost] 是数据报来源。
/// 不是给我们的应答（没有 `_yinxia` 的 PTR）返回 null。
DiscoveredServer? parseMdnsResponse(Uint8List data, String sourceHost) {
  if (data.length < 12) return null;
  final flags = (data[2] << 8) | data[3];
  if (flags & 0x8000 == 0) return null; // 不是应答
  final qd = (data[4] << 8) | data[5];
  final an = (data[6] << 8) | data[7];
  var pos = 12;
  for (var i = 0; i < qd; i++) {
    final n = _skipName(data, pos);
    if (n < 0) return null;
    pos = n + 4;
  }
  String? instance;
  String? name;
  String? version;
  String? fingerprint;
  bool? tls;
  int? srvPort;
  for (var i = 0; i < an; i++) {
    final nameResult = _readName(data, pos);
    if (nameResult == null) return null;
    pos = nameResult.$2;
    if (pos + 10 > data.length) return null;
    final type = (data[pos] << 8) | data[pos + 1];
    pos += 8; // type + class + ttl
    final rdlen = (data[pos] << 8) | data[pos + 1];
    pos += 2;
    if (pos + rdlen > data.length) return null;
    final rdata = Uint8List.sublistView(data, pos, pos + rdlen);
    pos += rdlen;
    if (type == _kTypePTR) {
      final target = _readName(rdata, 0);
      if (target != null && nameResult.$1.toLowerCase() == kSyncServiceName) {
        instance = target.$1;
      }
    } else if (type == _kTypeSRV) {
      // priority(2) weight(2) port(2)
      if (rdata.length >= 6) srvPort = (rdata[4] << 8) | rdata[5];
    } else if (type == _kTypeTXT) {
      var i2 = 0;
      while (i2 < rdata.length) {
        final len = rdata[i2++];
        if (i2 + len > rdata.length) break;
        final kv =
            utf8.decode(rdata.sublist(i2, i2 + len), allowMalformed: true);
        i2 += len;
        final eq = kv.indexOf('=');
        if (eq <= 0) {
          continue;
        }
        final key = kv.substring(0, eq);
        final value = kv.substring(eq + 1);
        switch (key) {
          case 'name':
            name = value;
          case 'version':
            version = value;
          case 'fp':
            fingerprint = value;
          case 'tls':
            tls = value == 'yes';
          case 'port':
            srvPort ??= int.tryParse(value);
        }
      }
    }
  }
  if (instance == null) return null;
  final id = instance.startsWith('yinxiad-')
      ? instance.substring(8, instance.indexOf('.'))
      : '';
  return DiscoveredServer(
    host: sourceHost,
    port: srvPort ?? 8720,
    name: name ?? instance,
    version: version ?? '',
    tls: tls ?? false,
    fingerprint: fingerprint ?? '',
    id: id,
  );
}

void _putName(BytesBuilder out, String name) {
  for (final label in name.split('.')) {
    final bytes = ascii.encode(label);
    if (bytes.isEmpty || bytes.length > 63) continue;
    out.add([bytes.length]);
    out.add(bytes);
  }
  out.add([0]);
}

/// 读一个名字（跟压缩指针），返回 (名字, 之后的偏移)；坏了返回 null。
(String, int)? _readName(Uint8List d, int pos) {
  final labels = <String>[];
  var i = pos;
  var end = -1;
  var hops = 0;
  while (true) {
    if (i >= d.length || hops++ > 64) return null;
    final len = d[i];
    if (len == 0) {
      return (labels.join('.'), end < 0 ? i + 1 : end);
    }
    if (len & 0xc0 == 0xc0) {
      if (i + 1 >= d.length) return null;
      final target = ((len & 0x3f) << 8) | d[i + 1];
      if (end < 0) end = i + 2;
      if (target >= i) return null; // 只许往前指
      i = target;
      continue;
    }
    if (len & 0xc0 != 0 || i + 1 + len > d.length) return null;
    labels.add(ascii.decode(d.sublist(i + 1, i + 1 + len), allowInvalid: true));
    i += 1 + len;
  }
}

int _skipName(Uint8List d, int pos) {
  final r = _readName(d, pos);
  return r?.$2 ?? -1;
}
