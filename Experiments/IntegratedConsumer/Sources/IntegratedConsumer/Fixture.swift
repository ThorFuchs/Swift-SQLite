// SPDX-License-Identifier: Apache-2.0
import Foundation
import SQLiteSwift
import SQLiteSwiftModels

// The consumer's own schema. Nothing here lives in the library.
//
// Authority: `revisions`, `people`, `documents`, `measurements`, `kv_entries`, `tasks`
// and `assets` are authoritative. `documents_fts` and `document_embeddings` are
// derived: they can be rebuilt from authoritative rows, and each embedding records the
// document revision it was computed from.
let consumerMigrations: [SQLiteMigration] = [
    SQLiteMigration(version: 1, name: "integrated fixture", sql: """
        CREATE TABLE revisions (rev INTEGER PRIMARY KEY, label TEXT NOT NULL) STRICT;
        CREATE TABLE people (
            id INTEGER PRIMARY KEY,
            name TEXT NOT NULL,
            rev INTEGER NOT NULL REFERENCES revisions(rev)
        ) STRICT;
        CREATE TABLE documents (
            id INTEGER PRIMARY KEY,
            owner INTEGER NOT NULL REFERENCES people(id),
            rev INTEGER NOT NULL REFERENCES revisions(rev),
            title TEXT NOT NULL,
            summary TEXT NOT NULL,
            body BLOB NOT NULL CHECK (json_valid(body, 8)),
            status TEXT GENERATED ALWAYS AS (body ->> '$.status') VIRTUAL
        ) STRICT;
        CREATE INDEX documents_by_status ON documents(status, id);
        CREATE TABLE measurements (
            person INTEGER NOT NULL REFERENCES people(id),
            day TEXT NOT NULL,
            steps INTEGER NOT NULL,
            PRIMARY KEY (person, day)
        ) STRICT, WITHOUT ROWID;
        CREATE TABLE kv_entries (
            map_id BLOB NOT NULL CHECK (length(map_id) = 16),
            key BLOB NOT NULL,
            payload TEXT NOT NULL CHECK (json_valid(payload)),
            rev INTEGER NOT NULL REFERENCES revisions(rev),
            PRIMARY KEY (map_id, key)
        ) STRICT, WITHOUT ROWID;
        CREATE TABLE assets (id INTEGER PRIMARY KEY, name TEXT NOT NULL, bytes BLOB NOT NULL) STRICT;
        CREATE VIRTUAL TABLE documents_fts USING fts5(title, summary, content='documents', content_rowid='id');
        CREATE TRIGGER documents_ai AFTER INSERT ON documents BEGIN
            INSERT INTO documents_fts(rowid, title, summary) VALUES (new.id, new.title, new.summary);
        END;
        CREATE TRIGGER documents_ad AFTER DELETE ON documents BEGIN
            INSERT INTO documents_fts(documents_fts, rowid, title, summary) VALUES ('delete', old.id, old.title, old.summary);
        END;
        CREATE TRIGGER documents_au AFTER UPDATE ON documents BEGIN
            INSERT INTO documents_fts(documents_fts, rowid, title, summary) VALUES ('delete', old.id, old.title, old.summary);
            INSERT INTO documents_fts(rowid, title, summary) VALUES (new.id, new.title, new.summary);
        END;
        CREATE TABLE document_embeddings (
            doc_id INTEGER PRIMARY KEY REFERENCES documents(id) ON DELETE CASCADE,
            source_rev INTEGER NOT NULL,
            emb BLOB NOT NULL CHECK (typeof(emb) = 'blob' AND length(emb) = 32)
        );
        CREATE TABLE tasks (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            done INTEGER NOT NULL,
            revision INTEGER NOT NULL CHECK (revision >= 1),
            incarnation BLOB NOT NULL
        );
        """),
    SQLiteModelSchema.migration(version: 2),
]

/// Tables whose rows are the consumer's authoritative state, in a fixed order.
let authoritativeTables = ["revisions", "people", "documents", "measurements", "kv_entries", "assets", "tasks"]

/// A managed record for the model layer's live queries.
struct TaskRecord: SQLiteRecord, Equatable {
    var id: String
    var title: String
    var done: Bool

    static let idColumn = SQLiteColumn("id", \TaskRecord.id, .text)
    static let titleColumn = SQLiteColumn("title", \TaskRecord.title, .text)
    static let doneColumn = SQLiteColumn("done", \TaskRecord.done, .bool)
    static let descriptor = SQLiteRecordDescriptor(
        table: "tasks", key: idColumn, columns: titleColumn, doneColumn
    ) { row throws(SQLiteError) in
        TaskRecord(id: try row.value(idColumn), title: try row.value(titleColumn), done: try row.value(doneColumn))
    }
}

let statuses = ["draft", "review", "published"]
let words = ["harbor", "lantern", "meadow", "copper", "orbit", "violet", "summit", "river",
             "ember", "glacier", "willow", "signal", "falcon", "prairie", "quartz", "tundra"]

struct Seed {
    var people: [(id: Int64, name: String)] = []
    var documents: [(id: Int64, owner: Int64, title: String, summary: String, status: String, score: Int)] = []
    var measurements: [(person: Int64, day: String, steps: Int64)] = []
}

/// Deterministic synthetic data: 12 people, 120 documents, 45 days of steps each.
func makeSeed() -> Seed {
    var g = Generator(seed: 72)
    var seed = Seed()
    for id in 1...12 { seed.people.append((Int64(id), "Person \(id)")) }
    for id in 1...120 {
        let title = "\(g.pick(words)) \(g.pick(words))"
        let summary = (0..<6).map { _ in g.pick(words) }.joined(separator: " ")
        seed.documents.append((Int64(id), Int64(g.int(1..<13)), title, summary, g.pick(statuses), g.int(0..<100)))
    }
    var day = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: TimeZone(identifier: "UTC"),
                             year: 2026, month: 10, day: 1).date!
    for _ in 0..<45 {
        let label = ISO8601DateFormatter.string(from: day, timeZone: TimeZone(identifier: "UTC")!,
                                                formatOptions: [.withFullDate])
        for person in seed.people { seed.measurements.append((person.id, label, Int64(g.int(2_000..<15_000)))) }
        day = day.addingTimeInterval(86_400)
    }
    return seed
}

func documentBody(status: String, score: Int, owner: Int64) -> String {
    #"{"status":"\#(status)","score":\#(score),"owner":\#(owner),"tags":["fixture"]}"#
}

/// Writes revision 1: every authoritative table at once.
func loadSeed(_ seed: Seed, into tx: SQLiteTransaction) throws(SQLiteError) {
    try tx.execute("INSERT INTO revisions VALUES (1, 'seed')")
    for p in seed.people { try tx.execute("INSERT INTO people VALUES (?, ?, 1)", [.integer(p.id), .text(p.name)]) }
    for d in seed.documents {
        try tx.execute("INSERT INTO documents (id, owner, rev, title, summary, body) VALUES (?, ?, 1, ?, ?, jsonb(?))",
                       [.integer(d.id), .integer(d.owner), .text(d.title), .text(d.summary),
                        .text(documentBody(status: d.status, score: d.score, owner: d.owner))])
    }
    for m in seed.measurements {
        try tx.execute("INSERT INTO measurements VALUES (?, ?, ?)", [.integer(m.person), .text(m.day), .integer(m.steps)])
    }
}

/// A digest of every authoritative row, independent of storage order.
func authoritativeDigest(_ tx: SQLiteTransaction) throws(SQLiteError) -> [String: Int64] {
    var digest: [String: Int64] = [:]
    for table in authoritativeTables {
        // A stable textual rendering of each row, hashed with FNV-1a in Swift.
        let rows = try tx.query("SELECT * FROM \(table) ORDER BY 1, 2", limits: SQLiteQueryLimits(maxRows: 100_000, maxBytes: 16 << 20))
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for r in rows {
            for byte in r.values.map(render).joined(separator: "\u{1F}").utf8 {
                hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3
            }
            hash = (hash ^ 0x1E) &* 0x100_0000_01b3
        }
        digest[table] = Int64(bitPattern: hash)
        digest[table + ".count"] = Int64(rows.count)
    }
    return digest
}

/// An exact rendering of a value: blobs as hex, reals by their bits.
func render(_ value: SQLiteValue) -> String {
    switch value {
    case .null: "n"
    case .integer(let v): "i\(v)"
    case .real(let v): "r\(v.bitPattern)"
    case .text(let s): "t" + s
    case .blob(let b): "b" + b.map { String(format: "%02x", $0) }.joined()
    }
}
