import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphql_client_flutter/graphql_client_flutter.dart';
import 'package:graphql_client_flutter/testing.dart';

void main() {
  late MockTransport mock;
  late GraphQLClient client;

  /// What each title does; the default is an immediate success.
  late Map<String, FutureOr<void> Function()> behaviour;

  /// Sent titles, in order.
  late List<Object?> sent;

  /// The attempts the retry delay was asked for.
  late List<int> delays;
  late Duration delay;

  const answer = GraphQLResponse(data: {'done': true});
  const offline = GraphQLException(GraphQLErrorKind.network, 'offline');
  const failing = GraphQLException(GraphQLErrorKind.server, 'failing');

  setUp(() {
    behaviour = {};
    sent = [];
    delays = [];
    delay = const Duration(days: 1); // Only what the test starts.
    mock = MockTransport();
    for (final name in ['Red', 'Blue', 'Plain', 'Other']) {
      mock.on(name).respond((request) async {
        final title = request.variables['title'];
        sent.add(title);
        await behaviour[title]?.call();
        return answer;
      });
    }
    mock.on('Read').reply({'done': true});
    client = GraphQLClient.custom(
      transport: mock,
      offlineMutations: const {
        'Red': OfflineMutation(line: 'red'),
        'Blue': OfflineMutation(line: 'blue'),
      },
      offlineRetryDelay: (attempt) {
        delays.add(attempt);
        return delay;
      },
    );
    addTearDown(client.dispose);
  });

  Future<QueuedMutation> add(String operation, String title) =>
      client.queueMutation(
        'mutation $operation(\$title: String!) { done(title: \$title) }',
        variables: {'title': title},
      );

  Future<void> read() => client.query<JsonMap>(
        'query Read { done }',
        fetchPolicy: FetchPolicy.networkOnly,
      );

  test("a line that is stuck doesn't hold back another", () async {
    behaviour['r1'] = () => throw offline;
    await add('Red', 'r1');
    await add('Red', 'r2');
    await add('Blue', 'b1');
    await pumpEventQueue();

    expect(sent, contains('b1'));
    expect(sent, isNot(contains('r2')));
  });

  test('a slow answer holds back only its own line', () async {
    final slow = Completer<void>();
    behaviour['r1'] = () => slow.future;
    await add('Red', 'r1');
    await add('Red', 'r2');
    await add('Blue', 'b1');
    await pumpEventQueue();
    expect(sent, ['r1', 'b1']);

    slow.complete();
    await pumpEventQueue();
    expect(sent, ['r1', 'b1', 'r2']);
  });

  test('no line means one shared line', () async {
    final slow = Completer<void>();
    behaviour['p1'] = () => slow.future;
    await add('Plain', 'p1');
    await add('Other', 'o1');
    await pumpEventQueue();
    expect(sent, ['p1']);

    slow.complete();
    await pumpEventQueue();
    expect(sent, ['p1', 'o1']);
  });

  test('exclusive waits for the send in progress', () async {
    final slow = Completer<void>();
    behaviour['r1'] = () => slow.future;
    await add('Red', 'r1');
    await pumpEventQueue();
    var ran = false;
    final exclusive = client.offlineQueue.exclusive('red', () async {
      ran = true;
      return 7;
    });
    await pumpEventQueue();
    expect(ran, isFalse);

    slow.complete();
    expect(await exclusive, 7);
  });

  test('sends wait for exclusive, other lines do not', () async {
    final reading = Completer<void>();
    final exclusive =
        client.offlineQueue.exclusive('red', () => reading.future);
    await add('Red', 'r1');
    await add('Blue', 'b1');
    await pumpEventQueue();
    expect(sent, ['b1']);

    reading.complete();
    await exclusive;
    await pumpEventQueue();
    expect(sent, ['b1', 'r1']);
  });

  test('a mutation removed while exclusive runs is not sent', () async {
    final reading = Completer<void>();
    final exclusive =
        client.offlineQueue.exclusive('red', () => reading.future);
    final queued = await add('Red', 'r1');
    await pumpEventQueue();

    client.offlineQueue.remove([queued.id]);
    reading.complete();
    await exclusive;
    await pumpEventQueue();
    expect(sent, isEmpty);
  });

  test('exclusive that throws frees the line', () async {
    await expectLater(
      client.offlineQueue.exclusive('red', () async => throw StateError('x')),
      throwsStateError,
    );
    await add('Red', 'r1');
    await pumpEventQueue();
    expect(sent, ['r1']);
  });

  test('the retry delay grows per line, until a delivery', () async {
    delay = const Duration(milliseconds: 5);
    var redTries = 0;
    behaviour['r1'] = () => ++redTries < 4 ? throw failing : null;
    var blueTries = 0;
    behaviour['b1'] = () => ++blueTries < 2 ? throw failing : null;
    await add('Red', 'r1');
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(delays, [1, 2, 3]);

    await add('Blue', 'b1');
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(delays, [1, 2, 3, 1]);
  });

  test('when the server is unreachable, the next action tries again', () async {
    behaviour['r1'] = () => throw offline;
    await add('Red', 'r1');
    await pumpEventQueue();
    await add('Red', 'r2');
    await pumpEventQueue();
    expect(sent, ['r1', 'r1']);

    await read(); // An answer: it is reachable now.
    await pumpEventQueue();
    expect(sent, ['r1', 'r1', 'r1']);
  });

  test('when the server fails, only the delay or flush try again', () async {
    behaviour['r1'] = () => throw failing;
    await add('Red', 'r1');
    await pumpEventQueue();
    await add('Red', 'r2');
    await read();
    await pumpEventQueue();
    expect(sent, ['r1']);

    behaviour.clear();
    await client.offlineQueue.flush();
    expect(sent, ['r1', 'r1', 'r2']);
  });
}
