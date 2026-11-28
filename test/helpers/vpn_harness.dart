import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:teapodstream/core/constants/app_constants.dart';
import 'package:teapodstream/core/cores/core_backend.dart';
import 'package:teapodstream/core/interfaces/vpn_engine.dart';
import 'package:teapodstream/core/models/config_selection.dart';
import 'package:teapodstream/core/models/core_kind.dart';
import 'package:teapodstream/core/models/pinned_ref.dart';
import 'package:teapodstream/core/models/vpn_config.dart';
import 'package:teapodstream/core/models/vpn_log_entry.dart';
import 'package:teapodstream/core/services/config_storage_service.dart';
import 'package:teapodstream/core/services/log_service.dart';
import 'package:teapodstream/core/services/settings_service.dart';
import 'package:teapodstream/core/services/subscription_service.dart';
import 'package:teapodstream/core/services/tunnel_socks.dart';
import 'package:teapodstream/core/models/subscription.dart';
import 'package:teapodstream/core/models/app_settings.dart';
import 'package:teapodstream/protocols/xray/xray_engine.dart';
import 'package:teapodstream/providers/config_provider.dart';
import 'package:teapodstream/providers/settings_provider.dart';
import 'package:teapodstream/providers/quick_connect_reconciler.dart';
import 'package:teapodstream/providers/vpn_provider.dart';
import 'package:teapodstream/providers/vpn_switcher.dart';
import 'package:teapodstream/providers/vpn_stats_provider.dart';
import 'package:teapodstream/core/models/vpn_stats.dart';
import 'package:teapodstream/providers/auto_switch_provider.dart';

// The shared harness of the VpnNotifier, VpnSwitcher and QuickConnectReconciler tests: a fake native side on the
// method and event channels, a container booted from mock storage, and helpers to reach a connected session.

const nativeMethod = MethodChannel(AppConstants.methodChannel);
const nativeEvents = EventChannel('${AppConstants.methodChannel}/events');
const permissionsChannel = MethodChannel('flutter.baseflow.com/permissions/methods');

const baseSettings = AppSettings(
  randomPort: false,
  socksPort: 2080,
  randomCredentials: false,
  socksUser: 'su',
  socksPassword: 'sp',
);

const visionRaw =
    '{"outbounds":[{"tag":"proxy","protocol":"vless","settings":{"vnext":[{"address":'
    '"r.example","port":443,"users":[{"id":"11111111-2222-4333-8444-555555555555",'
    '"encryption":"none","flow":"xtls-rprx-vision"}]}]}}]}';

VpnConfig testCfg(
  String id, {
  String? subId,
  String password = 'p',
  DateTime? pingedAt,
  String? rawXray,
  String? host,
  int port = 443,
}) => VpnConfig(
  id: id,
  name: 'n$id',
  protocol: VpnProtocol.trojan,
  address: host ?? 'h$id.example',
  port: port,
  uuid: '',
  password: password,
  security: VpnSecurity.tls,
  transport: VpnTransport.tcp,
  createdAt: DateTime(2026),
  subscriptionId: subId,
  lastPingedAt: pingedAt,
  rawXrayConfig: rawXray,
);

VpnConfig visionCfg(String id) => VpnConfig(
  id: id,
  name: id,
  protocol: VpnProtocol.vless,
  address: 'v.example',
  port: 443,
  uuid: '11111111-2222-4333-8444-555555555555',
  security: VpnSecurity.tls,
  transport: VpnTransport.tcp,
  flow: 'xtls-rprx-vision',
  createdAt: DateTime(2026),
);

/// Native side state and a call log.
class VpnFakeNative {
  final calls = <MethodCall>[];
  Map<String, Object?> state = {'value': 'disconnected'};

  /// `getState` throws: the native state can't be read.
  bool getStateFails = false;
  List<String> logs = [];

  /// host → latency via `measureOutbound`; null — the server is dead.
  Map<String, int?> outboundMs = {};

  /// Holds `measureOutbound` answers until it completes; null — they come at once.
  Future<void>? outboundGate;

  /// host → TCP ping latency.
  Map<String, int?> pingMs = {};
  Object? Function()? onConnect;
  Object? Function()? onDisconnect;
  MockStreamHandlerEventSink? sink;

  List<MethodCall> named(String m) => calls.where((c) => c.method == m).toList();
  Map<Object?, Object?> lastConnect() => named('connect').last.arguments as Map;

  Object? handle(MethodCall call) {
    calls.add(call);
    switch (call.method) {
      case 'getState':
        if (getStateFails) throw PlatformException(code: 'X');
        return state;
      case 'getAvailableEngines':
        return ['go', 'rust', 'box'];
      case 'getLogs':
        return logs;
      case 'connect':
        return onConnect?.call();
      case 'disconnect':
        return onDisconnect?.call();
      case 'ping':
        return pingMs[(call.arguments as Map)['address']];
      case 'measureOutbound':
        final cfg = (call.arguments as Map)['config'] as String;
        final ms = outboundMs.entries.where((e) => cfg.contains(e.key)).firstOrNull?.value;
        return outboundGate == null ? ms : outboundGate!.then((_) => ms);
      case 'getStats':
        final args = call.arguments as Map?;
        return {
          'upload': 10,
          'download': 20,
          'uploadSpeed': 1,
          'downloadSpeed': 2,
          if (args != null)
            'history': {
              'epoch': 1,
              'seq': 1,
              'from': args['since'],
              'full': args['epoch'] != 1,
              'history': [
                {'timestamp': 0, 'uploadSpeed': 5, 'downloadSpeed': 6},
              ],
            },
        };
    }
    return null;
  }
}

/// Records the core each call was given, without touching the method channel.
class RecordingEngine extends XrayEngine {
  final connects = <CoreKind>[];
  final quickSaves = <CoreKind>[];

  @override
  Future<void> connect(VpnConfig config, CoreBackend backend, VpnEngineOptions options, {int attempt = 0}) async =>
      connects.add(backend.kind);

  @override
  Future<void> saveQuickConnect(VpnConfig config, CoreBackend backend, VpnEngineOptions options) async =>
      quickSaves.add(backend.kind);
}

class FakeSubscriptions extends SubscriptionService {
  final List<VpnConfig> configs;
  FakeSubscriptions(this.configs);

  @override
  Future<SubscriptionFetchResult> fetchSubscription(
    String url, {
    String? pinnedCertDer,
    HwidDeviceInfo? hwid,
    String? userAgent,
    TunnelSocks? socks,
  }) async => SubscriptionFetchResult(configs: configs);
}

Future<void> settleAll() async {
  for (var i = 0; i < 30; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

TestDefaultBinaryMessenger get messenger => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
late VpnFakeNative native;
late ProviderContainer c;

/// Call first in `main()`: installs the channel mocks before each test.
void setUpVpnHarness() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    native = VpnFakeNative();
    messenger.setMockMethodCallHandler(nativeMethod, (call) async => native.handle(call));
    messenger.setMockMethodCallHandler(permissionsChannel, (call) async => <int, int>{17: 1});
    messenger.setMockStreamHandler(nativeEvents, MockStreamHandler.inline(onListen: (_, sink) => native.sink = sink));
  });
}

VpnNotifier n() => c.read(vpnProvider.notifier);
VpnSwitcher sw() => c.read(vpnSwitcherProvider.notifier);
VpnStats stats() => c.read(vpnStatsProvider);
VpnStatus st() => c.read(vpnProvider);
List<VpnLogEntry> logs() => c.read(logServiceProvider);
void emit(Map<String, Object?> event) => native.sink!.success(event);

/// No await: inside fakeAsync it completes via flushMicrotasks.
Future<void> boot({
  List<VpnConfig> configs = const [],
  String? activeId,
  List<PinnedRef> pins = const [],
  List<Subscription> subs = const [],
  String? activeSubId,
  AppSettings settings = baseSettings,
  List<Override> overrides = const [],
}) async {
  SharedPreferences.setMockInitialValues({});
  FlutterSecureStorage.setMockInitialValues({});
  await SettingsService().save(settings);
  final storage = ConfigStorageService();
  await storage.saveConfigs(configs);
  await storage.saveActiveConfigId(activeId);
  await storage.saveSubscriptions(subs);
  await storage.saveActiveSubscriptionId(activeSubId);
  await storage.savePins(pins);
  final container = c = ProviderContainer(overrides: overrides);
  // Unfinished fire-and-forget operations (syncActiveSettings) must not
  // outlive the container.
  addTearDown(() async {
    await settleAll();
    container.dispose();
  });
  await c.read(configProvider.future);
  await c.read(settingsProvider.future);
  c.listen(vpnProvider, (_, _) {});
  // What the app shell keeps alive.
  c.listen(vpnStatsProvider, (_, _) {});
  c.read(autoSwitchProvider);
  c.listen(quickConnectReconcilerProvider, (_, _) {});
  await settleAll();
}

/// Native confirms every connect, like the real service does after the hot switch.
void confirmConnects([Future<void>? gate]) => native.onConnect = () async {
  await gate;
  Future.microtask(
    () => emit({'type': 'state', 'value': 'connected', 'socksPort': 2080, 'socksUser': 'su', 'socksPassword': 'sp'}),
  );
  return null;
};

Future<void> connected({
  List<VpnConfig>? configs,
  AppSettings settings = baseSettings,
  List<Override> overrides = const [],
}) async {
  await boot(
    configs: configs ?? [testCfg('a')],
    activeId: (configs ?? [testCfg('a')]).first.id,
    settings: settings,
    overrides: overrides,
  );
  await n().connect();
  emit({'type': 'state', 'value': 'connected', 'socksPort': 2080, 'socksUser': 'su', 'socksPassword': 'sp'});
  await settleAll();
  expect(st().isConnected, isTrue);
}

class FailingSelection extends ConfigNotifier {
  static var fail = false;

  @override
  Future<void> applySelection(ConfigSelection selection) =>
      fail ? Future.error(StateError('storage write failed')) : super.applySelection(selection);
}

/// Real storage writes take event-loop turns: providers recompute in between.
class SlowSelection extends ConfigNotifier {
  @override
  Future<void> applySelection(ConfigSelection selection) async {
    await super.applySelection(selection);
    await Future<void>.delayed(Duration.zero);
  }
}
