import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../core/interfaces/vpn_engine.dart';
import '../core/models/app_message.dart';
import '../core/models/app_settings.dart';
import '../core/models/connection_fingerprint.dart';
import '../core/models/core_kind.dart';
import '../core/services/tunnel_socks.dart';
import 'core_provider.dart';
import 'settings_provider.dart';
import 'vpn_provider.dart';

/// What [vpnProvider] publishes: the connection state with its reason and, while connected, the session's SOCKS
/// endpoint and the fingerprint of the settings it runs with.
class VpnStatus {
  final VpnState connectionState;
  final AppMessage? error;

  /// When the running session connected (native's `connectedAtMs`; reconnects keep it); null — not connected.
  final DateTime? connectedAt;
  final int activeSocksPort;
  final String activeSocksUser;
  final String activeSocksPassword;

  /// Fingerprint of the settings the current connection was established with.
  /// null — no active connection or the fingerprint is unknown.
  final String? appliedFingerprint;

  const VpnStatus({
    this.connectionState = VpnState.disconnected,
    this.error,
    this.connectedAt,
    this.activeSocksPort = 0,
    this.activeSocksUser = '',
    this.activeSocksPassword = '',
    this.appliedFingerprint,
  });

  bool get isConnected => connectionState == VpnState.connected;
  bool get isConnecting => connectionState == VpnState.connecting;
  bool get isDisconnecting => connectionState == VpnState.disconnecting;
  bool get isBlocked => connectionState == VpnState.blocked;
  bool get isError => connectionState == VpnState.error;
  bool get isBusy => isConnecting || isDisconnecting;

  /// The shown state has no session and none starting or stopping: off, or the last one failed. Not native's
  /// confirmation — a timed-out connect shows `error` before native stops; callers that need native to be off read
  /// `VpnNotifier.nativeIdle`.
  bool get isIdle => connectionState == VpnState.disconnected || connectionState == VpnState.error;

  /// Tunnel SOCKS for the app's own downloads; null — VPN not connected.
  TunnelSocks? get tunnelSocks =>
      isConnected && activeSocksPort > 0 ? TunnelSocks(activeSocksPort, activeSocksUser, activeSocksPassword) : null;

  /// The fingerprint; the connection state and its reason come only from [VpnSession.view].
  VpnStatus copyWith({String? appliedFingerprint}) {
    return VpnStatus(
      connectionState: connectionState,
      error: error,
      connectedAt: connectedAt,
      activeSocksPort: activeSocksPort,
      activeSocksUser: activeSocksUser,
      activeSocksPassword: activeSocksPassword,
      appliedFingerprint: appliedFingerprint ?? this.appliedFingerprint,
    );
  }
}

/// Tunnel SOCKS for own downloads (subscriptions, geo databases); null — VPN not connected.
/// [VpnNotifier] fills it rather than it watching [vpnProvider]: configProvider reads it, and
/// vpnProvider depends on configProvider through activeCoreProvider — a watch would close a cycle.
final tunnelSocksProvider = NotifierProvider<TunnelSocksNotifier, TunnelSocks?>(TunnelSocksNotifier.new);

class TunnelSocksNotifier extends Notifier<TunnelSocks?> {
  @override
  TunnelSocks? build() => null;

  /// Only a real change is written: the first call comes while vpnProvider is built inside a widget build, where
  /// notifying other providers isn't allowed.
  void set(TunnelSocks? socks) {
    final cur = state;
    if (cur?.port == socks?.port && cur?.user == socks?.user && cur?.password == socks?.password) return;
    state = socks;
  }
}

// Convenience selector for connection state
final vpnConnectionStateProvider = Provider<VpnState>((ref) {
  return ref.watch(vpnProvider).connectionState;
});

/// true — connection settings changed after connecting,
/// a reconnect is needed to apply them.
final pendingReconnectProvider = Provider<bool>(
  (ref) => settingsStale(
    ref.watch(vpnProvider),
    ref.watch(settingsProvider).maybeWhen(data: (d) => d, orElse: () => null),
    ref.watch(activeCoreProvider),
  ),
);

/// The session runs with other connection settings than [s] would give now.
bool settingsStale(VpnStatus vpn, AppSettings? s, ({CoreKind? kind})? core) {
  if (!vpn.isConnected || vpn.appliedFingerprint == null || s == null) return false;
  return connectionFingerprint(s, core: core?.kind) != vpn.appliedFingerprint;
}
