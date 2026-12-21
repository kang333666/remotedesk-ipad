import 'dart:ui';
import 'package:flutter/material.dart';

/// Safely pops ONLY [context]'s own active, current non-root route (`!route.isFirst`),
/// preventing async double-taps during a reverse route animation from ever popping
/// an underlying screen or emptying `MaterialApp`'s root `Navigator` into a black screen.
void safePopRoute<T extends Object?>(BuildContext context, [T? result]) {
  if (!context.mounted) return;
  final route = ModalRoute.of(context);
  if (route != null) {
    if (!route.isFirst && route.isCurrent && route.isActive) {
      Navigator.of(context).pop<T>(result);
    }
    return;
  }
  final nav = Navigator.maybeOf(context);
  if (nav != null && nav.canPop()) {
    nav.pop<T>(result);
  }
}

class GlacierColors {
  static const bgBase = Color(0xFF050A14);
  static const ink = Color(0xFFF4F8FC);
  static const sub = Color(0xC2D6E6F4);
  static const muted = Color(0xC0BFD4E6);
  static const accent = Color(0xFF5EEAD4);
  static const accentInk = Color(0xFF042420);
  static const warn = Color(0xFFFBBF24);
  static const danger = Color(0xFFF43F5E);
  static const glassBorder = Color(0x29FFFFFF);
}

class GlacierGlassCard extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  final double borderRadius;
  final Color? tint;
  final bool enableBlur;

  const GlacierGlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(18),
    this.borderRadius = 20,
    this.tint,
    this.enableBlur = false,
  });

  @override
  Widget build(BuildContext context) {
    final content = Container(
      padding: padding,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(borderRadius),
        border: Border.all(color: GlacierColors.glassBorder, width: 1),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: enableBlur
              ? [
                  tint ?? const Color(0x1EFFFFFF),
                  const Color(0x0CD2EBF8),
                  const Color(0x7008101C),
                ]
              : [
                  tint ?? const Color(0xCC0D1B2A),
                  const Color(0xBF0A1522),
                  const Color(0xDB060D17),
                ],
        ),
      ),
      child: child,
    );

    final inner = enableBlur
        ? ClipRRect(
            borderRadius: BorderRadius.circular(borderRadius),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
              child: content,
            ),
          )
        : content;

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(borderRadius),
        boxShadow: const [
          BoxShadow(
            color: Color(0x47000000),
            blurRadius: 24,
            offset: Offset(0, 10),
          ),
        ],
      ),
      child: inner,
    );
  }
}

class GlacierPill extends StatelessWidget {
  final String text;
  final IconData? icon;
  final bool active;
  final bool warning;
  final VoidCallback? onTap;

  const GlacierPill({
    super.key,
    required this.text,
    this.icon,
    this.active = false,
    this.warning = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final borderColor = warning
        ? const Color(0x73FBBF24)
        : active
            ? const Color(0x665EEAD4)
            : const Color(0x24FFFFFF);
    final bgColor = warning
        ? const Color(0x22FBBF24)
        : active
            ? const Color(0x222DD4BF)
            : const Color(0x14FFFFFF);
    final fgColor = warning
        ? const Color(0xFFFEF3C7)
        : active
            ? const Color(0xFFCCFBF1)
            : GlacierColors.sub;

    final pill = Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: borderColor),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 14, color: fgColor),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: fgColor,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );

    if (onTap == null) return pill;
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        splashColor: borderColor.withOpacity(0.28),
        highlightColor: borderColor.withOpacity(0.14),
        child: pill,
      ),
    );
  }
}

class GlacierScaffoldBackground extends StatelessWidget {
  final Widget child;

  const GlacierScaffoldBackground({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        RepaintBoundary(
          child: Image.asset(
            'assets/bg_glacier_silk.jpg',
            fit: BoxFit.cover,
            gaplessPlayback: true,
            errorBuilder: (_, __, ___) => const ColoredBox(color: GlacierColors.bgBase),
          ),
        ),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: const Alignment(-0.6, -0.7),
              radius: 1.2,
              colors: [
                GlacierColors.accent.withOpacity(0.12),
                const Color(0xAD040912),
              ],
            ),
          ),
        ),
        child,
      ],
    );
  }
}
