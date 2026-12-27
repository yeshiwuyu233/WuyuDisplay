import AudioToolbox
import CoreAudio
import Foundation
import os

/// Captures the outgoing system mix without waiting for ScreenCaptureKit's
/// audio batching. The private aggregate device never becomes a system output.
@available(macOS 14.2, *)
final class SystemSpeakerTap {
    struct Chunk {
        let payload: Data
        let captureMs: Double
        let callbackMs: Double
        let frames: Int
        let audible: Bool
    }

    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var deviceID: AudioObjectID = kAudioObjectUnknown
    private var ioProc: AudioDeviceIOProcID?
    private var running = false

    init(deliver: @escaping (Chunk, @escaping () -> Void) -> Void) throws {
        do {
            try start(deliver: deliver)
        } catch {
            stop()
            throw error
        }
    }

    deinit { stop() }

    private func start(deliver: @escaping (Chunk, @escaping () -> Void) -> Void) throws {
        var pid = getpid()
        var process: AudioObjectID = kAudioObjectUnknown
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout.size(ofValue: process))
        try check(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                             UInt32(MemoryLayout.size(ofValue: pid)), &pid, &size, &process),
                  "find sender audio process")
        guard process != kAudioObjectUnknown else { throw Error.stage("find sender audio process", 0) }

        let tap = CATapDescription(stereoGlobalTapButExcludeProcesses: [process])
        tap.name = "Wuyu Display Speaker Capture"
        tap.isPrivate = true
        tap.muteBehavior = .unmuted
        try check(AudioHardwareCreateProcessTap(tap, &tapID), "create system audio tap")

        address.mSelector = kAudioTapPropertyFormat
        var format = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout.size(ofValue: format))
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format), "read tap format")
        guard format.mSampleRate == Double(AudioWire.standardSampleRate),
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0,
              format.mChannelsPerFrame == 2, format.mBytesPerFrame == 8 else {
            throw Error.stage("unsupported tap format (\(format.mSampleRate) Hz, \(format.mChannelsPerFrame) channels)", 0)
        }

        let device: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Wuyu Display Speaker Capture",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tap.uuid.uuidString]]
        ]
        try check(AudioHardwareCreateAggregateDevice(device as CFDictionary, &deviceID), "create private audio device")
        var bufferFrames: UInt32 = 256
        address.mSelector = kAudioDevicePropertyBufferFrameSize
        size = UInt32(MemoryLayout.size(ofValue: bufferFrames))
        _ = AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &bufferFrames)
        try check(AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &bufferFrames), "read device buffer size")

        // Never block the device waiting on the sender queue or grow an
        // unbounded batch of already-stale audio when it is busy with video.
        let slots = DispatchSemaphore(value: 4)
        let ioQueue = DispatchQueue(label: "wuyu.speaker-tap.io", qos: .userInteractive)
        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProc, deviceID, ioQueue) { _, input, inputTime, _, _ in
            let callbackNanos = AudioConvertHostTimeToNanos(mach_absolute_time())
            let captureNanos = AudioConvertHostTimeToNanos(inputTime.pointee.mHostTime)
            let callbackMs = Date().timeIntervalSince1970 * 1000
            let captureMs = inputTime.pointee.mFlags.contains(.hostTimeValid)
                ? callbackMs - (Double(callbackNanos) - Double(captureNanos)) / 1_000_000
                : callbackMs
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            guard buffers.count == 1, let buffer = buffers.first,
                  buffer.mNumberChannels == 2, let data = buffer.mData,
                  buffer.mDataByteSize > 0, buffer.mDataByteSize % 8 == 0,
                  slots.wait(timeout: .now()) == .success else { return }
            let frameCount = Int(buffer.mDataByteSize) / 8
            let samples = data.assumingMemoryBound(to: Float.self)
            var pcm = Data(count: frameCount * 4)
            var audible = false
            pcm.withUnsafeMutableBytes { raw in
                let out = raw.bindMemory(to: Int16.self)
                for index in out.indices {
                    let value = MacAudioExtractor.floatToInt16(samples[index])
                    out[index] = value.littleEndian
                    audible = audible || value > 2 || value < -2
                }
            }
            let payload = AudioWire.encodeSpeaker(channels: 2, pcm: pcm)
            deliver(Chunk(payload: payload, captureMs: captureMs, callbackMs: callbackMs,
                          frames: frameCount, audible: audible)) {
                slots.signal()
            }
        }, "attach audio device callback")
        guard let ioProc else { throw Error.stage("attach audio device callback", 0) }
        try check(AudioDeviceStart(deviceID, ioProc), "start private audio device")
        running = true
        Log.info("Core Audio speaker tap started with \(bufferFrames) frames per I/O buffer")
    }

    private func stop() {
        if let ioProc {
            if running { AudioDeviceStop(deviceID, ioProc) }
            AudioDeviceDestroyIOProcID(deviceID, ioProc)
            self.ioProc = nil
        }
        if deviceID != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(deviceID)
            deviceID = kAudioObjectUnknown
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = kAudioObjectUnknown
        }
    }

    private func check(_ status: OSStatus, _ action: String) throws {
        guard status == noErr else { throw Error.stage(action, status) }
    }

    enum Error: LocalizedError {
        case stage(String, OSStatus)

        var errorDescription: String? {
            switch self {
            case let .stage(action, status): return "\(action) (OSStatus \(status))"
            }
        }
    }
}
