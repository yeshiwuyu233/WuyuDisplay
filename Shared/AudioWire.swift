// Compiled into BOTH Mac and iOS targets (see project.yml `sources`).
// Compact binary PCM packet framing for low-latency bidirectional audio:
//   - "WYAU" (Mac -> iPad speaker): 48 kHz stereo Int16 interleaved PCM
//   - "WYMC" (iPad -> Mac mic):     48 kHz mono   Int16 PCM
//
// Wire layout inside the standard 4-byte length-prefixed frame:
//   [0..3]   4-byte ASCII magic ("WYAU" or "WYMC")
//   [4..7]   sampleRate (UInt32 big-endian, fixed 48000 for v1)
//   [8..9]   channels   (UInt16 big-endian, 1 or 2)
//   [10..11] flags      (UInt16 big-endian, must be 0 = signed 16-bit LE interleaved PCM)
//   [12..]   PCM payload bytes (non-empty, multiple of channels * 2, <= 500 ms)

import Foundation

enum AudioWire {
    static let headerSize = 12
    static let standardSampleRate = 48_000
    static let maxPacketDurationSeconds = 0.5
    static let speakerMagic: [UInt8] = [0x57, 0x59, 0x41, 0x55] // "WYAU"
    static let micMagic: [UInt8]     = [0x57, 0x59, 0x4D, 0x43] // "WYMC"

    enum Direction: Equatable {
        case speaker
        case mic
    }

    struct Packet: Equatable {
        let direction: Direction
        let sampleRate: Int
        let channels: Int
        let pcm: Data
    }

    static func isSpeakerPacket(_ data: Data) -> Bool {
        hasMagic(data, speakerMagic)
    }

    static func isMicPacket(_ data: Data) -> Bool {
        hasMagic(data, micMagic)
    }

    static func encodeSpeaker(sampleRate: Int = standardSampleRate, channels: Int, pcm: Data) -> Data {
        encode(magic: speakerMagic, sampleRate: sampleRate, channels: channels, pcm: pcm)
    }

    static func encodeMic(sampleRate: Int = standardSampleRate, channels: Int, pcm: Data) -> Data {
        encode(magic: micMagic, sampleRate: sampleRate, channels: channels, pcm: pcm)
    }

    static func decode(_ data: Data) -> Packet? {
        guard data.count >= headerSize else { return nil }
        let direction: Direction
        if isSpeakerPacket(data) {
            direction = .speaker
        } else if isMicPacket(data) {
            direction = .mic
        } else {
            return nil
        }

        let sr = data.withUnsafeBytes { raw -> UInt32 in
            UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
        }
        let ch = data.withUnsafeBytes { raw -> UInt16 in
            UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt16.self))
        }
        let flags = data.withUnsafeBytes { raw -> UInt16 in
            UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 10, as: UInt16.self))
        }
        // Only flags == 0 (signed 16-bit LE PCM) and 48 kHz are supported in v1.
        guard flags == 0, Int(sr) == standardSampleRate, ch == 1 || ch == 2 else { return nil }
        let pcm = data.subdata(in: headerSize..<data.count)
        let bytesPerFrame = Int(ch) * MemoryLayout<Int16>.size
        let maxBytes = Int(Double(standardSampleRate) * maxPacketDurationSeconds) * bytesPerFrame
        guard !pcm.isEmpty, pcm.count <= maxBytes, pcm.count % bytesPerFrame == 0 else { return nil }
        return Packet(direction: direction, sampleRate: Int(sr), channels: Int(ch), pcm: pcm)
    }

    private static func hasMagic(_ data: Data, _ magic: [UInt8]) -> Bool {
        guard data.count >= headerSize else { return false }
        return data.withUnsafeBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            return p[0] == magic[0] && p[1] == magic[1] && p[2] == magic[2] && p[3] == magic[3]
        }
    }

    private static func encode(magic: [UInt8], sampleRate: Int, channels: Int, pcm: Data) -> Data {
        var out = Data(capacity: headerSize + pcm.count)
        out.append(contentsOf: magic)
        var sr = UInt32(sampleRate).bigEndian
        var ch = UInt16(channels).bigEndian
        var flags = UInt16(0).bigEndian
        out.append(Data(bytes: &sr, count: 4))
        out.append(Data(bytes: &ch, count: 2))
        out.append(Data(bytes: &flags, count: 2))
        out.append(pcm)
        return out
    }
}
