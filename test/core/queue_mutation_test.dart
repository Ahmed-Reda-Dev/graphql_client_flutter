import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphql_client_flutter/graphql_client_flutter.dart';
import 'package:graphql_client_flutter/testing.dart';

import 'queue_support.dart';

void main() {
  late bool reachable;
  late MockTransport mock;
  late FakeDisk disk;
  late GraphQLClient client;

  GraphQLClient newClient(Store store) {
    final client = GraphQLClient.custom(
      transport: mock,
      cache: GraphQLCache(store: store),
    );
    addTearDown(client.dispose);
    return client;
  }

  setUp(() {
    reachable = true;
    mock = MockTransport()
      ..on('AddTask').respond((request) {
        if (!reachable) {
          throw const GraphQLException(GraphQLErrorKind.network, 'offline');
        }
        return const GraphQLResponse(data: {
          'addTask': {'__typename': 'Answer', 'ok': true},
        });
      });
    disk = FakeDisk();
    client = newClient(disk);
  });

  Future<QueuedMutation> add(String title, {JsonMap extra = const {}}) =>
      client.queueMutation(addTask, variables: {'title': title}, extra: extra);

  List<Object?> sent() =>
      [for (final r in mock.requestsFor('AddTask')) r.variables['title']];

  List<Object?> waiting() =>
      [for (final m in client.offlineQueue.mutations) m.variables['title']];

  test('it completes once saved, before any answer', () async {
    final answer = Completer<GraphQLResponse>();
    mock.on('AddTask').respond((_) => answer.future);

    final queued = await add('a', extra: {'note': 1});

    expect(queued.operationName, 'AddTask');
    expect(queued.variables, {'title': 'a'});
    expect(queued.extra, {'note': 1});
    expect(queued.status, QueuedMutationStatus.waiting);
    expect(disk.savedQueue, hasLength(1));
    answer.complete(const GraphQLResponse(data: {'addTask': null}));
  });

  test('nothing is sent before it is saved', () async {
    disk.gate = Completer<void>();
    final queued = add('a');
    await pumpEventQueue();
    expect(sent(), isEmpty);

    disk.gate!.complete();
    await queued;
    await pumpEventQueue();
    expect(sent(), ['a']);
  });

  test('a failed save throws and queues nothing', () async {
    disk.failure = StateError('disk full');

    await expectLater(add('a'), throwsA(isA<GraphQLException>()));
    await pumpEventQueue();

    expect(waiting(), isEmpty);
    expect(sent(), isEmpty);
  });

  test('what cannot be saved as JSON is refused', () async {
    await expectLater(
      add('a', extra: {'when': DateTime(2026)}),
      throwsA(isA<GraphQLException>()),
    );
    expect(waiting(), isEmpty);
  });

  test('only mutations can be queued', () async {
    await expectLater(
      client.queueMutation('query GetTask { task { ok } }'),
      throwsA(isA<GraphQLException>()),
    );
  });

  test('it shows in mutations at once', () async {
    disk.gate = Completer<void>();
    final queued = add('a');
    expect(waiting(), ['a']);
    disk.gate!.complete();
    await queued;
  });

  test('wasSent is saved before the request leaves', () async {
    Object? savedBeforeSending;
    mock.on('AddTask').respond((_) {
      savedBeforeSending = disk.savedQueue.single['wasSent'];
      return const GraphQLResponse(data: {'addTask': null});
    });
    await add('a');
    await pumpEventQueue();

    expect(savedBeforeSending, isTrue);
  });

  test('wasSent is false until a request was tried', () async {
    await client.setOnline(false);
    final queued = await add('a');
    expect(queued.wasSent, isFalse);

    reachable = false;
    await client.setOnline(true);
    await pumpEventQueue();
    expect(client.offlineQueue.mutations.single.wasSent, isTrue);
  });

  test('update changes one that was never sent', () async {
    await client.setOnline(false);
    final queued = await add('a');

    expect(
      client.offlineQueue.update(queued.id, variables: {'title': 'b'}),
      isTrue,
    );
    await client.setOnline(true);
    await pumpEventQueue();

    expect(sent(), ['b']);
  });

  test('once sent, update takes extra but refuses other variables', () async {
    reachable = false;
    final queued = await add('a');
    await pumpEventQueue();
    final queue = client.offlineQueue;

    expect(queue.update(queued.id, variables: {'title': 'b'}), isFalse);
    expect(queue.update(queued.id, extra: {'tries': 1}), isTrue);
    expect(queue.mutations.single.variables, {'title': 'a'});
    expect(queue.mutations.single.extra, {'tries': 1});
  });

  test('update refuses one that is being sent, or is gone', () async {
    final answer = Completer<GraphQLResponse>();
    mock.on('AddTask').respond((_) => answer.future);
    final queued = await add('a');
    await pumpEventQueue();
    final queue = client.offlineQueue;

    expect(queue.update(queued.id, extra: {'tries': 1}), isFalse);
    answer.complete(const GraphQLResponse(data: {'addTask': null}));
    await pumpEventQueue();
    expect(queue.update(queued.id, extra: {'tries': 1}), isFalse);
  });

  test('remove drops one and keeps the order of the others', () async {
    await client.setOnline(false);
    await add('a');
    final b = await add('b');
    await add('c');

    client.offlineQueue.remove([b.id, 'unknown']);
    expect(waiting(), ['a', 'c']);

    await client.setOnline(true);
    await pumpEventQueue();
    expect(sent(), ['a', 'c']);
  });

  test('removing the one being sent ignores its late answer', () async {
    final answer = Completer<GraphQLResponse>();
    mock.on('AddTask')
      ..respond((_) => answer.future)
      ..respond((_) => const GraphQLResponse(data: {'addTask': null}));
    final a = await add('a');
    await add('b');
    await pumpEventQueue();

    client.offlineQueue.remove([a.id]);
    answer.complete(const GraphQLResponse(data: {'addTask': null}));
    await pumpEventQueue();

    expect(waiting(), isEmpty);
    expect(sent(), ['a', 'b']);
  });

  test('removing one ends a mutate call that waits for it', () async {
    reachable = false;
    final call = client.mutate<JsonMap>(
      addTask,
      variables: {'title': 'a'},
      queueIfOffline: true,
    );
    await pumpEventQueue();

    client.offlineQueue.remove([client.offlineQueue.mutations.single.id]);

    expect((await call).exceptionOrNull?.kind, GraphQLErrorKind.cancelled);
  });

  test('changes tells about update and remove too', () async {
    await client.setOnline(false);
    final queued = await add('a');
    final lengths = <int>[];
    final subscription = client.offlineQueue.changes.listen(lengths.add);
    addTearDown(subscription.cancel);

    client.offlineQueue.update(queued.id, extra: {'x': 1});
    client.offlineQueue.remove([queued.id]);
    await pumpEventQueue();

    expect(lengths, [1, 0]);
  });

  test('everything about it survives a restart', () async {
    reachable = false;
    final queued = await add('a', extra: {
      'names': ['x', 'y'],
    });
    await pumpEventQueue();
    await client.dispose();

    client = newClient(disk.restarted());
    final restored = client.offlineQueue.mutations.single;

    expect(restored.id, queued.id);
    expect(restored.variables, {'title': 'a'});
    expect(restored.extra, {
      'names': ['x', 'y'],
    });
    expect(restored.createdAt, queued.createdAt);
    expect(restored.wasSent, isTrue);
  });

  group('a queue saved by 2.6', () {
    /// Copied from what 2.6.2 writes.
    JsonMap saved(String title) => {
          'id': 'queued-1-$title',
          'document': addTask,
          'operationName': 'AddTask',
          'variables': {'title': title},
        };

    test('is read and sent', () async {
      client = newClient(FakeDisk({
        queueKey: {
          'mutations': [saved('a'), saved('b')],
        },
      }));
      final restored = client.offlineQueue.mutations.first;
      expect(restored.wasSent, isTrue); // 2.6 did not say; it may have been.
      expect(restored.extra, isEmpty);
      await pumpEventQueue();

      expect(sent(), ['a', 'b']);
    });

    test('loses only the entries that cannot be read', () async {
      client = newClient(FakeDisk({
        queueKey: {
          'mutations': [
            {'id': 1},
            {...saved('a'), 'document': 'mutation {'},
            {...saved('a'), 'extra': 'text', 'createdAt': 'yesterday'},
            saved('b'),
          ],
        },
      }));
      expect(waiting(), ['a', 'b']);
    });
  });
}
