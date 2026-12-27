import AVFoundation
import Foundation

/// The USB speaker's render queue. The network thread writes PCM, and the
/// audio callback pulls exactly one hardware render quantum without waiting.
final class USBSpeakerBuffer {
    private static let framesPerMillisecond = AudioWire.standardSampleRate / 1_000
    private static let capacity = 5_760
    private static let minimum = 256
    private static let maximum = 1_536
    private static let bufferStep = 128
    private static let recoveryHold: Double = 8
    private static let reductionInterval: Double = 4
    private static let fadeFrames = 48

    private struct Frame {
        var sample: SIMD2<Float> = .zero
        var arrival: Double = 0
        var captureLag: Double = -1
    }

    struct Measurement {
        var playout: Double = 0
        var captureToRender: Double = -1
    }

    private let lock = NSLock()
    private var frames = [Frame](repeating: Frame(), count: capacity)
    private var head = 0
    private var count = 0
    private var quantum = minimum
    private var target = minimum
    private var playing = false
    private var nextReduction: Double = 0
    private var lastArrival: Double = 0
    private var lastPacketFrames = 0
    private var recentLateFrames = 0
    private var arrivalGap: Double = 0
    private var lastSample: SIMD2<Float> = .zero
    private var fadeFrom: SIMD2<Float> = .zero
    private var fadeRemaining = 0
    private var underruns = 0
    private var trimmedFrames = 0

    // Preallocated so the render callback never grows an array.
    private var measurements = [Measurement](repeating: Measurement(), count: 768)
    private var measurementCount = 0
    private var reportStart: Double = 0

    func append(_ packet: AudioWire.Packet, arrival: Double, captureLag: Double?, trace: Bool) {
        let channels = packet.channels
        guard channels == 1 || channels == 2 else { return }
        let incoming = packet.pcm.count / (channels * MemoryLayout<Int16>.size)
        guard incoming > 0 else { return }

        lock.lock()
        defer { lock.unlock() }
        if lastArrival > 0 {
            let gap = arrival - lastArrival
            arrivalGap = max(arrivalGap, gap * 1_000)
            // Learn the extra reserve required by gaps beyond a packet's
            // expected duration. Let short network bursts settle before
            // lowering the buffer or trimming their queued audio again.
            if gap > 0.25 {
                target = Self.minimum
                recentLateFrames = 0
                nextReduction = arrival + Self.reductionInterval
            } else {
                let delayedFrames = Int(gap * Double(AudioWire.standardSampleRate)) - lastPacketFrames
                if delayedFrames >= quantum {
                    recentLateFrames = min(Self.maximum, max(recentLateFrames, delayedFrames))
                    target = max(target, recentLateFrames)
                    nextReduction = arrival + Self.recoveryHold
                }
            }
        }
        lastArrival = arrival
        lastPacketFrames = incoming
        if nextReduction == 0 { nextReduction = arrival + Self.reductionInterval }

        let desired = max(target, quantum)
        // Retain one render quantum of scheduling headroom. Discard stale
        // samples only if the queue grows another full quantum beyond it.
        let retained = desired + quantum
        let limit = min(Self.capacity, retained + quantum)
        let skip = count + incoming > limit ? max(0, count + incoming - retained) : 0
        let discarded = min(count, skip)
        head = (head + discarded) % Self.capacity
        count -= discarded
        let firstFrame = skip - discarded
        if skip > 0 {
            trimmedFrames += skip
            startFade()
        }
        packet.pcm.withUnsafeBytes { raw in
            let pcm = raw.bindMemory(to: Int16.self)
            var tail = (head + count) % Self.capacity
            for i in firstFrame..<incoming {
                let left = Float(pcm[i * channels]) / 32_768
                let right = channels == 2 ? Float(pcm[i * 2 + 1]) / 32_768 : left
                frames[tail] = Frame(sample: SIMD2(left, right),
                                     arrival: trace && i == firstFrame ? arrival : 0,
                                     captureLag: trace && i == firstFrame ? captureLag ?? -1 : -1)
                tail += 1
                if tail == Self.capacity { tail = 0 }
            }
        }
        count += incoming - firstFrame
    }

    func render(_ frameCount: Int, into output: UnsafeMutablePointer<AudioBufferList>) {
        let buffers = UnsafeMutableAudioBufferListPointer(output)
        guard buffers.count == 2,
              let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
              let right = buffers[1].mData?.assumingMemoryBound(to: Float.self),
              lock.try() else {
            for buffer in buffers {
                if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            }
            return
        }
        defer { lock.unlock() }

        quantum = min(Self.maximum, max(Self.minimum, frameCount))
        if !playing && count >= max(target, frameCount) {
            playing = true
            startFade()
        }
        let now = playing ? ProcessInfo.processInfo.systemUptime : 0
        let available = playing ? min(frameCount, count) : 0
        if playing && available < frameCount {
            underruns += 1
            playing = false
            target = min(Self.maximum, max(target + Self.bufferStep, quantum + Self.bufferStep))
            nextReduction = now + Self.recoveryHold
        } else if playing && now >= nextReduction {
            recentLateFrames = max(0, recentLateFrames - Self.bufferStep)
            target = max(Self.minimum, recentLateFrames, target - Self.bufferStep)
            nextReduction = now + Self.reductionInterval
        }

        for i in 0..<frameCount {
            var sample: SIMD2<Float> = .zero
            if i < available {
                let frame = frames[head]
                head += 1
                if head == Self.capacity { head = 0 }
                sample = frame.sample
                if frame.arrival > 0, measurementCount < measurements.count {
                    let delay = (now - frame.arrival) * 1_000 + Double(i) / Double(Self.framesPerMillisecond)
                    measurements[measurementCount] = Measurement(
                        playout: delay,
                        captureToRender: frame.captureLag >= 0 ? frame.captureLag + delay : -1
                    )
                    measurementCount += 1
                }
            } else if i == available && now != 0 {
                startFade()
            }
            if fadeRemaining > 0 {
                let ratio = Float(fadeRemaining) / Float(Self.fadeFrames)
                sample = sample * (1 - ratio) + fadeFrom * ratio
                fadeRemaining -= 1
            }
            lastSample = sample
            left[i] = sample.x
            right[i] = sample.y
        }
        count -= available
    }

    private func startFade() {
        fadeFrom = lastSample
        fadeRemaining = Self.fadeFrames
    }

    func reset() {
        lock.lock()
        head = 0
        count = 0
        playing = false
        target = Self.minimum
        lastArrival = 0
        lastPacketFrames = 0
        recentLateFrames = 0
        nextReduction = 0
        lastSample = .zero
        fadeRemaining = 0
        measurementCount = 0
        reportStart = 0
        arrivalGap = 0
        underruns = 0
        trimmedFrames = 0
        lock.unlock()
    }

    var bufferedMilliseconds: Int {
        lock.lock()
        defer { lock.unlock() }
        return count / Self.framesPerMillisecond
    }

    func report(at now: Double) -> (samples: [Measurement], underruns: Int, trimmed: Int, target: Double, gap: Double)? {
        lock.lock()
        defer { lock.unlock() }
        if reportStart == 0 { reportStart = now }
        guard now - reportStart >= 2, measurementCount > 0 else { return nil }
        let samples = Array(measurements.prefix(measurementCount))
        let gap = arrivalGap
        measurementCount = 0
        arrivalGap = 0
        reportStart = now
        return (samples, underruns, trimmedFrames, Double(target) / Double(Self.framesPerMillisecond), gap)
    }
}
