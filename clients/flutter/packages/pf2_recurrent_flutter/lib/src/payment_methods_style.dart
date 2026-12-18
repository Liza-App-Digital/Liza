// ignore: deprecated_member_use
import 'package:flutter/material.dart';

// The Prodamus component palette is scoped to the payment methods UI.
ThemeData paymentMethodsTheme(ThemeData host) {
  final dark = host.brightness == Brightness.dark;
  final colors = host.colorScheme.copyWith(
    surface: dark ? const Color(0xff2b2b2b) : Colors.white,
    onSurface: dark ? const Color(0xfff0edf7) : const Color(0xff0c111d),
    onSurfaceVariant: dark ? const Color(0xffd4d4dc) : const Color(0xff475467),
    surfaceContainerHigh:
        dark ? const Color(0xff35353a) : const Color(0xfff2f4f7),
    outlineVariant: dark ? const Color(0xff4d4d54) : const Color(0xffd0d5dd),
    primary: dark ? const Color(0xffc4aaff) : const Color(0xff5720b7),
    onPrimary: dark ? const Color(0xff191b1f) : Colors.white,
    primaryContainer: dark ? const Color(0xff36363d) : const Color(0xffece9fe),
    onPrimaryContainer:
        dark ? const Color(0xffc4aaff) : const Color(0xff5720b7),
    error: dark ? const Color(0xfff97066) : const Color(0xffb42318),
    onError: dark ? const Color(0xff191b1f) : Colors.white,
  );
  final text = host.textTheme.apply(
    fontFamily: 'Pf2Montserrat',
    package: 'pf2_recurrent_flutter',
    bodyColor: colors.onSurface,
    displayColor: colors.onSurface,
  );
  final controlShape =
      RoundedRectangleBorder(borderRadius: BorderRadius.circular(8));
  return host.copyWith(
    colorScheme: colors,
    textTheme: text,
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: colors.primary,
        foregroundColor: colors.onPrimary,
        shape: controlShape,
        minimumSize: const Size(0, 48),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        textStyle: text.labelLarge?.copyWith(fontWeight: FontWeight.w600),
      ),
    ),
    dialogTheme: host.dialogTheme.copyWith(
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      titleTextStyle: text.titleLarge?.copyWith(fontWeight: FontWeight.w700),
      contentTextStyle:
          text.bodyMedium?.copyWith(color: colors.onSurfaceVariant),
    ),
    listTileTheme: const ListTileThemeData(),
  );
}

class PaymentMethodTitle extends StatelessWidget {
  const PaymentMethodTitle(this.title,
      {super.key, this.defaultLabel, this.style});

  final String title;
  final String? defaultLabel;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) {
    final heading = Text(title, style: style);
    final badge = defaultLabel;
    if (badge == null) return heading;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        heading,
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.primaryContainer,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            child: Text(badge,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colors.onPrimaryContainer,
                  fontWeight: FontWeight.w600,
                )),
          ),
        )
      ],
    );
  }
}

class PaymentMethodMark extends StatelessWidget {
  const PaymentMethodMark({
    super.key,
    required this.icon,
    this.bankMemberId,
    this.logoUrl,
    this.size = 40,
    this.accent = true,
  });

  final IconData icon;
  final String? bankMemberId;
  final Uri? logoUrl;
  final double size;
  final bool accent;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final iconMark = ColoredBox(
      color: accent ? colors.primaryContainer : colors.surfaceContainerHigh,
      child: Icon(
        icon,
        size: size / 2,
        color: accent ? colors.onPrimaryContainer : colors.onSurfaceVariant,
      ),
    );
    final remote = logoUrl;
    final fallback = remote == null
        ? iconMark
        : Image.network(remote.toString(),
            fit: BoxFit.contain, errorBuilder: (_, __, ___) => iconMark);
    final memberId = bankMemberId;
    final hasAssetPath =
        memberId != null && RegExp(r'^[0-9]{12}$').hasMatch(memberId);
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox.square(
        dimension: size,
        child: hasAssetPath
            ? Image.asset(
                'assets/banks/$memberId.webp',
                package: 'pf2_recurrent_flutter',
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => fallback,
              )
            : fallback,
      ),
    );
  }
}
