import Foundation
import XCTest
@testable import ForgeKit

final class GitboyLocalOriginTests: XCTestCase {
    override func setUp() {
        super.setUp()
        StubURLProtocol.reset()
    }

    override func tearDown() {
        StubURLProtocol.reset()
        super.tearDown()
    }

    func testIPv6HostsKeepBracketsAndPortsInTheirBases() throws {
        let examples = [
            ("[::1]", "[::1]"),
            (" HTTPS://[FD00:0:0:0:0:0:0:1]:8443/ ", "[fd00::1]:8443"),
            ("[2001:db8::1]:1", "[2001:db8::1]:1"),
            ("[fe80::1]:65535", "[fe80::1]:65535"),
        ]
        for (input, authority) in examples {
            let host = try ForgeHost.gitboy(domain: input)
            XCTAssertEqual(host.domain, authority)
            XCTAssertEqual(host.webBase.absoluteString, "https://\(authority)/")
            XCTAssertEqual(host.apiBase.absoluteString, "https://\(authority)/api/v1/")
        }
    }

    func testInvalidIPv6AndPortsAreRejected() {
        for input in ["fd00::1", "2001:db8:0:0:0:0:0:1", "[::1", "[::1]extra",
                      "[localhost]", "[gg::1]", "[1::2::3]", "[fe80::1%25en0]",
                      "[::1]:", "[::1]:0", "[::1]:65536", "[::1]:-1", "[::1]:a",
                      "localhost:65536"] {
            XCTAssertFalse(ForgeHost.isValidHost(input), input)
            XCTAssertThrowsError(try ForgeHost.gitboy(domain: input), input) { error in
                XCTAssertEqual(error as? ForgeError, .invalidHost)
            }
        }
        XCTAssertTrue(ForgeError.invalidHost.localizedDescription.contains("["))
    }

    func testPlainHTTPRequiresOptInAndALocalAddress() throws {
        let local = [
            "localhost", "buildbox", "forge.office.local",
            "127.8.9.10", "10.255.3.4", "172.16.0.1", "172.31.255.254", "192.168.2.1",
            "169.254.1.4", "[::1]", "[fc00::1]", "[fdff::1]", "[fe80::1]", "[febf::1]",
        ]
        for address in local {
            let domain = "\(address):8080"
            let https = try ForgeHost.gitboy(domain: domain)
            let http = try ForgeHost.gitboy(domain: "HTTP://\(domain)/", allowInsecureLocalHTTP: true)
            XCTAssertEqual(https.webBase.absoluteString, "https://\(domain)/")
            XCTAssertEqual(http.webBase.absoluteString, "http://\(domain)/")
            XCTAssertEqual(http.apiBase.absoluteString, "http://\(domain)/api/v1/")
            XCTAssertNotEqual(https.id, http.id)
            XCTAssertEqual(try ForgeHost.gitboy(domain: domain, allowInsecureLocalHTTP: true), http)
            XCTAssertThrowsError(try ForgeHost.gitboy(domain: "http://\(domain)"))
        }
        XCTAssertEqual(try ForgeHost.gitboy(domain: "https://git.example.com", allowInsecureLocalHTTP: true),
                       try ForgeHost.gitboy(domain: "git.example.com"))

        let publicAddresses = [
            "git.example.com", "local.example.com", "8.8.8.8", "172.15.255.255", "172.32.0.1",
            "[2001:4860::1]", "[::]", "[::ffff:8.8.8.8]", "[fec0::1]", "134744072", "0x08080808",
        ]
        for address in publicAddresses {
            XCTAssertThrowsError(try ForgeHost.gitboy(domain: address, allowInsecureLocalHTTP: true), address)
        }
        XCTAssertThrowsError(try ForgeHost.gitboy(domain: "http://git.example.com", allowInsecureLocalHTTP: true))
    }

    func testDecodesLegacyHTTPSAndPersistsLocalHTTP() throws {
        let oldJSON = Data(#"{"kind":"gitboy","domain":"forge.local:8080"}"#.utf8)
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let https = try decoder.decode(ForgeHost.self, from: oldJSON)
        XCTAssertEqual(https.apiBase.absoluteString, "https://forge.local:8080/api/v1/")
        XCTAssertEqual(https.id, "gitboy:forge.local:8080")
        let legacyFields = try decoder.decode([String: String].self, from: oldJSON)
        XCTAssertEqual(try decoder.decode([String: String].self, from: encoder.encode(https)), legacyFields)

        let http = try ForgeHost.gitboy(domain: "[fd00::1]:8080", allowInsecureLocalHTTP: true)
        XCTAssertEqual(try decoder.decode(ForgeHost.self, from: encoder.encode(http)), http)
        let item = CredentialItem(key: "\(http.id)|alice", priority: 0)
        XCTAssertEqual(item.account, ForgeAccountID(host: http, login: "alice"))

        for json in [
            #"{"kind":"gitboy","domain":"git.example.com","allowsInsecureLocalHTTP":true}"#,
            #"{"kind":"github","domain":"localhost","allowsInsecureLocalHTTP":true}"#,
        ] {
            XCTAssertThrowsError(try decoder.decode(ForgeHost.self, from: Data(json.utf8)))
        }
    }

    func testSignsInAndReadsUserOnIPv6AndLocalHTTPOrigins() async throws {
        let examples = [
            ("[fd00::1]:8443", false, "https://[fd00::1]:8443", "https://[FD00:0:0:0:0:0:0:1]:8443"),
            ("forge.local", true, "http://forge.local", "http://FORGE.local:80"),
        ]
        for (domain, useHTTP, origin, approvalOrigin) in examples {
            StubURLProtocol.reset()
            let host = try ForgeHost.gitboy(domain: domain, allowInsecureLocalHTTP: useHTTP)
            let session = StubURLProtocol.session()
            let flow = GitboyDeviceFlow(host: host, session: session)
            let page = "\(approvalOrigin)/device"
            let complete = "\(approvalOrigin)/device?code=ABCD-1234"
            stubCode(page: page, complete: complete)
            StubURLProtocol.stub("auth/device/token", status: 200, body: #"{"access_token":"test-token"}"#)
            StubURLProtocol.stub("api/v1/user", status: 200, body: #"{"username":"octo"}"#)

            let code = try await flow.requestCode()
            XCTAssertEqual(code.verificationURI, URL(string: page))
            XCTAssertEqual(code.verificationURIComplete, URL(string: complete))
            guard case .authorized(let credential) = try await flow.poll(deviceCode: code.deviceCode) else {
                return XCTFail("Expected an authorized device code")
            }
            XCTAssertEqual(credential.host, host)
            let client = GitboyClient(host: credential.host, token: credential.token, session: session)
            let user = try await client.currentUser()
            XCTAssertEqual(user.login, "octo")
            XCTAssertEqual(user.avatarURL?.absoluteString, "\(origin)/api/v1/users/octo/avatar")
            XCTAssertEqual(StubURLProtocol.requests.map(\.url), [
                "\(origin)/api/v1/auth/device/code",
                "\(origin)/api/v1/auth/device/token",
                "\(origin)/api/v1/user",
            ])
            XCTAssertEqual(StubURLProtocol.headers.last?["Authorization"], "Bearer test-token")
        }
    }

    func testApprovalPagesRejectDifferentOrigins() async throws {
        let examples = [
            ("https://[fd00::1]:8443", false, "https://[fd00::1]/device"),
            ("https://[fd00::1]:8443", false, "http://[fd00::1]:8443/device"),
            ("https://[fd00::1]:8443", false, "https://[fd00::2]:8443/device"),
            ("http://forge.local", true, "https://forge.local:80/device"),
            ("http://forge.local", true, "http://other.local/device"),
            ("http://forge.local", true, "http://user@forge.local/device"),
        ]
        for (origin, useHTTP, invalidPage) in examples {
            StubURLProtocol.reset()
            let host = try ForgeHost.gitboy(domain: origin, allowInsecureLocalHTTP: useHTTP)
            let flow = GitboyDeviceFlow(host: host, session: StubURLProtocol.session())
            // Both approval links must be checked, even if the first one passes.
            stubCode(page: "\(origin)/device", complete: invalidPage)
            do {
                _ = try await flow.requestCode()
                XCTFail("Accepted a different origin: \(invalidPage)")
            } catch {
                XCTAssertEqual(error as? GitboySignInError,
                               .approvalPageElsewhere(try XCTUnwrap(URL(string: invalidPage))))
            }
        }
    }

    #if !canImport(FoundationNetworking)
    func testAuthenticatedRedirectsStayOnTheConfiguredOrigin() async throws {
        let examples = [
            ("https://[fd00::1]:8443", false, "https://[fd00::1]:8443", true),
            ("https://[fd00::1]:8443", false, "http://[fd00::1]:8443", false),
            ("http://forge.local", true, "http://forge.local:80", true),
            ("http://forge.local", true, "http://other.local", false),
        ]
        for (origin, useHTTP, destination, allowed) in examples {
            StubURLProtocol.reset()
            let host = try ForgeHost.gitboy(domain: origin, allowInsecureLocalHTTP: useHTTP)
            let client = GitboyClient(host: host, token: "test-token", session: StubURLProtocol.session())
            let target = "\(destination)/profile"
            StubURLProtocol.stub("api/v1/user", status: 307, headers: ["Location": target], redirect: true)
            StubURLProtocol.stub("/profile", status: 200, body: #"{"username":"octo"}"#)
            if allowed {
                let user = try await client.currentUser()
                XCTAssertEqual(user.login, "octo")
                XCTAssertEqual(StubURLProtocol.headers.last?["Authorization"], "Bearer test-token")
            } else {
                do {
                    _ = try await client.currentUser()
                    XCTFail("Followed a redirect to \(target)")
                } catch {
                    guard case .server(status: 307, message: _) = error as? ForgeError else {
                        return XCTFail("Expected the redirect response, got \(error)")
                    }
                }
            }
            let requests = StubURLProtocol.requests.map(\.url)
            XCTAssertEqual(requests.count, allowed ? 2 : 1, target)
            XCTAssertEqual(requests.first, "\(origin)/api/v1/user")
            if allowed {
                // Foundation may omit an explicit default port when following the redirect.
                XCTAssertEqual(requests.last.flatMap { URL(string: $0)?.path }, "/profile")
            }
        }
    }
    #endif

    private func stubCode(page: String, complete: String) {
        StubURLProtocol.stub("auth/device/code", status: 200, body: """
        {"device_code":"device-1","user_code":"ABCD-1234",
         "verification_uri":"\(page)","verification_uri_complete":"\(complete)",
         "expires_in":600,"interval":5}
        """)
    }
}
