# ``SQLiteSwiftJSON``

Record codecs for exact JSON values from Swift-JSON.

## Overview

Enable the `SwiftJSON` trait to use this module; without it the module is empty and
the package adds no dependencies:

```swift
.package(url: "https://github.com/ThorFuchs/Swift-SQLite.git", from: "1.8.0", traits: ["SwiftJSON"]),
// target: .product(name: "SQLiteSwiftJSON", package: "Swift-SQLite")
```

Three codecs plug into `SQLiteColumn`:

```swift
struct Event: SQLiteRecord {
    var id: String
    var payload: JSON          // an exact Swift-JSON value
    var settings: Settings     // any Codable type

    static let payloadColumn = SQLiteColumn("payload", \Event.payload, .jsonText)
    static let settingsColumn = SQLiteColumn("settings", \Event.settings, .json(Settings.self))
    // …
}
```

The trait works with Swift-JSON 1.10 or later and with 2.x. Declare Swift-JSON in your
own manifest to choose the major version; without that, SwiftPM picks the newest.

Both store compact JSON text with numbers exactly as written, so SQLite's JSON
functions work on the columns: filter with `payload ->> '$.status' = ?`, search
arrays with `json_each`, and index a path. Records come back through
`fetchAll(_:sql:_:)` or the usual reads. An index on a path also makes SQLite refuse
malformed JSON on write.

When the bytes themselves matter (a hash, a signature, a content address,
deduplication), use `.canonicalJSON`: it stores RFC 8785 canonical bytes as a BLOB,
so equal values give equal bytes. Writing refuses a number whose canonical spelling
would change its exact value; reading refuses bytes that aren't canonical.

```swift
static let bodyColumn = SQLiteColumn("body", \Document.body, .canonicalJSON)
```

Swift-JSON 1.x and 2.x store `Decimal` and `URL` in a `Codable` type differently: 1.x
as an object, 2.x as a number and a string. With 2.x, `.json(T.self)` reads both, so
rows written with 1.x stay readable. With 1.x it can't read what 2.x wrote. A type
whose `init(from:)` hides a decoding error (`try?`) hides this one too.

Reading is strict: invalid JSON, a JSONB BLOB written by SQL, or NULL in a
non-optional column throws `invalidStoredValue` naming the column. Use
`.optional(.jsonText)` for a nullable column.
