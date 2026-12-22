import 'dart:async';

import 'package:meta/meta.dart';

import '../json.dart';
import '../request/cancellation_token.dart';
import '../request/graphql_document.dart';
import '../request/graphql_request.dart';
import '../response/graphql_error.dart';
import '../response/graphql_exception.dart';
import '../response/graphql_response.dart';

/// Where a [QueuedMutation] stands.
enum QueuedMutationStatus {
  /// Waiting to be sent, or on its way.
  waiting,

  /// The server accepted it.
  delivered,

  /// It will not be sent again; [QueuedMutation.error] says why.
  rejected,
}

/// A mutation in the `OfflineQueue`, as it was when it was read.
@immutable
final class QueuedMutation {
  /// Created by the queue.
  @internal
  const QueuedMutation({
    required this.id,
    required this.operationName,
    required this.variables,
    required this.extra,
    required this.createdAt,
    required this.status,
    required this.wasSent,
    this.data,
    this.error,
  });

  /// Identifies it in the queue, also after a restart.
  final String id;

  /// The operation's name.
  final String? operationName;

  /// The operation's variables.
  final JsonMap variables;

  /// The app's own data, as given to `queueMutation` or `update`.
  final JsonMap extra;

  /// When it was queued.
  final DateTime createdAt;

  /// Where it stands.
  final QueuedMutationStatus status;

  /// Whether a request left the device, so the server may have run it even
  /// if no answer arrived.
  ///
  /// This is saved before the request leaves. Only if the device can't write
  /// at that moment (a full disk) and the app is then killed, is it false
  /// although a request left.
  final bool wasSent;

  /// The server's answer, once delivered.
  final JsonMap? data;

  /// Why it was rejected.
  final GraphQLException? error;
}

/// The queue's own, changeable record of a mutation.
@internal
final class QueueEntry {
  /// Creates an entry.
  QueueEntry({
    required this.id,
    required this.request,
    required this.createdAt,
    this.optimisticResponse,
    this.extra = const {},
    this.wasSent = false,
    this.status = QueuedMutationStatus.waiting,
    this.data,
    this.error,
    this.owner,
    this.completer,
  });

  /// Reads an entry saved by this version or by 2.6. Returns null if it
  /// cannot be used.
  static QueueEntry? tryFromJson(JsonMap json) {
    final (id, document, variables) =
        (json['id'], json['document'], json['variables']);
    if (id is! String || document is! String || variables is! JsonMap) {
      return null;
    }
    final status = switch (json['status']) {
      null => QueuedMutationStatus.waiting,
      final name => QueuedMutationStatus.values.asNameMap()[name],
    };
    if (status == null) return null;
    final (operationName, optimisticResponse, extra) =
        (json['operationName'], json['optimisticResponse'], json['extra']);
    final (createdAt, data, owner) =
        (json['createdAt'], json['data'], json['owner']);
    try {
      return QueueEntry(
        id: id,
        request: GraphQLRequest(
          document: GraphQLDocument.parse(
            document,
            operationName: operationName is String ? operationName : null,
            addTypename: false, // The saved document already has them.
          ),
          variables: variables,
        ),
        optimisticResponse:
            optimisticResponse is JsonMap ? optimisticResponse : null,
        extra: extra is JsonMap ? extra : const {},
        createdAt: createdAt is int
            ? DateTime.fromMicrosecondsSinceEpoch(createdAt)
            : DateTime.now(),
        // 2.6 did not record it, so assume the server may have it.
        wasSent: json['wasSent'] != false,
        status: status,
        data: data is JsonMap ? data : null,
        error: _errorFromJson(json['error']),
        owner: owner is String ? owner : null,
      );
    } on GraphQLException {
      return null;
    }
  }

  /// See [QueuedMutation.id].
  final String id;

  /// What is sent.
  GraphQLRequest request;

  /// Data shown until the server answers.
  final JsonMap? optimisticResponse;

  /// See [QueuedMutation.extra].
  JsonMap extra;

  /// See [QueuedMutation.createdAt].
  final DateTime createdAt;

  /// See [QueuedMutation.wasSent].
  bool wasSent;

  /// See [QueuedMutation.status].
  QueuedMutationStatus status;

  /// See [QueuedMutation.data].
  JsonMap? data;

  /// See [QueuedMutation.error].
  GraphQLException? error;

  /// Whose it is; null when it was queued without an owner.
  final String? owner;

  /// The call waiting for the answer. Null after a restart, after the owner
  /// changed, and for `queueMutation`.
  Completer<GraphQLResponse>? completer;

  /// Completes when the first save ended; null when nobody waits for it.
  Future<void>? saving;

  /// Whether a request is on its way.
  bool isSending = false;

  /// Ends the request that is on its way.
  CancellationToken? cancelToken;

  /// Whether the cache was cleared while [completer]'s call was waiting. The
  /// queue then looks after its data, because the call no longer does.
  bool outlivedCache = false;

  /// Whether it still has to be delivered.
  bool get isWaiting => status == QueuedMutationStatus.waiting;

  /// What the app sees.
  QueuedMutation get snapshot => QueuedMutation(
        id: id,
        operationName: request.operationName,
        variables: Map.unmodifiable(request.variables),
        extra: Map.unmodifiable(extra),
        createdAt: createdAt,
        status: status,
        wasSent: wasSent,
        data: data,
        error: error,
      );

  /// Headers are not saved: they may hold credentials, which the client
  /// adds again when the mutation is sent.
  JsonMap toJson() => {
        'id': id,
        'document': request.document.printed,
        'operationName': request.operationName,
        'variables': request.variables,
        if (isWaiting &&
            optimisticResponse != null &&
            isJsonValue(optimisticResponse))
          'optimisticResponse': optimisticResponse,
        if (extra.isNotEmpty) 'extra': extra,
        'createdAt': createdAt.microsecondsSinceEpoch,
        'wasSent': wasSent,
        if (owner != null) 'owner': owner,
        if (!isWaiting) 'status': status.name,
        if (data != null) 'data': data,
        if (error case final error?) 'error': _errorToJson(error),
      };

  /// Everything but the cause and stack trace, which cannot be saved.
  static JsonMap _errorToJson(GraphQLException error) => {
        'kind': error.kind.name,
        'message': error.message,
        'statusCode': error.statusCode,
        'operationName': error.operationName,
        'errors': [
          for (final e in error.errors)
            if (isJsonValue(e.extensions))
              e.toJson()
            else
              GraphQLError(message: e.message).toJson(),
        ],
      };

  static GraphQLException? _errorFromJson(Object? json) {
    if (json is! JsonMap) return null;
    final (message, statusCode, operationName, errors) = (
      json['message'],
      json['statusCode'],
      json['operationName'],
      json['errors'],
    );
    return GraphQLException(
      GraphQLErrorKind.values.asNameMap()[json['kind']] ??
          GraphQLErrorKind.unknown,
      message is String ? message : '',
      statusCode: statusCode is int ? statusCode : null,
      operationName: operationName is String ? operationName : null,
      errors: errors is List
          ? errors.whereType<JsonMap>().map(GraphQLError.fromJson).toList()
          : const [],
    );
  }
}
