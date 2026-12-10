import Foundation

public struct WAError: Error, CustomStringConvertible, Sendable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// An `<iq type="error">` reply.
public struct IQError: Error, CustomStringConvertible, Sendable {
    public var code: Int
    public var text: String
    public var description: String { "WhatsApp answered with error \(code)\(text.isEmpty ? "" : " (\(text))")" }
}

/// What a ``WAClient`` reports while it runs.
public enum WAEvent: Sendable {
    /// Not paired yet: codes to show as a QR, each good for `timeout` seconds, in turn.
    case qr(codes: [String])
    /// The phone scanned the code; the server will drop the connection and the client logs in.
    case paired(JID)
    case pairingFailed(String)
    /// Logged in and ready to send.
    case connected
    case disconnected(String)
    /// The phone removed this device (or the account is gone): the device has been reset.
    case loggedOut(String)
    /// The server will not talk to this client until something changes (outdated version, ban).
    case refused(String)
    case message(IncomingMessage)
    case receipt(Receipt)
    case historySync(ProtoMessage)
    case offlineSyncCompleted
    case contactsChanged
    /// What the phone changed besides messages: contact names, mute, pin, archive, read marks.
    case synced([SyncedChange], collection: String)
    /// Someone is calling. The call is not answered here.
    case call(IncomingCall)
}

/// A linked-device connection to WhatsApp.
public actor WAClient {
    public nonisolated let events: AsyncStream<WAEvent>
    let eventSink: AsyncStream<WAEvent>.Continuation

    public private(set) var device: Device
    let identity: ClientIdentity
    public let store: any WAStore
    let log: @Sendable (String) -> Void

    var socket: NoiseSocket?
    var isLoggedIn = false
    var wantsConnection = false
    var expectedDisconnect = false
    private var connectionGeneration = 0
    private var waiters: [String: CheckedContinuation<Node, Error>] = [:]
    private let idPrefix: String
    private var idCounter: UInt64 = 0
    private var runTask: Task<Void, Never>?
    var serverTimeOffset: TimeInterval = 0
    var deviceCache: [JID: [JID]] = [:]
    var groupCache: [JID: GroupInfo] = [:]
    var mediaConnection: MediaConnection?
    /// Plaintexts of what was sent lately, to encrypt again for a device that asks (a retry receipt).
    var recentSent: [String: (to: JID, message: Data)] = [:]
    var recentSentOrder: [String] = []
    var retryCounts: [String: Int] = [:]
    /// The devices that already hold this device's sender key for a group (since this launch).
    var senderKeyRecipients: [JID: Set<JID>] = [:]
    /// The address each person's chat last arrived under (their number, or their hidden id).
    var chatAddress: [JID: JID] = [:]
    /// App state collections being fetched, and when each missing key was last asked of the phone.
    var appStateSyncing: Set<String> = []
    var appStateAgain: Set<String> = []
    /// When each missing key was last asked for since this start (the first time is kept in the store).
    var appStateKeyRequests: [Data: Date] = [:]
    /// Goes up when what was read is forgotten: a pass that is running must not file its progress over that.
    var appStateGenerations: [String: Int] = [:]
    /// When each collection was last forgotten: reading it again at once is tried only now and then.
    var appStateForgotten: [String: Date] = [:]
    /// Groups the last `joinedGroups` answer held but this code could not read.
    public internal(set) var unreadableJoinedGroups = 0

    public init(store: any WAStore, identity: ClientIdentity = ClientIdentity(), log: @escaping @Sendable (String) -> Void = { _ in }) throws {
        self.store = store
        self.identity = identity
        self.log = log
        if let saved = try store.loadDevice() {
            device = saved
        } else {
            device = Device()
            try store.saveDevice(device)
        }
        let random = Random.bytes(4)
        idPrefix = "\(UInt16(random[0]) << 8 | UInt16(random[1])).\(UInt16(random[2]) << 8 | UInt16(random[3]))-"
        (events, eventSink) = AsyncStream.makeStream(of: WAEvent.self, bufferingPolicy: .unbounded)
    }

    public var isConnected: Bool { socket != nil && isLoggedIn }
    public var isPaired: Bool { device.isPaired }

    func updateDevice(_ change: (inout Device) -> Void) throws {
        change(&device)
        try store.saveDevice(device)
    }

    func emit(_ event: WAEvent) { eventSink.yield(event) }

    // MARK: Connection

    /// Connects and stays connected (reconnecting with a growing pause) until ``stop()``.
    public func start() {
        guard runTask == nil else { return }
        wantsConnection = true
        runTask = Task { await self.run() }
    }

    /// Drops the connection and makes a new one.
    public func reconnect() {
        expectedDisconnect = true
        closeSocket(reason: "restarting")
    }

    public func stop() {
        wantsConnection = false
        runTask?.cancel()
        runTask = nil
        closeSocket(reason: "stopped")
    }

    private func run() async {
        var failures = 0
        while wantsConnection, !Task.isCancelled {
            do {
                let started = Date()
                try await connectOnce()
                // A connection that lasted counts as a success: start the pauses over.
                if Date().timeIntervalSince(started) > 60 { failures = 0 }
            } catch {
                log("connection failed: \(error)")
                emit(.disconnected(String(describing: error)))
            }
            guard wantsConnection, !Task.isCancelled else { break }
            if expectedDisconnect {
                expectedDisconnect = false
                failures = 0
                continue
            }
            failures += 1
            try? await Task.sleep(nanoseconds: UInt64(min(60, 2 * failures)) * 1_000_000_000)
        }
    }

    /// One connection, from the handshake until it ends.
    private func connectOnce() async throws {
        let frameSocket = FrameSocket()
        frameSocket.connect()
        var frames = frameSocket.frames.makeAsyncIterator()
        let noise: NoiseSocket
        // Closing the socket ends `frames`, which fails a handshake that is still waiting.
        let deadline = Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            if !Task.isCancelled { frameSocket.close() }
        }
        do {
            noise = try await WAClient.handshake(socket: frameSocket, frames: &frames, device: device, identity: identity)
            deadline.cancel()
        } catch {
            deadline.cancel()
            frameSocket.close()
            throw error
        }
        connectionGeneration += 1
        let generation = connectionGeneration
        socket = noise
        isLoggedIn = false
        log("handshake done")

        // Replies to our requests are delivered as they arrive; everything else is handled in order, one node at
        // a time (Signal ratchets depend on it), by a second task so that a handler may itself wait for a reply.
        let (nodes, nodeSink) = AsyncStream.makeStream(of: Node.self, bufferingPolicy: .unbounded)
        let handler = Task {
            for await node in nodes { await self.handle(node) }
        }
        let keepAlive = Task { await self.keepAliveLoop(generation: generation) }
        defer {
            keepAlive.cancel()
            nodeSink.finish()
            handler.cancel()
        }
        var reason = "the connection closed"
        while let frame = await frames.next() {
            do {
                let node = try Node.decode(frame: try noise.open(frame))
                if node.tag == "xmlstreamend" {
                    reason = "the server ended the stream"
                    break
                }
                if deliverResponse(node) { continue }
                nodeSink.yield(node)
            } catch {
                log("dropping a frame: \(error)")
            }
        }
        nodeSink.finish()
        // Let queued nodes (a stream error explaining the close, say) be handled before reporting.
        await handler.value
        if connectionGeneration == generation { closeSocket(reason: reason) }
    }

    func closeSocket(reason: String) {
        guard let current = socket else { return }
        socket = nil
        let wasLoggedIn = isLoggedIn
        isLoggedIn = false
        current.close()
        for (_, waiter) in waiters { waiter.resume(throwing: WAError("disconnected before the reply came")) }
        waiters.removeAll()
        if wasLoggedIn || !expectedDisconnect { emit(.disconnected(reason)) }
    }

    // MARK: Sending

    func nextID() -> String {
        idCounter += 1
        return idPrefix + String(idCounter)
    }

    func send(_ node: Node) async throws {
        guard let socket else { throw WAError("not connected to WhatsApp") }
        try await socket.send(node.encoded())
    }

    /// Sends an `<iq>` and returns its `result` reply.
    func sendIQ(
        namespace: String, type: String, to: JID = .server, target: JID? = nil, id: String? = nil, content: [Node] = [],
        timeout: Double = 75
    ) async throws -> Node {
        let id = id ?? nextID()
        var attrs: [String: Node.Attr] = ["id": .string(id), "xmlns": .string(namespace), "type": .string(type), "to": .jid(to)]
        if let target { attrs["target"] = .jid(target) }
        let node = Node("iq", attrs, content.isEmpty ? .none : .nodes(content))
        let reply = try await request(node, id: id, timeout: timeout)
        if reply.string("type") == "error" {
            let error = reply.child("error")
            throw IQError(code: error?.int("code") ?? 0, text: error?.string("text") ?? "")
        }
        return reply
    }

    /// Sends a node and waits for the `<iq>` or `<ack>` with the same id.
    func request(_ node: Node, id: String, timeout: Double = 75) async throws -> Node {
        guard socket != nil else { throw WAError("not connected to WhatsApp") }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self.failWaiter(id, WAError("WhatsApp did not answer within \(Int(timeout)) s"))
        }
        defer { timer.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            waiters[id] = continuation
            Task {
                do { try await self.send(node) } catch { self.failWaiter(id, error) }
            }
        }
    }

    private func failWaiter(_ id: String, _ error: Error) {
        waiters.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func deliverResponse(_ node: Node) -> Bool {
        guard node.tag == "iq" || node.tag == "ack", let id = node.string("id"), let waiter = waiters.removeValue(forKey: id) else {
            return false
        }
        waiter.resume(returning: node)
        return true
    }

    private func keepAliveLoop(generation: Int) async {
        var lastSuccess = Date()
        while !Task.isCancelled, connectionGeneration == generation, socket != nil {
            try? await Task.sleep(nanoseconds: UInt64.random(in: 20_000_000_000...30_000_000_000))
            guard !Task.isCancelled, connectionGeneration == generation, socket != nil else { return }
            do {
                _ = try await sendIQ(namespace: "w:p", type: "get", timeout: 10)
                lastSuccess = Date()
            } catch {
                if Date().timeIntervalSince(lastSuccess) > 180, connectionGeneration == generation {
                    log("no answer to pings for 3 minutes: reconnecting")
                    closeSocket(reason: "the connection stopped answering")
                    return
                }
            }
        }
    }

    // MARK: Incoming

    private func handle(_ node: Node) async {
        do {
            switch node.tag {
            case "iq": try await handleIQ(node)
            case "success": try await handleSuccess(node)
            case "failure": handleFailure(node)
            case "stream:error": handleStreamError(node)
            case "ib": handleIB(node)
            case "message": await handleMessage(node)
            case "receipt": await handleReceipt(node)
            case "notification": await handleNotification(node)
            case "call":
                await acknowledge(node)
                if let call = Self.call(from: node) { emit(.call(call)) }
            case "presence", "chatstate": break
            default: break
            }
        } catch {
            log("handling <\(node.tag)> failed: \(error)")
        }
    }

    private func handleIQ(_ node: Node) async throws {
        guard node.jid("from") == .server, node.children.count == 1 else { return }
        switch node.children[0].tag {
        case "pair-device": try await handlePairDevice(node)
        case "pair-success": await handlePairSuccess(node)
        default: break
        }
    }

    private func handleSuccess(_ node: Node) async throws {
        guard device.isPaired else { return }
        if let time = node.date("t") { serverTimeOffset = time.timeIntervalSinceNow }
        if let lid = node.jid("lid"), !lid.isEmpty, device.lid?.nonAD != lid.nonAD {
            try updateDevice { $0.lid = lid }
        }
        isLoggedIn = true
        // Not on the handler's path: these wait for replies while more nodes (offline messages) come in.
        Task {
            do {
                try await self.ensurePreKeys()
                _ = try await self.sendIQ(namespace: "passive", type: "set", content: [Node("active")])
                self.log("logged in")
                self.emit(.connected)
                await self.syncAppState()
            } catch {
                self.log("login follow-up failed: \(error)")
            }
        }
    }

    private func handleFailure(_ node: Node) {
        let reason = node.int("reason") ?? 0
        let message = node.string("message") ?? ""
        switch reason {
        case 401, 403, 406:
            // Logged out, or the account is banned: this device's registration is void.
            expectedDisconnect = true
            wantsConnection = reason == 401
            resetDevice()
            emit(.loggedOut("WhatsApp ended this device's session (\(reason)\(message.isEmpty ? "" : ": \(message)"))"))
        case 405:
            wantsConnection = false
            emit(.refused("WhatsApp says this client version is outdated. Update WhatsApp MCP."))
        case 402:
            wantsConnection = false
            emit(.refused("WhatsApp has temporarily banned this account (code \(node.string("code") ?? "?"), \(node.string("expire") ?? "?") s left)."))
        case 500, 503:
            break  // The reconnect loop tries again.
        default:
            wantsConnection = false
            emit(.refused("WhatsApp refused the connection (\(reason)\(message.isEmpty ? "" : ": \(message)"))"))
        }
    }

    private func handleStreamError(_ node: Node) {
        let code = node.string("code") ?? ""
        let conflict = node.child("conflict")?.string("type") ?? ""
        if code == "515" {
            // "Restart required": what the server sends right after pairing.
            expectedDisconnect = true
        } else if code == "401", conflict == "device_removed" {
            expectedDisconnect = true
            resetDevice()
            emit(.loggedOut("This device was removed from the account on the phone."))
        } else if conflict == "replaced" {
            wantsConnection = false
            emit(.refused("Another connection took over this device's session."))
        } else if code != "503" {
            log("stream error \(code) \(conflict)")
        }
    }

    private func handleIB(_ node: Node) {
        for child in node.children where child.tag == "offline" { emit(.offlineSyncCompleted) }
    }

    /// Forgets the pairing and starts over with new keys (sessions with contacts go with them).
    func resetDevice() {
        device = Device()
        try? store.reset()
        try? store.saveDevice(device)
    }

    /// Unlinks this device on the server and forgets the pairing.
    public func logout() async throws {
        if let id = device.id, socket != nil {
            _ = try? await sendIQ(
                namespace: "md", type: "set", content: [Node("remove-companion-device", ["jid": .jid(id), "reason": "user_initiated"])])
        }
        expectedDisconnect = true
        resetDevice()
        closeSocket(reason: "logged out")
        emit(.loggedOut("Unlinked from this Mac."))
    }
}
