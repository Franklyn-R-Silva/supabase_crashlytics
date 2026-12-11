import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_crashlytics/src/performance/sampling.dart';

void main() {
  int sampled(double rate, int seed) {
    final random = Random(seed);
    return [
      for (var i = 0; i < 1000; i++) sampleSession(rate, random),
    ].where((sampled) => sampled).length;
  }

  test('a rate of 0 samples no session', () {
    expect(sampled(0, 1), 0);
  });

  test('a rate of 1 samples every session', () {
    expect(sampled(1, 1), 1000);
  });

  test('a rate of 0.5 samples about half, as the random decides', () {
    final draws = Random(7);
    final expected = [
      for (var i = 0; i < 1000; i++) draws.nextDouble() < 0.5,
    ].where((sampled) => sampled).length;

    expect(sampled(0.5, 7), expected);
    expect(expected, inInclusiveRange(450, 550));
  });
}
