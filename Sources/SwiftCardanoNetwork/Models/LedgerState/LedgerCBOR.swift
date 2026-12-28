import Foundation
import SwiftCardanoCore

/// Readers shared by the ledger state models.
///
/// The values come from a node's answer, so nothing here may trap: a value that
/// does not have the expected form throws `LedgerStateDecodingError`.
enum LedgerCBOR {

    static func uint(_ primitive: Primitive, _ what: @autoclosure () -> String) throws -> UInt64 {
        switch primitive {
        case .uint(let value): return value
        case .int(let value) where value >= 0: return UInt64(value)
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "\(what()): expected an unsigned integer, got \(primitive)")
        }
    }

    static func int64(_ primitive: Primitive, _ what: @autoclosure () -> String) throws -> Int64 {
        switch primitive {
        case .int(let value): return value
        case .uint(let value):
            guard let narrowed = Int64(exactly: value) else {
                throw LedgerStateDecodingError.unexpectedFormat(
                    "\(what()): \(value) does not fit a signed 64-bit integer")
            }
            return narrowed
        default:
            throw LedgerStateDecodingError.unexpectedFormat(
                "\(what()): expected an integer, got \(primitive)")
        }
    }

    // MARK: - Rationals

    /// The two parts of a rational: tag 30, or the bare `[numerator, denominator]`.
    private static func rationalParts(
        _ primitive: Primitive, _ what: String
    ) throws -> (Primitive, Primitive) {
        let parts: [Primitive]?
        switch primitive {
        case .unitInterval(let interval):
            parts = [.uint(interval.numerator), .uint(interval.denominator)]
        case .cborTag(let tag) where tag.tag == 30:
            parts = tag.value.arrayElements
        default:
            parts = primitive.arrayElements
        }
        guard let parts, parts.count == 2 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "\(what): expected a rational, got \(primitive)")
        }
        return (parts[0], parts[1])
    }

    /// A rational. `Fraction` traps on a zero denominator, so it is refused here.
    static func fraction(_ primitive: Primitive, _ what: String) throws -> Fraction {
        let parts = try rationalParts(primitive, what)
        let numerator = try int64(parts.0, "\(what) numerator")
        let denominator = try int64(parts.1, "\(what) denominator")
        guard denominator > 0 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "\(what): the denominator must be above zero, got \(denominator)")
        }
        return Fraction(numerator: numerator, denominator: denominator)
    }

    /// A rational of two unsigned integers. `UnitInterval` traps on a zero
    /// denominator, so it is refused here.
    static func unitInterval(_ primitive: Primitive, _ what: String) throws -> UnitInterval {
        let parts = try rationalParts(primitive, what)
        let numerator = try uint(parts.0, "\(what) numerator")
        let denominator = try uint(parts.1, "\(what) denominator")
        guard denominator > 0 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "\(what): the denominator must be above zero")
        }
        return UnitInterval(numerator: numerator, denominator: denominator)
    }

    // MARK: - Containers

    /// The elements of a sequence or a set.
    ///
    /// The ledger writes more than 23 elements with an indefinite length, and a
    /// set inside tag 258, so every combination has to be read.
    static func elements(_ primitive: Primitive, _ what: @autoclosure () -> String) throws -> [Primitive] {
        switch primitive {
        case .list(let list), .frozenList(let list): return list
        case .indefiniteList(let list), .indefiniteFrozenList(let list): return list.getAll()
        case .frozenSet(let set): return Array(set)
        case .cborTag(let tag) where tag.tag == 258:
            if let list = tag.value.arrayElements { return list }
        default: break
        }
        throw LedgerStateDecodingError.unexpectedFormat(
            "\(what()): expected a list or a set, got \(primitive)")
    }

    /// The entries of a map, or `nil` when the value is not a map.
    static func pairsIfMap(_ primitive: Primitive) -> [(Primitive, Primitive)]? {
        switch primitive {
        case .dict(let map), .frozenDict(let map): return map.map { ($0.key, $0.value) }
        case .orderedDict(let map), .indefiniteDictionary(let map):
            return map.map { ($0.key, $0.value) }
        default: return nil
        }
    }

    static func pairs(
        _ primitive: Primitive, _ what: @autoclosure () -> String
    ) throws -> [(Primitive, Primitive)] {
        guard let pairs = pairsIfMap(primitive) else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "\(what()): expected a map, got \(primitive)")
        }
        return pairs
    }

    /// The ledger's `StrictMaybe`: `[]` is nothing and `[value]` is a value.
    /// `null` is read as nothing too.
    static func strictMaybe(
        _ primitive: Primitive, _ what: @autoclosure () -> String
    ) throws -> Primitive? {
        if case .null = primitive { return nil }
        guard let items = primitive.arrayElements, items.count <= 1 else {
            throw LedgerStateDecodingError.unexpectedFormat(
                "\(what()): expected [] or [value], got \(primitive)")
        }
        return items.first
    }

    /// A dictionary to encode. Two entries of a model can have the same key,
    /// because a pool may be read from bytes or from its bech32 text, and
    /// `Dictionary(uniqueKeysWithValues:)` traps on that.
    static func dictionary(_ pairs: [(Primitive, Primitive)]) throws -> [Primitive: Primitive] {
        try Dictionary(pairs) { _, _ in
            throw LedgerStateDecodingError.unexpectedFormat("A map to encode repeats a key")
        }
    }
}
