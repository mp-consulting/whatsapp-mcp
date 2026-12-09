import Foundation

/// The handshake state of `Noise_XX_25519_AESGCM_SHA256`, as WhatsApp runs it.
struct NoiseHandshake {
    static let pattern = Data("Noise_XX_25519_AESGCM_SHA256\0\0\0\0".utf8)

    private(set) var hash: Data
    private var salt: Data
    private var key: Data
    private var counter: UInt32 = 0

    init(header: Data = FrameSocket.header) {
        // The pattern name is exactly 32 bytes, so it is the initial hash as it is.
        hash = NoiseHandshake.pattern.count == 32 ? NoiseHandshake.pattern : Hash.sha256(NoiseHandshake.pattern)
        salt = hash
        key = hash
        authenticate(header)
    }

    mutating func authenticate(_ data: Data) { hash = Hash.sha256(hash + data) }

    mutating func encrypt(_ plaintext: Data) throws -> Data {
        let sealed = try AESGCM.seal(plaintext, key: key, nonce: AESGCM.nonce(counter: counter), additional: hash)
        counter += 1
        authenticate(sealed)
        return sealed
    }

    mutating func decrypt(_ sealed: Data) throws -> Data {
        let plaintext = try AESGCM.open(sealed, key: key, nonce: AESGCM.nonce(counter: counter), additional: hash)
        counter += 1
        authenticate(sealed)
        return plaintext
    }

    mutating func mixSharedSecret(privateKey: Data, publicKey: Data) throws {
        mix(try Curve.sharedSecret(privateKey: privateKey, publicKey: publicKey))
    }

    mutating func mix(_ data: Data) {
        counter = 0
        let (write, read) = expand(data)
        salt = write
        key = read
    }

    private func expand(_ data: Data) -> (Data, Data) {
        let output = Hash.hkdf(data, salt: salt, length: 64)
        return (output.prefix(32), Data(output.suffix(32)))
    }

    /// The transport keys once the handshake is done: (ours for writing, ours for reading).
    func finish() -> (write: Data, read: Data) { expand(Data()) }
}

/// The encrypted transport after the handshake: AES-GCM frames with a counter nonce in each direction.
final class NoiseSocket: @unchecked Sendable {
    let socket: FrameSocket
    private let writeKey: Data
    private let readKey: Data
    private let lock = NSLock()
    private var writeCounter: UInt32 = 0
    private var readCounter: UInt32 = 0
    private let sendQueue = SendQueue()

    init(socket: FrameSocket, writeKey: Data, readKey: Data) {
        self.socket = socket
        self.writeKey = writeKey
        self.readKey = readKey
    }

    /// Frames go out in the order their counters were taken.
    func send(_ plaintext: Data) async throws {
        try await sendQueue.run { [self] in
            let counter = lock.withLock {
                defer { writeCounter += 1 }
                return writeCounter
            }
            try await socket.send(try AESGCM.seal(plaintext, key: writeKey, nonce: AESGCM.nonce(counter: counter)))
        }
    }

    /// Must be called for every frame, in order.
    func open(_ frame: Data) throws -> Data {
        let counter = lock.withLock {
            defer { readCounter += 1 }
            return readCounter
        }
        return try AESGCM.open(frame, key: readKey, nonce: AESGCM.nonce(counter: counter))
    }

    func close() { socket.close() }
}

/// Runs one piece of async work at a time, in arrival order.
actor SendQueue {
    private var tail: Task<Void, Never>?

    func run(_ work: @escaping @Sendable () async throws -> Void) async throws {
        let previous = tail
        let task = Task {
            await previous?.value
            try await work()
        }
        tail = Task { _ = try? await task.value }
        try await task.value
    }
}
