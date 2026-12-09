import CryptoKit
import Foundation

/// A Curve25519 key pair as Signal and WhatsApp use it: one key both for Diffie-Hellman (X25519) and, through
/// XEdDSA, for signatures.
public struct KeyPair: Sendable, Codable, Equatable {
    public let privateKey: Data
    public let publicKey: Data

    public init() {
        var scalar = Random.bytes(32)
        scalar[0] &= 248
        scalar[31] &= 127
        scalar[31] |= 64
        try! self.init(privateKey: scalar)
    }

    public init(privateKey: Data) throws {
        guard privateKey.count == 32 else { throw CryptoError("a Curve25519 private key is 32 bytes") }
        self.privateKey = Data(privateKey)
        publicKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey).publicKey.rawRepresentation
    }

    /// X25519 with someone's 32-byte public key.
    public func sharedSecret(with publicKey: Data) throws -> Data {
        try Curve.sharedSecret(privateKey: privateKey, publicKey: publicKey)
    }

    public func sign(_ message: Data) -> Data { XEdDSA.sign(privateKey: privateKey, message: message) }

    /// This key signing another's public key in Signal's serialized form (type byte 5, then the key).
    public func sign(publicKeyOf other: KeyPair) -> Data { sign(Curve.typed(other.publicKey)) }
}

public enum Curve {
    /// Signal's "DJB" key type byte, in front of every serialized public key.
    public static let keyType: UInt8 = 5

    public static func typed(_ publicKey: Data) -> Data { Data([keyType]) + publicKey }

    /// A public key with or without its type byte, as 32 bytes.
    public static func untyped(_ key: Data) throws -> Data {
        if key.count == 33, key.first == keyType { return Data(key.dropFirst()) }
        guard key.count == 32 else { throw CryptoError("a public key is 32 bytes (or 33 with its type)") }
        return Data(key)
    }

    public static func sharedSecret(privateKey: Data, publicKey: Data) throws -> Data {
        let key = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privateKey)
        let secret = try key.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey))
        return secret.withUnsafeBytes { Data($0) }
    }

    public static func verify(publicKey: Data, message: Data, signature: Data) -> Bool {
        XEdDSA.verify(publicKey: publicKey, message: message, signature: signature)
    }
}

/// Signal's signature scheme on Curve25519 keys: the Montgomery key is used as an Ed25519 key, and the sign of its
/// Edwards x coordinate travels in the signature's top bit.
enum XEdDSA {
    static func sign(privateKey: Data, message: Data, random: Data = Random.bytes(64)) -> Data {
        let a = Scalar(littleEndian: privateKey)
        let publicKey = EdwardsPoint.base.multiplied(by: a).encoded()
        let diversifier = Data([0xFE] + [UInt8](repeating: 0xFF, count: 31))
        let r = Scalar.reduce(wide: Hash.sha512(diversifier + privateKey + message + random))
        let encodedR = EdwardsPoint.base.multiplied(by: r).encoded()
        let h = Scalar.reduce(wide: Hash.sha512(encodedR + publicKey + message))
        var signature = encodedR + Scalar.multiplyAdd(h, a, r).bytes
        signature[63] |= publicKey[31] & 0x80
        return signature
    }

    static func verify(publicKey: Data, message: Data, signature: Data) -> Bool {
        guard publicKey.count == 32, signature.count == 64 else { return false }
        var u = [UInt8](publicKey)
        u[31] &= 0x7F
        // The Edwards y of a Montgomery u: (u - 1) / (u + 1).
        let x = FieldElement(littleEndian: u)
        let y = (x - .one) * (x + .one).inverted()
        var edwards = y.bytes
        var signature = Data(signature)
        edwards[31] |= signature[63] & 0x80
        signature[63] &= 0x7F
        guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: Data(edwards)) else { return false }
        return key.isValidSignature(signature, for: message)
    }
}

/// An integer modulo 2^255 - 19, as four 64-bit limbs (least significant first), kept below 2^256.
struct FieldElement: Equatable {
    var limbs: [UInt64]

    static let zero = FieldElement(limbs: [0, 0, 0, 0])
    static let one = FieldElement(limbs: [1, 0, 0, 0])
    static let prime: [UInt64] = [0xFFFF_FFFF_FFFF_FFED, 0xFFFF_FFFF_FFFF_FFFF, 0xFFFF_FFFF_FFFF_FFFF, 0x7FFF_FFFF_FFFF_FFFF]

    init(limbs: [UInt64]) { self.limbs = limbs }

    init(littleEndian bytes: [UInt8]) {
        limbs = littleEndianLimbs(bytes, count: 4)
    }

    /// The canonical 32 bytes, little-endian.
    var bytes: [UInt8] {
        var value = limbs
        // Below 2^256 = 2p + 38: at most two subtractions.
        for _ in 0..<2 where !Self.less(value, Self.prime) { value = Self.subtract(value, Self.prime).0 }
        return value.flatMap { limb in (0..<8).map { UInt8(truncatingIfNeeded: limb >> UInt64($0 * 8)) } }
    }

    var isOdd: Bool { bytes[0] & 1 == 1 }

    static func less(_ a: [UInt64], _ b: [UInt64]) -> Bool {
        for index in (0..<a.count).reversed() where a[index] != b[index] { return a[index] < b[index] }
        return false
    }

    static func add(_ a: [UInt64], _ b: [UInt64]) -> ([UInt64], Bool) {
        var out = [UInt64](repeating: 0, count: a.count)
        var carry = false
        for index in 0..<a.count {
            let (sum, first) = a[index].addingReportingOverflow(b[index])
            let (total, second) = sum.addingReportingOverflow(carry ? 1 : 0)
            out[index] = total
            carry = first || second
        }
        return (out, carry)
    }

    static func subtract(_ a: [UInt64], _ b: [UInt64]) -> ([UInt64], Bool) {
        var out = [UInt64](repeating: 0, count: a.count)
        var borrow = false
        for index in 0..<a.count {
            let (difference, first) = a[index].subtractingReportingOverflow(b[index])
            let (total, second) = difference.subtractingReportingOverflow(borrow ? 1 : 0)
            out[index] = total
            borrow = first || second
        }
        return (out, borrow)
    }

    static func + (a: FieldElement, b: FieldElement) -> FieldElement {
        var (sum, carry) = add(a.limbs, b.limbs)
        // 2^256 is 38 modulo p.
        while carry { (sum, carry) = add(sum, [38, 0, 0, 0]) }
        return FieldElement(limbs: sum)
    }

    static func - (a: FieldElement, b: FieldElement) -> FieldElement {
        var (difference, borrow) = subtract(a.limbs, b.limbs)
        while borrow { (difference, borrow) = subtract(difference, [38, 0, 0, 0]) }
        return FieldElement(limbs: difference)
    }

    static func * (a: FieldElement, b: FieldElement) -> FieldElement {
        let wide = multiplyWide(a.limbs, b.limbs)
        // low + 38 * high
        var out = [UInt64](repeating: 0, count: 5)
        var carry: UInt64 = 0
        for index in 0..<4 {
            let (high, low) = wide[index + 4].multipliedFullWidth(by: 38)
            let (sum, first) = low.addingReportingOverflow(wide[index])
            let (total, second) = sum.addingReportingOverflow(carry)
            out[index] = total
            carry = high + (first ? 1 : 0) + (second ? 1 : 0)
        }
        out[4] = carry
        var result = Array(out[0..<4])
        var overflow = out[4]
        while overflow != 0 {
            let (high, low) = overflow.multipliedFullWidth(by: 38)
            let (sum, carried) = add(result, [low, high, 0, 0])
            result = sum
            overflow = carried ? 1 : 0
        }
        return FieldElement(limbs: result)
    }

    /// The full product of two 4-limb numbers, as 8 limbs.
    static func multiplyWide(_ a: [UInt64], _ b: [UInt64]) -> [UInt64] {
        var out = [UInt64](repeating: 0, count: 8)
        for i in 0..<4 {
            var carry: UInt64 = 0
            for j in 0..<4 {
                let (high, low) = a[i].multipliedFullWidth(by: b[j])
                let (sum, first) = out[i + j].addingReportingOverflow(low)
                let (total, second) = sum.addingReportingOverflow(carry)
                out[i + j] = total
                carry = high + (first ? 1 : 0) + (second ? 1 : 0)
            }
            out[i + 4] = carry
        }
        return out
    }

    /// The multiplicative inverse: this to the power p - 2.
    func inverted() -> FieldElement {
        var exponent = Self.prime
        exponent[0] -= 2
        var result = FieldElement.one
        for bit in (0..<255).reversed() {
            result = result * result
            if exponent[bit / 64] >> UInt64(bit % 64) & 1 == 1 { result = result * self }
        }
        return result
    }
}

/// An integer modulo the order of the Ed25519 base point.
struct Scalar {
    var limbs: [UInt64]

    static let order: [UInt64] = [0x5812_631A_5CF5_D3ED, 0x14DE_F9DE_A2F7_9CD6, 0, 0x1000_0000_0000_0000]

    init(limbs: [UInt64]) { self.limbs = limbs }

    /// 32 bytes as they are (a clamped private key is used unreduced, as libsignal does).
    init(littleEndian data: Data) {
        let bytes = [UInt8](data)
        limbs = littleEndianLimbs(bytes, count: 4)
    }

    var bytes: Data {
        Data(limbs.flatMap { limb in (0..<8).map { UInt8(truncatingIfNeeded: limb >> UInt64($0 * 8)) } })
    }

    func bit(_ index: Int) -> Bool { limbs[index / 64] >> UInt64(index % 64) & 1 == 1 }

    /// Little-endian limbs of any width, reduced modulo the order.
    static func reduce(_ wide: [UInt64]) -> Scalar {
        var remainder: [UInt64] = [0, 0, 0, 0]
        for bit in (0..<wide.count * 64).reversed() {
            // remainder = remainder * 2 + bit; it stays below 2 * order < 2^254.
            var carry = wide[bit / 64] >> UInt64(bit % 64) & 1
            for index in 0..<4 {
                let next = remainder[index] >> 63
                remainder[index] = remainder[index] << 1 | carry
                carry = next
            }
            if !FieldElement.less(remainder, order) { remainder = FieldElement.subtract(remainder, order).0 }
        }
        return Scalar(limbs: remainder)
    }

    /// A 64-byte hash, little-endian, reduced.
    static func reduce(wide data: Data) -> Scalar {
        let bytes = [UInt8](data)
        return reduce(littleEndianLimbs(bytes, count: 8))
    }

    /// a * b + c modulo the order.
    static func multiplyAdd(_ a: Scalar, _ b: Scalar, _ c: Scalar) -> Scalar {
        let product = FieldElement.multiplyWide(a.limbs, b.limbs)
        let (sum, carry) = FieldElement.add(product, c.limbs + [0, 0, 0, 0])
        return reduce(sum + [carry ? 1 : 0])
    }
}

/// A point of the twisted Edwards curve -x² + y² = 1 + d·x²·y², in extended coordinates.
struct EdwardsPoint {
    var x: FieldElement
    var y: FieldElement
    var z: FieldElement
    var t: FieldElement

    static let d = FieldElement(limbs: [0x75EB_4DCA_1359_78A3, 0x0070_0A4D_4141_D8AB, 0x8CC7_4079_7779_E898, 0x5203_6CEE_2B6F_FE73])
    static let twoD = d + d
    static let identity = EdwardsPoint(x: .zero, y: .one, z: .one, t: .zero)
    static let base: EdwardsPoint = {
        let x = FieldElement(limbs: [0xC956_2D60_8F25_D51A, 0x692C_C760_9525_A7B2, 0xC0A4_E231_FDD6_DC5C, 0x2169_36D3_CD6E_53FE])
        let y = FieldElement(limbs: [0x6666_6666_6666_6658, 0x6666_6666_6666_6666, 0x6666_6666_6666_6666, 0x6666_6666_6666_6666])
        return EdwardsPoint(x: x, y: y, z: .one, t: x * y)
    }()

    /// The complete addition law for a = -1: also right when both points are the same.
    static func + (p: EdwardsPoint, q: EdwardsPoint) -> EdwardsPoint {
        let a = (p.y - p.x) * (q.y - q.x)
        let b = (p.y + p.x) * (q.y + q.x)
        let c = p.t * twoD * q.t
        let zz = p.z * q.z
        let d = zz + zz
        let e = b - a
        let f = d - c
        let g = d + c
        let h = b + a
        return EdwardsPoint(x: e * f, y: g * h, z: f * g, t: e * h)
    }

    func multiplied(by scalar: Scalar) -> EdwardsPoint {
        var result = EdwardsPoint.identity
        for bit in (0..<256).reversed() {
            result = result + result
            if scalar.bit(bit) { result = result + self }
        }
        return result
    }

    /// Ed25519's 32 bytes: y, with the parity of x in the top bit.
    func encoded() -> Data {
        let inverse = z.inverted()
        var bytes = (y * inverse).bytes
        if (x * inverse).isOdd { bytes[31] |= 0x80 }
        return Data(bytes)
    }
}

/// `count` 64-bit limbs read from little-endian bytes. Written as loops: the nested closures it replaces took the
/// type checker longer than CI's limit.
private func littleEndianLimbs(_ bytes: [UInt8], count: Int) -> [UInt64] {
    var limbs = [UInt64](repeating: 0, count: count)
    for limb in 0..<count {
        var value: UInt64 = 0
        for index in 0..<8 {
            let byte: UInt64 = UInt64(bytes[limb * 8 + index])
            value |= byte << UInt64(index * 8)
        }
        limbs[limb] = value
    }
    return limbs
}
