// SPDX-License-Identifier: Apache-2.0

#if IsolatedEngine
internal import CSQLiteSwiftIsolated
#elseif os(Linux)
internal import CSQLiteSwift
#else
internal import SQLite3
#endif

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The bytes of a complete SQLite database file, held in memory, for an
/// ``SQLiteSource`` opened in ``SQLiteSourceMode/image`` mode.
///
/// Use an image to read a database you already have as bytes, for example a file a
/// content pipeline has read, bounded and hashed, or a database that came over the
/// network, without writing it to disk and without SQLite touching the file system:
///
/// ```swift
/// let image = try SQLiteImage(bytes: bytes)
/// let source = try await SQLiteSource.open(SQLiteSourceConfiguration(image: image))
/// let rows = try await source.read { tx throws(SQLiteError) in
///     try tx.queryRaw("SELECT id, title FROM posts ORDER BY id", [])
/// }
/// await source.close()
/// ```
///
/// ## Ownership
///
/// The initializer copies the bytes into a buffer the image owns; later changes to
/// the caller's bytes don't reach it. SQLite opens that buffer read-only
/// (`sqlite3_deserialize` with `SQLITE_DESERIALIZE_READONLY` and without
/// `SQLITE_DESERIALIZE_FREEONCLOSE`): it never writes, resizes or frees it. Every
/// source opened on the image keeps the image alive until its connection is closed,
/// so the buffer outlives every reader. Several sources may share one image; it is
/// never copied again.
///
/// ## Header checks
///
/// The initializer checks the 100-byte database header before SQLite sees the
/// bytes: the magic string, a valid page size, a length that is a whole number of
/// pages, and a database size in the header that fits in the bytes. An image must be
/// in rollback mode (header bytes 18 and 19 are 1); a WAL database is refused, since
/// its committed content may still be in a `-wal` file the image doesn't contain.
/// Checkpoint the database or copy it with ``SQLiteDatabase/vacuum(into:limits:)``
/// first. The header checks don't prove the pages are intact; use
/// ``SQLiteSource/quickCheck(maxProblems:limits:)`` or
/// ``SQLiteSource/integrityCheck(maxProblems:limits:)`` for that.
public final class SQLiteImage: @unchecked Sendable, Hashable, CustomStringConvertible {
    // @unchecked: `storage` is written once in the initializer and only read after
    // that, by any thread; it is freed in deinit, when nobody can read it any more.
    private let storage: UnsafeMutableRawBufferPointer

    /// The number of bytes in the image.
    public var count: Int { storage.count }
    /// The page size from the header, in bytes (512 to 65536).
    public let pageSize: Int
    /// The number of pages the bytes hold (`count / pageSize`).
    public var pageCount: Int { storage.count / pageSize }

    /// The default for the `maxBytes` parameter of the initializers: 256 MiB.
    public static let defaultMaxBytes = 256 * 1024 * 1024

    /// Copies `bytes` into a new image after checking the database header.
    ///
    /// - Parameters:
    ///   - bytes: A complete SQLite database file in rollback mode.
    ///   - maxBytes: The largest image to accept. It is checked before anything is
    ///     copied. Default ``defaultMaxBytes``.
    /// - Throws: ``SQLiteError/Code/tooBig`` when `bytes` is larger than `maxBytes`;
    ///   ``SQLiteError/Code/invalidArgument`` when `maxBytes` is below 512;
    ///   ``SQLiteError/Code/corrupt`` when the bytes don't start with a SQLite
    ///   header or have an invalid page size (result code
    ///   ``SQLiteResultCode/notADatabase``), or when they aren't a whole number of
    ///   pages or are shorter than the header says (``SQLiteResultCode/corrupt``);
    ///   ``SQLiteError/Code/settingMismatch`` for a database in WAL mode.
    public convenience init(bytes: some Collection<UInt8>, maxBytes: Int = SQLiteImage.defaultMaxBytes) throws(SQLiteError) {
        try Self.admit(count: bytes.count, maxBytes: maxBytes)
        let copied: UnsafeMutableRawBufferPointer? = bytes.withContiguousStorageIfAvailable { buffer in
            Self.copy(UnsafeRawBufferPointer(buffer))
        }
        if let copied {
            try self.init(adopting: copied)
        } else {
            let array = Array(bytes)
            try self.init(adopting: array.withUnsafeBytes { Self.copy($0) })
        }
    }

    /// Copies the bytes in `buffer` into a new image after checking the database
    /// header.
    ///
    /// - Parameters:
    ///   - buffer: A complete SQLite database file in rollback mode. It is only read
    ///     during the call.
    ///   - maxBytes: The largest image to accept, checked before anything is copied.
    /// - Throws: As ``init(bytes:maxBytes:)``.
    public convenience init(
        copying buffer: UnsafeRawBufferPointer, maxBytes: Int = SQLiteImage.defaultMaxBytes
    ) throws(SQLiteError) {
        try Self.admit(count: buffer.count, maxBytes: maxBytes)
        try self.init(adopting: Self.copy(buffer))
    }

    /// Takes ownership of `storage`; frees it when the header check fails.
    private init(adopting storage: UnsafeMutableRawBufferPointer) throws(SQLiteError) {
        do throws(SQLiteError) {
            self.pageSize = try Self.checkHeader(UnsafeRawBufferPointer(storage))
        } catch {
            storage.deallocate()
            throw error
        }
        self.storage = storage
    }

    deinit {
        storage.deallocate()
    }

    /// Bounded admission: refuses an image larger than `maxBytes` before copying it.
    private static func admit(count: Int, maxBytes: Int) throws(SQLiteError) {
        guard maxBytes >= 512 else { throw .invalidArgument("maxBytes must be at least 512") }
        guard count <= maxBytes else {
            throw .sqlite(
                code: SQLiteResultCode(rawValue: SQLITE_TOOBIG),
                message: "an image of \(count) bytes is larger than maxBytes (\(maxBytes))")
        }
    }

    /// A buffer with a copy of `source`, never empty, so it always has an address.
    private static func copy(_ source: UnsafeRawBufferPointer) -> UnsafeMutableRawBufferPointer {
        let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: max(source.count, 1), alignment: 16)
        if let base = source.baseAddress, source.count > 0 {
            storage.baseAddress!.copyMemory(from: base, byteCount: source.count)
        }
        return UnsafeMutableRawBufferPointer(rebasing: storage[0..<source.count])
    }

    /// Checks the 100-byte header against the length of the bytes and returns the
    /// page size.
    static func checkHeader(_ bytes: UnsafeRawBufferPointer) throws(SQLiteError) -> Int {
        let magic = Array("SQLite format 3".utf8) + [0]
        guard bytes.count >= 100, Array(bytes[0..<16]) == magic else {
            throw .sqlite(
                code: SQLiteResultCode(rawValue: SQLITE_NOTADB),
                message: "an image must start with a SQLite database header (\(bytes.count) bytes)")
        }
        let rawPageSize = Int(bytes[16]) << 8 | Int(bytes[17])
        let pageSize = rawPageSize == 1 ? 65536 : rawPageSize
        guard pageSize >= 512, pageSize <= 65536, pageSize & (pageSize - 1) == 0 else {
            throw .sqlite(
                code: SQLiteResultCode(rawValue: SQLITE_NOTADB),
                message: "an image header has an invalid page size \(rawPageSize)")
        }
        guard bytes[18] == 1, bytes[19] == 1 else {
            let actual = bytes[18] == 2 && bytes[19] == 2 ? "wal" : "header bytes \(bytes[18])/\(bytes[19])"
            throw .settingMismatch(
                setting: "journal_mode", expected: "rollback (header bytes 18/19 = 1)", actual: actual)
        }
        guard bytes.count % pageSize == 0 else {
            throw .sqlite(
                code: SQLiteResultCode(rawValue: SQLITE_CORRUPT),
                message: "an image of \(bytes.count) bytes is not a whole number of \(pageSize)-byte pages")
        }
        // The size in the header is valid when the change counter (24...27) matches
        // the version-valid-for number (92...95); see the file format's section 1.3.7.
        func word(_ offset: Int) -> UInt32 {
            (0..<4).reduce(0) { $0 << 8 | UInt32(bytes[offset + $1]) }
        }
        let headerPages = Int(word(28))
        if headerPages > 0, word(24) == word(92), headerPages > bytes.count / pageSize {
            throw .sqlite(
                code: SQLiteResultCode(rawValue: SQLITE_CORRUPT),
                message: "the image header claims \(headerPages) pages; the bytes hold \(bytes.count / pageSize)")
        }
        return pageSize
    }

    /// The image's bytes, for `sqlite3_deserialize`. SQLite only reads them.
    var baseAddress: UnsafeMutablePointer<UInt8> {
        storage.baseAddress!.assumingMemoryBound(to: UInt8.self)
    }

    /// Calls `body` with the image's bytes (tests only).
    func withBytesForTesting<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R {
        try body(UnsafeRawBufferPointer(storage))
    }

    /// Two images are equal when they hold the same bytes.
    public static func == (lhs: SQLiteImage, rhs: SQLiteImage) -> Bool {
        lhs === rhs || (lhs.count == rhs.count && memcmp(lhs.storage.baseAddress!, rhs.storage.baseAddress!, lhs.count) == 0)
    }

    /// Hashes the length and the header, which differ between almost all databases.
    public func hash(into hasher: inout Hasher) {
        hasher.combine(count)
        hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: storage[0..<100]))
    }

    /// The size and page layout, for example `SQLiteImage(8192 bytes, 2 pages of 4096)`.
    public var description: String {
        "SQLiteImage(\(count) bytes, \(pageCount) pages of \(pageSize))"
    }
}
