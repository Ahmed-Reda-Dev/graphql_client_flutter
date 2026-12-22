import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphql_client_flutter/graphql_client_flutter.dart';
import 'package:graphql_client_flutter/testing.dart';

import 'queue_support.dart';

const reachableAnswer = GraphQLResponse(data: {
  'addTask': {'__typename': 'Answer', 'ok': true},
});

void main() {
  late MockTransport mock;
  late FakeDisk disk;
  late GraphQLClient client;
  late List<Object> reported;

  /// Answers each title with [answers], then with success.
  late Map<String, List<Object>> answers;

  GraphQLClient newClient(
    OfflineMutation? options, {
    Store? store,
    ResponseErrors? responseErrors,
  }) {
    final client = GraphQLClient.custom(
      transport: mock,
      cache: GraphQLCache(store: store ?? disk),
      responseErrors: responseErrors,
      offlineMutations: {if (options != null) 'AddTask': options},
      offlineRetryDelay: (_) => const Duration(milliseconds: 5),
    );
    addTearDown(client.dispose);
    return client;
  }

  setUp(() {
    reported = [];
    answers = {};
    disk = FakeDisk();
    mock = MockTransport()
      ..on('AddTask').respond((request) {
        final planned = answers[request.variables['title']];
        if (planned == null || planned.isEmpty) return reachableAnswer;
        final next = planned.removeAt(0);
        if (next is GraphQLResponse) return next;
        throw next;
      });
  });

  Future<QueuedMutation> add(String title) =>
      client.queueMutation(addTask, variables: {'title': title});

  /// Like [add], but collects uncaught errors in [reported].
  Future<QueuedMutation> addGuarded(String title) => runZonedGuarded(
        () => add(title),
        (error, _) => reported.add(error),
      )!;

  List<Object?> sent() =>
      [for (final r in mock.requestsFor('AddTask')) r.variables['title']];

  List<Object?> titles([QueuedMutationStatus? status]) => [
        for (final m in client.offlineQueue.mutations)
          if (status == null || m.status == status) m.variables['title'],
      ];

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 40));

  const offline = GraphQLException(GraphQLErrorKind.network, 'offline');
  const refused = GraphQLException(GraphQLErrorKind.forbidden, 'refused');

  group('beforeSend', () {
    test('runs before every attempt, also after a restart', () async {
      final asked = <bool>[];
      final options = OfflineMutation(beforeSend: (mutation) {
        asked.add(mutation.wasSent);
        return const SendDecision.send();
      });
      client = newClient(options);
      answers['a'] = [offline];
      await add('a');
      await pumpEventQueue();
      expect(asked, [false]);
      await client.dispose();

      client = newClient(options, store: disk.restarted());
      await pumpEventQueue();
      expect(asked, [false, true]);
      expect(sent(), ['a', 'a']);
    });

    test('done finishes it without a request', () async {
      client = newClient(OfflineMutation(
        beforeSend: (_) => const SendDecision.done(),
      ));
      await add('a');
      await pumpEventQueue();

      expect(sent(), isEmpty);
      expect(titles(), isEmpty);
    });

    test('done answers a mutate call that waits for it', () async {
      client = newClient(OfflineMutation(
        beforeSend: (_) => SendDecision.done(data: reachableAnswer.data),
      ));
      final result = await client.mutate<JsonMap>(
        addTask,
        variables: {'title': 'a'},
        queueIfOffline: true,
      );

      expect(result.isSuccess, isTrue);
      expect(sent(), isEmpty);
    });

    test('send can change the variables, and the change is saved', () async {
      client = newClient(OfflineMutation(
        beforeSend: (_) => const SendDecision.send(variables: {'title': 'b'}),
      ));
      answers['b'] = [offline];
      await add('a');
      await pumpEventQueue();

      expect(sent(), ['b']);
      expect(disk.savedQueue.single['variables'], {'title': 'b'});
    });

    test('reject drops it with the reason', () async {
      client = newClient(OfflineMutation(
        beforeSend: (_) => const SendDecision.reject(refused),
      ));
      final result = await client.mutate<JsonMap>(
        addTask,
        variables: {'title': 'a'},
        queueIfOffline: true,
      );

      expect(result.exceptionOrNull?.kind, GraphQLErrorKind.forbidden);
      expect(sent(), isEmpty);
      expect(titles(), isEmpty);
    });

    test('later waits for the next retry, with everything behind it', () async {
      var ready = false;
      client = newClient(OfflineMutation(
        beforeSend: (_) =>
            ready ? const SendDecision.send() : const SendDecision.later(),
      ));
      await add('a');
      await add('b');
      await settle();
      expect(sent(), isEmpty);

      ready = true;
      await settle();
      expect(sent(), ['a', 'b']);
    });

    test('that throws means later, and is reported', () async {
      var failing = true;
      client = newClient(OfflineMutation(
        beforeSend: (_) =>
            failing ? throw StateError('bug') : const SendDecision.send(),
      ));
      await addGuarded('a');
      await pumpEventQueue();
      expect(sent(), isEmpty);
      expect(titles(), ['a']);

      failing = false;
      await settle();
      expect(sent(), ['a']);
      expect(reported, everyElement(isStateError));
      expect(reported, isNotEmpty);
    });

    test('is asked again when the mutation changed meanwhile', () async {
      final asked = <Object?>[];
      final slow = Completer<void>();
      client = newClient(OfflineMutation(beforeSend: (mutation) async {
        asked.add(mutation.variables['title']);
        await slow.future;
        return SendDecision.send(variables: {...mutation.variables});
      }));
      final queued = await add('a');
      await pumpEventQueue();

      expect(
        client.offlineQueue.update(queued.id, variables: {'title': 'b'}),
        isTrue,
      );
      slow.complete();
      await pumpEventQueue();

      expect(asked, ['a', 'b']);
      expect(sent(), ['b']);
    });

    test('may change its own extra', () async {
      client = newClient(OfflineMutation(beforeSend: (mutation) {
        client.offlineQueue.update(mutation.id, extra: {'asked': true});
        return const SendDecision.later();
      }));
      await add('a');
      await pumpEventQueue();

      expect(client.offlineQueue.mutations.single.extra, {'asked': true});
    });

    test('nothing is sent if it was removed or paused meanwhile', () async {
      final slow = Completer<void>();
      client = newClient(OfflineMutation(beforeSend: (_) async {
        await slow.future;
        return const SendDecision.send();
      }));
      final queued = await add('a');
      await add('b');
      await pumpEventQueue();

      client.offlineQueue.remove([queued.id]);
      await client.setOnline(false);
      slow.complete();
      await pumpEventQueue();

      expect(sent(), isEmpty);
      expect(titles(), ['b']);
    });
  });

  group('onFailure', () {
    test('decides for every kind of failure', () async {
      final seen = <String>[];
      client = newClient(
        OfflineMutation(onFailure: (_, error) {
          seen.add('${error.kind.name}: ${error.message}');
          return FailureDecision.reject;
        }),
        responseErrors: (_, data) => [
          if (data['addTask'] == null) const GraphQLError(message: 'payload'),
        ],
      );
      answers = {
        'a': [offline],
        'b': [
          const GraphQLResponse(errors: [GraphQLError(message: 'graphql')]),
        ],
        'c': [
          const GraphQLResponse(data: {'addTask': null}),
        ],
      };
      await add('a');
      await add('b');
      await add('c');
      await pumpEventQueue();

      expect(
          seen, ['network: offline', 'graphql: graphql', 'graphql: payload']);
      expect(titles(), isEmpty);
    });

    test('retry keeps it, and everything behind it, for later', () async {
      client = newClient(OfflineMutation(
        onFailure: (_, __) => FailureDecision.retry,
      ));
      answers['a'] = [refused, refused];
      await add('a');
      await add('b');
      await settle();

      expect(sent(), ['a', 'a', 'a', 'b']);
      expect(titles(), isEmpty);
    });

    test('skip goes on, and tries again after the next delivery', () async {
      client = newClient(OfflineMutation(
        onFailure: (_, __) => FailureDecision.skip,
      ));
      answers['a'] = List.filled(10, refused, growable: true);
      await add('a');
      await add('b');
      await add('c');
      await settle();

      // One try for each delivery, and no loop.
      expect(sent(), ['a', 'b', 'a', 'c', 'a']);
      expect(titles(), ['a']);
    });

    test('beforeSend can skip, for what depends on a skipped one', () async {
      var isAllowed = false;
      client = newClient(OfflineMutation(
        beforeSend: (mutation) =>
            isAllowed || mutation.variables['title'] == 'free'
                ? const SendDecision.send()
                : const SendDecision.skip(),
      ));
      await add('held');
      await add('free');
      await pumpEventQueue();
      expect(
        [for (final r in mock.requests) r.variables['title']],
        ['free'],
      );
      expect(client.offlineQueue.length, 1);

      isAllowed = true;
      await client.offlineQueue.flush();
      expect(client.offlineQueue.length, 0);
    });

    test('flush tries skipped ones again', () async {
      client = newClient(OfflineMutation(
        onFailure: (_, __) => FailureDecision.skip,
      ));
      answers['a'] = [refused];
      await add('a');
      await settle();
      expect(titles(), ['a']);

      await client.offlineQueue.flush();
      expect(titles(), isEmpty);
    });

    test('may count failures in extra', () async {
      client = newClient(OfflineMutation(onFailure: (mutation, _) {
        final tries = (mutation.extra['tries'] as int? ?? 0) + 1;
        client.offlineQueue.update(mutation.id, extra: {'tries': tries});
        return tries < 3 ? FailureDecision.retry : FailureDecision.reject;
      }));
      answers['a'] = List.filled(10, refused, growable: true);
      await add('a');
      await settle();

      expect(sent(), ['a', 'a', 'a']);
      expect(titles(), isEmpty);
    });

    test('that throws means retry, and is reported', () async {
      client = newClient(OfflineMutation(
        onFailure: (_, __) => throw StateError('bug'),
      ));
      answers['a'] = [refused];
      await addGuarded('a');
      await settle();

      expect(sent(), ['a', 'a']);
      expect(reported.single, isStateError);
    });

    test('that removes it is fine', () async {
      client = newClient(OfflineMutation(onFailure: (mutation, _) {
        client.offlineQueue.remove([mutation.id]);
        return FailureDecision.retry;
      }));
      answers['a'] = [refused];
      await add('a');
      await add('b');
      await settle();

      expect(sent(), ['a', 'b']);
      expect(titles(), isEmpty);
    });
  });

  group('keepWhenDone', () {
    const keep = OfflineMutation(keepWhenDone: true);

    test('keeps a delivered one with its data, across a restart', () async {
      client = newClient(keep);
      await add('a');
      await pumpEventQueue();
      expect(client.offlineQueue.length, 0); // Nothing waits any more.

      await client.cache.flush();
      await client.dispose();
      client = newClient(keep, store: disk.restarted());
      await pumpEventQueue();

      final kept = client.offlineQueue.mutations.single;
      expect(kept.status, QueuedMutationStatus.delivered);
      expect(kept.data, reachableAnswer.data);
      expect(sent(), ['a']);
    });

    test('keeps a rejected one with its error, across a restart', () async {
      client = newClient(keep);
      answers['a'] = [
        const GraphQLResponse(statusCode: 200, errors: [
          GraphQLError(message: 'Too long', extensions: {'code': 'TITLE'}),
        ]),
      ];
      await add('a');
      await pumpEventQueue();

      await client.cache.flush();
      await client.dispose();
      client = newClient(keep, store: disk.restarted());
      await pumpEventQueue();

      final kept = client.offlineQueue.mutations.single;
      expect(kept.status, QueuedMutationStatus.rejected);
      expect(kept.error?.kind, GraphQLErrorKind.graphql);
      expect(kept.error?.statusCode, 200);
      expect(kept.error?.errors.single.code, 'TITLE');
      expect(sent(), ['a']);
    });

    test('takes extra, but neither new variables nor another try', () async {
      client = newClient(keep);
      final queued = await add('a');
      await pumpEventQueue();
      final queue = client.offlineQueue;

      expect(queue.update(queued.id, variables: {'title': 'b'}), isFalse);
      expect(queue.update(queued.id, extra: {'seen': true}), isTrue);
      await queue.flush();
      expect(sent(), ['a']);

      queue.remove([queued.id]);
      expect(queue.mutations, isEmpty);
    });

    test('applies to mutate(queueIfOffline: true) too', () async {
      client = newClient(keep);
      final result = await client.mutate<JsonMap>(
        addTask,
        variables: {'title': 'a'},
        queueIfOffline: true,
      );

      expect(result.isSuccess, isTrue);
      expect(titles(QueuedMutationStatus.delivered), ['a']);
    });

    test('shows no optimistic data for one that ended', () async {
      client = newClient(keep);
      answers['a'] = [refused];
      await client.mutate<JsonMap>(
        r'mutation AddTask($title: String!) { addTask(title: $title) { id } }',
        variables: {'title': 'a'},
        optimisticResponse: {
          'addTask': {'__typename': 'Task', 'id': '1'},
        },
        queueIfOffline: true,
      );
      await client.cache.flush();
      await client.dispose();
      client = newClient(keep, store: disk.restarted());

      expect(
        client.cache.readFragment(
          'fragment T on Task { id }',
          idFields: {'__typename': 'Task', 'id': '1'},
        ),
        isNull,
      );
    });
  });

  test('operations without options behave as in 2.6', () async {
    client = newClient(null);
    answers = {
      'a': [offline, refused],
      'b': [
        const GraphQLResponse(errors: [
          GraphQLError(
            message: 'x',
            extensions: {'code': 'INTERNAL_SERVER_ERROR'},
          ),
        ]),
      ],
    };
    await add('a');
    await add('b');
    await settle();

    // Unreachable: again. Refused, or any answer with errors: dropped.
    expect(sent(), ['a', 'a', 'b']);
    expect(titles(), isEmpty);
  });
}
