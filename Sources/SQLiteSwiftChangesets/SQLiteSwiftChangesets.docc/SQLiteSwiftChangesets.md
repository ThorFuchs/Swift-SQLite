# ``SQLiteSwiftChangesets``

Capture the row changes of a write and apply them to another store with the same tables.

## Overview

Enable the `SQLiteChangesets` trait to compile SQLite's session extension in. The trait
adds no package dependency and enables `IsolatedEngine`, so Apple platforms link the
vendored SQLite instead of the system library:

```swift
.package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "<next release>", traits: ["SQLiteChangesets"]),
// target: .product(name: "SQLiteSwiftChangesets", package: "Swift-SQLite")
```

Name the tables to capture. The changeset holds the net effect of the closure:

```swift
let (_, changeset) = try await source.write { tx throws(SQLiteError) in
    try tx.capturingChanges(to: ["documents", "tags"]) { () throws(SQLiteError) in
        try tx.execute("UPDATE documents SET body = ? WHERE id = ?", [.text(body), .integer(id)])
    }
}
```

Apply it in a write on the other store. Either all of it is applied or nothing:

```swift
let result = try await target.write { tx throws(SQLiteError) in
    try tx.apply(changeset) { conflict throws(SQLiteError) in
        conflict.kind == .differentValues ? .replace : .abort
    }
}
```

Changesets go one way, from one source to its copies. They carry no order: apply them
in the order they were captured, each one once. A changeset that is applied twice or out
of order shows up as conflicts, unless its changes happen to fit.

## Topics

### Changesets

- ``SQLiteChangeset``
- ``SQLiteChangesetResult``

### Conflicts

- ``SQLiteChangesetConflict``
- ``SQLiteChangesetResolution``

### Build information

- ``SQLiteChangesets``
