import 'dart:math';

/// Whether a session's traces are recorded, drawn once per session from
/// [random]: always for a [rate] of 1, never for 0, and otherwise with the
/// probability [rate].
bool sampleSession(double rate, Random random) => random.nextDouble() < rate;
