import Foundation
import XCTest
@testable import ForgeKit

final class GitboyLocalOriginTests: XCTestCase {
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
}
