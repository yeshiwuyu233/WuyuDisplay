import Combine
import GameController
import SwiftUI
import UIKit

@MainActor
final class ReceiverSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let input = CrossScreenPointer()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = ReceiverHostingController(rootView: ReceiverScreen(sceneInput: input))
        controller.input = input
        window.rootViewController = controller
        input.controller = controller
        self.window = window
        window.makeKeyAndVisible()
    }

    func sceneDidBecomeActive(_ scene: UIScene) { input.phase = .active }
    func sceneWillResignActive(_ scene: UIScene) { input.phase = .inactive }
    func sceneDidEnterBackground(_ scene: UIScene) { input.phase = .background }
}

final class ReceiverHostingController: UIHostingController<ReceiverScreen> {
    weak var input: CrossScreenPointer?
    override var prefersPointerLocked: Bool { input?.wantsLock == true }
    private lazy var scroll: UIPanGestureRecognizer = {
        let gesture = UIPanGestureRecognizer(target: self, action: #selector(onscreenScroll(_:)))
        gesture.allowedTouchTypes = []
        gesture.allowedScrollTypesMask = .all
        gesture.cancelsTouchesInView = false
        gesture.isEnabled = false
        return gesture
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.addGestureRecognizer(scroll)
    }

    func setPointerScrollActive(_ active: Bool) {
        guard scroll.isEnabled != active else { return }
        scroll.isEnabled = active
    }

    @objc private func onscreenScroll(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .began || gesture.state == .changed else { return }
        let delta = gesture.translation(in: view)
        gesture.setTranslation(.zero, in: view)
        input?.sendNativeScroll(delta)
    }
}

@MainActor
final class CrossScreenPointer: ObservableObject {
    weak var controller: ReceiverHostingController?
    @Published var phase: ScenePhase = .inactive {
        didSet { refresh() }
    }
    @Published private(set) var engaged = false
    @Published private(set) var hasMouse = false

    private var permitsLock = false
    private var observers = Set<AnyCancellable>()
    private var mice: [GCMouse] = []
    private weak var receiver: StreamReceiver?
    private var movement = CGPoint.zero
    private var scheduledMovement: DispatchWorkItem?
    private var pressedButton: Int?
    private var lastNativeScroll: TimeInterval = -.infinity
    private var pendingWheel = CGPoint.zero
    private var scheduledWheel: DispatchWorkItem?
    private var loggedScrollSource: String?
    var wantsLock: Bool { permitsLock && hasMouse && phase == .active }

    init() {
        for name in [Notification.Name.GCMouseDidConnect, .GCMouseDidDisconnect, UIPointerLockState.didChangeNotification] {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refresh() }
                .store(in: &observers)
        }
        refresh()
    }

    func configure(receiver: StreamReceiver, active: Bool) {
        self.receiver = receiver
        permitsLock = active
        refresh()
    }

    private func refresh() {
        let connected = GCMouse.mice()
        if hasMouse != !connected.isEmpty {
            hasMouse = !connected.isEmpty
            Log.info("Cross-screen pointer device available: \(hasMouse)")
        }
        controller?.setNeedsUpdateOfPrefersPointerLocked()
        let locked = wantsLock && controller?.viewIfLoaded?.window?.windowScene?.pointerLockState?.isLocked == true
        if engaged != locked {
            engaged = locked
            controller?.setPointerScrollActive(locked)
            if locked {
                receiver?.sendRelativePointer(phase: "start")
            } else {
                discardPendingInput()
                receiver?.sendRelativePointer(phase: "end")
            }
            Log.info("Cross-screen pointer lock: \(locked)")
        }

        let active = locked ? connected : []
        for mouse in mice where !active.contains(where: { $0 === mouse }) {
            removeHandlers(mouse)
            if let pressedButton {
                receiver?.sendRelativePointer(phase: "up", button: pressedButton)
                self.pressedButton = nil
            }
        }
        for mouse in active where !mice.contains(where: { $0 === mouse }) { installHandlers(mouse) }
        mice = active
    }

    private func installHandlers(_ mouse: GCMouse) {
        mouse.handlerQueue = .main
        guard let input = mouse.mouseInput else { return }
        input.mouseMovedHandler = { [weak self] _, x, y in
            self?.accumulate(dx: Double(x), dy: -Double(y))
        }
        for (number, button) in [input.leftButton, input.rightButton, input.middleButton].enumerated() {
            button?.pressedChangedHandler = { [weak self] _, _, down in
                self?.sendButton(number, down: down)
            }
        }
        let name = mouse.vendorName ?? ""
        let isMagicKeyboard = name.localizedCaseInsensitiveContains("magic keyboard")
        let isTrackpad = isMagicKeyboard || name.localizedCaseInsensitiveContains("trackpad")
        var reportsPreciseScroll = isTrackpad
        // The direction-pad callback fires when either axis changes, carrying
        // the other axis's previous value too. Consume only the changed axis.
        input.scroll.xAxis.valueChangedHandler = { [weak self] _, value in
            reportsPreciseScroll = reportsPreciseScroll || value.rounded() != value
            self?.queueWheel(x: Double(value), y: 0, precise: reportsPreciseScroll, usesPortraitAxes: isMagicKeyboard)
        }
        input.scroll.yAxis.valueChangedHandler = { [weak self] _, value in
            reportsPreciseScroll = reportsPreciseScroll || value.rounded() != value
            self?.queueWheel(x: 0, y: Double(value), precise: reportsPreciseScroll, usesPortraitAxes: isMagicKeyboard)
        }
    }

    private func removeHandlers(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput else { return }
        input.mouseMovedHandler = nil
        input.leftButton.pressedChangedHandler = nil
        input.rightButton?.pressedChangedHandler = nil
        input.middleButton?.pressedChangedHandler = nil
        input.scroll.xAxis.valueChangedHandler = nil
        input.scroll.yAxis.valueChangedHandler = nil
    }

    func sendNativeScroll(_ delta: CGPoint) {
        guard engaged, delta != .zero else { return }
        lastNativeScroll = ProcessInfo.processInfo.systemUptime
        discardPendingWheel()
        sendScroll(delta, source: "UIKit")
    }

    private func queueWheel(x: Double, y: Double, precise: Bool, usesPortraitAxes: Bool) {
        guard engaged, x.isFinite, y.isFinite, x != 0 || y != 0 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastNativeScroll >= 0.15 else { return }
        let delta: CGPoint
        if usesPortraitAxes {
            // The Magic Keyboard trackpad sends scroll samples in the iPad's
            // portrait axes even when the scene is landscape.
            let scene = controller?.viewIfLoaded?.window?.windowScene
            let orientation: UIInterfaceOrientation
            if #available(iOS 26.0, *) {
                orientation = scene?.effectiveGeometry.interfaceOrientation ?? .unknown
            } else {
                orientation = scene?.interfaceOrientation ?? .unknown
            }
            delta = Self.orientTrackpadScroll(x: x, y: y, orientation: orientation)
        } else {
            // Keep discrete wheel ticks responsive. Precise devices already
            // supply usable point magnitudes.
            let scale = precise ? 1.0 : 12.0
            delta = CGPoint(x: x * scale, y: y * scale)
        }
        pendingWheel.x += delta.x
        pendingWheel.y += delta.y
        guard scheduledWheel == nil else { return }
        // Give UIKit one refresh interval to report the same gesture. Raw
        // wheel events remain available for devices that don't provide one.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let delta = self.pendingWheel
            self.discardPendingWheel()
            self.sendScroll(delta, source: "Game Controller")
        }
        scheduledWheel = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(12), execute: work)
    }

    static func orientTrackpadScroll(x: Double, y: Double, orientation: UIInterfaceOrientation) -> CGPoint {
        switch orientation {
        case .landscapeLeft: CGPoint(x: -y, y: x)
        case .landscapeRight: CGPoint(x: y, y: -x)
        case .portraitUpsideDown: CGPoint(x: -x, y: -y)
        default: CGPoint(x: x, y: y)
        }
    }

    private func sendScroll(_ delta: CGPoint, source: String) {
        guard engaged, delta != .zero else { return }
        flushMovement()
        if loggedScrollSource != source {
            loggedScrollSource = source
            Log.info("Cross-screen scroll: \(source)")
        }
        receiver?.sendRelativePointer(phase: "scroll", x: min(4096, max(-4096, delta.x)),
                                      y: min(4096, max(-4096, delta.y)))
    }

    private func discardPendingWheel() {
        scheduledWheel?.cancel()
        scheduledWheel = nil
        pendingWheel = .zero
    }

    private func accumulate(dx: Double, dy: Double) {
        guard engaged, dx.isFinite, dy.isFinite else { return }
        movement.x += dx
        movement.y += dy
        guard scheduledMovement == nil else { return }
        let send = DispatchWorkItem { [weak self] in self?.flushMovement() }
        scheduledMovement = send
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8), execute: send)
    }

    private func flushMovement() {
        scheduledMovement?.cancel()
        scheduledMovement = nil
        let delta = movement
        movement = .zero
        guard engaged, delta != .zero else { return }
        receiver?.sendRelativePointer(phase: "move", x: min(4096, max(-4096, delta.x)),
                                      y: min(4096, max(-4096, delta.y)))
    }

    private func sendButton(_ number: Int, down: Bool) {
        guard engaged else { return }
        if down {
            guard pressedButton == nil else { return }
            pressedButton = number
        } else {
            guard pressedButton == number else { return }
            pressedButton = nil
        }
        flushMovement()
        receiver?.sendRelativePointer(phase: down ? "down" : "up", button: number)
    }

    private func discardPendingInput() {
        scheduledMovement?.cancel()
        scheduledMovement = nil
        movement = .zero
        pressedButton = nil
        discardPendingWheel()
        lastNativeScroll = -.infinity
        loggedScrollSource = nil
    }
}
