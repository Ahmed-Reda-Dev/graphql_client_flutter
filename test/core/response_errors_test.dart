import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphql_client_flutter/graphql_client_flutter.dart';
import 'package:graphql_client_flutter/testing.dart';

const getTask = 'query GetTask { task { ok reason title } }';
const saveTask = 'mutation SaveTask { saveTask { ok reason title } }';

JsonMap task({bool ok = true, String? reason, String? title}) =>
    {'__typename': 'TaskAnswer', 'ok': ok, 'reason': reason, 'title': title};

/// Reports `{ok: false, reason: ...}` in any top-level field.
List<GraphQLError>? notOk(GraphQLRequest request, JsonMap data) => [
      for (final value in data.values)
        if (value case {'ok': false, 'reason': final String reason})
          GraphQLError(message: reason, extensions: {'code': reason}),
    ];

final class _Recorder extends GraphQLObserver {
  final responses = <GraphQLResponse>[];

  @override
  void onResponse(
    GraphQLRequest request,
    GraphQLResponse response,
    Duration elapsed,
  ) =>
      responses.add(response);
}

void main() {
  late MockTransport mock;
  late _Recorder recorder;

  GraphQLClient newClient(ResponseErrors? responseErrors) {
    final client = GraphQLClient.custom(
      transport: mock,
      observers: [recorder],
      responseErrors: responseErrors,
    );
    addTearDown(client.dispose);
    return client;
  }

  setUp(() {
    mock = MockTransport();
    recorder = _Recorder();
  });

  test('a failure in the payload is a failed result', () async {
    mock.on('GetTask').reply({'task': task(ok: false, reason: 'FORBIDDEN')});
    final result = await newClient(notOk).query<JsonMap>(getTask);

    expect(result.exceptionOrNull?.kind, GraphQLErrorKind.forbidden);
    expect(result.exceptionOrNull?.errors.single.message, 'FORBIDDEN');
  });

  test('it is not cached, and the older answer stays', () async {
    mock.on('GetTask')
      ..reply({'task': task(title: 'Good')})
      ..reply({'task': task(ok: false, reason: 'BUSY')});
    final client = newClient(notOk);
    await client.query<JsonMap>(getTask);

    final second = await client.query<JsonMap>(
      getTask,
      fetchPolicy: FetchPolicy.networkOnly,
    );

    expect(second.isSuccess, isFalse);
    expect((client.cache.read(getTask)?['task'] as JsonMap)['title'], 'Good');
  });

  test('a watched query keeps its data and reports the failure', () async {
    mock.on('GetTask')
      ..reply({'task': task(title: 'Good')})
      ..reply({'task': task(ok: false, reason: 'BUSY')});
    final client = newClient(notOk);
    final watch = client.watchQuery<JsonMap>(getTask);
    final results = <GraphQLResult<JsonMap>>[];
    final subscription = watch.stream.listen(results.add);
    addTearDown(subscription.cancel);
    await pumpEventQueue();

    await watch.refetch();
    await pumpEventQueue();

    expect(results.first.isSuccess, isTrue);
    expect(results.last.exceptionOrNull?.errors.single.message, 'BUSY');
    expect((client.cache.read(getTask)?['task'] as JsonMap)['title'], 'Good');
  });

  test('optimistic data is rolled back', () async {
    mock.on('SaveTask').reply({'saveTask': task(ok: false, reason: 'BUSY')});
    final client = newClient(notOk);

    final result = await client.mutate<JsonMap>(
      saveTask,
      optimisticResponse: {'saveTask': task(title: 'New')},
      update: (cache, data) => cache.write(getTask, {'task': data['saveTask']}),
    );

    expect(result.isSuccess, isFalse);
    expect(client.cache.read(getTask), isNull);
  });

  test('observers see an answer with errors', () async {
    mock.on('GetTask').reply({'task': task(ok: false, reason: 'BUSY')});
    await newClient(notOk).query<JsonMap>(getTask);

    expect(recorder.responses.single.hasErrors, isTrue);
  });

  test("they are added after the server's own errors", () async {
    mock.on('GetTask').reply(
      {'task': task(ok: false, reason: 'BUSY')},
      errors: [const GraphQLError(message: 'from the server')],
    );
    final result = await newClient(notOk).query<JsonMap>(getTask);

    expect(
      result.exceptionOrNull?.errors.map((e) => e.message),
      ['from the server', 'BUSY'],
    );
  });

  test('a function that throws is reported and the answer is used', () async {
    mock.on('GetTask').reply({'task': task(title: 'Good')});
    final reported = <Object>[];
    final result = await runZonedGuarded(
      () =>
          newClient((_, __) => throw StateError('bug')).query<JsonMap>(getTask),
      (error, _) => reported.add(error),
    )!;

    expect(result.isSuccess, isTrue);
    expect(reported.single, isStateError);
  });

  test('subscriptions are not affected', () async {
    mock.on('TaskChanged').emit([
      {'task': task(ok: false, reason: 'BUSY')},
    ]);
    final event = await newClient(notOk)
        .subscribe<JsonMap>('subscription TaskChanged { task { ok reason } }')
        .first;

    expect(event.isSuccess, isTrue);
  });

  test('without it nothing changes', () async {
    mock.on('GetTask').reply({'task': task(ok: false, reason: 'BUSY')});
    final result = await newClient(null).query<JsonMap>(getTask);

    expect(result.isSuccess, isTrue);
  });
}
