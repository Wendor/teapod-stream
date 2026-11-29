part of 'configs_screen.dart';

class _CfgHeaderStrip extends StatelessWidget {
  final TeapodTokens t;
  final int total;
  final bool isPinging;
  final VoidCallback? onPing;

  const _CfgHeaderStrip({required this.t, required this.total, required this.isPinging, this.onPing});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: t.line)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // The caption gives way: the 48 dp ping target and the total keep their width on a narrow screen.
          Flexible(
            child: Text(
              'teapod.stream // configs',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTheme.mono(size: 10, color: t.textMuted, letterSpacing: 1),
            ),
          ),
          const SizedBox(width: 12),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isPinging)
                SizedBox(width: 12, height: 12, child: CircularProgressIndicator(color: t.accent, strokeWidth: 1.2))
              else if (onPing != null)
                TapTarget(
                  onTap: onPing,
                  child: Text(
                    context.l10n.configsPingAll,
                    style: AppTheme.mono(size: 10, color: t.accent, letterSpacing: 1),
                  ),
                ),
              const SizedBox(width: 12),
              Text(
                context.l10n.configsCount(total),
                style: AppTheme.mono(size: 10, color: t.textMuted, letterSpacing: 1),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

// ── Title panel ───────────────────────────────────────────────────

class _CfgTitlePanel extends StatelessWidget {
  final TeapodTokens t;
  final VoidCallback onAdd;
  final VoidCallback? onRefreshAll;
  final bool isRefreshing;
  final VoidCallback onSettings;
  final VoidCallback onSubSettings;
  final VoidCallback? onExport;

  const _CfgTitlePanel({
    required this.t,
    required this.onAdd,
    this.onRefreshAll,
    this.isRefreshing = false,
    required this.onSettings,
    required this.onSubSettings,
    this.onExport,
  });

  /// Below this width the five buttons leave the title too little room: they go under the subtitle.
  static const _buttonsBelowWidth = 400.0;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final subtitle = Text(
          context.l10n.configsSubtitle,
          style: AppTheme.mono(size: 11, color: t.textDim, letterSpacing: 0.5),
        );
        final buttons = _buttons(context);
        final below = constraints.maxWidth < _buttonsBelowWidth;
        return HeroPanel(
          t: t,
          tagline: context.l10n.configsTagline,
          title: context.l10n.configsTitle,
          subtitle: below
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [subtitle, const SizedBox(height: 8), buttons],
                )
              : subtitle,
          trailing: below ? null : buttons,
        );
      },
    );
  }

  Widget _buttons(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _IconBtn(
        t: t,
        icon: Icons.tune_rounded,
        accent: false,
        label: context.l10n.configsDisplaySettings,
        onTap: onSettings,
      ),
      _IconBtn(
        t: t,
        icon: Icons.schedule_rounded,
        accent: false,
        label: context.l10n.configsSubSettings,
        onTap: onSubSettings,
      ),
      _IconBtn(t: t, icon: Icons.ios_share_rounded, accent: false, label: context.l10n.configsExport, onTap: onExport),
      if (isRefreshing)
        SizedBox(
          width: kMinInteractiveDimension,
          height: kMinInteractiveDimension,
          child: Center(
            child: SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(color: t.textDim, strokeWidth: 1.2),
            ),
          ),
        )
      else
        _IconBtn(
          t: t,
          icon: Icons.refresh_rounded,
          accent: false,
          label: context.l10n.configsRefreshSubs,
          onTap: onRefreshAll,
        ),
      _IconBtn(t: t, icon: Icons.add_rounded, accent: true, label: context.l10n.configsAdd, onTap: onAdd),
    ],
  );
}

class _IconBtn extends StatelessWidget {
  final TeapodTokens t;
  final IconData icon;
  final bool accent;
  final String label;
  final VoidCallback? onTap;

  const _IconBtn({required this.t, required this.icon, required this.accent, required this.label, this.onTap});

  @override
  Widget build(BuildContext context) {
    return TapTarget(
      label: label,
      onTap: onTap,
      child: Container(
        width: 36,
        height: 36,
        decoration: BoxDecoration(
          color: accent ? t.accent : Colors.transparent,
          border: Border.all(color: accent ? t.accent : t.line),
        ),
        child: Icon(
          icon,
          size: 15,
          color: accent
              ? t.bg
              : onTap != null
              ? t.textDim
              : t.textMuted,
        ),
      ),
    );
  }
}

// ── [local] group ─────────────────────────────────────────────────
