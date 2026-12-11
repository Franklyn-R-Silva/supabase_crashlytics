import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_crashlytics/src/symbolize/cli.dart';
import 'package:supabase_crashlytics/src/symbolize/crash_store.dart';

import 'helpers.dart';

const _key = 'sb_secret_test-service-role-key';

/// The crashes and the writes of a project, in memory.
class FakeStore implements CrashStore {
  FakeStore(this.crashes);

  final List<Map<String, Object?>> crashes;
  final reads = <(String?, int, String?, String?)>[];
  final writes = <Map<String, Object?>>[];
  Object? readError;
  var readsBeforeError = 0;
  var closed = false;

  @override
  Future<List<Map<String, Object?>>> unsymbolicated({
    String? buildId,
    required int limit,
    String? afterOccurredAt,
    String? afterId,
  }) async {
    reads.add((buildId, limit, afterOccurredAt, afterId));
    if (readError != null && reads.length > readsBeforeError) throw readError!;
    // Keyset paging over crashes ordered by occurred_at, id.
    final after = afterId == null
        ? crashes
        : crashes.skipWhile((c) => c['id'] != afterId).skip(1);
    return after.take(limit).toList();
  }

  @override
  Future<void> symbolicate({
    required String crashId,
    required String stackTrace,
    required List<Map<String, Object?>> frames,
    required String fingerprint,
    required String title,
    required String subtitle,
    String? exceptionType,
  }) async {
    if (crashId == 'refused') throw Exception('permission denied');
    if (crashId == 'moved') throw CrashMovedException(crashId);
    writes.add({
      'id': crashId,
      'exception_type': exceptionType,
      'stack_trace': stackTrace,
      'frames': frames,
      'fingerprint': fingerprint,
      'title': title,
      'subtitle': subtitle,
    });
  }

  @override
  Future<void> close() async => closed = true;
}

void main() {
  late Directory root;
  late Map<String, String> env;
  late FakeRunner run;
  late FakeStore store;
  late StringBuffer out;
  late StringBuffer err;
  final opened = <(String, String)>[];
  final mapping = [
    '--mapping',
    fixture('mapping.txt').path,
    '--app-version',
    '1.4.0',
    '--app-build',
    '37',
  ];

  Map<String, Object?> jvm(String id) => {
    'id': id,
    'kind': 'jvm',
    'platform': 'android',
    'app_version': '1.4.0',
    'app_build': '37',
    'app_package': 'com.example.shop',
    'exception_type': 'java.lang.IllegalStateException',
    'message': 'empty',
    'stack_trace': fixture('jvm_trace.txt').readAsStringSync(),
    'frames': <Object?>[],
    'build_id': null,
  };

  setUp(() {
    root = Directory.systemTemp.createTempSync('cli_test');
    env = {...fakeToolchain(root), 'SUPABASE_SERVICE_ROLE_KEY': _key};
    run = FakeRunner()
      ..answers['retrace'] = (_) =>
          result(fixture('retrace.txt').readAsStringSync());
    store = FakeStore([jvm('c1')]);
    out = StringBuffer();
    err = StringBuffer();
    opened.clear();
  });
  tearDown(() => root.deleteSync(recursive: true));

  Future<int> command(List<String> args) => SymbolizeCommand(
    root: root.path,
    environment: env,
    out: out,
    err: err,
    openStore: (url, key) {
      opened.add((url, key));
      return store;
    },
    run: run.call,
    os: 'linux',
  ).run(args);

  const url = 'https://abc.supabase.co';

  test('--help prints the options and where the key comes from', () async {
    expect(await command(['--help']), 0);
    for (final option in [
      '--url',
      '--debug-info',
      '--mapping',
      '--app-version',
      '--app-build',
      '--in-app-package',
      '--native-libs',
      '--dsym',
      '--build-id',
      '--limit',
      '--dry-run',
      'SUPABASE_SERVICE_ROLE_KEY',
    ]) {
      expect(out.toString(), contains(option));
    }
    expect(opened, isEmpty);
  });

  group('the service role key', () {
    test('is read from SUPABASE_SERVICE_ROLE_KEY', () async {
      expect(await command(['--url', url, ...mapping]), 0);
      expect(opened, [(url, _key)]);
    });

    test('is required: without it nothing runs', () async {
      env.remove('SUPABASE_SERVICE_ROLE_KEY');
      expect(await command(['--url', url, ...mapping]), 64);
      expect(err.toString(), contains('Set SUPABASE_SERVICE_ROLE_KEY'));
      expect(opened, isEmpty);
    });

    test('is never taken as a flag', () async {
      env.remove('SUPABASE_SERVICE_ROLE_KEY');
      for (final flag in ['--service-role-key', '--key']) {
        expect(await command(['--url', url, ...mapping, flag, _key]), 64);
      }
      expect(opened, isEmpty);
    });

    test('is never printed, even when the database is not reached', () async {
      store.readError = Exception('Failed host lookup: abc.supabase.co');
      expect(await command(['--url', url, ...mapping]), 1);
      expect(err.toString(), contains('Failed host lookup'));
      expect('$out$err', isNot(contains(_key)));
      expect(store.closed, isTrue);
    });
  });

  test('refuses usage errors with 64 before reaching the database', () async {
    for (final args in [
      [...mapping],
      ['--url', 'abc.supabase.co', ...mapping],
      ['--url', url],
      ['--url', url, ...mapping.take(4)],
      ['--url', url, ...mapping.take(2), ...mapping.skip(4)],
      ['--url', url, ...mapping, '--limit', '0'],
      ['--url', url, ...mapping, '--limit', 'ten'],
      [
        '--url',
        url,
        '--mapping',
        '${root.path}/missing.txt',
        ...mapping.skip(2),
      ],
      ['--url', url, '--debug-info', '${root.path}/missing'],
      ['--url', url, ...mapping, 'extra'],
      ['--url', url, ...mapping.take(4), '--app-build'],
    ]) {
      err.clear();
      expect(await command(args), 64, reason: '$args');
      expect(err.toString(), contains('--help'));
    }
    expect(opened, isEmpty);
  });

  group('paging', () {
    // Nothing symbolicates a web crash: skipped without a tool.
    List<Map<String, Object?>> anrs(int n) => [
      for (var i = 0; i < n; i++)
        {
          ...jvm('a$i'),
          'platform': 'web',
          'occurred_at': '2026-12-01T10:00:${'$i'.padLeft(3, '0')}Z',
        },
    ];
    final args = ['--url', url, ...mapping];

    test('reads every page, after the last crash of the one before', () async {
      store.crashes
        ..clear()
        ..addAll(anrs(250));
      expect(await command([...args, '--build-id', 'abc']), 0);
      expect(store.reads, [
        ('abc', 100, null, null),
        ('abc', 100, '2026-12-01T10:00:099Z', 'a99'),
        ('abc', 100, '2026-12-01T10:00:199Z', 'a199'),
      ]);
      expect(
        out.toString(),
        contains('0 symbolicated, 250 skipped, 0 failed.'),
      );
    });

    test('stops at --limit', () async {
      store.crashes
        ..clear()
        ..addAll(anrs(250));
      expect(await command([...args, '--limit', '150']), 0);
      expect(store.reads.map((r) => r.$2), [100, 50]);
      expect(out.toString(), contains('150 skipped'));

      store.reads.clear();
      expect(await command([...args, '--limit', '7']), 0);
      expect(store.reads, [(null, 7, null, null)]);
    });

    test('exits 1 when a later page cannot be read', () async {
      store.crashes
        ..clear()
        ..addAll(anrs(150));
      store
        ..readError = Exception('timeout')
        ..readsBeforeError = 1;
      expect(await command(args), 1);
      expect(err.toString(), contains('timeout'));
      expect(out.toString(), contains('100 skipped'));
    });
  });

  test('--in-app-package marks more frames in-app', () async {
    await command(['--url', url, ...mapping]);
    await command([
      '--url',
      url,
      ...mapping,
      '--in-app-package',
      'android.app',
    ]);
    expect(store.writes.map((w) => (w['frames']! as List).last['in_app']), [
      false,
      true,
    ]);
    expect(
      store.writes.first['fingerprint'],
      isNot(store.writes.last['fingerprint']),
    );
  });

  group('the root package', () {
    late Directory debugInfo;
    setUp(() {
      debugInfo = Directory('${root.path}/symbols')..createSync();
      File(
        '${debugInfo.path}/app.android-arm64.symbols',
      ).writeAsBytesSync(elf('66cf252b621516e6dc834cbb7f285842'));
      run.answers['flutter'] = (args) {
        File(args[args.indexOf('-o') + 1]).writeAsStringSync(
          fixture('flutter_symbolize.txt').readAsStringSync(),
        );
        return result('');
      };
      store.crashes
        ..clear()
        ..add({
          ...jvm('d1'),
          'kind': 'dart',
          'exception_type': 'StateError',
          'stack_trace': fixture('dart_trace.txt').readAsStringSync(),
          'build_id': '66cf252b621516e6dc834cbb7f285842',
        });
    });

    Future<bool> topInApp() async {
      store.writes.clear();
      await command(['--url', url, '--debug-info', debugInfo.path]);
      return (store.writes.single['frames']! as List).first['in_app'] as bool;
    }

    test('is the name in the pubspec.yaml next to it', () async {
      // Without one, no Dart package is the app's.
      expect(await topInApp(), isFalse);
      File(
        '${root.path}/pubspec.yaml',
      ).writeAsStringSync('name: shop_app # the app\nversion: 1.4.0+37\n');
      expect(await topInApp(), isFalse);
      File('${root.path}/pubspec.yaml').writeAsStringSync('name: "shop"\n');
      expect(await topInApp(), isTrue);
    });

    test('adds to each --in-app-package', () async {
      File('${root.path}/pubspec.yaml').writeAsStringSync('name: shop_app\n');
      store.writes.clear();
      await command([
        '--url',
        url,
        '--debug-info',
        debugInfo.path,
        '--in-app-package',
        'shop',
      ]);
      expect((store.writes.single['frames']! as List).first['in_app'], isTrue);
    });
  });

  test('stores each symbolicated crash and counts every outcome', () async {
    store.crashes.addAll([
      {...jvm('c2'), 'platform': 'web'},
      {...jvm('c3'), 'kind': 'signal'},
      jvm('refused'),
      {...jvm('c4'), 'frames': 'not a list', 'kind': 'signal'},
      {...jvm('c6'), 'app_version': '1.3.0'},
      jvm('moved'),
    ]);
    run.answers['retrace'] = (args) =>
        File(args[1]).readAsStringSync().contains('a.a.a')
        ? result(fixture('retrace.txt').readAsStringSync())
        : result('', exitCode: 1, stderr: 'Error: boom');
    store.crashes.add({...jvm('c5'), 'stack_trace': 'other'});

    expect(await command(['--url', url, ...mapping]), 0);
    expect(store.writes.map((w) => w['id']), ['c1']);
    final write = store.writes.single;
    expect(write['stack_trace'], fixture('retrace.txt').readAsStringSync());
    expect(
      write['fingerprint'],
      contractHash('jvm', 'java.lang.IllegalStateException', [
        'CartRepository.kt#com.example.shop.CartRepository.load',
        'CartRepository.kt#com.example.shop.CartRepository.delete',
        'MainActivity.kt#com.example.shop.MainActivity.onCreate',
      ]),
    );
    expect(write['exception_type'], 'java.lang.IllegalStateException');
    expect((write['frames']! as List), hasLength(4));
    final text = out.toString();
    expect(text, contains('c1 (jvm, android, 1.4.0+37): symbolicated'));
    expect(
      text,
      contains('c2 (jvm, web, 1.4.0+37): skipped: nothing symbolicates'),
    );
    expect(
      text,
      contains(
        'refused (jvm, android, 1.4.0+37): failed: Exception: permission denied',
      ),
    );
    expect(
      text,
      contains(
        'c5 (jvm, android, 1.4.0+37): failed: retrace exited with 1: Error: boom',
      ),
    );
    expect(text, contains('c6 (jvm, android, 1.3.0+37): skipped: another'));
    expect(
      text,
      contains(
        'moved (jvm, android, 1.4.0+37): skipped: another run moved it '
        'meanwhile; the next run picks it up',
      ),
    );
    expect(text, contains('1 symbolicated, 5 skipped, 2 failed.'));
    expect(text, contains('  skipped 2: native frames: pass --native-libs'));
    expect(store.closed, isTrue);
  });

  test('--dry-run symbolicates and prints, but writes nothing', () async {
    expect(await command(['--url', url, ...mapping, '--dry-run']), 0);
    expect(store.writes, isEmpty);
    expect(run.calls, hasLength(1));
    final text = out.toString();
    expect(
      text,
      contains('c1 (jvm, android, 1.4.0+37): would be symbolicated'),
    );
    expect(
      text,
      contains(
        '  | \tat com.example.shop.CartRepository.check(CartRepository.kt:30)',
      ),
    );
    expect(text, contains('Dry run, nothing written: 1 would be symbolicated'));
  });

  test('says so when no crash waits', () async {
    store.crashes.clear();
    expect(await command(['--url', url, ...mapping]), 0);
    expect(out.toString(), contains('No crash waits for symbolication.'));
  });

  group('SupabaseCrashStore.symbolicate on 40001', () {
    // Answers 40001, as PostgREST does for a serialization failure, [busy]
    // times, then succeeds.
    SupabaseCrashStore store(int busy, List<http.Request> requests) =>
        SupabaseCrashStore(
          url,
          _key,
          httpClient: MockClient((request) async {
            requests.add(request);
            return http.Response(
              requests.length <= busy
                  ? '{"code":"40001","message":"crashlytics: crash moved",'
                        '"details":null,"hint":null}'
                  : 'null',
              requests.length <= busy ? 409 : 200,
              request: request,
              headers: {'content-type': 'application/json'},
            );
          }),
        );
    Future<void> call(SupabaseCrashStore store) => store.symbolicate(
      crashId: 'c1',
      stackTrace: 't',
      frames: const [],
      fingerprint: 'f',
      title: 'ti',
      subtitle: 'su',
    );

    test('calls again until the crash stops moving', () async {
      final requests = <http.Request>[];
      await call(store(2, requests));
      expect(requests, hasLength(3));
      expect(requests.map((r) => r.body).toSet(), hasLength(1));
    });

    test('gives up after 3 calls', () async {
      final requests = <http.Request>[];
      await expectLater(
        call(store(5, requests)),
        throwsA(isA<CrashMovedException>()),
      );
      expect(requests, hasLength(SupabaseCrashStore.symbolicateAttempts));
    });

    test('does not call again on other errors', () async {
      final requests = <http.Request>[];
      final refusing = SupabaseCrashStore(
        url,
        _key,
        httpClient: MockClient((request) async {
          requests.add(request);
          return http.Response(
            '{"code":"22023","message":"crashlytics: title",'
            '"details":null,"hint":null}',
            400,
            request: request,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      await expectLater(call(refusing), throwsA(isA<Exception>()));
      expect(requests, hasLength(1));
    });
  });

  test('SupabaseCrashStore calls the two functions with the key', () async {
    final requests = <http.Request>[];
    final crashStore = SupabaseCrashStore(
      url,
      _key,
      httpClient: MockClient((request) async {
        requests.add(request);
        final body = request.url.path.endsWith('unsymbolicated')
            ? jsonEncode([jvm('c1')])
            : 'null';
        return http.Response(
          body,
          200,
          request: request,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    final rows = await crashStore.unsymbolicated(
      buildId: 'abc',
      limit: 5,
      afterOccurredAt: '2026-12-01T10:00:00Z',
      afterId: 'c0',
    );
    await crashStore.symbolicate(
      crashId: 'c1',
      stackTrace: 't',
      frames: [
        {'symbol': 's'},
      ],
      fingerprint: 'f',
      title: 'ti',
      subtitle: 'su',
      exceptionType: 'java.lang.IllegalStateException',
    );
    // Defaults are left out of the call.
    await crashStore.unsymbolicated(limit: 5);
    await crashStore.close();

    expect(rows.single['id'], 'c1');
    expect(requests.map((r) => r.url.path), [
      '/rest/v1/rpc/crashlytics_unsymbolicated',
      '/rest/v1/rpc/crashlytics_symbolicate',
      '/rest/v1/rpc/crashlytics_unsymbolicated',
    ]);
    expect(jsonDecode(requests.last.body), {'p_limit': 5});
    expect(jsonDecode(requests.first.body), {
      'p_build_id': 'abc',
      'p_limit': 5,
      'p_after_occurred_at': '2026-12-01T10:00:00Z',
      'p_after_id': 'c0',
    });
    expect(jsonDecode(requests[1].body), {
      'p_crash_id': 'c1',
      'p_stack_trace': 't',
      'p_frames': [
        {'symbol': 's'},
      ],
      'p_fingerprint': 'f',
      'p_title': 'ti',
      'p_subtitle': 'su',
      'p_exception_type': 'java.lang.IllegalStateException',
    });
    for (final request in requests) {
      expect(request.headers['apikey'], _key);
      expect(request.headers['Authorization'], 'Bearer $_key');
    }
  });
}
