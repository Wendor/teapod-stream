# Security

**Threat model.** A malicious app on the same device wants to learn that a VPN is on, find the server, or learn the
real IP; a link or a subscription tries to change security-relevant settings. A rooted device is out of scope.
Vulnerabilities are reported privately (GitHub security advisories), not in issues: [SECURITY.md](../SECURITY.md)
says how, and what counts.

## Protections

| Threat | Protection |
|---|---|
| An excluded app binds a socket to `tun0` (`SO_BINDTODEVICE`) and learns the VPN and the server's IP | per-flow owner check in tun2socks / TUN admission (`TunOwnerPolicy`): UID `-1` is blocked in `onlySelected` and in `allExcept` with exclusions, unless "tethering through VPN" is on, and so is a flow whose owner lookup throws ([android_native](components/android_native.md#split-tunneling-and-owner-validation)); the cache is keyed by the full 5-tuple |
| Local SOCKS used by other apps | in TUN mode credentials are always set (random, or generated when the manual ones are empty); the Rust probe inbound uses a one-time password |
| `PrefixTcpProxy` reachable by others | loopback only, own UID only |
| State broadcast reveals the VPN | `STATE_CHANGED` is sent only with the automation option (off by default), without the port |
| An app turns the VPN off through `VpnCommandReceiver` | commands are ignored unless automation is on |
| Deep link `?url=` makes the app fetch an attacker URL from the real IP | https only (redirects too), at most 1 MB, downloaded after a dialog showing the host, through the tunnel when connected; when the tunnel fails it is retried directly, from the real IP (a rejected certificate is not retried) |
| An imported profile opens a noauth proxy, redirects probes or swaps the geodata source | security fields and geodata URLs stay local; export strips credentials and the custom probe URL ([profiles](components/profiles.md)) |
| An imported or refreshed profile or bundle changes traffic settings or adds subscriptions unnoticed | the changed kill switch, DNS, split tunneling, routing, tethering, IPv6, log level and the added subscription hosts are shown before applying ([profiles](components/profiles.md)) |
| A managed config adds sections a client doesn't need (`api` / `metrics` expose outbounds over gRPC / pprof, `reverse` turns the client into a reverse-proxy bridge) | `mergeWithRaw` keeps only an allowlist of top-level sections and removes `reverse` from outbound settings ([xray](components/xray_config_builder.md#mergewithraw--managed-subscriptions)) |
| Apps' DNS queries leave outside the tunnel | the TUN's DNS address is the only resolver apps get; tun2socks hands port 53 to the core (xray `dns-out`, sing-box `hijack-dns`), which resolves with the configured server through the tunnel ([xray](components/xray_config_builder.md#dns), [sing-box](components/singbox_config_builder.md)); a server-made xray config keeps the server's DNS |
| Traffic leaks during reconnect | TUN is kept as a sink during reconnects and hot switches; kill switch keeps it after a failure |
| QUIC leaking when blocked | answered locally with ICMP in tun2socks, never routed `direct` |
| A leaked or weak signing key lets someone ship an "update" | releases are signed with a dedicated RSA-4096 release key through v3 key rotation from the original debug key (the lineage in `.github/signing/`), CI checks both certificates before publishing ([CI](components/ci.md#signing)) |
| The stored core config (server credentials) is read from `filesDir` | `QuickConnectStore` encrypts the config, its parameters and the tile name with AES-256-GCM under a non-exportable Android Keystore key (`KeystoreCipher`), the file name as associated data; a file that doesn't decrypt (a lost key, a swapped file, a damaged marker) reads as nothing saved and is removed, while any other Keystore error keeps it; a plain file of an older version (UTF-8 text, valid JSON for the config and its params) is stored encrypted on its first read ([android_native](components/android_native.md)) |
| Backups / device transfer copy secrets | `allowBackup=false`, `dataExtractionRules` exclude everything |
| Browsing history on disk | core access logs only at `debug`; sing-box `info` mapped to `warn` |
| A shared log reveals servers or credentials | "share" on the logs screen sends a masked copy (`ShareService.shareLog`, `maskLog` in `log_service.dart`): hosts, UUIDs, passwords and share links of saved configs, subscription URLs and hosts, SOCKS credentials, any UUID, `user=`/`pass=`-like values and public IPv4/IPv6 become `<hidden>` / `<uuid>` / `<ip>`; loopback, private and link-local addresses stay. One copy, `teapod_log.txt` in the cache dir, overwritten on every export. The prefix-proxy line doesn't name the server |
| Subscription providers match one device across services by HWID | `X-Hwid` is derived per subscription host (HMAC-SHA256 under ANDROID_ID); only subscriptions added before that keep the raw id ([services](components/services.md#hwid)) |
| An on-path attacker impersonates an SSH server | an SSH config without pinned host keys (`hk=` in the link) is refused with a reason (`VpnConfig.validate`): the client would accept any server key; a quick start (boot, the tile) refuses such a config saved by an older version (`QuickConnectStore.quickStart`) |
| Self-signed subscription servers | explicit user confirmation showing the SHA-256 fingerprint; the retry trusts only the certificate shown, only for the subscription host (TOFU pin) |
| A corrupted or swapped geoip/geosite download changes routing | each file is checked against the `.sha256sum` its source publishes; a source without sums (custom URL) is checked against the SHA-256 the user trusted for it, shown before the first install and again whenever the files change; a mismatch or an untrusted file keeps both old files ([geo](components/geo_provider.md)) |
| A hashing bug weakens the certificate pin, the HWID or the geodata check | SHA-256 and HMAC-SHA256 live in one file, `lib/core/crypto/sha256.dart` (no dependency), tested against the FIPS 180-4 and RFC 4231 vectors (including a key longer than the block) |
| A third-party action's moved tag runs in CI with the release signing secrets | every `uses:` in `.github/` names a commit SHA with its release tag in a comment, and no action used there nests another one by tag (Flutter is installed by the local `.github/actions/flutter` from the release archive, checked by its published SHA-256); the monthly update check reports newer releases, bumped by hand ([CI](components/ci.md)) |

## Accepted risks

- **Loopback SOCKS fingerprint.** A password-protected SOCKS on localhost answers `05 FF`: a scanner sees "a proxy
  on loopback" (random port and credentials per session). Kept by decision: besides tun2socks (xray Go, sing-box) it
  carries the app's own requests through the tunnel (`TunnelSocks`: subscriptions, geodata, updates, bundles, the IP
  lookup — the app is excluded from TUN, so these go through SOCKS; subscriptions, geodata and bundles retry directly
  when the tunnel fails, update checks and the IP lookup don't) and the default heartbeat probe, for every core
  (xray-rust reads TUN itself and keeps it only for those). An in-process path for TUN alone (xray's `core.Dial`,
  sing-box's own TUN inbound) would leave the listener in place, so it wouldn't change what a scanner sees.
- **Direct pings.** Pinging configs (ICMP + TCP) goes outside the tunnel (the app is excluded from it), so the network
  sees the server list. With the VPN down that is the accepted cost of pinging; while it is up (connecting, connected,
  the kill switch holding traffic, or a state native hasn't reported yet) `PingNotifier` starts no ping unless the user
  turned on *Ping servers while connected* (`pingWhileConnected`, off by default) — the configs screen's ping button
  then says why. The check is made once, when a batch starts: if the VPN comes up meanwhile the accepted batch still
  runs, including probes native has queued (eight run at a time), so on a long list some leave after the VPN is up.
  Pinging through the tunnel would measure the path from the current server to each one, not the latency a server
  is picked by, and would mix with the direct results the subscription's auto mode compares.

## Data classification and storage

| Data | Storage | Class |
|---|---|---|
| Configs (`password`, `uuid`, keys, `rawUri`), subscription URLs, profiles, pinned configs, active ids | flutter_secure_storage via `StorageSecureService` (AES-GCM, key wrapped by a Keystore RSA key): `vpn_configs_v2`, `subscriptions_v2`, `profiles_v1`, `pinned_refs_v1`, `active_*_v2` | SECRET |
| SOCKS user / password | in the profile's settings (encrypted); `socks_user_v2`, `socks_password_v2` (encrypted) only read by the settings migration | SENSITIVE |
| HWID cache | `cached_device_id`, `cached_device_info` (encrypted) | SENSITIVE |
| Settings (ports, DNS, split tunneling, kill switch, …) | in the active profile (`profiles_v1`, encrypted); `auto_start_on_boot` and `automation_enabled` mirrored to SharedPreferences for native code; the per-key SharedPreferences of before are only read by the migration | PUBLIC |
| Geodata pins (custom source URL → the SHA-256 the user trusted) | SharedPreferences `geo_pins` (app-private: whoever can write it can write the geodata files in `filesDir` too) | PUBLIC |
| Core config | `filesDir/xray_config.json` through `QuickConnectStore`, encrypted (Keystore AES-GCM); carries the session's SOCKS login, the only place a quick start reads it from (a manual login is also kept in the profile settings) | SECRET, process-private |
| Quick-reconnect parameters | `filesDir/last_connection_meta.json` (no SOCKS credentials), `tile_config_name.txt` (the config name the tile shows) — both encrypted like the config — and `user_disconnected.flag`, all through `QuickConnectStore` | SENSITIVE, process-private |
| Logs | `filesDir/vpn_log.txt` (+ `.prev`) | SENSITIVE: core warnings and errors carry server and destination addresses, `debug` adds access lines; masked on export |
| Exported log | `cacheDir/teapod_log.txt` | masked, overwritten by the next export |

flutter_secure_storage moves data written by its v9 (EncryptedSharedPreferences) to its own cipher key by key on
first access, and sets its "migrated" flag only after the last key, so an interrupted move resumes on the next launch.
`StorageSecureService.androidOptions` (shared by every instance) sets `resetOnError: false` (the plugin's default
deletes the key on a read error, all keys on a `readAll` error) and leaves `migrateWithBackup` off (that path never
migrates v9 data and reads a v9-only store as empty). A move that fails midway makes the plugin read the old store for
that launch, where the keys already moved read as missing: a write then would land in the old store and replace the
moved value when the move resumes. Guard: native's `secureStorageMigrationPending` (`SecureStorageMigration.kt`: the
flag unset, and both a moved entry — the plugin's prefix in clear — and one with v9's encrypted name left in the
plugin's file; v9 entries alone are not pending: nothing moved reads as missing, and when the plugin can't open v9 at
all it serves its own store and never moves them; a move still unfinished after 3 launches (activities, not processes) in a row is reported as not
pending, so a move that never finishes doesn't block the app forever) — while it is true `ProfileNotifier`
doesn't write a default profile over missing ones but fails the load with `storageMigrationPending` ("restart the
app"); the subscription auto-refresh at startup and on resume (`ConfigNotifier.refreshStaleIfDue`) skips that
launch, as it could save a config list read short; the user's own edits of configs and subscriptions still go through.
Accepted risk: the plugin persists each moved key
with `apply()` to two files, so a process killed in those milliseconds of the first launch can lose a key (only the
plugin can fix that).

## Rules for contributors

- No server URIs, subscription links, keys or unmasked logs in code, tests, issues or PRs.
- Anything that sends traffic outside the tunnel, opens a listener, adds an exported component or a broadcast, or
  changes what is stored where needs a line in this page and a maintainer's explicit approval.
