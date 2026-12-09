import Foundation

extension WAClient {
    /// The key WhatsApp signs its Noise certificates with.
    static let certificateKey = Data([
        0x14, 0x23, 0x75, 0x57, 0x4D, 0x0A, 0x58, 0x71, 0x66, 0xAA, 0xE7, 0x1E, 0xBE, 0x51, 0x64, 0x37,
        0xC4, 0xA2, 0x8B, 0x73, 0xE3, 0x69, 0x5C, 0x6C, 0xE1, 0xF7, 0xF9, 0x54, 0x5D, 0xA8, 0xEE, 0x6B,
    ])

    /// Runs the Noise XX handshake on a fresh socket; `frames` must not have been read from yet.
    static func handshake(
        socket: FrameSocket, frames: inout AsyncStream<Data>.Iterator, device: Device, identity: ClientIdentity
    ) async throws -> NoiseSocket {
        let ephemeral = KeyPair()
        var noise = NoiseHandshake()
        noise.authenticate(ephemeral.publicKey)
        // HandshakeMessage { clientHello (2) { ephemeral (1) } }
        try await socket.send(ProtoWriter { $0.message(2) { $0.bytes(1, ephemeral.publicKey) } }.data)

        guard let response = await frames.next() else { throw SocketError("the connection closed during the handshake") }
        guard let hello = try ProtoMessage(response).message(3), let serverEphemeral = hello.bytes(1), serverEphemeral.count == 32,
            let staticCiphertext = hello.bytes(2), let certificateCiphertext = hello.bytes(3)
        else { throw SocketError("the server's handshake reply is incomplete") }

        noise.authenticate(serverEphemeral)
        try noise.mixSharedSecret(privateKey: ephemeral.privateKey, publicKey: serverEphemeral)
        let serverStatic = try noise.decrypt(staticCiphertext)
        guard serverStatic.count == 32 else { throw SocketError("unexpected server static key length") }
        try noise.mixSharedSecret(privateKey: ephemeral.privateKey, publicKey: serverStatic)
        try verifyCertificate(try noise.decrypt(certificateCiphertext), serverStatic: serverStatic)

        let encryptedKey = try noise.encrypt(device.noiseKey.publicKey)
        try noise.mixSharedSecret(privateKey: device.noiseKey.privateKey, publicKey: serverEphemeral)
        let encryptedPayload = try noise.encrypt(identity.payload(for: device))
        // HandshakeMessage { clientFinish (4) { static (1), payload (2) } }
        try await socket.send(ProtoWriter { $0.message(4) { $0.bytes(1, encryptedKey); $0.bytes(2, encryptedPayload) } }.data)

        let keys = noise.finish()
        return NoiseSocket(socket: socket, writeKey: keys.write, readKey: keys.read)
    }

    /// Checks the certificate chain: WhatsApp's key signs the intermediate, which signs the leaf, which names the
    /// server's static key.
    static func verifyCertificate(_ data: Data, serverStatic: Data, now: Date = Date()) throws {
        let chain = try ProtoMessage(data)
        guard let leaf = chain.message(1), let intermediate = chain.message(2),
            let leafDetails = leaf.bytes(1), let leafSignature = leaf.bytes(2),
            let intermediateDetails = intermediate.bytes(1), let intermediateSignature = intermediate.bytes(2)
        else { throw SocketError("the server's certificate is incomplete") }
        guard Curve.verify(publicKey: certificateKey, message: intermediateDetails, signature: intermediateSignature) else {
            throw SocketError("the intermediate certificate is not signed by WhatsApp")
        }
        let intermediateFields = try ProtoMessage(intermediateDetails)
        guard (intermediateFields.uint(2) ?? 0) == 0, let intermediateKey = intermediateFields.bytes(3), intermediateKey.count == 32 else {
            throw SocketError("unexpected intermediate certificate")
        }
        guard Curve.verify(publicKey: intermediateKey, message: leafDetails, signature: leafSignature) else {
            throw SocketError("the server certificate is not signed by the intermediate")
        }
        let leafFields = try ProtoMessage(leafDetails)
        guard leafFields.uint(2) == intermediateFields.uint(1) else { throw SocketError("the server certificate names another issuer") }
        guard let key = leafFields.bytes(3), Hash.constantTimeEqual(key, serverStatic) else {
            throw SocketError("the server certificate is for another key")
        }
        let seconds = UInt64(now.timeIntervalSince1970)
        for (name, fields) in [("intermediate", intermediateFields), ("server", leafFields)] {
            if let notBefore = fields.uint(4), seconds < notBefore { throw SocketError("the \(name) certificate is not valid yet") }
            if let notAfter = fields.uint(5), seconds > notAfter { throw SocketError("the \(name) certificate has expired") }
        }
    }
}
