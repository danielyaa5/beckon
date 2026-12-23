import Foundation
import FindMyRingKit

/// The app's one door to iCloud. Keeps a signed-in client in memory for a few
/// minutes, so a refresh followed by a ring (or a burst of rings) signs in
/// once; nothing is written to disk. A stale or rejected session gets one
/// fresh sign-in and a retry.
actor FindMyService {
    /// How long a signed-in client is reused after its last good answer. One
    /// missed check while Beckon is closed must not cost a new sign-in.
    private static let reuseFor: TimeInterval = 12 * 60

    private var client: FindMyRing?
    private var clientAppleID = ""
    private var signedInAt = Date.distantPast
    private var signingIn: Task<FindMyRing, Error>?
    /// Apple refused to start the last sign-in twice in a row.
    private var startRefused = false

    func devices(appleID: String, password: String) async throws -> [FoundDevice] {
        #if BECKON_QA
        return AvailabilityQA.devices
        #else
        let usedCachedSession = client != nil && clientAppleID == appleID
            && Date().timeIntervalSince(signedInAt) < Self.reuseFor
        let reused = try await signedIn(appleID: appleID, password: password, fresh: false)
        do {
            let list = try await reused.listDevices()
            // A dead session can come back as an empty list rather than an error.
            if !list.isEmpty || !usedCachedSession { return list }
        } catch let error as RingError where error.kind == .server {}
        let fresh = try await signedIn(appleID: appleID, password: password, fresh: true)
        return try await fresh.listDevices()
        #endif
    }

    func ring(deviceID: String, appleID: String, password: String) async throws {
        #if BECKON_QA
        AvailabilityQA.receipt()
        return
        #else
        let reused = try await signedIn(appleID: appleID, password: password, fresh: false)
        // Never retry an ambiguous sound request: it could already be queued.
        try await reused.playSound(deviceID: deviceID)
        #endif
    }

    func availability(appleID: String, password: String) async throws -> AvailabilitySnapshot {
        try await status(appleID: appleID, password: password, known: []).snapshot
    }

    /// `known`: the saved list's device IDs, to spot a reply that is cut short.
    func status(appleID: String, password: String, known: Set<String>) async throws -> StatusReply {
        #if BECKON_QA
        return try AvailabilityQA.reply()
        #else
        let client = try await signedIn(appleID: appleID, password: password, fresh: false)
        let mac = (model: ThisMac.model, name: ThisMac.name)
        let reply: StatusReply
        do { reply = try await client.status(macModel: mac.model, macName: mac.name, known: known) }
        catch let error as RingError where error.kind == .sessionExpired {
            let renewed = try await signedIn(appleID: appleID, password: password, fresh: true)
            reply = try await renewed.status(macModel: mac.model, macName: mac.name, known: known)
        }
        // Reuse an actively working session rather than password-signing-in
        // every ten minutes just because background monitoring is enabled.
        signedInAt = .now
        return reply
        #endif
    }

    func forget() {
        client = nil
        signedInAt = .distantPast
    }

    private func signedIn(appleID: String, password: String, fresh: Bool) async throws -> FindMyRing {
        if !fresh, let client, clientAppleID == appleID,
           Date().timeIntervalSince(signedInAt) < Self.reuseFor {
            return client
        }
        if let signingIn { return try await signingIn.value }
        let task = Task { () throws -> FindMyRing in
            let c = FindMyRing(appleID: appleID)
            do {
                try await c.signIn(password: password, resendStart: !startRefused)
                startRefused = false
            } catch {
                if await c.startRefused { startRefused = true }
                throw error
            }
            return c
        }
        signingIn = task
        defer { signingIn = nil }
        let c = try await task.value
        client = c
        clientAppleID = appleID
        signedInAt = Date()
        return c
    }
}
