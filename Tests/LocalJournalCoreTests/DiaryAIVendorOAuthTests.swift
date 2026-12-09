import Foundation
import Security
@testable import LocalJournalCore
import XCTest

/// The vendor sign-in flows against a fake vendor: no network, no Keychain.
final class DiaryAIVendorOAuthTests: XCTestCase {
    private let browser = DiaryAIVendorSignIn.Configuration(
        clientID: "daypost-id", redirectURI: "daypost://signed-in",
        authorizationURL: URL(string: "https://vendor.example/authorize?prompt=login"),
        tokenURL: URL(string: "https://vendor.example/token"), scope: "models.read"
    )
    private let device = DiaryAIVendorSignIn.Configuration(
        clientID: "daypost-id", redirectURI: "",
        authorizationURL: URL(string: "https://vendor.example/device"),
        tokenURL: URL(string: "https://vendor.example/token"), scope: "models.read"
    )

    override func setUp() {
        super.setUp()
        VendorStub.reset()
    }

    private func oauth(_ configuration: DiaryAIVendorSignIn.Configuration) -> DiaryAIVendorOAuth {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [VendorStub.self]
        return DiaryAIVendorOAuth(configuration, session: URLSession(configuration: session))
    }

    func testBrowserSignInSendsPKCEAndOnlyAcceptsItsOwnCallback() async throws {
        let flow = oauth(browser)
        let attempt = try flow.startBrowser()
        let items = Dictionary(uniqueKeysWithValues: URLComponents(url: attempt.url, resolvingAgainstBaseURL: false)!
            .queryItems!.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["prompt"], "login")
        XCTAssertEqual(items["client_id"], "daypost-id")
        XCTAssertEqual(items["redirect_uri"], "daypost://signed-in")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        XCTAssertEqual(items["code_challenge"], DiaryOpenRouterSignIn.challenge(for: attempt.verifier))
        XCTAssertEqual(items["state"], attempt.state)

        XCTAssertThrowsError(try flow.code(from: URL(string: "evil://signed-in?code=x&state=\(attempt.state)")!, for: attempt))
        XCTAssertThrowsError(try flow.code(from: URL(string: "daypost://signed-in?code=x&state=other")!, for: attempt))
        XCTAssertThrowsError(try flow.code(from: URL(string: "daypost://signed-in?error=access_denied")!, for: attempt)) {
            XCTAssertEqual($0 as? DiaryAIVendorOAuth.Failure, .denied)
        }
        let code = try flow.code(from: URL(string: "daypost://signed-in?code=a%2Bb&state=\(attempt.state)")!, for: attempt)
        XCTAssertEqual(code, "a+b")

        VendorStub.replies = [(200, #"{"access_token":"at-1","refresh_token":"rt-1","expires_in":3600}"#)]
        let now = Date(timeIntervalSince1970: 1_000)
        let token = try await flow.exchange(code: code, for: attempt, now: now)
        XCTAssertEqual(token, DiaryAIVendorToken(accessToken: "at-1", refreshToken: "rt-1", expiresAt: now.addingTimeInterval(3600)))
        let form = VendorStub.forms.last!
        XCTAssertEqual(form["grant_type"], "authorization_code")
        XCTAssertEqual(form["code"], "a+b", "a + in the code survives the form encoding")
        XCTAssertEqual(form["code_verifier"], attempt.verifier)
        XCTAssertEqual(VendorStub.urls.last, URL(string: "https://vendor.example/token"))
    }

    func testDeviceCodeWaitsSlowsDownAndFinishes() async throws {
        let flow = oauth(device)
        let now = Date(timeIntervalSince1970: 1_000)
        VendorStub.replies = [
            (200, #"{"device_code":"dc","user_code":"WXYZ-1234","verification_uri":"https://vendor.example/activate","interval":5,"expires_in":600}"#),
            (400, #"{"error":"authorization_pending"}"#),
            (400, #"{"error":"slow_down"}"#),
            (200, #"{"access_token":"at-2"}"#),
        ]
        let code = try await flow.startDevice(now: now)
        XCTAssertEqual(code.userCode, "WXYZ-1234")
        XCTAssertEqual(code.verificationURL.absoluteString, "https://vendor.example/activate")
        let first = try await flow.poll(code, now: now)
        XCTAssertEqual(first, .waiting)
        let second = try await flow.poll(code, now: now)
        XCTAssertEqual(second, .slowDown(10))
        let third = try await flow.poll(code, now: now)
        XCTAssertEqual(third, .done(DiaryAIVendorToken(accessToken: "at-2")))
        XCTAssertEqual(VendorStub.forms.last?["grant_type"], "urn:ietf:params:oauth:grant-type:device_code")
        do {
            _ = try await flow.poll(code, now: now.addingTimeInterval(601))
            XCTFail("an expired code stops polling")
        } catch {
            XCTAssertEqual(error as? DiaryAIVendorOAuth.Failure, .expired)
        }
    }

    func testRefreshOnlyNearExpiryAndKeepsTheRefreshToken() async throws {
        let flow = oauth(browser)
        let now = Date(timeIntervalSince1970: 1_000)
        let good = DiaryAIVendorToken(accessToken: "a", refreshToken: "r", expiresAt: now.addingTimeInterval(600))
        let same = try await flow.refreshed(good, now: now)
        XCTAssertEqual(same, good)
        XCTAssertTrue(VendorStub.forms.isEmpty)

        VendorStub.replies = [(200, #"{"access_token":"b","expires_in":60}"#)]
        let fresh = try await flow.refreshed(good, now: now.addingTimeInterval(590))
        XCTAssertEqual(fresh.accessToken, "b")
        XCTAssertEqual(fresh.refreshToken, "r")
        XCTAssertEqual(VendorStub.forms.last?["grant_type"], "refresh_token")
    }

    func testChatGPTPlanRegistrationAndCallbackValidation() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VendorStub.self]
        let plan = DiaryChatGPTPlan(session: URLSession(configuration: configuration))
        let attempt = plan.begin(port: 49152, hostID: "urn:uuid:daypost-test")
        let query = try XCTUnwrap(URLComponents(url: attempt.url, resolvingAgainstBaseURL: false)?.queryItems)
        let fields = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        let callback = "http://127.0.0.1:49152/auth/callback"
        XCTAssertEqual(attempt.url.host(), "auth.openai.com")
        XCTAssertEqual(fields["client_id"], "dynamic_agent_client")
        XCTAssertEqual(fields["redirect_uri"], callback)
        XCTAssertEqual(fields["resource"], "https://api.openai.com/v1")
        XCTAssertEqual(fields["code_challenge_method"], "S256")
        XCTAssertTrue(fields["scope"]?.contains("chatgpt.tokens.use.direct") == true)

        for suffix in [
            "?code=x&state=wrong&client_id=oaiapp_test",
            "?code=x&state=\(attempt.state)&state=wrong&client_id=oaiapp_test",
            "?code=x&state=\(attempt.state)",
        ] {
            do {
                _ = try await plan.finish(URL(string: callback + suffix)!, authorization: attempt)
                XCTFail("The callback must be tied to this registration")
            } catch {
                XCTAssertEqual(error as? DiaryChatGPTPlan.Failure, .invalidAuthorization)
            }
        }
        XCTAssertTrue(VendorStub.forms.isEmpty)

        VendorStub.replies = [(200, #"{"access_token":"access","token_type":"Bearer","expires_in":3600}"#)]
        let result = URL(string: callback + "?code=x%2By&state=\(attempt.state)&client_id=oaiapp_test")!
        do {
            _ = try await plan.finish(result, authorization: attempt)
            XCTFail("A token reply without a verifiable identity cannot connect an account")
        } catch {
            XCTAssertEqual(error as? DiaryChatGPTPlan.Failure, .invalidAuthorization)
        }
        let form = try XCTUnwrap(VendorStub.forms.last)
        XCTAssertEqual(form["client_id"], "oaiapp_test")
        XCTAssertEqual(form["code"], "x+y")
        XCTAssertEqual(form["redirect_uri"], callback)
        let verifier = try XCTUnwrap(form["code_verifier"])
        XCTAssertEqual(fields["code_challenge"], DiaryOpenRouterSignIn.challenge(for: verifier))
    }

    func testChatGPTPlanRequiresVerifiedIdentityAndExplicitPermission() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [VendorStub.self]
        let plan = DiaryChatGPTPlan(session: URLSession(configuration: configuration))
        let port: UInt16 = 49152
        let key = try XCTUnwrap(SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048,
        ] as CFDictionary, nil))
        let publicKey = try XCTUnwrap(SecKeyCopyPublicKey(key))
        let der = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, nil)) as Data
        let material = rsaComponents(der)
        let jwks = #"{"keys":[{"kid":"daypost-test","kty":"RSA","n":"\#(base64URL(material.modulus))","e":"\#(base64URL(material.exponent))"}]}"#

        for scopes in ["openid profile email", "openid profile email resource.invoke chatgpt.tokens.use.direct"] {
            let authorization = plan.begin(port: port, hostID: "urn:uuid:daypost-test")
            let fields = try XCTUnwrap(URLComponents(url: authorization.url, resolvingAgainstBaseURL: false)?.queryItems)
            let nonce = try XCTUnwrap(fields.first(where: { $0.name == "nonce" })?.value)
            let header = base64URL(Data(#"{"alg":"RS256","kid":"daypost-test"}"#.utf8))
            let claims = try JSONSerialization.data(withJSONObject: [
                "iss": "https://auth.openai.com", "aud": "oaiapp_test", "nonce": nonce, "sub": "test-identity",
                "exp": Date().addingTimeInterval(60).timeIntervalSince1970, "email": "reader@example.com",
            ])
            let payload = "\(header).\(base64URL(claims))"
            let signature = try XCTUnwrap(SecKeyCreateSignature(
                key, .rsaSignatureMessagePKCS1v15SHA256, Data(payload.utf8) as CFData, nil
            )) as Data
            let idToken = "\(payload).\(base64URL(signature))"
            VendorStub.replies = [
                (200, #"{"access_token":"test","token_type":"Bearer","expires_in":3600,"scope":"\#(scopes)","id_token":"\#(idToken)"}"#),
                (200, jwks),
            ]
            let callback = URL(string: "http://127.0.0.1:\(port)/auth/callback?code=test&state=\(authorization.state)&client_id=oaiapp_test")!
            let account = try await plan.finish(callback, authorization: authorization)
            XCTAssertEqual(account.email, "reader@example.com")
            XCTAssertEqual(account.hasPlanPermission, scopes.contains("chatgpt.tokens.use.direct"))
        }
    }

    private func base64URL(_ value: Data) -> String {
        value.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func rsaComponents(_ der: Data) -> (modulus: Data, exponent: Data) {
        func consume(_ bytes: inout ArraySlice<UInt8>) -> ArraySlice<UInt8> {
            _ = bytes.removeFirst()
            let first = bytes.removeFirst()
            let length: Int
            if first < 128 {
                length = Int(first)
            } else {
                let lengthBytes = Int(first & 0x7f)
                length = bytes.prefix(lengthBytes).reduce(0) { ($0 << 8) + Int($1) }
                bytes = bytes.dropFirst(lengthBytes)
            }
            let value = bytes.prefix(length)
            bytes = bytes.dropFirst(length)
            return value
        }
        var bytes = Array(der)[...]
        var contents = consume(&bytes)
        let modulus = Data(consume(&contents).drop(while: { $0 == 0 }))
        let exponent = Data(consume(&contents))
        return (modulus, exponent)
    }

    func testChatGPTDraftUsesCompletedResponseAndDetectsRefusal() throws {
        XCTAssertNil(try DiaryChatGPTPlan.completedEvent(#"{"type":"response.output_text.delta","delta":"Partial"}"#))
        let event = #"{"type":"response.completed","response":{"output":[{"type":"message","content":[{"type":"output_text","text":"The finished draft"}]}]}}"#
        XCTAssertEqual(try DiaryChatGPTPlan.completedEvent(event)?.text, "The finished draft")
        let refusal = #"{"type":"response.completed","response":{"output":[{"type":"message","content":[{"type":"refusal"}]}]}}"#
        XCTAssertThrowsError(try DiaryChatGPTPlan.completedEvent(refusal)) {
            XCTAssertEqual($0 as? DiaryDraftError, .refused)
        }
    }

    func testTokensAreKeptPerVendor() throws {
        let store = DiaryAIVendorTokenStore.inMemory()
        try store.save(DiaryAIVendorToken(accessToken: "x"), for: .google)
        XCTAssertEqual(store.token(for: .google)?.accessToken, "x")
        XCTAssertNil(store.token(for: .claude))
        try store.remove(.google)
        XCTAssertNil(store.token(for: .google))
    }
}

private final class VendorStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) static var replies: [(Int, String)] = []
    nonisolated(unsafe) static var forms: [[String: String]] = []
    nonisolated(unsafe) static var urls: [URL] = []

    static func reset() {
        lock.withLock {
            replies = []
            forms = []
            urls = []
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
        }
        let form = Dictionary(uniqueKeysWithValues: (String(data: body, encoding: .utf8) ?? "")
            .split(separator: "&").map { pair -> (String, String) in
                let parts = pair.split(separator: "=", maxSplits: 1).map { String($0).removingPercentEncoding ?? "" }
                return (parts[0], parts.count > 1 ? parts[1] : "")
            })
        let reply: (Int, String) = Self.lock.withLock {
            Self.forms.append(form)
            Self.urls.append(request.url!)
            return Self.replies.isEmpty ? (500, "{}") : Self.replies.removeFirst()
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.0, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.1.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
