import CommonCrypto
import CryptoKit
import Foundation
import zlib

public struct CryptoError: Error, CustomStringConvertible, Sendable {
    public var description: String
    init(_ description: String) { self.description = description }
}

enum Random {
    static func bytes(_ count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
}

enum Hash {
    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
    static func sha512(_ data: Data) -> Data { Data(SHA512.hash(data: data)) }
    static func md5(_ data: Data) -> Data { Data(Insecure.MD5.hash(data: data)) }

    static func hmacSHA256(key: Data, _ parts: Data...) -> Data {
        var hmac = HMAC<SHA256>(key: SymmetricKey(data: key))
        for part in parts { hmac.update(data: part) }
        return Data(hmac.finalize())
    }

    static func hmacSHA512(key: Data, _ parts: Data...) -> Data {
        var hmac = HMAC<SHA512>(key: SymmetricKey(data: key))
        for part in parts { hmac.update(data: part) }
        return Data(hmac.finalize())
    }

    /// HKDF-SHA256 (extract and expand).
    static func hkdf(_ input: Data, salt: Data? = nil, info: Data = Data(), length: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: input), salt: salt ?? Data(), info: info, outputByteCount: length)
        return key.withUnsafeBytes { Data($0) }
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

enum AESGCM {
    /// Ciphertext followed by the 16-byte tag, as WhatsApp sends it.
    static func seal(_ plaintext: Data, key: Data, nonce: Data, additional: Data = Data()) throws -> Data {
        let box = try AES.GCM.seal(
            plaintext, using: SymmetricKey(data: key), nonce: try AES.GCM.Nonce(data: nonce), authenticating: additional)
        return box.ciphertext + box.tag
    }

    static func open(_ sealed: Data, key: Data, nonce: Data, additional: Data = Data()) throws -> Data {
        guard sealed.count >= 16 else { throw CryptoError("ciphertext shorter than its tag") }
        let box = try AES.GCM.SealedBox(
            nonce: try AES.GCM.Nonce(data: nonce), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
        return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: additional)
    }

    /// The 12-byte nonce of a counter: eight zero bytes, then the counter big-endian.
    static func nonce(counter: UInt32) -> Data {
        var nonce = Data(count: 8)
        for shift in [24, 16, 8, 0] { nonce.append(UInt8(truncatingIfNeeded: counter >> UInt32(shift))) }
        return nonce
    }
}

enum AESCBC {
    static func encrypt(_ plaintext: Data, key: Data, iv: Data) throws -> Data {
        try crypt(plaintext, key: key, iv: iv, operation: CCOperation(kCCEncrypt), padding: true)
    }

    static func decrypt(_ ciphertext: Data, key: Data, iv: Data) throws -> Data {
        try crypt(ciphertext, key: key, iv: iv, operation: CCOperation(kCCDecrypt), padding: true)
    }

    private static func crypt(_ input: Data, key: Data, iv: Data, operation: CCOperation, padding: Bool) throws -> Data {
        guard iv.count == kCCBlockSizeAES128, [16, 24, 32].contains(key.count) else { throw CryptoError("bad AES key or IV size") }
        var output = Data(count: input.count + kCCBlockSizeAES128)
        var moved = 0
        let capacity = output.count
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { data in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            operation, CCAlgorithm(kCCAlgorithmAES), padding ? CCOptions(kCCOptionPKCS7Padding) : 0,
                            keyBytes.baseAddress, key.count, ivBytes.baseAddress, data.baseAddress, input.count,
                            out.baseAddress, capacity, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw CryptoError("AES-CBC failed (\(status))") }
        return output.prefix(moved)
    }
}

enum AESCTR {
    /// AES-256-CTR with a 16-byte big-endian counter block (app state and pairing codes).
    static func crypt(_ input: Data, key: Data, iv: Data) throws -> Data {
        var cryptor: CCCryptorRef?
        let created = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES), CCPadding(ccNoPadding),
                    ivBytes.baseAddress, keyBytes.baseAddress, key.count, nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
            }
        }
        guard created == kCCSuccess, let cryptor else { throw CryptoError("AES-CTR setup failed (\(created))") }
        defer { CCCryptorRelease(cryptor) }
        var output = Data(count: input.count)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            input.withUnsafeBytes { data in CCCryptorUpdate(cryptor, data.baseAddress, input.count, out.baseAddress, input.count, &moved) }
        }
        guard status == kCCSuccess else { throw CryptoError("AES-CTR failed (\(status))") }
        return output.prefix(moved)
    }
}

enum Zlib {
    /// Inflates zlib or gzip data.
    static func inflate(_ data: Data) throws -> Data {
        var stream = z_stream()
        // 15 window bits, +32: detect a zlib or a gzip header.
        guard inflateInit2_(&stream, 15 + 32, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw CryptoError("zlib could not start")
        }
        defer { inflateEnd(&stream) }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let status: Int32 = data.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Int32 in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(input.count)
            while true {
                let result: Int32 = chunk.withUnsafeMutableBufferPointer { buffer in
                    stream.next_out = buffer.baseAddress
                    stream.avail_out = uInt(buffer.count)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                output.append(contentsOf: chunk[0..<chunk.count - Int(stream.avail_out)])
                if result == Z_STREAM_END { return Z_OK }
                if result != Z_OK { return result }
                if stream.avail_in == 0 && stream.avail_out != 0 { return Z_BUF_ERROR }
            }
        }
        guard status == Z_OK else { throw CryptoError("zlib inflate failed (\(status))") }
        return output
    }

    static func deflate(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard deflateInit_(&stream, Z_DEFAULT_COMPRESSION, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw CryptoError("zlib could not start")
        }
        defer { deflateEnd(&stream) }
        var output = Data(count: Int(deflateBound(&stream, uLong(data.count))))
        let capacity = output.count
        let status: Int32 = data.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Int32 in
            output.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) -> Int32 in
                stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = out.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = uInt(capacity)
                return zlib.deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { throw CryptoError("zlib deflate failed (\(status))") }
        return output.prefix(Int(stream.total_out))
    }
}

extension Data {
    init?(hex: String) {
        let characters = Array(hex.utf8)
        guard characters.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(characters.count / 2)
        func nibble(_ character: UInt8) -> UInt8? {
            switch character {
            case 48...57: return character - 48
            case 65...70: return character - 55
            case 97...102: return character - 87
            default: return nil
            }
        }
        for index in stride(from: 0, to: characters.count, by: 2) {
            guard let high = nibble(characters[index]), let low = nibble(characters[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
        }
        self.init(bytes)
    }

    var hex: String { map { String(format: "%02X", $0) }.joined() }

    static func bigEndian(_ value: UInt32, bytes count: Int = 4) -> Data {
        Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> UInt32($0 * 8)) })
    }
}
