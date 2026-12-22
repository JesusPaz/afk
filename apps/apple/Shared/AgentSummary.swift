import Foundation
import AFKCore

extension ScheduledAgent {
    /// One line for agent lists on the Mac and the iPhone: group, schedule and how the last run went.
    func summary(group: SessionGroup?, open: Bool = false) -> String {
        let time = String(format: "%02d:%02d", self.time / 60, self.time % 60)
        let days = weekdays == Self.everyDay ? L10n.text("Todos los días")
            : weekdays == Self.weekdaysOnly ? L10n.text("Lunes a viernes")
            : weekdays.sorted().map { Calendar.current.shortWeekdaySymbols[$0 - 1] }.joined(separator: " ")
        var parts = [group?.name ?? L10n.text("Sin grupo"), days + " · " + time]
        if !enabled { parts.append(L10n.text("Pausado")) }
        if open { parts.append(L10n.text("Abierto")) }
        else if let result = lastResult, let last = lastRun {
            let when = last.formatted(date: .abbreviated, time: .shortened)
            switch result {
            case .started: parts.append(L10n.format("Corrió %@", when))
            case .nothingToDo: parts.append(L10n.format("Nada que hacer %@", when))
            case .stillRunning: parts.append(L10n.format("Saltado %@: el anterior seguía trabajando", when))
            case .failed: parts.append(L10n.format("No pudo abrirse %@", when))
            }
        }
        return parts.joined(separator: " · ")
    }
}
