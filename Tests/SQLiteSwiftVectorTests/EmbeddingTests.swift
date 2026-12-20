// SPDX-License-Identifier: Apache-2.0

import SQLiteSwift
import SQLiteSwiftTesting
import SQLiteSwiftVector
import Testing

@Suite("Embeddings")
struct EmbeddingTests {
    let cosine = SQLiteVectorColumn(table: "docs", column: "emb", dimension: 3)
    let euclidean = SQLiteVectorColumn(table: "docs", column: "emb", dimension: 3, metric: .l2)

    @Test("Stores little-endian FLOAT32 bytes and reads them back")
    func roundTrip() throws {
        let embedding = try SQLiteEmbedding([1, -2.5, 0.125], for: cosine)
        #expect(embedding.sqliteValue == .blob([0x00, 0x00, 0x80, 0x3F, 0x00, 0x00, 0x20, 0xC0, 0x00, 0x00, 0x00, 0x3E]))
        #expect(try SQLiteEmbedding(embedding.sqliteValue, dimension: 3) == embedding)
        #expect(cosine.byteCount == 12)
    }

    @Test("Refuses a wrong count, non-finite elements and a zero cosine vector")
    func validation() throws {
        for values: [Float] in [[1, 2], [1, 2, 3, 4], [1, .nan, 3], [.infinity, 1, 1], [0, 0, 0]] {
            #expect(throws: SQLiteError.self) { try SQLiteEmbedding(values, for: cosine) }
            do { _ = try SQLiteEmbedding(values, for: cosine) } catch { #expect(error.code == .invalidArgument) }
        }
        // Zero has no direction, but it is a valid point for L2 and dot product.
        #expect(try SQLiteEmbedding([0, 0, 0], for: euclidean).dimension == 3)
        #expect(try SQLiteEmbedding([0, 0, 0], dimension: 3).values == [0, 0, 0])
        #expect(throws: SQLiteError.self) { try SQLiteEmbedding([1], dimension: 0) }
    }

    @Test("Refuses stored values that are not embeddings of the dimension")
    func storedValues() throws {
        let nan = Float.nan.bitPattern
        let nanBytes: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0] + [UInt8(nan & 0xFF), UInt8(nan >> 8 & 0xFF), UInt8(nan >> 16 & 0xFF), UInt8(nan >> 24)]
        for value: SQLiteValue in [.null, .text("abc"), .blob([0, 0, 0]), .blob(Array(repeating: 0, count: 16)), .blob(nanBytes)] {
            do {
                _ = try SQLiteEmbedding(value, dimension: 3)
                Issue.record("accepted \(value)")
            } catch {
                #expect(error.code == .invalidStoredValue)
            }
        }
    }
}
