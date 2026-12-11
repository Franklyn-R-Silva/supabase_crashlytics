import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// One item in the [ItemQueue], with its JSON kept so the queue's size is
/// known without encoding it again.
///
/// Entries are compared by identity: an item recorded again with the same
/// id is a new entry, so a send that finishes after it never removes it.
class QueuedItem {
  /// [item] as [json], which is [bytes] long in UTF-8.
  QueuedItem(this.item, this.json, this.bytes);

  /// The item, unmodifiable.
  final Map<String, Object?> item;

  /// [item] encoded.
  final String json;

  /// The UTF-8 length of [json].
  final int bytes;

  /// The item's `type`.
  String get type => item['type'] as String;
}

/// The items waiting to be sent, in the order they were recorded, kept in
/// shared_preferences as one JSON list (docs/contract.md section 4).
class ItemQueue {
  /// A queue stored under [key] in [prefs], at most [maxItems] items and
  /// [maxBytes] serialized.
  ItemQueue(
    this._prefs, {
    this.key = 'supabase_crashlytics.queue',
    this.maxItems = 1000,
    this.maxBytes = 2 * 1024 * 1024,
  });

  /// Which type goes first when the queue is full: the oldest item of the
  /// first type present is dropped.
  ///
  /// The contract names events, traces, sessions and crashes; a user
  /// property is state like a session, so it goes before sessions.
  static const dropOrder = ['event', 'trace', 'user_property', 'session'];

  final SharedPreferences _prefs;

  /// The shared_preferences key.
  final String key;

  /// The most items kept.
  final int maxItems;

  /// The most bytes kept, as the stored JSON list.
  final int maxBytes;

  final _entries = <QueuedItem>[];
  int _itemBytes = 0;
  Future<void> _lastWrite = Future.value();
  Future<void>? _nextWrite;

  /// The entries, oldest first.
  List<QueuedItem> get entries => List.unmodifiable(_entries);

  /// How many items are queued.
  int get length => _entries.length;

  /// The size of the stored JSON list.
  int get bytes =>
      2 + _itemBytes + (_entries.isEmpty ? 0 : _entries.length - 1);

  /// Reads the stored queue. A value that is not a JSON list of objects with
  /// a `type` and an `id` is skipped, item by item.
  void load() {
    _entries.clear();
    _itemBytes = 0;
    final stored = _prefs.getString(key);
    if (stored == null) return;
    Object? decoded;
    try {
      decoded = jsonDecode(stored);
    } on FormatException catch (error) {
      debugPrint('supabase_crashlytics: dropped an unreadable queue: $error');
    }
    if (decoded is! List) return;
    for (final item in decoded) {
      if (item is Map<String, Object?> &&
          item['type'] is String &&
          item['id'] is String) {
        final json = jsonEncode(item);
        _append(
          QueuedItem(Map.unmodifiable(item), json, utf8.encode(json).length),
        );
      }
    }
    _trim();
  }

  /// Adds [item], encoded as [json] of [bytes] bytes, and returns its entry.
  ///
  /// A queued item with the same `id` is replaced, so a session sent again
  /// is queued once. Then, while the queue is over its limits, the oldest
  /// item of the first type in [dropOrder] is dropped, crashes last.
  QueuedItem add(Map<String, Object?> item, String json, int bytes) {
    final id = item['id'];
    removeWhere((queued) => queued['id'] == id);
    final entry = QueuedItem(Map.unmodifiable(item), json, bytes);
    _append(entry);
    _trim();
    return entry;
  }

  /// Removes [entries]; an entry already gone is skipped.
  void removeEntries(Iterable<QueuedItem> entries) {
    final gone = Set<QueuedItem>.identity()..addAll(entries);
    _removeWhereEntry(gone.contains);
  }

  /// Removes every item [test] is true for, and returns how many.
  int removeWhere(bool Function(Map<String, Object?> item) test) =>
      _removeWhereEntry((entry) => test(entry.item));

  /// Stores the queue as it is when the write starts.
  ///
  /// Writes run one at a time, and a call made while one is waiting joins
  /// it, so two quick changes are never written out of order.
  Future<void> save() => _nextWrite ??= _lastWrite = _lastWrite
      .catchError((Object _) {})
      .then((_) async {
        _nextWrite = null;
        await _prefs.setString(
          key,
          '[${_entries.map((entry) => entry.json).join(',')}]',
        );
      });

  void _append(QueuedItem entry) {
    _entries.add(entry);
    _itemBytes += entry.bytes;
  }

  int _removeWhereEntry(bool Function(QueuedItem entry) test) {
    final before = _entries.length;
    _entries.removeWhere((entry) {
      if (!test(entry)) return false;
      _itemBytes -= entry.bytes;
      return true;
    });
    return before - _entries.length;
  }

  void _trim() {
    while (_entries.isNotEmpty &&
        (_entries.length > maxItems || bytes > maxBytes)) {
      final victim = _oldestToDrop();
      _entries.remove(victim);
      _itemBytes -= victim.bytes;
    }
  }

  QueuedItem _oldestToDrop() {
    for (final type in dropOrder) {
      for (final entry in _entries) {
        if (entry.type == type) return entry;
      }
    }
    return _entries.first;
  }
}
