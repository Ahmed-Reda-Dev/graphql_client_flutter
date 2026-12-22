import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:graphql_client_flutter/graphql_client_flutter.dart';
import 'package:graphql_client_flutter/src/core/devtools/devtools_bridge.dart';
import 'package:graphql_client_flutter/testing.dart';

void main() {
  final bridge = DevToolsBridge.instance;

  setUp(() => bridge.handle('clearOperations', const {}));

  List<JsonMap> operations() =>
      (bridge.handle('getOperations', const {})['operations'] as List)
          .cast<JsonMap>();

  test('clients register with DevTools in debug builds', () async {
    final client = GraphQLClient.custom(transport: MockTransport());
    final clients = bridge.handle('getClients', const {})['clients'] as List;
    expect(clients, isNotEmpty);

    await client.dispose();
    final after = bridge.handle('getClients', const {})['clients'] as List;
    expect(after.length, clients.length - 1);
  });

  test('operations are recorded with their outcome', () async {
    final mock = MockTransport()
      ..on('GetUser').reply({
        'user': {'__typename': 'User', 'id': '1', 'name': 'Ada'},
      })
      ..on('Broken').fail(GraphQLErrorKind.timeout);
    final client = GraphQLClient.custom(transport: mock);
    addTearDown(client.dispose);

    await client.query<JsonMap>('query GetUser { user { id name } }');
    await client.query<JsonMap>('query GetUser { user { id name } }');
    await client.query<JsonMap>('query Broken { x }');

    final statuses = [
      for (final op in operations()) '${op['operationName']}:${op['status']}',
    ];
    expect(statuses, [
      'GetUser:pending',
      'GetUser:success',
      'GetUser:cache',
      'Broken:pending',
      'Broken:failure',
    ]);
    final success = operations()[1];
    expect(success['durationMs'], isA<int>());
    expect((success['data'] as JsonMap)['user'], isNotNull);
    expect(operations().last['errorKind'], 'timeout');
  });

  test('a refetch that overlaps an older read is its own operation', () async {
    final olderRead = Completer<void>();
    const ada = GraphQLResponse(data: {
      'user': {'__typename': 'User', 'id': '1', 'name': 'Ada'},
    });
    final mock = MockTransport()
      ..on('Save').reply({'save': true})
      ..on('GetUser').respond((_) => olderRead.future.then((_) => ada));
    final client = GraphQLClient.custom(transport: mock);
    addTearDown(client.dispose);
    final watch =
        client.watchQuery<JsonMap>('query GetUser { user { id name } }');
    final subscription = watch.stream.listen((_) {});
    addTearDown(subscription.cancel);
    await pumpEventQueue();

    await client.mutate<JsonMap>('mutation Save { save }');
    final refetch = watch.refetch();
    olderRead.complete();
    await refetch;

    final statuses = <Object?, List<Object?>>{};
    for (final op in operations()) {
      if (op['operationName'] != 'GetUser') continue;
      (statuses[op['id']] ??= []).add(op['status']);
    }
    expect(statuses.values, [
      ['pending', 'success'],
      ['pending', 'success'],
    ]);
  });

  test('the cache can be inspected and cleared', () async {
    final mock = MockTransport()
      ..on('GetUser').reply({
        'user': {'__typename': 'User', 'id': '1', 'name': 'Ada'},
      });
    final client = GraphQLClient.custom(transport: mock);
    addTearDown(client.dispose);
    await client.query<JsonMap>('query GetUser { user { id name } }');

    final clients = bridge.handle('getClients', const {})['clients'] as List;
    final id = '${(clients.last as JsonMap)['id']}';
    final entities =
        bridge.handle('getCache', {'clientId': id})['entities'] as JsonMap;
    expect(
        entities['User:1'], {'__typename': 'User', 'id': '1', 'name': 'Ada'});
    expect(client.cache.store.keys, contains(r'$writeTimes'));
    expect(entities.keys, isNot(contains(r'$writeTimes')),
        reason: 'internal bookkeeping is hidden from DevTools');

    bridge.handle('clearCache', {'clientId': id});
    expect(client.cache.store.keys, isEmpty);
  });

  test('unknown methods are rejected', () {
    expect(() => bridge.handle('nope', const {}), throwsArgumentError);
  });

  // DevTools receives events as JSON, but only while it is connected, so a
  // value JSON cannot encode only fails then. Every event must encode.
  test('a file upload is recorded as JSON, naming the file', () async {
    final mock = MockTransport()
      ..on('Upload').reply({
        'upload': {'__typename': 'File', 'id': '1'},
      });
    final client = GraphQLClient.custom(transport: mock);
    addTearDown(client.dispose);

    await client.mutate<JsonMap>(
      r'mutation Upload($file: Upload!, $tags: [String!], $more: [Upload!]) '
      r'{ upload(file: $file, tags: $tags, more: $more) { id } }',
      variables: {
        'file': MultipartFile.fromString('receipt', filename: 'receipt.png'),
        'tags': ['a'],
        'more': [MultipartFile.fromString('ab', filename: 'b.jpg')],
      },
    );

    final events = operations();
    expect(events.map((e) => e['status']), ['pending', 'success']);
    expect(() => jsonEncode(events), returnsNormally);
    final variables = events.first['variables'] as JsonMap;
    expect(variables['file'], '<file receipt.png, 7 bytes>');
    expect(variables['tags'], ['a']);
    expect(variables['more'], ['<file b.jpg, 2 bytes>']);
  });
}
