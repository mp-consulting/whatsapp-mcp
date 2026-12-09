import Foundation

/// A pre-key signed by the identity key.
public struct SignedPreKey: Codable, Sendable, Equatable {
    public var id: UInt32
    public var keyPair: KeyPair
    public var signature: Data

    public init(id: UInt32, signedBy identity: KeyPair) {
        self.id = id
        keyPair = KeyPair()
        signature = identity.sign(publicKeyOf: keyPair)
    }
}

/// This linked device: its long-term keys and, once paired, the account it belongs to. Whoever holds this can read
/// and send as the account, so it is stored like a password.
public struct Device: Codable, Sendable, Equatable {
    public var noiseKey = KeyPair()
    public var identityKey = KeyPair()
    public var signedPreKey: SignedPreKey
    public var registrationID: UInt32
    /// Shown in the QR code; the phone proves it scanned it with an HMAC under this key.
    public var advSecret = Random.bytes(32)
    /// The account's phone-number address with this device's number, once paired.
    public var id: JID?
    public var lid: JID?
    /// The serialized `ADVSignedDeviceIdentity` the phone issued, with our device signature.
    public var account: Data?
    public var platform: String?
    public var businessName: String?
    public var pushName: String?
    /// The id of the next one-time pre-key to generate.
    public var nextPreKeyID: UInt32 = 1

    public init() {
        signedPreKey = SignedPreKey(id: 1, signedBy: identityKey)
        registrationID = UInt32.random(in: 1...16380)
    }

    public var isPaired: Bool { id != nil }
}

/// What this client tells WhatsApp it is.
public struct ClientIdentity: Sendable {
    /// WhatsApp Web's version: the server turns away clients that claim one too old.
    public var version: (UInt32, UInt32, UInt32) = (2, 3000, 1_054_751_086)
    /// The name the phone lists under Linked devices.
    public var deviceName = "WhatsApp MCP"
    public var osVersion = "0.1"

    public init() {}

    var versionString: String { "\(version.0).\(version.1).\(version.2)" }

    func userAgent() -> ProtoWriter {
        ProtoWriter { w in
            w.uint(1, UInt64(14))  // platform: WEB
            w.message(2) { v in
                v.uint(1, version.0)
                v.uint(2, version.1)
                v.uint(3, version.2)
            }
            w.string(3, "000")  // mcc
            w.string(4, "000")  // mnc
            w.string(5, osVersion)
            w.string(6, "")  // manufacturer
            w.string(7, "Desktop")  // device
            w.string(8, osVersion)  // osBuildNumber
            w.uint(10, UInt64(0))  // releaseChannel: RELEASE
            w.string(11, "en")
            w.string(12, "US")
        }
    }

    private func base() -> ProtoWriter {
        ProtoWriter { w in
            w.message(5, userAgent())
            w.message(6) { $0.uint(4, UInt64(0)) }  // webInfo.webSubPlatform: WEB_BROWSER
            w.uint(12, UInt64(1))  // connectType: WIFI_UNKNOWN
            w.uint(13, UInt64(1))  // connectReason: USER_ACTIVATED
        }
    }

    func deviceProps() -> Data {
        ProtoWriter { w in
            w.string(1, deviceName)
            w.message(2) { v in
                v.uint(1, UInt64(0))
                v.uint(2, UInt64(1))
                v.uint(3, UInt64(0))
            }
            w.uint(3, UInt64(7))  // platformType: DESKTOP
            w.bool(4, false)  // requireFullSync
            w.message(5) { h in  // historySyncConfig
                h.uint(3, UInt64(10240))  // storageQuotaMb
                h.bool(4, true)  // inlineInitialPayloadInE2EeMsg
                h.bool(6, true)  // supportCallLogHistory
                h.bool(7, true)  // supportBotUserAgentChatHistory
                h.bool(8, true)  // supportCagReactionsAndPolls
                h.bool(9, true)  // supportBizHostedMsg
                h.bool(10, true)  // supportRecentSyncChunkMessageCountTuning
                h.bool(11, true)  // supportHostedGroupMsg
                h.bool(12, true)  // supportFbidBotChatHistory
                h.bool(14, true)  // supportMessageAssociation
                h.bool(15, true)  // supportGroupHistory
                h.uint(19, UInt64(60))  // thumbnailSyncDaysLimit
            }
        }.data
    }

    /// The `ClientPayload` of the handshake: a registration before pairing, a login after.
    func payload(for device: Device) -> Data {
        var w = base()
        if let id = device.id {
            w.uint(1, id.userInt)  // username
            w.bool(3, true)  // passive
            w.uint(18, UInt64(id.device))
            w.int(24, 1)  // lc
            w.bool(33, true)  // pull
            w.bool(41, true)  // lidDbMigrated
        } else {
            w.bool(3, false)
            w.message(19) { p in  // devicePairingData
                p.bytes(1, Data.bigEndian(device.registrationID))
                p.bytes(2, Data([Curve.keyType]))
                p.bytes(3, device.identityKey.publicKey)
                p.bytes(4, Data.bigEndian(device.signedPreKey.id, bytes: 3))
                p.bytes(5, device.signedPreKey.keyPair.publicKey)
                p.bytes(6, device.signedPreKey.signature)
                p.bytes(7, Hash.md5(Data(versionString.utf8)))
                p.bytes(8, deviceProps())
            }
            w.bool(33, false)
        }
        return w.data
    }
}
