import Foundation

/// Finds devices in Apple's status replies that the saved list doesn't have.
/// It only ever adds: a cut-short reply must never empty the list.
public struct NewDeviceWatch: Sendable {
    /// How often a reply that lacks a saved device must repeat before its new
    /// devices count. One may be cut short; the same one again and again means
    /// the saved device left the account.
    public static let confirmations = 5

    private var lastIDs: Set<String> = []
    private var streak = 0
    /// Whether more replies are needed before a new device counts.
    public private(set) var isUnsettled = false

    public init() {}

    /// The devices to add to a list that holds the `saved` IDs.
    public mutating func update(_ reply: StatusReply, saved: Set<String>) -> [FoundDevice] {
        let ids = Set(reply.snapshot.devices.keys)
        streak = ids == lastIDs ? streak + 1 : 1
        lastIDs = ids
        var seen = saved
        let new = reply.devices.filter { $0.canRing && !$0.name.isEmpty && seen.insert($0.id).inserted }
        let counts = ids.isSuperset(of: saved) || streak >= Self.confirmations
        isUnsettled = !counts && !new.isEmpty
        return counts ? new : []
    }
}
