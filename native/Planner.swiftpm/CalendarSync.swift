import EventKit
import UIKit

/// One calendar on the iPad (iCloud, Google, Outlook … whatever is set up in Settings ▸ Calendar).
struct CalendarInfo: Identifiable, Equatable {
    let id: String          // EKCalendar.calendarIdentifier
    let title: String
    let account: String
    let color: String       // "#rrggbb"
    let writable: Bool

    /// The planner category id used to color/name this calendar's events.
    var catID: String { CalendarInfo.catPrefix + id }
    static let catPrefix = "cal:"
}

struct CalendarProblem: Error {
    let message: String
}

/// Talks to the iPad's calendar database through EventKit. Reading, adding, changing and deleting
/// all go straight to the real calendar, so the Calendar app, iCloud and your phone stay in step.
final class CalendarStore {
    let store = EKEventStore()
    /// Called (on the main queue) when anything in the calendar database changed, e.g. an edit from your phone.
    var onChange: (() -> Void)?

    /// Planner occurrence id ("ek:<id>#yyyy-MM-dd") -> the real event, from the last fetch.
    private var cache: [String: EKEvent] = [:]
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            self?.onChange?()
        }
    }

    deinit {
        if let o = observer { NotificationCenter.default.removeObserver(o) }
    }

    // MARK: permission

    var isAuthorized: Bool {
        let s = EKEventStore.authorizationStatus(for: .event)
        if #available(iOS 17.0, *) { return s == .fullAccess }
        return s == .authorized
    }

    var isDenied: Bool {
        let s = EKEventStore.authorizationStatus(for: .event)
        if #available(iOS 17.0, *) { return s == .denied || s == .restricted || s == .writeOnly }
        return s == .denied || s == .restricted
    }

    func requestAccess(_ done: @escaping (Bool) -> Void) {
        let finish: (Bool, Error?) -> Void = { ok, _ in DispatchQueue.main.async { done(ok) } }
        if #available(iOS 17.0, *) {
            store.requestFullAccessToEvents(completion: finish)
        } else {
            store.requestAccess(to: .event, completion: finish)
        }
    }

    // MARK: reading

    func calendars() -> [CalendarInfo] {
        store.calendars(for: .event)
            .map { c in
                CalendarInfo(id: c.calendarIdentifier,
                             title: c.title,
                             account: c.source?.title ?? "",
                             color: UIColor(cgColor: c.cgColor).hexString,
                             writable: c.allowsContentModifications)
            }
            .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }

    /// Every occurrence (repeats already expanded by the calendar) from...to, as planner events.
    func events(from: Date, to: Date, hidden: Set<String>) -> [PlannerEvent] {
        let cals = store.calendars(for: .event).filter { !hidden.contains($0.calendarIdentifier) }
        cache = [:]
        guard !cals.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: cals)
        var out: [PlannerEvent] = []
        for ev in store.events(matching: predicate) {
            guard let e = convert(ev) else { continue }
            cache[e.id] = ev
            out.append(e)
        }
        return out
    }

    private func convert(_ ev: EKEvent) -> PlannerEvent? {
        guard let s = ev.startDate, let e = ev.endDate, let ident = ev.eventIdentifier,
              let calID = ev.calendar?.calendarIdentifier else { return nil }
        let cal = Week.calendar
        let first = cal.startOfDay(for: s)
        let lastInstant = e > s ? e.addingTimeInterval(-1) : s       // an end of exactly midnight belongs to the day before
        let last = cal.startOfDay(for: lastInstant)
        let days = min(max(Week.days(from: first, to: last) + 1, 1), 60)

        var p = PlannerEvent(id: "ek:\(ident)#\(Week.key(first))",
                             date: Week.key(first),
                             days: days,
                             line: 0,
                             lines: 1,
                             cat: CalendarInfo.catPrefix + calID,
                             title: ev.title ?? "")
        if !ev.isAllDay {
            p.startMin = max(0, Int(s.timeIntervalSince(first) / 60))
            p.endMin = max(0, Int(e.timeIntervalSince(last) / 60))
            p.hrs = max(0, e.timeIntervalSince(s) / 3600)
        }
        let r = repeatInfo(ev)
        p.ekID = ident
        p.ekCal = calID
        p.ekRepeat = r.rule
        p.ekUntil = r.until
        return p
    }

    /// The repeat of an event in the planner's simple vocabulary ("custom" = something only Calendar can edit).
    private func repeatInfo(_ ev: EKEvent) -> (rule: String, until: String?) {
        guard let r = ev.recurrenceRules?.first else { return ("none", nil) }
        var until: String? = nil
        if let end = r.recurrenceEnd {
            if end.occurrenceCount > 0 { return ("custom", nil) }
            if let d = end.endDate { until = Week.key(d) }
        }
        if ev.recurrenceRules?.count ?? 0 > 1 { return ("custom", until) }
        if r.monthsOfTheYear != nil || r.weeksOfTheYear != nil || r.daysOfTheYear != nil || r.setPositions != nil {
            return ("custom", until)
        }
        let iv = r.interval
        switch r.frequency {
        case .daily:
            if iv == 1 && r.daysOfTheWeek == nil && r.daysOfTheMonth == nil { return ("daily", until) }
        case .weekly:
            if (r.daysOfTheWeek?.count ?? 0) <= 1 && r.daysOfTheMonth == nil {
                if iv == 1 { return ("weekly", until) }
                if iv == 2 { return ("biweekly", until) }
            }
        case .monthly:
            if iv == 1 && (r.daysOfTheMonth?.count ?? 0) <= 1 && r.daysOfTheWeek == nil { return ("monthly", until) }
        case .yearly:
            if iv == 1 && r.daysOfTheWeek == nil && r.daysOfTheMonth == nil { return ("yearly", until) }
        @unknown default:
            break
        }
        return ("custom", until)
    }

    // MARK: writing

    /// Creates the event (isNew) or changes the occurrence `e.id` stands for, in calendar `calendarID`.
    func save(_ e: PlannerEvent, calendarID: String, isNew: Bool) throws {
        guard let target = store.calendar(withIdentifier: calendarID) else {
            throw CalendarProblem(message: "That calendar isn't available any more.")
        }
        guard target.allowsContentModifications else {
            throw CalendarProblem(message: "“\(target.title)” is read-only, so events can't be saved to it.")
        }
        let ev: EKEvent
        var originalRepeat = "none"
        var originalUntil: String? = nil
        if isNew {
            ev = EKEvent(eventStore: store)
        } else if let found = cache[e.id] {
            ev = found
            let r = repeatInfo(found)
            originalRepeat = r.rule
            originalUntil = r.until
        } else {
            throw CalendarProblem(message: "That event changed in Calendar. Close this card and open it again.")
        }

        ev.calendar = target
        ev.title = e.title.isEmpty ? "New event" : e.title

        let cal = Week.calendar
        let firstDay = e.start
        let lastDay = e.end
        if let sm = e.startMin {
            let start = cal.date(byAdding: .minute, value: sm, to: firstDay) ?? firstDay
            var end = cal.date(byAdding: .minute, value: e.endMin ?? (sm + 60), to: lastDay) ?? start.addingTimeInterval(3600)
            if end <= start { end = start.addingTimeInterval(3600) }
            ev.isAllDay = false
            ev.startDate = start
            ev.endDate = end
        } else {
            ev.isAllDay = true
            ev.startDate = firstDay
            ev.endDate = cal.date(byAdding: DateComponents(day: 1, second: -1), to: lastDay) ?? lastDay
        }

        var span: EKSpan = .thisEvent
        let wantRepeat = e.ekRepeat ?? "none"
        if wantRepeat != "custom" && (isNew || wantRepeat != originalRepeat || e.ekUntil != originalUntil) {
            for r in ev.recurrenceRules ?? [] { ev.removeRecurrenceRule(r) }
            if let rule = makeRule(wantRepeat, until: e.ekUntil) { ev.addRecurrenceRule(rule) }
            if !isNew { span = .futureEvents }
        }

        do {
            try store.save(ev, span: span, commit: true)
        } catch {
            throw CalendarProblem(message: "Calendar wouldn't save that: \(error.localizedDescription)")
        }
    }

    func delete(_ id: String, andFuture: Bool) throws {
        guard let ev = cache[id] else {
            throw CalendarProblem(message: "That event changed in Calendar. Close this card and open it again.")
        }
        do {
            try store.remove(ev, span: andFuture ? .futureEvents : .thisEvent, commit: true)
        } catch {
            throw CalendarProblem(message: "Calendar wouldn't delete that: \(error.localizedDescription)")
        }
    }

    private func makeRule(_ rule: String, until: String?) -> EKRecurrenceRule? {
        let freq: EKRecurrenceFrequency
        var interval = 1
        switch rule {
        case "daily": freq = .daily
        case "weekly": freq = .weekly
        case "biweekly": freq = .weekly; interval = 2
        case "monthly": freq = .monthly
        case "yearly": freq = .yearly
        default: return nil
        }
        var end: EKRecurrenceEnd? = nil
        if let u = until, let d = Week.date(fromKey: u) {
            let endOfDay = Week.calendar.date(byAdding: DateComponents(day: 1, second: -1), to: d) ?? d
            end = EKRecurrenceEnd(end: endOfDay)
        }
        return EKRecurrenceRule(recurrenceWith: freq, interval: interval, end: end)
    }
}
