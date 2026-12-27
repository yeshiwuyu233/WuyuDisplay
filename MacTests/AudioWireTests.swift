import XCTest

final class AudioWireTests: XCTestCase {
    func testSpeakerPacketRoundTrip() {
        let samples: [Int16] = [0, 1000, -1000, 32767, -32768, 42]
        let pcm = samples.withUnsafeBytes { Data($0) }
        let encoded = AudioWire.encodeSpeaker(sampleRate: 48_000, channels: 2, pcm: pcm)

        XCTAssertTrue(AudioWire.isSpeakerPacket(encoded))
        XCTAssertFalse(AudioWire.isMicPacket(encoded))

        let decoded = AudioWire.decode(encoded)
        XCTAssertEqual(decoded?.direction, .speaker)
        XCTAssertEqual(decoded?.sampleRate, 48_000)
        XCTAssertEqual(decoded?.channels, 2)
        XCTAssertEqual(decoded?.pcm, pcm)
    }

    func testMicPacketRoundTrip() {
        let samples: [Int16] = [12, -34, 56, -78]
        let pcm = samples.withUnsafeBytes { Data($0) }
        let encoded = AudioWire.encodeMic(sampleRate: 48_000, channels: 1, pcm: pcm)

        XCTAssertTrue(AudioWire.isMicPacket(encoded))
        XCTAssertFalse(AudioWire.isSpeakerPacket(encoded))

        let decoded = AudioWire.decode(encoded)
        XCTAssertEqual(decoded?.direction, .mic)
        XCTAssertEqual(decoded?.sampleRate, 48_000)
        XCTAssertEqual(decoded?.channels, 1)
        XCTAssertEqual(decoded?.pcm, pcm)
    }

    func testRejectsJSONAndVideoFramesAndMalformedAudio() {
        let json = Data(#"{"type":"ping","t":123}"#.utf8)
        XCTAssertFalse(AudioWire.isSpeakerPacket(json))
        XCTAssertFalse(AudioWire.isMicPacket(json))
        XCTAssertNil(AudioWire.decode(json))

        // Unaligned PCM length for stereo (3 bytes is not a multiple of 4)
        let badPCM = Data([1, 2, 3])
        let malformed = AudioWire.encodeSpeaker(sampleRate: 48_000, channels: 2, pcm: badPCM)
        XCTAssertNil(AudioWire.decode(malformed))

        // Unsupported sample rate
        let wrongRate = AudioWire.encodeMic(sampleRate: 44_100, channels: 1, pcm: Data([0, 0]))
        XCTAssertNil(AudioWire.decode(wrongRate))

        // Non-zero flags must be rejected
        var badFlags = AudioWire.encodeMic(sampleRate: 48_000, channels: 1, pcm: Data([0, 0]))
        badFlags[11] = 1
        XCTAssertNil(AudioWire.decode(badFlags))

        // Oversized duration (> 500 ms) must be rejected
        let tooLong = Data(count: 48_000 * 2) // 1.0 s mono
        XCTAssertNil(AudioWire.decode(AudioWire.encodeMic(sampleRate: 48_000, channels: 1, pcm: tooLong)))
    }

    func testLockFreeFloatRingHandlesWriteReadFlushAndCapacity() {
        let ring = LockFreeFloatRing(capacityPowerOfTwo: 16)
        let input: [Float] = [0.25, -0.5, 0.75, 1.0]
        input.withUnsafeBufferPointer { ring.write($0) }

        var out = [Float](repeating: 0, count: 6)
        out.withUnsafeMutableBufferPointer { dst in
            ring.read(into: dst.baseAddress!, frames: 6, channels: 1)
        }
        XCTAssertEqual(Array(out.prefix(4)), input)
        XCTAssertEqual(out[4], 0)
        XCTAssertEqual(out[5], 0)

        // Flush discards buffered samples so stale speech is never replayed
        input.withUnsafeBufferPointer { ring.write($0) }
        ring.requestFlush()
        out.withUnsafeMutableBufferPointer { dst in
            ring.read(into: dst.baseAddress!, frames: 4, channels: 1)
        }
        XCTAssertEqual(Array(out.prefix(4)), [0, 0, 0, 0])
    }

    func testDriverInstallShellCommandPassesShSyntaxCheck() throws {
        let cmd = VirtualMicSink.buildInstallShellCommand(
            sourcePath: "/Applications/Wuyu Display.app/Contents/Resources/WuyuAudio.driver"
        )
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-n", "-c", cmd]
        let stderr = Pipe()
        proc.standardError = stderr
        try proc.run()
        proc.waitUntilExit()
        let errText = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(proc.terminationStatus, 0, "Install shell script has syntax error: \(errText)")
    }
}
