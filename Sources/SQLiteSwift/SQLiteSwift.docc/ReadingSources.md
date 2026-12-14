# Reading a database you didn't create

Acquire data from a database another program produced, read-only and confined.

## Overview

``SQLiteSource`` opens a file, or a database held in memory as bytes, on its own: no writer, no migrations, no file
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
  files. SQLite trusts that the file is complete and unchanging: a rollback header
  alone doesn't prove that no recovery is pending, so open only a file your
  producer sealed cleanly (see below) and never one that is still being written.
- ``SQLiteSourceMode/live``: a database another connection may still write, in WAL
  or rollback mode. A WAL database needs its `-wal` and `-shm` files; when they
  can't be used, the open fails instead of falling back.
- ``SQLiteSourceMode/image``: a complete database you already hold as bytes, in an
  ``SQLiteImage``. See below.

In the file modes the path must name a regular file. A symbolic link, directory,
FIFO, socket or device is refused with ``SQLiteError/Code/cantOpen`` before SQLite
opens it; the file is opened without blocking and checked on its descriptor, and
the open fails if the path names a different file once SQLite has opened it.

### Seal a file for immutable reading

![A rollback store in a private staging file is written, sealed with vacuum(into:), opened as an immutable, confined SQLiteSource, checked with quickCheck and then read.](sealing)

Build the data in a private store, then write a sealed copy and check it without
opening it read-write:

```swift
let store = try await SQLiteDatabase.open(.rollbackStore(path: stagingPath), migrations: migrations)
// … write the data …
try await store.vacuum(into: artifactPath)   // rollback mode, synced with its directory entry
await store.close()

let artifact = try await SQLiteSource.open(SQLiteSourceConfiguration(path: artifactPath, mode: .immutable))
guard try await artifact.integrityCheck().isIntact else { … }
```

``SQLiteDatabase/vacuum(into:limits:)`` writes a compact, self-contained file in
rollback mode and returns only after the file and its directory entry reached
stable storage, as far as the file system provides it: `F_FULLFSYNC` on Apple
platforms where the file system supports it, otherwise `fsync`; a directory sync
the file system refuses as unsupported (`EINVAL`) is skipped.

Naming, publishing and replacing artifacts stays with your application. The check
that the destination doesn't exist yet is not an atomic, exclusive create: write
copies into a private, uniquely named staging directory that no other process
writes, then publish from there.

### Read a database from bytes

When the database arrives as bytes, for example a file your pipeline has already
read with a size limit and hashed, or a download, open it as an image instead of
writing it to disk:

```swift
let image = try SQLiteImage(bytes: bytes)        // copies once, checks the header
var configuration = SQLiteSourceConfiguration(image: image)
configuration.confinement.tables = .only(["posts"])
configuration.fileIdentity = expectedIdentity     // optional: the right kind of file
let source = try await SQLiteSource.open(configuration)
guard try await source.quickCheck().isIntact else { … }   // optional: intact pages
let posts = try await source.read { tx throws(SQLiteError) in
    try tx.queryRaw("SELECT id, title, body FROM posts ORDER BY id", [])
}
await source.close()
```

``SQLiteImage`` checks the 100-byte header before SQLite sees the bytes: the magic
string, the page size, a length that is a whole number of pages and at least the
size the header records. A database in WAL mode is refused with
``SQLiteError/Code/settingMismatch``, because committed data may still be in its
`-wal` file; checkpoint it or seal a copy with
``SQLiteDatabase/vacuum(into:limits:)`` first.

The image owns its buffer. SQLite opens it with `sqlite3_deserialize` and
`SQLITE_DESERIALIZE_READONLY`, never writes, resizes or frees it, and every source
on the image keeps it alive until it is closed, so several sources can share one
image without copying it again. Below the confinement and `query_only`, a write
fails in SQLite's in-memory file layer with ``SQLiteResultCode/readOnly``. An image
source touches no file at all, and the same confinement, limits and checks apply as
for files.

### Confine what SQL may do

``SQLiteConfinement`` denies by default. It permits `SELECT`, reading the declared
tables and calling the declared functions; everything else throws
``SQLiteError/Code/notAuthorized`` with the refused action in
``SQLiteError/reason``. The policy is checked again whenever SQLite prepares a
statement anew, for example after another process changed the schema.

Each source is bounded: reads need a finite timeout and instruction budget, and row
and byte limits apply as on ``SQLiteDatabase``. These limits bound SQLite's work;
they are not a guarantee against an operating-system file operation that blocks
(a slow or hung network file system, for example), and they don't bound the
process's memory use.

### What it does not do

Confinement limits what SQL can do through the source's connection. It is not a
sandbox against another process with access to the file. A source never writes
the database; a ``SQLiteSourceMode/live`` source on a WAL database may create the
missing `-shm` file when the directory is writable, as every SQLite reader does.
Temporary data stays in memory.
