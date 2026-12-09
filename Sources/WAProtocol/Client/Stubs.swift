import Foundation

// Stage 1 placeholders, replaced by the message layer.
public struct IncomingMessage: Sendable {}
public struct Receipt: Sendable {}

extension WAClient {
    func ensurePreKeys() async throws {}
    func handleMessage(_ node: Node) async {}
    func handleReceipt(_ node: Node) async {}
    func handleNotification(_ node: Node) async {}
    func acknowledge(_ node: Node) async {}
}
