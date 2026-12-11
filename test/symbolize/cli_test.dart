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
  }) async {
    if (crashId == 'refused') throw Exception('permission denied');
    writes.add({
      'id': crashId,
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
  final mapping = fixture('mapping.txt').path;

  Map<String, Object?> jvm(String id) => {
    'id': id,
    'kind': 'jvm',
    'platform': 'android',
    'app_version': '1.4.0',
    'exception_type': 'a.b',
    'message': 'cart is empty',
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
    fingerprint: fakeFingerprint,
    parseDartTrace: fakeDartParser,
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
      expect(await command(['--url', url, '--mapping', mapping]), 0);
      expect(opened, [(url, _key)]);
    });

    test('is required: without it nothing runs', () async {
      env.remove('SUPABASE_SERVICE_ROLE_KEY');
      expect(await command(['--url', url, '--mapping', mapping]), 64);
      expect(err.toString(), contains('Set SUPABASE_SERVICE_ROLE_KEY'));
      expect(opened, isEmpty);
    });

    test('is never taken as a flag', () async {
      env.remove('SUPABASE_SERVICE_ROLE_KEY');
      for (final flag in ['--service-role-key', '--key']) {
        expect(
          await command(['--url', url, '--mapping', mapping, flag, _key]),
          64,
        );
      }
      expect(opened, isEmpty);
    });

    test('is never printed, even when the database is not reached', () async {
      store.readError = Exception('Failed host lookup: abc.supabase.co');
      expect(await command(['--url', url, '--mapping', mapping]), 1);
      expect(err.toString(), contains('Failed host lookup'));
      expect('$out$err', isNot(contains(_key)));
      expect(store.closed, isTrue);
    });
  });

  test('refuses usage errors with 64 before reaching the database', () async {
    for (final args in [
      ['--mapping', mapping],
      ['--url', 'abc.supabase.co', '--mapping', mapping],
      ['--url', url],
      ['--url', url, '--mapping', mapping, '--limit', '0'],
      ['--url', url, '--mapping', mapping, '--limit', 'ten'],
      ['--url', url, '--mapping', '${root.path}/missing.txt'],
      ['--url', url, '--debug-info', '${root.path}/missing'],
      ['--url', url, '--mapping', mapping, 'extra'],
    ]) {
      err.clear();
      expect(await command(args), 64, reason: '$args');
      expect(err.toString(), contains('--help'));
    }
    expect(opened, isEmpty);
  });

  group('paging', () {
    // Kinds nothing symbolicates: skipped without a tool.
    List<Map<String, Object?>> anrs(int n) => [
      for (var i = 0; i < n; i++)
        {
          ...jvm('a$i'),
          'kind': 'anr',
          'occurred_at': '2026-12-01T10:00:${'$i'.padLeft(3, '0')}Z',
        },
    ];
    final args = ['--url', url, '--mapping', mapping];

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

  test('--in-app-package reaches the fingerprint', () async {
    await command([
      '--url',
      url,
      '--mapping',
      mapping,
      '--in-app-package',
      'shop',
      '--in-app-package',
      'shop_core',
    ]);
    expect(store.writes.single['fingerprint'], endsWith('|shop|shop_core'));
  });

  test('stores each symbolicated crash and counts every outcome', () async {
    store.crashes.addAll([
      {...jvm('c2'), 'kind': 'anr'},
      {...jvm('c3'), 'kind': 'signal'},
      jvm('refused'),
      {...jvm('c4'), 'frames': 'not a list', 'kind': 'signal'},
    ]);
    run.answers['retrace'] = (args) =>
        File(args[1]).readAsStringSync().contains('a.a.a')
        ? result(fixture('retrace.txt').readAsStringSync())
        : result('', exitCode: 1, stderr: 'Error: boom');
    store.crashes.add({...jvm('c5'), 'stack_trace': 'other'});

    expect(await command(['--url', url, '--mapping', mapping]), 0);
    expect(store.writes.map((w) => w['id']), ['c1']);
    final write = store.writes.single;
    expect(write['stack_trace'], fixture('retrace.txt').readAsStringSync());
    expect(
      write['fingerprint'],
      'jvm|com.example.shop.CheckoutException|'
      'com.example.shop.CartRepository.check',
    );
    expect((write['frames']! as List), hasLength(6));
    final text = out.toString();
    expect(text, contains('c1 (jvm, android, 1.4.0): symbolicated'));
    expect(
      text,
      contains('c2 (anr, android, 1.4.0): skipped: nothing symbolicates'),
    );
    expect(
      text,
      contains(
        'refused (jvm, android, 1.4.0): failed: Exception: permission denied',
      ),
    );
    expect(
      text,
      contains(
        'c5 (jvm, android, 1.4.0): failed: retrace exited with 1: Error: boom',
      ),
    );
    expect(text, contains('1 symbolicated, 3 skipped, 2 failed.'));
    expect(text, contains('  skipped 2: native frames: pass --native-libs'));
    expect(store.closed, isTrue);
  });

  test('--dry-run symbolicates and prints, but writes nothing', () async {
    expect(await command(['--url', url, '--mapping', mapping, '--dry-run']), 0);
    expect(store.writes, isEmpty);
    expect(run.calls, hasLength(1));
    final text = out.toString();
    expect(text, contains('c1 (jvm, android, 1.4.0): would be symbolicated'));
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
    expect(await command(['--url', url, '--mapping', mapping]), 0);
    expect(out.toString(), contains('No crash waits for symbolication.'));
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
    );
    await crashStore.close();

    expect(rows.single['id'], 'c1');
    expect(requests.map((r) => r.url.path), [
      '/rest/v1/rpc/crashlytics_unsymbolicated',
      '/rest/v1/rpc/crashlytics_symbolicate',
    ]);
    expect(jsonDecode(requests.first.body), {
      'p_build_id': 'abc',
      'p_limit': 5,
      'p_after_occurred_at': '2026-12-01T10:00:00Z',
      'p_after_id': 'c0',
    });
    expect(jsonDecode(requests.last.body), {
      'p_crash_id': 'c1',
      'p_stack_trace': 't',
      'p_frames': [
        {'symbol': 's'},
      ],
      'p_fingerprint': 'f',
      'p_title': 'ti',
      'p_subtitle': 'su',
    });
    for (final request in requests) {
      expect(request.headers['apikey'], _key);
      expect(request.headers['Authorization'], 'Bearer $_key');
    }
  });
}
