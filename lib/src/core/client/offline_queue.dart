import 'dart:async';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:meta/meta.dart';

import '../cache/graphql_cache.dart';
import '../json.dart';
import '../request/cancellation_token.dart';
import '../request/graphql_request.dart';
import '../response/graphql_exception.dart';
import '../response/graphql_response.dart';
import 'graphql_observer.dart';
import 'offline_mutation.dart';
import 'queue_line.dart';
import 'queued_mutation.dart';

/// Sends one request, throwing a [GraphQLException] on failure.
typedef RequestSender = Future<GraphQLResponse> Function(
  GraphQLRequest request, {
  CancellationToken? cancelToken,
});

/// How long to wait before the [attempt]th automatic retry (1-based).
typedef RetryDelay = Duration Function(int attempt);

/// Mutations that wait for the network: those made with
/// `GraphQLClient.queueMutation`, or `mutate` with `queueIfOffline: true`.
///
/// They are saved in the cache's store (so they survive restarts, encrypted
/// if the store uses a codec) and sent one at a time, in order; use
/// [OfflineMutation.line] for independent orders. A mutation
/// stays queued while sending it may succeed later: the server is
/// unreachable (also behind the login page of a public network), times out,
/// fails (5xx), asks to try again later (408, 425, 429) or asks for
/// credentials (401 or `UNAUTHENTICATED`, e.g. before the token is restored
/// at startup). Any other answer, a success or a rejection, removes it.
/// Every attempt, including those for mutations restored after a restart, is
/// reported to `GraphQLObserver`s.
///
/// The queue retries when the client comes back online
/// (`GraphQLClient.setOnline`), when the app returns to the foreground,
/// after any answer from the server, and on a backoff timer. When the server
/// itself failed (5xx, too many requests), or when a try started by an
/// answer failed too, only the timer and [flush] do.
///
/// Mutations restored after a restart get their optimistic response back,
/// but not their `update` callback (code cannot be saved); the server's
/// answer still updates the normalized objects it returns.
///
/// Delivery is at least once: if an answer is lost, or the app is killed
/// while a mutation is in flight, it is sent again. When duplicates matter,
/// make queued mutations idempotent (e.g. pass a client-generated id), or
/// check with the server first in [OfflineMutation.beforeSend].
final class OfflineQueue extends GraphQLObserver {
  /// Created by the client; restores mutations saved in [cache].
  @internal
  OfflineQueue({
    required GraphQLCache cache,
    required RequestSender send,
    RetryDelay? retryDelay,
    Map<String, OfflineMutation> options = const {},
  })  : _cache = cache,
        _send = send,
        _retryDelay = retryDelay ?? _defaultRetryDelay,
        _options = options {
    _restore();
  }

  final GraphQLCache _cache;
  final RequestSender _send;
  final RetryDelay _retryDelay;
  final Map<String, OfflineMutation> _options;
  final _items = <QueueEntry>[];

  /// Saved entries this version cannot use, e.g. from a newer one. They are
  /// kept for it.
  final _unreadable = <JsonMap>[];
  final _changes = StreamController<int>.broadcast();
  final _lines = <String?, QueueLine>{};
  String? _owner;
  int _nextId = 0;
  bool _paused = false;
  bool _closed = false;

  static Duration _defaultRetryDelay(int attempt) =>
      Duration(seconds: math.min(60, 1 << math.min(attempt, 6)));

  /// How many mutations are waiting to be delivered.
  int get length => _visible.where((item) => item.isWaiting).length;

  /// The queued mutations, oldest first. Includes the delivered and rejected
  /// ones that [OfflineMutation.keepWhenDone] keeps.
  List<QueuedMutation> get mutations =>
      List.unmodifiable([for (final item in _visible) item.snapshot]);

  /// Emits [length] whenever a mutation is added, changed or removed, e.g.
  /// to show "3 changes waiting".
  Stream<int> get changes => _changes.stream;

  /// Sends the waiting mutations now, including those that were skipped.
  ///
  /// Completes when none is left to try, or when the server is still
  /// unreachable (the rest stay queued).
  Future<void> flush() async {
    await Future.wait([
      for (final line in _linesInUse()) _start(line..skipped.clear()),
    ]);
  }

  /// Runs [action] while nothing in [line] is being sent, and returns its
  /// result. Sends in that line wait until it ends.
  ///
  /// Use it to read data that the mutations in [line] change: the answer is
  /// then never older than a delivery that happened meanwhile. Don't wait
  /// for the same line in [action] or [OfflineMutation.beforeSend], neither
  /// with this method nor with a `mutate` call that is queued there: it would
  /// wait for itself.
  Future<T> exclusive<T>(String line, Future<T> Function() action) =>
      _lineNamed(line).locked(action);

  /// Sets who is signed in, e.g. a user id. Call it at start-up and whenever
  /// that changes.
  ///
  /// Mutations belong to the owner they were queued for. The others stay
  /// saved, but are neither visible nor sent until their owner is back.
  /// Those queued without an owner belong to everyone.
  ///
  /// When a session ends, set null before a new access token exists.
  /// Otherwise the last user's mutations could go out with the next user's
  /// token.
  ///
  /// Calls still waiting for an answer end with a
  /// [GraphQLErrorKind.cancelled] failure; their mutations stay queued. One
  /// that is being sent is cancelled, and sent again when its owner is back.
  void setOwner(String? owner) {
    if (owner == _owner || _closed) return;
    final before = _visible.toSet();
    _owner = owner;
    final after = _visible.toSet();
    before.difference(after).forEach(_detach);
    after.difference(before).forEach(_showOptimistic);
    _lines.values.forEach(_startOver);
    _notify();
    unawaited(flush());
  }

  /// Changes a mutation and saves it with the cache's next write; await
  /// `client.cache.flush()` to know that it is saved.
  ///
  /// Returns false, changing nothing, if there is no such mutation, if it is
  /// being sent right now, or if [variables] would change one that was sent
  /// before (the server may already have it) or that is done.
  bool update(String id, {JsonMap? variables, JsonMap? extra}) {
    final item = _visible.firstWhereOrNull((item) => item.id == id);
    if (item == null || item.isSending) return false;
    if (variables != null && (item.wasSent || !item.isWaiting)) return false;
    _checkJson(item.request, variables ?? const {}, extra ?? const {});
    if (variables != null &&
        !_equality.equals(variables, item.request.variables)) {
      item.request = item.request.withVariables(copyJson(variables));
    }
    if (extra != null) item.extra = copyJson(extra);
    _save();
    _notify();
    return true;
  }

  /// Drops the mutations with these [ids]. A `mutate` call waiting for one
  /// ends with a [GraphQLErrorKind.cancelled] failure.
  ///
  /// One that is being sent is cancelled, but may still have reached the
  /// server; its answer is ignored.
  void remove(Iterable<String> ids) {
    final wanted = ids.toSet();
    final removed = [
      for (final item in _visible)
        if (wanted.contains(item.id)) item,
    ];
    // Those that failed: what comes next need not wait out their delay.
    final unblocked = {
      for (final item in removed)
        if (identical(_next(_lineOf(item)), item)) _lineOf(item),
    };
    _discard(removed);
    for (final line in unblocked) {
      if (line.running != null) continue;
      _startOver(line);
      _startIfAllowed(line);
    }
  }

  /// Discards the current owner's mutations, also those that are done. Calls
  /// waiting for one complete with a [GraphQLErrorKind.cancelled] failure.
  Future<void> clear() async {
    for (final line in _lines.values) {
      line.stopWaiting();
    }
    _unreadable.removeWhere(
      (json) => json['owner'] == null || json['owner'] == _owner,
    );
    _discard(_visible.toList());
    _save();
  }

  static void _startOver(QueueLine line) => line
    ..stopWaiting()
    ..failedAttempts = 0;

  void _discard(List<QueueEntry> discarded) {
    if (discarded.isEmpty) return;
    discarded.forEach(_items.remove);
    _save();
    _notify();
    for (final item in discarded) {
      // The next user's token must not go out with it.
      item.cancelToken?.cancel();
      _complete(item, error: _cancelled('The mutation was discarded'));
    }
  }

  // Client API ---------------------------------------------------------------

  /// Queues [request] and completes with the server's response once it has
  /// been delivered. Throws a [GraphQLException] if the server rejected it,
  /// or if it cannot be queued (variables that are not JSON, like files).
  @internal
  Future<GraphQLResponse> enqueue(
    GraphQLRequest request, {
    JsonMap? optimisticResponse,
  }) {
    _checkOpen();
    _checkJson(request, request.variables);
    final item = QueueEntry(
      id: _newId(),
      request: _copy(request),
      optimisticResponse: optimisticResponse,
      createdAt: DateTime.now(),
      owner: _owner,
      completer: Completer<GraphQLResponse>(),
    );
    _items.add(item);
    _save();
    _notify();
    _startIfAllowed(_lineOf(item));
    return item.completer!.future;
  }

  /// Queues [request] and completes once it is saved on the device.
  ///
  /// Throws a [GraphQLException], leaving nothing queued, if it cannot be
  /// saved.
  @internal
  Future<QueuedMutation> add(GraphQLRequest request, JsonMap extra) async {
    _checkOpen();
    _checkJson(request, request.variables, extra);
    final saved = Completer<void>();
    final item = QueueEntry(
      id: _newId(),
      request: _copy(request),
      extra: copyJson(extra),
      createdAt: DateTime.now(),
      owner: _owner,
    )..saving = saved.future;
    _items.add(item);
    _save();
    _notify();
    try {
      await _cache.store.flush();
    } catch (e, stackTrace) {
      _discard([item]);
      throw GraphQLException(
        GraphQLErrorKind.unknown,
        'The mutation was not queued because it could not be saved',
        operationName: request.operationName,
        cause: e,
        stackTrace: stackTrace,
      );
    } finally {
      item.saving = null;
      saved.complete();
    }
    _startIfAllowed(_lineOf(item));
    return item.snapshot;
  }

  void _checkOpen() {
    if (_closed) throw _cancelled('The client was disposed');
  }

  /// The caller may go on using its variables, e.g. for the next mutation.
  static GraphQLRequest _copy(GraphQLRequest request) =>
      request.withVariables(copyJson(request.variables));

  static void _checkJson(
    GraphQLRequest request,
    JsonMap variables, [
    JsonMap extra = const {},
  ]) {
    if (isJsonValue(variables) && isJsonValue(extra)) return;
    throw GraphQLException(
      GraphQLErrorKind.invalidRequest,
      'Only JSON values can be queued; file uploads, dates and NaN cannot',
      operationName: request.operationName,
    );
  }

  /// Stops sending while the device is offline; resuming sends the queue.
  @internal
  void setPaused(bool paused) {
    if (_closed) return;
    _paused = paused;
    if (paused) {
      for (final line in _lines.values) {
        line.stopWaiting();
      }
    } else {
      unawaited(flush());
    }
  }

  /// Ends calls still waiting (their mutations stay saved for the next
  /// start) and stops retrying.
  @internal
  Future<void> close() async {
    // A send still in flight must not retry or touch the closed store; its
    // mutation stays saved and is sent again after the next start.
    _closed = _paused = true;
    for (final line in _lines.values) {
      line.stopWaiting();
    }
    for (final item in _items) {
      if (item.completer case final completer? when !completer.isCompleted) {
        completer.completeError(_cancelled(
          'The client was disposed; the mutation stays queued and is sent '
          'after the next start',
        ));
      }
    }
    await _changes.close();
  }

  /// A response arrived, so the server is reachable: send the queue.
  @override
  void onResponse(
    GraphQLRequest request,
    GraphQLResponse response,
    Duration elapsed,
  ) {
    for (final line in _linesInUse()) {
      if (line.running != null || line.retryTimer == null) continue;
      if (_paused || line.mustWait) continue;
      line.wokenByAnswer = true;
      unawaited(_start(line));
    }
  }

  // Owner and lines ----------------------------------------------------------

  /// What the current owner may see and send.
  Iterable<QueueEntry> get _visible => _items.where(_isVisible);

  bool _isVisible(QueueEntry item) =>
      item.owner == null || item.owner == _owner;

  OfflineMutation _optionsOf(QueueEntry item) =>
      _options[item.request.operationName] ?? const OfflineMutation();

  QueueLine _lineNamed(String? name) => _lines.putIfAbsent(name, QueueLine.new);

  QueueLine _lineOf(QueueEntry item) => _lineNamed(_optionsOf(item).line);

  /// The lines with something to send.
  Set<QueueLine> _linesInUse() => {
        for (final item in _visible)
          if (item.isWaiting) _lineOf(item),
      };

  /// Ends the call that waits for [item], which stays queued for its owner.
  void _detach(QueueEntry item) {
    _cache.removeOptimistic(item.id);
    item.cancelToken?.cancel();
    final completer = item.completer;
    item.completer = null;
    if (completer == null || completer.isCompleted) return;
    completer.completeError(_cancelled(
      'The user changed; the mutation stays queued until they are back',
    ));
  }

  /// Shows [item]'s optimistic data, unless the call that waits for it does.
  void _showOptimistic(QueueEntry item) {
    final optimistic = item.optimisticResponse;
    if (optimistic == null || !item.isWaiting) return;
    if (item.completer != null && !item.outlivedCache) return;
    try {
      _cache.recordOptimistic(
        item.id,
        (cache) => cache.writeQuery(item.request, optimistic),
      );
    } catch (e, stackTrace) {
      // Data that does not fit the document must not stop the app's start.
      Zone.current.handleUncaughtError(e, stackTrace);
    }
  }

  /// Empties the cache, but goes on showing what is waiting.
  @internal
  void clearCache() {
    _cache.clear();
    for (final item in _visible) {
      item.outlivedCache = item.completer != null;
      _showOptimistic(item);
    }
  }

  // Delivery -----------------------------------------------------------------

  /// Starts sending, unless that has to wait for the retry delay.
  void _startIfAllowed(QueueLine line) {
    if (_paused || line.mustWait) return;
    unawaited(_start(line));
  }

  /// Sends what is waiting in [line], one after another. Joins a run that is
  /// already going on.
  Future<void> _start(QueueLine line) {
    if (line.running case final running?) return running.future;
    final running = line.running = Completer<void>();
    line.stopWaiting();
    unawaited(_run(line, running));
    return running.future;
  }

  Future<void> _run(QueueLine line, Completer<void> running) async {
    try {
      while (!_paused) {
        final item = _next(line);
        if (item == null) return;
        if (!await line.locked(() => _attempt(item, line))) {
          return _scheduleRetry(line);
        }
      }
    } finally {
      // Together with the last look at the queue, so that nothing queued in
      // between is missed.
      line.running = null;
      running.complete();
    }
  }

  QueueEntry? _next(QueueLine line) => _visible.firstWhereOrNull(
        (item) =>
            item.isWaiting &&
            !line.skipped.contains(item) &&
            identical(_lineOf(item), line),
      );

  bool _canSend(QueueEntry item) =>
      !_paused && _items.contains(item) && _isVisible(item);

  /// Tries to deliver [item] once. Returns whether [line] can go on; false
  /// means it has to wait.
  Future<bool> _attempt(QueueEntry item, QueueLine line) async {
    if (item.saving case final saving?) {
      await saving;
      return true; // Look again: it is gone if saving failed.
    }
    if (!_canSend(item)) return true; // It waited for [exclusive].
    switch (await _decide(item)) {
      case null:
        return true;
      case SendLater(:final reason):
        line.mustWait = !_isUnreachable(reason);
        return false;
      case SkipIt():
        line.skipped.add(item);
        return true;
      case AlreadyDone(:final data):
        _end(
          item,
          line,
          response: GraphQLResponse(data: data ?? item.optimisticResponse),
        );
        return true;
      case RejectIt(:final reason):
        _end(item, line, error: reason);
        return true;
      case SendIt(:final variables):
        return _deliver(item, line, variables);
    }
  }

  /// Asks the app what to do with [item]. Returns null if it can no longer
  /// be sent.
  Future<SendDecision?> _decide(QueueEntry item) async {
    final ask = _optionsOf(item).beforeSend;
    if (ask == null) return const SendDecision.send();
    for (var round = 0; round < _maxRounds; round++) {
      final asked = item.request;
      SendDecision decision;
      try {
        decision = await ask(item.snapshot);
        if (decision
            case SendIt(variables: final json?) ||
                AlreadyDone(data: final json?)) {
          _checkJson(asked, json);
        }
      } catch (e, stackTrace) {
        Zone.current.handleUncaughtError(e, stackTrace);
        decision = const SendDecision.later();
      }
      if (!_canSend(item)) return null;
      // Changed by the user meanwhile: this decision is about old variables.
      if (identical(asked, item.request)) return decision;
    }
    return const SendDecision.later();
  }

  /// How often `beforeSend` is asked again at once because the variables
  /// changed. A user can't change them faster; a rule that always changes
  /// them itself could.
  static const _maxRounds = 10;

  /// Sends [item] and handles the answer. See [_attempt].
  Future<bool> _deliver(
    QueueEntry item,
    QueueLine line,
    JsonMap? variables,
  ) async {
    GraphQLResponse? response;
    GraphQLException? error;
    final generation = _cache.generation;
    final cancelToken = item.cancelToken = CancellationToken();
    item.isSending = true;
    try {
      await _markSent(item, variables);
      if (!_canSend(item)) return true;
      response = await _send(item.request, cancelToken: cancelToken);
      if (response.hasErrors) {
        error = GraphQLException.fromErrors(
          response.errors,
          statusCode: response.statusCode,
          operationName: item.request.operationName,
        );
      }
    } on GraphQLException catch (e) {
      error = e;
    } finally {
      item.isSending = false;
    }
    if (_closed || !_items.contains(item)) return true; // Drop the answer.
    if (error == null) {
      _end(
        item,
        line,
        response: response,
        isCacheable: generation == _cache.generation && _isVisible(item),
      );
      return true;
    }
    // The owner changed. It stays queued, for when they are back.
    if (cancelToken.isCancelled) return true;
    final decision = _onFailure(item, error, response);
    if (!_items.contains(item)) return true;
    switch (decision) {
      case FailureDecision.retry:
        line.mustWait = !_isUnreachable(error);
        return false;
      case FailureDecision.skip:
        line.skipped.add(item);
        return true;
      case FailureDecision.reject:
        _end(item, line, response: response, error: error);
        return true;
    }
  }

  FailureDecision _onFailure(
    QueueEntry item,
    GraphQLException error,
    GraphQLResponse? response,
  ) {
    final decide = _optionsOf(item).onFailure;
    if (decide == null) {
      return _isWorthRetrying(error, response)
          ? FailureDecision.retry
          : FailureDecision.reject;
    }
    try {
      return decide(item.snapshot, error);
    } catch (e, stackTrace) {
      Zone.current.handleUncaughtError(e, stackTrace);
      return FailureDecision.retry;
    }
  }

  /// Saves [variables], if they are new, and that a request is about to
  /// leave, so that after a crash the app knows the server may have it.
  Future<void> _markSent(QueueEntry item, JsonMap? variables) async {
    final isChanged = variables != null &&
        !_equality.equals(variables, item.request.variables);
    if (item.wasSent && !isChanged) return;
    if (isChanged) {
      item.request = item.request.withVariables(copyJson(variables));
    }
    item.wasSent = true;
    _save();
    try {
      await _cache.store.flush();
    } catch (_) {
      // Sending still helps the user more than waiting for the disk. The
      // store tries again on its own, and reports it if that fails too.
      _save();
    }
  }

  static const _equality = DeepCollectionEquality();

  /// Whether a mutation that failed this way may succeed later. A timeout
  /// may mean the server ran it; delivery is at least once (see above).
  static bool _isWorthRetrying(
    GraphQLException error,
    GraphQLResponse? response,
  ) {
    if (response?.data != null) return false; // It ran.
    if (error.kind == GraphQLErrorKind.unauthenticated) return true;
    if (response == null &&
        (error.kind.isTransient ||
            error.kind == GraphQLErrorKind.invalidResponse)) {
      return true;
    }
    return switch (error.statusCode) {
      // Request timeout, too early, too many requests: the server did not
      // judge the mutation itself.
      408 || 425 || 429 => true,
      // A redirect: often the login page of a public network.
      final int status when status >= 300 && status < 400 => true,
      final int status => status >= 500,
      null => false,
    };
  }

  /// Whether a mutation failed because the server could not be asked at all,
  /// or not as this user yet: then any answer from it is a reason to try
  /// again. After any other failure, only the retry delay is.
  static bool _isUnreachable(GraphQLException? error) => switch (error?.kind) {
        GraphQLErrorKind.network ||
        GraphQLErrorKind.timeout ||
        GraphQLErrorKind.unauthenticated =>
          true,
        _ => false,
      };

  void _scheduleRetry(QueueLine line) {
    if (_paused) return;
    if (line.wokenByAnswer) line.mustWait = true;
    line
      ..wokenByAnswer = false
      ..retryTimer = Timer(_delayOf(++line.failedAttempts), () {
        if (!_paused) unawaited(_start(line));
      });
  }

  Duration _delayOf(int attempt) {
    try {
      return _retryDelay(attempt);
    } catch (e, stackTrace) {
      Zone.current.handleUncaughtError(e, stackTrace);
      return _defaultRetryDelay(attempt);
    }
  }

  /// Finishes [item]: delivered, or rejected with [error].
  ///
  /// [isCacheable] is false when the cache now belongs to someone else.
  void _end(
    QueueEntry item,
    QueueLine line, {
    GraphQLResponse? response,
    GraphQLException? error,
    bool isCacheable = true,
  }) {
    line
      ..failedAttempts = 0
      ..wokenByAnswer = false;
    if (error == null) line.skipped.clear();
    if (_optionsOf(item).keepWhenDone) {
      item
        ..status = error == null
            ? QueuedMutationStatus.delivered
            : QueuedMutationStatus.rejected
        ..data = error == null ? response?.data : null
        ..error = error;
    } else {
      _items.remove(item);
    }
    _save();
    _notify();
    _complete(
      item,
      response: response,
      error: error,
      isCacheable: isCacheable,
    );
  }

  /// Completes [item]'s call. Mutations restored after a restart have no
  /// caller, so their optimistic data and the server's answer are handled
  /// here.
  void _complete(
    QueueEntry item, {
    GraphQLResponse? response,
    GraphQLException? error,
    bool isCacheable = true,
  }) {
    _cache.removeOptimistic(item.id);
    final completer = item.completer;
    if (completer == null || item.outlivedCache) {
      try {
        if (response case GraphQLResponse(:final data?, hasErrors: false)
            when isCacheable) {
          _cache.writeQuery(item.request, data);
        }
      } catch (e, stackTrace) {
        // Data that does not fit the document must not stall the queue.
        Zone.current.handleUncaughtError(e, stackTrace);
      }
    }
    if (completer != null && !completer.isCompleted) {
      if (response != null) {
        completer.complete(response); // The call reads errors from it.
      } else {
        completer.completeError(error!);
      }
    }
  }

  // Persistence --------------------------------------------------------------

  void _save() {
    if (_items.isEmpty && _unreadable.isEmpty) {
      _cache.store.delete(GraphQLCache.queueId);
    } else {
      _cache.store.put(GraphQLCache.queueId, {
        'mutations': [
          ..._unreadable,
          for (final item in _items) item.toJson(),
        ],
      });
    }
  }

  void _notify() {
    if (!_changes.isClosed) _changes.add(length);
  }

  void _restore() {
    final saved = _cache.store.get(GraphQLCache.queueId)?['mutations'];
    if (saved is! List) return;
    for (final json in saved.whereType<JsonMap>()) {
      final item = QueueEntry.tryFromJson(json);
      if (item == null) {
        _unreadable.add(json);
      } else {
        _items.add(item);
      }
    }
    _visible.forEach(_showOptimistic);
    // Deferred so the client is fully built before the first request.
    if (length > 0) scheduleMicrotask(() => unawaited(flush()));
  }

  String _newId() =>
      'queued-${DateTime.now().microsecondsSinceEpoch}-${_nextId++}';

  static GraphQLException _cancelled(String message) =>
      GraphQLException(GraphQLErrorKind.cancelled, message);
}
