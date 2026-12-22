import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphql_client_flutter/graphql_client_flutter.dart';
import 'package:graphql_client_flutter/testing.dart';

import 'queue_support.dart';

const getTask = 'query GetTask { task { id title } }';
const saveTask = r'''
  mutation SaveTask($title: String!) { saveTask(title: $title) { id title } }
''';

JsonMap task(String title) => {'__typename': 'Task', 'id': '1', 'title': title};

void main() {
  late bool reachable;
  late MockTransport mock;
  late FakeDisk disk;
  late GraphQLClient client;
  Completer<void>? slow;

  GraphQLClient newClient(Store store, {OfflineMutation? options}) {
    final client = GraphQLClient.custom(
      transport: mock,
      cache: GraphQLCache(store: store),
      offlineMutations: {if (options != null) 'SaveTask': options},
    );
    addTearDown(client.dispose);
    return client;
  }

  setUp(() async {
    reachable = false;
    slow = null;
    mock = MockTransport()
      ..on('GetTask').reply({'task': task('Server')})
      ..on('SaveTask').respond((request) async {
        await slow?.future;
        if (!reachable) {
          throw const GraphQLException(GraphQLErrorKind.network, 'offline');
        }
        return GraphQLResponse(data: {
          'saveTask': task(request.variables['title'] as String),
        });
      });
    disk = FakeDisk();
    client = newClient(disk);
  });

  Future<QueuedMutation> save(String title) =>
      client.queueMutation(saveTask, variables: {'title': title});

  Future<GraphQLResult<JsonMap>> saveAndWait(String title) => client.mutate(
        saveTask,
        variables: {'title': title},
        queueIfOffline: true,
        optimisticResponse: {'saveTask': task(title)},
      );

  List<Object?> titles() =>
      [for (final m in client.offlineQueue.mutations) m.variables['title']];

  List<Object?> sent() =>
      [for (final r in mock.requestsFor('SaveTask')) r.variables['title']];

  String? cachedTitle() =>
      (client.cache.read(getTask)?['task'] as JsonMap?)?['title'] as String?;

  test("another owner's mutations are neither visible nor sent", () async {
    client.offlineQueue.setOwner('ada');
    final queued = await save('a');
    await pumpEventQueue();
    final before = sent().length;

    reachable = true;
    client.offlineQueue.setOwner('alan');
    await client.offlineQueue.flush();

    expect(titles(), isEmpty);
    expect(client.offlineQueue.length, 0);
    expect(client.offlineQueue.update(queued.id, extra: {'x': 1}), isFalse);
    client.offlineQueue.remove([queued.id]);
    await client.offlineQueue.clear();
    expect(sent(), hasLength(before));

    client.offlineQueue.setOwner('ada');
    expect(titles(), ['a']);
    await pumpEventQueue();
    expect(sent(), hasLength(before + 1)); // Sent on its own.
  });

  test('they are back after a restart, once the owner is known', () async {
    client.offlineQueue.setOwner('ada');
    await save('a');
    await pumpEventQueue();
    await client.dispose();
    final before = sent().length;

    reachable = true;
    client = newClient(disk.restarted());
    await pumpEventQueue();
    expect(titles(), isEmpty);
    expect(sent(), hasLength(before));

    client.offlineQueue.setOwner('ada');
    await pumpEventQueue();
    expect(sent(), hasLength(before + 1));
  });

  test('without an owner everything is shared, as in 2.6', () async {
    await save('a');
    await pumpEventQueue();

    client.offlineQueue.setOwner('ada');
    expect(titles(), ['a']);
    reachable = true;
    await client.offlineQueue.flush();
    expect(titles(), isEmpty);
  });

  test('changing the owner ends calls, but keeps the mutations', () async {
    client.offlineQueue.setOwner('ada');
    await client.query<JsonMap>(getTask);
    final call = saveAndWait('Mine');
    await pumpEventQueue();
    expect(cachedTitle(), 'Mine');

    client.offlineQueue.setOwner(null);
    expect((await call).exceptionOrNull?.kind, GraphQLErrorKind.cancelled);
    await pumpEventQueue();
    expect(cachedTitle(), 'Server');

    client.offlineQueue.setOwner('ada');
    await pumpEventQueue();
    expect(titles(), ['Mine']);
    expect(cachedTitle(), 'Mine'); // Shown again while it waits.
  });

  test('one on its way when the owner changes ends as theirs', () async {
    client = newClient(
      disk,
      options: const OfflineMutation(keepWhenDone: true),
    );
    reachable = true;
    slow = Completer();
    client.offlineQueue.setOwner('ada');
    await client.query<JsonMap>(getTask);
    await save('Mine');
    await pumpEventQueue();

    client.offlineQueue.setOwner('alan');
    slow!.complete();
    await pumpEventQueue();
    expect(titles(), isEmpty);
    expect(cachedTitle(), 'Server'); // Not written for the next user.

    client.offlineQueue.setOwner('ada');
    expect(
      client.offlineQueue.mutations.single.status,
      QueuedMutationStatus.delivered,
    );
  });

  test('nothing is sent if the owner changes during beforeSend', () async {
    final asking = Completer<void>();
    client = newClient(
      disk,
      options: OfflineMutation(beforeSend: (_) async {
        await asking.future;
        return const SendDecision.send();
      }),
    );
    reachable = true;
    client.offlineQueue.setOwner('ada');
    await save('a');
    await pumpEventQueue();

    client.offlineQueue.setOwner('alan');
    asking.complete();
    await pumpEventQueue();
    expect(sent(), isEmpty);
  });

  test("resetStore discards only the current owner's queue", () async {
    client.offlineQueue.setOwner('ada');
    await save('a');
    client.offlineQueue.setOwner('alan');
    await save('b');
    await pumpEventQueue();

    await client.resetStore();
    expect(titles(), isEmpty);

    client = newClient(disk.restarted())..offlineQueue.setOwner('ada');
    expect(titles(), ['a']);
  });

  test('resetStore(keepQueue: true) clears only the cache', () async {
    client.offlineQueue.setOwner('ada');
    await client.query<JsonMap>(getTask);
    await save('a');
    await pumpEventQueue();

    await client.resetStore(keepQueue: true);

    expect(cachedTitle(), isNull);
    expect(titles(), ['a']);
    expect(disk.saved.keys, [queueKey]);
  });

  test('resetStore never leaves a moment without the queue on disk', () async {
    client.offlineQueue.setOwner('ada');
    await save('a');
    await pumpEventQueue();

    disk.gate = Completer<void>(); // Killed while it is being written.
    final reset = client.resetStore(keepQueue: true);
    await pumpEventQueue();
    expect(disk.savedQueue, hasLength(1));

    disk.gate!.complete();
    await reset;
    expect(disk.savedQueue, hasLength(1));
  });

  test('an answer after resetStore(keepQueue: true) is not cached', () async {
    reachable = true;
    slow = Completer();
    await client.query<JsonMap>(getTask);
    await save('Late');
    await pumpEventQueue();

    await client.resetStore(keepQueue: true);
    client.cache.write(getTask, {'task': task('New user')});
    slow!.complete();
    await pumpEventQueue();

    expect(titles(), isEmpty); // Delivered.
    expect(cachedTitle(), 'New user');
  });
}
