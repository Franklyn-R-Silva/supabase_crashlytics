// Renders the dashboard screenshots and GIF frames used by the README, from
// the real pages on believable demo data. Kept out of test/ so that CI's
// `flutter test` does not run it: it is slow and writes files.
//
// Run from example/dashboard:
//
//   flutter test tool/capture_media_test.dart
//
// then assemble them from the repository root with
// `python3 tool/build_media.py`. Frames land in
// ../../screenshots/frames/<scene>/, one PNG per frame, at 2x.
import 'dart:io';
import 'dart:ui' as ui;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics_dashboard/main.dart';
import 'package:supabase_crashlytics_dashboard/src/brand.dart';
import 'package:supabase_crashlytics_dashboard/src/crashes.dart';
import 'package:supabase_crashlytics_dashboard/src/overview.dart';

import '../test/fake_backend.dart';

const _pixelRatio = 2.0;
const _window = Size(1280, 800);
final _framesRoot = Directory('../../screenshots/frames');

void main() {
  setUpAll(_loadFonts);

  testWidgets('tour: overview, issues, an issue', (tester) async {
    final recorder = await _Recorder.start(tester, 'tour');
    await recorder.pumpApp();
    await recorder.hold(const Duration(milliseconds: 1400), fps: 5);
    await recorder.animate(
      _scrollPosition(find.byType(OverviewPage)),
      to: 260,
      duration: const Duration(milliseconds: 700),
    );
    await recorder.hold(const Duration(milliseconds: 800), fps: 5);

    await tester.tap(_rail('Crashes'));
    await recorder.hold(const Duration(milliseconds: 300));
    await recorder.hold(const Duration(milliseconds: 1000), fps: 5);

    await tester.tap(find.text(_topIssueTitle));
    await recorder.hold(const Duration(milliseconds: 600));
    await recorder.hold(const Duration(milliseconds: 600), fps: 5);
    await recorder.animate(
      _scrollPosition(find.byType(IssuePage)),
      to: _offsetOf(find.byType(CrashDetail)) - 16,
      duration: const Duration(milliseconds: 1000),
    );
    await recorder.hold(const Duration(milliseconds: 600), fps: 5);
    await recorder.finish();
  });

  testWidgets('stills', (tester) async {
    Future<_Recorder> open(String name, [Size window = _window]) async {
      final recorder = await _Recorder.start(tester, name, window);
      await recorder.pumpApp();
      return recorder;
    }

    // Taller, so the crash-free chart fits whole.
    final overview = await open('still_overview', const Size(1280, 930));
    await overview.shot();
    await overview.finish();

    final issue = await open('still_issue');
    await tester.tap(_rail('Crashes'));
    await issue.pumpFor(const Duration(milliseconds: 600));
    await tester.tap(find.text(_topIssueTitle));
    await issue.pumpFor(const Duration(milliseconds: 1200));
    // From the breakdowns down to the trace, keys and logs.
    _scrollPosition(
      find.byType(IssuePage),
    ).jumpTo(_offsetOf(find.text('App versions')) - 32);
    await issue.pumpFor(const Duration(milliseconds: 200));
    await issue.shot();
    await issue.finish();

    final performance = await open('still_performance');
    await tester.tap(_rail('Performance'));
    await performance.pumpFor(const Duration(milliseconds: 600));
    await tester.tap(find.text(_slowTrace));
    await performance.pumpFor(const Duration(milliseconds: 1200));
    await performance.shot();
    await performance.finish();
  });
}

Finder _rail(String label) => find.descendant(
  of: find.byType(NavigationRail),
  matching: find.text(label),
);

ScrollPosition _scrollPosition(Finder within) => find
    .descendant(of: within, matching: find.byType(Scrollable))
    .evaluate()
    .map((element) => (element as StatefulElement).state as ScrollableState)
    .firstWhere((state) => state.position.axis == Axis.vertical)
    .position;

/// How far the list must scroll to bring [target] to its top.
double _offsetOf(Finder target) {
  final box = target.evaluate().single.renderObject!;
  return RenderAbstractViewport.of(box).getOffsetToReveal(box, 0).offset;
}

class _Recorder {
  _Recorder._(this.tester, this.directory);

  static Future<_Recorder> start(
    WidgetTester tester,
    String name, [
    Size window = _window,
  ]) async {
    tester.view
      ..physicalSize = window * _pixelRatio
      ..devicePixelRatio = _pixelRatio;
    // flutter_test draws shadows as thin black outlines; draw them for real.
    debugDisableShadows = false;
    addTearDown(tester.view.reset);
    final directory = Directory('${_framesRoot.path}/$name');
    await tester.runAsync(() async {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
      directory.createSync(recursive: true);
    });
    return _Recorder._(tester, directory);
  }

  final WidgetTester tester;
  final Directory directory;
  final GlobalKey _boundary = GlobalKey();
  final List<int> _durations = <int>[];
  int _frame = 0;

  /// The app, signed in as an admin of a project full of demo data, on the
  /// last 30 days.
  Future<void> pumpApp() async {
    // A kept connection opens the app signed in. This file is a test that
    // lives outside test/, which the analyzer cannot tell.
    // ignore: invalid_use_of_visible_for_testing_member
    SharedPreferences.setMockInitialValues({
      'supabase_crashlytics_dashboard.url': 'https://demo.supabase.co',
      'supabase_crashlytics_dashboard.anon_key': 'demo',
    });
    final backend = FakeBackend(userId: 'u-1')..answers.addAll(_demo());
    await tester.pumpWidget(
      RepaintBoundary(
        key: _boundary,
        child: DashboardApp(connect: (_) async => backend),
      ),
    );
    await pumpFor(const Duration(milliseconds: 300));
    // Images (the brand mark) decode outside the test's fake clock.
    await tester.runAsync(() async {
      for (final element in find.byType(Image).evaluate()) {
        await precacheImage((element.widget as Image).image, element);
      }
    });
    await tester.tap(find.text('Last 7 days'));
    await pumpFor(const Duration(milliseconds: 400));
    await tester.tap(find.text('Last 30 days').last);
    await pumpFor(const Duration(milliseconds: 600));
  }

  Future<void> pumpFor(Duration duration) async {
    const step = Duration(milliseconds: 50);
    for (var elapsed = Duration.zero; elapsed < duration; elapsed += step) {
      await tester.pump(step);
    }
  }

  Future<void> hold(Duration duration, {int fps = 15}) async {
    final frames = duration.inMilliseconds * fps ~/ 1000;
    for (var f = 0; f < frames; f++) {
      await tester.pump(Duration(milliseconds: 1000 ~/ fps));
      await shot(ms: 1000 ~/ fps);
    }
  }

  Future<void> animate(
    ScrollPosition position, {
    required double to,
    required Duration duration,
    int fps = 15,
  }) async {
    final from = position.pixels;
    final frames = duration.inMilliseconds * fps ~/ 1000;
    for (var f = 1; f <= frames; f++) {
      final target =
          from + (to - from) * Curves.easeInOutCubic.transform(f / frames);
      position.jumpTo(
        target.clamp(position.minScrollExtent, position.maxScrollExtent),
      );
      await tester.pump(Duration(milliseconds: 1000 ~/ fps));
      await shot(ms: 1000 ~/ fps);
    }
  }

  /// Captures one frame, shown for [ms] milliseconds in the GIF.
  Future<void> shot({int ms = 100}) async {
    _durations.add(ms);
    final boundary =
        _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final name =
        '${directory.path}/${(_frame++).toString().padLeft(4, '0')}.png';
    await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: _pixelRatio);
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      image.dispose();
      File(name).writeAsBytesSync(bytes!.buffer.asUint8List());
    });
  }

  Future<void> finish() async {
    // build_media.py takes a scene without this file for a capture that
    // stopped partway.
    await tester.runAsync(() async {
      File(
        '${directory.path}/durations.txt',
      ).writeAsStringSync(_durations.join(' '));
    });
    await tester.pumpWidget(const SizedBox());
    debugDisableShadows = true;
  }
}

Future<void> _loadFonts() async {
  final fonts = '${_flutterRoot()}/bin/cache/artifacts/material_fonts';
  Future<ByteData> bytes(String path) async =>
      ByteData.sublistView(await File(path).readAsBytes());

  final roboto = FontLoader('Roboto');
  // The SDK's file names, case included: Linux file systems tell them apart.
  for (final weight in ['Light', 'Regular', 'Medium', 'Bold']) {
    roboto.addFont(bytes('$fonts/Roboto-$weight.ttf'));
  }
  await roboto.load();
  await (FontLoader(
    'MaterialIcons',
  )..addFont(bytes('$fonts/MaterialIcons-Regular.otf'))).load();

  // The dashboard's own monospace face (traces, SQL, the package name); a
  // family left unloaded would draw every letter as a box.
  await (FontLoader(monoFont)
        ..addFont(bytes('fonts/IBMPlexMono-Regular.ttf'))
        ..addFont(bytes('fonts/IBMPlexMono-SemiBold.ttf')))
      .load();
}

String _flutterRoot() {
  final fromEnv = Platform.environment['FLUTTER_ROOT'];
  if (fromEnv != null && Directory(fromEnv).existsSync()) return fromEnv;
  // .../bin/cache/artifacts/engine/<platform>/flutter_tester
  var dir = File(Platform.resolvedExecutable).parent;
  for (var i = 0; i < 5; i++) {
    dir = dir.parent;
  }
  return dir.path;
}

// Demo data: a shop app over 30 days in which release 1.5.0 broke checkout
// and 1.5.1 mostly fixed it. Fixed numbers, so a re-render only changes what
// the UI changed.

const _topIssueTitle = 'checkout_page.dart - CheckoutPage._submitOrder';
const _slowTrace = 'POST api.shop.dev/v2/orders';

final _days = [
  for (var i = 0; i < 30; i++)
    DateTime.utc(2026, 11, 12 + i).toIso8601String().substring(0, 10),
];

// 1.5.0 shipped on day 14, 1.5.1 on day 18.
const _crashes = [
  9, 11, 8, 12, 7, 6, 10, 12, 9, 11, 13, 8, 7, 10, //
  34, 47, 52, 41, //
  26, 18, 15, 13, 14, 12, 16, 11, 13, 12, 10, 9,
];

const _noise = [
  41, -63, 18, 77, -12, -48, 25, 60, -30, 9, -71, 44, 13, -22, 58, -40, 31, //
  -9, 66, -55, 20, -35, 48, 3, -66, 37, -18, 52, -27, 11,
];

int _activeUsers(int i) {
  final weekend = DateTime.parse(_days[i]).weekday >= DateTime.saturday;
  return ((3950 + 11 * i) * (weekend ? 0.84 : 1)).round() + _noise[i];
}

// The top issue started with 1.5.0: a third of the crashes since.
final _topIssueDaily = [
  for (var i = 0; i < 30; i++) i < 14 ? 0 : (_crashes[i] * 0.36).round(),
];
final _topIssueCrashes = _topIssueDaily.reduce((a, b) => a + b);
final _topIssueUsers = (_topIssueCrashes * 0.74).round();

Map<String, Object> _overviewDay(int i) {
  final users = _activeUsers(i);
  final sessions = (users * 1.72).round();
  return {
    'day': _days[i],
    'active_users': users,
    'users': users,
    'crash_free_users': users - (_crashes[i] * 0.8).round(),
    'sessions': sessions,
    'crash_free_sessions': sessions - _crashes[i],
    'crashes': _crashes[i],
  };
}

Map<String, Object> _traceDay(int i) {
  // 1.5.0 made checkout slow; 1.5.1 took most of it back.
  final factor = i < 14 ? 1.0 : (i < 18 ? 1.85 : 1.15);
  final wobble = 1 + _noise[i] / 900;
  return {
    'day': _days[i],
    'count': 120 + _noise[i],
    'p50': (520 * factor * wobble).roundToDouble(),
    'p90': (1310 * factor * wobble).roundToDouble(),
    'p95': (1840 * factor * wobble).roundToDouble(),
  };
}

int _sum(Iterable<int> values) => values.reduce((a, b) => a + b);

Map<String, Object> _demo() {
  final daily = [for (var i = 0; i < 30; i++) _overviewDay(i)];
  final sessions = _sum(daily.map((d) => d['sessions']! as int));
  final crashes = _sum(_crashes);

  Map<String, Object?> issue(
    int id,
    String kind,
    String title,
    String subtitle, {
    required bool fatal,
    required String status,
    required String firstSeen,
    required String lastSeen,
    required String firstVersion,
    required int crashes,
    required int users,
  }) => {
    'id': id,
    'fingerprint': id.toRadixString(16).padLeft(64, 'a'),
    'title': title,
    'subtitle': subtitle,
    'kind': kind,
    'fatal': fatal,
    'status': status,
    'first_seen_at': firstSeen,
    'last_seen_at': lastSeen,
    'first_version': firstVersion,
    'last_version': '1.5.1',
    'crash_count': crashes + 29,
    'closed_at': null,
    'notes': null,
    'crashes': crashes,
    'users': users,
  };

  final topIssue = issue(
    41,
    'dart',
    _topIssueTitle,
    'StateError: Bad state: No element',
    fatal: true,
    status: 'open',
    firstSeen: '2026-11-26T09:14:00+00:00',
    lastSeen: '2026-12-11T07:52:00+00:00',
    firstVersion: '1.5.0',
    crashes: _topIssueCrashes,
    users: _topIssueUsers,
  );

  return {
    'overview': {
      'crash_free_users': {
        'total': 12480,
        'crash_free': 12214,
        'rate': 12214 / 12480,
      },
      'crash_free_sessions': {
        'total': sessions,
        'crash_free': sessions - crashes,
        'rate': (sessions - crashes) / sessions,
      },
      'dau': _activeUsers(29),
      'wau': 9873,
      'mau': 12480,
      'crashes': crashes,
      'fatal_crashes': 211,
      'new_issues': 3,
      'regressed_issues': 1,
      'daily': daily,
    },
    'issues': {
      'total': 7,
      'issues': [
        topIssue,
        issue(
          37,
          'jvm',
          'OrderSyncWorker.kt - com.acme.shop.sync.OrderSyncWorker.doWork',
          'java.lang.IllegalStateException: Cursor window allocation of '
              '2048 kb failed',
          fatal: true,
          status: 'open',
          firstSeen: '2026-10-02T18:40:00+00:00',
          lastSeen: '2026-12-10T22:05:00+00:00',
          firstVersion: '1.4.0',
          crashes: 97,
          users: 71,
        ),
        issue(
          44,
          'flutter',
          'product_card.dart - ProductCard.build',
          'FlutterError: A RenderFlex overflowed by 18 pixels on the right.',
          fatal: false,
          status: 'regressed',
          firstSeen: '2026-09-21T11:02:00+00:00',
          lastSeen: '2026-12-11T06:31:00+00:00',
          firstVersion: '1.3.2',
          crashes: 76,
          users: 61,
        ),
        issue(
          39,
          'signal',
          'libimage_codec.so - jpeg_decode_scanline',
          'SIGSEGV: SEGV_MAPERR at 0x0000000000000018',
          fatal: true,
          status: 'open',
          firstSeen: '2026-10-15T07:55:00+00:00',
          lastSeen: '2026-12-09T19:12:00+00:00',
          firstVersion: '1.4.1',
          crashes: 52,
          users: 47,
        ),
        issue(
          46,
          'nsexception',
          'Runner - PaymentSheetPlugin.present(from:)',
          'NSInvalidArgumentException: Application tried to present '
              'modally a view controller that is already being presented.',
          fatal: true,
          status: 'open',
          firstSeen: '2026-11-27T13:21:00+00:00',
          lastSeen: '2026-12-08T16:47:00+00:00',
          firstVersion: '1.5.0',
          crashes: 31,
          users: 29,
        ),
        issue(
          33,
          'anr',
          'ImageCache.kt - com.acme.shop.media.ImageCache.trimToSize',
          'ANR: Input dispatching timed out',
          fatal: true,
          status: 'muted',
          firstSeen: '2026-08-30T10:10:00+00:00',
          lastSeen: '2026-12-05T21:38:00+00:00',
          firstVersion: '1.2.0',
          crashes: 18,
          users: 18,
        ),
        issue(
          45,
          'dart',
          'api_client.dart - ApiClient.get',
          'TimeoutException after 0:00:15.000000: Future not completed',
          fatal: false,
          status: 'open',
          firstSeen: '2026-11-28T08:03:00+00:00',
          lastSeen: '2026-12-10T12:26:00+00:00',
          firstVersion: '1.5.0',
          crashes: 14,
          users: 11,
        ),
      ],
    },
    'issue': {
      'issue': topIssue,
      'crashes': _topIssueCrashes,
      'users': _topIssueUsers,
      'daily': [
        for (var i = 0; i < 30; i++)
          {'day': _days[i], 'crashes': _topIssueDaily[i]},
      ],
      'versions': [
        {'value': '1.5.0', 'crashes': (_topIssueCrashes * 0.68).round()},
        {'value': '1.5.1', 'crashes': (_topIssueCrashes * 0.32).round()},
      ],
      'devices': [
        {'value': 'Pixel 8', 'crashes': 24},
        {'value': 'Galaxy S23', 'crashes': 19},
        {'value': 'iPhone 15', 'crashes': 17},
        {'value': 'Redmi Note 12', 'crashes': 13},
      ],
      'os_versions': [
        {'value': '15 (API 35)', 'crashes': 38},
        {'value': '18.1', 'crashes': 27},
        {'value': '14 (API 34)', 'crashes': 26},
        {'value': '17.6', 'crashes': 19},
      ],
      'platforms': [
        {'value': 'android', 'crashes': (_topIssueCrashes * 0.6).round()},
        {'value': 'ios', 'crashes': (_topIssueCrashes * 0.4).round()},
      ],
      'crash': {
        'id': '7c1e5a90-3b2d-4f6e-9a18-0d4c2b7e6f31',
        'issue_id': 41,
        'install_id': 'c41e9b07',
        'session_id': 's-5d2e',
        'user_id': 'u-8f3a21',
        'fatal': true,
        'kind': 'dart',
        'exception_type': 'StateError',
        'message': 'Bad state: No element',
        'reason': 'while placing the order',
        'stack_trace': _obfuscatedTrace,
        'frames': const <Object>[],
        'fingerprint': topIssue['fingerprint'],
        'title': _topIssueTitle,
        'subtitle': 'StateError: Bad state: No element',
        'obfuscated': true,
        'build_id': '6f1c2e9a4b7d03e5a8c1f2d4b6e8a0c3',
        'keys': {'screen': 'checkout', 'cart_items': 3, 'payment': 'card'},
        'logs': [
          {'at': '2026-12-11T07:51:22Z', 'message': 'opened checkout'},
          {'at': '2026-12-11T07:51:48Z', 'message': 'shipping: express'},
          {'at': '2026-12-11T07:52:11Z', 'message': 'tapped pay'},
        ],
        'symbolicated_stack_trace': _symbolicatedTrace,
        'app_version': '1.5.1',
        'app_build': '52',
        'platform': 'android',
        'os_version': '15 (API 35)',
        'model': 'Pixel 8',
        'occurred_at': '2026-12-11T07:52:13+00:00',
        'received_at': '2026-12-11T07:52:14+00:00',
      },
    },
    'issue_crashes': {
      'total': 4,
      'crashes': [
        for (final (at, version, platform, os, model) in [
          ('2026-12-11T07:52:13', '1.5.1', 'android', '15 (API 35)', 'Pixel 8'),
          ('2026-12-10T21:17:40', '1.5.1', 'ios', '18.1', 'iPhone 15'),
          (
            '2026-12-10T12:03:05',
            '1.5.1',
            'android',
            '14 (API 34)',
            'Galaxy S23',
          ),
          (
            '2026-12-09T18:44:51',
            '1.5.0',
            'android',
            '15 (API 35)',
            'Redmi Note 12',
          ),
        ])
          {
            'id': 'crash-$at',
            'occurred_at': '$at+00:00',
            'fatal': true,
            'kind': 'dart',
            'exception_type': 'StateError',
            'message': 'Bad state: No element',
            'app_version': version,
            'app_build': version == '1.5.1' ? '52' : '50',
            'platform': platform,
            'os_version': os,
            'model': model,
            'install_id': 'i-$at',
            'session_id': 's-$at',
            'user_id': null,
            'symbolicated': true,
          },
      ],
    },
    'performance': {
      'total': 7,
      'traces': [
        _trace('app_start', 'cold_start', 9812, 812, 1640, 2210),
        _trace(
          'http',
          'GET api.shop.dev/v2/products/*',
          48231,
          182,
          420,
          610,
          errors: 214,
        ),
        _trace('http', _slowTrace, 3904, 640, 1920, 2870, errors: 57),
        _trace(
          'screen',
          '/home',
          31220,
          4200,
          9800,
          14100,
          frames: (1210000, 9800, 41),
        ),
        _trace(
          'screen',
          '/checkout',
          7415,
          3800,
          9100,
          12400,
          frames: (1824000, 41500, 312),
        ),
        _trace('custom', 'load_catalog', 12330, 340, 780, 1120),
        _trace('custom', 'decode_product_images', 8907, 96, 240, 410),
      ],
    },
    'trace': {
      'kind': 'http',
      'name': _slowTrace,
      'count': 3904,
      'p50': 640,
      'p90': 1920,
      'p95': 2870,
      'daily': [for (var i = 0; i < 30; i++) _traceDay(i)],
      'versions': [
        {'value': '1.5.0', 'count': 1655, 'p50': 760, 'p90': 2480, 'p95': 3420},
        {'value': '1.5.1', 'count': 1147, 'p50': 590, 'p90': 1640, 'p95': 2350},
        {'value': '1.4.2', 'count': 1102, 'p50': 520, 'p90': 1310, 'p95': 1880},
      ],
      'attributes': [
        {
          'key': 'status',
          'count': 3904,
          'values': [
            {'value': '201', 'count': 3711},
            {'value': '409', 'count': 98},
            {'value': '500', 'count': 57},
            {'value': '0', 'count': 38},
          ],
        },
        {
          'key': 'network',
          'count': 3904,
          'values': [
            {'value': 'wifi', 'count': 2401},
            {'value': 'cellular', 'count': 1503},
          ],
        },
      ],
      'metrics': [
        {
          'key': 'request_bytes',
          'count': 3904,
          'sum': 5466240,
          'p50': 1380,
          'p90': 1720,
          'p95': 1904,
        },
        {
          'key': 'response_bytes',
          'count': 3866,
          'sum': 2783520,
          'p50': 690,
          'p90': 840,
          'p95': 912,
        },
      ],
    },
  };
}

Map<String, Object?> _trace(
  String kind,
  String name,
  int count,
  num p50,
  num p90,
  num p95, {
  int? errors,
  (int, int, int)? frames,
}) => {
  'kind': kind,
  'name': name,
  'count': count,
  'p50': p50,
  'p90': p90,
  'p95': p95,
  'errors': errors,
  'frames_total': frames?.$1,
  'frames_slow': frames?.$2,
  'frames_frozen': frames?.$3,
};

const _symbolicatedTrace = '''
#0      ListMixin.firstWhere (dart:collection/list.dart:167:5)
#1      CheckoutPage._submitOrder (package:shop/checkout/checkout_page.dart:214:31)
<asynchronous suspension>
#2      _PayButtonState._onPressed (package:shop/checkout/pay_button.dart:47:7)
<asynchronous suspension>''';

const _obfuscatedTrace = '''
*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***
pid: 8123, tid: 8145, name 1.ui
os: android arch: arm64 comp: yes sim: no
build_id: '6f1c2e9a4b7d03e5a8c1f2d4b6e8a0c3'
isolate_dso_base: 7a1c400000, vm_dso_base: 7a1c400000
isolate_instructions: 7a1c5d2000, vm_instructions: 7a1c5c0000
    #00 abs 0000007a1c74a1c4 virt 000000000034a1c4 _kDartIsolateSnapshotInstructions+0x1781c4
    #01 abs 0000007a1c71f0a8 virt 000000000031f0a8 _kDartIsolateSnapshotInstructions+0x14d0a8
    #02 abs 0000007a1c6e2b30 virt 00000000002e2b30 _kDartIsolateSnapshotInstructions+0x110b30''';
