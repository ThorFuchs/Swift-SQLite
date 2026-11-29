# ``SQLiteSwiftTesting``

Check your own store against SQLiteSwift's guarantees, and test how it handles
failures.

## Overview

Add this product to your **test targets only**. It brings three things:

- ``SQLiteConformanceKit``: 13 checks that run against *your* migrations and
  configuration, so a store built on SQLiteSwift can show in its own test suite
  that durability, commit outcomes, limits and recovery still hold for its setup.
- ``SQLiteSwift/SQLiteDatabase/injectFault(_:)``: makes a failure happen on purpose,
  such as an unknown commit outcome, so you can test the code that handles it.
- Helpers for deterministic tests: a temporary directory per test, a manual clock,
  a latch that replaces sleeps with a barrier, and crash images of a database file.

```swift
.testTarget(name: "MyStoreTests", dependencies: [
    "MyStore",
    .product(name: "SQLiteSwiftTesting", package: "Swift-SQLite"),
])
```

The module has no dependencies beyond SQLiteSwift and works with Swift Testing and
XCTest alike.

## Topics

### Essentials

- <doc:TestingYourStore>
- ``SQLiteConformanceKit``

### Failure injection

- ``SQLiteFault``
- ``SQLiteSwift/SQLiteDatabase/injectFault(_:)``

### Test helpers

- ``SQLiteTemporaryDirectory``
- ``SQLiteManualClock``
- ``SQLiteTestLatch``
- ``SQLiteCrashImage``
