import AppKit
import AudioToolbox
import CoreAudio
import CoreMedia
import Darwin
import Foundation

// MARK: - Mac System Audio (ScreenCaptureKit CMSampleBuffer -> Int16 PCM Wire Packet)

enum MacAudioExtractor {
    /// Convert a ScreenCaptureKit `.audio` CMSampleBuffer (Float32 or Int16,
    /// planar or interleaved, 48 kHz) into an `AudioWire` speaker packet.
    /// Explicitly bounds-checks every plane and keeps `blockBuffer` alive for
    /// the full duration of memory reads.
    static func encodeSpeakerPacket(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard CMSampleBufferIsValid(sampleBuffer),
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM else { return nil }
        let sampleRate = Int(asbd.mSampleRate.rounded())
        guard sampleRate == AudioWire.standardSampleRate else { return nil }

        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        let srcChannels = Int(asbd.mChannelsPerFrame)
        guard frameCount > 0, srcChannels >= 1 else { return nil }
        let outChannels = min(srcChannels, 2)

        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        guard !isBigEndian else { return nil }

        var neededSize = 0
        let probeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil)
        guard probeStatus == noErr || probeStatus == kCMSampleBufferError_BufferHasNoSampleSizes,
              neededSize >= MemoryLayout<AudioBufferList>.size else { return nil }

        let rawABL = UnsafeMutableRawPointer.allocate(
            byteCount: neededSize,
            alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawABL.deallocate() }
        let ablPtr = rawABL.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let fillStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: neededSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer)
        guard fillStatus == noErr else { return nil }

        return withExtendedLifetime(blockBuffer) {
            let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
            guard !buffers.isEmpty else { return nil }

            var pcm = Data(count: frameCount * outChannels * MemoryLayout<Int16>.size)
            let ok: Bool = pcm.withUnsafeMutableBytes { outRaw in
                let dst = outRaw.bindMemory(to: Int16.self)

                if isFloat && asbd.mBitsPerChannel == 32 {
                    if isNonInterleaved {
                        let bytesNeeded = frameCount * MemoryLayout<Float>.size
                        guard let ch0Data = buffers[0].mData,
                              Int(buffers[0].mDataByteSize) >= bytesNeeded else { return false }
                        let ch0 = ch0Data.assumingMemoryBound(to: Float.self)
                        if outChannels == 2 {
                            guard buffers.count >= 2,
                                  let ch1Data = buffers[1].mData,
                                  Int(buffers[1].mDataByteSize) >= bytesNeeded else { return false }
                            let ch1 = ch1Data.assumingMemoryBound(to: Float.self)
                            for i in 0..<frameCount {
                                dst[i * 2]     = floatToInt16(ch0[i])
                                dst[i * 2 + 1] = floatToInt16(ch1[i])
                            }
                        } else {
                            for i in 0..<frameCount {
                                dst[i] = floatToInt16(ch0[i])
                            }
                        }
                        return true
                    } else {
                        let bytesNeeded = frameCount * srcChannels * MemoryLayout<Float>.size
                        guard let data = buffers[0].mData,
                              Int(buffers[0].mDataByteSize) >= bytesNeeded else { return false }
                        let src = data.assumingMemoryBound(to: Float.self)
                        if outChannels == 2 {
                            for i in 0..<frameCount {
                                dst[i * 2]     = floatToInt16(src[i * srcChannels])
                                dst[i * 2 + 1] = floatToInt16(src[i * srcChannels + 1])
                            }
                        } else {
                            for i in 0..<frameCount {
                                dst[i] = floatToInt16(src[i * srcChannels])
                            }
                        }
                        return true
                    }
                } else if isSignedInt && asbd.mBitsPerChannel == 16 {
                    if isNonInterleaved {
                        let bytesNeeded = frameCount * MemoryLayout<Int16>.size
                        guard let ch0Data = buffers[0].mData,
                              Int(buffers[0].mDataByteSize) >= bytesNeeded else { return false }
                        let ch0 = ch0Data.assumingMemoryBound(to: Int16.self)
                        if outChannels == 2 {
                            guard buffers.count >= 2,
                                  let ch1Data = buffers[1].mData,
                                  Int(buffers[1].mDataByteSize) >= bytesNeeded else { return false }
                            let ch1 = ch1Data.assumingMemoryBound(to: Int16.self)
                            for i in 0..<frameCount {
                                dst[i * 2]     = ch0[i]
                                dst[i * 2 + 1] = ch1[i]
                            }
                        } else {
                            for i in 0..<frameCount {
                                dst[i] = ch0[i]
                            }
                        }
                        return true
                    } else {
                        let bytesNeeded = frameCount * srcChannels * MemoryLayout<Int16>.size
                        guard let data = buffers[0].mData,
                              Int(buffers[0].mDataByteSize) >= bytesNeeded else { return false }
                        let src = data.assumingMemoryBound(to: Int16.self)
                        if srcChannels == outChannels {
                            dst.baseAddress?.update(from: src, count: frameCount * outChannels)
                        } else {
                            for i in 0..<frameCount {
                                dst[i * outChannels] = src[i * srcChannels]
                                if outChannels == 2 {
                                    dst[i * 2 + 1] = src[i * srcChannels + 1]
                                }
                            }
                        }
                        return true
                    }
                }
                return false
            }
            guard ok else { return nil }
            return AudioWire.encodeSpeaker(sampleRate: sampleRate, channels: outChannels, pcm: pcm)
        }
    }

    @inline(__always)
    static func floatToInt16(_ x: Float) -> Int16 {
        guard x.isFinite else { return 0 }
        let clamped = max(-1.0, min(1.0, x))
        return Int16((clamped * 32767.0).rounded())
    }
}

// MARK: - Lock-Free SPSC Float Ring Buffer (Real-Time CoreAudio IOProc Safe)

/// Single-producer / single-consumer Float32 ring buffer with zero locks inside
/// the CoreAudio real-time IOProc callback.
final class LockFreeFloatRing {
    private let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeCursor: UnsafeMutablePointer<Int64>
    private let readCursor: UnsafeMutablePointer<Int64>
    private let flushEpoch: UnsafeMutablePointer<Int64>
    private var consumerObservedEpoch: Int64 = 0

    init(capacityPowerOfTwo: Int = 32_768) {
        precondition(capacityPowerOfTwo > 0 && (capacityPowerOfTwo & (capacityPowerOfTwo - 1)) == 0)
        self.capacity = capacityPowerOfTwo
        self.mask = capacityPowerOfTwo - 1
        self.storage = .allocate(capacity: capacityPowerOfTwo)
        self.storage.initialize(repeating: 0, count: capacityPowerOfTwo)
        self.writeCursor = .allocate(capacity: 1)
        self.writeCursor.initialize(to: 0)
        self.readCursor = .allocate(capacity: 1)
        self.readCursor.initialize(to: 0)
        self.flushEpoch = .allocate(capacity: 1)
        self.flushEpoch.initialize(to: 0)
    }

    deinit {
        storage.deallocate()
        writeCursor.deallocate()
        readCursor.deallocate()
        flushEpoch.deallocate()
    }

    /// Producer-only: pushes pre-converted Float32 samples without touching `readCursor`.
    func write(_ samples: UnsafeBufferPointer<Float>) {
        let w = OSAtomicAdd64Barrier(0, writeCursor)
        let r = OSAtomicAdd64Barrier(0, readCursor)
        let used = max(0, Int(w - r))
        let space = capacity - used
        guard space > 0 else { return }
        let count = min(samples.count, space)
        for i in 0..<count {
            storage[Int(w + Int64(i)) & mask] = samples[i]
        }
        OSMemoryBarrier()
        _ = OSAtomicAdd64Barrier(Int64(count), writeCursor)
    }

    /// Consumer-only (CoreAudio RT IOProc): never allocates, never blocks, never writes `writeCursor`.
    func read(into dst: UnsafeMutablePointer<Float>, frames: Int, channels: Int) {
        let epoch = OSAtomicAdd64Barrier(0, flushEpoch)
        let w = OSAtomicAdd64Barrier(0, writeCursor)
        var r = OSAtomicAdd64Barrier(0, readCursor)

        if epoch != consumerObservedEpoch {
            consumerObservedEpoch = epoch
            let delta = w - r
            if delta != 0 { _ = OSAtomicAdd64Barrier(delta, readCursor) }
            memset(dst, 0, frames * channels * MemoryLayout<Float>.size)
            return
        }

        var avail = Int(w - r)
        if avail <= 0 {
            memset(dst, 0, frames * channels * MemoryLayout<Float>.size)
            return
        }
        // Trim excess latency on the consumer side (~100 ms max -> 40 ms live edge).
        if avail > 4800 {
            let skip = Int64(avail - 1920)
            r += skip
            _ = OSAtomicAdd64Barrier(skip, readCursor)
            avail = 1920
        }

        let toRead = min(avail, frames)
        if channels == 1 {
            for i in 0..<toRead {
                dst[i] = storage[Int(r + Int64(i)) & mask]
            }
            if toRead < frames {
                memset(dst.advanced(by: toRead), 0, (frames - toRead) * MemoryLayout<Float>.size)
            }
        } else {
            for i in 0..<toRead {
                let s = storage[Int(r + Int64(i)) & mask]
                for c in 0..<channels { dst[i * channels + c] = s }
            }
            if toRead < frames {
                memset(dst.advanced(by: toRead * channels), 0, (frames - toRead) * channels * MemoryLayout<Float>.size)
            }
        }
        OSMemoryBarrier()
        _ = OSAtomicAdd64Barrier(Int64(toRead), readCursor)
    }

    /// Request the consumer to discard any queued stale audio on next read.
    func requestFlush() {
        _ = OSAtomicIncrement64Barrier(flushEpoch)
    }
}

// MARK: - Virtual Microphone Sink (feeds WuyuAudio.driver hidden output sink)

/// Feeds incoming iPad microphone PCM packets into `WuyuAudio.driver`'s hidden
/// output sink (`com.wuyu.display.mic.sink`), which loops them directly to the
/// visible virtual input device `Wuyu Display Mic` (`com.wuyu.display.mic`).
final class VirtualMicSink {
    static let sinkUID = "com.wuyu.display.mic.sink"
    static let micUID = "com.wuyu.display.mic"
    static let expectedDriverBundleID = "com.wuyu.display.audio.driver"
    static var supportsBundledDriver: Bool {
        #if arch(arm64)
        true
        #else
        false
        #endif
    }

    static let installedDriverPath = "/Library/Audio/Plug-Ins/HAL/WuyuAudio.driver"

    /// True when both the visible mic and hidden sink from `WuyuAudio.driver` are loaded by `coreaudiod`.
    static var isDriverAvailable: Bool {
        deviceID(forUID: sinkUID) != kAudioObjectUnknown
            && deviceID(forUID: micUID) != kAudioObjectUnknown
    }

    /// Read the visible input device. The hidden output sink has its own
    /// running state, so forwarding audio cannot keep demand active.
    static var hasActiveInputClients: Bool {
        let device = deviceID(forUID: micUID)
        guard device != kAudioObjectUnknown else { return false }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &running) == noErr
            && running != 0
    }

    /// Build the exact POSIX shell command used to atomically install the HAL
    /// driver. Exposed as a pure helper so unit tests validate its syntax via `sh -n`.
    static func buildInstallShellCommand(sourcePath: String) -> String {
        let escapedSrc = sourcePath.replacingOccurrences(of: "'", with: "'\\''")
        let halDir = "/Library/Audio/Plug-Ins/HAL"
        let dst = installedDriverPath
        let staging = "\(halDir)/.WuyuAudio.driver.staging"
        let backup = "\(halDir)/.WuyuAudio.driver.backup"
        return """
        set -eu
        mkdir -p '\(halDir)'
        rm -rf '\(staging)' '\(backup)'
        cp -R '\(escapedSrc)' '\(staging)'
        xattr -cr '\(staging)' 2>/dev/null || true
        chmod -R 755 '\(staging)'
        chown -R root:wheel '\(staging)'
        if [ -e '\(dst)' ]; then
          mv '\(dst)' '\(backup)'
        fi
        if ! mv '\(staging)' '\(dst)'; then
          if [ -e '\(backup)' ]; then
            mv '\(backup)' '\(dst)'
          fi
          exit 1
        fi
        rm -rf '\(backup)'
        killall coreaudiod 2>/dev/null || launchctl kickstart -kp system/com.apple.audio.coreaudiod
        """
    }

    /// Atomically install the app-bundled `WuyuAudio.driver` into `/Library/Audio/Plug-Ins/HAL/`
    /// with rollback preservation and explicit error propagation.
    @MainActor
    static func installBundledDriver() -> Result<Void, Error> {
        guard supportsBundledDriver else {
            return .failure(NSError(domain: "WuyuAudio", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "内置麦克风驱动需要 Apple 芯片。",
            ]))
        }
        guard let sourceURL = Bundle.main.resourceURL?.appendingPathComponent("WuyuAudio.driver"),
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            return .failure(NSError(domain: "WuyuAudio", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "未在 Wuyu Display.app 资源目录内找到 WuyuAudio.driver",
            ]))
        }
        // Verify embedded bundle identity before escalating privileges.
        let plistURL = sourceURL.appendingPathComponent("Contents/Info.plist")
        guard let plist = NSDictionary(contentsOf: plistURL),
              (plist["CFBundleIdentifier"] as? String) == expectedDriverBundleID else {
            return .failure(NSError(domain: "WuyuAudio", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "内置驱动 Bundle ID 校验失败，已中止安装。",
            ]))
        }
        // Verify embedded bundle code signature before privileged copy.
        let verify = Process()
        verify.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verify.arguments = ["--verify", "--deep", "--strict", sourceURL.path]
        do {
            try verify.run()
            verify.waitUntilExit()
            guard verify.terminationStatus == 0 else {
                return .failure(NSError(domain: "WuyuAudio", code: 5, userInfo: [
                    NSLocalizedDescriptionKey: "内置驱动签名校验失败，已中止安装。",
                ]))
            }
        } catch {
            return .failure(error)
        }

        let cmd = buildInstallShellCommand(sourcePath: sourceURL.path)
        // Preserve newlines cleanly inside AppleScript string literal (avoid `then;` bugs).
        let escapedAS = cmd
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        let appleScriptSource = "do shell script \"\(escapedAS)\" with administrator privileges"

        var errorDict: NSDictionary?
        guard let script = NSAppleScript(source: appleScriptSource) else {
            return .failure(NSError(domain: "WuyuAudio", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "无法创建管理员安装脚本。",
            ]))
        }
        script.executeAndReturnError(&errorDict)
        if let errorDict {
            let message = (errorDict[NSAppleScript.errorMessage] as? String) ?? "驱动安装已取消或失败。"
            return .failure(NSError(domain: "WuyuAudio", code: 2, userInfo: [
                NSLocalizedDescriptionKey: message,
            ]))
        }
        return .success(())
    }

    private let ring = LockFreeFloatRing(capacityPowerOfTwo: 32_768)
    /// Serializes all start/stop lifecycle transitions and producer writes so
    /// disconnect during `AudioDeviceStart` can never strand a live IOProc.
    private let lifecycleQueue = DispatchQueue(label: "wuyu.mic.sink.lifecycle")
    private var deviceID: AudioDeviceID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private var running = false
    private var acceptingPackets = false
    private var loggedMissingDriver = false
    private var scratchFloat = [Float]()

    deinit {
        stopSync()
    }

    func push(_ packet: AudioWire.Packet) {
        guard packet.direction == .mic, packet.sampleRate == AudioWire.standardSampleRate else { return }
        lifecycleQueue.async { [weak self] in
            guard let self, self.acceptingPackets else { return }
            self.ensureStartedOnQueue()
            guard self.running else { return }

            let channels = max(1, packet.channels)
            let sampleCount = packet.pcm.count / (channels * MemoryLayout<Int16>.size)
            guard sampleCount > 0 else { return }

            if self.scratchFloat.count < sampleCount {
                self.scratchFloat = [Float](repeating: 0, count: sampleCount)
            }
            packet.pcm.withUnsafeBytes { raw in
                let samples = raw.bindMemory(to: Int16.self)
                if channels == 2 {
                    for i in 0..<sampleCount {
                        let l = Float(samples[i * 2]) / 32768.0
                        let r = Float(samples[i * 2 + 1]) / 32768.0
                        self.scratchFloat[i] = (l + r) * 0.5
                    }
                } else {
                    for i in 0..<sampleCount {
                        self.scratchFloat[i] = Float(samples[i]) / 32768.0
                    }
                }
            }
            self.scratchFloat.withUnsafeBufferPointer { buf in
                let slice = UnsafeBufferPointer(start: buf.baseAddress, count: sampleCount)
                self.ring.write(slice)
            }
        }
    }

    func resume() {
        lifecycleQueue.async { [weak self] in
            self?.acceptingPackets = true
        }
    }

    func stop() {
        lifecycleQueue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func stopSync() {
        lifecycleQueue.sync {
            stopOnQueue()
        }
    }

    private func stopOnQueue() {
        acceptingPackets = false
        ring.requestFlush()
        guard running else { return }
        let dev = deviceID
        let proc = ioProcID
        running = false
        deviceID = kAudioObjectUnknown
        ioProcID = nil
        if dev != kAudioObjectUnknown, let proc {
            AudioDeviceStop(dev, proc)
            AudioDeviceDestroyIOProcID(dev, proc)
        }
    }

    private func ensureStartedOnQueue() {
        guard !running, acceptingPackets else { return }
        let dev = Self.deviceID(forUID: Self.sinkUID)
        guard dev != kAudioObjectUnknown else {
            if !loggedMissingDriver {
                loggedMissingDriver = true
                Log.info("virtual mic sink (\(Self.sinkUID)) not found — install WuyuAudio.driver to enable iPad microphone")
            }
            return
        }

        ring.requestFlush()
        let ringRef = self.ring
        var procID: AudioDeviceIOProcID?
        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, dev, nil) { _, _, _, outOutputData, _ in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: outOutputData))
            guard let first = buffers.first, let mData = first.mData else { return }
            let channels = max(1, Int(first.mNumberChannels))
            let frames = Int(first.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            guard frames > 0 else { return }
            let dst = mData.assumingMemoryBound(to: Float.self)
            ringRef.read(into: dst, frames: frames, channels: channels)
        }

        guard status == noErr, let procID else {
            Log.info("virtual mic sink CreateIOProc failed: \(status)")
            return
        }
        let startStatus = AudioDeviceStart(dev, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(dev, procID)
            Log.info("virtual mic sink AudioDeviceStart failed: \(startStatus)")
            return
        }

        deviceID = dev
        ioProcID = procID
        running = true
        loggedMissingDriver = false
        Log.info("virtual mic sink started (device \(dev) -> Wuyu Display Mic)")
    }

    static func deviceID(forUID uid: String) -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfUID: CFString = uid as CFString
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &cfUID) { uidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &size,
                &deviceID
            )
        }
        return status == noErr ? deviceID : kAudioObjectUnknown
    }
}

// MARK: - Shared Mac Speaker Mute Coordinator (safe across sessions & device changes)

final class MacOutputMuter {
    static let shared = MacOutputMuter()

    private let lock = NSLock()
    private var activeTokens = Set<UUID>()
    private var mutedDevice: AudioDeviceID = kAudioObjectUnknown
    private var weAppliedMute = false

    private init() {}

    func setMuted(_ shouldMute: Bool, token: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if shouldMute {
            activeTokens.insert(token)
            applyMuteLocked()
        } else {
            activeTokens.remove(token)
            if activeTokens.isEmpty {
                restoreLocked()
            }
        }
    }

    func release(token: UUID) {
        setMuted(false, token: token)
    }

    private func applyMuteLocked() {
        let current = defaultOutputDevice()
        guard current != kAudioObjectUnknown else { return }
        if mutedDevice != kAudioObjectUnknown && mutedDevice != current {
            restoreLocked()
        }
        guard mutedDevice == kAudioObjectUnknown else { return }
        if let old = getMute(device: current), old == 0 {
            if setMute(device: current, muted: 1) {
                mutedDevice = current
                weAppliedMute = true
            }
        }
    }

    private func restoreLocked() {
        guard mutedDevice != kAudioObjectUnknown else { return }
        if weAppliedMute {
            _ = setMute(device: mutedDevice, muted: 0)
        }
        mutedDevice = kAudioObjectUnknown
        weAppliedMute = false
    }

    private func defaultOutputDevice() -> AudioDeviceID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dev: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev)
        return status == noErr ? dev : kAudioObjectUnknown
    }

    private func getMute(device: AudioDeviceID) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(device, &addr) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private func setMute(device: AudioDeviceID, muted: UInt32) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var value = muted
        return AudioObjectSetPropertyData(device, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }
}
