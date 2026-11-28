import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:teapodstream/core/constants/app_constants.dart';
import 'package:teapodstream/core/cores/core_backend.dart';
import 'package:teapodstream/core/interfaces/vpn_engine.dart';
import 'package:teapodstream/core/models/connection_fingerprint.dart';
import 'package:teapodstream/core/models/core_kind.dart';
import 'package:teapodstream/l10n/l10n.dart';
import 'package:teapodstream/core/models/vpn_log_entry.dart';
import 'package:teapodstream/core/models/app_message.dart';
import 'package:teapodstream/core/models/app_settings.dart';
import 'package:teapodstream/core/models/setting_field.dart';
import 'package:teapodstream/protocols/xray/xray_rust_backend.dart';
import 'package:teapodstream/providers/config_provider.dart';
import 'package:teapodstream/providers/settings_provider.dart';
import 'package:teapodstream/providers/vpn_provider.dart';
import 'package:teapodstream/providers/vpn_stats_provider.dart';
import 'package:teapodstream/providers/ping_provider.dart';
import 'package:teapodstream/providers/native_logs_provider.dart';

import '../helpers/vpn_harness.dart';

void main() {
  setUpVpnHarness();

  group('startup', () {
    test('restores logs and adopts an already running tunnel', () async {
      native.state = {
        'value': 'connected',
        'socksPort': 5555,
        'socksUser': 'nu',
        'socksPassword': 'np',
        'connectedAtMs': DateTime.now().millisecondsSinceEpoch - 60000,
      };
      native.logs = ['1700000000000|warning|from last session'];
      await boot();
      await c.read(nativeLogsProvider).restore();
      expect(st().isConnected, isTrue);
      expect((st().activeSocksPort, st().activeSocksUser, st().activeSocksPassword), (5555, 'nu', 'np'));
      expect(st().appliedFingerprint, connectionFingerprint(baseSettings));
      expect(logs().single.message, 'from last session');
      expect(native.named('setLogsEnabled').single.arguments, {'enabled': true});
    });

    test('stays disconnected when native is idle', () async {
      await boot();
      expect(st().connectionState, VpnState.disconnected);
      expect(st().appliedFingerprint, isNull);
    });
  });

  group('connect', () {
    test('without a config fails before native', () async {
      await boot();
      await n().connect();
      expect(st().connectionState, VpnState.error);
      expect(st().error, const AppMessage(MessageCode.vpnNoConfigSelected));
      expect(logs().last.level, LogLevel.error);
      expect(native.named('connect'), isEmpty);
    });

    test('invalid config fails validation', () async {
      await boot(
        configs: [testCfg('a', password: '')],
        activeId: 'a',
      );
      await n().connect();
      // The stored reason is the app string, localized where it is shown.
      final ru = lookupAppLocalizations(const Locale('ru'));
      expect(st().error!.localize(lookupAppLocalizations(const Locale('en'))), 'Empty password');
      expect(st().error!.localize(ru), ru.validateEmptyPassword);
      expect(native.named('connect'), isEmpty);
    });

    test('sends settings and follows native events', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await n().connect();
      expect(st().connectionState, VpnState.connecting);
      expect(st().appliedFingerprint, connectionFingerprint(baseSettings, core: CoreKind.xrayGo));
      final args = native.lastConnect();
      expect(args['engine'], 'go');
      expect(args['socksPort'], 2080);
      expect(args['socksUser'], 'su');
      expect(args['socksPassword'], 'sp');
      expect(args['blockQuic'], isFalse);
      expect(args['xrayConfig'], contains('ha.example'));

      emit({'type': 'state', 'value': 'connected', 'socksPort': 2080, 'socksUser': 'su', 'socksPassword': 'sp'});
      await settleAll();
      expect(st().isConnected, isTrue);
      expect(st().error, isNull);
      expect((st().activeSocksPort, st().activeSocksUser, st().activeSocksPassword), (2080, 'su', 'sp'));
      expect(c.read(vpnConnectionStateProvider), VpnState.connected);
    });

    test('empty manual credentials are replaced in TUN mode only', () async {
      const manual = AppSettings(randomCredentials: false, socksUser: '', socksPassword: '');
      await boot(configs: [testCfg('a')], activeId: 'a', settings: manual);
      await n().connect();
      final args = native.lastConnect();
      expect(args['socksUser'], matches(RegExp(r'^u\w{8}$')));
      expect((args['socksPassword'] as String).length, AppConstants.socksAuthPasswordLength);

      await boot(configs: [testCfg('a')], activeId: 'a', settings: manual.copyWith(proxyOnly: true));
      await n().connect();
      expect(native.lastConnect()['socksUser'], '');
      expect(native.lastConnect()['proxyOnly'], isTrue);
    });

    test('random port and credentials', () async {
      await boot(configs: [testCfg('a')], activeId: 'a', settings: const AppSettings());
      await n().connect();
      final args = native.lastConnect();
      expect(args['socksPort'] as int, inInclusiveRange(10000, 59999));
      expect(args['socksUser'], isNot('su'));
    });

    test('split tunnelling options follow the mode', () async {
      final split = baseSettings.copyWith(
        splitTunnelingEnabled: true,
        vpnMode: VpnMode.allExcept,
        excludedPackages: {'ex'},
        includedPackages: {'in'},
      );
      await boot(configs: [testCfg('a')], activeId: 'a', settings: split);
      await n().connect();
      List<Object?> split3(Map<Object?, Object?> a) => [a['vpnMode'], a['excludedPackages'], a['includedPackages']];
      expect(split3(native.lastConnect()), [
        'allExcept',
        ['ex'],
        <String>[],
      ]);

      await boot(
        configs: [testCfg('a')],
        activeId: 'a',
        settings: split.copyWith(vpnMode: VpnMode.onlySelected),
      );
      await n().connect();
      expect(split3(native.lastConnect()), [
        'onlySelected',
        <String>[],
        ['in'],
      ]);

      await boot(configs: [testCfg('a')], activeId: 'a', settings: split.copyWith(splitTunnelingEnabled: false));
      await n().connect();
      expect(split3(native.lastConnect()), ['allExcept', <String>[], <String>[]]);
    });

    test('vision flow forces QUIC blocking, also inside raw configs', () async {
      await boot(configs: [visionCfg('v')], activeId: 'v');
      await n().connect();
      expect(native.lastConnect()['blockQuic'], isTrue);

      await boot(
        configs: [testCfg('r', rawXray: visionRaw)],
        activeId: 'r',
      );
      await n().connect();
      expect(native.lastConnect()['blockQuic'], isTrue);
    });

    test('native rejection becomes an error', () async {
      native.onConnect = () => throw PlatformException(code: 'X', message: 'denied');
      await boot(configs: [testCfg('a')], activeId: 'a');
      await n().connect();
      expect(st().connectionState, VpnState.error);
      expect(st().error, const AppMessage.text('denied'));
    });

    test('the first core by priority that can run the profile is used', () async {
      await boot(
        configs: [testCfg('a')],
        activeId: 'a',
        settings: baseSettings.copyWith(coreOrder: [CoreKind.xrayRust, CoreKind.xrayGo, CoreKind.singBox]),
      );
      await n().connect();
      expect(native.lastConnect()['engine'], 'rust');

      // Rust can't do proxy-only — the profile goes to the next core.
      await boot(
        configs: [testCfg('a')],
        activeId: 'a',
        settings: baseSettings.copyWith(
          coreOrder: [CoreKind.xrayRust, CoreKind.xrayGo, CoreKind.singBox],
          proxyOnly: true,
        ),
      );
      await n().connect();
      expect(native.lastConnect()['engine'], 'go');

      await boot(
        configs: [testCfg('r', rawXray: visionRaw)],
        activeId: 'r',
        settings: baseSettings.copyWith(coreOrder: [CoreKind.xrayRust, CoreKind.xrayGo, CoreKind.singBox]),
      );
      native.calls.clear();
      await n().connect();
      expect(native.lastConnect()['engine'], 'go');
    });

    test('a profile pinned to a core runs on it', () async {
      await boot(
        configs: [testCfg('a').copyWith(core: CoreKind.singBox)],
        activeId: 'a',
      );
      await n().connect();
      expect(native.lastConnect()['engine'], 'box');
    });

    test('no enabled core can run the profile — refused before native', () async {
      await boot(
        configs: [testCfg('a')],
        activeId: 'a',
        settings: baseSettings.copyWith(proxyOnly: true, disabledCores: {CoreKind.xrayGo, CoreKind.singBox}),
      );
      await n().connect();
      expect(st().error, const XrayRustBackend().unavailableReason(CoreFeature.proxyOnly));
      expect(native.named('connect'), isEmpty);
    });

    test('is ignored while connected or busy', () async {
      await connected();
      await n().connect();
      expect(native.named('connect'), hasLength(1));
    });
  });

  group('superseded connect attempts', () {
    /// The first native connect waits for [gate] and then answers with [first]; later ones answer at once.
    void holdFirstConnect(Completer<void> gate, Object? Function() first) {
      var n = 0;
      native.onConnect = () async {
        if (n++ > 0) return null;
        await gate.future;
        return first();
      };
    }

    Future<void> disconnectNow() async {
      final d = n().disconnect();
      emit({'type': 'state', 'value': 'disconnected'});
      await d;
      await settleAll();
    }

    test('an earlier connect finishing after a newer one changes nothing', () async {
      await boot(configs: [testCfg('a'), testCfg('b')], activeId: 'a');
      final gate = Completer<void>();
      holdFirstConnect(gate, () => null);
      final first = n().connect();
      await settleAll();
      expect(native.named('connect'), hasLength(1));

      await disconnectNow();
      await c.read(configProvider.notifier).setActiveConfig('b');
      await n().connect();
      emit({'type': 'state', 'value': 'connected', 'socksPort': 2080, 'socksUser': 'su', 'socksPassword': 'sp'});
      await settleAll();
      expect(n().runsConfig(testCfg('b')), isTrue);

      gate.complete();
      await first;
      await settleAll();
      expect(n().runsConfig(testCfg('b')), isTrue);
      expect(n().runsConfig(testCfg('a')), isFalse);
      expect(st().isConnected, isTrue);
    });

    test("a superseded attempt's failure doesn't set an error", () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      final gate = Completer<void>();
      holdFirstConnect(gate, () => throw PlatformException(code: 'X', message: 'late failure'));
      final first = n().connect();
      await settleAll();

      await disconnectNow();
      await n().connect();
      emit({'type': 'state', 'value': 'connected', 'socksPort': 2080, 'socksUser': 'su', 'socksPassword': 'sp'});
      await settleAll();

      gate.complete();
      await first;
      await settleAll();
      expect(st().connectionState, VpnState.connected);
      expect(st().error, isNull);
      expect(logs().where((l) => l.message.contains('late failure')), isEmpty);
    });

    test('disconnect while a connect waits before native: the connect is never dispatched', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      final permission = Completer<Map<int, int>>();
      messenger.setMockMethodCallHandler(permissionsChannel, (call) => permission.future);
      final first = n().connect();
      await settleAll();
      expect(st().connectionState, VpnState.connecting);

      await disconnectNow();
      permission.complete({17: 1});
      await first;
      await settleAll();
      expect(native.named('connect'), isEmpty);
      expect(st().connectionState, VpnState.disconnected);
    });

    test("a late event of a replaced session doesn't override a newer connect", () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await n().connect();
      final first = native.lastConnect()['attempt'] as int;
      expect(first, greaterThan(0));
      await disconnectNow();
      await n().connect();
      final second = native.lastConnect()['attempt'] as int;
      expect(second, isNot(first));
      expect(st().connectionState, VpnState.connecting);

      // The first session's start fails only now.
      emit({'type': 'state', 'value': 'error', 'error': 'old server failed', 'attempt': first});
      await settleAll();
      expect(st().connectionState, VpnState.connecting);
      expect(st().error, isNull);

      emit({
        'type': 'state',
        'value': 'connected',
        'socksPort': 2080,
        'socksUser': 'su',
        'socksPassword': 'sp',
        'attempt': second,
      });
      await settleAll();
      expect(st().isConnected, isTrue);
    });

    test('a recreated notifier never reuses an attempt number an older session reports', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await n().connect();
      final before = native.lastConnect()['attempt'] as int;
      // The UI is recreated while the native session lives on.
      c.dispose();
      await boot(configs: [testCfg('a')], activeId: 'a');
      await n().connect();
      expect(native.lastConnect()['attempt'] as int, isNot(before));
    });

    test('after a UI restart a native reconnect of the surviving session and its disconnect still apply', () async {
      native.state = {'value': 'connected', 'socksPort': 2080, 'socksUser': 'su', 'socksPassword': 'sp', 'attempt': 5};
      await boot(configs: [testCfg('a')], activeId: 'a');
      expect(st().isConnected, isTrue);
      emit({'type': 'state', 'value': 'reconnecting', 'attempt': 5});
      await settleAll();
      expect(st().connectionState, VpnState.connecting);
      emit({'type': 'state', 'value': 'disconnected', 'attempt': 5});
      await settleAll();
      expect(st().connectionState, VpnState.disconnected);
    });

    test("a resume sync during a pending connect ignores another session's snapshot", () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await n().connect();
      final attempt = native.lastConnect()['attempt'] as int;
      native.state = {'value': 'error', 'attempt': attempt - 1}; // an older session failed meanwhile
      await n().syncNativeState();
      await settleAll();
      expect(st().connectionState, VpnState.connecting);
      expect(st().error, isNull);
      // The older session's later events are still dropped; the pending connect's own outcome applies.
      emit({'type': 'state', 'value': 'error', 'error': 'old', 'attempt': attempt - 1});
      await settleAll();
      expect(st().connectionState, VpnState.connecting);
      emit({
        'type': 'state',
        'value': 'connected',
        'socksPort': 2080,
        'socksUser': 'su',
        'socksPassword': 'sp',
        'attempt': attempt,
      });
      await settleAll();
      expect(st().isConnected, isTrue);
    });

    test('a resume before the connect reaches the service keeps the pending connect', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      final permission = Completer<Map<int, int>>();
      messenger.setMockMethodCallHandler(permissionsChannel, (call) => permission.future);
      final pending = n().connect();
      await settleAll();
      // The notification-permission dialog closes: the app resumes, native still reports the idle service.
      native.state = {'value': 'disconnected', 'attempt': 0};
      await n().syncNativeState();
      await settleAll();
      expect(st().connectionState, VpnState.connecting);
      permission.complete({17: 1});
      await pending;
      expect(native.named('connect'), hasLength(1));
    });

    test("a resume before the connect reaches the service ignores a natively started session's error", () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      final permission = Completer<Map<int, int>>();
      messenger.setMockMethodCallHandler(permissionsChannel, (call) => permission.future);
      final pending = n().connect();
      await settleAll();
      // A session started from the tile failed before the connect; its untagged state is still there.
      native.state = {'value': 'error', 'attempt': 0};
      await n().syncNativeState();
      await settleAll();
      expect(st().connectionState, VpnState.connecting);
      permission.complete({17: 1});
      await pending;
      expect(native.named('connect'), hasLength(1));
    });

    test('a connect settled by the startup sync follows a later idle snapshot', () async {
      final syncGate = Completer<void>();
      var first = true;
      messenger.setMockMethodCallHandler(nativeMethod, (call) async {
        if (call.method == 'getState' && first) {
          first = false;
          await syncGate.future;
        }
        return native.handle(call);
      });
      await boot(configs: [testCfg('a')], activeId: 'a');
      // The startup sync's answer is slow; a connect starts meanwhile and native brings it up.
      await n().connect();
      final attempt = native.lastConnect()['attempt'] as int;
      native.state = {'value': 'connected', 'socksPort': 2080, 'attempt': attempt};
      syncGate.complete();
      await settleAll();
      expect(st().isConnected, isTrue);
      // The service died: the idle snapshot of a resume applies.
      native.state = {'value': 'disconnected', 'attempt': 0};
      await n().syncNativeState();
      await settleAll();
      expect(st().connectionState, VpnState.disconnected);
    });

    test('tagged events outside a newer connect and untagged events apply as before', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await n().connect();
      final first = native.lastConnect()['attempt'] as int;
      final d = n().disconnect(); // bumps the attempt; not a connect
      emit({'type': 'state', 'value': 'disconnected', 'attempt': first});
      await d;
      await settleAll();
      expect(st().connectionState, VpnState.disconnected);

      await n().connect();
      // A session started natively (tile, boot) has no tag.
      emit({'type': 'state', 'value': 'error', 'error': 'native failure'});
      await settleAll();
      expect(st().connectionState, VpnState.error);
      expect(st().error, const AppMessage.text('native failure'));
    });

    test('a new config while connecting replaces the starting session without a disconnect', () async {
      await boot(configs: [testCfg('a'), testCfg('b')], activeId: 'a');
      await n().connect();
      final first = native.lastConnect()['attempt'] as int;
      await c.read(configProvider.notifier).setActiveConfig('b');
      await n().reconnectWithNewConfig();
      expect(native.named('disconnect'), isEmpty);
      expect(native.named('connect'), hasLength(2));
      final second = native.lastConnect()['attempt'] as int;
      expect(native.lastConnect()['xrayConfig'], contains('hb.example'));
      // The replaced start's failure is not this connect's outcome.
      emit({'type': 'state', 'value': 'error', 'error': 'replaced', 'attempt': first});
      await settleAll();
      expect(st().connectionState, VpnState.connecting);
      emit({'type': 'state', 'value': 'connected', 'socksPort': 2080, 'attempt': second});
      await settleAll();
      expect(n().runsConfig(testCfg('b')), isTrue);
    });

    test("a refused switch shows the old session's latest state", () async {
      await connected(
        configs: [
          testCfg('a'),
          testCfg('bad', password: ''),
        ],
      );
      final permission = Completer<Map<int, int>>();
      messenger.setMockMethodCallHandler(permissionsChannel, (call) => permission.future);
      await c.read(configProvider.notifier).setActiveConfig('bad');
      final switching = n().reconnectWithNewConfig();
      await settleAll();
      // The old session drops while the switch waits; its report isn't the switch's outcome.
      emit({'type': 'state', 'value': 'error', 'error': 'old dropped', 'attempt': 4242});
      await settleAll();
      expect(st().connectionState, VpnState.connecting);
      permission.complete({17: 1});
      await switching;
      await settleAll();
      expect((st().connectionState, st().error), (VpnState.error, const AppMessage.text('old dropped')));
      expect(c.read(tunnelSocksProvider), isNull);
    });

    test('disconnect after native reported disconnected still drops the waiting connect', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      final permission = Completer<Map<int, int>>();
      messenger.setMockMethodCallHandler(permissionsChannel, (call) => permission.future);
      final first = n().connect();
      await settleAll();
      emit({'type': 'state', 'value': 'disconnected'});
      await settleAll();
      expect(st().connectionState, VpnState.disconnected);

      await n().disconnect(); // idle: no native call, but the waiting connect is dropped
      permission.complete({17: 1});
      await first;
      await settleAll();
      expect(native.named('connect'), isEmpty);
      expect(native.named('disconnect'), isEmpty);
    });
  });

  group('disconnect', () {
    test('waits for native and resets state', () async {
      await connected();
      await n().disconnect();
      expect(st().connectionState, VpnState.disconnecting);
      expect(native.named('disconnect'), hasLength(1));
      emit({'type': 'state', 'value': 'disconnected'});
      await settleAll();
      expect(st().connectionState, VpnState.disconnected);
      expect(st().activeSocksPort, 0);
      expect(stats().uploadBytes, 0);
    });

    test('native error forces disconnected', () async {
      native.onDisconnect = () => throw PlatformException(code: 'X', message: 'gone');
      await connected();
      await n().disconnect();
      expect(st().connectionState, VpnState.disconnected);
      expect(logs().last.message, 'Disconnect error: gone');
    });

    test('toggle connects and disconnects; disconnect when idle is a no-op', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await n().disconnect();
      expect(native.named('disconnect'), isEmpty);
      await n().toggle();
      expect(native.named('connect'), hasLength(1));
      emit({'type': 'state', 'value': 'connected', 'socksPort': 1});
      await settleAll();
      await n().toggle();
      expect(native.named('disconnect'), hasLength(1));
    });
  });

  group('native events', () {
    test('error, blocked and reconnecting states', () async {
      await connected();
      emit({'type': 'state', 'value': 'reconnecting'});
      await settleAll();
      expect(st().connectionState, VpnState.connecting);
      emit({'type': 'state', 'value': 'blocked'});
      await settleAll();
      expect(st().isBlocked, isTrue);
      expect(st().error, isNull);
      emit({'type': 'state', 'value': 'error'});
      await settleAll();
      expect(st().connectionState, VpnState.error);
      expect(st().error, const AppMessage(MessageCode.vpnConnectError));
    });

    test('native failure reason reaches error and blocked states', () async {
      await connected();
      emit({'type': 'state', 'value': 'blocked', 'error': 'port busy'});
      await settleAll();
      expect((st().isBlocked, st().error), (true, const AppMessage.text('port busy')));
      emit({'type': 'state', 'value': 'error', 'error': 'bad config'});
      await settleAll();
      expect((st().isError, st().error), (true, const AppMessage.text('bad config')));
    });

    test('late history after a failure keeps the reason; tunnel config is tracked', () async {
      final a = testCfg('a');
      await connected(configs: [a]);
      expect(n().runsConfig(a), isTrue);
      expect(n().runsConfig(a.copyWith(rawUri: 'trojan://edited')), isFalse);
      emit({'type': 'state', 'value': 'error', 'error': 'bad config'});
      emit({
        'type': 'statsHistory',
        'full': true,
        'epoch': 1,
        'seq': 1,
        'history': [
          {'uploadSpeed': 1, 'downloadSpeed': 1},
        ],
      });
      await settleAll();
      expect(st().error, const AppMessage.text('bad config'));
      expect(stats().speedHistory, isEmpty);
      expect(n().runsConfig(a), isFalse);
    });

    test('repeated error state updates the reason', () async {
      await connected();
      emit({'type': 'state', 'value': 'error'});
      emit({'type': 'state', 'value': 'error', 'error': 'port busy'});
      await settleAll();
      expect(st().error, const AppMessage.text('port busy'));
    });

    test('log events go to the log with level', () async {
      await boot();
      emit({'type': 'log', 'level': 'warning', 'message': 'w'});
      emit({'type': 'log', 'level': 'nonsense', 'message': 'i'});
      emit({'type': 'stats', 'upload': 1});
      native.sink!.success('not a map');
      await settleAll();
      final tail = logs().reversed.take(2).toList().reversed.toList();
      expect(tail.map((e) => (e.level, e.message, e.source)), [
        (LogLevel.warning, 'w', 'xray'),
        (LogLevel.info, 'i', 'xray'),
      ]);
    });

    test('speed history: full replaces, delta appends only when it continues', () async {
      await connected();
      Map<String, Object?> pts(int n) => {'uploadSpeed': n, 'downloadSpeed': n};
      emit({
        'type': 'statsHistory',
        'full': true,
        'epoch': 1,
        'seq': 3,
        'history': [pts(1), pts(2), pts(3)],
      });
      await settleAll();
      expect(stats().speedHistory.map((p) => p.uploadSpeed), [1, 2, 3]);

      emit({
        'type': 'statsHistory',
        'epoch': 1,
        'from': 3,
        'seq': 4,
        'history': [pts(4)],
      });
      await settleAll();
      expect(stats().speedHistory.map((p) => p.uploadSpeed), [1, 2, 3, 4]);

      // A late response doesn't duplicate points and resets the epoch.
      emit({
        'type': 'statsHistory',
        'epoch': 1,
        'from': 3,
        'seq': 4,
        'history': [pts(4)],
      });
      emit({
        'type': 'statsHistory',
        'epoch': 1,
        'from': 4,
        'seq': 5,
        'history': [pts(5)],
      });
      await settleAll();
      expect(stats().speedHistory, hasLength(4));

      emit({
        'type': 'statsHistory',
        'full': true,
        'epoch': 2,
        'seq': 400,
        'history': [for (var i = 0; i < 400; i++) pts(i)],
      });
      await settleAll();
      expect(stats().speedHistory, hasLength(300));
      expect(stats().speedHistory.last.uploadSpeed, 399);
    });
  });

  group('ping', () {
    test('pings each endpoint once and stores the result', () async {
      native.pingMs = {'ha.example': 30, 'shared.example': 40};
      await boot(
        configs: [
          testCfg('a'),
          testCfg('b'),
          testCfg('raw', host: 'shared.example', rawXray: visionRaw),
          testCfg('plain', host: 'shared.example'),
        ],
      );
      await c.read(pingProvider.notifier).pingAll();
      final pinged = native.named('ping').map((m) => (m.arguments as Map)['address']).toList();
      expect(pinged, unorderedEquals(['ha.example', 'hb.example', 'shared.example']));
      final byId = {for (final c in c.read(configProvider).value!.configs) c.id: c};
      expect(byId['a']!.latencyMs, 30);
      expect(byId['b']!.latencyMs, isNull);
      expect(byId['b']!.lastPingedAt, isNotNull);
      expect(byId['raw']!.latencyMs, 40);
      expect(byId['plain']!.latencyMs, 40);
    });

    test('stale ping skips recently pinged configs', () async {
      await boot(
        configs: [
          testCfg('fresh', pingedAt: DateTime.now()),
          testCfg('old'),
        ],
      );
      await c.read(pingProvider.notifier).pingStale();
      expect(native.named('ping').map((m) => (m.arguments as Map)['address']), ['hold.example']);
      native.calls.clear();
      await boot(configs: [testCfg('fresh', pingedAt: DateTime.now())]);
      await c.read(pingProvider.notifier).pingStale();
      expect(native.named('ping'), isEmpty);
    });
    test('with the VPN up nothing is pinged unless pings while connected are on', () async {
      native.pingMs = {'ha.example': 30};
      await connected();
      native.calls.clear();
      expect(await c.read(pingProvider.notifier).pingAll(), isFalse);
      await c.read(pingProvider.notifier).pingStale();
      expect(native.named('ping'), isEmpty);

      await c.read(settingsProvider.notifier).set(SettingFields.pingWhileConnected, true);
      expect(await c.read(pingProvider.notifier).pingAll(), isTrue);
      expect(native.named('ping').map((m) => (m.arguments as Map)['address']), ['ha.example']);
    });

    test('the kill switch holding traffic and a connect in progress count as up', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      for (final value in ['blocked', 'connecting']) {
        emit({'type': 'state', 'value': value});
        await settleAll();
        expect(c.read(pingProvider.notifier).allowed, isFalse, reason: value);
      }
      emit({'type': 'state', 'value': 'disconnected'});
      await settleAll();
      expect(c.read(pingProvider.notifier).allowed, isTrue);
    });

    test('a disconnect native failed to confirm keeps pings refused until native reports off', () async {
      await connected();
      native.onDisconnect = () => throw PlatformException(code: 'X', message: 'service gone');
      await n().disconnect();
      await settleAll();
      expect(st().connectionState, VpnState.disconnected);
      expect(c.read(pingProvider.notifier).allowed, isFalse);
      emit({'type': 'state', 'value': 'disconnected'});
      await settleAll();
      expect(c.read(pingProvider.notifier).allowed, isTrue);
    });

    test('a native state never read counts as up: a tile- or boot-started tunnel may be running', () async {
      native.getStateFails = true;
      await boot(configs: [testCfg('a')], activeId: 'a');
      expect(await c.read(pingProvider.notifier).pingAll(), isFalse);
      expect(native.named('ping'), isEmpty);
      emit({'type': 'state', 'value': 'disconnected'});
      await settleAll();
      expect(c.read(pingProvider.notifier).allowed, isTrue);
    });
  });

  group('misc', () {
    test('tunnel SOCKS follows the connection and a subscription fetch can read it', () async {
      await connected();
      final socks = c.read(tunnelSocksProvider);
      expect((socks?.port, socks?.user, socks?.password), (2080, 'su', 'sp'));
      // configProvider reads tunnelSocksProvider while vpnProvider depends on configProvider (through
      // activeCoreProvider): in debug Riverpod refuses the read if tunnelSocksProvider depends on vpnProvider.
      await expectLater(
        c.read(configProvider.notifier).addSubscriptionFromUrl('http://127.0.0.1:1/sub'),
        throwsA(predicate((Object e) => !e.toString().contains('CircularDependencyError'))),
      );
      emit({'type': 'state', 'value': 'disconnected'});
      await settleAll();
      expect(c.read(tunnelSocksProvider), isNull);
    });

    test('syncNativeState adopts native credentials', () async {
      await boot();
      native.state = {'value': 'connected', 'socksPort': 7000, 'socksUser': 'x', 'socksPassword': 'y'};
      await n().syncNativeState();
      expect(st().isConnected, isTrue);
      expect(st().activeSocksPort, 7000);
    });

    test('syncNativeState shows the native failure reason', () async {
      await boot();
      native.state = {'value': 'error', 'error': 'core failed'};
      await n().syncNativeState();
      expect(st().connectionState, VpnState.error);
      expect(st().error, const AppMessage.text('core failed'));
    });

    test('stats poller updates traffic while connected', () async {
      await connected();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await settleAll();
      expect(stats().uploadBytes, 10);
      expect(stats().downloadSpeedBps, 2);
      c.read(vpnStatsProvider.notifier).pause();
    });

    test('with the chart on screen a tick is one call that also carries the history', () async {
      await connected();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await settleAll();
      c.read(vpnStatsProvider.notifier).pause();
      final polls = native.named('getStats');
      expect(polls, isNotEmpty);
      expect(polls.first.arguments, {'epoch': -1, 'since': 0});
      expect(stats().speedHistory.map((p) => p.uploadSpeed), [5]);
      // Only the catch-up when the polling started asks for the history on its own.
      expect(native.named('getStatsHistory'), hasLength(1));
    });

    test("a session connecting in the background doesn't start the stats polling", () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      c.read(vpnStatsProvider.notifier).pause();
      await n().connect();
      emit({'type': 'state', 'value': 'connected', 'socksPort': 2080, 'socksUser': 'su', 'socksPassword': 'sp'});
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await settleAll();
      expect(native.named('getStats'), isEmpty);
      c.read(vpnStatsProvider.notifier).resume();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await settleAll();
      expect(stats().uploadBytes, 10);
      c.read(vpnStatsProvider.notifier).pause();
    });

    test('tunnel diag and log helpers', () async {
      await boot();
      await c.read(nativeLogsProvider).dumpTunnelDiag();
      expect(logs().last.message, 'tunnel diag: not running');
      await c.read(nativeLogsProvider).setLogsEnabled(false);
      await c.read(nativeLogsProvider).clear();
      expect(await c.read(nativeLogsProvider).getLogFilePath(), isNull);
      expect(native.named('clearLogs'), hasLength(1));
      expect(n().connectionState, VpnState.disconnected);
    });
  });

  // In fakeAsync EventChannel events aren't delivered (root zone), MethodChannel works.
  group('timeouts', () {
    test('connect without native confirmation times out after 45 s', () {
      fakeAsync((async) {
        boot(configs: [testCfg('a')], activeId: 'a');
        async.flushMicrotasks();
        n().connect();
        async.flushMicrotasks();
        expect(st().connectionState, VpnState.connecting);
        async.elapse(const Duration(seconds: 44));
        expect(st().connectionState, VpnState.connecting);
        async.elapse(const Duration(seconds: 2));
        expect(st().connectionState, VpnState.error);
        expect(st().error, const AppMessage(MessageCode.vpnConnectTimeout));
        expect(native.named('disconnect'), hasLength(1));
        // The error is shown before native confirmed the stop: no direct ping yet.
        expect(c.read(pingProvider.notifier).allowed, isFalse);
        // Native confirms the stop of that connect.
        native.state = {'value': 'disconnected', 'attempt': native.lastConnect()['attempt']};
        n().syncNativeState();
        async.flushMicrotasks();
        expect(c.read(pingProvider.notifier).allowed, isTrue);
        c.dispose();
      });
    });

    test("a timed-out connect's late answer doesn't replace the timeout error", () {
      fakeAsync((async) {
        boot(configs: [testCfg('a')], activeId: 'a');
        async.flushMicrotasks();
        final gate = Completer<void>();
        // The VPN-permission dialog is still open; the timeout's disconnect makes native answer CANCELLED.
        native.onConnect = () async {
          await gate.future;
          throw PlatformException(code: 'CANCELLED', message: 'VPN start CANCELLED');
        };
        n().connect();
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 46));
        expect(st().error, const AppMessage(MessageCode.vpnConnectTimeout));
        gate.complete();
        async.flushMicrotasks();
        expect(st().connectionState, VpnState.error);
        expect(st().error, const AppMessage(MessageCode.vpnConnectTimeout));
        c.dispose();
      });
    });

    test('an idle snapshot after a reconnect report keeps the pending connect bounded', () {
      fakeAsync((async) {
        boot(configs: [testCfg('a')], activeId: 'a');
        async.flushMicrotasks();
        n().connect();
        async.flushMicrotasks();
        final attempt = native.lastConnect()['attempt'] as int;
        // A resume sync sees the pending session reconnecting: the timeout is cancelled.
        native.state = {'value': 'reconnecting', 'attempt': attempt};
        n().syncNativeState();
        async.flushMicrotasks();
        // The service died: an idle untagged snapshot is rejected, the connect still ends.
        native.state = {'value': 'disconnected', 'attempt': 0};
        n().syncNativeState();
        async.flushMicrotasks();
        expect(st().connectionState, VpnState.connecting);
        async.elapse(const Duration(seconds: 46));
        expect(st().connectionState, VpnState.error);
        expect(st().error, const AppMessage(MessageCode.vpnConnectTimeout));
        c.dispose();
      });
    });

    test('a resume seeing the pending session still starting keeps the timeout', () {
      fakeAsync((async) {
        boot(configs: [testCfg('a')], activeId: 'a');
        async.flushMicrotasks();
        n().connect();
        async.flushMicrotasks();
        native.state = {'value': 'connecting', 'attempt': native.lastConnect()['attempt']};
        n().syncNativeState();
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 46));
        expect(st().error, const AppMessage(MessageCode.vpnConnectTimeout));
        c.dispose();
      });
    });

    test('a timed-out switch shows the timeout over the running session, also through its stop', () {
      fakeAsync((async) {
        native.state = {
          'value': 'connected',
          'socksPort': 2080,
          'socksUser': 'su',
          'socksPassword': 'sp',
          'attempt': 3,
        };
        boot(configs: [testCfg('a')], activeId: 'a');
        async.flushMicrotasks();
        expect(st().isConnected, isTrue);
        // The VPN-permission dialog never answers.
        native.onConnect = () => Completer<void>().future;
        n().reconnectWithNewConfig();
        async.flushMicrotasks();
        final attempt = native.lastConnect()['attempt'];
        async.elapse(const Duration(seconds: 46));
        expect((st().connectionState, st().error), (VpnState.error, const AppMessage(MessageCode.vpnConnectTimeout)));
        expect(st().activeSocksPort, 0);
        // A late connected of the timed-out attempt, then the stop tagged with it.
        for (final v in ['connected', 'disconnected']) {
          native.state = {'value': v, 'socksPort': 2080, 'attempt': attempt};
          n().syncNativeState();
          async.flushMicrotasks();
          expect(
            (st().connectionState, st().error),
            (VpnState.error, const AppMessage(MessageCode.vpnConnectTimeout)),
            reason: v,
          );
          expect(c.read(tunnelSocksProvider), isNull);
        }
        c.dispose();
      });
    });

    test('the deadline returns when the pending session starts after a restart report', () {
      fakeAsync((async) {
        boot(configs: [testCfg('a')], activeId: 'a');
        async.flushMicrotasks();
        n().connect();
        async.flushMicrotasks();
        final attempt = native.lastConnect()['attempt'];
        // A switch stops the old session under the new attempt, then starts the new one.
        for (final v in ['reconnecting', 'connecting']) {
          native.state = {'value': v, 'attempt': attempt};
          n().syncNativeState();
          async.flushMicrotasks();
        }
        async.elapse(const Duration(seconds: 46));
        expect(st().error, const AppMessage(MessageCode.vpnConnectTimeout));
        c.dispose();
      });
    });

    test("a late failure of an earlier disconnect doesn't cancel a newer connect's deadline", () {
      fakeAsync((async) {
        boot(configs: [testCfg('a')], activeId: 'a');
        async.flushMicrotasks();
        n().connect();
        async.flushMicrotasks();
        final reply = Completer<void>();
        native.onDisconnect = () => reply.future;
        n().disconnect();
        async.flushMicrotasks();
        native.state = {'value': 'disconnected'};
        n().syncNativeState();
        async.flushMicrotasks();
        expect(st().connectionState, VpnState.disconnected);
        n().connect();
        async.flushMicrotasks();
        reply.completeError(PlatformException(code: 'X', message: 'late'));
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 46));
        expect(st().error, const AppMessage(MessageCode.vpnConnectTimeout));
        c.dispose();
      });
    });

    test('native reconnect cycle cancels the connect timeout', () {
      fakeAsync((async) {
        boot(configs: [testCfg('a')], activeId: 'a');
        async.flushMicrotasks();
        n().connect();
        async.flushMicrotasks();
        native.state = {'value': 'reconnecting', 'attempt': native.lastConnect()['attempt']};
        n().syncNativeState();
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 60));
        expect(st().connectionState, VpnState.connecting);
        c.dispose();
      });
    });

    test('disconnect without native confirmation completes after 10 s', () {
      fakeAsync((async) {
        boot(configs: [testCfg('a')], activeId: 'a');
        async.flushMicrotasks();
        n().connect();
        async.flushMicrotasks();
        n().disconnect();
        async.flushMicrotasks();
        async.elapse(const Duration(seconds: 9));
        expect(st().connectionState, VpnState.disconnecting);
        async.elapse(const Duration(seconds: 2));
        expect(st().connectionState, VpnState.disconnected);
        // Shown off, not confirmed by native: no direct ping until it reports.
        expect(c.read(pingProvider.notifier).allowed, isFalse);
        native.state = {'value': 'disconnected'};
        n().syncNativeState();
        async.flushMicrotasks();
        expect(c.read(pingProvider.notifier).allowed, isTrue);
        c.dispose();
      });
    });
  });
}
