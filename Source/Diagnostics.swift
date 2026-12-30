// Regression diagnostics. Run --self-test after quitting the normal application.
// GPL-3.0. See ATTRIBUTION.md for the section 7(b) notice on XDRBoost contributions.
import AppKit
import Darwin

final class BoostDiagnostics {
    private let app: AppDelegate
    private var results: [(String, Bool)] = []
    private var baselines: [GammaSnapshot] = []
    private let storedGain = UserDefaults.standard.object(forKey: "gain") as? NSNumber
    init(_ app: AppDelegate) { self.app = app }
    private func record(_ name: String, _ passed: Bool) {
        results.append((name, passed))
        print("\(name) \(passed ? "PASS" : "FAIL")")
        fflush(stdout)
    }
    private func later(_ seconds: Double, _ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: action)
    }
    func run() {
        app.screensChanged()
        record("IDLE_NO_POLLING", app.timer == nil && app.pendingUpdate == nil)
        app.popoverWillShow(Notification(name: NSPopover.willShowNotification))
        let polling = app.timer?.isValid == true
        app.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
        record("PANEL_TIMER_LIFETIME", polling && app.timer == nil)
        let low = GammaBoost.gammaFactor(gain: 1.25, headroom: 1.010, potential: 16)
        let high = GammaBoost.gammaFactor(gain: 1.25, headroom: 1.011, potential: 16)
        record("CONTINUOUS_CURVE", abs(high - low) < 0.001 && high < 1.01)
        record("REFERENCE_MAX", abs(GammaBoost.gammaFactor(gain: 3.2, headroom: 3.2, potential: 16) - 1.59) < 0.001)
        app.gain = 3.2
        app.reconcile()
        record("USER_TARGET_RETAINED", app.gain == 3.2 && GammaBoost.adjustableLimit(headroom: 1.02, potential: 16) == 1.02)
        let cap = GammaBoost.adjustableLimit(headroom: 6, potential: 16)
        record("SLIDER_CAP_MATCHES_CURVE", cap == 3.2
               && GammaBoost.gammaFactor(gain: cap, headroom: 6, potential: 16) > GammaBoost.gammaFactor(gain: 2.5, headroom: 6, potential: 16)
               && GammaBoost.gammaFactor(gain: cap, headroom: 6, potential: 16) == GammaBoost.gammaFactor(gain: 6, headroom: 6, potential: 16)
               && GammaBoost.adjustableLimit(headroom: 16, potential: 16) == 1)
        app.gain = 1.1
        app.enabled = true
        app.reconcile()
        baselines = app.boost.sessions.map { $0.baseline }
        later(4) { [self] in primaryChecks() }
    }
    private func primaryChecks() {
        let sessions = app.boost.sessions
        let ids = sessions.map { $0.window.windowNumber }
        app.reconcile()
        app.thermalChanged()
        app.reconcile()
        record("IDEMPOTENT_RECONCILE", !ids.isEmpty && app.boost.sessions.map { $0.window.windowNumber } == ids)
        let tiny = !sessions.isEmpty && sessions.allSatisfy { $0.window.frame.width <= 1 && $0.view.drawableSize == CGSize(width: 1, height: 1) && $0.view.layer?.compositingFilter == nil }
        record("TINY_EDR_TRIGGER", tiny && app.boost.frames > 0 && app.boost.renderingErrors.isEmpty)
        record("BOUNDED_RENDERING", !sessions.isEmpty && sessions.allSatisfy {
            $0.view.isPaused && !$0.view.enableSetNeedsDisplay && (2...6).contains($0.view.completedFrames)
        })
        let limit = app.slider.maxValue
        var readback = app.slider.isEnabled
        for gain in [1.0, min(1.15, limit), min(1.1, limit)] {
            app.slider.doubleValue = gain
            readback = app.slider.sendAction(app.slider.action, to: app.slider.target) && readback
            readback = readback && abs(Double(app.gain) - gain) < 0.001
            app.reconcile()
            for session in app.boost.sessions {
                if let screen = NSScreen.screens.compactMap(BoostDisplay.init).first(where: { $0.id == session.baseline.display }) {
                    let expected = GammaBoost.gammaFactor(gain: gain, headroom: screen.headroom, potential: screen.potential)
                    readback = readback && abs(expected - session.factor) < 0.0005
                } else { readback = false }
                readback = readback && ((try? GammaSnapshot.capture(session.baseline.display).matches(session.baseline, factor: session.factor)) ?? false)
            }
        }
        record("SLIDER_GAMMA_READBACK", readback && app.boost.sessions.contains { $0.factor > 1.001 })
        sliderBurstCheck()
    }
    private func sliderBurstCheck() {
        let initial = app.boost.sessions.map { $0.factor }
        app.screensChanged()
        let pending = app.pendingUpdate
        for index in 0..<240 {
            app.slider.doubleValue = index.isMultiple(of: 2) ? 1.06 : 1
            _ = app.slider.sendAction(app.slider.action, to: app.slider.target)
            app.screensChanged()
        }
        record("COALESCED_SLIDER_AND_SCREEN_EVENTS", pending != nil && pending === app.pendingUpdate
               && app.boost.sessions.map { $0.factor } == initial && app.gain == 1)
        later(0.15) { [self] in
            record("FINAL_SLIDER_EVENT", app.boost.isActive && app.boost.sessions.allSatisfy {
                $0.factor == 1 && ((try? GammaSnapshot.capture($0.baseline.display).matches($0.baseline)) ?? false)
            })
            app.slider.doubleValue = 1.1
            _ = app.slider.sendAction(app.slider.action, to: app.slider.target)
            app.reconcile()
            repairCheck()
        }
    }
    private func repairCheck() {
        let oldView = app.boost.sessions.first?.view
        do {
            try app.boost.repairStalledTriggers(now: ProcessInfo.processInfo.systemUptime + 60)
            record("DELAYED_TIMER_KEEPS_HEALTHY_TRIGGER", oldView != nil && app.boost.sessions.first?.view === oldView)
            oldView?.draw() // Completion cannot run until this main-thread call returns.
            try app.boost.repairStalledTriggers(now: ProcessInfo.processInfo.systemUptime + 6)
            record("RENDER_STALL_REPAIR", oldView != nil && app.boost.sessions.first?.view !== oldView)
            app.reconcile()
            record("WAIT_FOR_REPAIRED_FRAME", app.boost.sessions.first?.factor == 1)
        } catch { record("RENDER_STALL_REPAIR", false) }
        later(1) { [self] in
            record("REPAIRED_RENDERING", app.boost.frames > 0)
            colorConflictCheck()
        }
    }
    private func colorConflictCheck() {
        guard let original = baselines.first else { record("COLOR_CONFLICT_PRESERVED", false); finish(); return }
        _ = original.apply(0.97) // Simulate a different app changing gamma.
        let foreign = try? GammaSnapshot.capture(original.display)
        app.maintenance()
        let after = try? GammaSnapshot.capture(original.display)
        record("COLOR_CONFLICT_PRESERVED", !app.enabled && !app.boost.isActive && foreign != nil && (after?.matches(foreign!) ?? false))
        _ = original.restoreIfOwned(factors: [0.97])
        wakeCheck()
    }
    private func wakeCheck() {
        app.enabled = true
        app.lastError = nil
        app.reconcile()
        let center = NSWorkspace.shared.notificationCenter
        app.screensChanged()
        center.post(name: NSWorkspace.willSleepNotification, object: nil)
        center.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        center.post(name: NSWorkspace.didWakeNotification, object: nil)
        record("DISPLAY_SLEEP_GATE", !app.boost.isActive && app.sleeping)
        record("SLEEP_CANCELS_PENDING_WORK", app.timer == nil && app.pendingUpdate == nil)
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        center.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        later(1) { [self] in
            let ids = app.boost.sessions.map { $0.window.windowNumber }
            app.reconcile()
            record("WAKE_DEBOUNCE", !ids.isEmpty && ids == app.boost.sessions.map { $0.window.windowNumber })
            later(1) { [self] in watchdogFailureCheck() }
        }
    }
    private func watchdogFailureCheck() {
        guard let pid = app.boost.recoveryPID else { record("WATCHDOG_DEATH", false); finish(); return }
        kill(pid, SIGKILL)
        later(0.4) { [self] in
            app.maintenance()
            record("WATCHDOG_DEATH", !app.enabled && !app.boost.isActive)
            app.enabled = true
            app.lastError = nil
            app.reconcile()
            later(1) { [self] in watchdogHangCheck() }
        }
    }
    private func watchdogHangCheck() {
        guard let pid = app.boost.recoveryPID else { record("NONBLOCKING_STOP", false); finish(); return }
        kill(pid, SIGSTOP)
        let start = ProcessInfo.processInfo.systemUptime
        app.reset()
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        record("NONBLOCKING_STOP", elapsed < 0.25 && !app.boost.isActive)
        later(1.3) { [self] in
            record("HUNG_CHILD_REAPED", kill(pid, 0) != 0)
            restoreFallbackCheck()
        }
    }
    private func restoreFallbackCheck() {
        app.enabled = true
        app.lastError = nil
        app.reconcile()
        later(1.5) { [self] in
            let gammaWasBoosted = app.boost.sessions.contains { $0.factor > 1.001 }
            app.enabled = false
            let restoredByParent = app.boost.stop(restore: { _, _ in false })
            let delegated = app.boost.isRestoring
            later(2.3) { [self] in
                let restored = !baselines.isEmpty && baselines.allSatisfy {
                    (try? GammaSnapshot.capture($0.display).matches($0)) ?? false
                }
                record("RESTORE_FALLBACK", gammaWasBoosted && !restoredByParent && delegated && restored)
                finish()
            }
        }
    }
    private func finish() {
        app.reset()
        var restored = !baselines.isEmpty
        for baseline in baselines {
            restored = restored && ((try? GammaSnapshot.capture(baseline.display).matches(baseline)) ?? false)
        }
        record("FINAL_GAMMA_RESTORED", restored)
        record("IDLE_AFTER_RESTORE", app.timer == nil && app.pendingUpdate == nil && !app.boost.isRestoring)
        record("PREFERENCE_UNCHANGED", storedGain == UserDefaults.standard.object(forKey: "gain") as? NSNumber)
        let passed = results.allSatisfy { $0.1 }
        verificationStatus = passed ? 0 : 1
        print("REGRESSION_SUITE \(passed ? "PASS" : "FAIL") checks=\(results.count)")
        fflush(stdout)
        NSApp.terminate(nil)
    }
}
