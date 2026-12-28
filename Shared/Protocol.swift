// Compiled into BOTH the Mac and iOS targets (see project.yml `sources`).
// Keep this Foundation-only so it stays platform-neutral.

import Foundation

/// The wire-protocol contract between the two apps, decoupled from the app's
/// marketing version. See COMPATIBILITY.md.
///
/// Bumped only when the wire changes, not every release, so UI-only releases
/// never trigger a compatibility event. A peer that advertises no version is
/// protocol 1 — that's every install in the field that predates the handshake.
enum WireProtocol {
    /// The protocol version this build speaks.
    static let version = 3

    /// Protocol version that introduced Apple Pencil / proximity wire messages.
    /// Peers below this get pencil input as legacy `touch` events.
    static let pencilWireVersion = 3

    /// Oldest peer protocol version this build still supports. Stays at 1
    /// (support everything) until a deliberate two-phase breaking change
    /// raises it — raising this is what turns "peer too old" into a hard gate.
    static let minSupportedPeer = 1

    /// A peer that advertises no `pv` is defined as protocol 1.
    static let assumedWhenAbsent = 1
}

/// Control-message `type` strings introduced with the handshake. The pre-
/// existing types (`hello`, `ping`, `pong`, `touch`, …) stay inline for now to
/// keep this change additive and low-risk; unify later if we do a wider pass.
enum WireMessage {
    static let welcome = "welcome"                  // Mac -> phone: Mac's pv + min supported
    static let updateRequired = "updateRequired"    // Mac -> phone: peer is below the Mac's floor
    static let sleeping = "sleeping"                // phone -> Mac: device locked, reconnect on wake
    static let closing = "closing"                  // phone -> Mac: app quit, end the session for good
    static let streamConfig = "streamConfig"        // Mac -> receiver: selected video operating point
    static let power = "power"                      // Mac -> receiver: shut down (PROTOCOL.md 6.6)

    // Input portal (PROTOCOL.md 6.8): the sender's mouse and keyboard on
    // the receiving computer's own desktop.
    static let portal = "portal"                    // receiver -> Mac: edges with desktop beyond
    static let portalEnter = "portalEnter"          // receiver -> Mac: pointer back in the video
    static let portalAlive = "portalAlive"          // receiver -> Mac: heartbeat while driven
    static let portalLeave = "portalLeave"          // Mac -> receiver: pointer left the video
    static let portalMove = "portalMove"            // Mac -> receiver: pointer travel
    static let portalButton = "portalButton"        // Mac -> receiver: mouse button
    static let portalScroll = "portalScroll"        // Mac -> receiver: scroll wheel
    static let portalKey = "portalKey"              // Mac -> receiver: key or modifier
    static let portalGesture = "portalGesture"      // Mac -> receiver: trackpad gesture
    static let portalCancel = "portalCancel"        // Mac -> receiver: sender took its input back

    // Receiver hardware keyboard & trackpad input (iPad Magic Keyboard -> Mac).
    static let key = "key"                          // receiver -> Mac: HID key down/up + modifiers
    static let keyReset = "keyReset"                // receiver -> Mac: release all held keys/modifiers
    static let relativePointer = "relativePointer"  // receiver -> Mac: desktop pointer deltas and buttons
    static let pointer = "pointer"                  // receiver -> Mac: indirect pointer move/click/drag

    // Audio settings on the main control connection.
    static let audioConfig = "audioConfig"          // Mac -> receiver: speaker / mic enable flags
    static let iPadOnlyDisplay = "iPadOnlyDisplay"          // receiver -> Mac: request exclusive iPad display
    static let iPadOnlyDisplayStatus = "iPadOnlyDisplayStatus"  // Mac -> receiver: resulting state
    static let audioSet = "audioSet"                // receiver -> Mac: request one switch change
}

enum AudioChannel: String {
    case speaker, mic
}

/// Platform-neutral modifier bitmask carried on receiver->Mac `key`, `pointer`,
/// and `scroll` control messages so iPadOS and macOS share one wire contract.
enum RemoteModifiers {
    static let shift: UInt64     = 1 << 0
    static let control: UInt64   = 1 << 1
    static let alternate: UInt64 = 1 << 2
    static let command: UInt64   = 1 << 3
    static let capsLock: UInt64  = 1 << 4
}

/// What a `power` message asks the receiver to do (PROTOCOL.md 6.6). The
/// wire says what, each receiver platform decides how.
enum PowerAction: String, CaseIterable {
    case shutdown
}

/// One receiver-supported operating envelope. Every non-nil limit in an
/// entry applies together; multiple entries for the same codec are alternatives.
/// Codec names stay strings so older builds can ignore future codecs.
struct VideoCapability: Codable, Equatable {
    let codec: String
    let maxWidth: Int?
    let maxHeight: Int?
    let maxFrameRate: Int?
    let maxPixelsPerSecond: Int?

    init(codec: String, maxWidth: Int? = nil, maxHeight: Int? = nil,
         maxFrameRate: Int? = nil, maxPixelsPerSecond: Int? = nil) {
        self.codec = codec
        self.maxWidth = maxWidth
        self.maxHeight = maxHeight
        self.maxFrameRate = maxFrameRate
        self.maxPixelsPerSecond = maxPixelsPerSecond
    }
}

/// Check a candidate's first framed response before it can replace a session.
enum StreamCandidateFrame {
    static let maximumLength = 16 * 1024 * 1024
    static let proofLimit = 32 * 1024

    static func payloadLength(_ header: Data) -> Int? {
        guard header.count == 4 else { return nil }
        let length = header.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
        return (1...maximumLength).contains(length) ? length : nil
    }

    static func isSenderResponse(_ prefix: Data, payloadLength: Int) -> Bool {
        guard prefix.count == min(payloadLength, proofLimit) else { return false }
        if isVideoPrefix(prefix) { return true }
        if prefix.first == UInt8(ascii: "{"),
           let end = prefix.prefix(256).firstIndex(of: UInt8(ascii: "}")) {
            let afterMetadata = prefix.index(after: end)
            if isVideoPrefix(prefix[afterMetadata...]),
               let metadata = (try? JSONSerialization.jsonObject(with: Data(prefix[...end]))) as? [String: Any],
               metadata["cap"] is NSNumber, metadata["snd"] is NSNumber {
                return true
            }
        }

        guard prefix.count == payloadLength else { return false }
        if AudioWire.isSpeakerPacket(prefix) { return AudioWire.decode(prefix) != nil }
        guard let obj = (try? JSONSerialization.jsonObject(with: prefix)) as? [String: Any],
              let type = obj["type"] as? String else { return false }
        switch type {
        case WireMessage.welcome, WireMessage.streamConfig, WireMessage.audioConfig,
             WireMessage.updateRequired, "cursorImg", "ping", "pong", "cursor", "speakerTiming":
            return true
        default:
            return false
        }
    }

    private static func isVideoPrefix(_ data: Data) -> Bool {
        let start: Int
        if data.starts(with: [0, 0, 0, 1]) { start = 4 }
        else if data.starts(with: [0, 0, 1]) { start = 3 }
        else { return false }
        guard data.count > start else { return false }
        let index = data.index(data.startIndex, offsetBy: start)
        let header = data[index]
        guard header & 0x80 == 0 else { return false }
        if (1...23).contains(header & 0x1f) { return true }
        return (32...34).contains((header >> 1) & 0x3f) && data.count > start + 1
            && data[data.index(after: index)] & 0x07 != 0
    }

}
