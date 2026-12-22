import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:graphql_client_flutter/graphql_client_flutter.dart';
import 'package:graphql_client_flutter/testing.dart';

import 'queue_support.dart';

const save = r'''
  mutation Save($title: String!) { save(title: $title) { id title } }
''';
const saveInput = r'''
  mutation Save($input: In!) { save(input: $input) { id title } }
''';
const other = r'''
  mutation Other($title: String!) { other(title: $title) { id title } }
''';
const ping = 'query Ping { ping }';
const getTask = 'query GetTask { task { id title } }';

const offline = GraphQLException(GraphQLErrorKind.network, 'offline');

JsonMap task(String title) => {
      '__typename': 'Task',
      'id': '1',
      'title': title,
    };

/// No automatic retry happens within a test.
Duration never(int _) => const Duration(minutes: 10);

Future<void> wait([int milliseconds = 20]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

final class FakeAdapter implements HttpClientAdapter {
  FakeAdapter(this.answer);

  final Future<ResponseBody> Function(RequestOptions options) answer;
  final tokens = <Object?>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    tokens.add(options.headers['Authorization']);
    return answer(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody json(Object body, [int status = 200]) => ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        'content-type': ['application/json'],
      },
    );

/// A store like the one on a phone, which fails to write as [failure] says.
final class PhoneStore extends BufferedStore {
  PhoneStore({super.onWriteError})
      : super({}, writeDelay: const Duration(milliseconds: 5));

  Object? failure;

  @override
  Future<void> persist(String contents) async {
    if (failure case final failure?) throw failure;
  }
}

void main() {
  late MockTransport mock;
  final reported = <Object>[];

  /// Runs [body], collecting uncaught errors in [reported].
  Future<void> guarded(Future<void> Function() body) {
    final done = Completer<void>();
    runZonedGuarded(
      () => body().then(done.complete, onError: done.completeError),
      (error, _) => reported.add(error),
    );
    return done.future;
  }

  GraphQLClient newClient({
    Store? store,
    Map<String, OfflineMutation> rules = const {},
    RetryDelay retryDelay = never,
  }) {
    final client = GraphQLClient.custom(
      transport: mock,
      cache: GraphQLCache(store: store ?? FakeDisk()),
      offlineMutations: rules,
      offlineRetryDelay: retryDelay,
    );
    addTearDown(client.dispose);
    return client;
  }

  List<Object?> sent() => [for (final r in mock.requests) r.variables['title']];

  setUp(() {
    reported.clear();
    mock = MockTransport()
      ..on('Save').respond(
        (r) => GraphQLResponse(data: {'save': task('${r.variables['title']}')}),
      )
      ..on('Other').reply({'other': task('other')})
      ..on('Ping').reply({'ping': true});
  });

  test('nothing is sent after dispose', () async {
    mock.on('Save').respond((_) async {
      await Future<void>.delayed(Duration.zero);
      throw offline;
    });
    final client = newClient();
    await client.queueMutation(save, variables: {'title': 'a'});
    await wait();
    await client.dispose();
    final before = mock.requests.length;

    unawaited(client.setOnline(true));
    unawaited(client.setAppVisible(true));
    await wait(50);
    expect(mock.requests, hasLength(before));
  });

  group('a request on its way when the owner changes', () {
    late Completer<ResponseBody> firstAnswer;
    late FakeAdapter adapter;
    late GraphQLClient client;
    late String token;

    setUp(() async {
      token = 'A';
      firstAnswer = Completer();
      adapter = FakeAdapter(
        (_) async => adapter.tokens.length == 1
            ? firstAnswer.future
            : json({
                'data': {'save': task('a')},
              }),
      );
      client = GraphQLClient(
        'https://example.com/graphql',
        httpClientAdapter: adapter,
        token: () => token,
        refreshToken: () async => token,
        offlineRetryDelay: never,
      );
      addTearDown(client.dispose);
      client.offlineQueue.setOwner('A');
      await client.queueMutation(save, variables: {'title': 'a'});
      await wait();
    });

    test("is not repeated with the next user's token", () async {
      client.offlineQueue.setOwner(null);
      token = 'B';
      client.offlineQueue.setOwner('B');
      firstAnswer.complete(ResponseBody.fromString('', 401));
      await wait();
      expect(adapter.tokens, ['Bearer A']);
      expect(client.offlineQueue.mutations, isEmpty);

      token = 'A2';
      client.offlineQueue.setOwner('A');
      await wait();
      expect(adapter.tokens, ['Bearer A', 'Bearer A2']);
      expect(client.offlineQueue.length, 0);
    });

    test("is not repeated with the next user's token after signing out",
        () async {
      await client.resetStore();
      token = 'B';
      firstAnswer.complete(ResponseBody.fromString('', 401));
      await wait();
      expect(adapter.tokens, ['Bearer A']);
      expect(client.offlineQueue.mutations, isEmpty);
    });

    test('is not lost if the owner is back at once', () async {
      client.offlineQueue
        ..setOwner(null)
        ..setOwner('A');
      await wait();
      expect(adapter.tokens, ['Bearer A', 'Bearer A']);
      expect(client.offlineQueue.length, 0);
    });
  });

  group('without rules, a mutation is', () {
    const errors = {
      'errors': [
        {'message': 'no'},
      ],
    };
    const unauthenticated = {
      'errors': [
        {
          'message': 'no',
          'extensions': {'code': 'UNAUTHENTICATED'},
        },
      ],
    };
    for (final (name, answer, isKept) in [
      ('401', () async => json(unauthenticated, 401), true),
      ('200 UNAUTHENTICATED', () async => json(unauthenticated), true),
      ('429 with errors', () async => json(errors, 429), true),
      ('503 with errors', () async => json(errors, 503), true),
      (
        'a login page of a public network',
        () async => ResponseBody.fromString(
              '<html>',
              200,
              headers: {
                'content-type': ['text/html'],
              },
            ),
        true
      ),
      (
        'a redirect',
        () async => ResponseBody.fromString('', 302),
        true,
      ),
      (
        'an answer that is cut off',
        () async => ResponseBody(
              Stream.error(const HttpException(
                'Connection closed while receiving data',
              )),
              200,
              headers: {
                'content-type': ['application/json'],
              },
            ),
        true
      ),
      ('200 with errors', () async => json(errors), false),
      ('400 with errors', () async => json(errors, 400), false),
      (
        '503 with data',
        () async => json({
              'data': {'save': null},
              ...errors,
            }, 503),
        false
      ),
    ]) {
      test('${isKept ? 'kept' : 'dropped'} after $name', () async {
        final client = GraphQLClient(
          'https://example.com/graphql',
          httpClientAdapter: FakeAdapter((_) => answer()),
          offlineRetryDelay: never,
        );
        addTearDown(client.dispose);
        await client.queueMutation(save, variables: {'title': 'a'});
        await wait(50);
        expect(client.offlineQueue.length, isKept ? 1 : 0);
      });
    }
  });

  group('failing lines do not keep each other busy', () {
    test('when their answers are refusals', () async {
      Future<GraphQLResponse> refuse(GraphQLRequest _) async {
        await wait(1);
        return const GraphQLResponse(errors: [
          GraphQLError(message: '', extensions: {'code': 'UNAUTHENTICATED'}),
        ]);
      }

      mock
        ..on('Save').respond(refuse)
        ..on('Other').respond(refuse);
      final client = newClient(rules: {
        'Save': OfflineMutation(
          line: 'a',
          onFailure: (_, __) => FailureDecision.retry,
        ),
        'Other': OfflineMutation(
          line: 'b',
          onFailure: (_, __) => FailureDecision.retry,
        ),
      });
      await client.queueMutation(save, variables: {'title': 'a'});
      await client.queueMutation(other, variables: {'title': 'b'});
      await wait(200);
      expect(mock.requests.length, lessThan(6));
    });

    test('when beforeSend reads from the server', () async {
      mock
        ..on('Save').fail(GraphQLErrorKind.unauthenticated)
        ..on('Other').fail(GraphQLErrorKind.unauthenticated);
      late final GraphQLClient client;
      // Each line reads while the other one is waiting after a failure.
      Future<SendDecision> look(QueuedMutation _) async {
        await wait(3);
        await client.query<JsonMap>(
          ping,
          fetchPolicy: FetchPolicy.networkOnly,
        );
        return const SendDecision.send();
      }

      client = newClient(rules: {
        'Save': OfflineMutation(line: 'a', beforeSend: look),
        'Other': OfflineMutation(line: 'b', beforeSend: look),
      });
      await client.queueMutation(save, variables: {'title': 'a'});
      await wait(2);
      await client.queueMutation(other, variables: {'title': 'b'});
      await wait(300);
      expect(mock.requests.length, lessThan(12));
    });

    test('but an answer still starts the next try at once', () async {
      var isOffline = true;
      mock.on('Save').respond((_) {
        if (isOffline) throw offline;
        return GraphQLResponse(data: {'save': task('a')});
      });
      final client = newClient();
      await client.queueMutation(save, variables: {'title': 'a'});
      await wait();
      isOffline = false;
      await client.query<JsonMap>(ping);
      await wait();
      expect(client.offlineQueue.length, 0);
    });
  });

  for (final (name, titleOf) in <(String, Object Function(int))>[
    ('the same variables', (_) => 'same'),
    ('new variables every time', (round) => '$round'),
  ]) {
    test('beforeSend may update $name without going round for ever', () async {
      var asks = 0;
      late final GraphQLClient client;
      client = newClient(rules: {
        'Save': OfflineMutation(beforeSend: (mutation) {
          if (++asks > 100) return const SendDecision.done();
          client.offlineQueue
              .update(mutation.id, variables: {'title': titleOf(asks)});
          return const SendDecision.send();
        }),
      });
      await client.queueMutation(save, variables: {'title': 'x'});
      await wait();
      expect(asks, lessThan(20));
    });
  }

  test("changing a map later doesn't change what was queued", () async {
    final client = newClient();
    await client.setOnline(false);
    final input = <String, dynamic>{'title': 'first'};
    final extra = <String, dynamic>{
      'tags': ['first'],
    };
    final first = await client.queueMutation(
      saveInput,
      variables: {'input': input},
      extra: extra,
    );
    input['title'] = 'second';
    (extra['tags'] as List).add('second');
    client.offlineQueue.update(first.id, extra: extra);
    (extra['tags'] as List).add('third');
    await client.queueMutation(saveInput, variables: {'input': input});

    expect(
      [for (final m in client.offlineQueue.mutations) m.variables['input']],
      [
        {'title': 'first'},
        {'title': 'second'},
      ],
    );
    expect(client.offlineQueue.mutations.first.extra, {
      'tags': ['first', 'second'],
    });
  });

  group('on disk', () {
    test('clearing the cache leaves the queue', () async {
      final disk = FakeDisk();
      final client = newClient(store: disk);
      await client.setOnline(false);
      await client.queueMutation(save, variables: {'title': 'a'});
      client.cache
        ..writeQuery(
          GraphQLRequest(document: GraphQLDocument.parse(getTask)),
          {'task': task('a')},
        )
        ..clear();
      await client.cache.flush();
      expect(disk.savedQueue, hasLength(1));
      expect(disk.saved.keys, [queueKey]);
    });

    test('entries of a newer version stay', () async {
      final unknown = {
        'id': 'q1',
        'document': save,
        'operationName': 'Save',
        'variables': {'title': 'newer'},
        'status': 'paused',
      };
      final disk = FakeDisk({
        queueKey: {
          'mutations': [unknown],
        },
      });
      final client = newClient(store: disk);
      await client.queueMutation(save, variables: {'title': 'a'});
      await wait();
      await client.cache.flush();
      expect(client.offlineQueue.mutations, isEmpty);
      expect(disk.savedQueue, [unknown]);

      await client.resetStore();
      expect(disk.savedQueue, isEmpty);
    });

    test('numbers JSON cannot hold are refused', () async {
      final client = newClient();
      await client.setOnline(false);
      final a = await client.queueMutation(save, variables: {'title': 'a'});
      expect(
        () => client.offlineQueue.update(a.id, extra: {'at': double.nan}),
        throwsA(isA<GraphQLException>()),
      );
      expect(client.offlineQueue.mutations.single.extra, isEmpty);
    });

    test("an answer from beforeSend that can't be saved is reported", () async {
      final disk = FakeDisk();
      await guarded(() async {
        final client = newClient(store: disk, rules: {
          'Save': OfflineMutation(
            keepWhenDone: true,
            beforeSend: (_) => SendDecision.done(data: {'at': DateTime(2026)}),
          ),
        });
        await client.queueMutation(save, variables: {'title': 'a'});
        await wait();
        await client.queueMutation(save, variables: {'title': 'b'});
      });
      expect(reported, isNotEmpty);
      expect(disk.savedQueue, hasLength(2));
    });

    test('optimistic data that does not fit never stops the app', () async {
      mock.on('Save').fail(GraphQLErrorKind.network);
      final disk = FakeDisk();
      await guarded(() async {
        final client = newClient(store: disk);
        unawaited(client.mutate<JsonMap>(
          save,
          variables: {'title': 'a'},
          optimisticResponse: {'save': 'not an object'},
          queueIfOffline: true,
        ));
        await wait();
        await client.cache.flush();
        expect(newClient(store: disk.restarted()).offlineQueue.length, 1);
      });
    });

    test('a failed write is reported once, by the store', () async {
      final written = <Object>[];
      final store = PhoneStore(onWriteError: (error, _) => written.add(error))
        ..failure = 'disk full';
      await guarded(() async {
        final result = await newClient(store: store).mutate<JsonMap>(
          save,
          variables: {'title': 'a'},
          queueIfOffline: true,
        );
        expect(result.isSuccess, isTrue);
        await wait();
      });
      expect(written, isNotEmpty);
      expect(reported, isEmpty);
    });
  });

  test('a waiting call keeps its data when the cache is cleared', () async {
    var isOffline = true;
    mock
      ..on('GetTask').reply({'task': task('Server')})
      ..on('Save').respond((_) {
        if (isOffline) throw offline;
        return GraphQLResponse(data: {'save': task('Saved')});
      });
    final client = newClient();
    String? shown() =>
        (client.cache.read(getTask)?['task'] as JsonMap?)?['title'] as String?;
    await client.query<JsonMap>(getTask);
    unawaited(client.mutate<JsonMap>(
      save,
      variables: {'title': 'Mine'},
      optimisticResponse: {'save': task('Mine')},
      queueIfOffline: true,
    ));
    await wait();
    expect(shown(), 'Mine');

    await client.resetStore(keepQueue: true);
    await client.query<JsonMap>(getTask, fetchPolicy: FetchPolicy.networkOnly);
    expect(shown(), 'Mine');
    isOffline = false;
    await client.offlineQueue.flush();
    await wait();
    expect(shown(), 'Saved');
  });

  test('a retry delay that throws falls back to the default', () async {
    mock.on('Save').fail(GraphQLErrorKind.server);
    await guarded(() async {
      final client = newClient(retryDelay: (_) => throw StateError('bug'));
      await client.queueMutation(save, variables: {'title': 'a'});
      await wait();
      expect(mock.requests, hasLength(1));
      await wait(2200);
      expect(mock.requests, hasLength(2));
    });
    expect(reported.first, isA<StateError>());
  });

  test('removing the one that failed lets the next go', () async {
    mock.on('Save').respond(
          (r) => r.variables['title'] == 'bad'
              ? throw const GraphQLException(GraphQLErrorKind.server, '500')
              : GraphQLResponse(data: {'save': task('good')}),
        );
    final client = newClient();
    final bad = await client.queueMutation(save, variables: {'title': 'bad'});
    await client.queueMutation(save, variables: {'title': 'good'});
    await wait();
    expect(sent(), ['bad']);
    client.offlineQueue.remove([bad.id]);
    await wait();
    expect(sent(), ['bad', 'good']);
  });

  test('an older query never brings back data from before a mutation',
      () async {
    final answers = [Completer<String>(), Completer<String>()];
    var next = 0;
    mock.on('GetTask').respond(
          (_) async => GraphQLResponse(
            data: {'task': task(await answers[next++].future)},
          ),
        );
    final client = newClient();
    Future<GraphQLResult<JsonMap>> read() => client.query<JsonMap>(
          getTask,
          fetchPolicy: FetchPolicy.networkOnly,
        );
    final first = read();
    await client.mutate<JsonMap>(save, variables: {'title': 'B'});
    final second = read();
    answers[1].complete('B');
    await second;
    await client.mutate<JsonMap>(save, variables: {'title': 'C'});
    answers[0].complete('A');
    final result = await first;
    expect((result.dataOrNull?['task'] as JsonMap?)?['title'], 'B');
    expect(
      (client.cache.read(getTask)?['task'] as JsonMap?)?['title'],
      'C',
    );
  });
}
