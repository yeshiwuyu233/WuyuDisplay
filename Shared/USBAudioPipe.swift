import Foundation
import Network

/// Optional second usbmux TCP connection. The first frame authenticates it
/// with the token offered on the adopted video session. Everything else is
/// the existing length-prefixed PCM or its optional diagnostic metadata.
final class USBAudioPipe {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let token: Data
    private let incoming: Bool
    private let ready: (USBAudioPipe) -> Void
    private let receive: (USBAudioPipe, Data, Double) -> Void
    private let closed: (USBAudioPipe) -> Void
    private let sendSlots = DispatchSemaphore(value: 4)
    private var began = false
    private var authenticated = false
    private var stopped = false
    private var input = Data()

    init(connection: NWConnection, queue: DispatchQueue, token: UUID, incoming: Bool,
         ready: @escaping (USBAudioPipe) -> Void,
         receive: @escaping (USBAudioPipe, Data, Double) -> Void,
         closed: @escaping (USBAudioPipe) -> Void) {
        self.connection = connection
        self.queue = queue
        self.token = Data(token.uuidString.utf8)
        self.incoming = incoming
        self.ready = ready
        self.receive = receive
        self.closed = closed
    }

    deinit { connection.cancel() }

    static func frame(_ payload: Data) -> Data {
        var length = UInt32(payload.count).bigEndian
        var data = Data(bytes: &length, count: 4)
        data.append(payload)
        return data
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready: self.beginHandshake()
                case .failed, .cancelled: self.stopOnQueue()
                default: break
                }
            }
            if self.incoming {
                self.connection.start(queue: self.queue)
            } else {
                // usbmux has already started this connection on our queue.
                self.beginHandshake()
            }
            self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, !self.authenticated else { return }
                self.stopOnQueue()
            }
        }
    }

    func stop() {
        queue.async { [weak self] in self?.stopOnQueue() }
    }

    /// The slot is reserved before dispatch so a busy queue can't accumulate
    /// stale audio. A full pipe drops this packet and preserves wire framing.
    @discardableResult
    func send(_ frame: Data) -> Bool {
        guard sendSlots.wait(timeout: .now()) == .success else { return false }
        let slots = sendSlots
        queue.async { [weak self] in
            guard let self, self.authenticated, !self.stopped else { slots.signal(); return }
            self.connection.send(content: frame, completion: .contentProcessed { [weak self] error in
                slots.signal()
                if error != nil { self?.stopOnQueue() }
            })
        }
        return true
    }

    private func beginHandshake() {
        guard !began, !stopped else { return }
        began = true
        if !incoming { sendHandshake() }
        readFrame()
    }

    private func sendHandshake() {
        connection.send(content: Self.frame(token), completion: .contentProcessed { [weak self] error in
            if error != nil { self?.stopOnQueue() }
        })
    }

    private func readFrame() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, complete, error in
            guard let self, !self.stopped else { return }
            if let data, !data.isEmpty {
                self.input.append(data)
                self.drainInput(readAt: Date().timeIntervalSince1970 * 1000)
            }
            guard !self.stopped else { return }
            if complete || error != nil { self.stopOnQueue() }
            else { self.readFrame() }
        }
    }

    private func drainInput(readAt: Double) {
        var cursor = input.startIndex
        while input.endIndex - cursor >= 4 {
            let length = Int(UInt32(bigEndian: input[cursor..<(cursor + 4)].withUnsafeBytes {
                $0.loadUnaligned(as: UInt32.self)
            }))
            let limit = authenticated ? 128 * 1024 : token.count
            guard length > 0, length <= limit else { stopOnQueue(); return }
            guard input.endIndex - cursor - 4 >= length else { break }
            let body = Data(input[(cursor + 4)..<(cursor + 4 + length)])
            cursor += 4 + length
            if authenticated {
                receive(self, body, readAt)
            } else {
                guard body == token else { stopOnQueue(); return }
                if incoming { sendHandshake() }
                authenticated = true
                ready(self)
            }
        }
        input.removeSubrange(input.startIndex..<cursor)
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        connection.stateUpdateHandler = nil
        connection.cancel()
        closed(self)
    }
}

/// Publishes a ready pipe without sending audio through the video queue.
final class USBAudioSlot {
    private let lock = NSLock()
    private var entry: (pipe: USBAudioPipe, generation: UInt64)?

    func set(_ pipe: USBAudioPipe, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        entry = (pipe, generation)
    }

    func get(generation: UInt64? = nil) -> USBAudioPipe? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry, generation == nil || entry.generation == generation else { return nil }
        return entry.pipe
    }

    func clear(_ pipe: USBAudioPipe? = nil) {
        lock.lock()
        defer { lock.unlock() }
        if pipe == nil || entry?.pipe === pipe { entry = nil }
    }
}

/// Mirrors the Mac's audio controls for callbacks running off the video queue.
final class USBAudioPermissions {
    private let lock = NSLock()
    private var speaker = false
    private var mic = false

    func update(speaker: Bool, mic: Bool) {
        lock.lock()
        self.speaker = speaker
        self.mic = mic
        lock.unlock()
    }

    var speakerEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return speaker
    }

    var micEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mic
    }
}
