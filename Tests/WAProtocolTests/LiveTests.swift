import Foundation
import Testing

@testable import WAProtocol

/// Talks to WhatsApp's servers: opt-in (`WHATSAPP_MCP_LIVE=1`). No account is involved: an unpaired client gets
/// as far as the pairing references and stops.
@Suite struct LiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["WHATSAPP_MCP_LIVE"] != nil))
    func handshakeReachesPairing() async throws {
        let client = try WAClient(store: MemoryWAStore(), log: { print("[wa] \($0)") })
        await client.start()
        var codes = 0
        let deadline = Task {
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            await client.stop()
        }
        for await event in client.events {
            print("[wa] event: \(String(describing: event).prefix(40))")
            if case .qr(let list) = event {
                codes = list.count
                break
            }
            if case .refused = event { break }
        }
        deadline.cancel()
        await client.stop()
        #expect(codes > 0)
    }
}
