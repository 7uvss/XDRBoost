// XDRBoost — GPL-3.0. See LICENSE and THIRD_PARTY_NOTICES.md.
// See ATTRIBUTION.md for the section 7(b) notice on original XDRBoost contributions.
import AppKit
import MetalKit
import Darwin

func modelIdentifier() -> String {
    var size = 0
    sysctlbyname("hw.model", nil, &size, nil, 0)
    var bytes = [CChar](repeating: 0, count: size)
    sysctlbyname("hw.model", &bytes, &size, nil, 0)
    return String(cString: bytes)
}
func displayID(_ screen: NSScreen) -> CGDirectDisplayID {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
}

var verificationStatus: Int32 = 0

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private struct PanelState: Equatable {
        let enabled: Bool
        let active: Bool
        let gain: CGFloat
        let headroom: CGFloat?
        let limit: CGFloat
        let message: String?
    }

    private var lastPanel: PanelState?
    private var iconActive = false
    private var panelVisible = false
    private var saveTimer: Timer?
    private(set) var pendingUpdate: Timer?
    var status: NSStatusItem!
    let boost = GammaBoost()
    var updating = false
    var enabled = false
    var systemSleeping = false
    var displaySleeping = false
    var sessionInactive = false
    var sleeping: Bool { systemSleeping || displaySleeping || sessionInactive }
    var resumeWork: DispatchWorkItem?
    var diagnostic: BoostDiagnostics?
    var gain: CGFloat = 1.25
    private(set) var timer: Timer?
    let popover = NSPopover()
    var toggleItem: NSButton!
    var infoItem: NSTextField!
    var gainLabel: NSTextField!
    var slider: NSSlider!
    var workspaceObservers: [NSObjectProtocol] = []
    var selfTesting = CommandLine.arguments.contains("--self-test")
    var lastError: String?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent duplicate controls and competing Gamma sessions.
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "local.XDRBoost")
        if others.contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            if selfTesting {
                verificationStatus = 2
                fputs("Quit the running XDRBoost application before running diagnostics.\n", stderr)
            }
            NSApp.terminate(nil); return
        }
        let saved = UserDefaults.standard.double(forKey: "gain")
        gain = saved.isFinite && saved >= 1 ? min(CGFloat(saved), GammaBoost.maxMappedGain) : 1.25
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = NSImage(systemSymbolName: "sun.max", accessibilityDescription: "XDR 亮度增强")
        status.button?.toolTip = "XDR 亮度增强"
        status.button?.target = self
        status.button?.action = #selector(showControls)
        let controller = NSViewController()
        let panel = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 216))
        controller.view = panel
        func label(_ text: String, y: CGFloat, size: CGFloat = 12) -> NSTextField {
            let field = NSTextField(labelWithString: text)
            field.font = .systemFont(ofSize: size)
            field.frame = NSRect(x: 20, y: y, width: 280, height: 20)
            panel.addSubview(field)
            return field
        }
        func button(_ text: String, action: Selector, y: CGFloat) -> NSButton {
            let button = NSButton(title: text, target: self, action: action)
            button.bezelStyle = .rounded
            button.frame = NSRect(x: 18, y: y, width: 284, height: 28)
            panel.addSubview(button)
            return button
        }
        _ = label("XDR 亮度增强", y: 182, size: 17)
        toggleItem = button("开启额外亮度", action: #selector(toggle), y: 142)
        gainLabel = label("", y: 114)
        slider = NSSlider(value: Double(gain), minValue: 1, maxValue: Double(max(gain, 1.25)), target: self, action: #selector(slide(_:)))
        slider.frame = NSRect(x: 20, y: 84, width: 280, height: 24)
        slider.isContinuous = true
        slider.isEnabled = true
        slider.setAccessibilityLabel("额外亮度倍率")
        panel.addSubview(slider)
        infoItem = label("", y: 56)
        let quit = button("退出", action: #selector(quit), y: 16)
        quit.toolTip = "退出并恢复正常亮度"
        popover.contentViewController = controller
        popover.contentSize = panel.frame.size
        popover.behavior = .transient
        popover.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(thermalChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ change: @escaping (AppDelegate) -> Void) {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                change(self)
                self.environmentChanged()
            })
        }
        observe(NSWorkspace.willSleepNotification) { $0.systemSleeping = true }
        observe(NSWorkspace.didWakeNotification) { $0.systemSleeping = false }
        observe(NSWorkspace.screensDidSleepNotification) { $0.displaySleeping = true }
        observe(NSWorkspace.screensDidWakeNotification) { $0.displaySleeping = false }
        observe(NSWorkspace.sessionDidResignActiveNotification) { $0.sessionInactive = true }
        observe(NSWorkspace.sessionDidBecomeActiveNotification) { $0.sessionInactive = false }
        _ = ProcessInfo.processInfo.thermalState // Begin observing thermal changes before the first boost.
        if selfTesting {
            diagnostic = BoostDiagnostics(self)
            diagnostic?.run()
        }
        if CommandLine.arguments.contains("--crash-test-child") {
            gain = 1.1; enabled = true; reconcile()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                reconcile()
                print("CRASH_TEST_READY factors=\(boost.sessions.map { $0.factor })")
                fflush(stdout)
                _exit(42) // Deliberately bypass cleanup to exercise the recovery child.
            }
        }
    }
    private var tooHot: Bool {
        let state = ProcessInfo.processInfo.thermalState
        return state == .serious || state == .critical
    }

    // Common modes keep the final slider event and recovery checks live during tracking.
    private func schedule(after interval: TimeInterval, repeating: Bool = false,
                          _ action: @escaping (AppDelegate) -> Void) -> Timer {
        let timer = Timer(fire: Date(timeIntervalSinceNow: interval), interval: interval, repeats: repeating) { [weak self] _ in
            if let self { action(self) }
        }
        RunLoop.main.add(timer, forMode: .common)
        return timer
    }

    private func updateMaintenanceTimer() {
        let needed = boost.isActive || boost.isRestoring || (panelVisible && !sleeping)
        if needed && timer == nil {
            timer = schedule(after: 1, repeating: true) { $0.maintenance() }
            timer?.tolerance = 0.1
        } else if !needed {
            timer?.invalidate()
            timer = nil
        }
    }

    // One trailing update per frame. Later events replace the target without
    // deferring the deadline, so continuous dragging never starves the display.
    private func scheduleUpdate() {
        guard pendingUpdate == nil else { return }
        pendingUpdate = schedule(after: 1.0 / 60) { $0.reconcile() }
    }

    private func persistGain() {
        guard let saveTimer else { return }
        saveTimer.invalidate()
        self.saveTimer = nil
        if !selfTesting { UserDefaults.standard.set(Double(gain), forKey: "gain") }
    }

    private func stopBoost() {
        if !boost.stop() && !boost.isRestoring { lastError = BoostError.gammaRestore.localizedDescription }
    }

    func maintenance() { reconcile(maintenance: true) }

    private func environmentChanged() {
        resumeWork?.cancel()
        resumeWork = nil
        guard enabled, !sleeping, !tooHot, !boost.isActive else {
            reconcile()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.resumeWork = nil
            self?.reconcile()
        }
        resumeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    func reconcile(maintenance: Bool = false) {
        guard !updating else { return }
        updating = true
        defer { updating = false }
        pendingUpdate?.invalidate()
        pendingUpdate = nil

        let hot = enabled && tooHot
        let shouldRun = enabled && !sleeping && !hot && resumeWork == nil
        let showPanel = panelVisible || selfTesting
        let screens = (shouldRun || showPanel) ? NSScreen.screens.compactMap(BoostDisplay.init) : []
        do {
            if boost.pollRestore() == false { throw BoostError.gammaRestore }
            if shouldRun && !screens.isEmpty && !boost.isRestoring {
                if !boost.matchesScreens(screens) {
                    lastError = nil
                    // Apply the latest target as soon as recovery is armed.
                    try boost.start(screens: screens) { [weak self] in self?.scheduleUpdate() }
                }
                try boost.apply(gain: gain, screens: screens, maintenance: maintenance)
            } else if boost.isActive {
                stopBoost()
            }
        } catch {
            lastError = error.localizedDescription
            enabled = false
            stopBoost()
        }

        if !enabled {
            resumeWork?.cancel()
            resumeWork = nil
        }
        updateMaintenanceTimer()
        if iconActive != boost.isActive {
            iconActive = boost.isActive
            status.button?.image = NSImage(systemSymbolName: iconActive ? "sun.max.fill" : "sun.max",
                                           accessibilityDescription: "XDR 亮度增强")
        }
        if showPanel { updatePanel(screens, hot: hot) }
    }

    private func updatePanel(_ screens: [BoostDisplay], hot: Bool) {
        let message: String?
        if boost.isRestoring { message = "正在恢复屏幕色彩设置…" }
        else if let lastError { message = lastError }
        else if screens.isEmpty { message = "当前内置屏幕没有可用 EDR 空间" }
        else if hot { message = "温度较高，增强已暂停" }
        else if enabled && sleeping { message = "睡眠期间已暂停" }
        else { message = nil }

        let limit = screens.map { $0.limit }.min() ?? 1
        let active = boost.isActive && limit > 1.001
        let state = PanelState(enabled: enabled, active: active, gain: gain,
                               headroom: screens.first?.headroom, limit: limit, message: message)
        guard state != lastPanel else { return }
        if lastPanel?.enabled != enabled {
            toggleItem.state = enabled ? .on : .off
            toggleItem.title = enabled ? "关闭额外亮度" : "开启额外亮度"
        }
        // Allow disabling a paused session even if the built-in display disappeared.
        toggleItem.isEnabled = enabled || !screens.isEmpty
        if lastPanel?.active != active || lastPanel?.limit != limit {
            slider.isEnabled = active
            let upper = Double(active ? limit : GammaBoost.maxMappedGain)
            if slider.maxValue != upper { slider.maxValue = upper }
            slider.toolTip = active ? String(format: "当前可调范围：1.00–%.2f×", Double(limit)) : "等待可用的亮度增强范围"
        }
        let effective = min(gain, limit)
        let displayed = Double(active ? effective : gain)
        if abs(slider.doubleValue - displayed) > 0.00001 { slider.doubleValue = displayed }
        let label = active && effective + 0.001 < gain
            ? String(format: "目标 %.2f× · 当前可用 %.2f×", Double(gain), Double(effective))
            : String(format: "目标增强  %.2f×", Double(gain))
        if gainLabel.stringValue != label { gainLabel.stringValue = label }
        if lastPanel?.headroom != state.headroom || lastPanel?.message != message {
            infoItem.stringValue = message ?? String(format: "系统 EDR 余量  %.2f×", Double(state.headroom ?? 1))
        }
        lastPanel = state
    }

    @objc func toggle() {
        enabled.toggle()
        if enabled { lastError = nil }
        reconcile()
    }
    func reset() { enabled = false; reconcile() }

    @objc func slide(_ sender: NSSlider) {
        guard slider.isEnabled, boost.isActive, sender.doubleValue.isFinite else { return }
        let target = CGFloat(min(max(sender.doubleValue, 1), slider.maxValue))
        guard gain != target else { return }
        gain = target
        scheduleUpdate()
        if let saveTimer {
            saveTimer.fireDate = Date(timeIntervalSinceNow: 0.25)
        } else {
            saveTimer = schedule(after: 0.25) { $0.persistGain() }
        }
    }
    @objc func screensChanged() {
        // A single EDR ramp may generate many notifications with identical values.
        guard !updating, !sleeping, enabled || panelVisible else { return }
        scheduleUpdate()
    }
    @objc func thermalChanged() {
        if Thread.isMainThread { reconcile() }
        else { DispatchQueue.main.async { [weak self] in self?.reconcile() } }
    }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func showControls() {
        if popover.isShown { popover.performClose(nil); return }
        guard let button = status.button else { return }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }
    func popoverWillShow(_ notification: Notification) {
        panelVisible = true
        reconcile()
    }
    func popoverDidClose(_ notification: Notification) {
        panelVisible = false
        persistGain()
        updateMaintenanceTimer()
    }
    func applicationWillTerminate(_ notification: Notification) {
        updating = true
        resumeWork?.cancel()
        pendingUpdate?.invalidate()
        timer?.invalidate()
        persistGain()
        stopBoost()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }
}

if CommandLine.arguments.contains("--restore-gamma-on-eof") {
    exit(GammaRecovery.runHelper())
}
let app = NSApplication.shared
if CommandLine.arguments.contains("--gamma-snapshot") {
    let snapshots = NSScreen.screens.filter { CGDisplayIsBuiltin(displayID($0)) != 0 }.compactMap { try? GammaSnapshot.capture(displayID($0)) }
    if let data = try? JSONEncoder().encode(snapshots) { FileHandle.standardOutput.write(data) }
} else if CommandLine.arguments.contains("--probe") {
    print("Model: \(modelIdentifier())")
    print("macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)")
    for screen in NSScreen.screens {
        print("Display: \(screen.localizedName), builtin=\(CGDisplayIsBuiltin(displayID(screen))), pixels=\(CGDisplayCopyDisplayMode(displayID(screen))?.pixelWidth ?? 0)x\(CGDisplayCopyDisplayMode(displayID(screen))?.pixelHeight ?? 0), currentEDR=\(screen.maximumExtendedDynamicRangeColorComponentValue), potentialEDR=\(screen.maximumPotentialExtendedDynamicRangeColorComponentValue)")
    }
} else {
    app.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
    exit(verificationStatus)
}
