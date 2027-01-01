// 群晖 QuickConnect 只读音乐源单元测试：覆盖 ID 规范化、发现与区域跳转、
// request_tunnel 回退、登录与会话过期自动续登、共享目录/分页列目录、stat、
// Range 流式读取以及只读保护。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yinxia/features/sources/storage_provider.dart';
import 'package:yinxia/features/sources/synology_provider.dart';

void main() {
  group('normalizeQuickConnectId', () {
    test('normalizes plain id and full quickconnect urls', () {
      expect(normalizeQuickConnectId('  MyNAS  '), 'mynas');
      expect(
        normalizeQuickConnectId('https://MyNAS.quickconnect.to/'),
        'mynas',
      );
      expect(
        normalizeQuickConnectId('https://demo_01.cn.quickconnect.to:443/web'),
        'demo_01',
      );
      expect(normalizeQuickConnectId('home-nas.quickconnect.cn'), 'home-nas');
      expect(
        normalizeQuickConnectId('https://leving.cn6.quickconnect.cn/'),
        'leving',
      );
      expect(
        normalizeQuickConnectId('https://leving.direct.quickconnect.to:5001/'),
        'leving',
      );
    });

    test('rejects invalid quickconnect ids', () {
      expect(
        () => normalizeQuickConnectId('bad id!'),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.protocol)),
      );
      expect(normalizeQuickConnectId(''), '');
    });
  });

  group('SynologyProvider', () {
    late HttpServer nasServer;
    late Uri nasBase;
    late int authCount;
    late bool expireNextList;
    late int listOffsetSeen;
    late String? lastRangeHeader;
    late int? forcedAuthError;
    final audioBytes = Uint8List.fromList(List.generate(64, (i) => i));

    setUp(() async {
      authCount = 0;
      expireNextList = false;
      listOffsetSeen = -1;
      lastRangeHeader = null;
      forcedAuthError = null;
      nasServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      nasBase = Uri.parse('http://127.0.0.1:${nasServer.port}');

      nasServer.listen((req) async {
        final q = req.uri.queryParameters;
        resJson(Map<String, Object?> body, {int status = 200}) async {
          req.response.statusCode = status;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(body));
          await req.response.close();
        }

        if (req.uri.path == '/webapi/query.cgi') {
          await resJson({'success': true, 'data': {}});
          return;
        }

        if (req.uri.path == '/webapi/auth.cgi') {
          authCount++;
          if (forcedAuthError != null) {
            await resJson({
              'success': false,
              'error': {'code': forcedAuthError},
            });
            return;
          }
          await resJson({
            'success': true,
            'data': {'sid': 'sid-$authCount'},
          });
          return;
        }

        if (req.uri.path == '/webapi/entry.cgi') {
          final api = q['api'];
          final method = q['method'];
          if (api == 'SYNO.FileStation.List' && method == 'list_share') {
            await resJson({
              'success': true,
              'data': {
                'shares': [
                  {'path': '/music', 'name': 'music', 'isdir': true},
                ],
              },
            });
            return;
          }
          if (api == 'SYNO.FileStation.List' && method == 'list') {
            if (expireNextList) {
              expireNextList = false;
              await resJson({
                'success': false,
                'error': {'code': 119},
              });
              return;
            }
            final offset = int.parse(q['offset'] ?? '0');
            listOffsetSeen = offset;
            if (offset == 0) {
              await resJson({
                'success': true,
                'data': {
                  'total': 2,
                  'files': [
                    {
                      'path': '/music/a.flac',
                      'name': 'a.flac',
                      'isdir': false,
                      'additional': {
                        'size': 64,
                        'time': {'mtime': 1700000000},
                      },
                    },
                  ],
                },
              });
            } else {
              await resJson({
                'success': true,
                'data': {
                  'total': 2,
                  'files': [
                    {
                      'path': '/music/Rock',
                      'name': 'Rock',
                      'isdir': true,
                      'additional': {
                        'time': {'mtime': 1700000001},
                      },
                    },
                  ],
                },
              });
            }
            return;
          }
          if (api == 'SYNO.FileStation.List' && method == 'getinfo') {
            final paths = jsonDecode(q['path'] ?? '[]') as List;
            if (paths.first == '/music/missing.flac') {
              await resJson({
                'success': false,
                'error': {'code': 408},
              });
              return;
            }
            await resJson({
              'success': true,
              'data': {
                'files': [
                  {
                    'path': '/music/a.flac',
                    'name': 'a.flac',
                    'isdir': false,
                    'additional': {
                      'size': 64,
                      'time': {'mtime': 1700000000},
                    },
                  },
                ],
              },
            });
            return;
          }
          if (api == 'SYNO.FileStation.Download' && method == 'download') {
            lastRangeHeader = req.headers.value(HttpHeaders.rangeHeader);
            if (lastRangeHeader != null &&
                lastRangeHeader!.startsWith('bytes=')) {
              final spec = lastRangeHeader!.substring(6).split('-');
              final start = int.parse(spec[0]);
              final end =
                  spec[1].isEmpty ? audioBytes.length - 1 : int.parse(spec[1]);
              final slice = audioBytes.sublist(start, end + 1);
              req.response.statusCode = HttpStatus.partialContent;
              req.response.contentLength = slice.length;
              req.response.headers.set(
                HttpHeaders.contentRangeHeader,
                'bytes $start-$end/${audioBytes.length}',
              );
              req.response.add(slice);
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.ok;
            req.response.contentLength = audioBytes.length;
            req.response.add(audioBytes);
            await req.response.close();
            return;
          }
        }

        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });
    });

    tearDown(() async {
      await nasServer.close(force: true);
    });

    test('discovers server via Serv.php and decodes gzip responses', () async {
      final commands = <String>[];
      final serv = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => serv.close(force: true));
      serv.listen((req) async {
        final body =
            jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
        commands.add(body['command'] as String);
        req.response.headers.contentType = ContentType.json;
        req.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
        final payload = body['command'] == 'get_server_info'
            ? {
                'errno': 0,
                'server': {
                  'interface': [
                    {'ip': '127.0.0.1'},
                  ],
                },
                'service': {
                  'port': nasServer.port,
                  'relay_ip': '',
                  'relay_dn': '',
                },
              }
            : {
                'errno': 0,
                'service': {'relay_dn': ''},
              };
        req.response.add(gzip.encode(utf8.encode(jsonEncode(payload))));
        await req.response.close();
      });

      final autoOffClient = HttpClient()..autoUncompress = false;
      addTearDown(() => autoOffClient.close(force: true));

      final provider = SynologyProvider(
        qcId: 'mynas',
        username: 'music',
        password: 'secret',
        client: autoOffClient,
        discoveryEndpoint: Uri.parse('http://127.0.0.1:${serv.port}/Serv.php'),
        directBase: nasBase,
      );
      addTearDown(provider.close);

      await provider.ensureAuthorized();
      expect(authCount, 1);
      expect(commands, isEmpty); // directBase skips discovery

      final provider2 = SynologyProvider(
        qcId: 'mynas',
        username: 'music',
        password: 'secret',
        client: autoOffClient,
        discoveryEndpoint: Uri.parse('http://127.0.0.1:${serv.port}/Serv.php'),
      );
      addTearDown(provider2.close);
      await expectLater(
        provider2.ensureAuthorized(),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.offline)),
      );
      expect(commands, containsAll(['get_server_info', 'request_tunnel']));
    });

    test(
        'lists shares, paginates folder, auto re-logins on 119, and reads range',
        () async {
      final provider = SynologyProvider(
        qcId: 'mynas',
        username: 'music',
        password: 'secret',
        directBase: nasBase,
      );
      addTearDown(provider.close);

      final shares = await provider.list('/');
      expect(shares, hasLength(1));
      expect(shares.first.path, 'music');
      expect(shares.first.locator, '/music');
      expect(shares.first.isDir, isTrue);

      expireNextList = true;
      final entries = await provider.list('music');
      expect(authCount, 2); // initial + auto re-login after 119
      expect(listOffsetSeen, 1);
      expect(entries.map((e) => e.path), ['music/a.flac', 'music/Rock']);
      expect(entries.first.locator, '/music/a.flac');

      final info = await provider.stat('music/a.flac');
      expect(info?.size, 64);
      expect(info?.path, 'music/a.flac');
      expect(await provider.stat('music/missing.flac'), isNull);

      final body = await provider.openRead(info!, start: 10, endInclusive: 19);
      final chunks = await body.stream.toList();
      final bytes = chunks.expand((c) => c).toList();
      expect(lastRangeHeader, 'bytes=10-19');
      expect(bytes, audioBytes.sublist(10, 20));
    });

    test('maps wrong password and 2FA errors clearly and blocks writes',
        () async {
      final provider = SynologyProvider(
        qcId: 'mynas',
        username: 'music',
        password: 'wrong',
        directBase: nasBase,
      );
      addTearDown(provider.close);

      forcedAuthError = 400;
      await expectLater(
        provider.ensureAuthorized(),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.authRequired)
            .having((e) => e.message, 'message', contains('账号或密码'))),
      );

      forcedAuthError = 403;
      await expectLater(
        provider.ensureAuthorized(),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.authRequired)
            .having((e) => e.message, 'message', contains('两步验证'))),
      );

      expect(provider.caps.canWrite, isFalse);
      await expectLater(
        provider.writeFile('music/x.flac', Uint8List(1)),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.unsupported)),
      );
      await expectLater(
        provider.delete('music/x.flac'),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.unsupported)),
      );
      await expectLater(
        provider.mkdirs('music/new'),
        throwsA(isA<StorageException>()
            .having((e) => e.code, 'code', StorageErrorCode.unsupported)),
      );
    });
  });
}
