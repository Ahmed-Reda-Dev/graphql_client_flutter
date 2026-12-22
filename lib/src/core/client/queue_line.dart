import 'dart:async';

import 'package:meta/meta.dart';

import 'queued_mutation.dart';

/// Mutations that are sent one after another.
@internal
final class QueueLine {
  /// The run that is sending them, if any.
  Completer<void>? running;

  /// Starts the next try after a failure.
  Timer? retryTimer;

  /// Failures since the last delivery, for the retry delay.
  int failedAttempts = 0;

  /// Whether only [retryTimer] may start the next try.
  bool mustWait = false;

  /// Whether an answer to another request started the current try, before
  /// the retry delay was over. If that try fails too, the delay counts:
  /// otherwise lines that fail could keep waking each other with their
  /// answers.
  bool wokenByAnswer = false;

  /// Mutations not to try again before the next delivery.
  final Set<QueueEntry> skipped = {};

  Future<void> _lastTurn = Future.value();

  /// Runs [action] when everything passed here before has ended.
  Future<T> locked<T>(Future<T> Function() action) async {
    final previous = _lastTurn;
    final turn = Completer<void>();
    _lastTurn = turn.future;
    try {
      await previous;
      return await action();
    } finally {
      turn.complete();
    }
  }

  /// Cancels the wait for the next try.
  void stopWaiting() {
    retryTimer?.cancel();
    retryTimer = null;
    mustWait = false;
  }
}
