import Foundation

/// One selected duration, one close/open cycle. No polling or app detection.
@MainActor
final class ManualLidSession {
    enum Phase: Equatable { case idle, arming, confirming, ready, running, stopping, blocked, failed(String) }
    private(set) var steps = 0
    private(set) var phase: Phase = .idle
    private(set) var notice: String?
    var onChange: (() -> Void)?
    private let manager: SessionManager
    private var revision = 0
    private var closed = false
    private var queuedClose: Date?
    private var queuedCloseExpired: Bool {
        guard let event = queuedClose else { return false }
        return event.addingTimeInterval(seconds) <= manager.now
    }
    var preparing: Bool { phase == .arming || phase == .confirming }
    var needsRecovery: Bool {
        !preparing && phase != .stopping &&
            (manager.pendingEnd != nil || (!manager.isActive && manager.state.isDirty))
    }
    var settings: SliderSettings { manager.config.sliderSettings }
    var seconds: TimeInterval { settings.seconds(at: steps) }
    var armingWindow: TimeInterval { min(6 * 3600, settings.maximumSeconds) }
    func applySettings(_ settings: SliderSettings, battery: BatterySettings? = nil) throws {
        try settings.validate()
        let battery = battery ?? manager.config.batterySettings
        try battery.validate()
        guard !manager.isActive, !manager.state.isDirty, manager.pendingEnd == nil, !preparing, phase != .stopping else {
            throw SettingsError.invalid("Cancel the current timer before changing the slider.")
        }
        var updated = manager.config
        updated.sliderStepMinutes = settings.stepMinutes
        updated.maxDuration = settings.maximumSeconds
        updated.lowPowerFloor = battery.lowPowerPercent
        updated.endFloor = battery.stopPercent
        try manager.store.saveConfig(updated)
        manager.config = updated
        steps = 0
        notice = nil
        phase = .idle
        onChange?()
    }

    init(manager: SessionManager) {
        self.manager = manager
        manager.onEndCompleted = { [weak self] outcome in self?.ended(outcome) }
    }
    private func ended(_ outcome: EndOutcome) {
        queuedClose = nil
        if phase != .stopping { revision += 1 }
        steps = 0
        if outcome == .restored {
            phase = .idle
            switch manager.lastEndReason {
            case .batteryFloor: notice = "Timer stopped below \(manager.config.endFloor)% battery. Connect power or change the limit in Settings."
            case .thermalCritical: notice = "Timer stopped because your Mac is too hot. Let it cool before restarting."
            case .timer: notice = "Timer finished. Normal sleep is restored."
            default: notice = nil
            }
        }
        else { phase = .failed(manager.lastError ?? "Restoration is pending. Leave WideAwake running.") }
        onChange?()
    }
    func prepare(lidClosed: Bool) async {
        closed = lidClosed
        if lidClosed, let s = manager.session {
            steps = min(settings.stepCount, max(1, Int(ceil(s.remaining(at: manager.now) / settings.stepSeconds))))
            phase = .running
        } else {
            if manager.isActive || manager.state.isDirty {
                let outcome = await manager.end(reason: .user)
                ended(outcome)
            } else { steps = 0; phase = .idle }
        }
        onChange?()
    }
    func choose(_ rawSteps: Int) async {
        if rawSteps > 0, preparing || phase == .stopping { return }
        queuedClose = nil
        notice = nil
        revision += 1
        let ticket = revision
        steps = min(settings.stepCount, max(0, rawSteps))
        guard steps > 0 else { await stop(); return }
        phase = .arming; onChange?()
        let ok: Bool
        let prearm = closed ? seconds : armingWindow
        if manager.isActive { ok = await manager.resetDuration(prearm) }
        else {
            ok = await manager.start(duration: prearm) { [self] in
                revision == ticket && !queuedCloseExpired
            } != nil
        }
        guard revision == ticket else { return }
        if ok, manager.isActive {
            if let event = queuedClose {
                queuedClose = nil
                await confirmClose(at: event)
                return
            }
            phase = closed ? .running : .ready
        } else {
            if queuedCloseExpired, !manager.isActive {
                // No new hold was acquired. A previous journal belongs to
                // its owner and must not be released as part of this start.
                queuedClose = nil
                steps = 0
                phase = .failed(manager.lastError ?? "Timer expired during preparation.")
                onChange?()
                return
            }
            let blocked = manager.startBlockMessage
            await failSafely(blocked ?? notice ?? manager.lastError ?? "Could not start. Try again.", powerBlocked: blocked != nil)
        }
        onChange?()
    }
    func lidChanged(_ isClosed: Bool) async {
        await receiveLidChange(isClosed)?.value
    }

    /// Called directly by the observer. Capture the instant and invalidate
    /// an obsolete request before deferring the manager operation.
    @discardableResult
    func receiveLidChange(_ isClosed: Bool) -> Task<Void, Never>? {
        guard isClosed != closed else { return nil }
        let event = manager.now
        closed = isClosed
        guard phase != .stopping else { return nil }
        if !isClosed {
            guard steps > 0 || manager.isActive || manager.state.isDirty else { return nil }
            revision += 1
            phase = .stopping
            onChange?()
            return Task { await stop() }
        }
        guard steps > 0 else { return nil }
        if phase == .arming {
            // Let the existing start or re-selection finish before changing its deadline.
            queuedClose = event
            phase = .confirming
            onChange?()
            return nil
        }
        guard manager.isActive else { return nil }
        let ticket = revision
        phase = .confirming
        onChange?()
        return Task {
            guard revision == ticket, closed else { return }
            await confirmClose(at: event)
        }
    }
    private func confirmClose(at event: Date) async {
        let ticket = revision
        phase = .confirming
        onChange?()
        let ok = await manager.resetDuration(seconds, from: event)
        guard revision == ticket, closed else { return }
        if ok { phase = .running }
        else { await failSafely(manager.lastError ?? "Timer could not be updated.") }
        onChange?()
    }
    private func failSafely(_ message: String, powerBlocked: Bool = false) async {
        await stop()
        guard steps == 0, phase == .idle else { return }
        phase = powerBlocked ? .blocked : .failed(message)
        onChange?()
    }
    func stop() async {
        revision += 1
        let ticket = revision
        steps = 0
        queuedClose = nil
        // An asynchronous start can be waiting on its initial observation,
        // before there is a session or journal. End must invalidate it too.
        if !preparing && phase != .stopping && !manager.isActive && !manager.state.isDirty && manager.pendingEnd == nil { phase = .idle; onChange?(); return }
        phase = .stopping; onChange?()
        let outcome = await manager.end(reason: .user)
        guard revision == ticket else { return }
        if outcome == .restored { phase = .idle }
        else { phase = .failed(manager.lastError ?? "Restoration is pending. Leave WideAwake running.") }
        onChange?()
    }
}
