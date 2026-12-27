import AVFoundation
import Darwin
import Foundation

/// Live audio telemetry snapshot surfaced in the iPad Developer Mode HUD.
struct AudioTelemetry: Equatable {
    var speakerActive = false
    var micActive = false
    var voiceProcessingActive = false
    var speakerBufferedMs = 0
    var speakerDropped = 0
    var routeRestarts = 0
    var routeName = "iPad"
}

/// Bidirectional iPad audio engine for Wuyu Display:
/// - Plays Mac system audio (`WYAU`, 48 kHz stereo Int16 PCM) on the iPad speakers.
/// - Captures iPad microphone audio (resampled to 48 kHz mono Int16 PCM, `WYMC`)
///   and forwards it to the Mac's `Wuyu Display Mic`.
///
/// Hardened lifecycle:
/// - Per-generation capture state + AudioBufferList stride-safe copying.
/// - Debounced route/engine-configuration recovery (no AirPods rebuild storms).
/// - Generation-tagged playback buffer accounting + real AEC status telemetry.
final class IPadAudioEngine {
    /// Called on a serial capture queue with an encoded `AudioWire` mic packet
    /// plus the session generation that produced it.
    var onMicPacket: ((Data, UInt64) -> Void)?

    private final class MicCaptureState {
        private static let slotCount = 8
        private static let framesPerSlot: AVAudioFrameCount = 4096

        private let generation: UInt64
        private let converter: AVAudioConverter
        private let targetFormat: AVAudioFormat
        private let chunkBytes: Int
        private let emit: (Data, UInt64) -> Void
        private let slots: [AVAudioPCMBuffer]
        private let readIndex: UnsafeMutablePointer<Int64>
        private let writeIndex: UnsafeMutablePointer<Int64>
        private let ready: DispatchSourceUserDataAdd
        private var accumulated = Data()

        init?(generation: UInt64, inputFormat: AVAudioFormat, targetFormat: AVAudioFormat,
              chunkBytes: Int, emit: @escaping (Data, UInt64) -> Void) {
            guard let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else { return nil }
            var slots: [AVAudioPCMBuffer] = []
            for _ in 0..<Self.slotCount {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat,
                                                    frameCapacity: Self.framesPerSlot) else { return nil }
                slots.append(buffer)
            }
            self.generation = generation
            self.converter = converter
            self.targetFormat = targetFormat
            self.chunkBytes = chunkBytes
            self.emit = emit
            self.slots = slots
            readIndex = .allocate(capacity: 1)
            writeIndex = .allocate(capacity: 1)
            readIndex.initialize(to: 0)
            writeIndex.initialize(to: 0)
            ready = DispatchSource.makeUserDataAddSource(
                queue: DispatchQueue(label: "wuyu.ipad.mic.encode", qos: .userInteractive))
            ready.setEventHandler { [weak self] in self?.drain() }
            ready.activate()
        }

        deinit {
            cancel()
            readIndex.deallocate()
            writeIndex.deallocate()
        }

        func cancel() {
            ready.cancel()
        }

        /// The hardware callback only copies into preallocated slots. Packet
        /// conversion, allocation, and transport run on the encode queue.
        func capture(frames: AVAudioFrameCount, buffers: UnsafePointer<AudioBufferList>) {
            guard frames > 0, frames <= Self.framesPerSlot else { return }
            let w = OSAtomicAdd64Barrier(0, writeIndex)
            let r = OSAtomicAdd64Barrier(0, readIndex)
            guard w - r < Self.slotCount else { return }
            let index = Int(w % Int64(Self.slotCount))
            let slot = slots[index]
            slot.frameLength = frames

            let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffers))
            let destination = UnsafeMutableAudioBufferListPointer(slot.mutableAudioBufferList)
            guard source.count == destination.count else { return }
            for i in 0..<source.count {
                guard let from = source[i].mData, let to = destination[i].mData,
                      source[i].mDataByteSize >= destination[i].mDataByteSize else { return }
                memcpy(to, from, Int(destination[i].mDataByteSize))
            }
            _ = OSAtomicIncrement64Barrier(writeIndex)
            ready.add(data: 1)
        }

        private func drain() {
            var r = OSAtomicAdd64Barrier(0, readIndex)
            let w = OSAtomicAdd64Barrier(0, writeIndex)
            while r < w, !ready.isCancelled {
                let index = Int(r % Int64(Self.slotCount))
                convert(slots[index])
                r = OSAtomicIncrement64Barrier(readIndex)
            }
        }

        private func convert(_ input: AVAudioPCMBuffer) {
            let ratio = targetFormat.sampleRate / input.format.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
            var consumed = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return input
            }
            guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData else { return }
            accumulated.append(UnsafeBufferPointer(start: samples[0], count: Int(output.frameLength)))
            while accumulated.count >= chunkBytes, !ready.isCancelled {
                let packet = AudioWire.encodeMic(channels: 1, pcm: Data(accumulated.prefix(chunkBytes)))
                accumulated.removeFirst(chunkBytes)
                emit(packet, generation)
            }
        }
    }

    private struct RouteState: Equatable {
        let inputs: [String]
        let outputs: [String]
        let sampleRate: Double
        let inputChannels: Int
        let outputChannels: Int

        init(_ session: AVAudioSession) {
            let route = session.currentRoute
            inputs = route.inputs.map { Self.identity(of: $0) }
            outputs = route.outputs.map { Self.identity(of: $0) }
            sampleRate = session.sampleRate
            inputChannels = session.inputNumberOfChannels
            outputChannels = session.outputNumberOfChannels
        }

        private static func identity(of port: AVAudioSessionPortDescription) -> String {
            "\(port.uid):\(port.selectedDataSource?.dataSourceID.intValue ?? -1)"
        }
    }

    private static let traceSpeakerPlayout = UserDefaults.standard.bool(forKey: "traceSpeakerPlayout")
    private var renderDelays: [Double] = []
    private var endToEndDelays: [Double] = []
    private var nextRenderReport = 0.0
    private var lastSpeakerArrival = 0.0
    private var maxSpeakerArrivalGap = 0.0
    private var engine = AVAudioEngine()
    private var playerNode = AVAudioPlayerNode()
    private var engineConfigObserver: NSObjectProtocol?
    private var lastStartFailureAt: CFAbsoluteTime = 0
    private let playbackFormat = AVAudioFormat(
        standardFormatWithSampleRate: Double(AudioWire.standardSampleRate),
        channels: 2
    )!
    private let targetMicFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: Double(AudioWire.standardSampleRate),
        channels: 1,
        interleaved: true
    )!

    private let queue = DispatchQueue(label: "wuyu.ipad.audio")
    private let statsLock = NSLock()
    private var playbackGeneration: UInt64 = 0
    private var queuedFrames = 0
    private let maxQueuedFrames = 5_760 // 120 ms @ 48 kHz
    private let wirelessSpeakerPrerollFrames = 1_536 // 32 ms @ 48 kHz
    private let wiredSpeakerPrerollFrames = 512 // ~10.7 ms @ 48 kHz
    private let usbSpeaker = USBSpeakerBuffer()
    private var usingUSBSpeaker = false
    private var telemetryStorage = AudioTelemetry()

    private var speakerEnabled = true
    private var micEnabled = false
    private var sessionActive = false
    private var isInterrupted = false
    private var sessionGeneration: UInt64 = 0
    private var micSinkNode: AVAudioSinkNode?
    private var activeMicState: MicCaptureState?
    private var pendingRebuild: DispatchWorkItem?
    private var activeRoute: RouteState?
    private let micChunkBytes = 480 * MemoryLayout<Int16>.size  // 10 ms @ 48 kHz mono

    /// Thread-safe telemetry snapshot for Developer Mode HUD (zero allocation).
    var telemetry: AudioTelemetry {
        statsLock.lock()
        var copy = telemetryStorage
        let scheduled = queuedFrames
        statsLock.unlock()
        copy.speakerBufferedMs = scheduled == 0
            ? usbSpeaker.bufferedMilliseconds
            : Int((Double(scheduled) * 1000.0 / Double(AudioWire.standardSampleRate)).rounded())
        return copy
    }

    init() {
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleInterruption(_:)),
                       name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleRouteChange(_:)),
                       name: AVAudioSession.routeChangeNotification, object: nil)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        if let observer = engineConfigObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        stop()
    }

    /// Build a fresh AVAudioEngine + AVAudioPlayerNode graph.
    /// Crucial on iOS: merely accessing `engine.inputNode` attaches the hardware
    /// input AU permanently to that AVAudioEngine instance, which causes
    /// `engine.start()` to fail with `OSStatus -50` (`paramErr`) under the
    /// `.playback` audio session category. Using a fresh engine guarantees
    /// speaker-only mode NEVER touches `inputNode`.
    private func resetAudioGraph() {
        if let observer = engineConfigObserver {
            NotificationCenter.default.removeObserver(observer)
            engineConfigObserver = nil
        }
        let freshEngine = AVAudioEngine()
        let freshPlayer = AVAudioPlayerNode()
        freshEngine.attach(freshPlayer)
        freshEngine.connect(freshPlayer, to: freshEngine.mainMixerNode, format: playbackFormat)
        let buffer = usbSpeaker
        let usbSource = AVAudioSourceNode(format: playbackFormat) { _, _, frames, output in
            buffer.render(Int(frames), into: output)
            return noErr
        }
        freshEngine.attach(usbSource)
        freshEngine.connect(usbSource, to: freshEngine.mainMixerNode, fromBus: 0, toBus: 1, format: playbackFormat)
        engine = freshEngine
        playerNode = freshPlayer
        engineConfigObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: freshEngine,
            queue: nil
        ) { [weak self] notification in
            self?.handleEngineConfigChange(notification)
        }
    }

    func setActive(_ active: Bool, speaker: Bool, mic: Bool, generation: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            let changed = (active != self.sessionActive)
                || (speaker != self.speakerEnabled)
                || (mic != self.micEnabled)
                || (generation != self.sessionGeneration)
            self.sessionActive = active
            self.speakerEnabled = speaker
            self.micEnabled = mic
            self.sessionGeneration = generation
            guard changed else { return }
            if active && (speaker || mic) && !self.isInterrupted {
                self.reconfigureAndStart()
            } else {
                self.stopOnQueue()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.sessionActive = false
            self.isInterrupted = false
            self.stopOnQueue()
        }
    }

    /// Enqueue an incoming Mac speaker audio packet (`WYAU`) for immediate playback.
    func enqueueSpeaker(_ packet: AudioWire.Packet, transport: StreamReceiver.SpeakerTransport, captureLagMs: Double? = nil) {
        guard packet.direction == .speaker, packet.sampleRate == AudioWire.standardSampleRate else { return }
        let arrival = transport == .independentUSB || Self.traceSpeakerPlayout
            ? ProcessInfo.processInfo.systemUptime : 0
        queue.async { [weak self] in
            guard let self, self.sessionActive, self.speakerEnabled, !self.isInterrupted else { return }
            if !self.engine.isRunning {
                let now = CFAbsoluteTimeGetCurrent()
                guard now - self.lastStartFailureAt >= 1.5 else { return }
                self.reconfigureAndStart()
            }
            guard self.engine.isRunning else { return }

            if transport == .independentUSB {
                if !self.usingUSBSpeaker {
                    self.playerNode.stop()
                    self.usingUSBSpeaker = true
                }
                self.usbSpeaker.append(packet, arrival: arrival, captureLag: captureLagMs,
                                       trace: Self.traceSpeakerPlayout)
                if Self.traceSpeakerPlayout { self.reportUSBSpeaker(at: arrival) }
                return
            }
            if self.usingUSBSpeaker {
                self.usbSpeaker.reset()
                self.usingUSBSpeaker = false
            }

            let ch = max(1, packet.channels)
            let frameCount = packet.pcm.count / (ch * MemoryLayout<Int16>.size)
            guard frameCount > 0 else { return }

            self.statsLock.lock()
            let currentQueued = self.queuedFrames
            if Self.traceSpeakerPlayout {
                if self.lastSpeakerArrival > 0 {
                    self.maxSpeakerArrivalGap = max(self.maxSpeakerArrivalGap, (arrival - self.lastSpeakerArrival) * 1000)
                }
                self.lastSpeakerArrival = arrival
            }
            let playGen = self.playbackGeneration
            if currentQueued + frameCount > self.maxQueuedFrames {
                self.telemetryStorage.speakerDropped += 1
                self.statsLock.unlock()
                return
            }
            self.queuedFrames += frameCount
            self.statsLock.unlock()

            guard let buffer = AVAudioPCMBuffer(pcmFormat: self.playbackFormat,
                                                frameCapacity: AVAudioFrameCount(frameCount)) else {
                self.releaseQueuedFrames(frameCount, generation: playGen)
                return
            }
            buffer.frameLength = AVAudioFrameCount(frameCount)
            guard let floatData = buffer.floatChannelData else {
                self.releaseQueuedFrames(frameCount, generation: playGen)
                return
            }
            let left = floatData[0]
            let right = floatData[1]

            packet.pcm.withUnsafeBytes { raw in
                let src = raw.bindMemory(to: Int16.self)
                if ch == 2 {
                    for i in 0..<frameCount {
                        left[i]  = Float(src[i * 2]) / 32768.0
                        right[i] = Float(src[i * 2 + 1]) / 32768.0
                    }
                } else {
                    for i in 0..<frameCount {
                        let s = Float(src[i]) / 32768.0
                        left[i]  = s
                        right[i] = s
                    }
                }
            }

            // Wireless playback refills after a drain. Wired playback resumes
            // with the next packet so a late packet cannot add a second gap.
            if transport == .wireless, currentQueued == 0, self.playerNode.isPlaying {
                self.playerNode.pause()
            }
            self.playerNode.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
                guard let self else { return }
                self.releaseQueuedFrames(frameCount, generation: playGen)
                guard Self.traceSpeakerPlayout else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let delay = (now - arrival) * 1000 - Double(frameCount) / 48
                self.queue.async { [weak self] in
                    guard let self else { return }
                    self.renderDelays.append(delay)
                    if let captureLagMs { self.endToEndDelays.append(captureLagMs + delay) }
                    if now >= self.nextRenderReport {
                        let values = self.renderDelays.sorted()
                        let p50 = values[values.count / 2]
                        let p95 = values[Int(Double(values.count - 1) * 0.95)]
                        let e2e = self.endToEndDelays.sorted()
                        let e2e50 = e2e.isEmpty ? -1 : e2e[e2e.count / 2]
                        let e2e95 = e2e.isEmpty ? -1 : e2e[Int(Double(e2e.count - 1) * 0.95)]
                        Log.info("SPEAKER-PLAYOUT packets=\(values.count) p50=\(p50) p95=\(p95) max=\(values.last ?? 0) ingressMaxGapMs=\(self.maxSpeakerArrivalGap) e2e50=\(e2e50) e2e95=\(e2e95)")
                        self.renderDelays.removeAll(keepingCapacity: true)
                        self.endToEndDelays.removeAll(keepingCapacity: true)
                        self.maxSpeakerArrivalGap = 0
                        self.nextRenderReport = now + 2
                    }
                }
            }
            let preroll: Int
            switch transport {
            case .wireless: preroll = self.wirelessSpeakerPrerollFrames
            case .sharedWired, .independentUSB: preroll = self.wiredSpeakerPrerollFrames
            }
            if !self.playerNode.isPlaying, currentQueued + frameCount >= preroll {
                self.playerNode.play()
            }
        }
    }

    private func reportUSBSpeaker(at time: Double) {
        guard let report = usbSpeaker.report(at: time) else { return }
        let playout = report.samples.map(\.playout).sorted()
        let capture = report.samples.map(\.captureToRender).filter { $0 >= 0 }.sorted()
        func percentile(_ values: [Double], _ p: Double) -> Double {
            guard !values.isEmpty else { return -1 }
            return values[Int(Double(values.count - 1) * p)]
        }
        Log.info("SPEAKER-PLAYOUT packets=\(playout.count) p50=\(percentile(playout, 0.5)) p95=\(percentile(playout, 0.95)) max=\(playout.last ?? 0) ingressMaxGapMs=\(report.gap) e2e50=\(percentile(capture, 0.5)) e2e95=\(percentile(capture, 0.95))")
        Log.info("SPEAKER-ADAPTIVE underruns=\(report.underruns) trimmedFrames=\(report.trimmed) targetMs=\(report.target)")
    }

    private func releaseQueuedFrames(_ count: Int, generation: UInt64) {
        statsLock.lock()
        if playbackGeneration == generation {
            queuedFrames = max(0, queuedFrames - count)
        }
        statsLock.unlock()
    }

    // MARK: - Internal lifecycle (runs on `queue`)

    private func scheduleDebouncedRebuild(reason: String) {
        pendingRebuild?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.sessionActive, !self.isInterrupted,
                  (self.speakerEnabled || self.micEnabled) else { return }
            self.pendingRebuild = nil
            // Voice Processing I/O emits route/configuration notifications
            // when its graph starts. Keep the running graph when its actual
            // route and hardware format match the state captured at startup.
            if self.engine.isRunning, let activeRoute = self.activeRoute,
               activeRoute == RouteState(AVAudioSession.sharedInstance()) { return }
            self.statsLock.lock()
            self.telemetryStorage.routeRestarts += 1
            self.statsLock.unlock()
            Log.info("\(reason) — rebuilding iPad audio engine")
            self.reconfigureAndStart()
        }
        pendingRebuild = work
        queue.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
    }

    private func reconfigureAndStart() {
        guard !isInterrupted else { return }
        pendingRebuild?.cancel()
        pendingRebuild = nil
        stopOnQueue()

        let wantMic = micEnabled
        if wantMic {
            let permission = AVAudioSession.sharedInstance().recordPermission
            if permission == .undetermined {
                let targetGen = sessionGeneration
                AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
                    Log.info("iPad microphone permission granted=\(granted)")
                    self?.queue.async {
                        guard let self, self.sessionActive, self.sessionGeneration == targetGen else { return }
                        if !granted { self.micEnabled = false }
                        self.reconfigureAndStart()
                    }
                }
                startSession(withMic: false)
                return
            } else if permission == .denied {
                Log.info("iPad microphone permission denied — speaker only")
                startSession(withMic: false)
                return
            }
        }
        startSession(withMic: wantMic)
    }

    private func startSession(withMic: Bool) {
        let session = AVAudioSession.sharedInstance()
        do {
            if withMic {
                try session.setCategory(.playAndRecord,
                                        mode: .voiceChat,
                                        options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP])
            } else {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try? session.setPreferredSampleRate(Double(AudioWire.standardSampleRate))
            // Ask for a short render cycle in both playback and duplex modes.
            // The route can choose a longer hardware period for voice processing.
            try? session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch {
            lastStartFailureAt = CFAbsoluteTimeGetCurrent()
            Log.info("AVAudioSession setup failed: \(error.localizedDescription)")
            return
        }

        // Fresh AVAudioEngine guarantees speaker-only mode NEVER instantiates
        // `engine.inputNode` (which causes AVAudioEngine.start() error -50
        // when the AVAudioSession category is `.playback`).
        resetAudioGraph()

        var voiceProcessingOn = false
        if withMic {
            do {
                try engine.inputNode.setVoiceProcessingEnabled(true)
                voiceProcessingOn = engine.inputNode.isVoiceProcessingEnabled
            } catch {
                Log.info("voice processing enable skipped: \(error.localizedDescription)")
            }
            installMicSink(generation: sessionGeneration)
        }

        engine.prepare()
        do {
            try engine.start()
            lastStartFailureAt = 0
            activeRoute = RouteState(session)
            let routeLabel = session.currentRoute.outputs.first?.portName ?? "iPad"
            statsLock.lock()
            telemetryStorage.speakerActive = speakerEnabled
            telemetryStorage.micActive = withMic && micSinkNode != nil
            telemetryStorage.voiceProcessingActive = voiceProcessingOn
            telemetryStorage.routeName = routeLabel
            statsLock.unlock()
            let ioMs = Int((session.ioBufferDuration * 1000).rounded())
            let outputMs = Int((session.outputLatency * 1000).rounded())
            let playerMs = Int((playerNode.outputPresentationLatency * 1000).rounded())
            Log.info("iPad audio engine started (speaker=\(speakerEnabled), mic=\(withMic), aec=\(voiceProcessingOn), route=\(routeLabel), io=\(ioMs)ms, output=\(outputMs)ms, player=\(playerMs)ms)")
        } catch {
            lastStartFailureAt = CFAbsoluteTimeGetCurrent()
            Log.info("AVAudioEngine start failed: \(error.localizedDescription)")
            removeMicSink()
        }
    }

    private func installMicSink(generation: UInt64) {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            Log.info("iPad mic input format unavailable")
            return
        }
        guard let state = MicCaptureState(generation: generation, inputFormat: format,
                                          targetFormat: targetMicFormat, chunkBytes: micChunkBytes,
                                          emit: { [weak self] packet, gen in
            self?.onMicPacket?(packet, gen)
        }) else {
            Log.info("iPad mic converter unavailable for \(format)")
            return
        }
        let sink = AVAudioSinkNode { _, frames, buffers in
            state.capture(frames: frames, buffers: buffers)
            return noErr
        }
        engine.attach(sink)
        engine.connect(input, to: sink, format: format)
        activeMicState = state
        micSinkNode = sink
    }

    private func removeMicSink() {
        activeMicState?.cancel()
        activeMicState = nil
        if let sink = micSinkNode {
            engine.detach(sink)
            micSinkNode = nil
        }
    }

    private func stopOnQueue() {
        pendingRebuild?.cancel()
        pendingRebuild = nil
        activeRoute = nil
        if playerNode.isPlaying {
            playerNode.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
        removeMicSink()
        engine.reset()
        usbSpeaker.reset()
        usingUSBSpeaker = false
        statsLock.lock()
        playbackGeneration &+= 1
        queuedFrames = 0
        telemetryStorage.speakerActive = false
        telemetryStorage.micActive = false
        telemetryStorage.voiceProcessingActive = false
        statsLock.unlock()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
        // iPadOS can deliver a suspension interruption after the app returns,
        // without a matching end event. Treat it as a restart, not a live call.
        let wasSuspended = (info[AVAudioSessionInterruptionWasSuspendedKey] as? Bool) == true
        let reason = info[AVAudioSessionInterruptionReasonKey] as? UInt
        let suspended = wasSuspended || reason == AVAudioSession.InterruptionReason.appWasSuspended.rawValue
        queue.async { [weak self] in
            guard let self, self.sessionActive else { return }
            if type == .began {
                if suspended {
                    Log.info("iPad audio resuming after suspension")
                    self.isInterrupted = false
                    self.reconfigureAndStart()
                    return
                }
                Log.info("iPad audio interrupted (reason=\(reason ?? 0))")
                self.isInterrupted = true
                self.stopOnQueue()
            } else if type == .ended {
                self.isInterrupted = false
                let optsVal = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                let opts = AVAudioSession.InterruptionOptions(rawValue: optsVal)
                if self.sessionActive, (self.speakerEnabled || self.micEnabled),
                   opts.contains(.shouldResume) || optsVal == 0 {
                    self.reconfigureAndStart()
                }
            }
        }
    }

    @objc private func handleRouteChange(_ notification: Notification) {
        guard let info = notification.userInfo,
              let reasonVal = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else { return }
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable, .override, .routeConfigurationChange:
            queue.async { [weak self] in
                self?.scheduleDebouncedRebuild(reason: "audio route changed (\(reason.rawValue))")
            }
        default:
            break
        }
    }

    private func handleEngineConfigChange(_ notification: Notification) {
        guard let changedEngine = notification.object as? AVAudioEngine else { return }
        queue.async { [weak self, weak changedEngine] in
            guard let self, let changedEngine, self.engine === changedEngine else { return }
            self.scheduleDebouncedRebuild(reason: "AVAudioEngine configuration changed")
        }
    }
}
