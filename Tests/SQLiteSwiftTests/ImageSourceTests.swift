// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import SQLiteSwift
import SQLiteSwiftTesting
import Testing

/// The bytes of the sealed blog copy (rollback mode, 4096-byte pages).
func sealedBlogBytes(_ directory: SQLiteTemporaryDirectory) async throws -> [UInt8] {
    let (_, sealed) = try await makeBlog(directory)
    return Array(try Data(contentsOf: URL(fileURLWithPath: sealed)))
}

func openImageSource(
    _ image: SQLiteImage, configure: (inout SQLiteSourceConfiguration) -> Void = { _ in }
) async throws(SQLiteError) -> SQLiteSource {
    var configuration = SQLiteSourceConfiguration(image: image)
    configure(&configuration)
    return try await SQLiteSource.open(configuration)
}

@Suite("Image sources", .tags(.source), .timeLimit(.minutes(2)))
struct ImageSourceTests {
    @Test("An image source reads related tables from memory and touches no file")
    func readsFromMemory() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var bytes = try await sealedBlogBytes(directory)
        let image = try SQLiteImage(bytes: bytes)
        #expect(image.count == bytes.count)
        #expect(image.pageSize == 4096)
        #expect(image.pageCount == bytes.count / 4096)
        #expect(image.description == "SQLiteImage(\(bytes.count) bytes, \(bytes.count / 4096) pages of 4096)")
        // The image owns a copy: changing the caller's bytes doesn't reach it.
        for index in bytes.indices { bytes[index] = 0 }
        let before = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()

        let source = try await openImageSource(image) { $0.confinement.tables = .only(["authors", "tags"]) }
        #expect(source.configuration.mode == .image)
        #expect(source.configuration.path.isEmpty)
        let (authors, tags) = try await source.read { (tx) throws(SQLiteError) in
            (try tx.queryRaw("SELECT id, name FROM authors ORDER BY id", []),
             try tx.queryRaw("SELECT id, label FROM tags ORDER BY id", []))
        }
        #expect(authors.map { $0.values } == [[.text(Array("ada".utf8)), .text(Array("Ada".utf8))],
                                              [.text(Array("bo".utf8)), .text(Array("Bo".utf8))]])
        #expect(tags.count == 2)
        let secrets = await caught {
            try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT token FROM secrets") }
        }
        #expect(code(secrets) == .notAuthorized)
        let settings = try await source.effectiveSettings()
        #expect(settings.trustedSchema == false)
        #expect(settings.mmapSize == 0)
        await source.close()
        #expect(source.workerExited)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == before)
    }

    @Test("An image source refuses writes and leaves the image's bytes unchanged")
    func neverWrites() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let bytes = try await sealedBlogBytes(directory)
        let image = try SQLiteImage(bytes: bytes)
        let source = try await openImageSource(image)
        let denied = await caught {
            try await source.read { (tx) throws(SQLiteError) in try tx.execute("DELETE FROM tags") }
        }
        #expect(code(denied) == .notAuthorized)
        // Below the confinement and query_only, the deserialized image itself is read-only.
        let writeResult = try await source.unconfinedWriteResult()
        #expect(writeResult == SQLiteResultCode.readOnly.rawValue)
        await source.close()
        image.withBytesForTesting { #expect(Array($0) == bytes) }
    }

    @Test("Several sources share one image and read it at the same time")
    func sharedImage() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let image = try SQLiteImage(bytes: try await sealedBlogBytes(directory))
        let sources = try await withThrowingTaskGroup(of: SQLiteSource.self) { group in
            for _ in 0..<4 { group.addTask { try await openImageSource(image) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        let counts = try await withThrowingTaskGroup(of: SQLiteValue?.self) { group in
            for source in sources {
                group.addTask {
                    try await source.read { (tx) throws(SQLiteError) in try tx.scalar("SELECT count(*) FROM authors") }
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(counts == Array(repeating: .integer(2), count: 4))
        for source in sources { await source.close() }
    }

    @Test("A WAL database, non-databases and truncated bytes are refused before SQLite sees them")
    func headerChecks() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let (live, sealed) = try await makeBlog(directory)
        let wal = await caught { try SQLiteImage(bytes: try Data(contentsOf: URL(fileURLWithPath: live))) }
        #expect(code(wal) == .settingMismatch)
        #expect(wal?.setting?.name == "journal_mode" && wal?.setting?.actual == "wal")

        #expect(code(await caught { try SQLiteImage(bytes: [UInt8]()) }) == .corrupt)
        #expect(code(await caught { try SQLiteImage(bytes: [UInt8](repeating: 0x41, count: 4096)) }) == .corrupt)

        let bytes = Array(try Data(contentsOf: URL(fileURLWithPath: sealed)))
        var badPageSize = bytes
        badPageSize[16] = 0x03; badPageSize[17] = 0x00  // 768 is no power of two
        #expect(code(await caught { try SQLiteImage(bytes: badPageSize) }) == .corrupt)
        // Not a whole number of pages.
        #expect(code(await caught { try SQLiteImage(bytes: bytes.dropLast(100)) }) == .corrupt)
        // Whole pages, but fewer than the header says.
        // Bounded admission, checked before anything is copied.
        #expect(code(await caught { try SQLiteImage(bytes: bytes, maxBytes: bytes.count - 1) }) == .tooBig)
        #expect(code(await caught { try SQLiteImage(bytes: bytes, maxBytes: 100) }) == .invalidArgument)
        #expect(try SQLiteImage(bytes: bytes, maxBytes: bytes.count).count == bytes.count)
        let truncated = await caught { try SQLiteImage(bytes: bytes.dropLast(4096)) }
        #expect(code(truncated) == .corrupt)
        #expect(truncated?.description.contains("claims") == true)
    }

    @Test("Images are equal when their bytes are; a non-contiguous collection is copied too")
    func equality() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let bytes = try await sealedBlogBytes(directory)
        let first = try SQLiteImage(bytes: bytes)
        let second = try SQLiteImage(bytes: bytes.lazy.map { $0 })
        let third = try bytes.withUnsafeBytes { buffer in try SQLiteImage(copying: buffer) }
        #expect(first == second && second == third)
        #expect(first.hashValue == second.hashValue)
        var changed = bytes
        changed[changed.count - 1] ^= 0xFF
        #expect(try SQLiteImage(bytes: changed) != first)
        #expect(SQLiteSourceConfiguration(image: first) == SQLiteSourceConfiguration(image: second))
        #expect(SQLiteSourceMode.image.description == "image")
    }

    @Test("A file identity is checked against the image")
    func fileIdentity() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let identity = SQLiteFileIdentity(applicationID: 0x5343_4339, pageSize: 4096)
        var configuration = SQLiteConfiguration.rollbackStore(path: directory.file("marked.sqlite"))
        configuration.fileIdentity = identity
        let database = try await SQLiteDatabase.open(configuration, migrations: blogMigrations)
        let sealed = directory.file("marked-sealed.sqlite")
        try await database.vacuum(into: sealed)
        await database.close()
        let image = try SQLiteImage(bytes: try Data(contentsOf: URL(fileURLWithPath: sealed)))

        let matching = try await openImageSource(image) { $0.fileIdentity = identity }
        await matching.close()
        let wrong = await caught {
            try await openImageSource(image) { $0.fileIdentity = SQLiteFileIdentity(applicationID: 0x1234, pageSize: 4096) }
        }
        #expect(code(wrong) == .fileIdentityMismatch)
    }

    @Test("Integrity checks run on an image and find a damaged page")
    func integrity() async throws {
        let directory = try SQLiteTemporaryDirectory()
        var bytes = try await sealedBlogBytes(directory)
        let intact = try await openImageSource(try SQLiteImage(bytes: bytes))
        #expect(try await intact.quickCheck().isIntact)
        #expect(try await intact.integrityCheck().isIntact)
        await intact.close()

        // Page 2 holds the first table's b-tree; an invalid page type damages it.
        bytes[4096] = 0x07
        let damaged = try await openImageSource(try SQLiteImage(bytes: bytes))
        do {
            let report = try await damaged.integrityCheck()
            #expect(!report.isIntact)
        } catch {
            #expect(error.code == .corrupt)
        }
        await damaged.close()
    }

    @Test("Image and file settings don't mix")
    func configurationValidation() async throws {
        let directory = try SQLiteTemporaryDirectory()
        let image = try SQLiteImage(bytes: try await sealedBlogBytes(directory))
        var noImage = SQLiteSourceConfiguration(image: image)
        noImage.image = nil
        #expect(code(await caught { try await SQLiteSource.open(noImage) }) == .invalidConfiguration)
        var withPath = SQLiteSourceConfiguration(image: image)
        withPath.path = directory.file("sealed.sqlite")
        #expect(code(await caught { try await SQLiteSource.open(withPath) }) == .invalidConfiguration)
        var fileWithImage = SQLiteSourceConfiguration(path: directory.file("sealed.sqlite"), mode: .immutable)
        fileWithImage.image = image
        #expect(code(await caught { try await SQLiteSource.open(fileWithImage) }) == .invalidConfiguration)
        var unbounded = SQLiteSourceConfiguration(image: image)
        unbounded.operationLimits = SQLiteOperationLimits(timeout: .seconds(1))
        #expect(code(await caught { try await SQLiteSource.open(unbounded) }) == .invalidConfiguration)
    }
}
