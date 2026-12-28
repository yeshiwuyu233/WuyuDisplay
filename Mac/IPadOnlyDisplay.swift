import CoreGraphics
import Darwin
import Foundation

/// Session-scoped soft disconnect. The virtual display must already be active.
@MainActor
final class IPadOnlyDisplay {
    static let shared = IPadOnlyDisplay()

    private typealias Configure = @convention(c) (CGDisplayConfigRef, CGDirectDisplayID, Bool) -> CGError
    private typealias List = @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>) -> CGError

    private struct Display: Codable, Equatable {
        let id: CGDirectDisplayID
        let vendor: UInt32
        let model: UInt32
        let serial: UInt32

        init(_ id: CGDirectDisplayID) {
            self.id = id
            vendor = CGDisplayVendorNumber(id)
            model = CGDisplayModelNumber(id)
            serial = CGDisplaySerialNumber(id)
        }

        func matches(_ id: CGDirectDisplayID) -> Bool {
            vendor == CGDisplayVendorNumber(id) && model == CGDisplayModelNumber(id)
                && serial == CGDisplaySerialNumber(id)
        }
    }

    private let configure: Configure?
    private let list: List?
    private let preferenceKey = "wuyuPendingPhysicalDisplayRestore"
    private var physical: Display?
    private var owner: UUID?
    private var virtual: CGDirectDisplayID?
    private var restoreRequested = false
    private var restoreID: CGDirectDisplayID?
    private var restoreCandidates: [CGDirectDisplayID] = []
    private var monitor: Timer?
    var supported: Bool { configure != nil && list != nil }

    private init() {
        let framework = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        let config = dlsym(framework, "SLSConfigureDisplayEnabled") ?? dlsym(framework, "CGSConfigureDisplayEnabled")
        let displayList = dlsym(framework, "SLSGetDisplayList") ?? dlsym(framework, "CGSGetDisplayList")
        configure = config.map { unsafeBitCast($0, to: Configure.self) }
        list = displayList.map { unsafeBitCast($0, to: List.self) }
    }

    func isActive(for session: UUID) -> Bool { owner == session && physical != nil }
    func isArranging(_ display: CGDirectDisplayID) -> Bool { virtual == display && physical != nil }
    func isOnlyActiveDisplay(_ display: CGDirectDisplayID) -> Bool {
        Self.activeDisplays() == [display] && CGMainDisplayID() == display
    }


    func enter(for session: UUID, iPad: CGDirectDisplayID) -> String? {
        if isActive(for: session) { return nil }
        guard supported else { return "这台 Mac 暂不支持临时断开显示器。" }
        guard physical == nil else { return "上一块主屏还在恢复，请稍后重试。" }
        let main = CGMainDisplayID()
        let displays = Self.activeDisplays()
        guard iPad != main, displays.count == 2, displays.contains(iPad), displays.contains(main) else {
            return "需要当前 iPad 是扩展屏，且 Mac 只连接一块实体显示器。"
        }
        let original = Display(main)
        // Wuyu virtual displays use vendor 'PC'. Also refuse an unidentifiable
        // primary so recovery cannot pick an unrelated offline display.
        guard original.vendor != 0, original.model != 0, original.vendor != 0x5043 else {
            return "无法确认要断开的实体主屏。"
        }
        guard let record = try? PropertyListEncoder().encode(original) else { return "无法保存主屏恢复信息。" }
        UserDefaults.standard.set(record, forKey: preferenceKey)
        physical = original
        owner = session
        virtual = iPad
        restoreRequested = false
        guard configureDisplay(main, enabled: false) else {
            restore(for: session)
            return "macOS 没有接受主屏断开请求。"
        }
        Log.info("iPad-only display: temporarily disabled display \(main)")
        armMonitor()
        return nil
    }

    func restore(for session: UUID) {
        guard owner == session else { return }
        restore()
    }

    func restore() {
        guard physical != nil else { return }
        restoreRequested = true
        _ = attemptRestore()
        if physical != nil { armMonitor() }
    }

    func recoverAfterLaunch() {
        guard physical == nil, let data = UserDefaults.standard.data(forKey: preferenceKey),
              let display = try? PropertyListDecoder().decode(Display.self, from: data) else { return }
        physical = display
        restore()
    }

    private func armMonitor() {
        guard monitor == nil else { return }
        monitor = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.monitorDisplays() }
        }
    }

    private func monitorDisplays() {
        guard let physical else { return }
        if restoreRequested {
            _ = attemptRestore()
        } else if virtual.map({ CGDisplayIsActive($0) == 0 }) != false {
            restore()
        } else if let active = Self.activeDisplays().first(where: physical.matches),
                  CGMainDisplayID() == active {
            // A cable replug or system wake may restore the display by itself.
            finishRestore()
        }
    }

    private func attemptRestore() -> Bool {
        guard let physical else { return true }
        if let active = Self.activeDisplays().first(where: physical.matches) {
            if CGMainDisplayID() != active { makeMain(active) }
            Log.info("iPad-only display: physical display \(active) restored")
            finishRestore()
            return true
        }

        let matching = allDisplays().filter(physical.matches)
        if restoreCandidates != matching {
            restoreID = nil
            restoreCandidates = matching
        }
        let ordered = matching.contains(physical.id)
            ? [physical.id] + matching.filter { $0 != physical.id }
            : matching
        guard !ordered.isEmpty else { return false }
        let next = restoreID.flatMap { ordered.firstIndex(of: $0) }.map { ($0 + 1) % ordered.count } ?? 0
        restoreID = ordered[next]
        _ = configureDisplay(ordered[next], enabled: true)
        return false
    }

    private func finishRestore() {
        physical = nil
        owner = nil
        virtual = nil
        restoreRequested = false
        restoreID = nil
        restoreCandidates = []
        monitor?.invalidate()
        monitor = nil
        UserDefaults.standard.removeObject(forKey: preferenceKey)
    }

    private func configureDisplay(_ display: CGDirectDisplayID, enabled: Bool) -> Bool {
        guard let configure else { return false }
        var transaction: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&transaction) == .success, let transaction else { return false }
        guard configure(transaction, display, enabled) == .success else {
            CGCancelDisplayConfiguration(transaction)
            return false
        }
        return CGCompleteDisplayConfiguration(transaction, .forSession) == .success
    }

    private func makeMain(_ display: CGDirectDisplayID) {
        var transaction: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&transaction) == .success, let transaction else { return }
        guard CGConfigureDisplayOrigin(transaction, display, 0, 0) == .success else {
            CGCancelDisplayConfiguration(transaction)
            return
        }
        _ = CGCompleteDisplayConfiguration(transaction, .forSession)
    }

    private func allDisplays() -> [CGDirectDisplayID] {
        guard let list else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: 64)
        var count: UInt32 = 0
        guard list(UInt32(displays.count), &displays, &count) == .success else { return [] }
        return Array(displays.prefix(Int(count)))
    }

    private static func activeDisplays() -> [CGDirectDisplayID] {
        var displays = [CGDirectDisplayID](repeating: 0, count: 64)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success else { return [] }
        return Array(displays.prefix(Int(count)))
    }
}
