# Versions and products

The kit is validated against library **1.6.0** (tag `1.6.0`). Use only APIs that
exist in the version the consumer actually resolves.

| Library version | Adds |
| --- | --- |
| 0.1.0 | `SQLiteDatabase` (one writer, reader pool, own threads), `SQLiteConfiguration`, migrations on `user_version`, `write`/`read`/`writeOrRollback`, `execute`/`query`/`queryOne`/`scalar`, `compareAndSet` with `alsoRequire`, `queryPage` keyset paging, `readBlob`, `deleteExpired`, limits, `SQLiteSwiftTesting` with the conformance kit |
| 0.2.0 | `writeReportingOutcome`, `resolveCommit`, `commitOutcomeUnknown`; `SQLiteOperationLimits` (deadlines, instruction budgets); `queryRaw`/`executeRaw` with `SQLiteRawValue`; `SQLiteFileIdentity`; extended settings and `effectiveSettings()`; `SQLiteError` and conformance checks become extensible structs |
| 0.9.0 | API freeze for 1.0.0. `SQLitePredicate` is a struct (build with the same `.equals`, `.notIn`, … spellings; don't pattern-match on cases); `SQLiteError.isStop` renamed `isInterruption`; `SQLiteSynchronous.extra`; new codes `schemaMismatch`, `invalidStoredValue`; new products `SQLiteSwiftModels` and `SQLiteSwiftModelContext` |
| 1.0.0 | The first stable release: the 0.9.0 API, unchanged. Upgrading from 0.9.0 needs only the new requirement |
| 1.1.0 | `backup(to:)`, `vacuum(into:)`, `integrityCheck()`, `quickCheck()`, `optimize()`, `incrementalVacuum(pages:)`; `SQLiteObserver`, `SQLiteObservers`, `SQLiteConfiguration.observer`; `verifiesMigrationChecksums` and code `migrationModified`; FTS5 on Linux; `SQLiteSwiftTesting.injectFault(_:)`; product `SQLiteSwiftServer` with traits `Metrics`, `Tracing`, `Logging`, `ServiceLifecycle` |
| 1.2.0 | `SQLiteModelStore.records(_:where:limits:bufferSize:)` (`SQLiteLiveRecords`); `SQLiteModelStore(database:changeLog:)`, `ChangeLog.retain(batches:)`, `subscribe(after:bufferSize:limits:)`, `SQLiteModelSchema.changeLogMigration(version:)`; `fetchAll(_:sql:_:limits:)` |
| 1.3.0 | JSON: SQLite's JSON functions tested on every platform; `SQLitePredicate` comparisons, lists and null checks with `path:` (`SQLiteJSONPath`) and `contains(_:path:_:)`; product `SQLiteSwiftJSON` with trait `SwiftJSON` (`SQLiteCodec<JSON>.jsonText`, `SQLiteCodec.json(_:)`) |
| 1.4.0 | `SQLiteCodec<JSON>.canonicalJSON` (trait `SwiftJSON`): RFC 8785 canonical bytes as a BLOB for hashes and signatures; with the trait, Swift-JSON 1.10.0+ is required |
| 1.5.0 | `SQLiteSource` (`SQLiteSourceConfiguration`, modes `.immutable` and `.live`) with `SQLiteConfinement`, `SQLiteSource.integrityCheck()`/`quickCheck()`, code `notAuthorized`; `SQLiteConfiguration.rollbackStore(path:)` and `journalMode` (`SQLiteJournalMode`); `vacuum(into:)` and `backup(to:)` sync before returning |
| 1.5.1 | Documentation and tests only; no API or behavior change |
| 1.6.0 | `SQLiteImage` (`init(bytes:maxBytes:)`, `init(copying:maxBytes:)`, default limit 256 MiB, header checked before SQLite sees it) and `SQLiteSourceMode.image` with `SQLiteSourceConfiguration(image:)`: a read-only source on database bytes in memory, no file touched |

From 1.0.0 on, minor releases only add API, error codes and conformance checks;
only a major release may break source compatibility, so `from: "1.0.0"` is safe.
A consumer still on 0.x pinned with `.upToNextMinor(from:)`; moving from 0.9.0 to
1.0.0 needs no code change, from 0.2.0 see the 0.9.0 breaking changes above.

## Manifest

```text
.package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "1.6.0")

.product(name: "SQLiteSwift", package: "Swift-SQLite")             // library code
.product(name: "SQLiteSwiftModels", package: "Swift-SQLite")       // records, store
.product(name: "SQLiteSwiftModelContext", package: "Swift-SQLite") // app editing context
.product(name: "SQLiteSwiftTesting", package: "Swift-SQLite")      // test targets only
.product(name: "SQLiteSwiftJSON", package: "Swift-SQLite")         // JSON record codecs, trait "SwiftJSON"
```

Platforms: macOS 15+, iOS 18+, Linux (x86_64, arm64). Toolchain: Swift 6.4
through 1.6.0, Swift 6.2 or later after it (the `Logging` and `ServiceLifecycle`
traits need 6.2.3 for swift-log; the `SwiftJSON` trait needs Swift 6.4 with
Swift-JSON older than 1.14.1; library versions through 1.7.0 can't resolve with
Swift-JSON 2.x while the trait is on), language mode 6. Apple platforms link the system SQLite; Linux compiles a pinned
amalgamation. There are no other dependencies.
