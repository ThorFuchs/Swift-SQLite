// SPDX-License-Identifier: Apache-2.0

public import Foundation
public import SQLiteSwift

/// A record whose columns can be used in Foundation's `#Predicate`.
///
/// ```swift
/// extension Article: SQLiteFilterableRecord {
///     static let filterColumns: [SQLiteFilterColumn<Article>] = [
///         .init(\.status, statusColumn), .init(\.year, yearColumn),
///     ]
/// }
///
/// let filter = try SQLitePredicate(#Predicate<Article> { $0.status == "published" && $0.year > 2020 })
/// ```
public protocol SQLiteFilterableRecord: SQLiteRecord {
    /// The columns that predicates may use.
    static var filterColumns: [SQLiteFilterColumn<Self>] { get }
}

/// Connects a property to its column, for ``SQLiteFilterableRecord``.
public struct SQLiteFilterColumn<Record: SQLiteRecord>: Sendable {
    let keyPath: any AnyKeyPath & Sendable
    let name: SQLiteIdentifier
    let isOptional: Bool
    /// `nil` for a value of another type.
    let encode: @Sendable (Any) throws(SQLiteError) -> SQLiteRawValue?

    /// Connects a property to its column.
    ///
    /// - Parameters:
    ///   - keyPath: The property, as predicates name it.
    ///   - column: The column that stores the same property.
    public init<Value>(_ keyPath: any KeyPath<Record, Value> & Sendable, _ column: SQLiteColumn<Record, Value>) {
        self.keyPath = keyPath
        name = SQLiteIdentifier(column.name)
        isOptional = Value.self is any OptionalValue.Type
        encode = { (value) throws(SQLiteError) in
            guard let value = value as? Value else { return nil }
            return try column.codec.encode(value)
        }
    }
}

private protocol OptionalValue {}
extension Optional: OptionalValue {}

extension SQLitePredicate {
    /// Translates a Foundation predicate to SQL.
    ///
    /// Supported are `==`, `!=`, `<`, `<=`, `>`, `>=` between a property and a value,
    /// comparisons with `nil`, `Bool` properties, `contains` on a list of values
    /// (`statuses.contains($0.status)`), and `&&`, `||` and `!`. Everything else throws;
    /// nothing is evaluated in Swift or left out. Foundation requires that compared values
    /// are `Codable`, enums included.
    ///
    /// Values are compared in their stored form. A comparison by size is right for codecs
    /// that keep the order, such as numbers. Text compares by its UTF-8 bytes, so the same
    /// letter in composed and decomposed form differs, unlike in Swift.
    ///
    /// - Throws: `SQLiteError.Code.invalidArgument` naming what is not supported.
    public init<Record: SQLiteFilterableRecord>(_ predicate: Predicate<Record>) throws(SQLiteError) {
        let columns = Record.filterColumns
        func resolve(_ path: AnyKeyPath) throws(SQLiteError) -> TranslatedColumn {
            guard let column = columns.first(where: { $0.keyPath == path }) else {
                throw .invalidArgument("predicate: \(path) is not one of the filter columns of \(Record.self)")
            }
            return TranslatedColumn(name: column.name, isOptional: column.isOptional, encode: column.encode)
        }
        self = try translate(predicate.expression).condition(resolve)
    }
}

// MARK: - Translation

struct TranslatedColumn {
    let name: SQLiteIdentifier
    let isOptional: Bool
    let encode: (Any) throws(SQLiteError) -> SQLiteRawValue?

    func value(_ value: Any) throws(SQLiteError) -> SQLiteValue {
        switch try encode(value) {
        case .null?: return .null
        case .integer(let value)?: return .integer(value)
        case .real(let value)?: return .real(value)
        case .blob(let bytes)?: return .blob(bytes)
        case .text(let bytes)?: return .text(String(decoding: bytes, as: UTF8.self))
        case nil: throw .invalidArgument("predicate: \(type(of: value)) does not fit column \(name)")
        }
    }
}

/// A part of a predicate.
private enum Operand {
    /// The record itself.
    case record
    case property(AnyKeyPath)
    case value(Any)
    case condition((_ resolve: Resolve) throws(SQLiteError) -> SQLitePredicate)

    typealias Resolve = (AnyKeyPath) throws(SQLiteError) -> TranslatedColumn

    func condition(_ resolve: Resolve) throws(SQLiteError) -> SQLitePredicate {
        switch self {
        case .condition(let make): return try make(resolve)
        case .property(let path):
            let column = try resolve(path)
            return comparison(column, .equal, try column.value(true))
        case .value(let value):
            guard let value = value as? Bool else { break }
            return value ? .and([]) : .or([])
        case .record: break
        }
        throw .invalidArgument("predicate: expected a condition")
    }
}

private enum Comparison {
    case equal, notEqual, less, lessOrEqual, greater, greaterOrEqual

    /// The same comparison with its sides exchanged.
    var mirrored: Comparison {
        switch self {
        case .less: .greater
        case .lessOrEqual: .greaterOrEqual
        case .greater: .less
        case .greaterOrEqual: .lessOrEqual
        case .equal, .notEqual: self
        }
    }
}

/// Never NULL, unlike SQL: in Swift `nil == "a"` is false and `nil != "a"` is true, also
/// under a negation.
private func comparison(_ column: TranslatedColumn, _ comparison: Comparison, _ value: SQLiteValue) -> SQLitePredicate {
    let name = column.name
    if value == .null { return comparison == .notEqual ? .isNotNull(name) : .isNull(name) }
    switch comparison {
    case .equal: return column.isOptional ? .and([.isNotNull(name), .equals(name, value)]) : .equals(name, value)
    case .notEqual: return column.isOptional ? .or([.isNull(name), .notEquals(name, value)]) : .notEquals(name, value)
    case .less: return .lessThan(name, value)
    case .lessOrEqual: return .lessThanOrEqual(name, value)
    case .greater: return .greaterThan(name, value)
    case .greaterOrEqual: return .greaterThanOrEqual(name, value)
    }
}

private func compare(_ lhs: Any, _ written: Comparison, _ rhs: Any) throws(SQLiteError) -> Operand {
    let (path, value, operation): (AnyKeyPath, Any, Comparison)
    switch (try translate(lhs), try translate(rhs)) {
    case (.property(let property), .value(let constant)): (path, value, operation) = (property, constant, written)
    case (.value(let constant), .property(let property)): (path, value, operation) = (property, constant, written.mirrored)
    default: throw .invalidArgument("predicate: only comparisons between a property and a value are supported")
    }
    return .condition { resolve throws(SQLiteError) in
        let column = try resolve(path)
        return comparison(column, operation, try column.value(value))
    }
}

/// A node of a predicate that has a SQL form.
private protocol Translatable {
    func operand() throws(SQLiteError) -> Operand
}

private func translate(_ expression: Any) throws(SQLiteError) -> Operand {
    guard let node = expression as? any Translatable else {
        throw .invalidArgument("predicate: \(type(of: expression)) has no SQL form")
    }
    return try node.operand()
}

extension PredicateExpressions.Variable: Translatable {
    fileprivate func operand() -> Operand { .record }
}

extension PredicateExpressions.KeyPath: Translatable {
    fileprivate func operand() throws(SQLiteError) -> Operand {
        switch try translate(root) {
        case .record: return .property(keyPath)
        case .property(let outer):
            guard let path = outer.appending(path: keyPath) else { break }
            return .property(path)
        default: break
        }
        throw .invalidArgument("predicate: \(keyPath) is not a property of the record")
    }
}

extension PredicateExpressions.Value: Translatable {
    fileprivate func operand() -> Operand { .value(value) }
}

extension PredicateExpressions.NilLiteral: Translatable {
    fileprivate func operand() -> Operand { .value(Wrapped?.none as Any) }
}

extension PredicateExpressions.Equal: Translatable {
    fileprivate func operand() throws(SQLiteError) -> Operand { try compare(lhs, .equal, rhs) }
}

extension PredicateExpressions.NotEqual: Translatable {
    fileprivate func operand() throws(SQLiteError) -> Operand { try compare(lhs, .notEqual, rhs) }
}

extension PredicateExpressions.Comparison: Translatable {
    fileprivate func operand() throws(SQLiteError) -> Operand {
        switch op {
        case .lessThan: try compare(lhs, .less, rhs)
        case .lessThanOrEqual: try compare(lhs, .lessOrEqual, rhs)
        case .greaterThan: try compare(lhs, .greater, rhs)
        case .greaterThanOrEqual: try compare(lhs, .greaterOrEqual, rhs)
        @unknown default: throw .invalidArgument("predicate: unknown comparison")
        }
    }
}

extension PredicateExpressions.Conjunction: Translatable {
    fileprivate func operand() throws(SQLiteError) -> Operand {
        let (left, right) = (try translate(lhs), try translate(rhs))
        return .condition { resolve throws(SQLiteError) in
            .and([try left.condition(resolve), try right.condition(resolve)])
        }
    }
}

extension PredicateExpressions.Disjunction: Translatable {
    fileprivate func operand() throws(SQLiteError) -> Operand {
        let (left, right) = (try translate(lhs), try translate(rhs))
        return .condition { resolve throws(SQLiteError) in
            .or([try left.condition(resolve), try right.condition(resolve)])
        }
    }
}

extension PredicateExpressions.Negation: Translatable {
    fileprivate func operand() throws(SQLiteError) -> Operand {
        let inner = try translate(wrapped)
        return .condition { resolve throws(SQLiteError) in .not(try inner.condition(resolve)) }
    }
}

extension PredicateExpressions.SequenceContains: Translatable {
    fileprivate func operand() throws(SQLiteError) -> Operand {
        guard case .value(let list) = try translate(sequence), let list = list as? any Sequence,
            case .property(let path) = try translate(element)
        else { throw .invalidArgument("predicate: contains is supported for a list of values and a property") }
        return .condition { resolve throws(SQLiteError) in
            let column = try resolve(path)
            var values: [SQLiteValue] = []
            var containsNil = false
            for element in list as any Sequence {
                let value = try column.value(element)
                if value == .null { containsNil = true } else { values.append(value) }
            }
            guard column.isOptional else { return .isIn(column.name, values) }
            let found: SQLitePredicate = .and([.isNotNull(column.name), .isIn(column.name, values)])
            return containsNil ? .or([.isNull(column.name), found]) : found
        }
    }
}
