import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_crashlytics/src/core/queue.dart';

const key = 'supabase_crashlytics.queue';

Map<String, Object?> item(String type, String id, [String pad = '']) => {
  'type': type,
  'id': id,
  if (pad.isNotEmpty) 'pad': pad,
};

QueuedItem add(ItemQueue queue, Map<String, Object?> item) {
  final json = jsonEncode(item);
  return queue.add(item, json, utf8.encode(json).length);
}

List<Object?> ids(ItemQueue queue) => [
  for (final entry in queue.entries) entry.item['id'],
];

void main() {
  late SharedPreferences prefs;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
  });

  test('keeps 1000 items, dropping the oldest event first', () {
    final queue = ItemQueue(prefs);
    add(queue, item('crash', 'c'));
    for (var i = 0; i < 1000; i++) {
      add(queue, item('event', 'e$i'));
    }

    expect(queue.length, 1000);
    expect(ids(queue).first, 'c');
    expect(ids(queue)[1], 'e1');
    expect(ids(queue).last, 'e999');
  });

  test('keeps 2 MiB, dropping the oldest event first', () {
    final queue = ItemQueue(prefs);
    final pad = 'x' * (100 * 1024);
    add(queue, item('session', 's', pad));
    for (var i = 0; i < 21; i++) {
      add(queue, item('event', 'e$i', pad));
    }

    expect(queue.bytes, lessThanOrEqualTo(2 * 1024 * 1024));
    expect(queue.length, 20);
    expect(ids(queue), ['s', for (var i = 2; i < 21; i++) 'e$i']);
  });

  test('drops events, then traces, user properties, sessions, crashes', () {
    final queue = ItemQueue(prefs, maxItems: 5);
    add(queue, item('crash', 'c1'));
    add(queue, item('session', 's1'));
    add(queue, item('user_property', 'u1'));
    add(queue, item('trace', 't1'));
    add(queue, item('event', 'e1'));

    final order = <Object?>[];
    for (final type in ['crash', 'crash', 'crash', 'crash', 'crash']) {
      final before = ids(queue).toSet();
      add(queue, item(type, 'n${order.length}'));
      order.addAll(before.difference(ids(queue).toSet()));
    }

    expect(order, ['e1', 't1', 'u1', 's1', 'c1']);
    expect(ids(queue), ['n0', 'n1', 'n2', 'n3', 'n4']);
  });

  test('a new item can be the one dropped', () {
    final queue = ItemQueue(prefs, maxItems: 2);
    add(queue, item('crash', 'c1'));
    add(queue, item('crash', 'c2'));
    add(queue, item('event', 'e1'));

    expect(ids(queue), ['c1', 'c2']);
  });

  test('an item with a queued id replaces it, at the end', () {
    final queue = ItemQueue(prefs);
    final old = add(queue, item('session', 's'));
    add(queue, item('event', 'e'));
    final fresh = add(queue, {...item('session', 's'), 'last_seen_at': 'b'});

    expect(ids(queue), ['e', 's']);
    // A send of the old copy that ends now removes nothing.
    queue.removeEntries([old]);
    expect(queue.entries.last, same(fresh));
    expect(queue.length, 2);
  });

  test('survives a restart', () async {
    final queue = ItemQueue(prefs);
    add(queue, item('crash', 'c', 'ü'));
    add(queue, item('event', 'e'));
    await queue.save();

    final restarted = ItemQueue(prefs)..load();

    expect(ids(restarted), ['c', 'e']);
    expect(restarted.entries.first.item['pad'], 'ü');
    expect(restarted.bytes, queue.bytes);
    expect(
      prefs.getString(key),
      '[${jsonEncode(item('crash', 'c', 'ü'))},'
      '${jsonEncode(item('event', 'e'))}]',
    );
  });

  test('two quick changes are both stored', () async {
    final queue = ItemQueue(prefs);
    add(queue, item('event', 'a'));
    final first = queue.save();
    add(queue, item('event', 'b'));
    final second = queue.save();
    add(queue, item('event', 'c'));
    final third = queue.save();

    expect(identical(second, third), isTrue);
    await Future.wait([first, second, third]);
    expect(ids(ItemQueue(prefs)..load()), ['a', 'b', 'c']);
  });

  test('an emptied queue is stored empty', () async {
    final queue = ItemQueue(prefs);
    add(queue, item('event', 'a'));
    await queue.save();
    expect(queue.bytes, greaterThan(2));
    queue.removeWhere((_) => true);
    expect(queue.bytes, 2);
    await queue.save();
    expect(prefs.getString(key), '[]');
  });

  test('load skips what is not a queued item', () async {
    SharedPreferences.setMockInitialValues({
      key: jsonEncode([
        item('event', 'ok'),
        {'type': 'event'},
        {'id': 'x'},
        'text',
        {'type': 1, 'id': 'y'},
      ]),
    });
    prefs = await SharedPreferences.getInstance();

    expect(ids(ItemQueue(prefs)..load()), ['ok']);
  });

  test('load drops an unreadable or wrong-shaped queue', () async {
    for (final stored in ['{not json', '{"a": 1}']) {
      SharedPreferences.setMockInitialValues({key: stored});
      prefs = await SharedPreferences.getInstance();

      expect(
        ItemQueue(prefs)..load(),
        isA<ItemQueue>().having((queue) => queue.length, 'length', 0),
      );
    }
  });

  test('load trims a queue stored with larger limits', () async {
    final big = ItemQueue(prefs);
    for (var i = 0; i < 5; i++) {
      add(big, item('event', 'e$i'));
    }
    await big.save();

    expect(ids(ItemQueue(prefs, maxItems: 3)..load()), ['e2', 'e3', 'e4']);
  });
}
