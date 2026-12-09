import Foundation

/// One element of WhatsApp's binary XML: a tag, attributes, and either child nodes or bytes.
public struct Node: Sendable, CustomStringConvertible {
    public enum Attr: Sendable, Hashable, CustomStringConvertible, ExpressibleByStringLiteral {
        case string(String)
        case jid(JID)

        public init(stringLiteral value: String) { self = .string(value) }

        public var description: String {
            switch self {
            case .string(let text): return text
            case .jid(let jid): return jid.description
            }
        }
    }

    public enum Content: Sendable {
        case none
        case nodes([Node])
        case bytes(Data)
    }

    public var tag: String
    public var attrs: [String: Attr]
    public var content: Content

    public init(_ tag: String, _ attrs: [String: Attr] = [:], _ content: Content = .none) {
        self.tag = tag
        self.attrs = attrs
        self.content = content
    }

    public init(_ tag: String, _ attrs: [String: Attr] = [:], _ children: [Node]) {
        self.init(tag, attrs, .nodes(children))
    }

    public init(_ tag: String, _ attrs: [String: Attr] = [:], _ bytes: Data) {
        self.init(tag, attrs, .bytes(bytes))
    }

    public var children: [Node] {
        if case .nodes(let nodes) = content { return nodes }
        return []
    }

    public var bytes: Data? {
        if case .bytes(let data) = content { return data }
        return nil
    }

    public func children(tagged tag: String) -> [Node] { children.filter { $0.tag == tag } }

    /// The node reached by following `tags` down from this one.
    public func child(_ tags: String...) -> Node? {
        var current = self
        for tag in tags {
            guard let next = current.children.first(where: { $0.tag == tag }) else { return nil }
            current = next
        }
        return current
    }

    public func string(_ key: String) -> String? { attrs[key]?.description }

    public func jid(_ key: String) -> JID? {
        switch attrs[key] {
        case .jid(let jid): return jid
        case .string(let text): return JID(text)
        case nil: return nil
        }
    }

    public func int(_ key: String) -> Int? { string(key).flatMap { Int($0) } }

    public func date(_ key: String) -> Date? { int(key).map { Date(timeIntervalSince1970: TimeInterval($0)) } }

    /// XML for logs: bytes are shown by length only, so no message content ends up there.
    public var description: String {
        let attributes = attrs.sorted { $0.key < $1.key }.map { " \($0.key)=\"\($0.value)\"" }.joined()
        switch content {
        case .none: return "<\(tag)\(attributes)/>"
        case .bytes(let data): return "<\(tag)\(attributes)><!-- \(data.count) bytes --></\(tag)>"
        case .nodes(let nodes): return "<\(tag)\(attributes)>\(nodes.map(\.description).joined())</\(tag)>"
        }
    }
}

extension Node.Attr {
    public static func int(_ value: Int) -> Node.Attr { .string(String(value)) }
}

public struct NodeError: Error, CustomStringConvertible, Sendable {
    public var description: String
    init(_ description: String) { self.description = description }
}

extension Node {
    /// The node as sent in a frame: a flags byte (0: not compressed), then the encoding.
    public func encoded() -> Data {
        var encoder = NodeEncoder()
        encoder.data.append(0)
        encoder.write(self)
        return encoder.data
    }

    /// Decodes a decrypted frame: its first byte says whether the rest is zlib-compressed.
    public static func decode(frame: Data) throws -> Node {
        guard let flags = frame.first else { throw NodeError("empty frame") }
        var body = frame.dropFirst()
        if flags & 2 != 0 { body = try Zlib.inflate(Data(body))[...] }
        var decoder = NodeDecoder(Data(body))
        let node = try decoder.readNode()
        guard decoder.index == decoder.data.count else {
            throw NodeError("\(decoder.data.count - decoder.index) bytes left over after a node")
        }
        return node
    }
}

struct NodeEncoder {
    var data = Data()

    mutating func int8(_ value: Int) { data.append(UInt8(truncatingIfNeeded: value)) }

    mutating func int16(_ value: Int) {
        data.append(UInt8(truncatingIfNeeded: value >> 8))
        data.append(UInt8(truncatingIfNeeded: value))
    }

    mutating func byteLength(_ length: Int) {
        if length < 256 {
            data.append(Token.binary8)
            int8(length)
        } else if length < 1 << 20 {
            data.append(Token.binary20)
            data.append(UInt8(truncatingIfNeeded: length >> 16) & 0x0F)
            data.append(UInt8(truncatingIfNeeded: length >> 8))
            data.append(UInt8(truncatingIfNeeded: length))
        } else {
            data.append(Token.binary32)
            for shift in [24, 16, 8, 0] { data.append(UInt8(truncatingIfNeeded: length >> shift)) }
        }
    }

    mutating func listStart(_ size: Int) {
        if size == 0 {
            data.append(Token.listEmpty)
        } else if size < 256 {
            data.append(Token.list8)
            int8(size)
        } else {
            data.append(Token.list16)
            int16(size)
        }
    }

    mutating func write(_ node: Node) {
        if node.tag == "0" {
            data.append(Token.list8)
            data.append(Token.listEmpty)
            return
        }
        // An attribute with an empty value is not sent at all.
        let attrs = node.attrs.filter { _, value in
            if case .string(let text) = value { return !text.isEmpty }
            return true
        }.sorted { $0.key < $1.key }
        var hasContent = true
        if case .none = node.content { hasContent = false }
        listStart(2 * attrs.count + 1 + (hasContent ? 1 : 0))
        string(node.tag)
        for (key, value) in attrs {
            string(key)
            switch value {
            case .string(let text): string(text)
            case .jid(let jid): self.jid(jid)
            }
        }
        switch node.content {
        case .none: break
        case .bytes(let bytes):
            byteLength(bytes.count)
            data.append(bytes)
        case .nodes(let nodes):
            listStart(nodes.count)
            for child in nodes { write(child) }
        }
    }

    mutating func string(_ text: String) {
        if let index = Token.singleIndex[text] {
            data.append(index)
        } else if let (dictionary, index) = Token.doubleIndex[text] {
            data.append(Token.dictionary0 + dictionary)
            data.append(index)
        } else if Self.isNibble(text) {
            packed(text, Token.nibble8)
        } else if Self.isHex(text) {
            packed(text, Token.hex8)
        } else {
            let utf8 = Data(text.utf8)
            byteLength(utf8.count)
            data.append(utf8)
        }
    }

    mutating func jid(_ jid: JID) {
        if ((jid.server == JID.userServer || jid.server == JID.lidServer) && jid.device > 0)
            || jid.server == JID.hostedServer || jid.server == JID.hostedLIDServer {
            data.append(Token.adJID)
            data.append(jid.actualAgent)
            data.append(UInt8(truncatingIfNeeded: jid.device))
            string(jid.user)
        } else if jid.server == JID.messengerServer {
            data.append(Token.fbJID)
            string(jid.user)
            int16(Int(jid.device))
            string(jid.server)
        } else if jid.server == JID.interopServer {
            data.append(Token.interopJID)
            string(jid.user)
            int16(Int(jid.device))
            int16(Int(jid.integrator))
            string(jid.server)
        } else {
            data.append(Token.jidPair)
            if jid.user.isEmpty { data.append(Token.listEmpty) } else { string(jid.user) }
            string(jid.server)
        }
    }

    static func isNibble(_ text: String) -> Bool {
        let bytes = text.utf8
        guard !bytes.isEmpty, bytes.count <= Token.packedMax else { return false }
        return bytes.allSatisfy { ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 46 }
    }

    static func isHex(_ text: String) -> Bool {
        let bytes = text.utf8
        guard !bytes.isEmpty, bytes.count <= Token.packedMax else { return false }
        return bytes.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 70) }
    }

    private mutating func packed(_ text: String, _ type: UInt8) {
        let bytes = Array(text.utf8)
        data.append(type)
        var rounded = UInt8((bytes.count + 1) / 2)
        if bytes.count % 2 != 0 { rounded |= 128 }
        data.append(rounded)
        func pack(_ byte: UInt8) -> UInt8 {
            if byte == 0 { return 15 }
            if type == Token.nibble8 {
                switch byte {
                case 45: return 10
                case 46: return 11
                default: return byte - 48
                }
            }
            return byte >= 65 ? 10 + byte - 65 : byte - 48
        }
        var index = 0
        while index + 1 < bytes.count {
            data.append(pack(bytes[index]) << 4 | pack(bytes[index + 1]))
            index += 2
        }
        if bytes.count % 2 != 0 { data.append(pack(bytes[bytes.count - 1]) << 4 | pack(0)) }
    }
}

struct NodeDecoder {
    let data: Data
    var index = 0

    init(_ data: Data) { self.data = Data(data) }

    private enum Item {
        case none
        case string(String)
        case bytes(Data)
        case jid(JID)
        case nodes([Node])
    }

    mutating func byte() throws -> UInt8 {
        guard index < data.count else { throw NodeError("truncated node") }
        defer { index += 1 }
        return data[data.startIndex + index]
    }

    mutating func int(_ count: Int) throws -> Int {
        var value = 0
        for _ in 0..<count { value = value << 8 | Int(try byte()) }
        return value
    }

    mutating func raw(_ count: Int) throws -> Data {
        guard count >= 0, index + count <= data.count else { throw NodeError("truncated node") }
        defer { index += count }
        return data.subdata(in: data.startIndex + index..<data.startIndex + index + count)
    }

    mutating func listSize(_ tag: UInt8) throws -> Int {
        switch tag {
        case Token.listEmpty: return 0
        case Token.list8: return try int(1)
        case Token.list16: return try int(2)
        default: throw NodeError("list size with tag \(tag) at \(index)")
        }
    }

    mutating func readNode() throws -> Node {
        let size = try listSize(try byte())
        guard case .string(let tag) = try read(asString: true), size > 0, !tag.isEmpty else { throw NodeError("invalid node") }
        var attrs: [String: Node.Attr] = [:]
        for _ in 0..<(size - 1) / 2 {
            guard case .string(let key) = try read(asString: true) else { throw NodeError("attribute key is not a string") }
            switch try read(asString: true) {
            case .string(let text): attrs[key] = .string(text)
            case .jid(let jid): attrs[key] = .jid(jid)
            case .none: attrs[key] = .string("")
            default: throw NodeError("attribute \(key) has an unexpected type")
            }
        }
        if size % 2 == 1 { return Node(tag, attrs) }
        switch try read(asString: false) {
        case .none: return Node(tag, attrs)
        case .nodes(let nodes): return Node(tag, attrs, nodes)
        case .bytes(let bytes): return Node(tag, attrs, bytes)
        case .string(let text): return Node(tag, attrs, Data(text.utf8))
        case .jid(let jid): return Node(tag, attrs, Data(jid.description.utf8))
        }
    }

    private mutating func bytesOrString(_ count: Int, _ asString: Bool) throws -> Item {
        let bytes = try raw(count)
        return asString ? .string(String(decoding: bytes, as: UTF8.self)) : .bytes(bytes)
    }

    private mutating func string() throws -> String? {
        switch try read(asString: true) {
        case .string(let text): return text
        case .none: return nil
        default: throw NodeError("expected a string at \(index)")
        }
    }

    private mutating func read(asString: Bool) throws -> Item {
        let tag = try byte()
        switch tag {
        case Token.listEmpty: return .none
        case Token.list8, Token.list16:
            let size = try listSize(tag)
            var nodes: [Node] = []
            nodes.reserveCapacity(size)
            for _ in 0..<size { nodes.append(try readNode()) }
            return .nodes(nodes)
        case Token.binary8: return try bytesOrString(try int(1), asString)
        case Token.binary20:
            let size = (Int(try byte()) & 15) << 16 | Int(try byte()) << 8 | Int(try byte())
            return try bytesOrString(size, asString)
        case Token.binary32: return try bytesOrString(try int(4), asString)
        case Token.dictionary0...Token.dictionary3:
            let position = Int(try byte())
            let dictionary = Token.double[Int(tag - Token.dictionary0)]
            guard position < dictionary.count else { throw NodeError("double token \(position) out of range") }
            return .string(dictionary[position])
        case Token.jidPair:
            let user = try string()
            guard let server = try string() else { throw NodeError("JID without a server") }
            return .jid(JID(user: user ?? "", server: server))
        case Token.adJID:
            let agent = try byte()
            let device = try byte()
            return .jid(JID(adUser: try string() ?? "", agent: agent, device: device))
        case Token.fbJID:
            let user = try string() ?? ""
            let device = try int(2)
            guard try string() == JID.messengerServer else { throw NodeError("unexpected server in a Messenger JID") }
            return .jid(JID(user: user, server: JID.messengerServer, device: UInt16(device)))
        case Token.interopJID:
            let user = try string() ?? ""
            let device = try int(2)
            let integrator = try int(2)
            guard try string() == JID.interopServer else { throw NodeError("unexpected server in an interop JID") }
            return .jid(JID(user: user, server: JID.interopServer, device: UInt16(device), integrator: UInt16(integrator)))
        case Token.nibble8, Token.hex8:
            let start = try byte()
            var out: [UInt8] = []
            for _ in 0..<Int(start & 127) {
                let current = try byte()
                out.append(try Self.unpack(tag, current >> 4))
                out.append(try Self.unpack(tag, current & 0x0F))
            }
            if start >> 7 != 0, !out.isEmpty { out.removeLast() }
            return .string(String(decoding: out, as: UTF8.self))
        default:
            guard tag >= 1, Int(tag) < Token.single.count else { throw NodeError("invalid token \(tag) at \(index)") }
            return .string(Token.single[Int(tag)])
        }
    }

    private static func unpack(_ tag: UInt8, _ value: UInt8) throws -> UInt8 {
        if tag == Token.nibble8 {
            switch value {
            case 0..<10: return 48 + value
            case 10: return 45
            case 11: return 46
            case 15: return 0
            default: throw NodeError("invalid nibble \(value)")
            }
        }
        return value < 10 ? 48 + value : 65 + value - 10
    }
}
