#if os(macOS)
import Foundation
import IOKit.pwr_mgt

/// When the Mac should stay awake: never, always, or during working hours.
public struct KeepAwakeSchedule: Codable, Equatable {
    public enum Mode: String, Codable, CaseIterable { case off, always, workHours }
    public var mode: Mode = .off
    /// Minutes after midnight. An end before the start runs past midnight.
    public var start = 8 * 60
    public var end = 18 * 60
    /// Calendar weekdays, 1 is Sunday. For a shift past midnight, the day it starts.
    public var weekdays: Set<Int> = Set(2...6)
    /// Also keeps the display on, not only the system.
    public var display = false
    public init() {}

    /// Whether the Mac should be awake at `now`, and until when that holds (nil when it holds indefinitely).
    public func state(now: Date, calendar: Calendar = .current) -> (awake: Bool, until: Date?) {
        switch mode {
        case .off: return (false, nil)
        case .always: return (true, nil)
        case .workHours:
            guard start != end, !weekdays.isEmpty else { return (false, nil) }
            let today = calendar.startOfDay(for: now)
            // A shift that started yesterday may still be running after midnight.
            for offset in [-1, 0] {
                guard let day = calendar.date(byAdding: .day, value: offset, to: today),
                      weekdays.contains(calendar.component(.weekday, from: day)),
                      let from = calendar.date(byAdding: .minute, value: start, to: day),
                      let to = calendar.date(byAdding: .minute, value: end + (end < start ? 24 * 60 : 0), to: day),
                      from <= now, now < to else { continue }
                return (true, to)
            }
            return (false, nil)
        }
    }
}

/// AFK's own Amphetamine: holds the same power assertions while the schedule says so.
/// A closed lid still sleeps unless the Mac is on power with an external display, as with any app.
@MainActor public final class KeepAwake: ObservableObject {
    public static let preferenceKey = "keepAwake"
    @Published public var schedule: KeepAwakeSchedule { didSet { save(); apply() } }
    @Published public private(set) var awake = false
    @Published public private(set) var until: Date?
    private let preferences: UserDefaults
    private var assertions: [IOPMAssertionID] = []
    private var heldDisplay = false
    private var timer: Timer?

    public init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        schedule = preferences.data(forKey: Self.preferenceKey).flatMap { try? JSONDecoder().decode(KeepAwakeSchedule.self, from: $0) } ?? KeepAwakeSchedule()
        apply()
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.apply() } }
    }
    deinit { assertions.forEach { IOPMAssertionRelease($0) } }

    public func apply(now: Date = Date()) {
        let state = schedule.state(now: now)
        until = state.until
        if state.awake && (!awake || heldDisplay != schedule.display) { hold() }
        else if !state.awake && awake { release() }
    }
    private func hold() {
        release()
        var types = [kIOPMAssertionTypePreventUserIdleSystemSleep]
        if schedule.display { types.append(kIOPMAssertionTypePreventUserIdleDisplaySleep) }
        for type in types {
            var id = IOPMAssertionID(0)
            if IOPMAssertionCreateWithName(type as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "AFK keep awake" as CFString, &id) == kIOReturnSuccess {
                assertions.append(id)
            }
        }
        awake = !assertions.isEmpty; heldDisplay = schedule.display
    }
    private func release() {
        assertions.forEach { IOPMAssertionRelease($0) }
        assertions = []; awake = false; heldDisplay = false
    }
    public func stop() { timer?.invalidate(); release() }
    private func save() {
        if let data = try? JSONEncoder().encode(schedule) { preferences.set(data, forKey: Self.preferenceKey) }
    }
}
#endif
