import Foundation

/// Store a monotonic deadline, not a timer or a decrementing counter. Recycled
/// rows, backgrounding and wall-clock corrections don't change the result.
struct A2UICountdown: Equatable, Sendable {
    typealias Instant = ContinuousClock.Instant

    enum Phase: Equatable, Sendable {
        case ready, running, paused, finished

        var description: String {
            switch self {
            case .ready: L10n.text("ui.a2ui_clock_ready")
            case .running: L10n.text("ui.a2ui_clock_running")
            case .paused: L10n.text("ui.a2ui_clock_paused")
            case .finished: L10n.text("ui.a2ui_clock_finished")
            }
        }

        var action: String {
            switch self {
            case .ready: L10n.text("ui.a2ui_start")
            case .running: L10n.text("ui.a2ui_pause")
            case .paused: L10n.text("ui.a2ui_resume")
            case .finished: L10n.text("ui.a2ui_again")
            }
        }
    }

    struct Reading: Equatable, Sendable {
        let phase: Phase
        let total: Int
        let remaining: Int

        var fraction: Double { Double(remaining) / Double(total) }

        var time: String {
            let minutes = remaining / 60
            let seconds = remaining % 60
            if minutes < 60 { return String(format: "%02d:%02d", minutes, seconds) }
            return String(format: "%02d:%02d:%02d", minutes / 60, minutes % 60, seconds)
        }

        var description: String { L10n.format("ui.a2ui_clock_reading", phase.description, time) }
    }

    private enum Mode: Equatable, Sendable {
        case ready
        case running(Instant)
        case paused(Duration)
        case snapshot(Reading)
    }

    let seconds: Int
    private var mode: Mode = .ready

    var isReady: Bool {
        if case .ready = mode { return true }
        return false
    }

    init(seconds: Int) {
        self.seconds = min(86_400, max(1, seconds))
    }

    func reading(at now: Instant) -> Reading {
        let phase: Phase
        let exact: Duration
        switch mode {
        case .snapshot(let reading): return reading
        case .ready: return Reading(phase: .ready, total: seconds, remaining: seconds)
        case .running(let deadline):
            phase = deadline <= now ? .finished : .running
            exact = now.duration(to: deadline)
        case .paused(let value):
            phase = .paused
            exact = value
        }
        let parts = min(.seconds(seconds), max(.zero, exact)).components
        let remaining = Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0)
        return Reading(phase: phase, total: seconds, remaining: remaining)
    }

    func nextChange(after now: Instant, phaseOnly: Bool = false) -> Instant? {
        guard case .running(let end) = mode, now < end else { return nil }
        if phaseOnly { return end }
        return end.advanced(by: .seconds(1 - reading(at: now).remaining))
    }

    func snapshot(at now: Instant) -> Self {
        var copy = self
        copy.mode = .snapshot(reading(at: now))
        return copy
    }

    mutating func toggle(at now: Instant) {
        switch mode {
        case .snapshot: return
        case .running(let deadline) where deadline > now:
            mode = .paused(min(.seconds(seconds), now.duration(to: deadline)))
        case .paused(let remaining):
            mode = .running(now.advanced(by: remaining))
        case .ready, .running:
            mode = .running(now.advanced(by: .seconds(seconds)))
        }
    }
}
