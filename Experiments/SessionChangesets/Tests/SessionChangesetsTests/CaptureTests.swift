// SPDX-License-Identifier: Apache-2.0

import CSQLiteSession
import Testing

/// Documents (JSON text and JSONB), KV entries (composite key, WITHOUT ROWID) and
/// chunked assets, plus tables the extension can't or shouldn't capture.
let schema = """
    CREATE TABLE documents (id INTEGER PRIMARY KEY, body TEXT NOT NULL, packed BLOB);
    CREATE TABLE kv (map_id BLOB NOT NULL, key BLOB NOT NULL, payload TEXT NOT NULL,
        PRIMARY KEY (map_id, key)) STRICT, WITHOUT ROWID;
    CREATE TABLE uploads (id INTEGER PRIMARY KEY, state TEXT NOT NULL DEFAULT 'staging');
    CREATE TABLE chunks (id INTEGER PRIMARY KEY, upload_id INTEGER NOT NULL REFERENCES uploads(id) ON DELETE CASCADE,
        seq INTEGER NOT NULL, data BLOB NOT NULL, UNIQUE (upload_id, seq));
    CREATE TABLE assets (name TEXT PRIMARY KEY NOT NULL, upload_id INTEGER NOT NULL REFERENCES uploads(id));
    CREATE TABLE log_no_pk (note TEXT);
    CREATE TABLE nullable_pk (a TEXT, b TEXT, v TEXT, PRIMARY KEY (a, b));
    CREATE VIRTUAL TABLE search USING fts5(body);
    """
let replicated = ["documents", "kv", "uploads", "chunks", "assets"]

@Suite("S1: what the session extension captures")
struct CaptureTests {
    @Test("Inserts, updates and deletes on rowid, composite-key and WITHOUT ROWID tables, JSON text and JSONB")
    func roundTrip() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: schema)
        let replica = try scratch.db("replica", schema: schema)
        let changeset = try capture(source, tables: replicated) {
            try source.exec("""
                INSERT INTO documents VALUES (1, '{"a":1,"b":[1,2]}', jsonb('{"a":1,"b":[1,2]}'));
                INSERT INTO documents VALUES (2, '{"x":"é"}', jsonb('{"x":"é"}'));
                UPDATE documents SET body = json_set(body, '$.a', 2), packed = jsonb_set(packed, '$.a', 2) WHERE id = 1;
                DELETE FROM documents WHERE id = 2;
                INSERT INTO kv VALUES (x'a0', x'00', 'null'), (x'a0', x'', '""'), (x'b0', x'00', '1');
                UPDATE kv SET payload = '2' WHERE map_id = x'b0';
                DELETE FROM kv WHERE map_id = x'a0' AND key = x'';
                """)
        }
        #expect(try changes(changeset).map(\.description) == [
            "INSERT documents",                                   // id 2 was inserted and deleted: nothing
            "INSERT kv", "INSERT kv",                             // net effect per key
        ])
        let applied = apply(replica, changeset)
        #expect(applied.rc == SQLITE_OK && applied.conflicts.isEmpty)
        #expect(try replica.state(replicated) == source.state(replicated))
        // The JSONB value arrives as the same bytes and still decodes.
        #expect(try replica.rows("SELECT json(packed) = json(body) FROM documents") == [["i:1"]])
    }

    @Test("Tables without a primary key, NULL key values, virtual tables and TEMP tables are omitted")
    func omissions() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: schema)
        let changeset = try capture(source, tables: nil) {
            try source.exec("""
                CREATE TEMP TABLE scratchpad (id INTEGER PRIMARY KEY, v TEXT);
                INSERT INTO scratchpad VALUES (1, 'temp');
                INSERT INTO log_no_pk VALUES ('no key');
                INSERT INTO nullable_pk VALUES ('a', NULL, 'null in key'), ('a', 'b', 'full key');
                INSERT INTO search (rowid, body) VALUES (1, 'full text');
                INSERT INTO documents VALUES (1, '{}', NULL);
                """)
        }
        let tables = Set(try changes(changeset).map(\.table))
        #expect(!tables.contains("log_no_pk"))                      // no primary key
        #expect(!tables.contains("scratchpad"))                     // TEMP schema
        #expect(!tables.contains("search"))                         // the virtual table itself
        #expect(try changes(changeset).filter { $0.table == "nullable_pk" }.count == 1)  // the NULL-key row is dropped
        // Attaching every table also captures FTS5's shadow tables: derived state.
        #expect(tables.contains { $0.hasPrefix("search_") })
        #expect(tables.contains("documents"))
    }

    @Test("Incremental BLOB writes are captured as updates of the whole value")
    func incrementalBlob() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: schema)
        let replica = try scratch.db("replica", schema: schema)
        try source.exec("INSERT INTO uploads VALUES (1, 'staging'); INSERT INTO chunks VALUES (1, 1, 0, zeroblob(8))")
        try replica.exec("INSERT INTO uploads VALUES (1, 'staging'); INSERT INTO chunks VALUES (1, 1, 0, zeroblob(8))")
        let changeset = try capture(source, tables: replicated) {
            var blob: OpaquePointer?
            #expect(sqlite3_blob_open(source.handle, "main", "chunks", "data", 1, 1, &blob) == SQLITE_OK)
            let bytes: [UInt8] = [1, 2, 3, 4]
            #expect(sqlite3_blob_write(blob, bytes, 4, 2) == SQLITE_OK)
            sqlite3_blob_close(blob)
        }
        #expect(try changes(changeset).map(\.description) == ["UPDATE chunks"])
        #expect(apply(replica, changeset).rc == SQLITE_OK)
        #expect(try replica.rows("SELECT hex(data) FROM chunks") == [["t:0000010203040000"]])
    }

    @Test("Chunk replacement: a new upload, a repointed asset and the old chunks deleted, in one changeset")
    func chunkReplacement() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: schema)
        let replica = try scratch.db("replica", schema: schema)
        let seed = """
            INSERT INTO uploads VALUES (1, 'published');
            INSERT INTO chunks VALUES (1, 1, 0, x'0101'), (2, 1, 1, x'0202');
            INSERT INTO assets VALUES ('logo', 1);
            """
        try source.exec(seed)
        try replica.exec(seed)
        let changeset = try capture(source, tables: replicated) {
            try source.exec("""
                BEGIN;
                INSERT INTO uploads VALUES (2, 'published');
                INSERT INTO chunks VALUES (3, 2, 0, x'0303');
                UPDATE assets SET upload_id = 2 WHERE name = 'logo';
                DELETE FROM uploads WHERE id = 1;                  -- cascades to chunks 1 and 2
                COMMIT;
                """)
        }
        let ops = try changes(changeset).map(\.description)
        #expect(ops.filter { $0 == "DELETE chunks" }.count == 2)     // cascaded deletes are captured
        // By default the replica's own ON DELETE CASCADE runs during apply, so the
        // captured child deletes find nothing: NOTFOUND, and ABORT rolls it all back.
        let replicaBefore = try replica.state(replicated)
        let cascading = apply(replica, changeset)
        #expect(cascading.rc == SQLITE_ABORT)
        #expect(cascading.conflicts.map(\.description).contains("NOTFOUND DELETE chunks"))
        #expect(try replica.state(replicated) == replicaBefore)
        // FKNOACTION turns foreign-key actions off during apply: the changeset carries them.
        let applied = apply(replica, changeset, flags: SQLITE_CHANGESETAPPLY_FKNOACTION)
        #expect(applied.rc == SQLITE_OK && applied.conflicts.isEmpty)
        #expect(try replica.state(replicated) == source.state(replicated))
    }
    @Test("Derived indexes are rebuilt from authoritative rows, not replicated")
    func derivedIndexes() throws {
        let indexed = """
            CREATE TABLE documents (id INTEGER PRIMARY KEY, body TEXT NOT NULL);
            CREATE VIRTUAL TABLE search USING fts5(body, content = 'documents', content_rowid = 'id');
            CREATE TRIGGER documents_ai AFTER INSERT ON documents BEGIN
                INSERT INTO search (rowid, body) VALUES (new.id, new.body); END;
            CREATE TRIGGER documents_ad AFTER DELETE ON documents BEGIN
                INSERT INTO search (search, rowid, body) VALUES ('delete', old.id, old.body); END;
            CREATE TRIGGER documents_au AFTER UPDATE ON documents BEGIN
                INSERT INTO search (search, rowid, body) VALUES ('delete', old.id, old.body);
                INSERT INTO search (rowid, body) VALUES (new.id, new.body); END;
            """
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: indexed)
        let replica = try scratch.db("replica", schema: indexed)
        let changeset = try capture(source, tables: ["documents"]) {
            try source.exec("""
                INSERT INTO documents VALUES (1, 'alpha beta'), (2, 'gamma');
                UPDATE documents SET body = 'delta' WHERE id = 2;
                """)
        }
        #expect(try changes(changeset).allSatisfy { $0.table == "documents" })   // no shadow tables
        #expect(apply(replica, changeset).rc == SQLITE_OK)
        // The replica's own triggers maintained its index during apply …
        #expect(try replica.rows("SELECT rowid FROM search WHERE search MATCH 'delta'") == [["i:2"]])
        #expect(try replica.rows("SELECT rowid FROM search WHERE search MATCH 'gamma'") == [])
        // … and a full rebuild from the authoritative table gives the same answers.
        try replica.exec("INSERT INTO search (search) VALUES ('rebuild')")
        #expect(try replica.rows("SELECT rowid FROM search WHERE search MATCH 'alpha OR delta' ORDER BY rowid") == [["i:1"], ["i:2"]])
        try replica.exec("INSERT INTO search (search) VALUES ('integrity-check')")
    }
}
