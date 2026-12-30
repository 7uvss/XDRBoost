// XDRBoost, GPL-3.0. Tiny EDR trigger + gamma technique informed by
// BrightIntosh (Niklas Rousset). See THIRD_PARTY_NOTICES.md.
// See ATTRIBUTION.md for the section 7(b) notice on original XDRBoost contributions.
import AppKit
import MetalKit
import Darwin

// Read each display property once per update. The UI and the gamma calculation
// must use the same amount of live headroom, especially during EDR transitions.
struct BoostDisplay {
    let id: CGDirectDisplayID
    let frame: NSRect
    let headroom: CGFloat
    let potential: CGFloat

    init?(_ screen: NSScreen) {
        id = displayID(screen)
        guard CGDisplayIsBuiltin(id) != 0 else { return nil }
        potential = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
        guard potential.isFinite, potential > 1 else { return nil }
        frame = screen.frame
        let live = screen.maximumExtendedDynamicRangeColorComponentValue
        headroom = live.isFinite ? max(1, live) : 1
    }

    var limit: CGFloat { GammaBoost.adjustableLimit(headroom: headroom, potential: potential) }
}

struct GammaSnapshot: Codable {
    let display: CGDirectDisplayID
    let red: [Float]
    let green: [Float]
    let blue: [Float]
    static func capture(_ display: CGDirectDisplayID) throws -> GammaSnapshot {
        // Extended-range writes were verified with 256 entries on this Mac.
        let size: UInt32 = 256
        var red = [Float](repeating: 0, count: Int(size))
        var green = [Float](repeating: 0, count: Int(size))
        var blue = [Float](repeating: 0, count: Int(size))
        var count: UInt32 = 0
        let result = CGGetDisplayTransferByTable(display, size, &red, &green, &blue, &count)
        guard result == .success, count >= 2, count <= size else { throw BoostError.gammaRead }
        if count < size {
            red.removeLast(Int(size - count))
            green.removeLast(Int(size - count))
            blue.removeLast(Int(size - count))
        }
        return GammaSnapshot(display: display, red: red, green: green, blue: blue)
    }
    @discardableResult func apply(_ factor: Float = 1) -> CGError {
        guard (2...256).contains(red.count), red.count == green.count, red.count == blue.count,
              factor.isFinite else { return .illegalArgument }
        if factor == 1 {
            return CGSetDisplayTransferByTable(display, UInt32(red.count), red, green, blue)
        }
        let r = red.map { $0 * factor }, g = green.map { $0 * factor }, b = blue.map { $0 * factor }
        return CGSetDisplayTransferByTable(display, UInt32(r.count), r, g, b)
    }
    func matches(_ original: GammaSnapshot, factor: Float = 1, tolerance: Float = 0.003) -> Bool {
        func matchesChannel(_ actual: [Float], _ base: [Float]) -> Bool {
            guard actual.count == base.count else { return false }
            for i in actual.indices {
                guard abs(actual[i] - base[i] * factor) < tolerance else { return false }
            }
            return true
        }
        return matchesChannel(red, original.red) && matchesChannel(green, original.green) && matchesChannel(blue, original.blue)
    }

    func restoreIfOwned(factors: [Float]) -> Bool {
        guard let current = try? Self.capture(display) else { return false }
        guard factors.contains(where: { current.matches(self, factor: $0) }) else { return true }
        if current.matches(self, tolerance: 0.0001) { return true }
        return apply() == .success && ((try? Self.capture(display).matches(self)) ?? false)
    }
}

enum BoostError: LocalizedError {
    case gammaRead, gammaWrite, gammaRestore, colorConflict, recoveryUnavailable, renderStalled
    var errorDescription: String? {
        switch self {
        case .gammaRead: return "无法读取 Gamma，增强已关闭"
        case .gammaWrite: return "Gamma 写入失败，增强已关闭"
        case .gammaRestore: return "Gamma 恢复未确认，请检查显示设置"
        case .colorConflict: return "色彩设置已变化，增强已关闭"
        case .recoveryUnavailable: return "恢复保护不可用，增强已关闭"
        case .renderStalled: return "EDR 渲染异常，增强已关闭"
        }
    }
}

struct RecoveryMessage: Codable {
    var command: String
    var snapshots: [GammaSnapshot]? = nil
    var display: CGDirectDisplayID? = nil
    var factors: [Float]? = nil
}

// A small, atomic prepare message is queued BEFORE each gamma write. The child
// restores only gamma values still owned by this session, even after a crash.
// Writes are nonblocking; no child can hang the UI thread.
final class GammaRecovery {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let encoder = JSONEncoder()
    private let started = ProcessInfo.processInfo.systemUptime
    private(set) var ready = false
    private var acknowledgement = Data()
    private var finished = false
    var pid: Int32 { process.processIdentifier }
    var recoveryResult: Bool? {
        guard !process.isRunning else { return nil }
        return process.terminationReason == .exit && process.terminationStatus == 0
    }
    init(_ snapshots: [GammaSnapshot], onReady: @escaping () -> Void) throws {
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--restore-gamma-on-eof"]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        input.fileHandleForReading.closeFile()
        output.fileHandleForWriting.closeFile()
        let fd = input.fileHandleForWriting.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0,
              fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            finish()
            throw BoostError.recoveryUnavailable
        }
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let bytes = try? handle.read(upToCount: 6), !bytes.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.finished, !self.ready else { return }
                self.acknowledgement.append(bytes)
                if self.acknowledgement == Data("READY\n".utf8) {
                    self.ready = true
                    onReady()
                }
            }
        }
        do { try send(RecoveryMessage(command: "init", snapshots: snapshots)) }
        catch { finish(); throw error }
    }
    private func send(_ message: RecoveryMessage) throws {
        guard !finished, process.isRunning else { throw BoostError.recoveryUnavailable }
        var data = try encoder.encode(message)
        data.append(10)
        // The init message precedes any writes to the display. A partial init
        // safely aborts startup. Subsequent prepare/disarm messages fit PIPE_BUF.
        let written = data.withUnsafeBytes { raw in Darwin.write(input.fileHandleForWriting.fileDescriptor, raw.baseAddress, raw.count) }
        guard written == data.count else { throw BoostError.recoveryUnavailable }
    }
    func prepare(display: CGDirectDisplayID, previous: Float, next: Float) throws {
        guard ready else { throw BoostError.recoveryUnavailable }
        try send(RecoveryMessage(command: "prepare", display: display, factors: [previous, next]))
    }
    func checkHealth() throws {
        guard process.isRunning, ready || ProcessInfo.processInfo.systemUptime - started < 3 else {
            throw BoostError.recoveryUnavailable
        }
    }
    func finish(retryRestore: Bool = false) {
        guard !finished else { return }
        finished = true
        if process.isRunning {
            // EOF hands off recovery. Resume a suspended helper so it can
            // handle EOF even if the app exits immediately afterward.
            kill(pid, retryRestore ? SIGCONT : SIGKILL)
        }
        input.fileHandleForWriting.closeFile()
        output.fileHandleForReading.readabilityHandler = nil
        output.fileHandleForReading.closeFile()
    }
    deinit { finish() }

    static func runHelper() -> Int32 {
        let input = FileHandle.standardInput
        let decoder = JSONDecoder()
        var pending = Data()
        var baselines: [GammaSnapshot] = []
        var ownedFactors: [CGDirectDisplayID: [Float]] = [:]
        while true {
            // This process has no AppKit event loop to drain autoreleased
            // pipe buffers. Release each read before waiting for more input.
            let chunk = autoreleasepool { input.availableData }
            if chunk.isEmpty { break }
            pending.append(chunk)
            guard pending.count < 256_000 else { return 2 }
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 10) {
                let line = pending[start..<newline]
                start = pending.index(after: newline)
                guard let message = try? decoder.decode(RecoveryMessage.self, from: line) else { return 2 }
                switch message.command {
                case "init":
                    baselines = message.snapshots ?? []
                    for snapshot in baselines { ownedFactors[snapshot.display] = [1] }
                    FileHandle.standardOutput.write(Data("READY\n".utf8))
                case "prepare":
                    if let display = message.display, let factors = message.factors { ownedFactors[display] = factors }
                case "disarm": return 0
                default: return 2
                }
            }
            // Compact once per read, preserving a partial message for the next read.
            pending.removeSubrange(..<start)
        }
        // Bound recovery even if a display API stalls. This timer runs in
        // the helper and survives the exit of the menu bar app.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { _exit(3) }
        var remaining = baselines
        for delay in [0.0, 0.15, 0.35] {
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            remaining = remaining.filter { baseline in
                !baseline.restoreIfOwned(factors: ownedFactors[baseline.display] ?? [])
            }
            if remaining.isEmpty { return 0 }
        }
        return 1
    }
}

final class EDRTriggerView: MTKView, MTKViewDelegate {
    private let queue: MTLCommandQueue
    private(set) var inFlightSince: TimeInterval?
    private(set) var completedFrames = 0
    private(set) var consecutiveFailures = 0
    private(set) var renderingError: String?
    init(triggerFrame frame: NSRect) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw BoostError.renderStalled }
        self.queue = queue
        super.init(frame: frame, device: device)
        // The pixel is static. Share the integrity timer instead of running
        // an independent display link for the lifetime of the boost.
        isPaused = true
        enableSetNeedsDisplay = false
        colorPixelFormat = .rgba16Float
        colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        autoResizeDrawable = false
        drawableSize = CGSize(width: 1, height: 1)
        clearColor = MTLClearColorMake(1.6, 1.6, 1.6, 1)
        guard let metal = layer as? CAMetalLayer else { throw BoostError.renderStalled }
        metal.wantsExtendedDynamicRangeContent = true
        delegate = self
    }
    required init(coder: NSCoder) { fatalError("unsupported") }
    func draw(in view: MTKView) {
        guard inFlightSince == nil else { return }
        guard let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let buffer = queue.makeCommandBuffer(), let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else {
            consecutiveFailures += 1
            return
        }
        encoder.endEncoding()
        inFlightSince = ProcessInfo.processInfo.systemUptime
        buffer.present(drawable)
        buffer.addCompletedHandler { [weak self] command in
            let success = command.status == .completed
            let error = success ? nil : command.error?.localizedDescription ?? "Metal command buffer did not complete"
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlightSince = nil
                if success {
                    self.completedFrames += 1
                    self.consecutiveFailures = 0
                    self.renderingError = nil
                } else {
                    self.consecutiveFailures += 1
                    self.renderingError = error
                }
            }
        }
        buffer.commit()
    }
    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}
}

final class TriggerWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class GammaBoost {
    struct Session {
        let baseline: GammaSnapshot
        let frame: NSRect
        let window: TriggerWindow
        var view: EDRTriggerView
        var factor: Float = 1
        var started = ProcessInfo.processInfo.systemUptime
        var repairs = 0
    }
    private(set) var sessions: [Session] = []
    private var recovery: GammaRecovery?
    private var pendingRestore: GammaRecovery?
    var isRestoring: Bool { pendingRestore != nil }
    var recoveryPID: Int32? { recovery?.pid }
    var isActive: Bool { !sessions.isEmpty }
    var frames: Int { sessions.reduce(0) { $0 + $1.view.completedFrames } }
    var renderingErrors: [String] { sessions.compactMap { $0.view.renderingError } }
    func matchesScreens(_ screens: [BoostDisplay]) -> Bool {
        sessions.count == screens.count && zip(sessions, screens).allSatisfy {
            $0.baseline.display == $1.id && $0.frame == $1.frame
        }
    }
    func start(screens: [BoostDisplay], onReady: @escaping () -> Void) throws {
        let restored = stop()
        guard !isRestoring else { return }
        guard restored else { throw BoostError.gammaRestore }
        guard !screens.isEmpty else { return }
        let baselines = try screens.map { try GammaSnapshot.capture($0.id) }
        recovery = try GammaRecovery(baselines, onReady: onReady)
        do {
            for (screen, baseline) in zip(screens, baselines) {
                let frame = NSRect(x: screen.frame.minX, y: screen.frame.maxY - 1, width: 1, height: 1)
                let window = TriggerWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.setFrame(frame, display: false)
                window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
                window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
                window.animationBehavior = .none
                window.backgroundColor = .clear
                window.isOpaque = false
                window.hasShadow = false
                window.ignoresMouseEvents = true
                window.hidesOnDeactivate = false
                window.isExcludedFromWindowsMenu = true
                let view = try EDRTriggerView(triggerFrame: NSRect(origin: .zero, size: frame.size))
                window.contentView = view
                sessions.append(Session(baseline: baseline, frame: screen.frame, window: window, view: view))
                window.orderFrontRegardless()
                view.draw()
            }
        } catch { stop(); throw error }
    }
    static let maxMappedGain: CGFloat = 3.2

    static func adjustableLimit(headroom: CGFloat, potential: CGFloat) -> CGFloat {
        guard headroom.isFinite, potential.isFinite else { return 1 }
        let maximum = max(potential, maxMappedGain + 0.01)
        guard headroom < maximum else { return 1 }
        return max(1, min(headroom, maxMappedGain))
    }
    static func gammaFactor(gain: CGFloat, headroom: CGFloat, potential: CGFloat) -> Float {
        guard gain.isFinite, headroom.isFinite, potential.isFinite else { return 1 }
        let reference = maxMappedGain
        let maximum = max(potential, reference + 0.01)
        let highHeadroomRolloff = 1 - min(max((headroom - reference) / (maximum - reference), 0), 1)
        // Fixed reference span avoids dividing by near-zero live headroom.
        // The curve is continuous at EDR=1 and never magnifies tiny headroom.
        let fraction = (max(1, min(gain, adjustableLimit(headroom: headroom, potential: potential))) - 1) / (reference - 1)
        return Float(1 + 0.59 * highHeadroomRolloff * fraction)
    }
    private func assertOwnership(_ session: Session) throws {
        let actual = try GammaSnapshot.capture(session.baseline.display)
        guard actual.matches(session.baseline, factor: session.factor) else { throw BoostError.colorConflict }
    }
    private func setFactor(_ index: Int, _ factor: Float) throws {
        try assertOwnership(sessions[index])
        guard let recovery, recovery.ready else { return }
        try recovery.prepare(display: sessions[index].baseline.display, previous: sessions[index].factor, next: factor)
        let result = sessions[index].baseline.apply(factor)
        if result != .success {
            // If a failed native call nevertheless changed the table, retain
            // ownership information so stop() can still restore it.
            if let actual = try? GammaSnapshot.capture(sessions[index].baseline.display), actual.matches(sessions[index].baseline, factor: factor) {
                sessions[index].factor = factor
            }
            throw BoostError.gammaWrite
        }
        sessions[index].factor = factor
    }
    func apply(gain: CGFloat, screens: [BoostDisplay], maintenance: Bool) throws {
        try recovery?.checkHealth()
        guard recovery?.ready == true else { return }
        if maintenance { try repairStalledTriggers() }
        for index in sessions.indices {
            let session = sessions[index]
            guard let screen = screens.first(where: { $0.id == session.baseline.display }) else { continue }
            // Wait for the first successful frame, including after a repair.
            let factor = session.view.completedFrames == 0 ? 1
                : Self.gammaFactor(gain: gain, headroom: screen.headroom, potential: screen.potential)
            if abs(session.factor - factor) >= 0.0005 || (factor == 1 && session.factor != 1) {
                try setFactor(index, factor) // Also checks ownership immediately before writing.
            } else if maintenance {
                try assertOwnership(session)
            }
            if maintenance { session.view.draw() }
        }
    }
    func repairStalledTriggers(now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        for index in sessions.indices {
            let session = sessions[index]
            guard now - session.started >= 5 else { continue }
            // A delayed maintenance timer says nothing about the GPU. Only
            // time out work actually submitted to Metal.
            let timedOut = session.view.inFlightSince.map { now - $0 > 4 } ?? false
            let stalled = timedOut || session.view.consecutiveFailures >= 3
            guard stalled else { continue }
            guard session.repairs < 1 else { throw BoostError.renderStalled }
            // Release the gamma boost before replacing a failed EDR source.
            try setFactor(index, 1)
            let view = try EDRTriggerView(triggerFrame: NSRect(origin: .zero, size: session.window.frame.size))
            session.window.contentView = view
            sessions[index].view = view
            sessions[index].started = ProcessInfo.processInfo.systemUptime
            sessions[index].repairs += 1
            view.draw()
        }
    }
    @discardableResult func stop() -> Bool {
        stop(restore: { $0.restoreIfOwned(factors: [$1]) })
    }

    // Allow the hardware diagnostics to exercise the fallback without
    // relying on a real display API failure.
    @discardableResult func stop(restore: (GammaSnapshot, Float) -> Bool) -> Bool {
        let ending = sessions
        sessions.removeAll()
        let watchdog = recovery
        recovery = nil
        var restored = true
        for session in ending {
            if !restore(session.baseline, session.factor) { restored = false }
            session.window.orderOut(nil)
            session.window.contentView = nil
        }
        if !restored, let watchdog, watchdog.ready, watchdog.recoveryResult == nil {
            pendingRestore = watchdog
            watchdog.finish(retryRestore: true)
        } else {
            watchdog?.finish()
        }
        return restored
    }

    func pollRestore() -> Bool? {
        guard let result = pendingRestore?.recoveryResult else { return nil }
        pendingRestore = nil
        return result
    }
    deinit { stop() }
}
