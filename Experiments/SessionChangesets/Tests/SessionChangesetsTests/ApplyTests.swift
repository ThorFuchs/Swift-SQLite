// SPDX-License-Identifier: Apache-2.0

import CSQLiteSession
import Foundation
import Testing

private let kvSchema = """
    CREATE TABLE kv (map_id BLOB NOT NULL, key BLOB NOT NULL, payload TEXT NOT NULL,
        PRIMARY KEY (map_id, key)) STRICT, WITHOUT ROWID;
    CREATE TABLE parents (id INTEGER PRIMARY KEY);
    CREATE TABLE children (id INTEGER PRIMARY KEY, parent INTEGER NOT NULL REFERENCES parents(id));
    """

private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

@Suite("S1: applying changesets")
struct ApplyTests {
    @Test("A random workload in batches reconstructs exactly the state an independent oracle predicts", arguments: [1, 2, 3])
    func oracle(seed: UInt64) throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: kvSchema)
        let replica = try scratch.db("replica", schema: kvSchema)
        var oracle: [[UInt8]: String] = [:]                    // map 0xA0 only; key bytes -> payload
        var generator = SplitMix(seed: seed)
        var batches: [[UInt8]] = []
        for _ in 0..<20 {
            batches.append(try capture(source, tables: ["kv"]) {
                try source.exec("BEGIN")
                for _ in 0..<50 {
                    let key = [UInt8(generator.next() % 40)]
                    switch generator.next() % 3 {
                    case 0:
                        let payload = "\"v\(generator.next() % 1000)\""
                        try source.run("INSERT INTO kv VALUES (x'a0', ?, ?) ON CONFLICT DO UPDATE SET payload = excluded.payload",
                                       [key, payload])
                        oracle[key] = payload
                    case 1:
                        try source.run("DELETE FROM kv WHERE map_id = x'a0' AND key = ?", [key])
                        oracle[key] = nil
                    default:
                        try source.run("UPDATE kv SET payload = payload || ' ' WHERE map_id = x'a0' AND key = ?", [key])
                        if let old = oracle[key] { oracle[key] = old + " " }
                    }
                }
                try source.exec("COMMIT")
            })
        }
        for batch in batches {
            let applied = apply(replica, batch)
            #expect(applied.rc == SQLITE_OK && applied.conflicts.isEmpty)
        }
        let expected = oracle.keys.sorted { $0.lexicographicallyPrecedes($1) }.map { ["b:a0", "b:" + hex($0), "t:" + oracle[$0]!] }
        #expect(try replica.rows("SELECT * FROM kv ORDER BY map_id, key") == expected)
        #expect(try source.rows("SELECT * FROM kv ORDER BY map_id, key") == expected)
    }

    @Test("Replaying a changeset reports every change as a conflict; OMIT keeps the state")
    func replay() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: kvSchema)
        let replica = try scratch.db("replica", schema: kvSchema)
        try source.exec("INSERT INTO kv VALUES (x'a0', x'02', '2'), (x'a0', x'03', '3')")
        try replica.exec("INSERT INTO kv VALUES (x'a0', x'02', '2'), (x'a0', x'03', '3')")
        let changeset = try capture(source, tables: ["kv"]) {
            try source.exec("""
                INSERT INTO kv VALUES (x'a0', x'01', '1');
                UPDATE kv SET payload = '22' WHERE key = x'02';
                DELETE FROM kv WHERE key = x'03';
                """)
        }
        #expect(apply(replica, changeset).conflicts.isEmpty)
        let after = try replica.state(["kv"])
        let again = apply(replica, changeset, decide: { _ in SQLITE_CHANGESET_OMIT })
        #expect(again.rc == SQLITE_OK)
        #expect(Set(again.conflicts.map(\.description)) == ["CONFLICT INSERT kv", "DATA UPDATE kv", "NOTFOUND DELETE kv"])
        #expect(try replica.state(["kv"]) == after)
    }

    @Test("A missing changeset is reported, never silent: later changes hit NOTFOUND or DATA")
    func missingChange() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: kvSchema)
        let replica = try scratch.db("replica", schema: kvSchema)
        let first = try capture(source, tables: ["kv"]) { try source.exec("INSERT INTO kv VALUES (x'a0', x'01', '1')") }
        let second = try capture(source, tables: ["kv"]) { try source.exec("UPDATE kv SET payload = '2'") }
        let third = try capture(source, tables: ["kv"]) { try source.exec("UPDATE kv SET payload = '3'") }
        _ = first
        let skippedFirst = apply(replica, second)                  // the row was never inserted here
        #expect(skippedFirst.rc == SQLITE_ABORT && skippedFirst.conflicts.map(\.description) == ["NOTFOUND UPDATE kv"])
        #expect(apply(replica, first).rc == SQLITE_OK)
        let skippedSecond = apply(replica, third)                  // the old value isn't the expected one
        #expect(skippedSecond.rc == SQLITE_ABORT && skippedSecond.conflicts.map(\.description) == ["DATA UPDATE kv"])
    }

    @Test("Foreign-key violations surface once at the end; ABORT rolls everything back")
    func foreignKeys() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: kvSchema)
        let replica = try scratch.db("replica", schema: kvSchema)
        try source.exec("INSERT INTO parents VALUES (1)")             // the replica never gets the parent
        let changeset = try capture(source, tables: ["parents", "children", "kv"]) {
            try source.exec("INSERT INTO children VALUES (1, 1); INSERT INTO kv VALUES (x'a0', x'01', '1')")
        }
        let aborted = apply(replica, changeset)
        #expect(aborted.rc == SQLITE_CONSTRAINT)
        #expect(aborted.conflicts.map(\.description) == ["FOREIGN_KEY -"])
        #expect(try replica.rows("SELECT count(*) FROM children UNION ALL SELECT count(*) FROM kv") == [["i:0"], ["i:0"]])
    }

    @Test("Schema drift: a missing table is skipped quietly unless the filter notices; an added column is tolerated")
    func schemaDrift() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: kvSchema)
        let replica = try scratch.db("replica", schema: "CREATE TABLE parents (id INTEGER PRIMARY KEY, extra TEXT DEFAULT 'x');")
        let changeset = try capture(source, tables: ["kv", "parents"]) {
            try source.exec("INSERT INTO kv VALUES (x'a0', x'01', '1'); INSERT INTO parents VALUES (7)")
        }
        let applied = apply(replica, changeset)
        // No error and no conflict for the kv change the replica can't hold.
        #expect(applied.rc == SQLITE_OK && applied.conflicts.isEmpty)
        #expect(try replica.rows("SELECT * FROM parents") == [["i:7", "t:x"]])   // extra column: its default
        // A filter that checks the replica's schema turns the silent skip into a signal.
        let known = Set(try replica.rows("SELECT name FROM sqlite_schema WHERE type = 'table'").map { String($0[0].dropFirst(2)) })
        let checked = apply(replica, changeset, filter: { known.contains($0) }, decide: { _ in SQLITE_CHANGESET_OMIT })
        #expect(checked.skippedTables == ["kv"])
    }

    @Test("An interrupted apply and an enclosing rollback leave the target unchanged")
    func interruptedAndRolledBack() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: kvSchema)
        let replica = try scratch.db("replica", schema: kvSchema)
        try replica.exec("INSERT INTO kv VALUES (x'a0', x'05', 'local')")
        let changeset = try capture(source, tables: ["kv"]) {
            try source.exec("INSERT INTO kv VALUES (x'a0', x'01', '1'), (x'a0', x'05', 'remote'), (x'a0', x'09', '9')")
        }
        let before = try replica.state(["kv"])
        let interrupted = apply(replica, changeset)                 // the conflict on key 05 aborts midway
        #expect(interrupted.rc == SQLITE_ABORT)
        #expect(try replica.state(["kv"]) == before)
        try replica.exec("BEGIN")
        #expect(apply(replica, changeset, decide: { _ in SQLITE_CHANGESET_REPLACE }).rc == SQLITE_OK)
        try replica.exec("ROLLBACK")
        #expect(try replica.state(["kv"]) == before)
    }

    @Test("Applied changes are ordinary writes: update hooks and triggers see them")
    func observationAfterApply() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: kvSchema)
        let replica = try scratch.db("replica", schema: kvSchema + """
            CREATE TABLE audit (op TEXT);
            CREATE TRIGGER kv_ins AFTER INSERT ON kv BEGIN INSERT INTO audit VALUES ('insert'); END;
            CREATE TRIGGER kv_upd AFTER UPDATE ON kv BEGIN INSERT INTO audit VALUES ('update'); END;
            """)
        let changeset = try capture(source, tables: ["kv"]) {
            try source.exec("INSERT INTO kv VALUES (x'a0', x'01', '1'), (x'a0', x'02', '2')")
        }
        final class Counter { var count = 0 }
        let counter = Counter()
        sqlite3_update_hook(replica.handle, { context, _, _, _, _ in
            Unmanaged<Counter>.fromOpaque(context!).takeUnretainedValue().count += 1
        }, Unmanaged.passUnretained(counter).toOpaque())
        #expect(apply(replica, changeset).rc == SQLITE_OK)
        // WITHOUT ROWID tables don't call the update hook; the trigger writes to a rowid table do.
        #expect(counter.count == 2)
        #expect(try replica.rows("SELECT op FROM audit") == [["t:insert"], ["t:insert"]])
        sqlite3_update_hook(replica.handle, nil, nil)
    }

    @Test("Streaming apply reads the changeset in small parts and matches the one-shot result")
    func streaming() throws {
        let scratch = try Scratch()
        let source = try scratch.db("source", schema: kvSchema)
        let bulk = try scratch.db("bulk", schema: kvSchema)
        let streamed = try scratch.db("streamed", schema: kvSchema)
        let payload = String(repeating: "x", count: 1000)
        let changeset = try capture(source, tables: ["kv"]) {
            try source.exec("BEGIN")
            for i in 0..<5000 { try source.run("INSERT INTO kv VALUES (x'a0', ?, ?)", [withUnsafeBytes(of: Int32(i).bigEndian, Array.init), payload]) }
            try source.exec("COMMIT")
        }
        #expect(changeset.count > 5_000_000)
        #expect(apply(bulk, changeset).rc == SQLITE_OK)
        let streamedResult = applyStreaming(streamed, changeset, chunk: 4096)
        #expect(streamedResult.rc == SQLITE_OK && streamedResult.conflicts.isEmpty)
        #expect(try streamed.state(["kv"]) == bulk.state(["kv"]))
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
