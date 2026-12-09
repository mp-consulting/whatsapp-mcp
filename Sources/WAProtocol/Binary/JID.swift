import Foundation

/// A WhatsApp address: a user, group or server, optionally one device of a user.
public struct JID: Hashable, Sendable, CustomStringConvertible, Codable {
    public var user: String
    public var rawAgent: UInt8 = 0
    public var device: UInt16 = 0
    public var integrator: UInt16 = 0
    public var server: String

    public static let userServer = "s.whatsapp.net"
    public static let groupServer = "g.us"
    public static let legacyUserServer = "c.us"
    public static let broadcastServer = "broadcast"
    /// "Linked id": the hidden address WhatsApp now uses in place of the phone number.
    public static let lidServer = "lid"
    public static let messengerServer = "msgr"
    public static let interopServer = "interop"
    public static let newsletterServer = "newsletter"
    public static let hostedServer = "hosted"
    public static let hostedLIDServer = "hosted.lid"
    public static let botServer = "bot"

    public static let server = JID(user: "", server: userServer)
    public static let groupServerJID = JID(user: "", server: groupServer)
    public static let statusBroadcast = JID(user: "status", server: broadcastServer)

    public init(user: String, server: String, device: UInt16 = 0, rawAgent: UInt8 = 0, integrator: UInt16 = 0) {
        self.user = user
        self.server = server
        self.device = device
        self.rawAgent = rawAgent
        self.integrator = integrator
    }

    /// From the agent/device form used on the wire for one device of a user.
    init(adUser user: String, agent: UInt8, device: UInt8) {
        switch agent {
        case 1: self.init(user: user, server: JID.lidServer, device: UInt16(device))
        case 128: self.init(user: user, server: JID.hostedServer, device: UInt16(device))
        case 129: self.init(user: user, server: JID.hostedLIDServer, device: UInt16(device))
        case 0: self.init(user: user, server: JID.userServer, device: UInt16(device))
        default: self.init(user: user, server: JID.userServer, device: UInt16(device), rawAgent: agent)
        }
    }

    /// `user@server`, `user:device@server`, `user.agent:device@server`, or a bare server.
    public init?(_ text: String) {
        let parts = text.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        if parts.count == 1 {
            self.init(user: "", server: String(parts[0]))
            return
        }
        var user = String(parts[0])
        var agent: UInt8 = 0
        var device: UInt16 = 0
        if user.contains(".") {
            let pieces = user.split(separator: ".", omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return nil }
            user = String(pieces[0])
            let ad = pieces[1].split(separator: ":", omittingEmptySubsequences: false)
            guard ad.count <= 2, let parsedAgent = UInt8(ad[0]) else { return nil }
            agent = parsedAgent
            if ad.count == 2 {
                guard let parsedDevice = UInt16(ad[1]) else { return nil }
                device = parsedDevice
            }
        } else if user.contains(":") {
            let pieces = user.split(separator: ":", omittingEmptySubsequences: false)
            guard pieces.count == 2, let parsedDevice = UInt16(pieces[1]) else { return nil }
            user = String(pieces[0])
            device = parsedDevice
        }
        self.init(user: user, server: String(parts[1]), device: device, rawAgent: agent)
    }

    public var description: String {
        if server.isEmpty { return "" }
        if rawAgent > 0 { return "\(user).\(rawAgent):\(device)@\(server)" }
        if device > 0 { return "\(user):\(device)@\(server)" }
        if !user.isEmpty { return "\(user)@\(server)" }
        return server
    }

    public var isEmpty: Bool { server.isEmpty }

    /// The domain byte of the wire's agent/device form.
    var actualAgent: UInt8 {
        switch server {
        case JID.userServer: return 0
        case JID.lidServer: return 1
        case JID.hostedServer: return 128
        case JID.hostedLIDServer: return 129
        default: return rawAgent
        }
    }

    /// The same address without a device: the user or group itself.
    public var nonAD: JID { JID(user: user, server: server, integrator: integrator) }

    public var isGroup: Bool { server == JID.groupServer }
    public var isUser: Bool { server == JID.userServer || server == JID.lidServer || server == JID.legacyUserServer }
    public var isLID: Bool { server == JID.lidServer }
    public var isBroadcast: Bool { server == JID.broadcastServer }
    public var isNewsletter: Bool { server == JID.newsletterServer }
    public var isBot: Bool { server == JID.botServer }

    public var userInt: UInt64 { UInt64(user) ?? 0 }

    /// The name half of this device's Signal address.
    public var signalUser: String { actualAgent != 0 ? "\(user)_\(actualAgent)" : user }

    /// `user[_agent].device`: how Signal sessions and identities are keyed.
    public var signalAddress: String { "\(signalUser).\(device)" }

    public init(from decoder: Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let parsed = JID(text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a JID: \(text)"))
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }
}
