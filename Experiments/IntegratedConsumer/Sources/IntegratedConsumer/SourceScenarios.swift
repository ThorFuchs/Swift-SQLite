// SPDX-License-Identifier: Apache-2.0
import Foundation
import SQLiteSwift
import SQLiteSwiftVector

// A synthetic content artifact for the two read-only use cases a content pipeline asks
// about: a resource tree (named manifest, schema, transform and payload bytes) and an
// explicitly ordered, parameterized query that supplies records. The schema and the
// expected results belong to this consumer, not to an adapter.
let contentMigrations = [
    SQLiteMigration(version: 1, name: "content artifact", sql: """
        CREATE TABLE resources (path TEXT PRIMARY KEY, kind TEXT NOT NULL, bytes BLOB NOT NULL) STRICT;
        CREATE TABLE entries (
            id TEXT PRIMARY KEY,
            collection TEXT NOT NULL,
            published TEXT,
            rank INTEGER NOT NULL,
            data TEXT NOT NULL CHECK (json_valid(data))
        ) STRICT;
        CREATE TABLE drafts (id TEXT PRIMARY KEY, body TEXT NOT NULL) STRICT;
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT;
        """)
]

struct ContentFixture {
    static let resources: [(String, String, [UInt8])] = [
        ("collections/posts/manifest.json", "manifest", Array(#"{"collection":"posts","schema":"schema.json"}"#.utf8)),
        ("collections/posts/schema.json", "schema", Array(#"{"type":"object","required":["title"]}"#.utf8)),
        ("collections/posts/transform.txt", "transform", Array("title -> heading\n".utf8)),
        ("payload/cover.bin", "payload", [0x00, 0xFF, 0x10, 0x80, 0x00]),
    ]
    /// Ties on rank on purpose: the query orders by rank, then id.
    static let entries: [(id: String, collection: String, published: String?, rank: Int64, data: String)] = [
        ("p3", "posts", "2026-12-03", 2, #"{"title":"Third","tags":["a"]}"#),
        ("p1", "posts", "2026-12-01", 1, #"{"title":"First","subtitle":null}"#),
        ("p2", "posts", nil, 1, #"{"title":"Second","n":9007199254740993}"#),
        ("n1", "notes", "2026-12-02", 1, #"{"title":"Note"}"#),
    ]
    /// The expected answer to the parameterized query for collection "posts".
    static let expectedPosts = ["p1", "p2", "p3"]
}

let treeSQL = "SELECT path, kind, bytes FROM resources WHERE path >= ? AND path < ? ORDER BY path"
let entriesSQL = """
    SELECT id, published, data ->> '$.title', json_type(data, '$.subtitle'), data ->> '$.n'
    FROM entries WHERE collection = ? ORDER BY rank, id
    """

func buildArtifact(staging: String, artifact: String, revision: String) async throws {
    let store = try await SQLiteDatabase.open(.rollbackStore(path: staging), migrations: contentMigrations)
    try await store.write { (tx) throws(SQLiteError) in
        for r in ContentFixture.resources {
            try tx.execute("INSERT INTO resources VALUES (?, ?, ?)", [.text(r.0), .text(r.1), .blob(r.2)])
        }
        for e in ContentFixture.entries {
            try tx.execute("INSERT INTO entries VALUES (?, ?, ?, ?, ?)",
                           [.text(e.id), .text(e.collection), e.published.map { .text($0) } ?? .null, .integer(e.rank), .text(e.data)])
        }
        try tx.execute("INSERT INTO drafts VALUES ('d1', 'unpublished')")
        try tx.execute("INSERT INTO meta VALUES ('revision', ?)", [.text(revision)])
    }
    try await store.vacuum(into: artifact)
    await store.close()
}

/// Reads the tree and the ordered query in one snapshot and checks both against the fixture.
func readContent(_ checks: Checks, _ label: String, _ source: SQLiteSource) async throws {
    let (tree, posts, revision) = try await source.read { (tx) throws(SQLiteError) in
        (try tx.queryRaw(treeSQL, [.text(Array("collections/posts/".utf8)), .text(Array("collections/posts0".utf8))]),
         try tx.queryRaw(entriesSQL, [.text(Array("posts".utf8))]),
         try tx.scalar("SELECT value FROM meta WHERE key = 'revision'"))
    }
    let expectedTree = ContentFixture.resources.filter { $0.0.hasPrefix("collections/posts/") }
    try checks.expect(tree.map(\.values) == expectedTree.map { [.text(Array($0.0.utf8)), .text(Array($0.1.utf8)), .blob($0.2)] },
                      "\(label): the resource tree lists exactly the collection's files, in path order, byte for byte")
    try checks.expect(posts.map { $0.values[0] } == ContentFixture.expectedPosts.map { .text(Array($0.utf8)) },
                      "\(label): ordered parameterized query, ties broken by id")
    try checks.expect(posts.map { $0.values[1] } == [.text(Array("2026-12-01".utf8)), .null, .text(Array("2026-12-03".utf8))],
                      "\(label): SQL NULL stays NULL")
    try checks.expect(posts[0].values[3] == .text(Array("null".utf8)) && posts[1].values[3] == .null,
                      "\(label): JSON null and an absent member stay distinct")
    try checks.expect(posts[1].values[4] == .integer(9_007_199_254_740_993), "\(label): integers above 2^53 stay exact")
    try checks.expect(revision == .text("r1"), "\(label): one revision for the whole read")
}

/// The public read-only interfaces: a sealed immutable file, an in-memory image and a
/// live source under concurrent writes, all confined to declared tables and functions.
func readOnlySources(_ checks: Checks, scratch: Scratch) async throws {
    let artifact = scratch.path("content.sqlite")
    try await buildArtifact(staging: scratch.path("staging.sqlite"), artifact: artifact, revision: "r1")
    var confinement = SQLiteConfinement.readOnly
    confinement.tables = .only(["resources", "entries", "meta"])

    var fileConfiguration = SQLiteSourceConfiguration(path: artifact, mode: .immutable)
    fileConfiguration.confinement = confinement
    let file = try await SQLiteSource.open(fileConfiguration)
    try checks.expect(try await file.quickCheck().isIntact, "sealed artifact passes quick_check")
    try await readContent(checks, "immutable file", file)
    for sql in ["SELECT body FROM drafts", "DELETE FROM entries", "SELECT randomblob(4)", "PRAGMA user_version"] {
        let refused = await sqliteError { try await file.read { (tx) throws(SQLiteError) in try tx.queryRaw(sql, []) } }
        try checks.expect(refused?.code == .notAuthorized, "confinement refuses \(sql)")
    }
    let vector = await sqliteError {
        try await file.read { (tx) throws(SQLiteError) in
            try tx.queryRaw("SELECT * FROM vector_full_scan('entries', 'data', x'00')", [])
        }
    }
    try checks.expect(vector != nil, "vector search on a read-only source fails explicitly (vector available in build: \(SQLiteVectorSearch.isAvailable))")
    await file.close()

    let bytes = try Data(contentsOf: URL(fileURLWithPath: artifact))
    var imageConfiguration = SQLiteSourceConfiguration(image: try SQLiteImage(bytes: bytes, maxBytes: 1 << 20))
    imageConfiguration.confinement = confinement
    let image = try await SQLiteSource.open(imageConfiguration)
    try await readContent(checks, "image", image)
    await image.close()
    let tooBig = await sqliteError { try SQLiteImage(bytes: bytes, maxBytes: 1024) }
    try checks.expect(tooBig?.code == .tooBig, "an image over its bound is refused before copying")

    // A revision change during the read: a live source keeps its snapshot while the
    // owning writer commits, and the next read sees the new revision.
    let livePath = scratch.path("live.sqlite")
    let writer = try await SQLiteDatabase.open(SQLiteConfiguration(path: livePath), migrations: contentMigrations)
    try await writer.write { (tx) throws(SQLiteError) in
        for e in ContentFixture.entries {
            try tx.execute("INSERT INTO entries VALUES (?, ?, ?, ?, ?)",
                           [.text(e.id), .text(e.collection), e.published.map { .text($0) } ?? .null, .integer(e.rank), .text(e.data)])
        }
        try tx.execute("INSERT INTO meta VALUES ('revision', 'r1')")
    }
    var liveConfiguration = SQLiteSourceConfiguration(path: livePath, mode: .live)
    liveConfiguration.confinement = confinement
    let live = try await SQLiteSource.open(liveConfiguration)
    let started = Signal(), committed = Signal()
    let change = Task {
        guard started.wait(seconds: 10) else { throw CheckFailure(description: "the read never started") }
        try await writer.write { (tx) throws(SQLiteError) in
            try tx.execute("UPDATE meta SET value = 'r2' WHERE key = 'revision'")
            try tx.execute("DELETE FROM entries WHERE id = 'p2'")
        }
        committed.raise()
    }
    let (first, waited, second, posts) = try await live.read { (tx) throws(SQLiteError) in
        let first = try tx.scalar("SELECT value FROM meta WHERE key = 'revision'")
        started.raise()
        let waited = committed.wait(seconds: 10)
        return (first, waited, try tx.scalar("SELECT value FROM meta WHERE key = 'revision'"),
                try tx.queryRaw(entriesSQL, [.text(Array("posts".utf8))]).count)
    }
    try await change.value
    try checks.expect(waited, "the writer committed while the read was open")
    try checks.expect(first == .text("r1") && second == .text("r1") && posts == 3, "the open read keeps revision r1 and all its rows")
    let next = try await live.read { (tx) throws(SQLiteError) in
        (try tx.scalar("SELECT value FROM meta WHERE key = 'revision'"), try tx.queryRaw(entriesSQL, [.text(Array("posts".utf8))]).count)
    }
    try checks.expect(next.0 == .text("r2") && next.1 == 2, "the next read sees revision r2")
    await live.close()
    await writer.close()
}
