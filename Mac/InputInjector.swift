import CoreGraphics
import AppKit
import Darwin

/// System double-click thresholds. Interval is public API; distance is read from
/// AppKit's `NSDoubleClickDistance()` (same value the Window Server uses).
private enum SystemClickMetrics {
    static var interval: TimeInterval { NSEvent.doubleClickInterval }

    static var distance: CGFloat {
        doubleClickDistanceFn?() ?? 4
    }

    private typealias DoubleClickDistanceFn = @convention(c) () -> CGFloat
    private static let doubleClickDistanceFn: DoubleClickDistanceFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/AppKit.framework/AppKit", RTLD_LAZY),
              let sym = dlsym(handle, "NSDoubleClickDistance") else { return nil }
        return unsafeBitCast(sym, to: DoubleClickDistanceFn.self)
    }()
}

/// Turns normalized touch coordinates from the phone into mouse events on a
/// target display. Touch semantics: finger down = left button down, finger
/// move = drag, finger up = button up — i.e. the phone acts as a touchscreen.
final class InputInjector {

    private let displayID: CGDirectDisplayID
    private var isDown = false
    private var penDown = false
    // Pointer (Magic Keyboard trackpad / external mouse) state.
    private var relativeCursor: CGPoint?
    private var pointerButtonDown: Int?
    private var pointerClickSession: ClickSession?
    private var pointerLastClick: CompletedClick?
    // Fractional trackpad scroll accumulators so slow high-res deltas never round away.
    private var scrollRemainderX: Double = 0
    private var scrollRemainderY: Double = 0
    // Hardware keyboard state (protected by stateLock for safe cross-queue cleanup).
    private let stateLock = NSLock()
    private var heldModifiers: CGEventFlags = []
    private var capsLockActive = false
    private var heldKeys: Set<CGKeyCode> = []
    private var heldModifierKeyCodes: Set<CGKeyCode> = []
    private var repeatTimer: DispatchSourceTimer?
    private var repeatingKey: CGKeyCode?
    private var repeatGeneration: UInt64 = 0
    private let repeatQueue = DispatchQueue(label: "wuyu.input.repeat")
    // A real event source (vs nil) plus non-zero clickState on down/up: menu
    // tracking treats sourceless/zero-click synthetic clicks as malformed — menus
    // open but their tracking session breaks, leaving zombie menu windows
    // composited on the display (visible in the stream, unclickable).
    private let source = CGEventSource(stateID: .hidSystemState)
    // Synthetic OpenDisplay tablet — conspicuous in logs; not Wacom (0x056A) or
    // typical small driver IDs (1, 2, …).
    private let tabletVendorID: Int64 = 0x0D15       // "ODIS"
    private let tabletProductID: Int64 = 0x0101
    private let deviceID: Int64 = 424242
    private let pointerID: Int64 = 0x0D02              // pen tip
    private let vendorPointerType: Int64 = 0x0802    // Grip Pen (what apps expect)
    private let capabilityMask: Int64 = 0x05C7       // pressure + tilt + rotation + buttons
    private var inRange = false

    // Multi-click state shared by Pencil and trackpad/mouse clicks — synthetic
    // CGEvents don't get click counts from WindowServer, so we mirror macOS prefs.
    private struct ClickSession {
        let button: Int
        let downLocation: CGPoint
        let clickState: Int
    }

    private struct CompletedClick {
        let button: Int
        let upTime: CFAbsoluteTime
        let downLocation: CGPoint
        let clickState: Int
    }

    private var penClickSession: ClickSession?
    private var penLastClick: CompletedClick?

    init(displayID: CGDirectDisplayID) {
        self.displayID = displayID
    }

    deinit {
        releaseAllKeys()
    }

    static func ensureAccessibilityPermission() -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        if !trusted {
            Log.info("Accessibility permission missing — prompt requested")
        }
        return trusted
    }

    /// x/y are normalized [0,1] in video space (origin top-left).
    func handleTouch(phase: String, x: Double, y: Double) {
        let bounds = CGDisplayBounds(displayID)   // global CG coords, y-down
        let point = CGPoint(
            x: bounds.origin.x + x * bounds.width,
            y: bounds.origin.y + y * bounds.height
        )

        let type: CGEventType
        // Click count on the release. A cancel means "a second finger joined,
        // this was a scroll, not a tap" — but there is no CGEvent for undoing a
        // press, and a plain up over the press point is indistinguishable from a
        // click, so every two-finger scroll opened whatever was under finger one.
        // Releasing with clickCount 0 keeps the button state honest while telling
        // AppKit and WebKit not to synthesize a click. Only the cancel path gets
        // 0: a zero-click *down* is what breaks menu tracking (see above).
        var clickState = 1
        switch phase {
        case "began":
            type = .leftMouseDown
            isDown = true
        case "moved":
            type = isDown ? .leftMouseDragged : .mouseMoved
        case "ended":
            guard isDown else { return }   // spurious up without a down
            type = .leftMouseUp
            isDown = false
        case "cancelled":
            guard isDown else { return }
            type = .leftMouseUp
            isDown = false
            clickState = 0
        default:
            return
        }

        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: .left) else { return }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
        let flags = currentModifiers()
        if !flags.isEmpty { event.flags = flags }
        event.post(tap: .cghidEventTap)
    }

    /// Indirect pointer input from iPad Magic Keyboard trackpad or mouse.
    /// Zero hold-delay, native double/triple-click tracking, and full button/modifier support.
    func handlePointer(phase: String, button: Int, x: Double, y: Double, modifiers: UInt64 = 0) {
        guard (0...2).contains(button), x.isFinite, y.isFinite else { return }
        let bounds = CGDisplayBounds(displayID)
        guard !bounds.isEmpty else { return }
        relativeCursor = nil
        postPointer(phase: phase, button: button, point: Self.pointerLocation(x: x, y: y, in: bounds),
                    modifiers: modifiers)
    }

    func handleRelativePointer(phase: String, x: Double, y: Double, button: Int) {
        let extended = CGDisplayBounds(displayID)
        guard !extended.isEmpty else { return }
        let main = CGDisplayBounds(CGMainDisplayID())
        switch phase {
        case "start":
            releasePointerButton()
            let current = currentCursor()
            let anchor = relativeCursor ?? (extended.contains(current) ? current :
                CGPoint(x: extended.midX, y: extended.midY))
            relativeCursor = anchor
            postPointer(phase: "move", button: 0, point: anchor, modifiers: 0)
        case "end":
            releasePointerButton()
            relativeCursor = nil
        case "move":
            guard let current = relativeCursor else { return }
            let next = Self.crossScreenLocation(from: current, dx: x, dy: y, extended: extended, main: main)
            relativeCursor = next
            postPointer(phase: "move", button: 0, point: next, modifiers: 0)
        case "down", "up":
            guard let point = relativeCursor else { return }
            postPointer(phase: phase, button: button, point: point, modifiers: 0)
        case "scroll":
            guard let point = relativeCursor else { return }
            postScroll(pointsX: x, pointsY: y, modifiers: 0, at: point)
        default: break
        }
    }

    /// Cross only where the two display edges actually touch. Checking the
    /// segment's intersection keeps diagonal motion from jumping across a gap.
    static func crossScreenLocation(from point: CGPoint, dx: Double, dy: Double,
                                    extended: CGRect, main: CGRect) -> CGPoint {
        let fromMain = main != extended && main.contains(point)
        let source = fromMain ? main : extended
        let target = fromMain ? extended : main
        let start = CGPoint(x: min(max(point.x, source.minX), source.maxX - 1),
                            y: min(max(point.y, source.minY), source.maxY - 1))
        let end = CGPoint(x: start.x + dx, y: start.y + dy)
        func inRange(_ p: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> Bool {
            p >= lower && p < upper
        }
        var crosses = false
        if source != target && !target.isEmpty {
            if (dx > 0 && source.maxX == target.minX && end.x >= source.maxX)
                || (dx < 0 && source.minX == target.maxX && end.x < source.minX) {
                let edge = dx > 0 ? source.maxX : source.minX
                crosses = inRange(start.y + dy * (edge - start.x) / dx,
                                  max(source.minY, target.minY), min(source.maxY, target.maxY))
            } else if (dy > 0 && source.maxY == target.minY && end.y >= source.maxY)
                        || (dy < 0 && source.minY == target.maxY && end.y < source.minY) {
                let edge = dy > 0 ? source.maxY : source.minY
                crosses = inRange(start.x + dx * (edge - start.y) / dy,
                                  max(source.minX, target.minX), min(source.maxX, target.maxX))
            }
        }
        let bounds = crosses ? target : source
        return CGPoint(x: min(max(end.x, bounds.minX), bounds.maxX - 1),
                       y: min(max(end.y, bounds.minY), bounds.maxY - 1))
    }

    private func postPointer(phase: String, button: Int, point: CGPoint, modifiers: UInt64) {
        let activeFlags = mergedModifiers(wireModifiers: modifiers)

        switch phase {
        case "move":
            let (type, cgButton): (CGEventType, CGMouseButton) = switch pointerButtonDown {
            case nil: (.mouseMoved, .left)
            case 0:   (.leftMouseDragged, .left)
            case 1:   (.rightMouseDragged, .right)
            default:  (.otherMouseDragged, .center)
            }
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: cgButton) else { return }
            if !activeFlags.isEmpty { event.flags = activeFlags }
            event.post(tap: .cghidEventTap)

        case "down":
            guard pointerButtonDown == nil else { return }
            let (type, cgButton) = Self.pointerButtonEvent(button, down: true)
            pointerButtonDown = button
            let clickState = beginPointerClickSession(button: button, at: point)
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: cgButton) else { return }
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
            if !activeFlags.isEmpty { event.flags = activeFlags }
            event.post(tap: .cghidEventTap)

        case "drag":
            let activeButton = pointerButtonDown ?? button
            let (type, cgButton): (CGEventType, CGMouseButton) = switch activeButton {
            case 0:  (.leftMouseDragged, .left)
            case 1:  (.rightMouseDragged, .right)
            default: (.otherMouseDragged, .center)
            }
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: cgButton) else { return }
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(activeButton))
            if !activeFlags.isEmpty { event.flags = activeFlags }
            event.post(tap: .cghidEventTap)

        case "up":
            guard let activeButton = pointerButtonDown, activeButton == button else { return }
            let (type, cgButton) = Self.pointerButtonEvent(activeButton, down: false)
            pointerButtonDown = nil
            let clickState = finishPointerClickSession(button: activeButton, at: point)
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: cgButton) else { return }
            event.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(activeButton))
            if !activeFlags.isEmpty { event.flags = activeFlags }
            event.post(tap: .cghidEventTap)

        default:
            return
        }
    }

    /// Hardware keyboard press/release from iPad Magic Keyboard (USB HID Usage Page 0x07).
    func handleKey(hidCode: Int, down: Bool, modifiers: UInt64) {
        guard let keyCode = HIDKeyMap.macKeyCode(forHID: hidCode) else { return }
        let wireFlags = HIDKeyMap.cgEventFlags(fromRemote: modifiers)

        var effectiveFlags: CGEventFlags = []
        stateLock.lock()
        capsLockActive = wireFlags.contains(.maskAlphaShift)
        if keyCode == 0x39 {
            // Caps Lock is a toggle key, never tracked as a held modifier key.
            effectiveFlags = derivedModifierFlagsLocked().union(wireFlags)
            heldModifiers = effectiveFlags
        } else if HIDKeyMap.modifierFlag(forMacKeyCode: keyCode) != nil {
            if down {
                heldModifierKeyCodes.insert(keyCode)
            } else {
                heldModifierKeyCodes.remove(keyCode)
            }
            // Derive modifier flags from remaining physically held left/right keys so
            // releasing Left Shift while Right Shift is still held keeps Shift active.
            effectiveFlags = derivedModifierFlagsLocked()
            if capsLockActive { effectiveFlags.insert(.maskAlphaShift) }
            heldModifiers = effectiveFlags
        } else {
            effectiveFlags = derivedModifierFlagsLocked().union(wireFlags)
            heldModifiers = effectiveFlags
            if down {
                heldKeys.insert(keyCode)
            } else {
                heldKeys.remove(keyCode)
            }
        }
        stateLock.unlock()

        postKeyEvent(keyCode: keyCode, down: down, flags: effectiveFlags, isRepeat: false)

        if HIDKeyMap.isModifierOrLock(keyCode) {
            return
        }
        if down {
            startKeyRepeat(for: keyCode)
        } else {
            stopKeyRepeat(ifMatching: keyCode)
        }
    }

    private func derivedModifierFlagsLocked() -> CGEventFlags {
        var flags: CGEventFlags = []
        for code in heldModifierKeyCodes {
            if let bit = HIDKeyMap.modifierFlag(forMacKeyCode: code) {
                flags.insert(bit)
            }
        }
        return flags
    }

    /// Release every held key, modifier, and pointer button (e.g. on disconnect,
    /// iPad backgrounding, or Settings sheet) so nothing ever sticks on macOS.
    func releaseAllKeys() {
        stopKeyRepeat(ifMatching: nil)
        stateLock.lock()
        let keysToRelease = Array(heldKeys)
        let modsToRelease = Array(heldModifierKeyCodes)
        heldKeys.removeAll()
        heldModifierKeyCodes.removeAll()
        heldModifiers = []
        capsLockActive = false
        stateLock.unlock()
        scrollRemainderX = 0
        scrollRemainderY = 0

        for keyCode in keysToRelease {
            postKeyEvent(keyCode: keyCode, down: false, flags: [], isRepeat: false)
        }
        for modCode in modsToRelease {
            postKeyEvent(keyCode: modCode, down: false, flags: [], isRepeat: false)
        }
        releasePointerButton()
    }

    private func releasePointerButton() {
        if let btn = pointerButtonDown {
            pointerButtonDown = nil
            pointerClickSession = nil
            let (type, cgButton) = Self.pointerButtonEvent(btn, down: false)
            if let event = CGEvent(mouseEventSource: source, mouseType: type,
                                   mouseCursorPosition: currentCursor(), mouseButton: cgButton) {
                event.setIntegerValueField(.mouseEventClickState, value: 0)
                event.post(tap: .cghidEventTap)
            }
        }
    }

    private func postKeyEvent(keyCode: CGKeyCode, down: Bool, flags: CGEventFlags, isRepeat: Bool) {
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: down) else { return }
        if isRepeat {
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        }
        event.flags = flags
        event.post(tap: .cghidEventTap)
    }

    private func startKeyRepeat(for keyCode: CGKeyCode) {
        stopKeyRepeat(ifMatching: nil)
        let delay = max(0.15, NSEvent.keyRepeatDelay)
        let interval = max(0.02, NSEvent.keyRepeatInterval)
        stateLock.lock()
        repeatGeneration &+= 1
        let gen = repeatGeneration
        repeatingKey = keyCode
        let timer = DispatchSource.makeTimerSource(queue: repeatQueue)
        repeatTimer = timer
        stateLock.unlock()

        timer.schedule(deadline: .now() + delay, repeating: interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let stillValid = self.repeatGeneration == gen
                && self.repeatingKey == keyCode
                && self.heldKeys.contains(keyCode)
            let flags = self.heldModifiers
            if !stillValid {
                self.stateLock.unlock()
                return
            }
            // Post inside the state lock so a concurrent key-up cannot precede
            // a trailing repeat event on the same key.
            self.postKeyEvent(keyCode: keyCode, down: true, flags: flags, isRepeat: true)
            self.stateLock.unlock()
        }
        timer.resume()
    }

    private func stopKeyRepeat(ifMatching keyCode: CGKeyCode?) {
        stateLock.lock()
        if let keyCode, repeatingKey != keyCode {
            stateLock.unlock()
            return
        }
        repeatGeneration &+= 1
        let timer = repeatTimer
        repeatTimer = nil
        repeatingKey = nil
        stateLock.unlock()
        timer?.cancel()
    }

    private func currentModifiers() -> CGEventFlags {
        stateLock.lock()
        defer { stateLock.unlock() }
        return heldModifiers
    }

    private func mergedModifiers(wireModifiers: UInt64) -> CGEventFlags {
        let wire = HIDKeyMap.cgEventFlags(fromRemote: wireModifiers)
        return wire.union(currentModifiers())
    }

    private static func pointerButtonEvent(_ button: Int, down: Bool) -> (CGEventType, CGMouseButton) {
        switch button {
        case 0: return (down ? .leftMouseDown : .leftMouseUp, .left)
        case 1: return (down ? .rightMouseDown : .rightMouseUp, .right)
        default: return (down ? .otherMouseDown : .otherMouseUp, .center)
        }
    }

    private func beginPointerClickSession(button: Int, at point: CGPoint) -> Int {
        let now = CFAbsoluteTimeGetCurrent()
        let state: Int
        if let last = pointerLastClick,
           last.button == button,
           now - last.upTime <= SystemClickMetrics.interval,
           hypot(point.x - last.downLocation.x, point.y - last.downLocation.y) <= SystemClickMetrics.distance {
            state = last.clickState + 1
        } else {
            state = 1
        }
        pointerClickSession = ClickSession(button: button, downLocation: point, clickState: state)
        return state
    }

    private func finishPointerClickSession(button: Int, at upLocation: CGPoint) -> Int {
        guard let session = pointerClickSession, session.button == button else { return 1 }
        pointerClickSession = nil
        if hypot(upLocation.x - session.downLocation.x, upLocation.y - session.downLocation.y) <= SystemClickMetrics.distance {
            pointerLastClick = CompletedClick(
                button: button,
                upTime: CFAbsoluteTimeGetCurrent(),
                downLocation: session.downLocation,
                clickState: session.clickState
            )
        } else {
            pointerLastClick = nil
        }
        return session.clickState
    }

    /// dx/dy in display pixels, natural-scrolling sign from the phone.
    /// Scroll events take points; accumulate fractional remainders so slow
    /// high-resolution trackpad motion never rounds to zero.
    func handleScroll(dx: Double, dy: Double, modifiers: UInt64 = 0) {
        guard dx.isFinite, dy.isFinite, abs(dx) <= 100_000, abs(dy) <= 100_000 else { return }
        let bounds = CGDisplayBounds(displayID)
        let scale = bounds.width > 0 ? Double(CGDisplayPixelsWide(displayID)) / bounds.width : 2
        postScroll(pointsX: dx / scale, pointsY: dy / scale, modifiers: modifiers)
    }

    private func postScroll(pointsX: Double, pointsY: Double, modifiers: UInt64, at point: CGPoint? = nil) {
        scrollRemainderX += pointsX
        scrollRemainderY += pointsY
        let stepX = Int32(scrollRemainderX.rounded(.towardZero))
        let stepY = Int32(scrollRemainderY.rounded(.towardZero))
        guard stepX != 0 || stepY != 0 else { return }
        scrollRemainderX -= Double(stepX)
        scrollRemainderY -= Double(stepY)
        guard let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel,
                                  wheelCount: 2,
                                  wheel1: stepY,
                                  wheel2: stepX,
                                  wheel3: 0) else { return }
        if let point { event.location = point }
        let flags = mergedModifiers(wireModifiers: modifiers)
        if !flags.isEmpty { event.flags = flags }
        event.post(tap: .cghidEventTap)
    }

    func handleProximity(entering: Bool, x: Double, y: Double) {
        setProximity(entering: entering, at: screenPoint(nx: x, ny: y))
    }

    func handlePencil(phase: String, x: Double, y: Double,
                      pressure: Double, azimuth: Double, altitude: Double,
                      rotation: Double) {
        // TODO: Wire Apple Pencil Pro barrel roll (UIKit rollAngle) once hardware
        // is available for testing. rotation on the wire is always 0 for now.
        _ = rotation
        let p = screenPoint(nx: x, ny: y)
        if phase == "down", !inRange {
            setProximity(entering: true, at: p)
        }
        let (tiltX, tiltY) = deriveTilt(azimuth: azimuth, altitude: altitude)

        switch phase {
        case "down":
            postTabletPoint(phase: .down, x: x, y: y, pressure: pressure,
                            tiltX: tiltX, tiltY: tiltY, rotation: 0)
            penDown = true
        case "move":
            if penDown {
                postTabletPoint(phase: .drag, x: x, y: y, pressure: pressure,
                                tiltX: tiltX, tiltY: tiltY, rotation: 0)
            } else {
                postTabletPoint(phase: .hover, x: x, y: y, pressure: 0,
                                tiltX: tiltX, tiltY: tiltY, rotation: 0)
            }
        case "up":
            if penDown {
                postTabletPoint(phase: .up, x: x, y: y, pressure: 0,
                                tiltX: tiltX, tiltY: tiltY, rotation: 0)
                penDown = false
            }
        case "hover":
            if penDown {
                postTabletPoint(phase: .up, x: x, y: y, pressure: 0,
                                tiltX: tiltX, tiltY: tiltY, rotation: 0)
                penDown = false
            }
            postTabletPoint(phase: .hover, x: x, y: y, pressure: 0,
                            tiltX: tiltX, tiltY: tiltY, rotation: 0)
        default:
            return
        }
    }

    private func setProximity(entering: Bool, at p: CGPoint) {
        guard entering != inRange else { return }
        inRange = entering
        postProximityEvent(entering: entering, at: p)
    }

    private func postProximityEvent(entering: Bool, at p: CGPoint) {
        guard let ev = CGEvent(source: source) else { return }
        ev.type = .tabletProximity
        ev.location = p
        ev.setIntegerValueField(.tabletProximityEventVendorID, value: tabletVendorID)
        ev.setIntegerValueField(.tabletProximityEventTabletID, value: tabletProductID)
        ev.setIntegerValueField(.tabletProximityEventPointerID, value: pointerID)
        ev.setIntegerValueField(.tabletProximityEventDeviceID, value: deviceID)
        ev.setIntegerValueField(.tabletProximityEventSystemTabletID, value: 0)
        ev.setIntegerValueField(.tabletProximityEventPointerType, value: entering ? 1 : 0)
        ev.setIntegerValueField(.tabletProximityEventVendorPointerType, value: vendorPointerType)
        ev.setIntegerValueField(.tabletProximityEventCapabilityMask, value: capabilityMask)
        ev.setIntegerValueField(.tabletProximityEventEnterProximity, value: entering ? 1 : 0)
        ev.flags = .maskNonCoalesced
        ev.post(tap: .cghidEventTap)
    }

    private enum PointPhase { case down, drag, up, hover }

    private func postTabletPoint(phase: PointPhase, x: Double?, y: Double?,
                                 pressure: Double, tiltX: Double, tiltY: Double,
                                 rotation: Double) {
        let p: CGPoint
        if let nx = x, let ny = y { p = screenPoint(nx: nx, ny: ny) }
        else { p = currentCursor() }

        let type: CGEventType
        switch phase {
        case .down:  type = .leftMouseDown
        case .drag:  type = .leftMouseDragged
        case .up:    type = .leftMouseUp
        case .hover: type = .mouseMoved
        }

        guard let ev = CGEvent(mouseEventSource: source, mouseType: type,
                               mouseCursorPosition: p, mouseButton: .left) else { return }
        ev.setIntegerValueField(.mouseEventDeltaX, value: 0)
        ev.setIntegerValueField(.mouseEventDeltaY, value: 0)
        ev.setIntegerValueField(.mouseEventSubtype, value: Int64(CGEventMouseSubtype.tabletPoint.rawValue))
        ev.setIntegerValueField(.tabletEventDeviceID, value: deviceID)
        ev.setDoubleValueField(.mouseEventPressure, value: pressure)
        ev.setIntegerValueField(.tabletEventPointPressure, value: Int64((pressure * 65535.0).rounded()))
        ev.setDoubleValueField(.tabletEventTiltX, value: tiltX)
        ev.setDoubleValueField(.tabletEventTiltY, value: tiltY)
        ev.setDoubleValueField(.tabletEventRotation, value: rotation)
        switch phase {
        case .down:
            ev.setIntegerValueField(.mouseEventClickState, value: Int64(beginPenClickSession(at: p)))
        case .up:
            ev.setIntegerValueField(.mouseEventClickState, value: Int64(finishPenClickSession(at: p)))
        case .drag, .hover:
            break
        }
        ev.flags = .maskNonCoalesced
        ev.post(tap: .cghidEventTap)
    }

    private func penClickStateForMouseDown(at point: CGPoint) -> Int {
        let now = CFAbsoluteTimeGetCurrent()
        guard let last = penLastClick,
              now - last.upTime <= SystemClickMetrics.interval else {
            return 1
        }
        let dx = point.x - last.downLocation.x
        let dy = point.y - last.downLocation.y
        guard hypot(dx, dy) <= SystemClickMetrics.distance else { return 1 }
        return last.clickState + 1
    }

    private func beginPenClickSession(at point: CGPoint) -> Int {
        let state = penClickStateForMouseDown(at: point)
        penClickSession = ClickSession(button: 0, downLocation: point, clickState: state)
        return state
    }

    /// Returns click state for the matching pen mouse-up. Extends the multi-click
    /// chain only when down→up displacement is within the system threshold.
    private func finishPenClickSession(at upLocation: CGPoint) -> Int {
        guard let session = penClickSession else { return 1 }
        penClickSession = nil

        let dx = upLocation.x - session.downLocation.x
        let dy = upLocation.y - session.downLocation.y
        if hypot(dx, dy) <= SystemClickMetrics.distance {
            penLastClick = CompletedClick(
                button: 0,
                upTime: CFAbsoluteTimeGetCurrent(),
                downLocation: session.downLocation,
                clickState: session.clickState
            )
        } else {
            penLastClick = nil
        }
        return session.clickState
    }

    /// UIKit altitude is radians from the surface (pi/2 = upright); CGEvent tilt
    /// is a unit vector in -1...1, so normalize rather than pass radians through
    /// (unnormalized, a flat pen reads 1.57 and apps that scale tilt by 90 report
    /// impossible angles).
    private func deriveTilt(azimuth: Double, altitude: Double) -> (Double, Double) {
        let mag = min(max(0, Double.pi / 2 - altitude) / (Double.pi / 2), 1)
        return (sin(azimuth) * mag, cos(azimuth) * mag)
    }

    static func pointerLocation(x: Double, y: Double, in bounds: CGRect) -> CGPoint {
        CGPoint(x: bounds.minX + min(max(x, 0) * bounds.width, max(0, bounds.width - 1)),
                y: bounds.minY + min(max(y, 0) * bounds.height, max(0, bounds.height - 1)))
    }

    private func screenPoint(nx: Double, ny: Double) -> CGPoint {
        let bounds = CGDisplayBounds(displayID)
        return CGPoint(x: bounds.minX + nx * bounds.width,
                       y: bounds.minY + ny * bounds.height)
    }

    private func currentCursor() -> CGPoint {
        CGEvent(source: source)?.location ?? .zero
    }
}
