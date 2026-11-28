import 'dart:async';

import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';
import 'package:teapodstream/core/cores/core_backend.dart';
import 'package:teapodstream/core/interfaces/vpn_engine.dart';
import 'package:teapodstream/core/models/config_selection.dart';
import 'package:teapodstream/core/models/core_kind.dart';
import 'package:teapodstream/core/models/heartbeat_settings.dart';
import 'package:teapodstream/core/models/pinned_ref.dart';
import 'package:teapodstream/core/services/profile_storage_service.dart';
import 'package:teapodstream/core/models/profile.dart';
import 'package:teapodstream/core/models/profile_bundle.dart';
import 'package:teapodstream/core/models/vpn_config.dart';
import 'package:teapodstream/l10n/l10n.dart';
import 'package:teapodstream/core/models/subscription.dart';
import 'package:teapodstream/core/models/app_settings.dart';
import 'package:teapodstream/protocols/xray/xray_rust_backend.dart';
import 'package:teapodstream/providers/config_provider.dart';
import 'package:teapodstream/providers/profile_provider.dart';
import 'package:teapodstream/providers/settings_provider.dart';
import 'package:teapodstream/providers/vpn_provider.dart';
import 'package:teapodstream/providers/vpn_stats_provider.dart';

import '../helpers/vpn_harness.dart';

void main() {
  setUpVpnHarness();

  group('switching on a live tunnel', () {
    test('valid config reconnects natively without disconnect', () async {
      await connected(configs: [testCfg('a'), testCfg('b')]);
      await c.read(configProvider.notifier).setActiveConfig('b');
      await n().reconnectWithNewConfig();
      expect(native.named('connect'), hasLength(2));
      expect(native.named('disconnect'), isEmpty);
      expect(native.lastConnect()['xrayConfig'], contains('hb.example'));
    });

    test('selectConfig switches a live tunnel to another config and leaves the running one alone', () async {
      await connected(configs: [testCfg('a'), testCfg('b')]);
      expect(await sw().selectConfig(c.read(configProvider).value!.configs.first), isNull);
      await settleAll();
      expect(native.named('connect'), hasLength(1), reason: 'the running config: no rebuild');
      expect(await sw().selectConfig(c.read(configProvider).value!.configs.last), isNull);
      await settleAll();
      expect(c.read(configProvider).value!.activeConfigId, 'b');
      expect(native.named('connect'), hasLength(2));
      expect(native.lastConnect()['xrayConfig'], contains('hb.example'));
    });

    test('overlapping selections end with the tunnel on the last one', () async {
      await connected(configs: [testCfg('a'), testCfg('b')]);
      final configs = c.read(configProvider).value!.configs;
      // b, then back to a before b's save and reconnect are done.
      final toB = sw().selectConfig(configs.last);
      final toA = sw().selectConfig(configs.first);
      expect(await toB, isNull);
      expect(await toA, isNull);
      // The native side answers: each connect ends connected, each disconnect disconnected.
      for (var i = 0; i < 20; i++) {
        await settleAll();
        if (!st().isBusy) break;
        final value = st().isDisconnecting ? 'disconnected' : 'connected';
        emit({'type': 'state', 'value': value, 'socksPort': 2080, 'socksUser': 'su', 'socksPassword': 'sp'});
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      expect(c.read(configProvider).value!.activeConfigId, 'a');
      expect(st().isConnected, isTrue);
      expect(n().runsConfig(configs.first), isTrue, reason: 'the tunnel must not stay on b');
    });

    test('selectConfig refuses a config no enabled core runs and changes nothing', () async {
      await boot(
        configs: [testCfg('a'), testCfg('b')],
        activeId: 'a',
        settings: baseSettings.copyWith(proxyOnly: true, disabledCores: {CoreKind.xrayGo, CoreKind.singBox}),
      );
      final reason = await sw().selectConfig(c.read(configProvider).value!.configs.last);
      expect(reason, const XrayRustBackend().unavailableReason(CoreFeature.proxyOnly));
      expect(c.read(configProvider).value!.activeConfigId, 'a');
    });

    test('selectConfig while disconnected only selects', () async {
      await boot(configs: [testCfg('a'), testCfg('b')], activeId: 'a');
      expect(await sw().selectConfig(c.read(configProvider).value!.configs.last), isNull);
      await settleAll();
      expect(c.read(configProvider).value!.activeConfigId, 'b');
      expect(native.named('connect'), isEmpty);
    });

    test('invalid config keeps the old session', () async {
      await connected(
        configs: [
          testCfg('a'),
          testCfg('bad', password: ''),
        ],
      );
      await c.read(configProvider.notifier).setActiveConfig('bad');
      await n().reconnectWithNewConfig();
      final en = lookupAppLocalizations(const Locale('en'));
      final ru = lookupAppLocalizations(const Locale('ru'));
      void expectReason() {
        expect(st().error!.localize(en), en.validateEmptyPassword);
        expect(st().error!.localize(ru), ru.validateEmptyPassword);
      }

      expect(st().isConnected, isTrue);
      expectReason();
      expect(native.named('connect'), hasLength(1));
      // A stats tick keeps the reason, still localizable.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      await settleAll();
      expect(stats().uploadBytes, 10);
      expectReason();
      c.read(vpnStatsProvider.notifier).pause();
    });

    test('importProfile adds the profile and switches to it unless asked not to', () async {
      await connected();
      await c.read(profileProvider.future);
      final bundle = ProfileBundle(
        exportedAt: DateTime(2026),
        profile: Profile(id: 'x', name: 'Imported', settings: baseSettings, createdAt: DateTime(2026)),
      );
      final kept = c.read(profileProvider).value!.activeProfileId;
      final quiet = await sw().importProfile(bundle, switchTo: false, sourceUrl: 'https://s');
      expect(c.read(profileProvider).value!.activeProfileId, kept);
      final p = c.read(profileProvider).value!.profiles.singleWhere((p) => p.id == quiet);
      expect((p.name, p.sourceUrl, p.readonly), ('Imported', 'https://s', false));

      final id = await sw().importProfile(bundle, makeReadonly: true);
      expect(c.read(profileProvider).value!.activeProfileId, id);
      expect(c.read(profileProvider).value!.activeProfile!.readonly, isTrue);
    });

    test('profile switch reconnects only when the server or settings change', () async {
      await connected(configs: [testCfg('a'), testCfg('b')]);
      final profiles = c.read(profileProvider.notifier);
      await c.read(profileProvider.future);
      await profiles.createProfile('B');
      final defaultId = c.read(profileProvider).value!.activeProfileId;
      final bId = c.read(profileProvider).value!.profiles.last.id;

      // same server, same settings — the tunnel stays
      await sw().switchProfile(bId);
      await c.read(configProvider.notifier).setActiveConfig('b');
      await sw().switchProfile(defaultId);
      await settleAll();
      expect(native.named('connect'), hasLength(1));

      // B remembered server b
      await sw().switchProfile(bId);
      await settleAll();
      expect(native.named('connect'), hasLength(2));
      expect(native.lastConnect()['xrayConfig'], contains('hb.example'));
    });

    test('a failed server restore still reconnects to the profile settings', () async {
      await connected(overrides: [configProvider.overrideWith(FailingSelection.new)]);
      final profiles = c.read(profileProvider.notifier);
      await c.read(profileProvider.future);
      await profiles.createProfile('B');
      final defaultId = c.read(profileProvider).value!.activeProfileId;
      final bId = c.read(profileProvider).value!.profiles.last.id;
      await sw().switchProfile(bId); // B remembers the current server
      await c.read(settingsProvider.notifier).save(baseSettings.copyWith(mtu: 1400));
      await sw().switchProfile(defaultId);
      await settleAll();
      final before = native.named('connect').length;

      FailingSelection.fail = true;
      addTearDown(() => FailingSelection.fail = false);
      await expectLater(sw().switchProfile(bId), throwsA(isA<StateError>()));
      await settleAll();
      expect(native.named('connect'), hasLength(before + 1));
      expect(native.lastConnect()['mtu'], 1400);
    });

    test('switching between a sing-box profile and a raw-xray one keeps the tunnel up', () async {
      final boxOnly = baseSettings.copyWith(disabledCores: {CoreKind.xrayGo, CoreKind.xrayRust});
      await connected(
        configs: [
          testCfg('a'),
          testCfg('r', rawXray: visionRaw),
        ],
        settings: boxOnly,
        overrides: [configProvider.overrideWith(SlowSelection.new)],
      );
      final profiles = c.read(profileProvider.notifier);
      await c.read(profileProvider.future);
      await profiles.createProfile('B');
      final boxId = c.read(profileProvider).value!.activeProfileId;
      final bId = c.read(profileProvider).value!.profiles.last.id;
      // B: Go enabled, raw xray server
      await sw().switchProfile(bId);
      await c.read(settingsProvider.notifier).save(baseSettings);
      await c.read(configProvider.notifier).setActiveConfig('r');
      await settleAll();

      // in between, sing-box settings with the raw config (or the reverse) can't run
      await sw().switchProfile(boxId);
      await settleAll();
      expect(native.lastConnect()['engine'], 'box');
      await sw().switchProfile(bId);
      await settleAll();
      expect(native.named('disconnect'), isEmpty);
      expect(st().error, isNull);
      expect(native.lastConnect()['engine'], 'go');
      expect(native.lastConnect()['xrayConfig'], contains('r.example'));
    });

    test('overlapping profile switches end on the last profile, tunnel up', () async {
      final r2 = testCfg('r2', rawXray: visionRaw.replaceAll('r.example', 'r2.example'));
      await connected(
        configs: [
          testCfg('r', rawXray: visionRaw),
          r2,
          testCfg('a'),
        ],
        overrides: [configProvider.overrideWith(SlowSelection.new)],
      );
      ConfigSelection sel(VpnConfig cfg) => ConfigSelection(configId: cfg.id, config: PinnedRef.of(cfg));
      final boxOnly = baseSettings.copyWith(disabledCores: {CoreKind.xrayGo, CoreKind.xrayRust});
      await ProfileStorageService().saveProfiles([
        Profile(id: 'X', name: 'X', settings: baseSettings, createdAt: DateTime(2026)),
        Profile(id: 'W', name: 'W', settings: baseSettings, createdAt: DateTime(2026), selection: sel(r2)),
        // Y's sing-box settings can't run W's raw server: the second switch passes an unsupported pair
        Profile(id: 'Y', name: 'Y', settings: boxOnly, createdAt: DateTime(2026), selection: sel(testCfg('a'))),
      ]);
      await ProfileStorageService().saveActiveProfileId('X');
      c.invalidate(profileProvider);
      await c.read(profileProvider.future);
      confirmConnects();

      await Future.wait([sw().switchProfile('W'), sw().switchProfile('Y')]);
      await settleAll();
      expect(native.named('disconnect'), isEmpty);
      expect(st().error, isNull);
      expect(native.lastConnect()['engine'], 'box');
      expect(native.lastConnect()['xrayConfig'], contains('ha.example'));
    });

    test('switching to a profile no core runs disconnects like a core change', () async {
      await connected(
        configs: [
          testCfg('a'),
          testCfg('r', rawXray: visionRaw),
        ],
        overrides: [configProvider.overrideWith(SlowSelection.new)],
      );
      // B: the raw xray server, but only sing-box allowed — no core runs it
      await ProfileStorageService().saveProfiles([
        Profile(id: 'A', name: 'A', settings: baseSettings, createdAt: DateTime(2026)),
        Profile(
          id: 'B',
          name: 'B',
          settings: baseSettings.copyWith(disabledCores: {CoreKind.xrayGo, CoreKind.xrayRust}),
          createdAt: DateTime(2026),
          selection: ConfigSelection(
            configId: 'r',
            config: PinnedRef.of(testCfg('r', rawXray: visionRaw)),
          ),
        ),
      ]);
      await ProfileStorageService().saveActiveProfileId('A');
      c.invalidate(profileProvider);
      await c.read(profileProvider.future);

      await sw().switchProfile('B');
      await settleAll();
      expect(native.named('disconnect'), hasLength(1));
      expect(st().error, isNotNull);
      // The reason outlives the stop it caused; native tags the stop with its last Flutter connect, not the session's.
      emit({'type': 'state', 'value': 'disconnected', 'attempt': 4242});
      await settleAll();
      expect(st().connectionState, VpnState.error);
      expect(st().error, isNotNull);
    });

    test('a later switch waits for the earlier one\'s connect', () async {
      final r2 = testCfg('r2', rawXray: visionRaw.replaceAll('r.example', 'r2.example'));
      await connected(
        configs: [
          testCfg('r', rawXray: visionRaw),
          r2,
          testCfg('a'),
        ],
      );
      ConfigSelection sel(VpnConfig cfg) => ConfigSelection(configId: cfg.id, config: PinnedRef.of(cfg));
      await ProfileStorageService().saveProfiles([
        Profile(id: 'X', name: 'X', settings: baseSettings, createdAt: DateTime(2026)),
        Profile(id: 'W', name: 'W', settings: baseSettings, createdAt: DateTime(2026), selection: sel(r2)),
        Profile(id: 'Y', name: 'Y', settings: baseSettings, createdAt: DateTime(2026), selection: sel(testCfg('a'))),
      ]);
      await ProfileStorageService().saveActiveProfileId('X');
      c.invalidate(profileProvider);
      await c.read(profileProvider.future);
      final before = native.named('connect').length;
      final gate = Completer<void>();
      confirmConnects(gate.future);

      final switches = Future.wait([sw().switchProfile('W'), sw().switchProfile('Y')]);
      await settleAll();
      expect(native.named('connect'), hasLength(before + 1)); // W's connect is still in flight
      gate.complete();
      await switches;
      await settleAll();
      expect(native.named('connect'), hasLength(before + 2));
      expect(native.lastConnect()['xrayConfig'], contains('ha.example'));
      expect(n().runsConfig(testCfg('a')), isTrue);
    });

    test('a core change during a no-op switch is still handled', () async {
      await connected(configs: [testCfg('r', rawXray: visionRaw)]);
      await c.read(profileProvider.future);
      // nothing runs the raw config any more while a (no-op) switch is in flight
      await sw().duringProfileSwitch(() async {
        await c
            .read(settingsProvider.notifier)
            .save(baseSettings.copyWith(disabledCores: {CoreKind.xrayGo, CoreKind.singBox}));
        await settleAll();
        return false;
      });
      await settleAll();
      expect(native.named('disconnect'), hasLength(1));
      expect(st().error, isNotNull);
    });

    test('reconnectIfStale rebuilds on changed settings, ignores an idle tunnel', () async {
      await connected();
      await n().reconnectIfStale();
      expect(native.named('connect'), hasLength(1));
      await c.read(settingsProvider.notifier).save(baseSettings.copyWith(mtu: 1400));
      await n().reconnectIfStale();
      expect(native.named('connect'), hasLength(2));
    });

    test('pending reconnect appears after a connection setting changes', () async {
      await connected();
      expect(c.read(pendingReconnectProvider), isFalse);
      await c.read(settingsProvider.notifier).save(baseSettings.copyWith(fontScale: FontScale.large));
      expect(c.read(pendingReconnectProvider), isFalse);
      await c.read(settingsProvider.notifier).save(baseSettings.copyWith(mtu: 1400));
      expect(c.read(pendingReconnectProvider), isTrue);
    });
  });

  group('tunnel_dead', () {
    const switchOn = AppSettings(
      randomPort: false,
      randomCredentials: false,
      socksUser: 'su',
      socksPassword: 'sp',
      heartbeat: HeartbeatSettings(failAction: HeartbeatFailAction.switchConfig),
    );
    final subConfigs = [
      testCfg('a', subId: 's'),
      testCfg('b', subId: 's'),
      testCfg('c', subId: 's'),
      testCfg('d', subId: 'other'),
    ];

    test('switches to the fastest live config of the same subscription', () async {
      native.outboundMs = {'hb.example': 200, 'hc.example': 80, 'hd.example': 1};
      await connected(configs: subConfigs, settings: switchOn);
      emit({'type': 'tunnel_dead', 'failures': 3});
      await settleAll();
      final probed = native.named('measureOutbound').map((m) => (m.arguments as Map)['config'] as String);
      expect(probed.where((cfg) => cfg.contains('ha.example') || cfg.contains('hd.example')), isEmpty);
      expect(probed, hasLength(2));
      expect(native.named('measureOutbound').first.arguments, containsPair('url', HeartbeatTarget.cloudflare.url));
      expect(c.read(configProvider).value!.activeConfigId, 'c');
      expect(native.named('connect'), hasLength(2));
      expect(native.lastConnect()['xrayConfig'], contains('hc.example'));
    });

    test('auto mode stays on: the measured results make the live config its best', () async {
      native.outboundMs = {'hb.example': 200, 'hc.example': 80};
      await boot(
        configs: subConfigs,
        subs: [Subscription(id: 's', name: 'S', url: 'https://sub.example/s', createdAt: DateTime(2026))],
        activeSubId: 's',
        settings: switchOn,
      );
      await n().connect();
      emit({'type': 'state', 'value': 'connected', 'socksPort': 1});
      await settleAll();
      expect(native.lastConnect()['xrayConfig'], contains('ha.example'));
      emit({'type': 'tunnel_dead', 'failures': 3});
      await settleAll();
      final cs = c.read(configProvider).value!;
      expect(cs.activeSubscriptionId, 's');
      expect(c.read(effectiveConfigProvider)?.id, 'c');
      expect(cs.configs.firstWhere((x) => x.id == 'a').latencyMs, isNull);
      expect(native.lastConnect()['xrayConfig'], contains('hc.example'));
    });

    test('auto mode stays on when the failed config shares the endpoint of the live one', () async {
      final shared = [
        testCfg('a', subId: 's', host: 'same.example'),
        testCfg('b', subId: 's', host: 'same.example', password: 'q'),
      ];
      native.outboundMs = {'same.example': 60};
      await boot(
        configs: shared,
        subs: [Subscription(id: 's', name: 'S', url: 'https://sub.example/s', createdAt: DateTime(2026))],
        activeSubId: 's',
        settings: switchOn,
      );
      await n().connect();
      emit({'type': 'state', 'value': 'connected', 'socksPort': 1});
      await settleAll();
      emit({'type': 'tunnel_dead', 'failures': 3});
      await settleAll();
      final byId = {for (final x in c.read(configProvider).value!.configs) x.id: x};
      expect(c.read(configProvider).value!.activeSubscriptionId, 's');
      expect(byId['a']!.latencyMs, isNull);
      expect(byId['b']!.latencyMs, 60);
      expect(c.read(effectiveConfigProvider)?.id, 'b');
    });

    test('auto mode stays on when configs of the subscription were not probed (pinned source)', () async {
      native.outboundMs = {'hc.example': 50};
      await boot(
        configs: subConfigs,
        pins: [PinnedRef.of(subConfigs[2])],
        subs: [Subscription(id: 's', name: 'S', url: 'https://sub.example/s', createdAt: DateTime(2026))],
        activeSubId: 's',
        settings: switchOn.copyWith(
          heartbeat: const HeartbeatSettings(
            failAction: HeartbeatFailAction.switchConfig,
            switchSource: SwitchSource.pinned,
          ),
        ),
      );
      await n().connect();
      emit({'type': 'state', 'value': 'connected', 'socksPort': 1});
      await settleAll();
      // b's TCP ping is better than c's urltest, but b wasn't probed.
      await c.read(configProvider.notifier).batchUpdatePingResults({
        'ha.example:443': 5,
        'hb.example:443': 1,
      }, DateTime(2026));
      await settleAll();
      emit({'type': 'tunnel_dead', 'failures': 3});
      await settleAll();
      expect(c.read(configProvider).value!.activeSubscriptionId, 's');
      expect(c.read(effectiveConfigProvider)?.id, 'c');
      expect(native.lastConnect()['xrayConfig'], contains('hc.example'));
    });

    test('a switch found during a profile switch runs after it', () async {
      native.outboundMs = {'hc.example': 80};
      await connected(configs: subConfigs, settings: switchOn);
      await sw().duringProfileSwitch(() async {
        emit({'type': 'tunnel_dead', 'failures': 3});
        await settleAll();
        expect(native.named('measureOutbound'), isNotEmpty);
        expect(c.read(configProvider).value!.activeConfigId, 'a');
        return false;
      });
      await settleAll();
      expect(c.read(configProvider).value!.activeConfigId, 'c');
      expect(native.lastConnect()['xrayConfig'], contains('hc.example'));
    });

    test('a switch is dropped when a profile switch changed the server meanwhile', () async {
      native.outboundMs = {'hc.example': 80};
      final probe = Completer<void>();
      native.outboundGate = probe.future;
      await connected(configs: subConfigs, settings: switchOn);
      await sw().duringProfileSwitch(() async {
        emit({'type': 'tunnel_dead', 'failures': 3});
        await settleAll();
        expect(native.named('measureOutbound'), isNotEmpty); // the failed config is taken: the probes wait
        await c.read(configProvider.notifier).setActiveConfig('d');
        return true;
      });
      await settleAll();
      expect(native.lastConnect()['xrayConfig'], contains('hd.example'));
      probe.complete();
      await settleAll();
      expect(logs().map((l) => l.message), contains('urltest: the server changed meanwhile, no switch'));
      expect(c.read(configProvider).value!.activeConfigId, 'd');
      expect(native.lastConnect()['xrayConfig'], contains('hd.example'));
    });

    test('the config the session runs is the failed one, also when a ping moved the auto best', () async {
      native.outboundMs = {'hb.example': 50};
      await boot(
        configs: subConfigs,
        subs: [Subscription(id: 's', name: 'S', url: 'https://sub.example/s', createdAt: DateTime(2026))],
        activeSubId: 's',
        settings: switchOn,
      );
      await n().connect();
      emit({'type': 'state', 'value': 'connected', 'socksPort': 1});
      await settleAll();
      // A ping makes b the auto best; the tunnel keeps running a.
      await c.read(configProvider.notifier).batchUpdatePingResults({
        'ha.example:443': 90,
        'hb.example:443': 10,
      }, DateTime(2026));
      await settleAll();
      expect(native.named('connect'), hasLength(1));
      emit({'type': 'tunnel_dead', 'failures': 3});
      await settleAll();
      final probed = native.named('measureOutbound').map((m) => (m.arguments as Map)['config'] as String);
      expect(probed.where((cfg) => cfg.contains('ha.example')), isEmpty);
      expect(native.named('connect'), hasLength(2));
      expect(native.lastConnect()['xrayConfig'], contains('hb.example'));
    });

    test('pinned source probes only pinned configs', () async {
      native.outboundMs = {'hd.example': 10};
      await boot(
        configs: subConfigs,
        activeId: 'a',
        pins: [PinnedRef.of(subConfigs[3])],
        settings: switchOn.copyWith(
          heartbeat: const HeartbeatSettings(
            failAction: HeartbeatFailAction.switchConfig,
            switchSource: SwitchSource.pinned,
          ),
        ),
      );
      await n().connect();
      emit({'type': 'state', 'value': 'connected', 'socksPort': 1});
      emit({'type': 'tunnel_dead', 'failures': 3});
      await settleAll();
      expect(native.named('measureOutbound'), hasLength(1));
      expect(c.read(configProvider).value!.activeConfigId, 'd');
    });

    test('no live candidates keeps the current config', () async {
      await connected(configs: subConfigs, settings: switchOn);
      emit({'type': 'tunnel_dead', 'failures': 3});
      await settleAll();
      expect(native.named('measureOutbound'), hasLength(2));
      expect(c.read(configProvider).value!.activeConfigId, 'a');
      expect(native.named('connect'), hasLength(1));
      expect(logs().last.message, contains('no live configs found'));
    });

    test('reconnect action ignores the event', () async {
      await connected(configs: subConfigs);
      emit({'type': 'tunnel_dead', 'failures': 3});
      await settleAll();
      expect(native.named('measureOutbound'), isEmpty);
    });
  });
}
