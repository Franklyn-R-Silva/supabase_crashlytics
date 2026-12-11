// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// The green of Supabase, which the color scheme grows from.
const brandGreen = Color(0xFF3ECF8E);

/// The frame that crashed, highlighted on the connect page.
const crashAmber = Color(0xFFF2A541);

/// The bundled monospace face: on the web `'monospace'` is not a font
/// Flutter can find, so traces and SQL would come out proportional.
const monoFont = 'IBM Plex Mono';

/// The light or dark theme of the dashboard.
ThemeData dashboardTheme(Brightness brightness) {
  final scheme = ColorScheme.fromSeed(
    seedColor: brandGreen,
    brightness: brightness,
  );
  const radius = BorderRadius.all(Radius.circular(10));
  final button = ButtonStyle(
    minimumSize: const WidgetStatePropertyAll(Size(64, 48)),
    shape: const WidgetStatePropertyAll(
      RoundedRectangleBorder(borderRadius: radius),
    ),
  );
  return ThemeData(
    colorScheme: scheme,
    inputDecorationTheme: const InputDecorationTheme(
      border: OutlineInputBorder(borderRadius: radius),
      helperMaxLines: 3,
      errorMaxLines: 3,
    ),
    filledButtonTheme: FilledButtonThemeData(style: button),
    outlinedButtonTheme: OutlinedButtonThemeData(style: button),
    cardTheme: CardThemeData(
      elevation: 0,
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.all(Radius.circular(16)),
        side: BorderSide(color: scheme.outlineVariant),
      ),
    ),
  );
}

/// The mark: three stack frames, the top one cracked. The PNG is rendered
/// from web/favicon.svg, the one place the mark is drawn.
class BrandMark extends StatelessWidget {
  /// A [size] square mark.
  const BrandMark({super.key, this.size = 32});

  /// Its width and height.
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    'web/icons/Icon-192.png',
    width: size,
    height: size,
    filterQuality: FilterQuality.medium,
    // Next to the product's name, or decoration: nothing to read out.
    excludeFromSemantics: true,
  );
}

/// The mark and the package name, at the top of the pages before the
/// dashboard.
class BrandHeader extends StatelessWidget {
  /// The header.
  const BrandHeader({super.key});

  @override
  Widget build(BuildContext context) => Row(
    children: [
      const BrandMark(size: 36),
      const SizedBox(width: 12),
      Text(
        'supabase_crashlytics',
        style: Theme.of(context).textTheme.titleMedium?.copyWith(
          fontFamily: monoFont,
          fontWeight: FontWeight.w600,
        ),
      ),
    ],
  );
}
