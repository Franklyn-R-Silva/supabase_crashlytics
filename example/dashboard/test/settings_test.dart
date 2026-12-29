// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics_dashboard/src/settings.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'fake_backend.dart';
import 'support.dart';

void main() {
  late FakeBackend backend;
  late List<String?> saved;

  setUp(() {
    backend = FakeBackend(userId: 'u-1');
    saved = [];
  });

  Future<void> open(WidgetTester tester) => pumpPage(
    tester,
    SettingsPage(backend: backend, onSourceUrlTemplate: saved.add),
  );

  testWidgets('previews the link as the template is typed', (tester) async {
    await open(tester);
    expect(
      find.text(
        'https://github.com/acme/shop/blob/v1.4.0/lib/src/cart_page.dart#L58',
      ),
      findsOneWidget,
    );

    await tester.enterText(
      find.byType(TextField),
      'https://git.acme.dev/{revision}/{package}/{path}#lines-{line}',
    );
    await tester.pump();
    expect(
      find.text(
        'https://git.acme.dev/9fceb02d0ae598e95dc970b74767f19372d61af8/shop/'
        'src/cart_page.dart#lines-58',
      ),
      findsOneWidget,
    );

    await tester.enterText(
      find.byType(TextField),
      'https://github.com/{verison}/{path}#L{line}',
    );
    await tester.pump();
    expect(find.textContaining('No link: start with'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'https://a.dev/{path}');
    await tester.pump();
    expect(
      find.text('No link: {path} and {line} are required.'),
      findsOneWidget,
    );

    await tester.enterText(
      find.byType(TextField),
      'https://a.dev/{path}#L{line}{',
    );
    await tester.pump();
    expect(
      find.text('No link: a { or } is not part of a placeholder.'),
      findsOneWidget,
    );

    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    expect(find.text('Empty: frames show without links.'), findsOneWidget);
  });

  testWidgets('saves the template trimmed; empty clears it', (tester) async {
    const template = 'https://git.acme.dev/{path}#L{line}';
    backend.answers['set_settings'] = (Map<String, Object?> p) {
      final value = (p['p_settings']! as Map)['source_url_template'] as String;
      return <String, dynamic>{
        'source_url_template': value.isEmpty ? null : value,
      };
    };
    await open(tester);
    await tester.enterText(find.byType(TextField), ' $template ');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(backend.last('set_settings'), {
      'p_settings': {'source_url_template': template},
    });
    expect(find.text('Saved'), findsOneWidget);

    await tester.enterText(find.byType(TextField), '');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(saved, [template, null]);
  });

  testWidgets('a template the database refuses says why', (tester) async {
    backend.answers['set_settings'] = const PostgrestException(
      message: 'crashlytics: source_url_template needs {path} and {line}',
      code: '22023',
    );
    await open(tester);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(
      find.text(
        'crashlytics: source_url_template needs {path} and {line} (22023)',
      ),
      findsOneWidget,
    );
    expect(saved, isEmpty);
  });

  testWidgets('a project with older SQL is told to run the latest', (
    tester,
  ) async {
    backend.answers['settings'] = const PostgrestException(
      message:
          'Could not find the function public.crashlytics_dash_settings '
          'without parameters in the schema cache',
      code: 'PGRST202',
    );
    await open(tester);
    expect(
      find.textContaining('run the latest supabase/crashlytics.sql'),
      findsOneWidget,
    );
    expect(find.byType(TextField), findsNothing);
  });
}
