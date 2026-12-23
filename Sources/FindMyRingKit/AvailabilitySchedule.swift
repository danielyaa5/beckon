import Foundation

/// When to ask Apple for device status next: every five seconds while Beckon
/// can be seen, every five minutes while it can't.
public struct AvailabilitySchedule: Sendable {
    public static let open: TimeInterval = 5
    public static let closed: TimeInterval = 5 * 60
    /// The wait after a first error. It doubles from there, up to `closed`.
    public static let firstErrorWait: TimeInterval = 15
    /// A surprise in a reply needs five matching replies. Without these quick
    /// checks that would take 25 minutes while Beckon is closed.
    public static let followUps = 4

    public private(set) var failures = 0
    private var lastCheck: Date?
    /// A check asked for ahead of the normal one.
    private var due: Date?
    private var followedUp = 0
    private var followsUp = false

    public init() {}

    /// Seconds until the next check, 0 when it is due.
    public func wait(open: Bool, at now: Date) -> TimeInterval {
        guard let lastCheck else { return 0 }
        let normal = open || followsUp ? Self.open : Self.closed
        let errors = failures == 0 ? 0 : min(Self.closed, Self.firstErrorWait * pow(2, Double(failures - 1)))
        let longest = max(normal, errors)
        let next = min(lastCheck.addingTimeInterval(longest), due ?? .distantFuture)
        // Never longer than planned, even if the clock was set back.
        return min(longest, max(0, next.timeIntervalSince(now)))
    }

    /// `unsettled`: the reply held something that must repeat before it counts.
    public mutating func checked(ok: Bool, unsettled: Bool = false, at date: Date) {
        lastCheck = date
        due = nil
        failures = ok ? 0 : min(failures + 1, 10)
        followsUp = ok && unsettled && followedUp < Self.followUps
        followedUp = !ok || !unsettled ? 0 : min(followedUp + 1, Self.followUps)
    }

    /// Checks at once and forgets earlier errors: Apple just accepted a sign-in
    /// or a request.
    public mutating func askNow(at now: Date) {
        failures = 0
        due = now
    }

    /// Checks at once because Beckon was opened, the Mac woke or the network
    /// came back. After an error Apple still gets its first wait, so opening
    /// Beckon again and again can't turn into a row of sign-ins.
    public mutating func nudge(at now: Date) {
        let earliest = failures == 0 ? now : max(now, (lastCheck ?? now).addingTimeInterval(Self.firstErrorWait))
        due = min(due ?? .distantFuture, earliest)
    }

    /// While closed, one failed check keeps the last reading, which still
    /// expires. Otherwise a single hiccup would block the widget's Ring for
    /// five minutes.
    public func keepsReadingIfCheckFails(open: Bool) -> Bool { !open && failures == 0 }
}
