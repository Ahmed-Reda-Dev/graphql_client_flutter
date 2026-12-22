import 'dart:async';

import 'package:meta/meta.dart';

import '../json.dart';
import '../response/graphql_exception.dart';
import 'queued_mutation.dart';

/// How the `OfflineQueue` treats an operation. Pass it to the client by
/// operation name (`GraphQLClient(offlineMutations: ...)`), so that it also
/// applies to mutations restored after a restart.
///
/// ```dart
/// offlineMutations: {
///   'AddTask': OfflineMutation(
///     // The last answer may have been lost: look before sending again.
///     beforeSend: (mutation) async =>
///         mutation.wasSent && await isOnServer(mutation.variables['id'])
///             ? const SendDecision.done()
///             : const SendDecision.send(),
///   ),
/// }
/// ```
@immutable
final class OfflineMutation {
  /// Creates options; every one is optional.
  const OfflineMutation({
    this.line,
    this.keepWhenDone = false,
    this.beforeSend,
    this.onFailure,
  });

  /// Mutations in the same line are sent one after another, in order. Lines
  /// don't wait for each other, so a problem in one never holds back
  /// another. Without a name, a mutation goes in one shared line.
  final String? line;

  /// Whether a delivered or rejected mutation stays in
  /// `OfflineQueue.mutations` (also after a restart) until the app removes
  /// it, e.g. to tell the user that something was not saved.
  final bool keepWhenDone;

  /// Asked before every attempt. Without it, every attempt is sent.
  ///
  /// It may use the client, and may change `extra` or remove the mutation,
  /// but must not wait for its own line (`OfflineQueue.exclusive`).
  /// If [QueuedMutation.variables] are updated while it runs, it is asked
  /// again. If it throws, the error is reported to the current [Zone] and
  /// the mutation is tried again later.
  final FutureOr<SendDecision> Function(QueuedMutation mutation)? beforeSend;

  /// Asked after a failed attempt: the server was unreachable, or answered
  /// with errors.
  ///
  /// Without it, a mutation is kept while sending it may succeed later (see
  /// `OfflineQueue`) and rejected otherwise. If it throws, the error is
  /// reported to the current [Zone] and the mutation is tried again later.
  final FailureDecision Function(
    QueuedMutation mutation,
    GraphQLException error,
  )? onFailure;
}

/// What to do with a mutation that is about to be sent.
@immutable
sealed class SendDecision {
  const SendDecision._();

  /// Send it, with other [variables] if given.
  const factory SendDecision.send({JsonMap? variables}) = SendIt;

  /// The server already has it: finish as if it had just answered [data].
  ///
  /// A `mutate` call that still waits needs [data] (or its optimistic
  /// response) to succeed.
  const factory SendDecision.done({JsonMap? data}) = AlreadyDone;

  /// Give up: it will never succeed.
  const factory SendDecision.reject(GraphQLException reason) = RejectIt;

  /// Not now. It is asked again on the next retry, and what is queued
  /// behind it waits too.
  ///
  /// Pass the [reason] if a request failed. When the server was
  /// unreachable, any sign that it is back starts the next try; otherwise
  /// only the retry delay does.
  const factory SendDecision.later({GraphQLException? reason}) = SendLater;

  /// Not now, but go on with the next one. See [FailureDecision.skip].
  const factory SendDecision.skip() = SkipIt;
}

/// See [SendDecision.send].
final class SendIt extends SendDecision {
  /// Creates the decision.
  const SendIt({this.variables}) : super._();

  /// Replaces the mutation's variables, when not null.
  final JsonMap? variables;
}

/// See [SendDecision.done].
final class AlreadyDone extends SendDecision {
  /// Creates the decision.
  const AlreadyDone({this.data}) : super._();

  /// Used as the server's answer.
  final JsonMap? data;
}

/// See [SendDecision.reject].
final class RejectIt extends SendDecision {
  /// Creates the decision.
  const RejectIt(this.reason) : super._();

  /// Becomes [QueuedMutation.error].
  final GraphQLException reason;
}

/// See [SendDecision.later].
final class SendLater extends SendDecision {
  /// Creates the decision.
  const SendLater({this.reason}) : super._();

  /// Why it has to wait.
  final GraphQLException? reason;
}

/// See [SendDecision.skip].
final class SkipIt extends SendDecision {
  /// Creates the decision.
  const SkipIt() : super._();
}

/// What to do with a mutation that failed.
enum FailureDecision {
  /// Try it again later. What is queued behind it waits.
  retry,

  /// Keep it, but go on with the next one. It is tried again after the next
  /// delivery, on `OfflineQueue.flush`, and after a restart.
  skip,

  /// Give up.
  reject,
}
