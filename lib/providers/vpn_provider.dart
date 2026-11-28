import 'dart:async';
import 'dart:math';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';
import '../core/interfaces/vpn_engine.dart';
import '../core/models/vpn_config.dart';
import '../core/models/connection_fingerprint.dart';
import '../core/models/vpn_log_entry.dart';
import '../core/services/geosite_index.dart';
import '../core/services/log_service.dart';
import '../core/models/app_settings.dart';
import '../protocols/xray/xray_engine.dart';
import '../core/cores/core_backend.dart';
import '../core/cores/core_resolver.dart';
import '../core/cores/engine_options.dart';
import 'core_provider.dart';
import 'geo_provider.dart';
import 'settings_provider.dart';
import 'config_provider.dart';
import 'vpn_session.dart';
import 'vpn_status.dart';

export 'vpn_status.dart';
import '../core/models/app_message.dart';

class VpnNotifier extends Notifier<VpnStatus> {
  late final XrayEngine _engine;

  StreamSubscription<dynamic>? _eventSub;
  DateTime? _connectedAt;

  /// The startup sync with native is done (also when it failed).
  Future<void> get synced => _synced.future;
  final _synced = Completer<void>();

  /// Native confirmed no session runs and Flutter waits for nothing ([VpnSession.nativeIdle]).
  bool get nativeIdle => _session.nativeIdle;

  /// The config the app started the tunnel with; null — unknown (VPN brought up
  /// by the tile/autostart or disconnected). The subscription's effective config may change
  /// after a ping while the tunnel keeps running on the previous one.
  VpnConfig? _connectedConfig;

  /// The tunnel already runs on [c]: same id and URI (editing the URI keeps the id), not
  /// mid-switch — the selection needs no reconnect.
  bool runsConfig(VpnConfig c) =>
      state.isConnected && _connectedConfig?.id == c.id && _connectedConfig?.rawUri == c.rawUri;

  @override
  VpnStatus build() {
    _engine = ref.read(xrayEngineProvider);
    listenSelf((prev, next) => ref.read(tunnelSocksProvider.notifier).set(next.tunnelSocks));

    _eventSub = XrayEngine.events.listen(
      (dynamic event) {
        if (event is Map) {
          _handleEvent(Map<String, dynamic>.from(event));
        }
      },
      onError: (dynamic error) {
        ref.read(logServiceProvider.notifier).addError('Event channel error: $error');
      },
    );

    ref.onDispose(() {
      _eventSub?.cancel();
      _deadline?.cancel();
    });

    // Sync state on init (for case when VPN is already running from tile/notification)
    Future.microtask(() async {
      try {
        await syncNativeState();
      } finally {
        _synced.complete();
      }
    });

    return const VpnStatus();
  }

  void _handleEvent(Map<String, dynamic> event) {
    final type = event['type'] as String?;
    switch (type) {
      case 'state':
        final session = NativeSession.parse(event);
        if (!_applyNative(session)) {
          ref
              .read(logServiceProvider.notifier)
              .addDebug('Ignored ${event['value']} of connect attempt ${session.attempt}');
        }
      case 'log':
        final level = event['level'] as String? ?? 'info';
        final msg = event['message'] as String? ?? '';
        ref
            .read(logServiceProvider.notifier)
            .add(
              VpnLogEntry(
                timestamp: DateTime.now(),
                level: LogLevel.values.firstWhere((e) => e.name == level, orElse: () => LogLevel.info),
                message: msg,
                source: 'xray',
              ),
            );
    }
  }

  /// The session: the last native snapshot, what Flutter waits for, a failure it found itself. The state the UI sees
  /// is its [VpnSession.view]; [_setSession] is the only writer of both.
  VpnSession _session = const VpnSession();

  /// The deadline of what Flutter waits for: 45 s for a connect, 10 s for a disconnect.
  Timer? _deadline;

  void _setSession(VpnSession next) {
    _session = next;
    if (next.pending == null) {
      _deadline?.cancel();
      _deadline = null;
    }
    final v = next.view;
    final n = next.native;
    final connected = v.state == VpnState.connected;
    final off = v.state == VpnState.disconnected || v.state == VpnState.error || v.state == VpnState.blocked;
    if (connected) {
      _connectedAt ??= n.connectedAtMs > 0 ? DateTime.fromMillisecondsSinceEpoch(n.connectedAtMs) : DateTime.now();
    } else if (off) {
      _connectedAt = null;
      _connectedConfig = null;
    }
    state = VpnStatus(
      connectionState: v.state,
      error: v.error,
      connectedAt: connected ? _connectedAt : null,
      activeSocksPort: connected ? n.socksPort : 0,
      activeSocksUser: connected ? n.socksUser : '',
      activeSocksPassword: connected ? n.socksPassword : '',
      appliedFingerprint: off ? null : state.appliedFingerprint,
    );
  }

  /// Applies a native snapshot ([poll] — from `getState`); false — not about the pending connect
  /// ([VpnSession.foreign]).
  bool _applyNative(NativeSession s, {bool poll = false}) {
    final foreign = _session.foreign(s, poll: poll);
    final next = _session.onNative(s, poll: poll);
    if (foreign) {
      // A reconnect report may have dropped the deadline: the pending connect still ends.
      if (poll) _armConnectDeadline();
    } else if (next.pending is PendingConnect) {
      // A native restart of the pending session can outlast the deadline (the service ends it itself); its start
      // (also after a switch's stop of the old session) has one again.
      if (s.reconnecting) {
        _deadline?.cancel();
        _deadline = null;
      } else if (s.state == VpnState.connecting) {
        _armConnectDeadline();
      }
    }
    _setSession(next);
    return !foreign;
  }

  /// The latest connect attempt's id; a newer attempt or a disconnect replaces it. An attempt that is no longer the
  /// latest neither calls native nor writes state. Random and compared for equality only: native keeps the running
  /// session's id for the life of the process, and a notifier recreated with the UI must not reuse it.
  int _attempt = _newAttempt();

  static final _random = Random.secure();
  static int _newAttempt() => (_random.nextInt(1 << 32) << 20 | _random.nextInt(1 << 20)) + 1;

  /// If native never reports the pending connect's outcome, it fails after 45 s. Keeps a running deadline.
  void _armConnectDeadline() {
    _deadline ??= Timer(const Duration(seconds: 45), () {
      _deadline = null;
      final p = _session.pending;
      if (p is! PendingConnect) return;
      _attempt = _newAttempt(); // the timed-out attempt's late answer must not replace the timeout error
      _setSession(
        VpnSession(
          native: _session.reported,
          failure: SessionFailure(const AppMessage(MessageCode.vpnConnectTimeout), p.attempt, stopping: true),
        ),
      );
      _engine.disconnect().ignore();
    });
  }

  /// [switching] — changing server/settings on a live tunnel: native rebuilds
  /// the session without closing TUN. A refusal before the native call keeps the old connection.
  Future<void> connect({bool switching = false}) async {
    // A switch also replaces a session native is still starting.
    if (state.isDisconnecting || ((state.isConnected || state.isConnecting) && !switching)) return;
    final attempt = _attempt = _newAttempt();
    bool superseded() => attempt != _attempt;
    void fail(AppMessage reason) {
      if (!superseded()) _failConnect(reason, attempt);
    }

    // The button reacts in the same frame as the tap.
    _deadline?.cancel();
    _deadline = null;
    _setSession(VpnSession(native: _session.reported, pending: PendingConnect(attempt)));
    _armConnectDeadline();

    // Notification permission for foreground service (Android 13+) — best-effort
    await Permission.notification.request();
    if (superseded()) return;

    final config = ref.read(effectiveConfigProvider);
    if (config == null) {
      return fail(const AppMessage(MessageCode.vpnNoConfigSelected));
    }

    if (config.validate() case final invalid?) return fail(invalid);

    final settings = ref.read(settingsProvider).maybeWhen(data: (d) => d, orElse: () => null) ?? const AppSettings();

    await ref.read(availableCoresProvider.future);
    // The resolver weighs a core's limits on the geosite rules.
    await loadGeosite();
    if (superseded()) return;
    final resolver = ref.read(coreResolverProvider);
    final geosite = resolver.geosite;
    final resolution = resolver.resolve(config);
    final backend = resolution.backend;
    if (backend == null) return fail(resolution.reason!);
    ref.read(logServiceProvider.notifier).addInfo(resolution.summary, source: 'core');

    // The same geosite snapshot for the options and the missing-code warnings below.
    final options = _engineOptions(settings, config, backend, geosite);
    final check = backend.checkOptions(config, options);
    if (check.blocking case final blocking?) return fail(blocking);
    final missing = missingGeositeCodes(settings.routing, geosite);
    for (final w in [
      if (missing.isNotEmpty) AppMessage(MessageCode.geositeMissing, missing.join(', ')),
      ...check.warnings,
    ]) {
      ref.read(logServiceProvider.notifier).addWarning('$w', source: 'core');
    }

    try {
      await _engine.connect(config, backend, options, attempt: attempt);
      if (superseded()) return;
      _connectedConfig = config;
      if (switching) _connectedAt = null;
      state = state.copyWith(appliedFingerprint: connectionFingerprint(settings, core: backend.kind));
    } on ReasonException catch (e) {
      fail(e.reason);
    } on PlatformException catch (e) {
      fail(e.message != null ? AppMessage.text(e.message!) : const AppMessage(MessageCode.vpnConnectError));
    }
  }

  /// Waits for geosite.dat's index ([CoreResolver.geosite]); an unreadable file is logged and the rules
  /// go unchecked.
  Future<void> loadGeosite() async {
    try {
      await ref.read(geositeIndexProvider.future);
    } catch (e) {
      ref.read(logServiceProvider.notifier).addError('geosite.dat: $e');
    }
  }

  /// The connection of [attempt] wasn't started; a running session (a switch) goes on ([VpnSession.view]).
  void _failConnect(AppMessage reason, int attempt) {
    ref.read(logServiceProvider.notifier).addError('$reason');
    _setSession(VpnSession(native: _session.reported, failure: SessionFailure(reason, attempt)));
  }

  /// The engine options a connect would use for [config] on [backend] now (a fresh SOCKS port and login when they
  /// are random); [loadGeosite] first, so geosite codes missing from geosite.dat are left out as a connect does.
  VpnEngineOptions engineOptionsFor(AppSettings settings, VpnConfig config, CoreBackend backend) =>
      _engineOptions(settings, config, backend, ref.read(coreResolverProvider).geosite);

  /// The one place a session's options are built: a connect and the quick-connect save get the same SOCKS rules.
  static VpnEngineOptions _engineOptions(
    AppSettings settings,
    VpnConfig config,
    CoreBackend backend,
    GeositeIndex? geosite,
  ) => buildEngineOptions(
    settings,
    config,
    backend,
    socksPort: XrayEngine.sessionSocksPort(settings),
    credentials: XrayEngine.sessionSocksCredentials(settings),
    geosite: geosite,
  );

  /// [reason] — why the app stops the session (a core can't run it anymore): shown through the stop.
  Future<void> disconnect({AppMessage? reason}) => _disconnect(reason: reason);

  /// [reason] — why Flutter stops the session: shown through the stop ([SessionFailure.stopping]).
  Future<void> _disconnect({AppMessage? reason}) async {
    // A connect still in flight must not dispatch or write state after this — also when native already reported
    // `disconnected` while that connect waited.
    _attempt = _newAttempt();
    if (state.connectionState == VpnState.disconnected || state.isDisconnecting) return;

    _deadline?.cancel();
    final n = _session.native;
    _setSession(
      VpnSession(
        native: _session.reported,
        pending: const PendingDisconnect(),
        failure: reason == null ? null : SessionFailure(reason, n.attempt, stopping: true),
      ),
    );
    _deadline = Timer(const Duration(seconds: 10), _forceOff);

    try {
      await _engine.disconnect();
    } on PlatformException catch (e) {
      ref.read(logServiceProvider.notifier).addError('Disconnect error: ${e.message}');
      _forceOff();
    }
  }

  /// Native didn't confirm a disconnect: the UI must not stay in `disconnecting`.
  void _forceOff() {
    // A late failure of an earlier disconnect: a newer command owns the deadline.
    if (_session.pending is! PendingDisconnect) return;
    _deadline?.cancel();
    _deadline = null;
    _setSession(_session.forcedOff());
  }

  /// Takes native's state at startup and on resume. A session
  /// running without a Flutter connect (tile, boot, a UI restart) is taken as started with the current settings (the
  /// exact ones aren't known): they become `appliedFingerprint`, so the reconnect banner doesn't show falsely.
  Future<void> syncNativeState() async {
    try {
      final native = await _engine.getVpnState();
      if (!ref.mounted || native == null) return;
      _applyNative(native, poll: true);
      if (!state.isConnected || state.appliedFingerprint != null) return;
      final s = await ref.read(settingsProvider.future);
      await ref.read(configProvider.future);
      await ref.read(availableCoresProvider.future);
      if (!ref.mounted || !state.isConnected || state.appliedFingerprint != null) return;
      state = state.copyWith(appliedFingerprint: connectionFingerprint(s, core: ref.read(activeCoreProvider)?.kind));
    } catch (_) {}
  }

  Future<void> toggle() async {
    if (state.isBusy) return;
    if (state.isConnected) {
      await disconnect();
    } else {
      await connect();
    }
  }

  /// The config the running session was started with by the app; else (none yet, or a session started by the tile,
  /// boot or automation) the effective config.
  VpnConfig? get runningConfig => _connectedConfig ?? ref.read(effectiveConfigProvider);

  /// Native replaces a running or starting session with the new one; a live tunnel keeps TUN as a sink until the new
  /// one is up.
  Future<void> reconnectWithNewConfig() => connect(switching: state.isConnected || state.isConnecting);

  /// Rebuilds a live tunnel when what it runs differs from what would run now: another
  /// effective config or changed connection settings (a profile switch changes both).
  Future<void> reconnectIfStale() async {
    if (state.isConnecting) return reconnectWithNewConfig();
    if (!state.isConnected) return;
    final config = ref.read(effectiveConfigProvider);
    // Not pendingReconnectProvider: it watches this notifier.
    final stale = settingsStale(state, ref.read(settingsProvider).value, ref.read(activeCoreProvider));
    if (config == null || (runsConfig(config) && !stale)) return;
    await reconnectWithNewConfig();
  }

  VpnState get connectionState => state.connectionState;
}

final vpnProvider = NotifierProvider<VpnNotifier, VpnStatus>(VpnNotifier.new);
