import Foundation

/// Where WhatsApp wants files sent and fetched, and the token for it.
struct MediaConnection: Sendable {
    var auth: String
    var hosts: [String]
    var expires: Date
}

struct MediaKeys {
    var iv: Data
    var cipherKey: Data
    var macKey: Data

    init(mediaKey: Data, info: String) {
        let expanded = Hash.hkdf(mediaKey, info: Data(info.utf8), length: 112)
        iv = expanded.subdata(in: 0..<16)
        cipherKey = expanded.subdata(in: 16..<48)
        macKey = expanded.subdata(in: 48..<80)
    }

    func open(_ file: Data) throws -> Data {
        guard file.count > 10 else { throw WAError("the downloaded file is too short") }
        let ciphertext = file.dropLast(10)
        let mac = Hash.hmacSHA256(key: macKey, iv, Data(ciphertext)).prefix(10)
        guard Hash.constantTimeEqual(Data(mac), Data(file.suffix(10))) else { throw WAError("the downloaded file does not match its key") }
        return try AESCBC.decrypt(Data(ciphertext), key: cipherKey, iv: iv)
    }

    func seal(_ plaintext: Data) throws -> Data {
        let ciphertext = try AESCBC.encrypt(plaintext, key: cipherKey, iv: iv)
        return ciphertext + Hash.hmacSHA256(key: macKey, iv, ciphertext).prefix(10)
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
    }
}

extension WAClient {
    static let mediaHeaders = ["Origin": "https://web.whatsapp.com", "Referer": "https://web.whatsapp.com/"]

    func mediaServers() async throws -> MediaConnection {
        if let known = mediaConnection, known.expires > Date() { return known }
        let reply = try await sendIQ(namespace: "w:m", type: "set", content: [Node("media_conn")])
        guard let node = reply.child("media_conn"), let auth = node.string("auth") else { throw WAError("WhatsApp named no media server") }
        let hosts = node.children(tagged: "host").compactMap { $0.string("hostname") }
        let connection = MediaConnection(
            auth: auth, hosts: hosts.isEmpty ? ["mmg.whatsapp.net"] : hosts, expires: Date().addingTimeInterval(TimeInterval(node.int("ttl") ?? 300)))
        mediaConnection = connection
        return connection
    }

    func fetchEncrypted(directPath: String, encSHA256: Data?, type: String) async throws -> Data {
        let connection = try await mediaServers()
        var lastError: Error = WAError("no media server")
        for host in connection.hosts.prefix(3) {
            var text = "https://\(host)\(directPath)"
            text += (directPath.contains("?") ? "&" : "?") + "hash=\((encSHA256 ?? Data()).base64URL)&mms-type=\(type)&__wa-mms="
            guard let url = URL(string: text) else { continue }
            var request = URLRequest(url: url, timeoutInterval: 120)
            for (name, value) in Self.mediaHeaders { request.setValue(value, forHTTPHeaderField: name) }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 {
                    if let encSHA256, Hash.sha256(data) != encSHA256 { throw WAError("the downloaded file is not the one the message names") }
                    return data
                }
                lastError = WAError(
                    status == 404 || status == 410
                        ? "WhatsApp no longer keeps this file (it stays only on the phone)" : "the media server answered \(status)")
                if status == 404 || status == 410 { break }
            } catch let error as WAError {
                throw error
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// An attachment's bytes, fetched and decrypted.
    public func download(_ media: MediaReference) async throws -> Data {
        guard let path = media.directPath, let key = media.mediaKey else { throw WAError("this message carries no downloadable file") }
        let file = try await fetchEncrypted(directPath: path, encSHA256: media.fileEncSHA256, type: media.kind.uploadType)
        let data = try MediaKeys(mediaKey: key, info: media.kind.keyInfo).open(file)
        if let expected = media.fileSHA256, Hash.sha256(data) != expected { throw WAError("the decrypted file does not match the message") }
        return data
    }

    /// Encrypts and uploads a file; the result goes into a message (``MessageBuilder/media(_:caption:quote:mentions:at:)``).
    public func upload(_ data: Data, kind: MediaReference.Kind, mimetype: String) async throws -> MediaReference {
        let key = Random.bytes(32)
        let sealed = try MediaKeys(mediaKey: key, info: kind.keyInfo).seal(data)
        let encSHA = Hash.sha256(sealed)
        let connection = try await mediaServers()
        let token = encSHA.base64URL
        var lastError: Error = WAError("no media server")
        for host in connection.hosts.prefix(3) {
            var components = URLComponents()
            components.scheme = "https"
            components.host = host
            components.path = "/mms/\(kind.uploadType)/\(token)"
            components.queryItems = [URLQueryItem(name: "auth", value: connection.auth), URLQueryItem(name: "token", value: token)]
            guard let url = components.url else { continue }
            var request = URLRequest(url: url, timeoutInterval: 300)
            request.httpMethod = "POST"
            for (name, value) in Self.mediaHeaders { request.setValue(value, forHTTPHeaderField: name) }
            do {
                let (body, response) = try await URLSession.shared.upload(for: request, from: sealed)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200, let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                    let path = object["direct_path"] as? String
                else {
                    lastError = WAError("the media server answered \(status)")
                    continue
                }
                var reference = MediaReference(kind: kind)
                reference.mimetype = mimetype
                reference.fileLength = data.count
                reference.mediaKey = key
                reference.fileSHA256 = Hash.sha256(data)
                reference.fileEncSHA256 = encSHA
                reference.directPath = path
                reference.url = object["url"] as? String
                return reference
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    // MARK: History

    /// Fetches a chunk of the history the phone shares after pairing, and reports it.
    func handleHistorySync(_ notification: ProtoMessage, messageID: String) async {
        do {
            var compressed: Data
            if let inline = notification.bytes(11), !inline.isEmpty {
                compressed = inline
            } else {
                guard let path = notification.string(5), let key = notification.bytes(3) else { return }
                let file = try await fetchEncrypted(directPath: path, encSHA256: notification.bytes(4), type: "md-msg-hist")
                compressed = try MediaKeys(mediaKey: key, info: "WhatsApp History Keys").open(file)
            }
            let history = try ProtoMessage(try Zlib.inflate(compressed))
            for mapping in history.messages(15) {
                remember(mapping.string(1).flatMap { JID($0) }, mapping.string(2).flatMap { JID($0) })
            }
            for conversation in history.messages(2) {
                guard let jid = conversation.string(1).flatMap({ JID($0) }) else { continue }
                remember(jid, (conversation.string(39) ?? conversation.string(42)).flatMap { JID($0) })
                if let token = conversation.bytes(21), !token.isEmpty, jid.isUser {
                    let user = jid.isLID ? jid.nonAD : ((try? store.lid(forPhone: jid.nonAD)) ?? jid.nonAD)
                    let date = Date(timeIntervalSince1970: TimeInterval(conversation.int(22) ?? Int(Date().timeIntervalSince1970)))
                    try? store.savePrivacyToken(user: user, token: token, date: date)
                }
            }
            log("history chunk: type \(history.uint(1) ?? 0), \(history.messages(2).count) chats")
            emit(.historySync(history))
            if let own = device.id {
                try? await send(
                    Node("receipt", ["id": .string(messageID), "type": "hist_sync", "to": .jid(JID(user: own.user, server: JID.legacyUserServer))]))
            }
        } catch {
            log("history chunk failed: \(error)")
        }
    }
}
