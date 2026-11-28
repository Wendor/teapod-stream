import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:teapodstream/core/models/core_kind.dart';
import 'package:teapodstream/core/services/geosite_index.dart';
import 'package:teapodstream/core/models/routing_settings.dart';
import 'package:teapodstream/providers/geo_provider.dart';
import 'package:teapodstream/core/services/subscription_service.dart';
import 'package:teapodstream/core/models/subscription.dart';
import 'package:teapodstream/protocols/xray/xray_engine.dart';
import 'package:teapodstream/providers/config_provider.dart';
import 'package:teapodstream/providers/profile_provider.dart';
import 'package:teapodstream/providers/settings_provider.dart';

import '../helpers/vpn_harness.dart';

void main() {
  setUpVpnHarness();

  group('core switch', () {
    test('the engine gets the resolved core on connect and on a quick-connect save', () async {
      final engine = RecordingEngine();
      await boot(
        configs: [testCfg('a')],
        activeId: 'a',
        settings: baseSettings.copyWith(coreOrder: [CoreKind.singBox, CoreKind.xrayGo, CoreKind.xrayRust]),
        overrides: [xrayEngineProvider.overrideWithValue(engine)],
      );
      await n().connect();
      expect(engine.connects, [CoreKind.singBox]);

      await n().disconnect();
      emit({'type': 'state', 'value': 'disconnected'});
      await settleAll();
      await c
          .read(settingsProvider.notifier)
          .save(baseSettings.copyWith(coreOrder: [CoreKind.xrayRust, CoreKind.xrayGo, CoreKind.singBox]));
      await settleAll();
      // The ended session re-saves what would run now (sing-box), then the core change saves rust.
      expect(engine.quickSaves, [CoreKind.singBox, CoreKind.xrayRust]);
      expect(native.named('connect'), isEmpty);
    });

    test('quick connect follows connection settings changed while off', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await c.read(settingsProvider.notifier).save(baseSettings.copyWith(killSwitchEnabled: true));
      await settleAll();
      expect((native.named('saveQuickConnect').single.arguments as Map)['killSwitch'], isTrue);

      // A change outside the connection (auto-connect) saves nothing.
      native.calls.clear();
      await c.read(settingsProvider.notifier).save(baseSettings.copyWith(killSwitchEnabled: true, autoConnect: true));
      await settleAll();
      expect(native.named('saveQuickConnect'), isEmpty);
    });

    test('an idle profile switch with the same core reaches quick connect', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await c.read(profileProvider.future);
      final profiles = c.read(profileProvider.notifier);
      final defaultId = c.read(profileProvider).value!.activeProfileId;
      await profiles.createProfile('B');
      final bId = c.read(profileProvider).value!.profiles.last.id;
      await sw().switchProfile(bId);
      await c.read(settingsProvider.notifier).save(baseSettings.copyWith(killSwitchEnabled: true));
      await settleAll();
      expect((native.named('saveQuickConnect').last.arguments as Map)['killSwitch'], isTrue);

      native.calls.clear();
      await sw().switchProfile(defaultId);
      await settleAll();
      expect(native.named("saveQuickConnect").map((c) => (c.arguments as Map)["killSwitch"]), [false]);
    });

    test('a server selected while off reaches quick connect', () async {
      await boot(configs: [testCfg('a'), testCfg('b')], activeId: 'a');
      await settleAll();
      native.calls.clear();
      await sw().selectConfig(c.read(configProvider).value!.configs.last);
      await settleAll();
      expect(native.named('saveQuickConnect').map((c) => (c.arguments as Map)['xrayConfig'] as String), [
        contains('hb.example'),
      ]);
    });

    group('the effective config changed while off reaches quick connect', () {
      final sub = Subscription(id: 's', name: 'S', url: 'https://sub.example/s', createdAt: DateTime(2026));
      List<String> saved() => [
        for (final call in native.named('saveQuickConnect')) (call.arguments as Map)['xrayConfig'] as String,
      ];

      test('a link edit', () async {
        await boot(configs: [testCfg('a')], activeId: 'a');
        native.calls.clear();
        await c.read(configProvider.notifier).updateConfig(testCfg('a', host: 'edited.example'));
        await settleAll();
        expect(saved(), [contains('edited.example')]);
      });

      test('a subscription refresh', () async {
        await boot(
          configs: [testCfg('a', subId: 's')],
          subs: [sub],
          activeSubId: 's',
          overrides: [
            subscriptionServiceProvider.overrideWithValue(FakeSubscriptions([testCfg('fresh', subId: 's')])),
          ],
        );
        native.calls.clear();
        await c.read(configProvider.notifier).addSubscriptionFromUrl(sub.url);
        await settleAll();
        expect(saved(), [contains('hfresh.example')]);
      });

      test('auto mode turned on', () async {
        await boot(
          configs: [
            testCfg('a'),
            testCfg('b', subId: 's'),
          ],
          subs: [sub],
          activeId: 'a',
        );
        native.calls.clear();
        await c.read(configProvider.notifier).setActiveSubscription('s');
        await settleAll();
        expect(saved(), [contains('hb.example')]);
      });

      test('a config connect refuses clears the saved parameters', () async {
        await boot(configs: [testCfg('a')], activeId: 'a');
        native.calls.clear();
        await c.read(configProvider.notifier).updateConfig(testCfg('a', port: 0));
        await settleAll();
        expect(saved(), isEmpty);
        expect(native.named('clearQuickConnect'), hasLength(1));
      });

      test('a ping that changes the best config in auto mode', () async {
        await boot(
          configs: [
            testCfg('a', subId: 's'),
            testCfg('b', subId: 's'),
          ],
          subs: [sub],
          activeSubId: 's',
        );
        native.calls.clear();
        await c.read(configProvider.notifier).batchUpdatePingResults({
          'ha.example:443': 300,
          'hb.example:443': 40,
        }, DateTime(2026));
        await settleAll();
        expect(saved(), [contains('hb.example')]);

        // A ping that keeps the best config saves nothing.
        native.calls.clear();
        await c.read(configProvider.notifier).batchUpdatePingResults({
          'ha.example:443': 200,
          'hb.example:443': 50,
        }, DateTime(2026, 2));
        await settleAll();
        expect(saved(), isEmpty);
      });
    });

    test('a server selected while the geosite index loads is saved without missing codes', () async {
      final index = Completer<GeositeIndex?>();
      await boot(
        configs: [testCfg('a'), testCfg('b')],
        activeId: 'a',
        settings: baseSettings.copyWith(routing: const RoutingSettings(adBlockEnabled: true)),
        overrides: [geositeIndexProvider.overrideWith((ref) => index.future)],
      );
      native.calls.clear();
      await sw().selectConfig(c.read(configProvider).value!.configs.last);
      await settleAll();
      expect(native.named('saveQuickConnect'), isEmpty);
      index.complete(const GeositeIndex({}));
      await settleAll();
      final saved = native.named('saveQuickConnect').single.arguments as Map;
      expect(saved['xrayConfig'], allOf(contains('hb.example'), isNot(contains('category-ads-all'))));
    });

    test('a save waiting for the geosite index skips a profile switch begun meanwhile', () async {
      final index = Completer<GeositeIndex?>();
      await boot(
        configs: [testCfg('a')],
        activeId: 'a',
        overrides: [geositeIndexProvider.overrideWith((ref) => index.future)],
      );
      await c.read(settingsProvider.notifier).save(baseSettings.copyWith(killSwitchEnabled: true));
      await settleAll();
      native.calls.clear();
      var savedDuringSwitch = -1;
      await sw().duringProfileSwitch(() async {
        index.complete(const GeositeIndex({}));
        await settleAll();
        savedDuringSwitch = native.named('saveQuickConnect').length;
        return true;
      });
      await settleAll();
      expect(savedDuringSwitch, 0);
      expect(native.named('saveQuickConnect'), isNotEmpty); // the switch's end saves
    });

    test("native's off report saves quick connect again", () async {
      // A timed-out connect shows `error` before native stops, and the save asked for then is refused: native's
      // later off report (no state change here) must save again.
      await boot(configs: [testCfg('a')], activeId: 'a');
      await settleAll();
      native.calls.clear();
      emit({'type': 'state', 'value': 'disconnected', 'attempt': 0});
      emit({'type': 'state', 'value': 'disconnected', 'attempt': 0});
      await settleAll();
      expect(native.named('saveQuickConnect'), hasLength(1));
    });

    test('settings changed during a session reach quick connect when it ends', () async {
      await connected();
      await c.read(settingsProvider.notifier).save(baseSettings.copyWith(killSwitchEnabled: true));
      await settleAll();
      await n().disconnect();
      emit({'type': 'state', 'value': 'disconnected'});
      await settleAll();
      expect((native.named('saveQuickConnect').last.arguments as Map)['killSwitch'], isTrue);
    });

    test('connected session on an unsupported config is disconnected', () async {
      await connected(configs: [testCfg('r', rawXray: visionRaw)]);
      await c
          .read(settingsProvider.notifier)
          .save(baseSettings.copyWith(disabledCores: {CoreKind.xrayGo, CoreKind.singBox}));
      await settleAll();
      expect(native.named('disconnect'), hasLength(1));
      expect(st().error, isNotNull);
    });

    test('idle switch saves or clears the quick-connect config', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await c
          .read(settingsProvider.notifier)
          .save(baseSettings.copyWith(coreOrder: [CoreKind.xrayRust, CoreKind.xrayGo, CoreKind.singBox]));
      await settleAll();
      expect((native.named('saveQuickConnect').single.arguments as Map)['engine'], 'rust');

      // Rust doesn't take a raw config — the active profile's core doesn't change.
      native.calls.clear();
      await boot(
        configs: [testCfg('r', rawXray: visionRaw)],
        activeId: 'r',
      );
      await c
          .read(settingsProvider.notifier)
          .save(baseSettings.copyWith(coreOrder: [CoreKind.xrayRust, CoreKind.xrayGo, CoreKind.singBox]));
      await settleAll();
      expect(native.named('saveQuickConnect'), isEmpty);
      expect(native.named('clearQuickConnect'), isEmpty);
      await c
          .read(settingsProvider.notifier)
          .save(baseSettings.copyWith(disabledCores: {CoreKind.xrayGo, CoreKind.singBox}));
      await settleAll();
      expect(native.named('clearQuickConnect'), hasLength(1));
    });

    test('idle switch to sing-box saves a sing-box config or clears an unsupported one', () async {
      await boot(configs: [testCfg('a')], activeId: 'a');
      await c
          .read(settingsProvider.notifier)
          .save(baseSettings.copyWith(coreOrder: [CoreKind.singBox, CoreKind.xrayGo, CoreKind.xrayRust]));
      await settleAll();
      final args = native.named('saveQuickConnect').single.arguments as Map;
      expect(args['engine'], 'box');
      final json = jsonDecode(args['xrayConfig'] as String) as Map<String, dynamic>;
      expect(((json['inbounds'] as List).first as Map)['type'], 'mixed');

      await boot(
        configs: [testCfg('r', rawXray: visionRaw)],
        activeId: 'r',
      );
      await c
          .read(settingsProvider.notifier)
          .save(baseSettings.copyWith(disabledCores: {CoreKind.xrayGo, CoreKind.xrayRust}));
      await settleAll();
      expect(native.named('clearQuickConnect'), hasLength(1));
    });
  });
}
