import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/analytics/automatic_events.dart';
import 'package:supabase_crashlytics/src/analytics/event_validation.dart';

// The cases of supabase/test/crashlytics_test.sql ("items at every limit are
// accepted" and the skipped-item list), each at its limit and one past it.

String? eventReason(
  String name, [
  Map<String, Object?>? parameters,
  bool automatic = false,
]) => checkEvent(name, parameters, automatic: automatic)?.reason;

String? paramsReason(Map<String, Object?> parameters) =>
    checkEvent('purchase', parameters)?.reason;

String? propertyReason(String name, String? value) =>
    checkUserProperty(name, value)?.reason;

Map<String, Object?> numbered(int count, [String prefix = 'p']) => {
  for (var n = 1; n <= count; n++) '$prefix$n': n,
};

/// The positive double [steps] representable values away from [value].
double nextDouble(double value, int steps) {
  final bits = ByteData(8)..setFloat64(0, value);
  return (bits..setInt64(0, bits.getInt64(0) + steps)).getFloat64(0);
}

void main() {
  group('event name', () {
    test('accepts the pattern up to 40 characters', () {
      for (final name in ['purchase', 'a', 'A_1', 'e${'x' * 39}']) {
        expect(eventReason(name), isNull, reason: name);
      }
    });

    test('refuses what the pattern does not match', () {
      for (final name in [
        '1purchase',
        '_purchase',
        'add-to-cart',
        '',
        'e${'x' * 40}',
        'purchase\n',
        'compra_é',
        'add to cart',
      ]) {
        expect(eventReason(name), 'event name', reason: name);
      }
    });

    test('refuses the automatic names unless logged automatically', () {
      for (final name in automaticEventNames) {
        final error = checkEvent(name, null);
        expect(error?.reason, 'event name', reason: name);
        expect(error?.message, 'is logged automatically');
        expect(eventReason(name, null, true), isNull, reason: name);
      }
      expect(eventReason('First_open'), isNull);
    });

    test('comes before the parameters, as on the server', () {
      expect(eventReason('1bad', {'bad-key': 1}), 'event name');
    });
  });

  group('event params', () {
    test('accepts none and an empty map', () {
      expect(eventReason('purchase'), isNull);
      expect(paramsReason({}), isNull);
    });

    test('accepts 25 parameters at every limit', () {
      final parameters = {
        for (var n = 1; n <= 25; n++)
          'p${'x' * 37}${n.toString().padLeft(2, '0')}': switch (n % 3) {
            0 => 'é' * 100,
            1 => -1.5e300,
            _ => false,
          },
      };
      expect(parameters.keys.first, hasLength(40));
      expect(paramsReason(parameters), isNull);
    });

    test('refuses 26 parameters', () {
      expect(paramsReason(numbered(25)), isNull);
      final error = checkEvent('purchase', numbered(26))!;
      expect(error.reason, 'event params');
      expect(error.name, 'parameters');
      expect(error.message, contains('26'));
    });

    test('refuses keys the name pattern does not match', () {
      for (final key in ['bad-key', '1st', '_p', '', 'p${'x' * 40}', 'p\n']) {
        expect(paramsReason({key: 1}), 'event params', reason: key);
      }
      expect(paramsReason({'p${'x' * 39}': 1}), isNull);
    });

    test('refuses values that are not strings, numbers or booleans', () {
      for (final value in <Object?>[
        null,
        {'id': 1},
        [1, 2],
        DateTime(2026),
      ]) {
        expect(paramsReason({'item': value}), 'event params', reason: '$value');
      }
      expect(paramsReason({'yes': true, 'no': false}), isNull);
    });

    test('counts characters as Postgres does, in code points', () {
      expect(paramsReason({'s': 'x' * 100}), isNull);
      expect(paramsReason({'s': 'x' * 101}), 'event params');
      expect(paramsReason({'s': 'é' * 100}), isNull);
      // 200 UTF-16 code units, 100 characters for Postgres.
      expect(paramsReason({'s': '😀' * 100}), isNull);
      expect(paramsReason({'s': '😀' * 101}), 'event params');
      expect(paramsReason({'s': ''}), isNull);
    });

    test('accepts the numbers a double holds', () {
      for (final value in <num>[
        0,
        -0.0,
        1,
        -1,
        9.9,
        1e-307,
        -1e-307,
        1e308,
        -1e308,
        -1.5e300,
        1 << 53,
        int.parse('9223372036854775807'),
        int.parse('-9223372036854775808'),
      ]) {
        expect(paramsReason({'n': value}), isNull, reason: '$value');
      }
    });

    test('refuses the numbers crashlytics_number_ok refuses', () {
      expect(nextDouble(1e308, 1), 1.0000000000000002e308);
      for (final value in <num>[
        double.infinity,
        double.negativeInfinity,
        double.nan,
        nextDouble(1e308, 1),
        -nextDouble(1e308, 1),
        nextDouble(1e-307, -1),
        -nextDouble(1e-307, -1),
        1e-310,
      ]) {
        expect(paramsReason({'n': value}), 'event params', reason: '$value');
      }
    });
  });

  group('user property', () {
    test('accepts names up to 24 characters and values up to 36', () {
      expect(propertyReason('plan', 'pro'), isNull);
      expect(propertyReason('p${'x' * 23}', 'é' * 36), isNull);
      expect(propertyReason('plan', '😀' * 36), isNull);
      expect(propertyReason('plan', ''), isNull);
    });

    test('accepts a null value, which removes the property', () {
      expect(propertyReason('gone', null), isNull);
    });

    test('refuses names the pattern does not match', () {
      for (final name in [
        '_plan',
        '1plan',
        '',
        'p${'x' * 24}',
        'plan\n',
        'plan-type',
      ]) {
        expect(propertyReason(name, 'pro'), 'user_property name', reason: name);
      }
    });

    test('refuses values over 36 characters', () {
      expect(propertyReason('plan', 'v' * 37), 'user_property value');
      expect(propertyReason('plan', '😀' * 37), 'user_property value');
    });

    test('checks the name before the value, as on the server', () {
      expect(propertyReason('_plan', 'v' * 37), 'user_property name');
    });
  });

  group('default parameters', () {
    test('the event parameters win over the defaults', () {
      expect(mergeEventParameters({'a': 1, 'b': 2}, {'b': 3, 'c': 4}), {
        'a': 1,
        'b': 3,
        'c': 4,
      });
      expect(mergeEventParameters({'a': 1}, null), {'a': 1});
      expect(mergeEventParameters({}, {'a': 1}), {'a': 1});
    });

    test('the merged set is held to 25 parameters', () {
      final defaults = numbered(20, 'd');
      expect(paramsReason(mergeEventParameters(defaults, numbered(5))), isNull);
      expect(
        paramsReason(mergeEventParameters(defaults, numbered(6))),
        'event params',
      );
      // An event parameter that replaces a default does not add one.
      expect(
        paramsReason(mergeEventParameters(defaults, {...numbered(5), 'd1': 0})),
        isNull,
      );
    });

    test('an update adds and replaces, a null value removes', () {
      final current = <String, Object>{'a': 1, 'b': 2};

      expect(updateDefaultParameters(current, {'b': 3, 'c': 4, 'a': null}), {
        'b': 3,
        'c': 4,
      });
      expect(current, {'a': 1, 'b': 2}, reason: 'left unchanged');
      expect(updateDefaultParameters(current, {'x': null}), current);
    });

    test('a null update clears them', () {
      expect(updateDefaultParameters({'a': 1}, null), isEmpty);
    });

    test('are checked as event parameters', () {
      expect(checkEventParameters(numbered(25)), isNull);
      expect(checkEventParameters(numbered(26))?.reason, 'event params');
      expect(checkEventParameters({'bad-key': 1})?.reason, 'event params');
      expect(checkEventParameters(null), isNull);
    });

    test('are at most 23, so the automatic events still fit', () {
      expect(checkDefaultEventParameters(numbered(23)), isNull);
      final error = checkDefaultEventParameters(numbered(24))!;
      expect(error.reason, 'event params');
      expect(error.name, 'defaultParameters');
      expect(error.message, contains('at most 23'));
      expect(
        checkDefaultEventParameters({'bad-key': 1})?.reason,
        'event params',
      );
    });
  });

  test('the error is an ArgumentError with the value and its name', () {
    final error = checkUserProperty('plan', 'v' * 37)!;

    expect(error, isA<ArgumentError>());
    expect(error.name, 'value');
    expect(error.invalidValue, 'v' * 37);
    expect(error.toString(), contains('longer than 36 characters'));
  });
}
