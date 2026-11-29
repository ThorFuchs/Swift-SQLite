# Reading a database you didn't create

Acquire data from a database another program produced, read-only and confined.

## Overview

``SQLiteSource`` opens a file on its own: no writer, no migrations, no file
creation, no journal-mode change. Several queries in one
``SQLiteSource/read(limits:_:)`` see the same snapshot, so related tables are read
consistently.

```swift
var configuration = SQLiteSourceConfiguration(path: path, mode: .immutable)
configuration.confinement.tables = .only(["authors", "tags"])
let source = try await SQLiteSource.open(configuration)
let (authors, tags) = try await source.read { tx throws(SQLiteError) in
    (try tx.queryRaw("SELECT id, name FROM authors ORDER BY id", []),
     try tx.queryRaw("SELECT id, label FROM tags ORDER BY id", []))
}
await source.close()
```

`queryRaw` keeps the stored bytes exactly; converting them to your own values,
and choosing the order of results, stays with your code.

### Choose a mode

- ``SQLiteSourceMode/immutable``: a standalone file that doesn't change while it is
  open, such as a sealed artifact. It must be in rollback mode;
  ``SQLiteDatabase/vacuum(into:limits:)`` writes such a file. No locks, no sidecar
  files.
- ``SQLiteSourceMode/live``: a database another connection may still write, in WAL
  or rollback mode. A WAL database needs its `-wal` and `-shm` files; when they
  can't be used, the open fails instead of falling back.

### Confine what SQL may do

``SQLiteConfinement`` denies by default. It permits `SELECT`, reading the declared
tables and calling the declared functions; everything else throws
``SQLiteError/Code/notAuthorized`` with the refused action in
``SQLiteError/reason``. The policy is checked again whenever SQLite prepares a
statement anew, for example after another process changed the schema.

Each source is bounded: reads need a finite timeout and instruction budget, and row
and byte limits apply as on ``SQLiteDatabase``.

### What it does not do

Confinement limits what SQL can do through the source's connection. It is not a
sandbox against another process with access to the file. A source never writes
the database; a ``SQLiteSourceMode/live`` source on a WAL database may create the
missing `-shm` file when the directory is writable, as every SQLite reader does.
Temporary data stays in memory.
