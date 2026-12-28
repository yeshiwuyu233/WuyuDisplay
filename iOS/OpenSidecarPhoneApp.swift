import SwiftUI
import VideoToolbox
import AVFoundation
import UIKit
import Combine

/// "iPad" or "iPhone" — so UI copy names the device the user is holding.
let deviceKind = UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"

/// Landing page — hosts the Mac app download and explains the two-app setup.
let macAppURL = URL(string: "https://opendisplay.app/")!

@main
final class OpenSidecarPhoneApp: UIResponder, UIApplicationDelegate {}

// MARK: - Shake to open settings

extension Notification.Name {
    static let deviceDidShake = Notification.Name("deviceDidShake")
    static let openSettingsRequested = Notification.Name("openSettingsRequested")
}

extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        if motion == .motionShake {
            NotificationCenter.default.post(name: .deviceDidShake, object: nil)
        }
        super.motionEnded(motion, with: event)
    }
}

// MARK: - Root screen

struct ReceiverScreen: View {
    @StateObject private var model = ReceiverModel()
    @StateObject private var versionGate = VersionGate()
    @State private var showSettings = false
    @State private var showOnboarding = false
    @State private var nagDismissed = false
    @ObservedObject var sceneInput: CrossScreenPointer
    @State private var isQuickMenuOpen = false

    private var allowsCrossScreenPointer: Bool {
        isStreaming && model.receiver.connected && !model.receiver.reconnectingVideo
            && model.trackpadOnMainDisplay && model.receiver.supportsCrossScreenPointer
            && model.effectiveInput != .display && !isQuickMenuOpen && !showSettings && !showOnboarding
    }
    @AppStorage("devModeEnabled") private var devModeEnabled = false
    @AppStorage("showFPSPill") private var showFPSPill = true
    @AppStorage("showAnalytics") private var showAnalytics = false
    @AppStorage("metalRenderer") private var metalRenderer = false
    // First-run onboarding (issue #49): explain the Mac app is required.
    // Shown until either the user dismisses it or the device connects once.
    @AppStorage("hasConnectedBefore") private var hasConnectedBefore = false
    @AppStorage("onboardingDismissed") private var onboardingDismissed = false

    private var isStreaming: Bool {
        (model.receiver.reconnectingVideo || (model.receiver.connected && model.receiver.hasVideoPicture))
            && !model.isShowingConnectedHome
    }

    // Below the force floor → present the blocking gate (issue #135). The
    // fullScreenCover binding's setter is a no-op so the user can't dismiss it.
    private var requiredUpdate: VersionGate.Update? {
        if case let .required(update) = versionGate.status { return update }
        return nil
    }

    // Soft nag: shown once per launch, dismissible.
    private var recommendedUpdate: VersionGate.Update? {
        if case let .recommended(update) = versionGate.status, !nagDismissed { return update }
        return nil
    }

    var body: some View {
        screen
        .ignoresSafeArea(edges: isStreaming ? .all : [])
        .statusBarHidden(isStreaming)
        .systemOverlaysHidden(isStreaming)
        .sheet(isPresented: $showSettings) {
            SettingsView(receiver: model.receiver, model: model)
        }
        // Below the force floor → blocking gate. Setter is a no-op: the user
        // cannot dismiss it, only update.
        .fullScreenCover(item: Binding(get: { requiredUpdate }, set: { _ in })) { update in
            UpdateRequiredView(update: update)
        }
        // At/above the floor but behind the recommended version → soft nag.
        .alert("Update available",
               isPresented: Binding(get: { recommendedUpdate != nil },
                                    set: { if !$0 { nagDismissed = true } })) {
            Button("Update") {
                if let update = recommendedUpdate { UIApplication.shared.open(update.url) }
            }
            Button("Later", role: .cancel) { nagDismissed = true }
        } message: {
            if let update = recommendedUpdate { Text(update.message) }
        }
        .task { await versionGate.check() }
        // Merge the connected Mac's compatibility signal into the same gate.
        .onReceive(model.receiver.$peerSignal) { versionGate.applyPeer($0) }
        .onReceive(NotificationCenter.default.publisher(for: .deviceDidShake)) { _ in
            showSettings = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .openSettingsRequested)) { _ in
            showSettings = true
        }
        .onChange(of: metalRenderer) { enabled in
            model.receiver.setUseMetal(enabled)
        }
        .onChange(of: allowsCrossScreenPointer) { active in
            sceneInput.configure(receiver: model.receiver, active: active)
        }
        .onChange(of: isStreaming) { streaming in
            if !streaming { isQuickMenuOpen = false }
        }
        .onChange(of: sceneInput.phase) { phase in
            Log.info("scenePhase -> \(String(describing: phase))")
            switch phase {
            case .active: model.sceneDidActivate()
            case .background: model.sceneDidBackground()
            default: break
            }
        }
        // The deliberate "screen off" signal: locking the device makes
        // protected data unavailable (a plain app switch doesn't). This is
        // what separates "put the iPhone to sleep — end the session now"
        // from "peeked at a message — keep the session alive".
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            Log.info("protected data will become unavailable (device locking)")
            model.deviceWillLock()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            Log.info("protected data available again (device unlocked)")
            model.deviceDidUnlock()
        }
        // Swiping the app away in the switcher (while we're still running)
        // grants a ~5s notice — enough for a clean goodbye so the Mac ends
        // the session at once. A kill without notice is covered Mac-side:
        // dead apps stop accepting redials, so the silence grace fires.
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.willTerminateNotification)) { _ in
            model.appWillTerminate()
        }
        .onChange(of: model.receiver.connected) { isConnected in
            // The first valid connection retires the onboarding hint for good.
            if !isConnected { model.frozenFrame = nil }
            if isConnected {
                hasConnectedBefore = true
                showOnboarding = false
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            model.start()
            sceneInput.configure(receiver: model.receiver, active: allowsCrossScreenPointer)
            // Show the first-run hint unless the device has connected before
            // or the user already dismissed it.
            if !hasConnectedBefore && !onboardingDismissed {
                showOnboarding = true
            }
        }
    }

    private var resumeAction: (() -> Void)? {
        guard model.isShowingConnectedHome && model.receiver.connected else { return nil }
        return { model.resumeStreamFromHome() }
    }

    private var screen: some View {
        GeometryReader { proxy in
            Group {
                if isStreaming {
                    streamingScreen(in: proxy)
                } else {
                    IdleView(receiver: model.receiver,
                             showSettings: $showSettings,
                             devModeEnabled: $devModeEnabled,
                             resumeStream: resumeAction)
                }
            }
            // The window, not this view: a sheet, the keyboard or the
            // hidden status bar change the view's frame but not the panel.
            .background(WindowObserver { model.updatePanel(window: $0) })
            .sheet(isPresented: $showOnboarding) {
                OnboardingView { onboardingDismissed = true }
            }
        }
    }

    private func streamingScreen(in proxy: GeometryProxy) -> some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            VideoLayerView(displayLayer: model.receiver.displayLayer,
                           receiver: model.receiver,
                           model: model,
                           inputMode: model.effectiveInput,
                           relativePointerActive: sceneInput.engaged,
                           useMetal: metalRenderer,
                           isSettingsPresented: showSettings)
                .id(metalRenderer)   // rebuild the layer tree on toggle
                .ignoresSafeArea()
            if devModeEnabled && showFPSPill {
                VStack {
                    HStack {
                        Spacer()
                        CompactFPSPill(stats: model.receiver.perf)
                            .padding(.top, 12)
                            .padding(.trailing, 70)
                    }
                    Spacer()
                }
                .allowsHitTesting(false)
            }
            if showAnalytics {
                VStack {
                    Spacer()
                    PerfOverlay(stats: model.receiver.perf,
                                videoSize: model.receiver.videoSize)
                        .padding(.bottom, 10)
                }
                .allowsHitTesting(false)   // never block touch input
            }
            if let image = model.frozenFrame {
                FrozenFrameView(image: image) { model.frozenFrame = nil }
            } else {
                StreamQuickControls(model: model, size: proxy.size, safeArea: proxy.safeAreaInsets,
                                    expanded: $isQuickMenuOpen, pointerDeviceAvailable: sceneInput.hasMouse)
            }
        }
    }
}

// MARK: - Idle view (no Mac connected) — refined studio look, follows light/dark

struct IdleView: View {
    @ObservedObject var receiver: StreamReceiver
    @Binding var showSettings: Bool
    @Binding var devModeEnabled: Bool
    var resumeStream: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    private var maxHz: Int { UIScreen.main.maximumFramesPerSecond }
    private var supportsHEVC: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }

    var body: some View {
        ZStack {
            // Subtle ambient studio glow
            LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.05, green: 0.07, blue: 0.13), Color(red: 0.03, green: 0.04, blue: 0.08)]
                    : [Color(red: 0.95, green: 0.96, blue: 0.99), Color(.systemBackground)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            RadialGradient(
                colors: [
                    Color(red: 0.28, green: 0.48, blue: 0.98).opacity(colorScheme == .dark ? 0.22 : 0.12),
                    Color.clear
                ],
                center: .init(x: 0.5, y: 0.28),
                startRadius: 10,
                endRadius: 340
            )
            .ignoresSafeArea()

            VStack(spacing: 24) {
                Spacer()

                // App icon with subtle glass rim and glow
                Image("AppLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 112, height: 112)
                    .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .strokeBorder(Color.white.opacity(colorScheme == .dark ? 0.18 : 0.45), lineWidth: 1)
                    )
                    .shadow(color: Color(red: 0.22, green: 0.44, blue: 0.95).opacity(0.28), radius: 24, y: 10)

                VStack(spacing: 10) {
                    Text("Wuyu Display")
                        .font(.system(size: 34, weight: .bold, design: .rounded))

                    // Live status pill
                    let listenerError = receiver.status.localizedCaseInsensitiveContains("failed")
                    HStack(spacing: 8) {
                        Circle()
                            .fill(receiver.connected
                                  ? Color(red: 0.20, green: 0.85, blue: 0.52)
                                  : listenerError ? Color.red : Color.orange)
                            .frame(width: 8, height: 8)
                        Text(receiver.connected
                             ? (resumeStream == nil ? "已连接 · 等待画面" : "已连接 · 串流已暂停")
                             : listenerError
                                 ? "端口 9000 被占用，请关闭旧版 App 后重试"
                                 : "等待 Mac 连接（端口 9000）")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary.opacity(0.85))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75))

                    // Hardware capability chips
                    HStack(spacing: 8) {
                        capabilityChip(maxHz >= 120 ? "\(maxHz)Hz ProMotion" : "\(maxHz)Hz",
                                       icon: "bolt.fill",
                                       tint: Color(red: 0.22, green: 0.60, blue: 1.0))
                        if supportsHEVC {
                            capabilityChip("HEVC 硬解", icon: "cpu", tint: .indigo)
                        }
                        if devModeEnabled {
                            capabilityChip("开发者模式", icon: "gauge.with.dots.needle.67percent", tint: .green)
                        }
                    }
                }

                // Quick-start glass card
                VStack(alignment: .leading, spacing: 14) {
                    HintRow("插上 USB-C 线并在 Mac 上打开 Wuyu Display（最低延迟 · 120Hz）",
                            systemImage: "cable.connector")
                    HintRow("或在同 WiFi 下于 Mac 端选择「\(receiver.serviceName)」",
                            systemImage: "wifi")
                    HintRow("支持妙控键盘、触控板、双向扬声器与麦克风",
                            systemImage: "keyboard")
                }
                .font(.subheadline)
                .padding(20)
                .frame(maxWidth: 460, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                )

                Spacer()

                if let resumeStream {
                    Button(action: resumeStream) {
                        Label("返回 Mac 画面", systemImage: "rectangle.on.rectangle")
                            .font(.headline)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.24, green: 0.46, blue: 0.96))
                    .accessibilityIdentifier("resumeMacStream")
                }

                // Action bar: Settings + Quick FPS Developer toggle
                HStack(spacing: 12) {
                    Button {
                        showSettings = true
                    } label: {
                        Label("设置与开发者模式", systemImage: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Color(red: 0.24, green: 0.46, blue: 0.96))

                    Button {
                        devModeEnabled.toggle()
                    } label: {
                        Label(devModeEnabled ? "帧率显示：开" : "帧率显示：关",
                              systemImage: devModeEnabled ? "speedometer" : "gauge.with.needle")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(.bordered)
                    .tint(devModeEnabled ? .green : .secondary)
                }

                Text("串流时轻点右上角浮窗，打开快捷控制。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 10)
            }
            .padding()
        }
    }

    private func capabilityChip(_ text: String, icon: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
            Text(text)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(tint.opacity(0.14), in: Capsule())
    }
}

/// One hint line: the symbol centered in a fixed-width column, so every
/// row's text starts at the same edge whatever the symbol's width, and the
/// text wraps instead of truncating.
struct HintRow: View {
    let text: String
    let systemImage: String
    @ScaledMetric(relativeTo: .subheadline) private var iconWidth: CGFloat = 24

    init(_ text: String, systemImage: String) {
        self.text = text
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: systemImage)
                .frame(width: iconWidth)
            Text(text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - First-run onboarding (the Mac app is required to connect)

/// Shown on first launch / while the device has never connected: OpenDisplay
/// is two apps, and the iOS side is useless without the Mac app running.
struct OnboardingView: View {
    @Environment(\.dismiss) private var dismiss
    let onClose: () -> Void

    var body: some View {
        AdaptiveNavigation {
            ScrollView {
                VStack(spacing: 28) {
                    Image(systemName: "laptopcomputer.and.iphone")
                        .font(.system(size: 56, weight: .light))
                        .foregroundStyle(.tint)
                        .padding(.top, 24)

                    VStack(spacing: 10) {
                        Text("欢迎使用 Wuyu Display")
                            .font(.title2.bold())
                            .multilineTextAlignment(.center)
                        Text("Wuyu Display 可将此 \(deviceKind) 变成 Mac 的 120Hz 扩展屏，支持妙控键盘、触控板以及 iPad 扬声器与麦克风。")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        HintRow("在 Mac mini 上打开 Wuyu Display", systemImage: "1.circle.fill")
                        HintRow("用 USB-C 线直连或接入同一 WiFi", systemImage: "2.circle.fill")
                        HintRow("保持此界面打开，自动开始 120Hz 串流", systemImage: "3.circle.fill")
                    }
                    .font(.subheadline)
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 16))

                    Text("连接后随时摇一摇 \(deviceKind) 可打开设置，开关性能监控、扬声器与麦克风。")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .padding()
            }
            .navigationTitle("Welcome")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Close") {
                        onClose()
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - Settings / help sheet

struct SettingsView: View {
    @ObservedObject var receiver: StreamReceiver
    @ObservedObject var model: ReceiverModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("devModeEnabled") private var devModeEnabled = false
    @AppStorage("showFPSPill") private var showFPSPill = true
    @AppStorage("showAnalytics") private var showAnalytics = false
    @AppStorage("metalRenderer") private var metalRenderer = false
    @State private var copiedDiagnostics = false

    private var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private var nativeSizeLabel: String {
        let native = UIScreen.main.nativeBounds.size
        let w = Int(max(native.width, native.height))
        let h = Int(min(native.width, native.height))
        return "\(w)×\(h) @\(String(format: "%.0f", UIScreen.main.nativeScale))x"
    }

    private func diagnosticSummaryText() -> String {
        let p = receiver.perf
        let audio = model.audioEngine.telemetry
        return """
        Wuyu Display \(version) (\(deviceKind))
        Panel: \(nativeSizeLabel), max \(UIScreen.main.maximumFramesPerSecond)Hz, HEVC=\(VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))
        Stream: \(p.transport) \(p.codec) \(Int(receiver.videoSize.width))x\(Int(receiver.videoSize.height)) RX=\(p.fps)fps target=\(p.negotiatedFps)fps link=\(p.displayLinkHz)Hz cap=\(p.capFps)fps
        Latency: e2e50=\(Int(p.e2eP50))ms e2e95=\(Int(p.e2eP95))ms enc50=\(Int(p.encodeP50))ms rtt=\(String(format: "%.1f", p.rttMs))ms mbps=\(String(format: "%.1f", p.mbps)) hitches=\(p.hitches) drops=\(p.macEncDrops)/\(p.macNetDrops)
        Audio: spk=\(audio.speakerActive)(\(audio.speakerBufferedMs)ms,drop=\(audio.speakerDropped)) mic=\(audio.micActive) aec=\(audio.voiceProcessingActive) route=\(audio.routeName)
        Protocol: iOS v\(WireProtocol.version) / Mac v\(receiver.macProtocolVersion)
        """
    }

    var body: some View {
        AdaptiveNavigation {
            Form {
                Section("连接状态") {
                    LabeledRow("监听端口", value: "TCP 9000 / UDP 9001")
                    LabeledRow("状态",
                               value: receiver.connected
                                   ? "已连接 (\(receiver.perf.transport))"
                                   : "等待 Mac 连接")
                    if receiver.videoSize != .zero {
                        let codec = receiver.perf.codec.isEmpty ? "" : " · \(receiver.perf.codec)"
                        LabeledRow("当前画面",
                                   value: "\(Int(receiver.videoSize.width))×\(Int(receiver.videoSize.height)) @ \(receiver.fps) fps\(codec)")
                    }
                    if receiver.connected && receiver.perf.e2eP50 > 0 {
                        LabeledRow("端到端延迟",
                                   value: String(format: "%.0f ms (RTT %.1f ms)", receiver.perf.e2eP50, receiver.perf.rttMs))
                    }
                }

                Section {
                    Toggle("开启开发者模式", isOn: $devModeEnabled)
                    if devModeEnabled {
                        Toggle("悬浮实时帧率胶囊（右上角）", isOn: $showFPSPill)
                        Toggle("详细性能监控面板（含双实时波形）", isOn: $showAnalytics)
                        Toggle("Metal 渲染器（实验性 · 可测上屏延迟）", isOn: $metalRenderer)
                            .onChange(of: metalRenderer) { enabled in
                                receiver.setUseMetal(enabled)
                            }
                    } else {
                        Toggle("详细性能监控面板", isOn: $showAnalytics)
                    }
                } header: {
                    Text("开发者模式与帧率检测")
                } footer: {
                    Text("开启开发者模式后，右上角会显示轻量透明帧率胶囊（实时 RX FPS、ProMotion DisplayLink 刷新率、端到端延迟与编码），不遮挡也不拦截触控/鼠标。")
                }

                if devModeEnabled {
                    Section("硬件与管线诊断") {
                        LabeledRow("面板上限", value: "\(UIScreen.main.maximumFramesPerSecond) Hz")
                        LabeledRow("物理分辨率", value: nativeSizeLabel)
                        LabeledRow("硬件解码", value: VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? "HEVC + H.264" : "H.264")
                        LabeledRow("音频路由", value: model.audioEngine.telemetry.routeName)
                        LabeledRow("回声消除 (AEC)", value: model.audioEngine.telemetry.voiceProcessingActive ? "硬件开启" : "关闭")
                        LabeledRow("协议版本", value: "iOS v\(WireProtocol.version) · Mac v\(receiver.macProtocolVersion)")
                        Button {
                            UIPasteboard.general.string = diagnosticSummaryText()
                            copiedDiagnostics = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                copiedDiagnostics = false
                            }
                        } label: {
                            Label(copiedDiagnostics ? "已复制诊断摘要" : "一键复制实时诊断摘要",
                                  systemImage: copiedDiagnostics ? "checkmark.circle.fill" : "doc.on.doc")
                        }
                    }
                }

                Section {
                    ReceiverAudioControls(model: model, detailed: true)
                } header: {
                    Text("音频")
                } footer: {
                    Text("开启麦克风时自动启用硬件回声消除；仅用扬声器时以全立体声播放。Mac 端需安装 WuyuAudio 驱动后在系统输入选择「Wuyu Display Mic」。")
                }

                Section {
                    // Isolated from the receiver: the Status section above
                    // re-renders on every stream update, and a TextField that
                    // rebuilds mid-tap loses focus (the "tap twice to edit"
                    // bug). This subview owns its focus and doesn't observe
                    // the receiver, so it survives those rebuilds.
                    DeviceNameField { receiver.setServiceName($0) }
                } header: {
                    Text("设备名称")
                } footer: {
                    Text("在 Mac 端 Wuyu Display 的 WiFi 列表中显示的名称。")
                }

                Section {
                    Button("打开 iOS 系统设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    NavigationLink {
                        DiagnosticsLogView()
                    } label: {
                        Label("查看连接日志", systemImage: "doc.text.magnifyingglass")
                    }
                } header: {
                    Text("权限与日志")
                } footer: {
                    Text("WiFi 连接需开启本地网络权限；使用 iPad 麦克风需授予麦克风权限。")
                }

                Section {
                    Label("USB-C 直连：插上线并打开 Mac 端 Wuyu Display（最低延迟 · 120Hz）。",
                          systemImage: "cable.connector")
                    Label("串流手势：三指双击屏幕 或 摇一摇\(deviceKind) 随时呼出本设置页。",
                          systemImage: "hand.tap")
                    Label("妙控键盘与触控板：实体按键、光标悬停、右键、双指滚动均原生直通。",
                          systemImage: "keyboard")
                } header: {
                    Text("使用说明")
                }

                Section("关于") {
                    LabeledRow("应用", value: "Wuyu Display")
                    LabeledRow("版本", value: version)
                }
            }
            .navigationTitle("Wuyu Display")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

/// `NavigationStack` where it exists (iOS 16), a single-column
/// `NavigationView` on the iOS 15 floor. Both sheets here are one level deep,
/// so the two behave the same; this keeps the modern API where it is available.
struct AdaptiveNavigation<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        if #available(iOS 16, *) {
            NavigationStack { content() }
        } else {
            NavigationView { content() }
                .navigationViewStyle(.stack)
        }
    }
}

/// `LabeledContent` where it exists (iOS 16, with its VoiceOver pairing of
/// label and value); the equivalent HStack on the iOS 15 floor.
struct LabeledRow: View {
    let title: String
    let value: String
    init(_ title: String, value: String) { self.title = title; self.value = value }
    var body: some View {
        if #available(iOS 16, *) {
            LabeledContent(title, value: value)
        } else {
            HStack {
                Text(title)
                Spacer()
                Text(value)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

extension View {
    /// Hide the home indicator while streaming. `persistentSystemOverlays`
    /// is iOS 16; on iOS 15 the indicator simply stays, which is what the
    /// app did before it existed.
    @ViewBuilder
    func systemOverlaysHidden(_ hidden: Bool) -> some View {
        if #available(iOS 16, *) {
            persistentSystemOverlays(hidden ? .hidden : .automatic)
        } else {
            self
        }
    }
}

/// The device-name editor, deliberately kept out of any high-frequency
/// @ObservedObject so streaming updates can't rebuild it and steal focus.
private struct DeviceNameField: View {
    @AppStorage("deviceName") private var deviceName = UIDevice.current.name
    @FocusState private var focused: Bool
    let onChange: (String) -> Void

    var body: some View {
        TextField("Device name", text: $deviceName)
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
            .focused($focused)
            .onChange(of: deviceName) { name in onChange(name) }
    }
}

// MARK: - Model

@MainActor
final class ReceiverModel: ObservableObject {
    let receiver: StreamReceiver
    let audioEngine = IPadAudioEngine()
    weak var videoView: VideoLayerView.VideoView?
    let cursorLocations = PassthroughSubject<CGPoint?, Never>()
    @Published var frozenFrame: UIImage?
    @Published var inputMode = StreamInputMode(rawValue: UserDefaults.standard.string(forKey: "streamInputMode") ?? "") ?? .normal {
        didSet { UserDefaults.standard.set(inputMode.rawValue, forKey: "streamInputMode") }
    }
    @Published var trackpadOnMainDisplay = UserDefaults.standard.bool(forKey: "trackpadOnMainDisplay") {
        didSet { UserDefaults.standard.set(trackpadOnMainDisplay, forKey: "trackpadOnMainDisplay") }
    }
    var effectiveInput: StreamInputMode { frozenFrame == nil ? inputMode : .display }

    func freezeFrame() -> Bool {
        let buffer: CVPixelBuffer?
        if let renderer = videoView?.metalRenderer {
            buffer = renderer.latestImage()
        } else if #available(iOS 17.4, *) {
            buffer = receiver.displayLayer.sampleBufferRenderer.displayedPixelBuffer()
        } else {
            return false
        }
        guard let buffer else { return false }
        let frame = CIImage(cvPixelBuffer: buffer)
        guard let cg = CIContext().createCGImage(frame, from: frame.extent) else { return false }
        frozenFrame = UIImage(cgImage: cg)
        return true
    }
    private let decodesHEVC: Bool
    private var started = false
    private var cancellables = Set<AnyCancellable>()
    @Published private var macSpeakerAllowed = false
    @Published private var macMicAllowed = false
    @Published private var macMicStandby = false
    @Published private var supportsAudioSync = false
    @Published private var localSpeakerEnabled = UserDefaults.standard.object(forKey: "ipadSpeakerEnabled") as? Bool ?? true
    @Published private var localMicAllowed = UserDefaults.standard.bool(forKey: "ipadMicEnabled")
    private var audioNegotiatedForGeneration: UInt64?
    private var currentAudioGeneration: UInt64 = 0
    private var inForeground = true
    @Published private(set) var isShowingConnectedHome = false
    @Published private(set) var picturePreset = ReceiverPicturePreset(
        rawValue: UserDefaults.standard.string(forKey: "receiverPicturePreset") ?? ""
    ) ?? .automatic
    private let telemetryStateLock = NSLock()
    private weak var activePanelRateHold: PanelRateHold?
    private var keyboardFocusedState = false

    func attachTelemetrySources(panelRateHold: PanelRateHold?) {
        telemetryStateLock.lock()
        activePanelRateHold = panelRateHold
        telemetryStateLock.unlock()
    }

    func setKeyboardFocused(_ focused: Bool) {
        telemetryStateLock.lock()
        keyboardFocusedState = focused
        telemetryStateLock.unlock()
    }

    init() {
        // Offer HEVC wherever the hardware decodes it (A9 and later; the A8/A8X
        // iPads stay on H.264). Panels here fit H.264's raster anyway, so HEVC
        // buys quality per bit, which matters most over WiFi.
        var decodesHEVC = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        #if DEBUG
        // The simulator has no hardware decoder; -forceHEVCOffer YES exercises
        // the HEVC receive path there with software decode.
        if UserDefaults.standard.bool(forKey: "forceHEVCOffer") { decodesHEVC = true }
        #endif
        self.decodesHEVC = decodesHEVC
        receiver = StreamReceiver(displayLayer: AVSampleBufferDisplayLayer(),
                                  deviceKind: deviceKind,
                                  fallbackServiceName: UIDevice.current.name,
                                  keepsPictureOnReconnect: true)
        receiver.setRequestedStreamQuality(picturePreset.wireValue)
        // Seed with the whole screen in landscape; the view replaces it with
        // its window size on first layout, before any Mac connects.
        let native = UIScreen.main.nativeBounds.size   // portrait pixels
        applyPanel(pixelsWide: Int(max(native.width, native.height)),
                   pixelsHigh: Int(min(native.width, native.height)),
                   scale: Double(UIScreen.main.nativeScale),
                   displayMaxFrameRate: UIScreen.main.maximumFramesPerSecond)
        if let budget = DecodeBudget.maxPixelsPerSecond(model: DecodeBudget.currentModel) {
            receiver.setDecodeBudget(maxPixelsPerSecond: budget)
        }
        let savedName = UserDefaults.standard.string(forKey: "deviceName")
        receiver.serviceName = (savedName?.isEmpty == false) ? savedName! : UIDevice.current.name
        receiver.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        receiver.onAudioPacket = { [weak audioEngine] packet, transport, captureLag in
            audioEngine?.enqueueSpeaker(packet, transport: transport, captureLagMs: captureLag)
        }
        receiver.setTelemetryProvider { [weak self] in
            guard let self else { return ReceiverExtraTelemetry() }
            self.telemetryStateLock.lock()
            let hold = self.activePanelRateHold
            let kbFocused = self.keyboardFocusedState
            self.telemetryStateLock.unlock()
            let audio = self.audioEngine.telemetry
            return ReceiverExtraTelemetry(
                displayLinkHz: Int((hold?.measuredHz ?? 0).rounded()),
                audioSpeakerActive: audio.speakerActive,
                audioSpeakerMs: audio.speakerBufferedMs,
                audioSpeakerDropped: audio.speakerDropped,
                audioMicActive: audio.micActive,
                audioAecActive: audio.voiceProcessingActive,
                audioRoute: audio.routeName,
                keyboardFocused: kbFocused
            )
        }
        audioEngine.onMicPacket = { [weak receiver] data, generation in
            receiver?.sendBinaryAudioFrame(data, generation: generation)
        }
        receiver.onAudioSessionReset = { [weak self] newGeneration in
            guard let self else { return }
            self.currentAudioGeneration = newGeneration
            self.audioNegotiatedForGeneration = nil
            self.macSpeakerAllowed = false
            self.macMicAllowed = false
            self.macMicStandby = false
            self.supportsAudioSync = false
            self.audioEngine.stop()
        }
        receiver.onAudioConfig = { [weak self] speaker, mic, micStandby, supportsSync, generation in
            guard let self else { return }
            guard generation == self.currentAudioGeneration else { return }
            self.audioNegotiatedForGeneration = generation
            if supportsSync,
               self.macSpeakerAllowed != speaker || self.macMicAllowed != mic
                || self.macMicStandby != micStandby || !self.supportsAudioSync {
                Log.info("synced audio settings (speaker=\(speaker), mic=\(mic), micStandby=\(micStandby))")
            }
            if self.macSpeakerAllowed != speaker { self.macSpeakerAllowed = speaker }
            if self.macMicAllowed != mic { self.macMicAllowed = mic }
            if self.macMicStandby != micStandby { self.macMicStandby = micStandby }
            if self.supportsAudioSync != supportsSync { self.supportsAudioSync = supportsSync }
            self.refreshAudioState()
        }
        receiver.$connected
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] connected in
                guard let self else { return }
                if !connected {
                    self.audioNegotiatedForGeneration = nil
                    self.macSpeakerAllowed = false
                    self.macMicAllowed = false
                    self.macMicStandby = false
                    self.supportsAudioSync = false
                    if self.isShowingConnectedHome {
                        self.isShowingConnectedHome = false
                        self.receiver.setRenderingPaused(!self.inForeground)
                    }
                }
                self.refreshAudioState()
            }
            .store(in: &cancellables)
    }

    var speakerEnabled: Bool { supportsAudioSync ? macSpeakerAllowed : localSpeakerEnabled }
    var micEnabled: Bool { supportsAudioSync ? macMicStandby : localMicAllowed }
    var needsLocalMicConsent: Bool { supportsAudioSync && macMicStandby && !localMicAllowed }

    func setAudioEnabled(_ channel: AudioChannel, enabled: Bool) {
        if supportsAudioSync {
            if channel == .mic && enabled && !localMicAllowed { allowLocalMic() }
            receiver.requestAudioChange(channel, enabled: enabled, generation: currentAudioGeneration)
        } else {
            switch channel {
            case .speaker:
                localSpeakerEnabled = enabled
                UserDefaults.standard.set(enabled, forKey: "ipadSpeakerEnabled")
            case .mic:
                localMicAllowed = enabled
                UserDefaults.standard.set(enabled, forKey: "ipadMicEnabled")
            }
            refreshAudioState()
        }
    }

    func allowLocalMic() {
        localMicAllowed = true
        UserDefaults.standard.set(true, forKey: "ipadMicEnabled")
        refreshAudioState()
    }

    private func refreshAudioState() {
        let negotiated = audioNegotiatedForGeneration == currentAudioGeneration
        let active = receiver.connected && inForeground && negotiated && !isShowingConnectedHome
        audioEngine.setActive(
            active,
            speaker: speakerEnabled && macSpeakerAllowed,
            mic: localMicAllowed && macMicAllowed,
            generation: currentAudioGeneration
        )
    }

    func setPicturePreset(_ preset: ReceiverPicturePreset) {
        guard picturePreset != preset, receiver.supportsReceiverQuality else { return }
        picturePreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: "receiverPicturePreset")
        receiver.setRequestedStreamQuality(preset.wireValue)
    }

    func showConnectedHome() {
        guard receiver.connected else { return }
        receiver.restorePhysicalDisplayIfNeeded()
        isShowingConnectedHome = true
        receiver.sendKeyReset()
        receiver.setRenderingPaused(true)
        refreshAudioState()
    }

    func resumeStreamFromHome() {
        guard isShowingConnectedHome else { return }
        isShowingConnectedHome = false
        receiver.setRenderingPaused(!inForeground)
        refreshAudioState()
    }

    /// The window this app renders into, kept to re-read on activation.
    private weak var panelWindow: UIWindow?

    /// Announce the window this app renders into. A rotation, a fold or
    /// unfold (iPhone Duo) and a multitasking resize all land here, so the
    /// Mac always builds its virtual display for what is on screen.
    func updatePanel(window: UIWindow) {
        panelWindow = window
        // The window's own screen: an iPhone Duo's outer and inner screens
        // differ in size, and may in refresh rate. nativeScale, not scale:
        // the Plus phones render at 3x and downsample, and the Mac should
        // size for the pixels the panel actually has.
        // A background scene is laid out for the app switcher's snapshot,
        // possibly in another orientation; nobody sees it, so the Mac keeps
        // its desktop. sceneDidActivate re-reads the window on return.
        guard let scene = window.windowScene,
              scene.activationState != .background,
              scene.activationState != .unattached else { return }
        let screen = scene.screen
        guard let panel = ReceiverPanelGeometry(window: window.bounds.size,
                                                screen: screen.bounds.size,
                                                nativePixels: screen.nativeBounds.size,
                                                nativeScale: screen.nativeScale)
        else { return }
        applyPanel(pixelsWide: panel.pixelsWide, pixelsHigh: panel.pixelsHigh,
                   scale: panel.scale, displayMaxFrameRate: screen.maximumFramesPerSecond)
    }

    private func applyPanel(pixelsWide w: Int, pixelsHigh h: Int, scale: Double,
                            displayMaxFrameRate: Int) {
        // HEVC is bounded by the window in either orientation, so a large
        // mirrored Mac display is scaled to what this window can show
        // instead of sent in full.
        let longSide = max(w, h)
        let targetRate = max(60, displayMaxFrameRate)
        let limitsChanged = receiver.setDecodeLimits(
            maxEncodeWide: nil, maxEncodeHigh: nil,
            hevc: decodesHEVC
                ? VideoCapability(codec: "hevc", maxWidth: longSide, maxHeight: longSide,
                                  maxFrameRate: targetRate)
                : nil)
        receiver.setPanel(pixelsWide: w, pixelsHigh: h, scale: scale,
                          displayMaxFrameRate: displayMaxFrameRate,
                          limitsChanged: limitsChanged)
    }

    func start() {
        guard !started else { return }
        started = true
        receiver.start(port: 9000)
    }

    // MARK: - Lock vs app switch vs app quit

    // A plain app switch keeps the session (and the Mac's virtual display,
    // and therefore the user's window arrangement) alive INDEFINITELY. The
    // assertion buys ~30s of live pings; after iOS suspends us the kernel
    // still accepts the Mac's redials, so the session survives untouched
    // until we return. Only a device lock (deliberate "screen off") or the
    // app being quit ends the session. Known hole: a lock that happens
    // after we're already suspended is undetectable — no code runs and the
    // kernel behaves identically — so the display stays up until the user
    // returns or the app dies.
    private var backgroundToken: UIBackgroundTaskIdentifier = .invalid

    func sceneDidBackground() {
        inForeground = false
        receiver.restorePhysicalDisplayIfNeeded()
        audioEngine.stop()
        receiver.sendKeyReset()
        // Known limitation: lock detection rides the protected-data signal,
        // which only fires when a passcode is set AND "Require Passcode" is
        // Immediately (the Face ID default). Other configurations make a
        // lock indistinguishable from an app switch, so those keep the
        // session like a backgrounded app would.
        if !UIApplication.shared.isProtectedDataAvailable {
            // Backgrounded because the device locked, not an app switch.
            Log.info("backgrounded by device lock — sleeping now")
            goToSleep()
            return
        }
        Log.info("app switched away — keeping the session, rendering paused")
        beginBackgroundAssertion()
        receiver.setRenderingPaused(true)
    }

    func sceneDidActivate() {
        inForeground = true
        endBackgroundAssertion()
        receiver.setRenderingPaused(isShowingConnectedHome)
        // A fold while the app was in the background: announce the screen it
        // came back on before a redialing Mac rebuilds for the old one.
        if let panelWindow { updatePanel(window: panelWindow) }
        receiver.ensureListening()
        refreshAudioState()
    }

    func deviceWillLock() {
        inForeground = false
        audioEngine.stop()
        receiver.sendKeyReset()
        Log.info("device locking — sleeping now")
        goToSleep()
    }

    /// Unlock arrives via the protected-data notification, which also fires
    /// when the user unlocks into ANOTHER app while we sit in the background
    /// — don't re-arm the listener or unpause rendering off-screen there;
    /// the real return still comes through scenePhase.
    func deviceDidUnlock() {
        guard UIApplication.shared.applicationState == .active else {
            Log.info("unlocked while backgrounded — staying dormant")
            return
        }
        sceneDidActivate()
    }

    /// User swiped the app away (or iOS terminates us while still running):
    /// ~5s of runtime remain, plenty for the "closing" goodbye that lets the
    /// Mac end the session immediately instead of after its silence grace.
    func appWillTerminate() {
        Log.info("app terminating — closing session")
        receiver.shutDown()
    }

    private func goToSleep() {
        receiver.enterSleep { [weak self] in
            DispatchQueue.main.async { self?.endBackgroundAssertion() }
        }
    }

    private func beginBackgroundAssertion() {
        guard backgroundToken == .invalid else { return }
        backgroundToken = UIApplication.shared.beginBackgroundTask { [weak self] in
            // Suspension takes us now; the session stays up by design (the
            // kernel keeps accepting for us) — just release the assertion.
            self?.endBackgroundAssertion()
        }
    }

    private func endBackgroundAssertion() {
        guard backgroundToken != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundToken)
        backgroundToken = .invalid
    }
}

// MARK: - Touch sampling

extension UIEvent {
    /// Every position UIKit recorded for `touch` in this update, oldest first.
    ///
    /// The panel samples faster than UIKit delivers, so a single `touchesMoved`
    /// stands for several real positions. This batch is that whole history and
    /// its *last* entry is `touch` itself, so forward the list as it comes:
    /// sending `touch` alongside it puts the newest sample ahead of its own
    /// history and emits it twice, which reads as backtracking on fast strokes.
    /// Falls back to the touch alone when UIKit coalesced nothing.
    func samples(for touch: UITouch) -> [UITouch] {
        let batch = coalescedTouches(for: touch) ?? []
        return batch.isEmpty ? [touch] : batch
    }
}

// MARK: - Window size

/// Reports the window it sits in when attached and on every layout. It
/// fills the root view, so a rotation, a fold or a multitasking resize lays
/// it out; reports of an unchanged window cost nothing (setPanel ignores
/// them).
private struct WindowObserver: UIViewRepresentable {
    let onLayout: (UIWindow) -> Void

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.isUserInteractionEnabled = false
        view.onLayout = onLayout
        return view
    }

    func updateUIView(_ view: ObserverView, context: Context) {
        view.onLayout = onLayout
    }

    final class ObserverView: UIView {
        var onLayout: ((UIWindow) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { onLayout?(window) }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if let window { onLayout?(window) }
        }
    }
}

// MARK: - Video layer host view

/// UIView whose backing layer is the AVSampleBufferDisplayLayer.
/// Forwards touches as normalized video-space coordinates (touchscreen mode).
struct VideoLayerView: UIViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer
    let receiver: StreamReceiver
    let model: ReceiverModel
    let inputMode: StreamInputMode
    let relativePointerActive: Bool
    let useMetal: Bool
    let isSettingsPresented: Bool

    func makeUIView(context: Context) -> VideoView {
        let view = VideoView()
        view.backgroundColor = .black
        view.clipsToBounds = true   // a held frame can be larger than a folded screen
        view.isMultipleTouchEnabled = true
        view.receiver = receiver
        view.model = model
        model.videoView = view
        view.setInputMode(inputMode)
        view.setRelativePointerActive(relativePointerActive)
        view.isSettingsPresented = isSettingsPresented

        Log.info("video view: metal=\(useMetal)")
        if useMetal, let renderer = MetalVideoRenderer() {
            Log.info("metal renderer active")
            view.metalRenderer = renderer
            view.layer.addSublayer(renderer.metalLayer)
            model.attachTelemetrySources(panelRateHold: nil)
            receiver.onDecodedFrame = { [weak renderer] pixelBuffer, captureMs in
                renderer?.render(pixelBuffer, captureMs: captureMs)
            }
            renderer.onPresented = { [weak receiver] presentedTime, captureMs in
                receiver?.recordPresented(presentedTime: presentedTime, captureMs: captureMs)
            }
        } else {
            receiver.onDecodedFrame = nil   // route frames back to AVSBDL
            displayLayer.frame = view.bounds
            view.layer.addSublayer(displayLayer)
            let hold = PanelRateHold.forVideoView()
            view.panelRateHold = hold
            model.attachTelemetrySources(panelRateHold: hold)
            receiver.setOnFrameEnqueued { [weak hold] in hold?.noteFrame() }
        }

        view.inputEngine.normalize = { [weak view] point in
            guard let view, view.inputMode == .normal else { return nil }
            return view.normalized(point)
        }
        view.inputEngine.onPencil = { [weak receiver] phase, x, y, pressure, azimuth, altitude in
            receiver?.sendPencil(phase: phase, x: x, y: y,
                                 pressure: pressure, azimuth: azimuth,
                                 altitude: altitude)
        }
        view.inputEngine.onProximity = { [weak receiver] entering, x, y in
            receiver?.sendProximity(entering: entering, x: x, y: y)
        }
        view.inputEngine.install(on: view)

        // Direct touchscreen two-finger scroll (restricted to direct fingers so
        // it never collides with Magic Keyboard trackpad scrolling).
        let pan = UIPanGestureRecognizer(target: view, action: #selector(VideoView.didTwoFingerPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
        view.addGestureRecognizer(pan)
        let pinch = UIPinchGestureRecognizer(target: view, action: #selector(VideoView.pinchVideo(_:)))
        pinch.allowedTouchTypes = pan.allowedTouchTypes
        view.addGestureRecognizer(pinch)
        let rightClick = UITapGestureRecognizer(target: view, action: #selector(VideoView.didSecondaryTap(_:)))
        rightClick.numberOfTouchesRequired = 2
        rightClick.allowedTouchTypes = pan.allowedTouchTypes
        view.addGestureRecognizer(rightClick)
        for direction: UISwipeGestureRecognizer.Direction in [.up, .down, .left, .right] {
            let swipe = UISwipeGestureRecognizer(target: view, action: #selector(VideoView.desktopSwipe(_:)))
            swipe.numberOfTouchesRequired = 3
            swipe.direction = direction
            swipe.allowedTouchTypes = pan.allowedTouchTypes
            view.addGestureRecognizer(swipe)
        }

        // Magic Keyboard trackpad & mouse scroll wheel (continuous + discrete).
        let trackpadScroll = UIPanGestureRecognizer(target: view, action: #selector(VideoView.didTrackpadScroll(_:)))
        trackpadScroll.allowedScrollTypesMask = .all
        trackpadScroll.allowedTouchTypes = []
        view.addGestureRecognizer(trackpadScroll)

        // Magic Keyboard trackpad / mouse hover (cursor movement without click).
        let pointerHover = UIHoverGestureRecognizer(target: view, action: #selector(VideoView.didPointerHover(_:)))
        pointerHover.allowedTouchTypes = [UITouch.TouchType.indirectPointer.rawValue as NSNumber]
        view.addGestureRecognizer(pointerHover)

        // Magic Keyboard two-finger tap / mouse secondary click fallback.
        let secondaryTap = UITapGestureRecognizer(target: view, action: #selector(VideoView.didSecondaryTap(_:)))
        secondaryTap.buttonMaskRequired = .secondary
        secondaryTap.allowedTouchTypes = [UITouch.TouchType.indirectPointer.rawValue as NSNumber]
        view.addGestureRecognizer(secondaryTap)

        // Three-finger double tap on screen opens Settings & Developer Mode even
        // when the iPad is docked on a Magic Keyboard.
        let threeFingerSettings = UITapGestureRecognizer(target: view, action: #selector(VideoView.didThreeFingerDoubleTap(_:)))
        threeFingerSettings.numberOfTouchesRequired = 3
        threeFingerSettings.numberOfTapsRequired = 2
        threeFingerSettings.allowedTouchTypes = [UITouch.TouchType.direct.rawValue as NSNumber]
        view.addGestureRecognizer(threeFingerSettings)

        // Hide the iPadOS circular cursor while streaming so only the Mac's
        // native 120Hz cursor sprite renders (no double cursor).
        view.addInteraction(UIPointerInteraction(delegate: view))

        // Local cursor echo: position updates ride the ~2ms control path
        // instead of the ~30ms video path, so the pointer feels native.
        receiver.onCursor = { [weak view] x, y, visible in
            view?.moveCursor(x: x, y: y, visible: visible)
        }
        receiver.onCursorImage = { [weak view] image, anchor, normSize in
            view?.setCursorSprite(image, anchor: anchor, normSize: normSize)
        }
        // Replay the sprite/position that arrived before this view existed
        // (first frames land after the connect-time sprite) or that the
        // previous view held (metal-renderer toggle rebuilds the view tree).
        if let sprite = receiver.cursorSprite {
            view.setCursorSprite(sprite.image, anchor: sprite.anchor, normSize: sprite.normSize)
        }
        let state = receiver.cursorState
        view.moveCursor(x: state.x, y: state.y, visible: state.visible)
        return view
    }

    func updateUIView(_ uiView: VideoView, context: Context) {
        let wasSettingsPresented = uiView.isSettingsPresented
        uiView.isSettingsPresented = isSettingsPresented
        if isSettingsPresented && !wasSettingsPresented {
            uiView.receiver?.sendKeyReset()
        } else if !isSettingsPresented && wasSettingsPresented {
            uiView.claimKeyboardFocusIfReady()
        }
        uiView.setInputMode(inputMode)
        uiView.setRelativePointerActive(relativePointerActive)
        uiView.updateVideoSize(receiver.videoSize)
    }

    final class VideoView: UIView, UIPointerInteractionDelegate {
        weak var receiver: StreamReceiver?
        weak var model: ReceiverModel?
        var metalRenderer: MetalVideoRenderer?
        /// AVSampleBufferDisplayLayer path: keeps a ProMotion panel (iPhone or iPad)
        /// at 120 Hz while this view shows a moving picture.
        var panelRateHold: PanelRateHold?
        let inputEngine = InputCaptureEngine()
        var isSettingsPresented = false
        private(set) var inputMode: StreamInputMode = .normal
        private var zoom: CGFloat = 1
        private var zoomOffset: CGPoint = .zero

        func setInputMode(_ mode: StreamInputMode) {
            guard inputMode != mode else { return }
            if downSent { receiver?.sendTouch(phase: "cancelled", x: lastNorm.x, y: lastNorm.y) }
            discardPendingDown()
            inputEngine.cancelInput()
            receiver?.sendKeyReset()
            activePointerButton = nil
            twoFingerActive = false
            resetZoom()
            inputMode = mode
            Log.info("Stream input: " + mode.rawValue)
        }

        func resetZoom() {
            zoom = 1
            zoomOffset = .zero
            setNeedsLayout()
        }

        private func constrainZoom() {
            guard let rect = videoRect() else { return }
            let limitX = max(0, (rect.width - bounds.width) / 2)
            let limitY = max(0, (rect.height - bounds.height) / 2)
            zoomOffset.x = min(limitX, max(-limitX, zoomOffset.x))
            zoomOffset.y = min(limitY, max(-limitY, zoomOffset.y))
            setNeedsLayout()
        }

        @objc func pinchVideo(_ pinch: UIPinchGestureRecognizer) {
            guard inputMode == .normal, !isSettingsPresented else { return }
            switch pinch.state {
            case .began, .changed:
                let center = pinch.location(in: self)
                let previous = zoom
                zoom = min(4, max(1, previous * pinch.scale))
                pinch.scale = 1
                let delta = 1 - zoom / previous
                zoomOffset.x += (center.x - bounds.midX - zoomOffset.x) * delta
                zoomOffset.y += (center.y - bounds.midY - zoomOffset.y) * delta
                constrainZoom()
            case .ended, .cancelled:
                if zoom < 1.05 { resetZoom() }
                Log.info("Local zoom: " + String(format: "%.2f", zoom))
            default: break
            }
        }

        @objc func desktopSwipe(_ swipe: UISwipeGestureRecognizer) {
            guard inputMode == .normal, !isSettingsPresented, swipe.state == .ended else { return }
            Log.info("Desktop swipe: \(swipe.direction.rawValue)")
            switch swipe.direction {
            case .left: receiver?.sendKeyTap(hidCode: 0x4f, modifiers: RemoteModifiers.control)
            case .right: receiver?.sendKeyTap(hidCode: 0x50, modifiers: RemoteModifiers.control)
            case .up: receiver?.sendKeyTap(hidCode: 0x52, modifiers: RemoteModifiers.control)
            case .down: receiver?.sendKeyTap(hidCode: 0x44)
            default: break
            }
        }

        // Magic Keyboard & trackpad state.
        private var activePointerButton: Int?
        private var lastSecondaryTouchTime: CFAbsoluteTime = 0
        private var lastTrackpadPan = CGPoint.zero
        private var activeObserver: NSObjectProtocol?

        override var canBecomeFirstResponder: Bool { true }

        func installFocusObserver() {
            guard activeObserver == nil else { return }
            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.claimKeyboardFocusIfReady()
            }
        }

        deinit {
            if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
        }

        func claimKeyboardFocusIfReady() {
            guard !isSettingsPresented, window != nil, !isFirstResponder else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.isSettingsPresented, self.window != nil, !self.isFirstResponder else { return }
                if self.becomeFirstResponder() {
                    self.model?.setKeyboardFocused(true)
                }
            }
        }

        override func becomeFirstResponder() -> Bool {
            let ok = super.becomeFirstResponder()
            if ok { model?.setKeyboardFocused(true) }
            return ok
        }

        override func resignFirstResponder() -> Bool {
            model?.setKeyboardFocused(false)
            receiver?.sendKeyReset()
            return super.resignFirstResponder()
        }

        @objc func didThreeFingerDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            NotificationCenter.default.post(name: .openSettingsRequested, object: nil)
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow == nil {
                receiver?.sendKeyReset()
            }
            super.willMove(toWindow: newWindow)
        }

        // MARK: - UIPointerInteractionDelegate

        func pointerInteraction(_ interaction: UIPointerInteraction,
                                regionFor request: UIPointerRegionRequest,
                                defaultRegion: UIPointerRegion) -> UIPointerRegion? {
            defaultRegion
        }

        func pointerInteraction(_ interaction: UIPointerInteraction,
                                styleFor region: UIPointerRegion) -> UIPointerStyle? {
            guard receiver?.connected == true else { return nil }
            return .hidden()
        }

        // MARK: - Hardware Keyboard (Magic Keyboard)

        private static func remoteModifiers(from flags: UIKeyModifierFlags) -> UInt64 {
            var mods: UInt64 = 0
            if flags.contains(.shift)      { mods |= RemoteModifiers.shift }
            if flags.contains(.control)    { mods |= RemoteModifiers.control }
            if flags.contains(.alternate)  { mods |= RemoteModifiers.alternate }
            if flags.contains(.command)    { mods |= RemoteModifiers.command }
            if flags.contains(.alphaShift) { mods |= RemoteModifiers.capsLock }
            return mods
        }

        private func handlePresses(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress> {
            guard inputMode != .display else { return [] }
            guard !isSettingsPresented, receiver?.connected == true else { return presses }
            var unhandled = Set<UIPress>()
            for press in presses {
                guard let key = press.key else {
                    unhandled.insert(press)
                    continue
                }
                let hid = Int(key.keyCode.rawValue)
                guard hid != 0 else {
                    unhandled.insert(press)
                    continue
                }
                let mods = Self.remoteModifiers(from: key.modifierFlags)
                receiver?.sendKey(hidCode: hid, down: down, modifiers: mods)
            }
            return unhandled
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let unhandled = handlePresses(presses, down: true)
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let unhandled = handlePresses(presses, down: false)
            if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let unhandled = handlePresses(presses, down: false)
            if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
        }

        private let cursorLayer: CALayer = {
            let layer = CALayer()
            layer.isHidden = true
            layer.zPosition = 10
            // Position updates arrive at 120Hz — implicit animations would
            // smear the cursor behind every move.
            layer.actions = ["position": NSNull(), "contents": NSNull(),
                             "bounds": NSNull(), "hidden": NSNull()]
            return layer
        }()
        private var cursorNormSize = CGSize.zero
        private var cursorNorm = CGPoint(x: 0.5, y: 0.5)
        private var cursorVisible = false

        private var lastLoggedLayout = ""

        // Between a resize (rotation, fold, Split View) and the first frame of
        // the desktop the Mac rebuilds for it, the last frame is scaled to
        // cover the new shape and blurred; once the new desktop arrives it
        // swaps in under the blur, which then clears to reveal it.
        private var lastVideoSize = CGSize.zero
        private var settledBounds = CGRect.zero   // the bounds the current video was sized for
        private var holdingStaleFrame = false
        private var holdRelease: DispatchWorkItem?
        private var holdArmedFor = CGRect.zero   // the bounds the fallback reveal was armed for
        private let blurView: UIVisualEffectView = {
            let view = UIVisualEffectView(effect: nil)
            view.isUserInteractionEnabled = false
            view.layer.zPosition = 20   // above the video and the cursor
            return view
        }()

        /// Returns whether a hold just began, so the caller animates into it.
        private func updateHold() -> Bool {
            let video = receiver?.videoSize ?? .zero
            if video != lastVideoSize || video == .zero || settledBounds == .zero
                || bounds == settledBounds {
                lastVideoSize = video
                settledBounds = bounds
                releaseHold()
                return false
            }
            let began = !holdingStaleFrame
            holdingStaleFrame = true
            // A Mac that never sends a new desktop (an older sender, mirror
            // mode, a fixed Display size, or the size settled back on one it
            // already streams) must not leave the picture blurred: reveal
            // what there is. Armed per window shape, not per layout pass:
            // every receiver publish relayouts, and re-arming there would
            // push the reveal out forever.
            if began || bounds != holdArmedFor {
                holdArmedFor = bounds
                holdRelease?.cancel()
                let release = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.settledBounds = self.bounds
                    self.releaseHold()
                    self.setNeedsLayout()
                }
                holdRelease = release
                DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: release)
            }
            if began {
                UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState]) {
                    self.blurView.effect = UIBlurEffect(style: .dark)
                }
            }
            return began
        }

        private func releaseHold() {
            holdRelease?.cancel()
            holdRelease = nil
            guard holdingStaleFrame else { return }
            holdingStaleFrame = false
            // A beat for the first new frame to decode under the blur.
            UIView.animate(withDuration: 0.4, delay: 0.08,
                           options: [.beginFromCurrentState, .curveEaseOut]) {
                self.blurView.effect = nil
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            installFocusObserver()
            updatePanelRate()
            claimKeyboardFocusIfReady()
        }

        /// The screen under a living window can change without a window
        /// change (an iPhone Duo's fold, an external display), and that
        /// relayouts, so layoutSubviews reports it too.
        private var reportedVideoSize: CGSize = .zero

        func updateVideoSize(_ size: CGSize) {
            guard reportedVideoSize != size else { return }
            reportedVideoSize = size
            resetZoom()
        }

        private func updatePanelRate() {
            panelRateHold?.panelRate = window?.windowScene?.screen.maximumFramesPerSecond ?? 0
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            updatePanelRate()
            let holdBegan = updateHold()
            if blurView.superview == nil { addSubview(blurView) }
            blurView.frame = bounds
            CATransaction.begin()
            if holdBegan {
                CATransaction.setAnimationDuration(0.25)
                CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            } else {
                CATransaction.setDisableActions(true)
            }
            // Both renderers draw into the video rect; the metal layer scales
            // its drawable to fill its frame, AVSBDL aspect-fits.
            if let renderer = metalRenderer {
                renderer.metalLayer.frame = videoRect() ?? bounds
            } else {
                layer.sublayers?.first?.frame = videoRect() ?? bounds
            }
            CATransaction.commit()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if cursorLayer.superlayer == nil { layer.addSublayer(cursorLayer) }
            updateCursorLayout()
            CATransaction.commit()
            // Rotation diagnostics — one line per layout change.
            let video = receiver?.videoSize ?? .zero
            let line = "layout: bounds=\(Int(bounds.width))x\(Int(bounds.height))"
                + " video=\(Int(video.width))x\(Int(video.height))"
                + " layer=\(Int(layer.sublayers?.first?.frame.width ?? -1))x\(Int(layer.sublayers?.first?.frame.height ?? -1))"
            if line != lastLoggedLayout {
                lastLoggedLayout = line
                Log.info(line)
            }
        }

        /// Aspect-fit rect of the video inside the view (inverse of normalized()),
        /// or, while a stale frame is held, the rect that covers the view.
        private func videoRect() -> CGRect? {
            guard let video = receiver?.videoSize, video != .zero,
                  bounds.width > 0, bounds.height > 0 else { return nil }
            let fit = min(bounds.width / video.width, bounds.height / video.height)
            let cover = max(bounds.width / video.width, bounds.height / video.height)
            let scale = (holdingStaleFrame ? cover : fit) * zoom
            let size = CGSize(width: video.width * scale, height: video.height * scale)
            return CGRect(x: (bounds.width - size.width) / 2 + zoomOffset.x,
                          y: (bounds.height - size.height) / 2 + zoomOffset.y,
                          width: size.width, height: size.height)
        }

        func moveCursor(x: Double, y: Double, visible: Bool) {
            cursorNorm = CGPoint(x: x, y: y)
            cursorVisible = visible
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.isHidden = !visible || cursorLayer.contents == nil
            updateCursorLayout()
            CATransaction.commit()
            if let rect = videoRect(), visible {
                model?.cursorLocations.send(CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height))
            } else {
                model?.cursorLocations.send(nil)
            }
        }

        func setCursorSprite(_ image: CGImage, anchor: CGPoint, normSize: CGSize) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cursorLayer.contents = image
            cursorLayer.anchorPoint = anchor
            cursorNormSize = normSize
            cursorLayer.isHidden = !cursorVisible
            updateCursorLayout()
            CATransaction.commit()
        }

        private func updateCursorLayout() {
            guard let rect = videoRect(), cursorNormSize != .zero else { return }
            cursorLayer.bounds = CGRect(x: 0, y: 0,
                                        width: cursorNormSize.width * rect.width,
                                        height: cursorNormSize.height * rect.height)
            cursorLayer.position = CGPoint(x: rect.minX + cursorNorm.x * rect.width,
                                           y: rect.minY + cursorNorm.y * rect.height)
        }

        // The video is aspect-fit inside the view; map view coords into the
        // displayed video rect and normalize to [0,1].
        fileprivate func normalized(_ point: CGPoint) -> (x: Double, y: Double)? {
            guard let rect = videoRect() else { return nil }
            let x = (point.x - rect.minX) / rect.width
            let y = (point.y - rect.minY) / rect.height
            return (min(max(x, 0), 1), min(max(y, 0), 1))
        }

        private func isDirectFinger(_ touch: UITouch) -> Bool {
            touch.type == .direct
        }

        private func isIndirectPointer(_ touch: UITouch) -> Bool {
            touch.type == .indirectPointer
        }

        private func isPencil(_ touch: UITouch) -> Bool {
            touch.type == .pencil
        }

        private var relativePointerActive = false

        func setRelativePointerActive(_ active: Bool) {
            guard relativePointerActive != active else { return }
            if activePointerButton != nil { receiver?.sendKeyReset() }
            activePointerButton = nil
            lastTrackpadPan = .zero
            relativePointerActive = active
        }

        @objc func didPointerHover(_ recognizer: UIHoverGestureRecognizer) {
            guard !relativePointerActive, inputMode != .display, !isSettingsPresented else { return }
            claimKeyboardFocusIfReady()
            guard recognizer.state == .began || recognizer.state == .changed,
                  let n = normalized(recognizer.location(in: self)) else { return }
            let mods = Self.remoteModifiers(from: recognizer.modifierFlags)
            receiver?.sendPointer(phase: "move", button: activePointerButton ?? 0,
                                  x: n.x, y: n.y, modifiers: mods)
        }

        @objc func didTrackpadScroll(_ recognizer: UIPanGestureRecognizer) {
            guard !relativePointerActive, inputMode != .display, !isSettingsPresented else { return }
            guard let video = receiver?.videoSize, video != .zero else { return }
            let mods = Self.remoteModifiers(from: recognizer.modifierFlags)
            switch recognizer.state {
            case .began:
                lastTrackpadPan = .zero
                if let n = normalized(recognizer.location(in: self)) {
                    receiver?.sendPointer(phase: "move", button: activePointerButton ?? 0,
                                          x: n.x, y: n.y, modifiers: mods)
                }
            case .changed:
                let t = recognizer.translation(in: self)
                let scale = (videoRect()?.width ?? bounds.width) / video.width
                guard scale > 0 else { return }
                receiver?.sendScroll(dx: (t.x - lastTrackpadPan.x) / scale,
                                     dy: (t.y - lastTrackpadPan.y) / scale,
                                     modifiers: mods)
                lastTrackpadPan = t
            default:
                lastTrackpadPan = .zero
            }
        }

        @objc func didSecondaryTap(_ recognizer: UITapGestureRecognizer) {
            let direct = recognizer.numberOfTouchesRequired == 2
            guard (direct || !relativePointerActive), !isSettingsPresented, inputMode != .display, !direct || inputMode == .normal,
                  recognizer.state == .ended,
                  CFAbsoluteTimeGetCurrent() - lastSecondaryTouchTime > 0.25,
                  let n = normalized(recognizer.location(in: self)) else { return }
            let mods = Self.remoteModifiers(from: recognizer.modifierFlags)
            if direct { Log.info("Two-finger secondary click") }
            receiver?.sendPointer(phase: "down", button: 1, x: n.x, y: n.y, modifiers: mods)
            receiver?.sendPointer(phase: "up", button: 1, x: n.x, y: n.y, modifiers: mods)
        }

        private func handleIndirectPointer(_ phase: String, _ touches: Set<UITouch>, _ event: UIEvent?) {
            guard !relativePointerActive else { return }
            claimKeyboardFocusIfReady()
            guard let touch = touches.first,
                  let norm = normalized(touch.location(in: self)) else { return }
            let mods = Self.remoteModifiers(from: event?.modifierFlags ?? [])
            let mask = event?.buttonMask ?? []
            let buttonFromMask = mask.contains(.secondary) ? 1 : 0

            switch phase {
            case "began":
                activePointerButton = buttonFromMask
                if buttonFromMask == 1 { lastSecondaryTouchTime = CFAbsoluteTimeGetCurrent() }
                receiver?.sendPointer(phase: "down", button: buttonFromMask,
                                      x: norm.x, y: norm.y, modifiers: mods)
            case "moved":
                guard let btn = activePointerButton else { return }
                if let event {
                    for t in event.samples(for: touch) {
                        if let n = normalized(t.location(in: self)) {
                            receiver?.sendPointer(phase: "drag", button: btn,
                                                  x: n.x, y: n.y, modifiers: mods)
                        }
                    }
                } else {
                    receiver?.sendPointer(phase: "drag", button: btn,
                                          x: norm.x, y: norm.y, modifiers: mods)
                }
            case "ended", "cancelled":
                guard let btn = activePointerButton else { return }
                activePointerButton = nil
                receiver?.sendPointer(phase: "up", button: btn,
                                      x: norm.x, y: norm.y, modifiers: mods)
            default:
                break
            }
        }

        private var twoFingerActive = false
        private var lastPan = CGPoint.zero
        private var lastNorm: (x: Double, y: Double) = (0.5, 0.5)

        @objc func didTwoFingerPan(_ recognizer: UIPanGestureRecognizer) {
            guard inputMode == .normal, !isSettingsPresented else { return }
            if zoom > 1 {
                let t = recognizer.translation(in: self)
                recognizer.setTranslation(.zero, in: self)
                zoomOffset.x += t.x
                zoomOffset.y += t.y
                constrainZoom()
                return
            }
            guard let video = receiver?.videoSize, video != .zero else { return }
            switch recognizer.state {
            case .began:
                twoFingerActive = true
                lastPan = .zero
                // macOS delivers scroll to whatever sits under the cursor, and
                // the cursor no longer follows the fingers now that a press is
                // withheld until it commits. Put it on the gesture once, up
                // front, so the scroll lands on the window being touched. Once
                // only: a real trackpad does not drag the cursor while
                // scrolling, and moving it mid-gesture would change the target.
                if let n = normalized(recognizer.location(in: self)) {
                    lastNorm = n
                    receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
                }
            case .changed:
                let t = recognizer.translation(in: self)
                let scale = (videoRect()?.width ?? bounds.width) / video.width
                // Deltas in video pixels, natural-scrolling direction.
                receiver?.sendScroll(dx: (t.x - lastPan.x) / scale,
                                     dy: (t.y - lastPan.y) / scale)
                lastPan = t
            default:
                twoFingerActive = false
            }
        }

        // A press is only a click once we know a second finger is not coming.
        // Sending `began` on contact posted a mouse-down we then had to take
        // back, and taking it back only works when UIKit happens to deliver
        // `cancelled`; when the pan recognizer misses and we get a plain
        // `ended` instead, that down/up pair *is* a click, which is why every
        // other two-finger scroll opened whatever sat under the first finger.
        // So hold the down until the gesture commits to being one.
        private var pendingDown: (x: Double, y: Double)?
        private var downSent = false
        private var holdTimer: DispatchWorkItem?

        /// Movement (in points) that turns a held press into a drag.
        private let dragSlop: CGFloat = 10
        /// A press this long with no second finger is a deliberate hold, so
        /// commit it: press-and-hold menus and drag handles need the button.
        private let holdDelay: TimeInterval = 0.12
        private var pendingDownPoint: CGPoint = .zero

        /// Emit the withheld `began`, at the point the finger first landed so a
        /// drag starts where the user touched rather than where slop was crossed.
        private func commitPendingDown() {
            guard let p = pendingDown, !downSent else { return }
            downSent = true
            holdTimer?.cancel()
            holdTimer = nil
            receiver?.sendTouch(phase: "began", x: p.x, y: p.y)
        }

        /// Drop the press without a trace. Nothing reached the Mac, so there is
        /// no button to release and no click to suppress.
        private func discardPendingDown() {
            pendingDown = nil
            downSent = false
            holdTimer?.cancel()
            holdTimer = nil
        }

        private func send(_ phase: String, _ touches: Set<UITouch>, _ event: UIEvent?) {
            let fingers = touches.filter { isDirectFinger($0) }
            guard !fingers.isEmpty else { return }
            // Ignore single-finger events while a two-finger gesture runs,
            // and end the click if a second finger joins mid-press.
            if twoFingerActive || (event?.allTouches?.filter { isDirectFinger($0) }.count ?? 1) > 1 {
                if downSent {
                    receiver?.sendTouch(phase: "cancelled", x: lastNorm.x, y: lastNorm.y)
                }
                discardPendingDown()
                return
            }
            guard let touch = fingers.first,
                  let norm = normalized(touch.location(in: self)) else { return }
            lastNorm = norm

            switch phase {
            case "began":
                let location = touch.location(in: self)
                pendingDown = norm
                pendingDownPoint = location
                downSent = false
                let work = DispatchWorkItem { [weak self] in self?.commitPendingDown() }
                holdTimer = work
                DispatchQueue.main.asyncAfter(deadline: .now() + holdDelay, execute: work)
                return
            case "ended":
                // A tap: nothing was posted yet, so post the whole click now.
                if pendingDown != nil, !downSent { commitPendingDown() }
                // No down means the press was already discarded (a second
                // finger took it), so there is nothing to release.
                if downSent { receiver?.sendTouch(phase: "ended", x: norm.x, y: norm.y) }
                discardPendingDown()
                return
            case "cancelled":
                if downSent {
                    receiver?.sendTouch(phase: "cancelled", x: norm.x, y: norm.y)
                }
                discardPendingDown()
                return
            case "moved":
                if pendingDown != nil, !downSent {
                    let moved = hypot(touch.location(in: self).x - pendingDownPoint.x,
                                      touch.location(in: self).y - pendingDownPoint.y)
                    // Below slop the finger is still deciding: track the cursor
                    // (the Mac turns a move without a down into mouseMoved) but
                    // keep the button up so a second finger can still cancel.
                    if moved > dragSlop { commitPendingDown() }
                }
            default:
                break
            }

            if phase == "moved", let event {
                // Keep the full sequence of real drag samples. Prediction
                // is suitable for the free cursor only: when the button is
                // held, a correction would also jerk the Mac window back.
                for t in event.samples(for: touch) {
                    if let n = normalized(t.location(in: self)) {
                        lastNorm = n
                        receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
                    }
                }
                if !downSent, let predicted = event.predictedTouches(for: touch)?.last,
                   let n = normalized(predicted.location(in: self)) {
                    receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
                }
                return
            }
            receiver?.sendTouch(phase: phase, x: norm.x, y: norm.y)
        }

        private func sendPencilAsTouch(_ phase: String, _ touches: Set<UITouch>, _ event: UIEvent?) {
            guard let touch = touches.first,
                  let norm = normalized(touch.location(in: self)) else { return }
            lastNorm = norm
            if phase == "moved", let event {
                for t in event.samples(for: touch) {
                    if let n = normalized(t.location(in: self)) {
                        lastNorm = n
                        receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
                    }
                }
                if let predicted = event.predictedTouches(for: touch)?.last,
                   let n = normalized(predicted.location(in: self)) {
                    receiver?.sendTouch(phase: "moved", x: n.x, y: n.y)
                }
                return
            }
            receiver?.sendTouch(phase: phase, x: norm.x, y: norm.y)
        }

        private func routeTouches(_ phase: String, _ touches: Set<UITouch>, _ event: UIEvent?, ended: Bool) {
            guard inputMode != .display, !isSettingsPresented else { return }
            let pencil = touches.filter { isPencil($0) }
            let pointer = touches.filter { isIndirectPointer($0) }
            let finger = touches.filter { isDirectFinger($0) }
            let usePencilWire = receiver?.macSupportsPencilWire ?? false

            if inputMode == .normal && !pencil.isEmpty {
                if usePencilWire {
                    inputEngine.handle(pencil, event: event, ended: ended)
                } else {
                    sendPencilAsTouch(phase, pencil, event)
                }
            }
            if !pointer.isEmpty {
                handleIndirectPointer(phase, pointer, event)
            }
            // Palm rejection: ignore resting fingers while the pen is down.
            if inputMode == .normal && !finger.isEmpty && !inputEngine.hasActivePen {
                claimKeyboardFocusIfReady()
                send(phase, finger, event)
            }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            routeTouches("began", touches, event, ended: false)
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            routeTouches("moved", touches, event, ended: false)
        }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            routeTouches("ended", touches, event, ended: true)
        }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            routeTouches("cancelled", touches, event, ended: true)
        }
    }
}

// MARK: - Apple Pencil capture

/// Captures Apple Pencil hover and stroke on a host view.
/// Finger touches stay on VideoView's existing `touch` wire path.
///
/// TODO: Capture Apple Pencil Pro barrel roll (UIKit rollAngle, iOS 17.5+) once
/// hardware is available for testing.
final class InputCaptureEngine: NSObject {
    var onPencil: ((_ phase: String, _ x: Double, _ y: Double,
                    _ pressure: Double, _ azimuth: Double, _ altitude: Double) -> Void)?
    var onProximity: ((_ entering: Bool, _ x: Double, _ y: Double) -> Void)?

    /// True while at least one pen contact is on the glass (palm rejection).
    var hasActivePen: Bool { !activePens.isEmpty }

    /// Map a point in the host view to normalized video coordinates.
    var normalize: ((CGPoint) -> (x: Double, y: Double)?)?

    private weak var hostView: UIView?
    private var activePens: Set<UInt64> = []
    private var proximityActive = false
    private var lastPenPoint = CGPoint.zero

    func cancelInput() {
        let point = lastPenPoint
        if !activePens.isEmpty {
            emitPencil("up", x: point.x, y: point.y, pressure: 0, azimuth: 0, altitude: 0)
            activePens.removeAll()
        }
        closeProximity(x: point.x, y: point.y)
    }

    func install(on view: UIView) {
        hostView = view
        view.isMultipleTouchEnabled = true

        // Hover tilt/azimuth on the recognizer is iOS 16.4. Pencil hover needs
        // an M2 iPad Pro or newer, which never runs anything older, so
        // skipping the recognizer below 16.4 loses nothing on those devices.
        if #available(iOS 16.4, *) {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(hoverChanged(_:)))
            hover.allowedTouchTypes = [UITouch.TouchType.pencil.rawValue as NSNumber]
            view.addGestureRecognizer(hover)
        }
    }

    @objc private func hoverChanged(_ gr: UIHoverGestureRecognizer) {
        guard #available(iOS 16.4, *) else { return }
        guard activePens.isEmpty, let view = hostView else { return }
        guard let n = normalize?(gr.location(in: view)) else { return }
        switch gr.state {
        case .began:
            openProximity(x: n.x, y: n.y)
            fallthrough
        case .changed:
            let azimuth = Double(gr.azimuthAngle(in: view))
            let altitude = Double(gr.altitudeAngle)
            onPencil?("hover", n.x, n.y, 0, azimuth, altitude)
        case .ended, .cancelled, .failed:
            guard activePens.isEmpty else { return }
            closeProximity(x: n.x, y: n.y)
        default:
            break
        }
    }

    func handle(_ touches: Set<UITouch>, event: UIEvent?, ended: Bool) {
        guard hostView != nil else { return }
        for touch in touches where touch.type == .pencil {
            emitPen(touch, event: event, ended: ended)
        }
    }

    private func openProximity(x: Double, y: Double) {
        guard !proximityActive else { return }
        proximityActive = true
        onProximity?(true, x, y)
    }

    private func closeProximity(x: Double, y: Double) {
        guard proximityActive else { return }
        proximityActive = false
        onProximity?(false, x, y)
    }

    private func emitPen(_ touch: UITouch, event: UIEvent?, ended: Bool) {
        guard let view = hostView else { return }
        let id = UInt64(bitPattern: Int64(ObjectIdentifier(touch).hashValue))
        let loc = touch.location(in: view)
        guard let n = normalize?(loc) else { return }
        let (nx, ny) = (n.x, n.y)

        let pressure = min(Double(touch.force), 1.0)
        let azimuth = Double(touch.azimuthAngle(in: view))
        let altitude = Double(touch.altitudeAngle)

        if !ended && !activePens.contains(id) {
            activePens.insert(id)
            openProximity(x: nx, y: ny)
            emitPencil("down", x: nx, y: ny, pressure: pressure,
                       azimuth: azimuth, altitude: altitude)
            return
        }

        if !ended {
            for c in event?.samples(for: touch) ?? [touch] {
                guard let cn = normalize?(c.location(in: view)) else { continue }
                emitPencil("move", x: cn.x, y: cn.y,
                           pressure: min(Double(c.force), 1.0),
                           azimuth: Double(c.azimuthAngle(in: view)),
                           altitude: Double(c.altitudeAngle))
            }
            return
        }

        defer { activePens.remove(id) }
        emitPencil("up", x: nx, y: ny, pressure: 0,
                   azimuth: azimuth, altitude: altitude)
        closeProximity(x: nx, y: ny)
    }

    private func emitPencil(_ phase: String, x: Double, y: Double,
                            pressure: Double, azimuth: Double, altitude: Double) {
        lastPenPoint = CGPoint(x: x, y: y)
        onPencil?(phase, x, y, pressure, azimuth, altitude)
    }
}
