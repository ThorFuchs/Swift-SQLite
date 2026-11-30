// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import SQLiteSwift
import SQLiteSwiftTesting
import Testing

@Suite("Sealing a portable artifact", .tags(.source, .durability), .timeLimit(.minutes(2)))
struct SealingTests {
    @Test("Staging store, vacuum(into:), then a confined integrity check on the immutable copy")
    func sealAndVerify() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let staging = directory.file("staging.sqlite")
        let artifact = directory.file("artifact.sqlite")
        let store = try await SQLiteDatabase.open(.rollbackStore(path: staging), migrations: blogMigrations)
        try await store.vacuum(into: artifact)
        await store.close()

        let header = try headerBytes(artifact)
        #expect(header[18] == 1 && header[19] == 1)
        let source = try await openSource(artifact, .immutable) { $0.confinement.tables = .only(["tags"]) }
        #expect(try await source.integrityCheck().isIntact)
        #expect(try await source.quickCheck().isIntact)
        // The check is SQLiteSwift's own pragma; the caller's SQL still can't run one.
        let pragma = await caught { try await source.read { (tx) throws(SQLiteError) in try tx.scalar("PRAGMA quick_check") } }
        #expect(code(pragma) == .notAuthorized)
        await source.close()
        let siblings = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("artifact") }
        #expect(siblings == ["artifact.sqlite"])
    }

    @Test("A damaged artifact fails the integrity check or the open, never silently")
    func damagedArtifact() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let staging = directory.file("staging.sqlite")
        let artifact = directory.file("artifact.sqlite")
        let store = try await SQLiteDatabase.open(.rollbackStore(path: staging), migrations: blogMigrations)
        try await store.write { (tx) throws(SQLiteError) in
            try tx.execute("CREATE INDEX tags_by_label ON tags (label)")
            for index in 0..<2_000 { try tx.execute("INSERT INTO tags VALUES (?, ?)", [.text("t\(index)"), .text("Label \(index)")]) }
        }
        try await store.vacuum(into: artifact)
        await store.close()

        // Overwrite the b-tree header of the last page.
        var bytes = try Data(contentsOf: URL(fileURLWithPath: artifact))
        let pageSize = Int(bytes[16]) << 8 | Int(bytes[17])
        let offset = bytes.count - pageSize
        bytes.replaceSubrange(offset..<(offset + 16), with: Data(repeating: 0xA5, count: 16))
        try bytes.write(to: URL(fileURLWithPath: artifact))

        do {
            let source = try await openSource(artifact, .immutable)
            let report = try await source.integrityCheck()
            await source.close()
            #expect(!report.isIntact)
        } catch let error as SQLiteError {
            #expect(error.code == .corrupt, "\(error)")
        }
    }

    @Test("Syncing a copy flushes the file and its directory, and reports failures")
    func syncHelper() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let path = directory.file("copy.bin")
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: path))
        try syncToStableStorage(path, fullFSync: true)
        try syncToStableStorage(path, fullFSync: false)
        #expect(throws: SQLiteError.self) { try syncToStableStorage(directory.file("missing.bin"), fullFSync: true) }
    }
}
