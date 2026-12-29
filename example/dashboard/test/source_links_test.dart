import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/source_links.dart';

void main() {
  const template =
      'https://github.com/acme/shop/blob/v{version}/lib/{path}#L{line}';
  const frame = {
    'symbol': 'CartPage.build',
    'file': 'package:shop/src/cart_page.dart',
    'line': 58,
    'column': 7,
    'package': 'shop',
    'in_app': true,
  };
  const crash = {'app_version': '1.4.0', 'app_build': '37'};

  test('the line of a frame, at the version of its crash', () {
    expect(
      sourceUrl(template, frame, crash),
      'https://github.com/acme/shop/blob/v1.4.0/lib/src/cart_page.dart#L58',
    );
  });

  test('every placeholder, on any host', () {
    expect(
      sourceUrl(
        'https://git.acme.dev/{revision}/{build}/packages/{package}/lib/{path}'
        '#lines-{line}',
        frame,
        {...crash, 'app_revision': '9fceb02'},
      ),
      'https://git.acme.dev/9fceb02/37/packages/shop/lib/src/cart_page.dart'
      '#lines-58',
    );
  });

  test('values are percent-encoded, but not the / of a path', () {
    expect(
      sourceUrl(template, frame, {'app_version': '1.4.0+37'}),
      contains('/blob/v1.4.0%2B37/lib/src/cart_page.dart#L58'),
    );
    expect(
      sourceUrl(template, frame, {'app_version': 'a/b?c#{line}'}),
      contains('/blob/va%2Fb%3Fc%23%7Bline%7D/lib/'),
    );
    expect(
      sourceUrl(template, {
        ...frame,
        'file': r'package:shop/a b/@evil.com\c?.dart',
      }, crash),
      endsWith('/lib/a%20b/%40evil.com%5Cc%3F.dart#L58'),
    );
  });

  test('no link for a frame that is not a line of the app\'s Dart code', () {
    for (final other in <Map<String, dynamic>>[
      {
        'file': 'package:flutter/src/widgets/framework.dart',
        'package': 'flutter',
        'in_app': false,
      },
      {'in_app': false},
      {'in_app': null},
      {'line': null},
      {'line': '58'},
      {'package': null},
      {'package': 'shop_core'},
      {'file': 'MainActivity.kt', 'package': null},
      // Obfuscated: no file.
      {
        'symbol': null,
        'file': null,
        'line': null,
        'package': null,
        'module': 'libapp.so',
        'offset': '0x1e26d7',
      },
    ]) {
      expect(sourceUrl(template, {...frame, ...other}, crash), isNull);
    }
  });

  test('no link without a template, or a value for each placeholder', () {
    expect(sourceUrl('', frame, crash), isNull);
    expect(sourceUrl(template, frame, {'app_version': null}), isNull);
    expect(sourceUrl(template, frame, {'app_version': ''}), isNull);
    expect(sourceUrl(template, frame, {'app_version': 'unknown'}), isNull);
    const revision = 'https://github.com/acme/shop/blob/{revision}/{path}';
    expect(sourceUrl(revision, frame, crash), isNull);
    expect(
      sourceUrl(revision, frame, {...crash, 'app_revision': null}),
      isNull,
    );
    expect(sourceUrl('$template{verison}', frame, crash), isNull);
  });

  test('a crash cannot choose the site, nor climb out of the repository', () {
    expect(sourceUrl('http://github.com/{path}', frame, crash), isNull);
    expect(sourceUrl('https://{package}/{path}', frame, crash), isNull);
    expect(sourceUrl('https://github.com{path}', frame, crash), isNull);
    for (final path in ['../../../evil/x.dart', 'a/../b.dart', 'a/..', './a']) {
      expect(
        sourceUrl(template, {...frame, 'file': 'package:shop/$path'}, crash),
        isNull,
      );
    }
    expect(
      sourceUrl('https://github.com/acme/shop/blob/{version}/{path}', frame, {
        'app_version': '..',
      }),
      isNull,
    );
    expect(
      sourceUrl(template, {...frame, 'file': 'package:shop/a..b.dart'}, crash),
      endsWith('/lib/a..b.dart#L58'),
    );
  });
}
