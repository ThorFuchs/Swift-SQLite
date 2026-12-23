// SPDX-License-Identifier: Apache-2.0

#if SwiftJSON
import Foundation
import JSON

/// Decodes a `Codable` value, also from the form in which Swift-JSON 1.x stored
/// `Decimal` and `URL`.
///
/// 1.x wrote the two types in their own `Codable` form, an object. 2.x writes a number
/// and a string, and expects them when reading. Swift-JSON does the decoding. Only where
/// it reports that a `Decimal` or `URL` isn't in the 2.x form does `StoredValueDecoder`
/// step down to that value and call the type's own `init(from:)`. An application's
/// object that happens to look the same never takes this path. Swift-JSON 1.x doesn't
/// report such a mismatch, so there the fallback is unused.
func decodeStoredValue<T: Decodable>(_ type: T.Type, from json: JSON) throws -> T {
    try withStoredForm(type, native: { try JSONValueDecoder().decode(type, from: json) }) {
        try JSONValueDecoder().decode(StoredValue<T>.self, from: json).value
    }
}

/// Runs `native`, and `stored` if a `Decimal` or `URL` in the value isn't in the 2.x form.
private func withStoredForm<T>(_ type: T.Type, native: () throws -> T, stored: () throws -> T) throws -> T {
    do {
        return try native()
    } catch DecodingError.typeMismatch(let expected, let context) where expected == Decimal.self || expected == URL.self {
        do {
            return try stored()
        } catch where type == Decimal.self || type == URL.self {
            // Not the 1.x form either: the first error says what is expected.
            throw DecodingError.typeMismatch(expected, context)
        }
    }
}

/// Decodes `T` member by member through `StoredValueDecoder`.
private struct StoredValue<T: Decodable>: Decodable {
    let value: T
    init(from decoder: any Decoder) throws {
        value = try T(from: StoredValueDecoder(base: decoder))
        // Like Swift-JSON: a dictionary must not drop one of two look-alike names.
        if let dictionary = value as? any StringKeyed,
            try decoder.container(keyedBy: AnyKey.self).allKeys.count != dictionary.count {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath, debugDescription: "String dictionary cannot preserve scalar-distinct JSON keys"))
        }
    }
}

/// Forwards to Swift-JSON's decoder and applies `withStoredForm` to every nested value.
private struct StoredValueDecoder: Decoder {
    let base: any Decoder
    var codingPath: [any CodingKey] { base.codingPath }
    var userInfo: [CodingUserInfoKey: Any] { base.userInfo }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        KeyedDecodingContainer(Keyed(base: try base.container(keyedBy: type)))
    }
    func unkeyedContainer() throws -> any UnkeyedDecodingContainer { Unkeyed(base: try base.unkeyedContainer()) }
    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        Single(base: try base.singleValueContainer(), decoder: base)
    }

    struct Keyed<Key: CodingKey>: KeyedDecodingContainerProtocol {
        let base: KeyedDecodingContainer<Key>
        var codingPath: [any CodingKey] { base.codingPath }
        var allKeys: [Key] { base.allKeys }
        func contains(_ key: Key) -> Bool { base.contains(key) }
        func decodeNil(forKey key: Key) throws -> Bool { try base.decodeNil(forKey: key) }
        func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
            try withStoredForm(type, native: { try base.decode(type, forKey: key) }) {
                try StoredValue<T>(from: base.superDecoder(forKey: key)).value
            }
        }
        func nestedContainer<Nested: CodingKey>(keyedBy type: Nested.Type, forKey key: Key) throws -> KeyedDecodingContainer<Nested> {
            try superDecoder(forKey: key).container(keyedBy: type)
        }
        func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
            try superDecoder(forKey: key).unkeyedContainer()
        }
        func superDecoder() throws -> any Decoder { StoredValueDecoder(base: try base.superDecoder()) }
        func superDecoder(forKey key: Key) throws -> any Decoder { StoredValueDecoder(base: try base.superDecoder(forKey: key)) }
    }

    struct Unkeyed: UnkeyedDecodingContainer {
        var base: any UnkeyedDecodingContainer
        var codingPath: [any CodingKey] { base.codingPath }
        var count: Int? { base.count }
        var isAtEnd: Bool { base.isAtEnd }
        var currentIndex: Int { base.currentIndex }
        mutating func decodeNil() throws -> Bool { try base.decodeNil() }
        mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
            // A failed decode leaves the container at the same element.
            var base = base
            defer { self.base = base }
            return try withStoredForm(type, native: { try base.decode(type) }) {
                try StoredValue<T>(from: base.superDecoder()).value
            }
        }
        mutating func nestedContainer<Nested: CodingKey>(keyedBy type: Nested.Type) throws -> KeyedDecodingContainer<Nested> {
            try superDecoder().container(keyedBy: type)
        }
        mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer { try superDecoder().unkeyedContainer() }
        mutating func superDecoder() throws -> any Decoder { StoredValueDecoder(base: try base.superDecoder()) }
    }

    struct Single: SingleValueDecodingContainer {
        let base: any SingleValueDecodingContainer
        let decoder: any Decoder
        var codingPath: [any CodingKey] { base.codingPath }
        func decodeNil() -> Bool { base.decodeNil() }
        func decode<T: Decodable>(_ type: T.Type) throws -> T {
            try withStoredForm(type, native: { try base.decode(type) }) { try StoredValue<T>(from: decoder).value }
        }
    }
}

private struct AnyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

private protocol StringKeyed { var count: Int { get } }
extension Dictionary: StringKeyed where Key == String {}
#endif
