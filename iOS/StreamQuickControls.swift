import SwiftUI
import UIKit

enum ReceiverPicturePreset: String, CaseIterable {
    case automatic, best, balanced, fast

    var wireValue: String? { self == .automatic ? nil : rawValue }

    var title: String {
        switch self {
        case .automatic: "跟随 Mac"
        case .best: "清晰"
        case .balanced: "均衡"
        case .fast: "流畅"
        }
    }

    var detail: String {
        switch self {
        case .automatic: "使用 Mac 的串流设置"
        case .best: "优先保留画面细节"
        case .balanced: "兼顾画质和流畅度"
        case .fast: "降低编码分辨率，减轻传输负担"
        }
    }
}

struct StreamQuickControls: View {
    private enum Page {
        case keyboard, picture, audio, input

        var title: String {
            switch self {
            case .keyboard: "键盘"
            case .picture: "画质"
            case .audio: "声音"
            case .input: "触控与浮窗"
            }
        }
    }

    private struct Key: Identifiable {
        let title: String
        let id: Int

        init(_ title: String, _ code: Int) {
            self.title = title
            id = code
        }
    }

    private static let keys = [Key("Esc", 0x29)] +
        (1...12).map { Key("F\($0)", 0x39 + $0) } +
        [Key("Home", 0x4A), Key("End", 0x4D), Key("PgUp", 0x4B),
         Key("PgDn", 0x4E), Key("Del", 0x4C)]

    private static let buttonSize: CGFloat = 48
    private static let panelSpacing: CGFloat = 8

    @ObservedObject var model: ReceiverModel
    let size: CGSize
    let safeArea: EdgeInsets

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("streamQuickMenuX") private var savedX = 1.0
    @AppStorage("streamQuickMenuY") private var savedY = 0.0
    @AppStorage("streamQuickPortraitX") private var portraitX = 1.0
    @AppStorage("streamQuickPortraitY") private var portraitY = 0.0
    @AppStorage("streamQuickCompact") private var compact = true
    @State private var idle = false
    @State private var hovering = false
    @State private var cursorNearby = false
    @State private var captureFailed = false
    private var portrait: Bool { size.height > size.width }
    private var positionX: Double { portrait ? portraitX : savedX }
    private var positionY: Double { portrait ? portraitY : savedY }

    private func savePosition(x: Double, y: Double) {
        if portrait {
            portraitX = x
            portraitY = y
        } else {
            savedX = x
            savedY = y
        }
    }

    @State private var menuTouch = StreamMenuTouch()
    @State private var dragOffset: CGSize?
    @Binding var expanded: Bool
    let pointerDeviceAvailable: Bool
    @State private var page: Page?

    private var animation: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.36, dampingFraction: 0.70)
    }

    private var availableBounds: CGRect {
        let horizontalInset = max(0, (size.width - Self.buttonSize) / 2)
        let verticalInset = max(0, (size.height - Self.buttonSize) / 2)
        let left = min(max(14, safeArea.leading), horizontalInset)
        let right = min(max(14, safeArea.trailing), horizontalInset)
        let top = min(max(14, safeArea.top), verticalInset)
        let bottom = min(max(14, safeArea.bottom), verticalInset)
        return CGRect(x: left, y: top, width: max(0, size.width - left - right),
                      height: max(0, size.height - top - bottom))
    }

    private func clampedOrigin(offset: CGSize) -> CGPoint {
        let bounds = availableBounds
        let x = max(0, bounds.width - Self.buttonSize)
        let y = max(0, bounds.height - Self.buttonSize)
        return CGPoint(x: bounds.minX + min(x, max(0, x * positionX + offset.width)),
                       y: bounds.minY + min(y, max(0, y * positionY + offset.height)))
    }

    var body: some View {
        let origin = clampedOrigin(offset: dragOffset ?? .zero)
        let bounds = availableBounds
        let above = origin.y - bounds.minY - Self.panelSpacing
        let below = bounds.maxY - origin.y - Self.buttonSize - Self.panelSpacing
        let opensBelow = below >= above
        let left = origin.x + Self.buttonSize - bounds.minX
        let right = bounds.maxX - origin.x
        let alignsRight = left >= right
        let width = min(360, max(left, right))
        let height = max(0, opensBelow ? below : above)

        VStack(spacing: 0) {
            if !opensBelow { Spacer(minLength: 0) }
            VStack(alignment: alignsRight ? .trailing : .leading, spacing: Self.panelSpacing) {
                if expanded && !opensBelow { panel(width: width, height: height, alignsRight: alignsRight, opensBelow: false) }
                menuButton
                if expanded && opensBelow { panel(width: width, height: height, alignsRight: alignsRight, opensBelow: true) }
            }
        }
        .padding(.top, opensBelow ? origin.y : 0)
        .padding(.bottom, opensBelow ? 0 : size.height - origin.y - Self.buttonSize)
        .padding(.trailing, size.width - origin.x - (expanded && !alignsRight ? width : Self.buttonSize))
    }

    private var menuButton: some View {
        let atEdge = positionX == 0 || positionX == 1 || positionY == 0 || positionY == 1
        let canFade = !expanded && !hovering && !cursorNearby && dragOffset == nil
        let small = compact && atEdge && canFade && idle
        let origin = clampedOrigin(offset: dragOffset ?? .zero)
        let hitArea = CGRect(origin: origin, size: CGSize(width: Self.buttonSize, height: Self.buttonSize))
            .insetBy(dx: -36, dy: -36)
        return Button {
            guard menuTouch.allowsActivation else { return }
            withAnimation(animation) {
                expanded.toggle()
                if expanded { page = nil }
            }
            Log.info(expanded ? "Quick controls opened" : "Quick controls closed")
        } label: {
            Image(systemName: expanded ? "xmark" : small ? "circle.fill" : "ellipsis")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: Self.buttonSize, height: Self.buttonSize)
                .modifier(StreamGlass(radius: Self.buttonSize / 2, interactive: true))
                .scaleEffect(small ? 0.55 : 1)
                .opacity(canFade && idle ? 0.48 : 1)
                .animation(animation, value: small)
                .animation(.easeInOut(duration: 0.25), value: idle)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .background {
            StreamMenuDragArea(touch: menuTouch, onDrag: moveHandle)
                .accessibilityHidden(true)
        }
        .onHover { hovering = $0 }
        .onReceive(model.cursorLocations) { point in
            let nearby = point.map { hitArea.contains($0) } ?? false
            if cursorNearby != nearby { cursorNearby = nearby }
        }
        .task(id: canFade) {
            idle = false
            guard canFade else { return }
            do {
                try await Task.sleep(nanoseconds: 4_000_000_000)
                if !Task.isCancelled { idle = true }
            } catch {}
        }
        .accessibilityLabel(expanded ? "收起串流控制" : "展开串流控制")
        .accessibilityHint("长按拖动可移动位置")
        .accessibilityIdentifier("streamQuickMenu")
        .accessibilityAction(named: Text("移回右上角")) {
            savePosition(x: 1, y: 0)
        }
    }

    private func moveHandle(_ offset: CGSize?, finished: Bool) {
        if finished, let offset {
            let bounds = availableBounds
            let origin = clampedOrigin(offset: offset)
            let x = bounds.width - Self.buttonSize
            let y = bounds.height - Self.buttonSize
            if origin != clampedOrigin(offset: .zero) {
                Log.info("Quick controls moved")
            }
            func snapped(_ distance: CGFloat, travel: CGFloat) -> Double {
                guard travel > 0 else { return 0 }
                let threshold = min(30, travel / 4)
                if distance <= threshold { return 0 }
                if travel - distance <= threshold { return 1 }
                return distance / travel
            }
            withAnimation(animation) {
                savePosition(x: snapped(origin.x - bounds.minX, travel: x),
                             y: snapped(origin.y - bounds.minY, travel: y))
                dragOffset = nil
            }
            return
        }
        dragOffset = finished ? nil : offset
    }

    private func panel(width: CGFloat, height: CGFloat, alignsRight: Bool, opensBelow: Bool) -> some View {
        let anchor = UnitPoint(x: alignsRight ? 1 : 0, y: opensBelow ? 0 : 1)
        return fittingPanel(height: height)
            .frame(width: width)
            .modifier(StreamGlass(radius: 24))
            .transition(reduceMotion ? .opacity : .scale(scale: 0.82, anchor: anchor).combined(with: .opacity))
    }

    @ViewBuilder
    private func fittingPanel(height: CGFloat) -> some View {
        if #available(iOS 16.0, *) {
            ViewThatFits(in: .vertical) {
                panelContents.fixedSize(horizontal: false, vertical: true)
                ScrollView { panelContents }.frame(height: height)
            }
        } else {
            ScrollView { panelContents }.frame(maxHeight: height)
        }
    }

    private var panelContents: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let page {
                Button {
                    withAnimation(animation) { self.page = nil }
                } label: {
                    Label(page.title, systemImage: "chevron.left")
                        .font(.headline)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回串流菜单")
                .accessibilityValue(page.title)

                switch page {
                case .keyboard: keyboard
                case .picture: picture
                case .audio: audio
                case .input: input
                }
            } else {
                row("键盘", icon: "keyboard", id: "streamKeyboard") { open(.keyboard) }
                    .disabled(model.inputMode == .display)
                row("画质", icon: "display", id: "streamPicture") { open(.picture) }
                row("声音", icon: "speaker.wave.2", id: "streamAudio") { open(.audio) }
                row("触控与浮窗", icon: model.inputMode.symbol, id: "streamInput") { open(.input) }
                row("冻结与批注", icon: "pencil.tip.crop.circle", id: "streamFreeze") {
                    captureFailed = !model.freezeFrame()
                }
                .alert("暂时无法冻结", isPresented: $captureFailed) {
                    Button("好", role: .cancel) {}
                } message: {
                    Text("请等待画面加载后再试。iPadOS 17.4 以下需启用 Metal 渲染器。")
                }
                if model.receiver.supportsIPadOnlyDisplay {
                    let active = model.receiver.iPadOnlyDisplay
                    row(active ? "恢复 Mac 主屏" : "仅使用 iPad 屏幕",
                        icon: active ? "display" : "ipad", id: "iPadOnlyDisplay") {
                        model.receiver.requestIPadOnlyDisplay(enabled: !active)
                    }
                    .disabled(model.receiver.iPadOnlyPending)
                    .accessibilityHint(active ? "重新接通实体主屏"
                                             : "断开实体主屏，窗口移到 iPad。断开连接后自动恢复。")
                    .alert("显示器切换", isPresented: Binding(
                        get: { model.receiver.iPadOnlyError != nil },
                        set: { if !$0 { model.receiver.iPadOnlyError = nil } }
                    )) {
                        Button("好", role: .cancel) { model.receiver.iPadOnlyError = nil }
                    } message: {
                        Text(model.receiver.iPadOnlyError ?? "")
                    }
                }
                Divider()
                row("返回主界面", icon: "house", id: "streamHome", action: model.showConnectedHome)
            }
        }
        .padding(12)
    }

    private func open(_ page: Page) {
        withAnimation(animation) { self.page = page }
    }

    private func row(_ title: String, icon: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Label(title, systemImage: icon)
                    .font(.body.weight(.medium))
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(StreamInputMode.allCases, id: \.self) { mode in
                Button {
                    model.inputMode = mode
                } label: {
                    HStack {
                        Label(mode.title, systemImage: mode.symbol)
                        Spacer()
                        if model.inputMode == mode { Image(systemName: "checkmark") }
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("input-" + mode.rawValue)
                .accessibilityAddTraits(model.inputMode == mode ? .isSelected : [])
            }
            Divider()
            Toggle("允许触控板跨屏", isOn: $model.trackpadOnMainDisplay)
                .frame(minHeight: 44)
                .accessibilityIdentifier("trackpadMainDisplay")
                .disabled(!model.receiver.supportsCrossScreenPointer || model.inputMode == .display)
            Text(model.receiver.supportsCrossScreenPointer
                 ? (pointerDeviceAvailable
                    ? "全屏时，沿 Mac 显示器排列的相邻边在两屏之间移动。点浮窗会暂停跨屏。"
                    : "连接触控板或鼠标后可跨屏，需全屏使用。")
                 : "更新 Mac 端的 Wuyu Display 后可使用此开关。")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("贴边闲置时缩成圆点", isOn: $compact).frame(minHeight: 44)
            Button("还原画面缩放") { model.videoView?.resetZoom() }
                .frame(minHeight: 44).accessibilityIdentifier("resetZoom")
            Text("双指轻点右键，捏合缩放。放大后双指平移。三指左右切换桌面，上滑打开调度中心，下滑显示桌面。")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 8)
    }

    private var keyboard: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: 6)], spacing: 6) {
            ForEach(Self.keys) { key in
                Button {
                    model.receiver.sendKeyTap(hidCode: key.id)
                } label: {
                    Text(key.title)
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(.primary.opacity(0.10), in: RoundedRectangle(cornerRadius: 11))
                        .contentShape(RoundedRectangle(cornerRadius: 11))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("streamKey\(key.title)")
            }
        }
    }

    private var picture: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !model.receiver.supportsReceiverQuality {
                Text("更新 Mac 版即可在这里调整画质。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(ReceiverPicturePreset.allCases, id: \.self) { preset in
                Button {
                    model.setPicturePreset(preset)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.title).font(.subheadline.weight(.semibold))
                            Text(preset.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if model.picturePreset == preset {
                            Image(systemName: "checkmark")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model.receiver.supportsReceiverQuality)
                .accessibilityAddTraits(model.picturePreset == preset ? .isSelected : [])
                .accessibilityIdentifier("streamQuality\(preset.rawValue)")
            }
            let size = model.receiver.videoSize
            if size != .zero {
                Text("串流分辨率 \(Int(size.width)) × \(Int(size.height))")
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
            }
        }
    }

    private var audio: some View {
        VStack(spacing: 4) {
            ReceiverAudioControls(model: model)
        }
        .padding(.horizontal, 8)
    }
}

struct ReceiverAudioControls: View {
    @ObservedObject var model: ReceiverModel
    var detailed = false

    var body: some View {
        Toggle(isOn: Binding(get: { model.speakerEnabled },
                             set: { model.setAudioEnabled(.speaker, enabled: $0) })) {
            Label(detailed ? "iPad 扬声器（接收 Mac 声音）" : "iPad 扬声器", systemImage: "speaker.wave.2")
        }
        .frame(minHeight: 44)
        .accessibilityIdentifier("streamSpeaker")

        Toggle(isOn: Binding(get: { model.micEnabled },
                             set: { model.setAudioEnabled(.mic, enabled: $0) })) {
            Label(detailed ? "iPad 麦克风（Mac 使用时开启）" : "iPad 麦克风", systemImage: "mic")
        }
        .frame(minHeight: 44)
        .accessibilityIdentifier("streamMic")

        if model.needsLocalMicConsent {
            Button("允许 Mac 使用此 iPad 的麦克风", action: model.allowLocalMic)
                .frame(minHeight: 44)
        }
    }
}

private final class StreamMenuTouch {
    private var holding = false
    private var releasedAt: TimeInterval?

    var allowsActivation: Bool {
        guard !holding else { return false }
        guard let releasedAt else { return true }
        // SwiftUI can deliver the button action just after the hold ends.
        // A fresh touch clears this immediately, even for a fast follow-up tap.
        return ProcessInfo.processInfo.systemUptime - releasedAt >= 0.15
    }

    func beginTouch() -> Bool {
        guard !holding else { return false }
        releasedAt = nil
        return true
    }

    func beginHold() {
        holding = true
    }

    func endHold() {
        guard holding else { return }
        holding = false
        releasedAt = ProcessInfo.processInfo.systemUptime
    }
}

/// Recognize a hold from the window without replacing the SwiftUI button's
/// tap handling. The invisible view only supplies the accepted touch region.
private struct StreamMenuDragArea: UIViewRepresentable {
    let touch: StreamMenuTouch
    var onDrag: (CGSize?, Bool) -> Void

    func makeUIView(context: Context) -> Region {
        Region(touch: touch)
    }

    func updateUIView(_ view: Region, context: Context) {
        view.onDrag = onDrag
    }

    static func dismantleUIView(_ view: Region, coordinator: ()) {
        view.onDrag = nil
        view.attach(to: nil)
    }

    final class Region: UIView, UIGestureRecognizerDelegate {
        private let menuTouch: StreamMenuTouch
        var onDrag: ((CGSize?, Bool) -> Void)?
        private var origin: CGPoint?
        private weak var gestureWindow: UIWindow?
        private lazy var press: UILongPressGestureRecognizer = {
            let gesture = UILongPressGestureRecognizer(target: self, action: #selector(handlePress(_:)))
            gesture.delegate = self
            gesture.minimumPressDuration = 0.35
            gesture.allowableMovement = 12
            gesture.delaysTouchesBegan = false
            gesture.delaysTouchesEnded = false
            gesture.cancelsTouchesInView = true
            return gesture
        }()

        init(touch: StreamMenuTouch) {
            menuTouch = touch
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is unsupported") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attach(to: window)
        }

        func attach(to window: UIWindow?) {
            guard gestureWindow !== window else { return }
            gestureWindow?.removeGestureRecognizer(press)
            menuTouch.endHold()
            gestureWindow = window
            window?.addGestureRecognizer(press)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            let point = touch.location(in: self)
            let radius = min(bounds.width, bounds.height) / 2
            guard window != nil, radius > 0, hypot(point.x - bounds.midX, point.y - bounds.midY) <= radius else {
                return false
            }
            return menuTouch.beginTouch()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func handlePress(_ gesture: UILongPressGestureRecognizer) {
            guard let window = gestureWindow else { return }
            let point = gesture.location(in: window)
            switch gesture.state {
            case .began:
                menuTouch.beginHold()
                origin = point
                onDrag?(.zero, false)
            case .changed, .ended:
                guard let origin else { return }
                let finished = gesture.state == .ended
                if finished { menuTouch.endHold() }
                onDrag?(CGSize(width: point.x - origin.x, height: point.y - origin.y), finished)
                if finished { self.origin = nil }
            case .cancelled, .failed:
                menuTouch.endHold()
                origin = nil
                onDrag?(nil, true)
            default:
                break
            }
        }
    }
}

struct StreamGlass: ViewModifier {
    var radius: CGFloat
    var interactive = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius)
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(interactive), in: shape)
        } else {
            content
                .background(.regularMaterial, in: shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.14)).allowsHitTesting(false) }
        }
    }
}
