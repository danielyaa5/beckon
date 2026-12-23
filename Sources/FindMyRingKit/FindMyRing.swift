import Foundation
import os
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A standalone, pure-Swift port of the password-only ("pause 2FA") Find My
/// sign-in that pyicloud performs, plus the two Find My calls this app needs:
/// list devices and play a sound.
///
/// The whole thing lives inside one `URLSession` with an **ephemeral** (memory
/// only) cookie store, so no session or cookie ever touches disk. A signed-in
/// client lasts only as long as the object; nothing is persisted but the
/// password (which the app keeps in the Keychain, not here).
///
/// An actor, so one signed-in client can be shared by several tasks: its
/// session state only changes on the actor.
public actor FindMyRing {

    // MARK: Constants (match pyicloud exactly)

    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) " +
        "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3.1 Safari/605.1.15"
    static let oauthKey = "d39ba9916b7251055b22c7f910e2ea796ee65e98b2ddecea8f5dde8d9d1a815d"
    static let idmsa = "https://idmsa.apple.com"
    static let authEndpoint = idmsa + "/appleauth/auth"
    static let home = "https://www.icloud.com"
    static let setupEndpoint = "https://setup.icloud.com/setup/ws/1"
    static let clientBuildNumber = "2534Project66"
    static let clientMasteringNumber = "2534B22"

    static let fdClientInfo: String = {
        let dict: [String: String] = [
            "U": userAgent, "L": "en-US", "Z": "GMT+00:00", "V": "1.1", "F": "",
        ]
        let data = try! JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }()

    /// Response headers pyicloud copies into its session state.
    static let headerMap: [String: String] = [
        "X-Apple-ID-Account-Country": "account_country",
        "X-Apple-ID-Session-Id": "session_id",
        "X-Apple-Auth-Attributes": "auth_attributes",
        "X-Apple-Session-Token": "session_token",
        "X-Apple-TwoSV-Trust-Token": "trust_token",
        "X-Apple-TwoSV-Trust-Eligible": "trust_eligible",
        "X-Apple-OAuth-Grant-Code": "grant_code",
        "scnt": "scnt",
    ]

    // MARK: State

    private let appleID: String
    private let session: URLSession
    private let clientID = UUID().uuidString.lowercased()
    private var state: [String: String] = [:]

    private var findmeBase: String?
    private var queryParams: [URLQueryItem] = []
    private var loggedStatusCodes: Set<String> = []
    private var loggedListing: ThisMacListing?
    private var loggedTiming = false
    private static let log = Logger(subsystem: "com.danielyakobian.findmy-ring", category: "availability")
    private static let signInLog = Logger(subsystem: "com.danielyakobian.findmy-ring", category: "sign-in")
    /// Apple's code when it won't start a sign-in, before any password is sent.
    private static let startRefusedCode = "-900007"
    /// Whether Apple still refused to start the last sign-in in the end.
    public private(set) var startRefused = false

    public init(appleID: String) {
        self.init(appleID: appleID, configuration: .ephemeral)
    }

    /// Tests pass a configuration that answers in Apple's place.
    init(appleID: String, configuration cfg: URLSessionConfiguration) {
        self.appleID = appleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        cfg.httpCookieAcceptPolicy = .always
        cfg.httpShouldSetCookies = true
        cfg.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: cfg)
    }

    // MARK: Public API

    /// Sign in with the password alone. Throws RingError on failure.
    ///
    /// Apple sometimes refuses the first `signin/init` and accepts one sent
    /// right after with a new key; icloud.com and icloudpd send it again too.
    /// So this does, once. No password has been sent by then. `resendStart` is
    /// false when that already failed, so a lasting refusal isn't sent twice
    /// each time.
    public func signIn(password: String, resendStart: Bool = true) async throws {
        startRefused = false
        try await authorizeSignin()
        var srp = SRPClient(username: appleID)
        var answer = try await signinInit(srp: srp)
        if answer == nil, resendStart {
            srp = SRPClient(username: appleID)
            answer = try await signinInit(srp: srp)
            if answer != nil { Self.signInLog.notice("Apple accepted signin/init the second time") }
        }
        guard let challenge = answer else {
            startRefused = true
            throw RingError(.server, "Apple didn't start the sign-in. Try again in a few minutes.")
        }
        try await signinComplete(srp: srp, password: password, challenge: challenge)
        try await accountLogin()
    }

    /// List the account's devices (initClient).
    public func listDevices() async throws -> [FoundDevice] {
        let json = try await fmipPOST("initClient", body: [
            "clientContext": [
                "appName": "iCloud Find (Web)",
                "appVersion": "2.0",
                "apiVersion": "3.0",
                "deviceListVersion": 1,
                "fmly": false,
                "timezone": "US/Pacific",
                "inactiveTime": 0,
            ],
        ])
        // A reply without a device list is an error, not "no devices":
        // treating it as empty would wipe the app's saved list.
        guard let content = json["content"] as? [[String: Any]] else {
            throw RingError(.server, "Apple's device list couldn't be read. Try again later.")
        }
        return content.map { Self.device($0, batteryAndLocation: true) }
    }

    static func device(_ d: [String: Any], batteryAndLocation: Bool) -> FoundDevice {
        let features = d["features"] as? [String: Any] ?? [:]
        let status = batteryAndLocation ? d["batteryStatus"] as? String : nil
        let level = batteryAndLocation ? (d["batteryLevel"] as? NSNumber)?.doubleValue : nil
        return FoundDevice(
            id: (d["id"] as? String) ?? "",
            name: (d["name"] as? String) ?? "",
            model: (d["deviceDisplayName"] as? String) ?? "",
            deviceClass: (d["deviceClass"] as? String) ?? "",
            isOnline: (d["deviceStatus"] as? String) == "200",
            canRing: (features["SND"] as? Bool) ?? false,
            // Apple sends 0 with "Unknown" when it has no reading.
            batteryLevel: level.flatMap { $0 > 0 || (status != nil && status != "Unknown") ? min($0, 1) : nil },
            batteryStatus: status,
            location: batteryAndLocation ? location(d["location"] as? [String: Any]) : nil,
            availability: DeviceAvailability(status: d["deviceStatus"] as? String)
        )
    }

    /// Refresh availability without requesting a location update. Discard all
    /// battery/location fields Apple may include in its response.
    public func availability() async throws -> AvailabilitySnapshot {
        try await status(macModel: "", macName: "", known: []).snapshot
    }

    /// Availability, plus whether the reply lists the Mac Beckon runs on.
    public func status(macModel: String, macName: String, known: Set<String>) async throws -> StatusReply {
        let json = try await fmipPOST("refreshClient", body: [
            "clientContext": ["fmly": false, "shouldLocate": false,
                              "selectedDevice": "all", "deviceListVersion": 1],
        ])
        guard let content = json["content"] as? [[String: Any]], !content.isEmpty else {
            throw RingError(.server, "Needs refresh. Apple didn't return device status.")
        }
        logTiming(json["serverContext"] as? [String: Any])
        logNewStatusCodes(content.map { $0["deviceStatus"] as? String ?? "none" })
        let devices = content.map { Self.device($0, batteryAndLocation: false) }.filter { !$0.id.isEmpty }
        let states = Dictionary(devices.map { ($0.id, $0.availability) }, uniquingKeysWith: { $1 })
        guard !states.isEmpty else { throw RingError(.server, "Needs refresh.") }
        let listing = ThisMacListing(devices: content, model: macModel, name: macName, known: known)
        logListing(listing, content)
        return StatusReply(snapshot: AvailabilitySnapshot(devices: states, checkedAt: .now, valid: true), thisMac: listing, devices: devices)
    }

    /// How long Apple says it keeps a session, and how often its own page
    /// checks. Once per sign-in.
    private func logTiming(_ context: [String: Any]?) {
        guard !loggedTiming, let context else { return }
        loggedTiming = true
        let numbers = ["sessionLifespan", "minCallbackIntervalInMS", "callbackIntervalInMS", "maxCallbackIntervalInMS"]
            .map { "\($0) \((context[$0] as? NSNumber)?.stringValue ?? "none")" }.joined(separator: ", ")
        Self.log.notice("Apple's timing in ms: \(numbers, privacy: .public)")
    }

    /// The answer and counts only, and only when the answer changes.
    private func logListing(_ listing: ThisMacListing, _ content: [[String: Any]]) {
        guard listing != loggedListing else { return }
        loggedListing = listing
        let withoutModel = content.count { ($0["rawDeviceModel"] as? String ?? "").isEmpty }
        let withoutDetails = content.count { ($0["name"] as? String ?? "").isEmpty || $0["features"] as? [String: Any] == nil }
        Self.log.notice("This Mac in Apple's list: \(String(describing: listing), privacy: .public) (\(content.count, privacy: .public) devices, \(withoutModel, privacy: .public) without a model, \(withoutDetails, privacy: .public) without a name or features)")
    }

    /// Logs Apple's raw codes with counts, only when one shows up for the first
    /// time in this session. No names or device IDs.
    private func logNewStatusCodes(_ codes: [String]) {
        guard !loggedStatusCodes.isSuperset(of: codes) else { return }
        loggedStatusCodes.formUnion(codes)
        let counts = Dictionary(codes.map { ($0, 1) }, uniquingKeysWith: +)
            .sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
        Self.log.notice("Apple status codes: \(counts, privacy: .public)")
    }

    static func location(_ l: [String: Any]?) -> FoundDevice.Location? {
        guard let l,
              let lat = (l["latitude"] as? NSNumber)?.doubleValue,
              let lon = (l["longitude"] as? NSNumber)?.doubleValue,
              lat != 0 || lon != 0
        else { return nil }
        let ms = (l["timeStamp"] as? NSNumber)?.doubleValue ?? 0
        return FoundDevice.Location(
            latitude: lat,
            longitude: lon,
            accuracy: (l["horizontalAccuracy"] as? NSNumber)?.doubleValue ?? 0,
            timestamp: ms > 0 ? Date(timeIntervalSince1970: ms / 1000) : Date()
        )
    }

    /// Play a sound on one device id.
    public func playSound(deviceID: String, subject: String = "Beckon") async throws {
        let response = try await fmipPOST("playSound", body: [
            "device": deviceID,
            "subject": subject,
            "clientContext": ["fmly": true],
        ])
        try SoundResponse.validate(response)
    }

    // MARK: Sign-in steps

    private func authorizeSignin() async throws {
        var comps = URLComponents(string: Self.authEndpoint + "/authorize/signin")!
        comps.queryItems = [
            .init(name: "frame_id", value: clientID),
            .init(name: "skVersion", value: "7"),
            .init(name: "iframeid", value: clientID),
            .init(name: "client_id", value: Self.oauthKey),
            .init(name: "response_type", value: "code"),
            .init(name: "redirect_uri", value: Self.home),
            .init(name: "response_mode", value: "web_message"),
            .init(name: "state", value: clientID),
            .init(name: "authVersion", value: "latest"),
        ]
        _ = try await send(method: "GET", url: comps.url!, headers: authHeaders(), body: nil)
    }

    private struct Challenge {
        let salt: Data
        let b: Data
        let c: String
        let iterations: Int
        let proto: SRPClient.PasswordProtocol
    }

    /// nil when Apple refuses to start, which a second try gets past.
    private func signinInit(srp: SRPClient) async throws -> Challenge? {
        let url = URL(string: Self.authEndpoint + "/signin/init")!
        let (data, http) = try await send(
            method: "POST",
            url: url,
            headers: authHeaders(),
            body: json([
                "a": srp.publicValueBase64,
                "accountName": appleID,
                "protocols": ["s2k", "s2k_fo"],
            ]),
            allowErrorStatus: true
        )
        if http.statusCode == 400, serviceErrorCodes(data).contains(Self.startRefusedCode) {
            logRefusal(url, http, data)
            return nil
        }
        try check(url, http, data)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let saltB64 = obj["salt"] as? String, let salt = Data(base64Encoded: saltB64),
              let bB64 = obj["b"] as? String, let b = Data(base64Encoded: bB64),
              let c = obj["c"] as? String
        else { throw RingError(.server, "Apple's sign-in response was not in the expected form.") }
        let iterations = (obj["iteration"] as? Int) ?? (obj["iteration"] as? NSNumber)?.intValue ?? 0
        // PBKDF2 traps on 0 rounds (and UInt32 on a negative count), which
        // would crash the app or the widget on a malformed answer.
        guard (1...10_000_000).contains(iterations) else {
            throw RingError(.server, "Apple's sign-in response was not in the expected form.")
        }
        let proto = SRPClient.PasswordProtocol(rawValue: (obj["protocol"] as? String) ?? "s2k") ?? .s2k
        return Challenge(salt: salt, b: b, c: c, iterations: iterations, proto: proto)
    }

    private func signinComplete(srp: SRPClient, password: String, challenge: Challenge) async throws {
        let proof = srp.proof(
            password: password,
            salt: challenge.salt,
            serverPublicB: challenge.b,
            protocol: challenge.proto,
            iterations: challenge.iterations
        )
        var comps = URLComponents(string: Self.authEndpoint + "/signin/complete")!
        comps.queryItems = [.init(name: "isRememberMeEnabled", value: "true")]
        // Apple answers this with 409 (2FA wanted) but still mints the session
        // token in a header when pause2FA is set, so don't treat non-2xx as
        // fatal here — check for the token afterwards.
        let (data, http) = try await send(
            method: "POST", url: comps.url!, headers: authHeaders(),
            body: json([
                "accountName": appleID,
                "c": challenge.c,
                "m1": proof.m1Base64,
                "m2": proof.m2Base64,
                "rememberMe": true,
                "trustTokens": [],
                "pause2FA": true,
            ]),
            allowErrorStatus: true
        )
        guard state["session_token"] == nil else { return }
        logRefusal(comps.url!, http, data)
        // Only a real rejection may count as a wrong password: the app forgets
        // a password Apple rejects, so an outage or rate limit mustn't look
        // like one.
        let code = http.statusCode
        if isAccountLocked(data) {
            throw RingError(.accountLocked, "Apple says this account is locked. Unlock it, then try again.")
        }
        let codes = serviceErrorCodes(data)
        if codes.contains("-20101") {
            throw RingError(.badCredentials, "Apple did not accept that Apple Account and password.")
        }
        if code == 401 {
            if let msg = serviceErrorMessage(data) {
                throw RingError(.server, msg)
            }
            throw RingError(.badCredentials, "Apple did not accept that Apple Account and password.")
        }
        switch code {
        case 409:
            throw RingError(.twoFactorWanted, "Apple wants a verification code for this account, so password-only sign-in isn't available.")
        case 412:
            throw RingError(.server, "Apple wants you to review your Apple Account first. Sign in at account.apple.com, then try again.")
        case 429:
            throw RingError(.server, "Apple is limiting sign-ins right now. Try again in a few minutes.")
        case 500...599:
            throw RingError(.server, "Apple's sign-in service had a problem (HTTP \(code)). Try again later.")
        default:
            throw RingError(.server, "Apple's sign-in answered HTTP \(code) without signing in.")
        }
    }

    private func accountLogin() async throws {
        let (data, _) = try await send(
            method: "POST",
            url: URL(string: Self.setupEndpoint + "/accountLogin")!,
            headers: setupHeaders(),
            body: json([
                "dsWebAuthToken": state["session_token"] ?? "",
                "accountCountryCode": state["account_country"] ?? "",
                "extended_login": true,
                "trustToken": state["trust_token"] ?? "",
            ])
        )
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { throw RingError(.server, "Apple's account-login response could not be read.") }

        let webservices = obj["webservices"] as? [String: Any]
        let findme = webservices?["findme"] as? [String: Any]
        guard var base = findme?["url"] as? String else {
            throw RingError(.twoFactorWanted,
                "Apple did not grant password-only Find My for this account.")
        }
        if base.hasSuffix("/") { base.removeLast() }
        findmeBase = base

        let dsid = ((obj["dsInfo"] as? [String: Any])?["dsid"] as? String)
            ?? ((obj["dsInfo"] as? [String: Any])?["dsid"] as? NSNumber)?.stringValue
        queryParams = [
            .init(name: "clientBuildNumber", value: Self.clientBuildNumber),
            .init(name: "clientMasteringNumber", value: Self.clientMasteringNumber),
            .init(name: "clientId", value: clientID),
        ]
        if let dsid { queryParams.append(.init(name: "dsid", value: dsid)) }
    }

    // MARK: Find My POST

    private func fmipPOST(_ endpoint: String, body: [String: Any]) async throws -> [String: Any] {
        guard let base = findmeBase else { throw RingError(.server, "Not signed in.") }
        var comps = URLComponents(string: base + "/fmipservice/client/web/" + endpoint)!
        comps.queryItems = queryParams
        let (data, _) = try await send(method: "POST", url: comps.url!, headers: setupHeaders(), body: json(body))
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    // MARK: HTTP

    private func authHeaders() -> [String: String] {
        var h: [String: String] = [
            "Accept": "application/json, text/javascript",
            "Content-Type": "application/json",
            "User-Agent": Self.userAgent,
            "Origin": Self.home,
            "Referer": Self.idmsa,
            "X-Apple-OAuth-Client-Id": Self.oauthKey,
            "X-Apple-OAuth-Client-Type": "firstPartyAuth",
            "X-Apple-OAuth-Redirect-URI": Self.home,
            "X-Apple-OAuth-Require-Grant-Code": "true",
            "X-Apple-OAuth-Response-Mode": "web_message",
            "X-Apple-OAuth-Response-Type": "code",
            "X-Apple-OAuth-State": clientID,
            "X-Apple-Widget-Key": Self.oauthKey,
            "X-Apple-Frame-Id": clientID,
            "X-Apple-FD-Client-Info": Self.fdClientInfo,
        ]
        if let v = state["scnt"] { h["scnt"] = v }
        if let v = state["session_id"] { h["X-Apple-ID-Session-Id"] = v }
        if let v = state["auth_attributes"] { h["X-Apple-Auth-Attributes"] = v }
        return h
    }

    private func setupHeaders() -> [String: String] {
        [
            "Accept": "application/json",
            "Content-Type": "application/json",
            "User-Agent": Self.userAgent,
            "Origin": Self.home,
            "Referer": Self.home + "/",
        ]
    }

    private func json(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
    }

    private func isAccountLocked(_ data: Data) -> Bool {
        serviceErrorCodes(data).contains("-20209")
    }

    private func serviceErrorCodes(_ data: Data) -> [String] {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let errors = obj["serviceErrors"] as? [[String: Any]] else { return [] }
        return errors.map { "\($0["code"] ?? "")" }
    }

    private func serviceErrorMessage(_ data: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let errors = obj["serviceErrors"] as? [[String: Any]],
              let msg = errors.first?["message"] as? String,
              !msg.isEmpty else { return nil }
        return msg
    }

    @discardableResult
    private func send(
        method: String, url: URL, headers: [String: String], body: Data?,
        allowErrorStatus: Bool = false
    ) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body

        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: req)
        } catch {
            if url.path.hasSuffix("/playSound") {
                throw RingError(.uncertain, "Couldn't confirm. The request may have gone through.")
            }
            throw RingError(.network, "Could not reach Apple: \(error.localizedDescription)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw RingError(.server, "Apple returned a response that could not be read.")
        }
        for (header, key) in Self.headerMap {
            if let v = http.value(forHTTPHeaderField: header) { state[key] = v }
        }
        if !allowErrorStatus { try check(url, http, data) }
        return (data, http)
    }

    /// Throws unless Apple answered with success.
    private func check(_ url: URL, _ http: HTTPURLResponse, _ data: Data) throws {
        guard !(200...299).contains(http.statusCode) else { return }
        logRefusal(url, http, data)
        if [401, 403].contains(http.statusCode) {
            throw RingError(.sessionExpired, "Session expired. Sign in again.")
        }
        if isAccountLocked(data) {
            throw RingError(.accountLocked, "Apple says this account is locked.")
        }
        throw RingError(.server, "Apple returned HTTP \(http.statusCode).")
    }

    private func logRefusal(_ url: URL, _ http: HTTPURLResponse, _ data: Data) {
        let summary = Self.refusalSummary(url, status: http.statusCode, codes: serviceErrorCodes(data), message: serviceErrorMessage(data))
        Self.signInLog.error("\(summary, privacy: .public)")
    }

    /// The step, the status and Apple's own reason: never the account, a
    /// password, a key or a session value.
    static func refusalSummary(_ url: URL, status: Int, codes: [String], message: String?) -> String {
        let step = url.pathComponents.suffix(2).joined(separator: "/")
        let codes = codes.isEmpty ? "none" : codes.map { String($0.prefix(20)) }.joined(separator: ", ")
        let message = message.map { $0.contains("@") ? "(hidden)" : String($0.prefix(200)) } ?? "none"
        return "Apple refused \(step): HTTP \(status), code \(codes), message: \(message)"
    }
}
