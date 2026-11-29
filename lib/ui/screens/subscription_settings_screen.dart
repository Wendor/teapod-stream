// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import '../../core/models/app_message.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../core/models/app_settings.dart';
import '../../core/models/setting_field.dart';
import '../../providers/profile_provider.dart';
import '../../providers/settings_provider.dart';
import '../theme/app_colors.dart';
import '../theme/app_theme.dart';
import '../widgets/breadcrumb_bar.dart';
import '../widgets/hero_panel.dart';
import '../widgets/settings_shared.dart';
import '../../l10n/l10n.dart';

/// Subscription settings: scheduled auto-refresh, HWID, User-Agent.
class SubscriptionSettingsScreen extends ConsumerStatefulWidget {
  /// Opened from Settings and from the Configs tab — breadcrumb parent.
  final String breadcrumbParent;

  const SubscriptionSettingsScreen({super.key, required this.breadcrumbParent});

  @override
  ConsumerState<SubscriptionSettingsScreen> createState() => _SubscriptionSettingsScreenState();
}

class _SubscriptionSettingsScreenState extends ConsumerState<SubscriptionSettingsScreen> {
  TextEditingController? _uaCtrl;

  void _ensureControllers(AppSettings s) {
    _uaCtrl ??= TextEditingController(text: s.subUserAgent);
  }

  @override
  void dispose() {
    _uaCtrl?.dispose();
    super.dispose();
  }

  /// Read in [initState]: the User-Agent field commits its last edit while the screen is being disposed.
  late final ProviderContainer _container;

  @override
  void initState() {
    super.initState();
    _container = ProviderScope.containerOf(context, listen: false);
  }

  void _set<T>(SettingField<T> field, T value) => _container.read(settingsProvider.notifier).set(field, value);

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).extension<TeapodTokens>()!;
    final settingsAsync = ref.watch(settingsProvider);
    final profileState = ref.watch(profileProvider).maybeWhen(data: (d) => d, orElse: () => null);
    final locked = profileState?.isReadonly ?? false;

    return Scaffold(
      body: SafeArea(
        child: settingsAsync.when(
          loading: () => Center(child: CircularProgressIndicator(color: t.accent, strokeWidth: 1.5)),
          error: (e, _) => Center(
            child: Text(
              context.l10n.commonErrorWith(ReasonException.ofError(e).localize(context.l10n)),
              style: AppTheme.mono(size: 12, color: t.danger),
            ),
          ),
          data: (s) {
            _ensureControllers(s);
            return Column(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: t.line)),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      // The address line gives way: the refresh status stays on one line, interval included.
                      Flexible(
                        child: Text(
                          'teapod.stream // subs',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTheme.mono(size: 10, color: t.textMuted, letterSpacing: 1),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Text(
                        s.subAutoRefresh
                            ? context.l10n.settingsSubAutoRefreshOn(s.subAutoRefreshHours)
                            : context.l10n.settingsSubAutoRefreshOff,
                        style: AppTheme.mono(size: 10, color: t.textMuted, letterSpacing: 1),
                      ),
                    ],
                  ),
                ),
                BreadcrumbBar(t: t, parent: widget.breadcrumbParent, current: context.l10n.settingsSubscriptions),
                HeroPanel(t: t, tagline: context.l10n.subsTagline, title: context.l10n.subsTitle),
                Expanded(
                  child: ListView(
                    padding: EdgeInsets.zero,
                    children: [
                      SetSectionHeader(t: t, label: context.l10n.subsSectionRefresh),
                      SetRowToggle(
                        t: t,
                        title: context.l10n.subsAutoRefresh,
                        hint: context.l10n.subsAutoRefreshHint,
                        value: s.subAutoRefresh,
                        locked: locked,
                        onChange: (v) => _set(SettingFields.subAutoRefresh, v),
                      ),
                      if (s.subAutoRefresh)
                        SetInlineField(
                          t: t,
                          label: context.l10n.subsInterval,
                          locked: locked,
                          child: SetSegSquare(
                            t: t,
                            value: s.subAutoRefreshHours.toString(),
                            opts: [
                              for (final h in const [1, 3, 6, 12, 24]) ('$h', context.l10n.unitHours(h)),
                            ],
                            locked: locked,
                            onChanged: (v) => _set(SettingFields.subAutoRefreshHours, int.parse(v)),
                          ),
                        ),
                      SetSectionHeader(t: t, label: context.l10n.subsSectionIdentity),
                      SetRowToggle(
                        t: t,
                        title: context.l10n.subsHwid,
                        hint: context.l10n.subsHwidHint,
                        value: s.hwidEnabled,
                        locked: locked,
                        onChange: (v) => _set(SettingFields.hwidEnabled, v),
                      ),
                      SetInlineField(
                        t: t,
                        label: 'User-Agent',
                        locked: locked,
                        child: SetCredField(
                          t: t,
                          controller: _uaCtrl!,
                          enabled: !locked,
                          hint: context.l10n.commonDefaultLower,
                          width: 200,
                          fontSize: 13,
                          textAlign: TextAlign.start,
                          onCommit: (v) => _set(SettingFields.subUserAgent, v),
                        ),
                      ),
                      const SizedBox(height: 24),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
