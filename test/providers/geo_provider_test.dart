import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:teapodstream/core/crypto/sha256.dart';
import 'package:teapodstream/core/models/app_message.dart';
import 'package:teapodstream/core/constants/app_constants.dart';
import 'package:teapodstream/core/services/geodata_service.dart';
import 'package:teapodstream/core/services/settings_service.dart';
import 'package:teapodstream/core/services/tunnel_socks.dart';
import 'package:teapodstream/core/models/app_settings.dart';
import 'package:teapodstream/providers/geo_provider.dart';
import 'package:teapodstream/providers/vpn_provider.dart';

import '../helpers/local_server.dart';

const _channel = MethodChannel(AppConstants.methodChannel);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory dir;
  late String? filesDir;
  late ProviderContainer c;
  final calls = <String>[];

  /// When set, the next `getFilesDir` waits for it (once).
  Completer<void>? holdFilesDir;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('geo');
    filesDir = dir.path;
    calls.clear();
    holdFilesDir = null;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call.method);
      if (call.method == 'getFilesDir' && holdFilesDir != null) {
        final hold = holdFilesDir!;
        holdFilesDir = null;
        await hold.future;
      }
      return call.method == 'getFilesDir' ? filesDir : null;
    });
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    await SettingsService().save(const AppSettings(geoipUrl: 'https://g/ip.dat', geositeUrl: 'https://g/site.dat'));
    c = ProviderContainer();
    addTearDown(() {
      c.dispose();
      dir.deleteSync(recursive: true);
    });
  });

  Future<GeoState> start() async {
    c.listen(geoProvider, (_, _) {});
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    return c.read(geoProvider);
  }

  test('an unreadable geosite.dat fails the index at once, without retries', () async {
    File('${dir.path}/geosite.dat').writeAsStringSync('not a geosite file');
    await expectLater(
      c.read(geositeIndexProvider.future).timeout(const Duration(seconds: 3)),
      throwsA(isA<FormatException>()),
    );
  });

  group('check', () {
    test('missing files ask native to extract the bundled copy', () async {
      expect(await start(), isA<GeoMissing>());
      expect(calls, ['getFilesDir', 'prepareBinaries']);
    });

    test('present files are ready with the last update time', () async {
      File('${dir.path}/geoip.dat').writeAsStringSync('ip');
      File('${dir.path}/geosite.dat').writeAsStringSync('site');
      SharedPreferences.setMockInitialValues({'geo_last_updated': 1700000000000});
      final s = await start();
      expect(s, isA<GeoReady>());
      expect((s as GeoReady).lastUpdated, DateTime.fromMillisecondsSinceEpoch(1700000000000));
      expect(calls, ['getFilesDir']);
    });

    test('no files dir keeps the initial state', () async {
      filesDir = null;
      expect(await start(), isA<GeoMissing>());
    });
  });

  group('download', () {
    late LocalServer server;
    setUp(() async => server = await LocalServer.start());
    tearDown(() => server.close());

    /// Every request goes to [server].
    Future<void> download() async {
      await start();
      await HttpOverrides.runWithHttpOverrides(
        () => c.read(geoProvider.notifier).download(),
        RedirectHttpOverrides(server.port),
      );
    }

    Future<void> pin(Map<String, String> pins) async =>
        (await SharedPreferences.getInstance()).setString('geo_pins', jsonEncode(pins));

    Future<void> trust() => HttpOverrides.runWithHttpOverrides(
      () => c.read(geoProvider.notifier).trust((c.read(geoProvider) as GeoNeedsTrust).sha256ByUrl),
      RedirectHttpOverrides(server.port),
    );

    String hex(String s) => sha256(s.codeUnits).map((b) => b.toRadixString(16).padLeft(2, '0')).join();

    /// Serves `IPDATA` / `SITEDATA!` and, next to them, the `.sha256sum` files from [sums] (404 when absent).
    void serveGeo(Map<String, String> sums, {List<String>? requested}) {
      server.handler = (r) async {
        requested?.add('${r.method} ${r.uri}');
        final path = r.uri.path;
        final body = path.endsWith('.sha256sum') ? sums[path] : (path.endsWith('ip.dat') ? 'IPDATA' : 'SITEDATA!');
        if (body == null) r.response.statusCode = HttpStatus.notFound;
        r.response.contentLength = body?.length ?? 0;
        if (r.method != 'HEAD' && body != null) r.response.write(body);
        await r.response.close();
      };
    }

    test('downloads both files from the configured URLs and checks their published sums', () async {
      final requested = <String>[];
      final states = <GeoState>[];
      c.listen(geoProvider, (_, s) => states.add(s));
      serveGeo({
        '/ip.dat.sha256sum': '${hex('IPDATA')}  geoip.dat\n',
        '/site.dat.sha256sum': hex('SITEDATA!').toUpperCase(),
      }, requested: requested);
      await download();
      expect(requested, [
        'HEAD /ip.dat',
        'HEAD /site.dat',
        'GET /ip.dat',
        'GET /ip.dat.sha256sum',
        'GET /site.dat',
        'GET /site.dat.sha256sum',
      ]);
      expect(File('${dir.path}/geoip.dat').readAsStringSync(), 'IPDATA');
      expect(File('${dir.path}/geosite.dat').readAsStringSync(), 'SITEDATA!');
      expect(File('${dir.path}/geoip.dat.tmp').existsSync(), isFalse);
      expect(c.read(geoProvider), isA<GeoReady>());
      final progress = states.whereType<GeoDownloading>().toList();
      expect(progress.last.total, 15);
      expect(progress.last.downloaded, 15);
      expect((await SharedPreferences.getInstance()).getInt('geo_last_updated'), isNotNull);
    });

    test('HTTP error keeps the old file and reports it', () async {
      File('${dir.path}/geoip.dat').writeAsStringSync('old');
      server.handler = (r) async {
        r.response.statusCode = r.method == 'HEAD' ? 200 : 404;
        await r.response.close();
      };
      await download();
      final s = c.read(geoProvider);
      expect(s, isA<GeoError>());
      expect('${(s as GeoError).message}', 'The geo database server answered HTTP 404');
      expect(File('${dir.path}/geoip.dat').readAsStringSync(), 'old');
    });

    test('a file that does not match its published sum keeps both old files and reports it', () async {
      File('${dir.path}/geoip.dat').writeAsStringSync('old ip');
      File('${dir.path}/geosite.dat').writeAsStringSync('old site');
      serveGeo({'/ip.dat.sha256sum': hex('IPDATA'), '/site.dat.sha256sum': hex('tampered')});
      await download();
      final s = c.read(geoProvider);
      expect(s, isA<GeoError>());
      expect(
        '${(s as GeoError).message}',
        "geosite.dat doesn't match the checksum published next to it; the old geo databases are kept",
      );
      expect(File('${dir.path}/geoip.dat').readAsStringSync(), 'old ip');
      expect(File('${dir.path}/geosite.dat').readAsStringSync(), 'old site');
      expect(dir.listSync().where((f) => f.path.endsWith('.tmp')), isEmpty);
    });

    test('a rename that fails after the first one puts the old files back', () async {
      File('${dir.path}/geoip.dat').writeAsStringSync('old ip');
      // A non-empty directory in geosite.dat's place: the geoip rename succeeds, the geosite one fails.
      File('${dir.path}/geosite.dat/keep').createSync(recursive: true);
      serveGeo({'/ip.dat.sha256sum': hex('IPDATA'), '/site.dat.sha256sum': hex('SITEDATA!')});
      await download();
      expect(c.read(geoProvider), isA<GeoError>());
      expect(File('${dir.path}/geoip.dat').readAsStringSync(), 'old ip');
      expect(File('${dir.path}/geosite.dat/keep').existsSync(), isTrue);
      expect(dir.listSync().where((f) => f.path.endsWith('.tmp') || f.path.endsWith('.bak')), isEmpty);
    });

    test('a source without sums (404, or something else in them) installs nothing until the user trusts it', () async {
      File('${dir.path}/geosite.dat').writeAsStringSync('old site');
      serveGeo({'/site.dat.sha256sum': '<html>not found</html>'});
      await download();
      final s = c.read(geoProvider) as GeoNeedsTrust;
      expect(s.changed, isFalse);
      expect(s.sha256ByUrl, {'https://g/ip.dat': hex('IPDATA'), 'https://g/site.dat': hex('SITEDATA!')});
      expect(File('${dir.path}/geosite.dat').readAsStringSync(), 'old site');
      expect(dir.listSync().where((f) => f.path.endsWith('.tmp')), isEmpty);

      await trust();
      expect(c.read(geoProvider), isA<GeoReady>());
      expect(File('${dir.path}/geosite.dat').readAsStringSync(), 'SITEDATA!');
      expect(await const GeodataService().pins(), s.sha256ByUrl);

      // The same files again: the pins verify them, no question.
      await download();
      expect(c.read(geoProvider), isA<GeoReady>());
    });

    test('a pinned file that changed asks again and keeps the old files', () async {
      await pin({'https://g/ip.dat': hex('IPDATA'), 'https://g/site.dat': hex('older')});
      File('${dir.path}/geosite.dat').writeAsStringSync('old site');
      serveGeo({});
      await download();
      final s = c.read(geoProvider) as GeoNeedsTrust;
      expect(s.changed, isTrue);
      expect(s.sha256ByUrl, {'https://g/site.dat': hex('SITEDATA!')});
      expect(File('${dir.path}/geosite.dat').readAsStringSync(), 'old site');
    });

    test('trust installs only the files the user saw: content that changed after the review asks again', () async {
      serveGeo({});
      await download();
      expect(c.read(geoProvider), isA<GeoNeedsTrust>());
      server.handler = (r) async {
        final path = r.uri.path;
        final body = path.endsWith('.sha256sum') ? null : (path.endsWith('ip.dat') ? 'IPDATA' : 'SWAPPED');
        if (body == null) r.response.statusCode = HttpStatus.notFound;
        if (r.method != 'HEAD' && body != null) r.response.write(body);
        await r.response.close();
      };
      await trust();
      final s = c.read(geoProvider) as GeoNeedsTrust;
      expect(s.sha256ByUrl, {'https://g/ip.dat': hex('IPDATA'), 'https://g/site.dat': hex('SWAPPED')});
      expect(File('${dir.path}/geosite.dat').existsSync(), isFalse);
      expect(await const GeodataService().pins(), isEmpty);
    });

    test('a file trusted with one that changed before the install is asked about again with it', () async {
      serveGeo({});
      await download();
      expect((c.read(geoProvider) as GeoNeedsTrust).sha256ByUrl.keys, hasLength(2));
      // geosite changes between the review and the trust; geoip stays the same.
      var site = 'SWAPPED';
      server.handler = (r) async {
        final path = r.uri.path;
        final body = path.endsWith('.sha256sum') ? null : (path.endsWith('ip.dat') ? 'IPDATA' : site);
        if (body == null) r.response.statusCode = HttpStatus.notFound;
        if (r.method != 'HEAD' && body != null) r.response.write(body);
        await r.response.close();
      };
      await trust();
      final again = c.read(geoProvider) as GeoNeedsTrust;
      expect(again.sha256ByUrl, {'https://g/ip.dat': hex('IPDATA'), 'https://g/site.dat': hex('SWAPPED')});
      expect(again.changed, isFalse);
      // Trusting what was shown now installs both: no endless turns between the two files.
      site = 'SWAPPED';
      await trust();
      expect(c.read(geoProvider), isA<GeoReady>());
      expect(await const GeodataService().pins(), again.sha256ByUrl);
    });

    test('a published sum is checked even for a pinned URL', () async {
      await pin({'https://g/site.dat': hex('SITEDATA!')});
      serveGeo({'/ip.dat.sha256sum': hex('IPDATA'), '/site.dat.sha256sum': hex('tampered')});
      await download();
      expect(c.read(geoProvider), isA<GeoError>());
    });

    test('a big 404 page or a non-UTF-8 body for the sum is not checked, not an error', () async {
      server.handler = (r) async {
        final path = r.uri.path;
        if (path == '/ip.dat.sha256sum') {
          r.response.statusCode = HttpStatus.notFound;
          r.response.write('x' * 20000);
        } else if (path == '/site.dat.sha256sum') {
          r.response.add([0xff, 0xfe, 0x00, 0x80]);
        } else if (r.method != 'HEAD') {
          r.response.write('x');
        }
        await r.response.close();
      };
      await download();
      expect(c.read(geoProvider), isA<GeoNeedsTrust>());
    });

    test('a second download while one runs does nothing', () async {
      final gets = <String>[];
      server.handler = (r) async {
        if (r.method == 'GET') gets.add(r.uri.path);
        if (r.method != 'HEAD' && !r.uri.path.endsWith('.sha256sum')) r.response.write('x');
        if (r.uri.path.endsWith('.sha256sum')) r.response.statusCode = HttpStatus.notFound;
        await r.response.close();
      };
      await start();
      final notifier = c.read(geoProvider.notifier);
      await HttpOverrides.runWithHttpOverrides(
        () => Future.wait([notifier.download(), notifier.download()]),
        RedirectHttpOverrides(server.port),
      );
      expect(gets.where((p) => p == '/ip.dat'), hasLength(1));
      expect(c.read(geoProvider), isA<GeoNeedsTrust>());
    });

    test('a 404 sum declaring more than the default body limit is not checked', () async {
      server.handler = (r) async {
        if (r.uri.path.endsWith('.sha256sum')) {
          r.response.statusCode = HttpStatus.notFound;
          r.response.contentLength = 11 * 1024 * 1024;
          // Headers out, then the connection breaks off: the client stops at the status, the body is never read.
          final socket = await r.response.detachSocket();
          socket.add([0x78]);
          await socket.flush();
          socket.destroy();
          return;
        } else if (r.method != 'HEAD') {
          r.response.write('x');
        }
        await r.response.close();
      };
      await download();
      expect(c.read(geoProvider), isA<GeoNeedsTrust>());
    });

    test(
      'a check overtaken by a download neither extracts the bundled copy nor publishes; one download runs',
      () async {
        final gets = <String>[];
        server.handler = (r) async {
          if (r.method == 'GET') gets.add(r.uri.path);
          if (r.uri.path.endsWith('.sha256sum')) {
            r.response.statusCode = HttpStatus.notFound;
          } else if (r.method != 'HEAD') {
            r.response.write('x');
          }
          await r.response.close();
        };
        await start();
        calls.clear();
        final notifier = c.read(geoProvider.notifier);
        final states = <GeoState>[];
        c.listen(geoProvider, (_, s) => states.add(s));
        await HttpOverrides.runWithHttpOverrides(() async {
          final hold = holdFilesDir = Completer<void>();
          final checking = notifier.check(); // waits in getFilesDir; no files: it would extract and publish GeoMissing
          final first = notifier.download(); // waits for the check
          final second = notifier.download(); // returns at once
          hold.complete();
          await Future.wait([checking, first, second]);
        }, RedirectHttpOverrides(server.port));
        expect(calls, isNot(contains('prepareBinaries')));
        expect(states.whereType<GeoMissing>(), isEmpty);
        expect(gets.where((p) => p == '/ip.dat'), hasLength(1));
        expect(gets.where((p) => p == '/site.dat'), hasLength(1));
        expect(c.read(geoProvider), isA<GeoNeedsTrust>());
      },
    );

    test('a failed sum request is an error, not a skipped check', () async {
      File('${dir.path}/geoip.dat').writeAsStringSync('old ip');
      server.handler = (r) async {
        if (r.uri.path.endsWith('.sha256sum')) r.response.statusCode = HttpStatus.badGateway;
        if (r.method != 'HEAD' && !r.uri.path.endsWith('.sha256sum')) r.response.write('x');
        await r.response.close();
      };
      await download();
      final s = c.read(geoProvider);
      expect('${(s as GeoError).message}', 'The geo database server answered HTTP 502');
      expect(File('${dir.path}/geoip.dat').readAsStringSync(), 'old ip');
      expect(dir.listSync().where((f) => f.path.endsWith('.tmp')), isEmpty);
    });

    test('files over the default body limit report their size', () async {
      const big = 20 * 1024 * 1024;
      final states = <GeoState>[];
      c.listen(geoProvider, (_, s) => states.add(s));
      server.handler = (r) async {
        if (r.method == 'HEAD') {
          r.response.contentLength = big;
        } else {
          r.response.write('x');
        }
        await r.response.close();
      };
      await download();
      expect(states.whereType<GeoDownloading>().last.total, 2 * big);
      expect(c.read(geoProvider), isA<GeoNeedsTrust>());
    });

    test('unknown sizes still download', () async {
      server.handler = (r) async {
        if (r.method != 'HEAD') r.response.write('x');
        await r.response.close();
      };
      await download();
      expect(c.read(geoProvider), isA<GeoNeedsTrust>());
    });

    test('no files dir is an error', () async {
      filesDir = '';
      server.serve('');
      await download();
      expect(c.read(geoProvider), isA<GeoError>());
    });
  });

  group('with a fake service', () {
    late _FakeGeodata fake;
    setUp(() {
      fake = _FakeGeodata();
      c.dispose();
      c = ProviderContainer(overrides: [geodataServiceProvider.overrideWithValue(fake)]);
    });

    test('the notifier publishes the service progress and the time it finished', () async {
      await start();
      final states = <GeoState>[];
      c.listen(geoProvider, (_, s) => states.add(s));
      c.read(tunnelSocksProvider.notifier).set(const TunnelSocks(1080, 'u', 'p'));
      await c.read(geoProvider.notifier).download();
      expect(fake.calls.single, (dir.path, 'https://g/ip.dat', 'https://g/site.dat', 1080));
      expect(
        [for (final s in states.whereType<GeoDownloading>()) (s.downloaded, s.total)],
        [(0, -1), (0, -1), (5, 10), (10, 10)],
      );
      expect((c.read(geoProvider) as GeoReady).lastUpdated, _FakeGeodata.finished);
    });

    test('a source that needs trust is published; trust downloads again with the hashes shown', () async {
      await start();
      fake.error = const GeodataNeedsTrust({'https://g/site.dat': 'ab'}, changed: true);
      await c.read(geoProvider.notifier).download();
      final s = c.read(geoProvider) as GeoNeedsTrust;
      expect(s.sha256ByUrl, {'https://g/site.dat': 'ab'});
      expect(s.changed, isTrue);
      fake.error = null;
      await c.read(geoProvider.notifier).trust(s.sha256ByUrl);
      expect(fake.trustedCalls, [
        <String, String>{},
        {'https://g/site.dat': 'ab'},
      ]);
      expect(c.read(geoProvider), isA<GeoReady>());
      // Nothing shown: no download.
      await c.read(geoProvider.notifier).trust(const {});
      expect(fake.trustedCalls, hasLength(2));
    });

    test('a review confirmed after a check moved the state on still downloads with the hashes shown', () async {
      await start();
      fake.error = const GeodataNeedsTrust({'https://g/site.dat': 'ab'}, changed: false);
      await c.read(geoProvider.notifier).download();
      final shown = (c.read(geoProvider) as GeoNeedsTrust).sha256ByUrl;
      // A lifecycle check while the dialog is open: the kept files are present.
      fake.filesThere = true;
      await c.read(geoProvider.notifier).check();
      expect(c.read(geoProvider), isA<GeoReady>());
      fake.error = null;
      await c.read(geoProvider.notifier).trust(shown);
      expect(fake.trustedCalls.last, {'https://g/site.dat': 'ab'});
    });

    test('overlapping checks are one: the download waits for the extraction that runs', () async {
      await start();
      calls.clear();
      final notifier = c.read(geoProvider.notifier);
      final hold = holdFilesDir = Completer<void>();
      final first = notifier.check(); // waits in getFilesDir
      final second = notifier.check(); // joins the first
      final downloading = notifier.download(); // waits for that one check
      hold.complete();
      await Future.wait([first, second, downloading]);
      expect(calls.where((m) => m == 'getFilesDir'), hasLength(2), reason: 'one check, one download');
      expect(fake.calls, hasLength(1));
      expect(c.read(geoProvider), isA<GeoReady>());
    });

    test('a check overtaken by a failed download leaves the error', () async {
      await start();
      fake.filesThere = true;
      final hold = fake.holdLastUpdated = Completer<void>();
      final notifier = c.read(geoProvider.notifier);
      final checking = notifier.check(); // waits in lastUpdated
      await Future<void>.delayed(Duration.zero);
      fake.error = Exception('HTTP 503');
      final downloading = notifier.download(); // waits for the check, then fails
      hold.complete();
      await Future.wait([checking, downloading]);
      expect((c.read(geoProvider) as GeoError).message, const AppMessage.text('HTTP 503'));
    });

    test('a failed download is the error and no ready state', () async {
      await start();
      fake.error = Exception('HTTP 503');
      await c.read(geoProvider.notifier).download();
      expect((c.read(geoProvider) as GeoError).message, const AppMessage.text('HTTP 503'));
    });

    test('files the service finds are ready with its time; missing ones ask native for the bundled copy', () async {
      fake.filesThere = true;
      final s = await start();
      expect((s as GeoReady).lastUpdated, _FakeGeodata.finished);
      expect(calls, ['getFilesDir']);
    });
  });
}

class _FakeGeodata extends GeodataService {
  static final finished = DateTime(2026, 11, 27);
  final calls = <(String, String, String, int?)>[];
  final trustedCalls = <Map<String, String>>[];
  Exception? error;
  bool filesThere = false;

  @override
  bool present(String dir) => filesThere;

  /// When set, the next [lastUpdated] waits for it (once).
  Completer<void>? holdLastUpdated;

  @override
  Future<DateTime?> lastUpdated() async {
    final hold = holdLastUpdated;
    holdLastUpdated = null;
    await hold?.future;
    return finished;
  }

  @override
  Future<DateTime> download({
    required String dir,
    required String geoipUrl,
    required String geositeUrl,
    required TunnelSocks? socks,
    required void Function(int downloaded, int total) onProgress,
    Map<String, String> trusted = const {},
  }) async {
    calls.add((dir, geoipUrl, geositeUrl, socks?.port));
    trustedCalls.add(trusted);
    onProgress(0, -1);
    if (error case final e?) throw e;
    onProgress(5, 10);
    onProgress(10, 10);
    return finished;
  }
}
