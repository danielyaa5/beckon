import XCTest
@testable import FindMyRingKit

/// Signs in against made-up answers in Apple's place. Nothing leaves the Mac.
final class SignInTests: XCTestCase {
    private let refusal = Answer(400, #"{"iteration":0,"serviceErrors":[{"code":"-900007","suppressDismissal":false}]}"#, ["scnt": "from-refusal"])
    private let challenge = Answer(200, """
        {"iteration":1000,"salt":"\(Data(repeating: 1, count: 16).base64EncodedString())","protocol":"s2k",\
        "b":"\(Data(repeating: 2, count: 256).base64EncodedString())","c":"c"}
        """)
    private let accepted = Answer(409, "{}", ["X-Apple-Session-Token": "made-up"])

    private func client(start: [Answer], complete: Answer? = nil) -> FindMyRing {
        FakeApple.reset([
            "authorize/signin": [Answer(200, "", ["scnt": "first"])],
            "signin/init": start,
            "signin/complete": [complete ?? accepted],
            "1/accountLogin": [Answer(200, #"{"webservices":{"findme":{"url":"https://findme.example.com"}},"dsInfo":{"dsid":"1"}}"#)],
        ])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeApple.self]
        return FindMyRing(appleID: "alex@example.com", configuration: configuration)
    }

    private func failure(_ client: FindMyRing, resendStart: Bool = true) async -> RingError? {
        do { try await client.signIn(password: "made-up", resendStart: resendStart); return nil } catch { return error as? RingError }
    }

    func testARefusedStartIsSentOnceMoreWithANewKey() async throws {
        let client = client(start: [refusal, challenge])
        try await client.signIn(password: "made-up")
        let starts = FakeApple.requests("signin/init")
        XCTAssertEqual(starts.count, 2)
        XCTAssertNotEqual(starts[0].json["a"] as? String, starts[1].json["a"] as? String)
        XCTAssertEqual(starts.map(\.scnt), ["first", "from-refusal"])
        XCTAssertEqual(FakeApple.requests("signin/complete").count, 1, "the password is checked once")
        let refused = await client.startRefused
        XCTAssertFalse(refused)
    }

    func testAGoodStartIsSentOnce() async throws {
        try await client(start: [challenge]).signIn(password: "made-up")
        XCTAssertEqual(FakeApple.requests("signin/init").count, 1)
    }

    func testStopsAfterTheSecondRefusal() async {
        let client = client(start: [refusal, refusal, challenge])
        let error = await failure(client)
        XCTAssertEqual(error?.kind, .server, "never a wrong password")
        XCTAssertEqual(FakeApple.requests("signin/init").count, 2)
        XCTAssertTrue(FakeApple.requests("signin/complete").isEmpty)
        let refused = await client.startRefused
        XCTAssertTrue(refused)
    }

    func testALastingRefusalIsSentOnceEachTime() async {
        let error = await failure(client(start: [refusal, challenge]), resendStart: false)
        XCTAssertEqual(error?.kind, .server)
        XCTAssertEqual(FakeApple.requests("signin/init").count, 1)
    }

    func testOtherRefusalsAreNotSentAgain() async {
        let answers = [Answer(400, #"{"serviceErrors":[{"code":"-1"}]}"#), Answer(400, ""), Answer(429, "{}"), Answer(503, "")]
        for answer in answers {
            let error = await failure(client(start: [answer, challenge]))
            XCTAssertEqual(error?.kind, .server)
            XCTAssertEqual(FakeApple.requests("signin/init").count, 1, "HTTP \(answer.status)")
        }
        let locked = await failure(client(start: [Answer(400, #"{"serviceErrors":[{"code":"-20209"}]}"#), challenge]))
        XCTAssertEqual(locked?.kind, .accountLocked)
        XCTAssertEqual(FakeApple.requests("signin/init").count, 1)
    }

    func testAWrongPasswordIsTriedOnce() async {
        let wrong = Answer(401, #"{"serviceErrors":[{"code":"-20101","message":"Wrong."}]}"#)
        let error = await failure(client(start: [refusal, challenge], complete: wrong))
        XCTAssertEqual(error?.kind, .badCredentials)
        XCTAssertEqual(FakeApple.requests("signin/complete").count, 1)
    }

    func testTheLogKeepsPrivateDetailsOut() {
        let url = URL(string: "https://example.com/appleauth/auth/signin/init?token=secret")!
        XCTAssertEqual(FindMyRing.refusalSummary(url, status: 400, codes: ["-900007"], message: "Try again."),
                       "Apple refused signin/init: HTTP 400, code -900007, message: Try again.")
        XCTAssertEqual(FindMyRing.refusalSummary(url, status: 503, codes: [], message: "No alex@example.com here"),
                       "Apple refused signin/init: HTTP 503, code none, message: (hidden)")
    }
}

struct Answer: Sendable {
    let status: Int, body: String, headers: [String: String]
    init(_ status: Int, _ body: String, _ headers: [String: String] = [:]) {
        self.status = status; self.body = body; self.headers = headers
    }
}

/// Answers each step from a list, in order, and keeps what was sent.
final class FakeApple: URLProtocol, @unchecked Sendable {
    struct Sent { let step: String, scnt: String?, json: [String: Any] }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var answers: [String: [Answer]] = [:]
    nonisolated(unsafe) private static var sent: [Sent] = []

    static func reset(_ next: [String: [Answer]]) { lock.withLock { answers = next; sent = [] } }
    static func requests(_ step: String) -> [Sent] { lock.withLock { sent.filter { $0.step == step } } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let step = request.url!.pathComponents.suffix(2).joined(separator: "/")
        let json = request.httpBodyStream.flatMap(Self.read).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let answer = Self.lock.withLock {
            Self.sent.append(Sent(step: step, scnt: request.value(forHTTPHeaderField: "scnt"), json: json ?? [:]))
            return Self.answers[step]?.isEmpty == false ? Self.answers[step]!.removeFirst() : Answer(404, "")
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: nil, headerFields: answer.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func read(_ stream: InputStream) -> Data? {
        stream.open(); defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { data.append(buffer, count: n) }
        return data
    }
}
