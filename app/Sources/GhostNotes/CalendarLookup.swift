import EventKit
import Foundation

/// The calendar event a recording belongs to: its title becomes the default meeting name and its
/// attendees go into the note. Read-only; nothing here works until calendar access is granted.
struct CalendarMatch: Equatable, Codable {
    let title: String
    let attendees: [String]
}

enum CalendarLookup {
    private static let store = EKEventStore()

    struct Candidate {
        let title: String
        let start: Date
        let end: Date
        let declined: Bool
        /// The user is on the invite (or organised it); events in shared calendars often are not theirs.
        var attending = true
    }

    /// Asks once, at launch rather than mid-meeting.
    static func requestAccessIfNeeded() {
        guard EKEventStore.authorizationStatus(for: .event) == .notDetermined else { return }
        store.requestFullAccessToEvents { granted, error in
            Log.info("calendar access \(granted ? "granted" : "not granted")\(error.map { ": \($0.localizedDescription)" } ?? "")")
        }
    }

    static func event(at date: Date) -> CalendarMatch? {
        guard EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return nil }
        let predicate = store.predicateForEvents(withStart: date.addingTimeInterval(-6 * 3600),
                                                 end: date.addingTimeInterval(3600), calendars: nil)
        let events = store.events(matching: predicate).filter { !$0.isAllDay }
        let candidates = events.map { e in
            let me = e.attendees?.first(where: \.isCurrentUser)
            return Candidate(title: e.title ?? "", start: e.startDate, end: e.endDate,
                             declined: me?.participantStatus == .declined,
                             attending: me != nil || e.organizer?.isCurrentUser == true || (e.attendees ?? []).isEmpty)
        }
        guard let i = pick(candidates, at: date) else { return nil }
        let e = events[i]
        let names = (e.attendees ?? [])
            .filter { !$0.isCurrentUser && $0.participantType == .person && $0.participantStatus != .declined }
            .map { displayName($0.name, address: $0.url.absoluteString) }
        return CalendarMatch(title: e.title ?? "", attendees: Array(NSOrderedSet(array: names)) as? [String] ?? names)
    }

    /// The event a recording started at `date` belongs to, among those not declined and in progress
    /// or starting within 10 minutes. Ranked: events the user attends first, then ones already in
    /// progress (a recording at 9:52 belongs to the 9:00 meeting, not the 10:00 one), then the one that
    /// started last (a meeting inside a long focus block).
    static func pick(_ events: [Candidate], at date: Date) -> Int? {
        let open = events.indices.filter { i in
            let e = events[i]
            return !e.declined && !e.title.isEmpty && e.start.addingTimeInterval(-600) <= date && date < e.end
        }
        func rank(_ i: Int) -> (Int, Int, Date) {
            let e = events[i]
            return (e.attending ? 1 : 0, e.start <= date ? 1 : 0, e.start)
        }
        return open.max { rank($0) < rank($1) }
    }

    /// A readable name for an attendee: their display name, else one built from the email address
    /// ("maya.patel@example.com" → "Maya Patel").
    static func displayName(_ name: String?, address: String) -> String {
        let raw = (name?.isEmpty == false ? name! : address).replacingOccurrences(of: "mailto:", with: "")
        guard raw.contains("@") else { return raw }
        let local = raw.split(separator: "@").first.map(String.init) ?? raw
        return local.split(whereSeparator: { ".-_".contains($0) })
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
            .joined(separator: " ")
    }
}
