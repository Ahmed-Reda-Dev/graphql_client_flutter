# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **`client.queueMutation(...)`** saves a mutation on the device and completes right away, so nothing has to wait for the network. `extra` keeps your own JSON with it.
- **`offlineMutations`** on the client says how the queue treats each operation, also after a restart:
  - `beforeSend` can send it, change its variables, finish it because the server already has it, reject it, skip it, or try later. Use it to check before a resend.
  - `onFailure` can retry, skip it and go on with the next one, or reject it.
  - `keepWhenDone` keeps delivered and rejected mutations, with the answer or error, until you remove them.
  - `line` gives mutations an order of their own, so a stuck one doesn't hold back the others.
- **`offlineQueue`** has `mutations`, `update` and `remove` for single mutations, `exclusive` to read while nothing is being sent, and `setOwner` to keep users apart.
- **`resetStore(keepQueue: true)`** clears the cache but not the queue.
- **`responseErrors`** on the client turns a failure inside a successful answer (`{"success": false}`) into a failed result that is not cached.

### Changed
- After a 5xx or 429 answer, the offline queue waits for its retry delay (or `flush()`, or the app returning to the foreground). Before, any answer to another request started the next try at once. It does the same when a try that was started by such an answer fails too.
- Before the first try, a mutation queued with `queueIfOffline` is saved to disk, so that after a crash the app knows the server may have it.
- `cache.clear()` no longer removes the offline queue from disk. `resetStore()` still does.

### Fixed
- A mutation queued with `queueIfOffline` is no longer dropped when it may succeed later. It stays queued after:
  - HTTP 408, 425 and 429 (too many requests)
  - 401, `UNAUTHENTICATED` and 5xx answers that carry GraphQL errors (without them, it was kept already)
  - a redirect or an HTML page, as from the login page of a public network
  - a connection that is cut during the answer, which now has the kind `network`
- A queued mutation that is on its way when the user signs out is cancelled. Before, if its token had expired, it could be sent again with the next user's token.
- `setOnline(true)` or `setAppVisible(true)` after `dispose()` no longer sends queued mutations.
- Changing a list or map after passing it in the variables of a queued mutation no longer changes what is sent.
- Queued mutations saved by a newer version of this package are kept for it, and optimistic data that doesn't fit its document no longer makes the client throw when the app starts.
- `refetchQueries`, `refetch()` and queries run after a mutation no longer share a request that was sent before the mutation ended, so they can't return data from before it. This also holds after a mutation that failed, because the server may have run it before a timeout.
- When identical queries are answered out of order, an older answer no longer replaces a newer one in the cache or in watched queries. The older query ends with the newer answer as soon as that arrives.

## [2.6.2]

### Fixed
- A file upload no longer throws `Converting object to an encodable object failed: Instance of 'MultipartFile'` in debug builds while Dart DevTools is connected. The DevTools extension received the request's variables as they were, and DevTools events must be JSON. Files now appear in DevTools as `<file name, N bytes>`, in lists and nested inputs too. The request itself was never affected, and release builds don't include the DevTools integration.

## [2.6.1]

### Fixed
- A mutation with a file upload (a `MultipartFile` in its variables) now writes its result to the cache. Before, normalizing failed on the file, so the result was never cached and every upload reported an uncaught `JsonUnsupportedObjectError` to the zone (crash reporters saw it, and tests failed). The cache now keys file arguments as null, as in the JSON the server receives. This covers optimistic responses, `update` callbacks and `cache.readQuery`/`writeQuery` too.

## [2.6.0]

### Added
- **`generate --download [url]`** reads the schema from the server by introspection and writes it as SDL, sorted for readable diffs.
  - `--header "Name: value"` (repeatable) adds authentication. Without a URL, it uses the new `schema_url` setting (http or https).
  - Errors are explained: an unreachable or silent server (60 s timeout), a redirect, an endpoint that isn't GraphQL, introspection being disabled, or an invalid header.
  - Credentials in the URL are never printed, and sending `Authorization` over plain http gives a warning.
- **`generate --watch`** regenerates whenever a `.graphql` file or the schema changes.
  - A mistake, or a file vanishing as an editor saves it, is reported and watching goes on.
  - Hidden folders, `build` and `node_modules` are never walked.
- **`TypedOperation<T>`** bundles a document, its variables and its parser.
  - Codegen generates one per query and subscription (`getUserOperation(id: '1')`).
  - `GraphQLQuery.operation(...)` and `GraphQLSubscription.operation(...)` take it, so `T` is inferred.

### Fixed
- With `cacheAndNetwork`, a network answer identical to the cached data was not emitted, so `QueryData.source` stayed `cache` even after the server confirmed the data. The example's badge always said "Cached". Only repeated network data, such as polling, is suppressed now.

## [2.5.0]

### Added
- **Code generation** with `dart run graphql_client_flutter:generate`. It needs no `build_runner` and is configured in `pubspec.yaml` (`schema`, `include`, `scalars`).
  - Each `.graphql` file gets a `.graphql.dart` file next to it. Each operation becomes a typed `GraphQLClient` extension (`client.getUser(id: '1')`, `client.watchGetUser(...)`, typed mutation `optimisticResponse` and `update`, and subscription streams), plus its document, a variables helper and data classes with `fromJson` and `toJson`.
  - Enums and input types the operations use are generated next to the schema.
    - Enums get an `$unknown` value for values added to the schema later.
    - Data holding `$unknown` can still be written with `toJson`. Only inputs and variables refuse to send it.
  - Unions and interfaces become sealed classes with a variant for each type the selection targets, plus a fallback.
    - Fields every variant shares are declared on the sealed class, nullable if any variant has them nullable.
    - A fragment on an interface that covers a whole union also works.
  - Nullability follows the schema. `@include`/`@skip` fields become nullable, fragments are flattened, and fragments may live in other files. An aliased `__typename` becomes a field.
  - Schemas may use `extend type` (and the other extensions) and a `schema { ... }` definition.
  - Mistakes are reported with `file:line:column`: unknown fields and fragments, missing selections, unnamed operations, and names that would clash in Dart. Names that are Dart keywords or built-in types get a `$` suffix.
  - Nothing is written when there is an error. Stale generated files (only ones carrying the generated header) are removed after the new ones are written, and hidden folders and `build/` are skipped.
- The example app now uses generated code.

## [2.4.0]

### Added
- **IndexedDB on the web:** `PersistentStore` now keeps the web cache in IndexedDB, lifting `localStorage`'s ~5 MB limit.
  - Caches saved by earlier versions are moved over on first open. So is a snapshot left by a session that had to fall back.
  - Where IndexedDB is blocked (some private modes, sandboxed iframes), the store falls back to `localStorage` automatically.

### Performance
- On mobile and desktop, HTTP responses of 50 KB or more (by content length) are decoded in a background isolate, using Dio's `FusedTransformer` threshold.
- Opening a `PersistentStore` whose file is 50 KB or more decodes it in a background isolate, so a large cache no longer blocks the UI thread at startup. Stores with a `codec` still decode on the calling isolate, because a codec may not be sendable.

## [2.3.0]

### Added
- **Record and replay** (in `package:graphql_client_flutter/testing.dart`):
  - `RecordingTransport` wraps a real transport and records every answer into a `Cassette`: responses, GraphQL errors, transport failures and subscription events. Request headers are never recorded.
  - `ReplayTransport` plays a cassette back without a server. It matches by operation name, variables and query text, replays repeated requests in order, and explains any request that wasn't recorded, including one whose query changed since recording.
  - `Cassette.save` and `Cassette.load` write indented JSON fixtures. On the web, use `toJson` and `fromJson`.
- **`RelayPagination`** for `fetchMore` on Relay-style connections: `merge` appends edges and nodes, while `hasNextPage` and `nextPageVariables` read `pageInfo`.

## [2.2.0]

### Added
- **Offline mutation queue:** `mutate(queueIfOffline: true)` (also on `GraphQLMutation`) keeps a mutation while the server is unreachable and sends it once the network is back.
  - The optimistic response stays applied until then, and the returned future completes with the server's answer.
  - Queued mutations are saved with the cache (encrypted by a store codec), survive restarts, and are sent in order.
  - Retries happen after any successful request, on a backoff timer (`offlineRetryDelay`), when the app returns to the foreground, and on `setOnline(true)`.
  - `client.offlineQueue` exposes `length`, `changes`, `flush()` and `clear()`. `resetStore()` discards the queue.
- **App lifecycle awareness:** `client.setAppVisible(bool)` pauses polling in the background, and refreshes watched queries when the app returns, following each query's fetch policy and `maxAge`. `GraphQLProvider` calls it on its own (opt out with `handleAppLifecycle: false`).
- **Connectivity awareness:** `client.setOnline(bool)` pauses polling and the offline queue while offline, and refreshes watched queries and sends queued mutations when the device is back online.
- **Cache size limit:** `GraphQLCache(maxEntities:)` evicts the least recently used objects past the limit. Root types and bookkeeping entries are never evicted.

### Changed
- `GraphQLProvider` is now a `StatefulWidget` (it listens to the app lifecycle). `GraphQLProvider.of`, `maybeOf` and `context.graphQLClient` work as before.

## [2.1.0]

### Added
- **Cache freshness with `maxAge`**, available per query, on `watchQuery` and `GraphQLQuery`, and client-wide as `defaultMaxAge`:
  - `cacheFirst` refetches stale data, and returns it anyway when the server is unreachable (stale-if-error).
  - `cacheAndNetwork` skips the network while data is fresh.
  - Write times are kept in the store, so they survive restarts.
- **Web persistence:** `PersistentStore` saves to `localStorage` in browsers, with the same API, codec support and batched writes as the file-backed store.
- **Automatic query batching:** `GraphQLClient(batch: BatchOptions())` sends queries started close together as one request.
  - Requests are split by headers and capped by `maxBatchSize`.
  - If the server doesn't support batching, the client falls back to single requests on its own.
- **DevTools integration:**
  - A `graphql_client_flutter` tab in Dart DevTools shows live operations (variables, response, errors, timing) and a cache browser.
  - Operations also appear on the Performance timeline.
  - The integration is compiled out of release builds.
- `BufferedStore`, the base class for custom persistent stores.

### Fixed
- The minimum Dio version is now 5.10, which adds `DioExceptionType.transformTimeout`. Projects resolving an older Dio failed to compile.
- An `UNAUTHENTICATED` error inside a batched response now triggers the token refresh.
- CI passes on Flutter 3.50: the tests no longer import the deprecated `package:flutter/material.dart`.

### Documentation
- The README is redesigned, with diagrams for the architecture, the normalized cache, fetch policies and token refresh, plus screenshots of the example app and the DevTools extension. The screenshots also appear on the pub.dev page.
- The example is a runnable Flutter app, uses the official `material_ui` package, and shows whether data is live or cached.
- The pubspec description is shortened to fit pub.dev's limit.

## [2.0.0]

A redesign for simplicity and correctness. See [MIGRATION.md](MIGRATION.md).

### Added
- `GraphQLClient(url)`: one-line setup with retries, timeouts, auth and a normalized cache.
- Sealed `GraphQLResult<T>` (`GraphQLSuccess` / `GraphQLFailure`) returned by every operation. Requests no longer throw.
- `GraphQLException.kind` (`network`, `timeout`, `unauthenticated`, ...) and `userMessage` for UI text.
- Typed data through `parse:`, with no codegen required.
- A normalized cache (`GraphQLCache`, built on `package:normalize`): mutations update every query that shows the same object. Includes `TypePolicy` key fields, fragments, `evict`, `gc` and `resetStore`.
- Optimistic mutations with automatic rollback, `update:` cache callbacks and `refetchQueries:`.
- `watchQuery` with `refetch`, `fetchMore` (pagination), `setVariables` and polling.
- Widgets: `GraphQLProvider`, `GraphQLQuery`, `GraphQLMutation` and `GraphQLSubscription`, with sealed `QueryState` / `MutationState`.
- `PersistentStore`: an offline cache saved to disk with atomic, batched writes.
- Auth token refresh on HTTP 401 and on `UNAUTHENTICATED` errors in HTTP 200 responses; concurrent requests share a single refresh.
- WebSocket subscriptions that reconnect with backoff and restart active subscriptions, skip retries after fatal close codes, read `connectionParams` on every connection, and close the socket when idle.
- Automatic Persisted Queries, GET for queries, file uploads (GraphQL multipart spec) and `CancellationToken`.
- `GraphQLObserver` for analytics and tracing, and request deduplication for identical in-flight queries.
- `package:graphql_client_flutter/testing.dart` with `MockTransport`.
- Security defaults:
  - Credentials are never sent over unencrypted connections to public hosts; `allowInsecureAuth` overrides this for development.
  - HTTP redirects are not followed.
  - Logs and exception messages never include tokens, URL query strings or request bodies unless explicitly enabled.
  - The WebSocket `connection_init` payload carries only the token.
  - `PersistentStore` supports an encryption `codec`, and `resetStore()` clears the cache on disk before it returns.
- `GraphQLTransport` abstraction, with `HttpTransport`, `WebSocketTransport` and `SplitTransport`.

### Fixed (from 1.x)
- Queries are sent unchanged. 1.x injected an `errors { ... }` selection that spec-compliant servers reject.
- Subscriptions no longer crash, time out after 30 seconds, or keep running after the stream is cancelled.
- 401/403/429 responses now reach the auth and retry logic, and retries go to the right URL through the same Dio instance.
- Documents are parsed with a real GraphQL parser, so shorthand queries such as `{ user { name } }` work.
- Logs redact credentials and are written with `dart:developer` instead of `print`.

### Removed
- `GraphQLClientBase`, `GraphQLConfig`, `CacheManager`, `CachePolicy`, `ErrorHandlingStrategy`, `GraphQLErrorHandler`, `QueryTransformer`, `ResponseParser`, `BatchResponse` and the repository classes.
- `batch()`, `getSchema()` and `validateQuery()`.
- `dartdoc` as a runtime dependency, and generated API docs committed to the repository.

## [1.0.1+2]

### Fixed
- **Bug Fix:** Fix formatting issues and ensure consistent newline usage across multiple files.

## [1.0.1+1]

### Fixed
- **Bug Fix:** Resolved an issue where the client would throw a `Null` error when attempting to access the SDK directory during documentation generation. This fix ensures smoother `dartdoc` executions without runtime type errors.
- **Dependency Update:** Updated `path_provider` to version `^2.1.5` to ensure compatibility with the latest Flutter SDKs.

### Improved
- **Performance:** Enhanced caching mechanisms to improve query execution speed and reduce unnecessary network calls.
- **Logging:** Improved logging details for better debugging and monitoring of GraphQL operations.

### Miscellaneous
- **Documentation:** Updated the usage examples in `README.md` to provide clearer guidance on configuring and utilizing the GraphQL client.
- **Code Quality:** Applied linting fixes and code formatting to adhere to Dart's best practices, ensuring maintainable and readable codebase.


## [1.0.1]

### Added
- **Initial Release**:
  - Core functionality to execute GraphQL queries and mutations.
  - Basic caching with `CachePolicy` support.
  - Error handling with `GraphQLException`.
  - Unit tests covering primary features.
  - Example usage in the `example/` directory.

---

## Contributing

Contributions are welcome! Please follow these steps:

1. **Fork the Repository**: Click the "Fork" button at the top-right corner of the repository page.
2. **Create a New Branch**: `git checkout -b feature/YourFeatureName`
3. **Commit Your Changes**: `git commit -m "Add some feature"`
4. **Push to the Branch**: `git push origin feature/YourFeatureName`
5. **Open a Pull Request**: Navigate to the repository on GitHub and click "Compare & pull request".

Please ensure your code adheres to the project's linting rules and includes appropriate tests.

## License

This project is licensed under the [MIT License](LICENSE).

## Additional Information

- **GitHub Repository**: [https://github.com/Ahmed-Reda-Dev/graphql_client_flutter](https://github.com/Ahmed-Reda-Dev/graphql_client_flutter)
- **Issue Tracker**: [https://github.com/Ahmed-Reda-Dev/graphql_client_flutter/issues](https://github.com/Ahmed-Reda-Dev/graphql_client_flutter/issues)
- **Documentation**: [https://pub.dev/documentation/graphql_client/latest/graphql_client/graphql_client-library.html](https://pub.dev/documentation/graphql_client/latest/graphql_client/graphql_client-library.html)
- **Examples**: Check out the [example](example/) directory for comprehensive usage examples.

---

*Maintained by Ahmed Reda. For support or questions, please open an issue on [GitHub](https://github.com/Ahmed-Reda-Dev/graphql_client_flutter/issues).*