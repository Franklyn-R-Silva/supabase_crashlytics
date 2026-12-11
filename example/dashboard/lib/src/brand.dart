// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// The green of Supabase, which the color scheme grows from.
const brandGreen = Color(0xFF3ECF8E);

/// The frame that crashed, in the mark and on the connect page.
const crashAmber = Color(0xFFF2A541);

const _pine = Color(0xFF0F1F18);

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

/// The mark: three stack frames, the top one cracked. web/favicon.svg draws
/// the same shapes; change both together.
class BrandMark extends StatelessWidget {
  /// A [size] square mark.
  const BrandMark({super.key, this.size = 32});

  /// Its width and height.
  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: const CustomPaint(painter: _MarkPainter()),
  );
}

class _MarkPainter extends CustomPainter {
  const _MarkPainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 64);
    const r = Radius.circular(4);
    final amber = Paint()..color = crashAmber;
    canvas
      ..drawRRect(
        RRect.fromLTRBR(0, 0, 64, 64, const Radius.circular(14)),
        Paint()..color = _pine,
      )
      ..drawPath(
        Path()
          ..moveTo(18, 16)
          ..lineTo(31, 16)
          ..lineTo(28, 24)
          ..lineTo(18, 24)
          ..arcToPoint(const Offset(18, 16), radius: r),
        amber,
      )
      ..drawPath(
        Path()
          ..moveTo(34, 16)
          ..lineTo(46, 16)
          ..arcToPoint(const Offset(46, 24), radius: r)
          ..lineTo(31, 24)
          ..close(),
        amber,
      )
      ..drawRRect(
        RRect.fromLTRBR(14, 28, 50, 36, r),
        Paint()..color = brandGreen,
      )
      ..drawRRect(
        RRect.fromLTRBR(14, 40, 40, 48, r),
        Paint()..color = brandGreen.withValues(alpha: .5),
      );
  }

  @override
  bool shouldRepaint(_MarkPainter old) => false;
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
