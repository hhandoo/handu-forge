import 'package:design_system/design_system.dart';
import 'package:material_ui/material_ui.dart';

/// The product's name as shown to people (ADR-0055).
const String productName = 'handuFORGE';

/// The product logo (the shield), drawn from the app's own assets.
class BrandLogo extends StatelessWidget {
  const BrandLogo({super.key, this.size = 24});

  final double size;

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;
    // The smallest asset that is still sharp at this size and screen density.
    final px = size * dpr;
    final asset = px <= 64
        ? 'assets/brand/handuforge-64.png'
        : px <= 128
        ? 'assets/brand/handuforge-128.png'
        : 'assets/brand/handuforge-512.png';
    return Image.asset(
      asset,
      width: size,
      height: size,
      filterQuality: FilterQuality.medium,
      excludeFromSemantics: true,
      // A missing asset never breaks the frame around it.
      errorBuilder: (BuildContext context, Object error, StackTrace? stack) => SizedBox.square(dimension: size),
    );
  }
}

/// The product's name as a wordmark, in one colour.
class BrandWordmark extends StatelessWidget {
  const BrandWordmark({super.key, this.fontSize = HdsType.body, this.color});

  final double fontSize;

  /// Defaults to the title bar's text colour.
  final Color? color;

  @override
  Widget build(BuildContext context) => Text(
    productName,
    maxLines: 1,
    style: HdsFonts.sansStyle(size: fontSize, weight: FontWeight.w600, color: color ?? context.hds.chromeText, height: 1.1),
  );
}
