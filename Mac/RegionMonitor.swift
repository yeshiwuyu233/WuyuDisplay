import AppKit
import SwiftUI
import AVFoundation
import ScreenCaptureKit

private extension NSScreen {
    var monitorDisplayID: CGDirectDisplayID {
        deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID ?? 0
    }
}

/// The board is a window on this session's virtual display. Each tile captures
/// just its source rectangle, so the receiver needs no extra decoder or socket.
@MainActor
final class RegionMonitor: NSObject, ObservableObject {
    @Published fileprivate var tiles: [RegionTile] = []
    private var selectors: [NSWindow] = []
    private var board: NSWindow?
    private var target: CGDirectDisplayID = 0
    private var pending: Task<Void, Never>?

    func select(on display: CGDirectDisplayID) {
        guard pending == nil, selectors.isEmpty, tiles.count < 4 else { return }
        guard let screen = NSScreen.screens.first(where: { $0.monitorDisplayID == display }),
              display != 0 else { return }
        target = screen.monitorDisplayID
        let sources = NSScreen.screens.filter {
            let id = $0.monitorDisplayID
            return id != 0 && id != target && CGDisplayIsInMirrorSet(id) == 0 &&
                !(CGDisplayVendorNumber(id) == 0x5043 && CGDisplayModelNumber(id) == 0x4F53)
        }
        guard !sources.isEmpty else {
            showError("请先连接一块可供框选的独立 Mac 显示器。")
            return
        }
        NotificationCenter.default.removeObserver(self)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSApp.activate()
        for source in sources {
            let window = SelectionWindow(contentRect: source.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.isReleasedWhenClosed = false
            window.setFrame(source.frame, display: true)
            window.contentView = NSHostingView(rootView: RegionPicker { [weak self] rect in
                self?.finishSelection(rect, screen: source)
            })
            window.cancel = { [weak self] in self?.dismissPickers() }
            selectors.append(window)
            window.makeKeyAndOrderFront(nil)
        }
    }

    private func dismissPickers() {
        selectors.forEach { $0.orderOut(nil) }
        selectors.removeAll()
        if tiles.isEmpty && pending == nil { NotificationCenter.default.removeObserver(self) }
    }

    private func finishSelection(_ rect: CGRect?, screen: NSScreen) {
        guard let rect else { dismissPickers(); return }
        let sourceID = screen.monitorDisplayID
        let scale = screen.backingScaleFactor
        pending = Task { [weak self] in
            guard let self else { return }
            defer { pending = nil }
            do {
                let content = try await SCShareableContent.current
                try Task.checkCancellation()
                guard let source = content.displays.first(where: { $0.displayID == sourceID }),
                      sourceID != target else { throw CocoaError(.featureUnsupported) }
                let tile = RegionTile()
                try await tile.start(display: source, rect: rect, scale: scale)
                guard !Task.isCancelled, let output = NSScreen.screens.first(where: { $0.monitorDisplayID == self.target }) else {
                    tile.stop()
                    return
                }
                tiles.append(tile)
                present(on: output)
                Log.info("Region monitor: source=\(sourceID) target=\(target) tiles=\(tiles.count)")
            } catch {
                if !Task.isCancelled { showError(error.localizedDescription) }
            }
        }
        dismissPickers()
    }

    private func present(on screen: NSScreen) {
        if let board { board.orderFrontRegardless(); return }
        let window = NSPanel(contentRect: screen.visibleFrame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        window.hidesOnDeactivate = false
        window.level = .floating
        window.backgroundColor = .black
        window.contentView = NSHostingView(rootView: RegionBoard(monitor: self))
        window.setFrame(screen.visibleFrame, display: true)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        board = window
    }

    fileprivate func add() { select(on: target) }

    fileprivate func remove(_ tile: RegionTile) {
        tile.stop()
        tiles.removeAll { $0 === tile }
        if tiles.isEmpty { stop() }
    }

    @objc private func screensChanged() {
        // Don't keep capturing stale coordinates after displays are rearranged.
        stop()
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        pending?.cancel()
        dismissPickers()
        board?.orderOut(nil)
        board?.contentView = nil
        board = nil
        tiles.forEach { $0.stop() }
        tiles.removeAll()
        target = 0
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "无法开始局部监视"
        alert.informativeText = message
        alert.runModal()
    }
}

private final class SelectionWindow: NSWindow {
    var cancel: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { cancel?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancel?() } else { super.keyDown(with: event) }
    }
}

private struct RegionPicker: View {
    var finish: (CGRect?) -> Void
    @State private var rect: CGRect = .zero

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color.black.opacity(0.32)
                Rectangle().fill(.black).blendMode(.destinationOut)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
            .compositingGroup()
            .overlay {
                Rectangle().stroke(.white, lineWidth: 2)
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    rect = CGRect(x: value.startLocation.x, y: value.startLocation.y,
                                  width: value.translation.width, height: value.translation.height)
                        .standardized.intersection(CGRect(origin: .zero, size: proxy.size))
                }
                .onEnded { _ in
                    if rect.width >= 24 && rect.height >= 24 { finish(rect.integral) }
                })
            .overlay(alignment: .top) {
                HStack {
                    Text("拖动框选要在 iPad 上监视的区域")
                    Button("取消") { finish(nil) }.keyboardShortcut(.cancelAction)
                }
                .padding(12).background(.regularMaterial, in: Capsule()).padding(.top, 44)
            }
        }
    }
}

private final class RegionTile: NSObject, Identifiable, SCStreamOutput, SCStreamDelegate, ObservableObject {
    let layer = AVSampleBufferDisplayLayer()
    @Published private(set) var failed = false
    private var stream: SCStream?
    private let queue = DispatchQueue(label: "wuyu.region")
    private var receivedFrame = false

    @MainActor
    func start(display: SCDisplay, rect: CGRect, scale: CGFloat) async throws {
        let config = SCStreamConfiguration()
        config.sourceRect = rect
        let factor = min(scale, 2048 / max(rect.width, rect.height))
        config.width = Int((rect.width * factor).rounded())
        config.height = Int((rect.height * factor).rounded())
        config.showsCursor = false
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 3
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await capture.startCapture()
        stream = capture
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid, sampleBuffer.imageBuffer != nil,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]])?.first,
              info[.status] as? Int == SCFrameStatus.complete.rawValue else { return }
        let renderer = layer.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding { renderer.flush() }
        guard renderer.isReadyForMoreMediaData else { return }
        renderer.enqueue(sampleBuffer)
        if !receivedFrame {
            receivedFrame = true
            Log.info("Region monitor: first frame delivered")
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.failed = true }
    }

    func stop() {
        stream?.stopCapture(completionHandler: nil)
        stream = nil
    }
}

private struct RegionImage: NSViewRepresentable {
    let tile: RegionTile

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.layer = tile.layer
        view.wantsLayer = true
        tile.layer.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private struct MonitorCell: View {
    @ObservedObject var tile: RegionTile
    let remove: () -> Void

    var body: some View {
        ZStack {
            Color.black
            if tile.failed { Text("画面已中断，请重新框选") }
            else { RegionImage(tile: tile) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(alignment: .topTrailing) {
            Button(action: remove) { Image(systemName: "xmark.circle.fill").font(.title2).padding(10) }
                .buttonStyle(.plain).help("移除区域")
        }
    }
}

private struct RegionBoard: View {
    @ObservedObject var monitor: RegionMonitor
    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Label("局部监视", systemImage: "rectangle.dashed")
                Spacer()
                Button("添加区域", action: monitor.add).disabled(monitor.tiles.count >= 4)
                Button("结束监视", action: monitor.stop)
            }.padding(8)
            GeometryReader { proxy in
                let columns = monitor.tiles.count == 1 ? 1 : 2
                let rows = (monitor.tiles.count + columns - 1) / columns
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: columns), spacing: 8) {
                    ForEach(monitor.tiles) { tile in
                        MonitorCell(tile: tile) { monitor.remove(tile) }
                            .frame(height: max(1, (proxy.size.height - CGFloat(rows - 1) * 8) / CGFloat(max(1, rows))))
                    }
                }
            }
        }.padding(8).preferredColorScheme(.dark)
    }
}

struct RegionMenu: View {
    @ObservedObject var monitor: RegionMonitor
    let display: CGDirectDisplayID

    var body: some View {
        Menu {
            Button(monitor.tiles.isEmpty ? "框选监视区域" : "添加监视区域") {
                monitor.select(on: display)
            }
            .disabled(monitor.tiles.count >= 4)
            if !monitor.tiles.isEmpty {
                Button("结束监视", action: monitor.stop)
            }
        } label: {
            Image(systemName: "rectangle.dashed")
        }
        .menuStyle(.borderlessButton)
        .fixedSize().accessibilityLabel("局部监视").help("局部监视")
    }
}
