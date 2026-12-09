import Foundation

public struct SocketError: Error, CustomStringConvertible, Sendable {
    public var description: String
    init(_ description: String) { self.description = description }
}

/// The WebSocket to WhatsApp, cut into length-prefixed frames.
///
/// Each frame is a 3-byte big-endian length and that many bytes; one WebSocket message can hold several frames or
/// part of one. The first frame sent is preceded by the connection header (`WA`, the protocol's magic value and the
/// token dictionary version).
final class FrameSocket: @unchecked Sendable {
    static let url = URL(string: "wss://web.whatsapp.com/ws/chat")!
    static let origin = "https://web.whatsapp.com"
    static let header = Data([UInt8(ascii: "W"), UInt8(ascii: "A"), 6, Token.dictionaryVersion])
    static let maxFrame = 1 << 24

    private let task: URLSessionWebSocketTask
    private let session: URLSession
    private let lock = NSLock()
    private var headerSent = false
    private var buffer = Data()
    private var closed = false

    /// Complete frames, in order; finishes when the connection ends.
    let frames: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init(url: URL = FrameSocket.url) {
        var request = URLRequest(url: url)
        request.setValue(FrameSocket.origin, forHTTPHeaderField: "Origin")
        request.timeoutInterval = 30
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = FrameSocket.maxFrame + 16
        (frames, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
    }

    func connect() {
        task.resume()
        receive()
    }

    private func receive() {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure:
                self.close()
            case .success(let message):
                if case .data(let data) = message { self.process(data) }
                self.receive()
            }
        }
    }

    private func process(_ data: Data) {
        var complete: [Data] = []
        lock.withLock {
            buffer.append(data)
            while buffer.count >= 3 {
                let start = buffer.startIndex
                let length = Int(buffer[start]) << 16 | Int(buffer[start + 1]) << 8 | Int(buffer[start + 2])
                guard buffer.count >= 3 + length else { break }
                complete.append(buffer.subdata(in: start + 3..<start + 3 + length))
                buffer = Data(buffer.dropFirst(3 + length))
            }
        }
        for frame in complete { continuation.yield(frame) }
    }

    func send(_ frame: Data) async throws {
        guard frame.count < FrameSocket.maxFrame else { throw SocketError("frame too large (\(frame.count) bytes)") }
        let message: Data = try lock.withLock {
            guard !closed else { throw SocketError("the connection is closed") }
            var whole = Data()
            if !headerSent {
                whole.append(FrameSocket.header)
                headerSent = true
            }
            whole.append(UInt8(truncatingIfNeeded: frame.count >> 16))
            whole.append(UInt8(truncatingIfNeeded: frame.count >> 8))
            whole.append(UInt8(truncatingIfNeeded: frame.count))
            whole.append(frame)
            return whole
        }
        try await task.send(.data(message))
    }

    var isClosed: Bool { lock.withLock { closed } }

    func close() {
        let first = lock.withLock {
            defer { closed = true }
            return !closed
        }
        guard first else { return }
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
        continuation.finish()
    }
}
