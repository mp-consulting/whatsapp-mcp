import Foundation

/// Protocol Buffers on the wire, read and written by field number.
///
/// WhatsApp's schemas run to thousands of fields, of which this client touches a few dozen, so there are no
/// generated types: a message is its fields by number (named where they are used), and whatever a reader does not
/// ask for is skipped.
public struct ProtoError: Error, CustomStringConvertible, Sendable {
    public var description: String
    init(_ description: String) { self.description = description }
}

/// One decoded message: every field in wire order.
public struct ProtoMessage: Sendable {
    public enum Value: Sendable {
        case varint(UInt64)
        case fixed64(UInt64)
        case fixed32(UInt32)
        case bytes(Data)
    }

    public private(set) var fields: [(number: Int, value: Value)] = []

    public init() {}

    public init(_ data: Data) throws {
        var reader = Reader(data)
        while !reader.atEnd {
            let key = try reader.varint()
            let number = Int(key >> 3)
            guard number > 0 else { throw ProtoError("field number 0") }
            switch key & 7 {
            case 0: fields.append((number, .varint(try reader.varint())))
            case 1: fields.append((number, .fixed64(try reader.fixed64())))
            case 2:
                let length = Int(try reader.varint())
                fields.append((number, .bytes(try reader.take(length))))
            case 5: fields.append((number, .fixed32(try reader.fixed32())))
            default: throw ProtoError("unsupported wire type \(key & 7) for field \(number)")
            }
        }
    }

    /// The last value of a field (protobuf's rule for a field that is not repeated).
    private func last(_ number: Int) -> Value? {
        fields.last(where: { $0.number == number })?.value
    }

    public func has(_ number: Int) -> Bool { fields.contains { $0.number == number } }

    public func uint(_ number: Int) -> UInt64? {
        switch last(number) {
        case .varint(let value): return value
        case .fixed64(let value): return value
        case .fixed32(let value): return UInt64(value)
        default: return nil
        }
    }

    public func int(_ number: Int) -> Int? { uint(number).map { Int(truncatingIfNeeded: $0) } }

    public func bool(_ number: Int) -> Bool? { uint(number).map { $0 != 0 } }

    /// A `double` field (64 bits on the wire).
    public func double(_ number: Int) -> Double? {
        if case .fixed64(let bits) = fields.last(where: { $0.number == number })?.value { return Double(bitPattern: bits) }
        return nil
    }

    public func bytes(_ number: Int) -> Data? {
        if case .bytes(let data) = last(number) { return data }
        return nil
    }

    public func string(_ number: Int) -> String? { bytes(number).map { String(decoding: $0, as: UTF8.self) } }

    public func message(_ number: Int) -> ProtoMessage? { bytes(number).flatMap { try? ProtoMessage($0) } }

    public func allBytes(_ number: Int) -> [Data] {
        fields.compactMap { field in
            if field.number == number, case .bytes(let data) = field.value { return data }
            return nil
        }
    }

    public func messages(_ number: Int) -> [ProtoMessage] { allBytes(number).compactMap { try? ProtoMessage($0) } }

    public func strings(_ number: Int) -> [String] { allBytes(number).map { String(decoding: $0, as: UTF8.self) } }

    /// A repeated integer field, packed or not.
    public func uints(_ number: Int) -> [UInt64] {
        var out: [UInt64] = []
        for field in fields where field.number == number {
            switch field.value {
            case .varint(let value): out.append(value)
            case .fixed64(let value): out.append(value)
            case .fixed32(let value): out.append(UInt64(value))
            case .bytes(let data):
                var reader = Reader(data)
                while !reader.atEnd, let value = try? reader.varint() { out.append(value) }
            }
        }
        return out
    }

    struct Reader {
        let data: Data
        var index: Data.Index

        init(_ data: Data) {
            self.data = data
            index = data.startIndex
        }

        var atEnd: Bool { index >= data.endIndex }

        mutating func varint() throws -> UInt64 {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while true {
                guard index < data.endIndex else { throw ProtoError("truncated varint") }
                let byte = data[index]
                index += 1
                if shift < 64 { result |= UInt64(byte & 0x7F) << shift }
                if byte & 0x80 == 0 { return result }
                shift += 7
                guard shift < 70 else { throw ProtoError("varint too long") }
            }
        }

        mutating func take(_ count: Int) throws -> Data {
            guard count >= 0, data.endIndex - index >= count else { throw ProtoError("truncated field") }
            defer { index += count }
            return data.subdata(in: index..<index + count)
        }

        mutating func fixed32() throws -> UInt32 {
            let bytes = try take(4)
            return bytes.enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
        }

        mutating func fixed64() throws -> UInt64 {
            let bytes = try take(8)
            return bytes.enumerated().reduce(0) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        }
    }
}

/// Builds a message field by field. Nil values write nothing, like an unset optional field.
public struct ProtoWriter: Sendable {
    public private(set) var data = Data()

    public init() {}

    public init(_ build: (inout ProtoWriter) -> Void) { build(&self) }

    private mutating func rawVarint(_ value: UInt64) {
        var value = value
        while value >= 0x80 {
            data.append(UInt8(value & 0x7F) | 0x80)
            value >>= 7
        }
        data.append(UInt8(value))
    }

    private mutating func key(_ number: Int, _ wireType: UInt64) { rawVarint(UInt64(number) << 3 | wireType) }

    public mutating func uint(_ number: Int, _ value: UInt64?) {
        guard let value else { return }
        key(number, 0)
        rawVarint(value)
    }

    public mutating func uint(_ number: Int, _ value: UInt32?) { uint(number, value.map(UInt64.init)) }

    public mutating func int(_ number: Int, _ value: Int?) {
        uint(number, value.map { UInt64(bitPattern: Int64($0)) })
    }

    public mutating func bool(_ number: Int, _ value: Bool?) { uint(number, value.map { $0 ? UInt64(1) : 0 }) }

    public mutating func bytes(_ number: Int, _ value: Data?) {
        guard let value else { return }
        key(number, 2)
        rawVarint(UInt64(value.count))
        data.append(value)
    }

    public mutating func string(_ number: Int, _ value: String?) { bytes(number, value.map { Data($0.utf8) }) }

    public mutating func message(_ number: Int, _ value: ProtoWriter?) { bytes(number, value?.data) }

    public mutating func message(_ number: Int, _ build: (inout ProtoWriter) -> Void) {
        bytes(number, ProtoWriter(build).data)
    }

    public mutating func fixed32(_ number: Int, _ value: UInt32?) {
        guard let value else { return }
        key(number, 5)
        for shift in stride(from: 0, to: 32, by: 8) { data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) }
    }

    public mutating func fixed64(_ number: Int, _ value: UInt64?) {
        guard let value else { return }
        key(number, 1)
        for shift in stride(from: 0, to: 64, by: 8) { data.append(UInt8(truncatingIfNeeded: value >> UInt64(shift))) }
    }

    public mutating func double(_ number: Int, _ value: Double?) { fixed64(number, value.map(\.bitPattern)) }

    /// Fields already on the wire (an unknown message passed through, or one built elsewhere).
    public mutating func raw(_ encoded: Data) { data.append(encoded) }
}
