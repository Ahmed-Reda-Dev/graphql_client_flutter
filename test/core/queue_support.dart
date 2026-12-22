import 'dart:async';
import 'dart:convert';

import 'package:graphql_client_flutter/graphql_client_flutter.dart';

/// The store entry that holds the queue.
const queueKey = r'$offlineQueue';

const addTask = r'''
  mutation AddTask($title: String!) { addTask(title: $title) { ok } }
''';

/// A store that "saves" on [flush], like a file: [saved] is what a new start
/// would load. [gate] holds writes back; [failure] makes them fail.
final class FakeDisk implements Store {
  FakeDisk([Map<String, JsonMap>? saved]) : _memory = InMemoryStore(saved) {
    this.saved = _snapshot();
  }

  final InMemoryStore _memory;
  late Map<String, JsonMap> saved;
  Completer<void>? gate;
  Object? failure;

  Map<String, JsonMap> _snapshot() => {
        for (final id in _memory.keys)
          id: jsonDecode(jsonEncode(_memory.get(id))) as JsonMap,
      };

  /// The queue entries on disk.
  List<JsonMap> get savedQueue =>
      (saved[queueKey]?['mutations'] as List?)?.cast<JsonMap>() ?? const [];

  /// What the app finds when it is started again now.
  FakeDisk restarted() => FakeDisk(saved);

  @override
  JsonMap? get(String id) => _memory.get(id);

  @override
  void put(String id, JsonMap? value) => _memory.put(id, value);

  @override
  void putAll(Map<String, JsonMap?> entries) => _memory.putAll(entries);

  @override
  void delete(String id) => _memory.delete(id);

  @override
  void clear() {
    _memory.clear();
    saved = {};
  }

  @override
  Iterable<String> get keys => _memory.keys;

  @override
  Future<void> flush() async {
    final snapshot = _snapshot();
    await gate?.future;
    if (failure case final failure?) throw failure;
    saved = snapshot;
  }

  @override
  Future<void> close() async {}
}
