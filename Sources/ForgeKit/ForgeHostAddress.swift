import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A validated host and optional port. IPv6 names retain brackets for URL construction.
struct ForgeHostAddress {
    let name: String
    let port: Int?
    let domain: String
    let isLocal: Bool

    init?(_ value: String) {
        guard !value.isEmpty, value.count <= 260,
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }

        let host: String
        let suffix: Substring
        if value.hasPrefix("[") {
            guard let bracket = value.firstIndex(of: "]"),
                  let address = Self.ipv6(String(value[value.index(after: value.startIndex)..<bracket])),
                  let literal = Self.formatIPv6(address) else { return nil }
            host = "[\(literal)]"
            suffix = value[value.index(after: bracket)...]
            isLocal = Self.isLocalIPv6(address)
        } else {
            let end = value.firstIndex(of: ":") ?? value.endIndex
            host = String(value[..<end])
            suffix = value[end...]
            guard Self.isValidName(host) else { return nil }
            isLocal = Self.isLocalName(host)
        }

        if suffix.isEmpty {
            port = nil
        } else {
            let digits = suffix.dropFirst()
            guard suffix.first == ":", digits.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(digits), (1...65535).contains(number) else { return nil }
            port = number
        }
        name = host
        domain = host + suffix
    }

    /// Foundation's URL.host may return an IPv6 address with or without brackets.
    static func normalizedURLHost(_ host: String) -> String? {
        let host = host.lowercased()
        guard host.contains(":") else { return host }
        let literal = host.hasPrefix("[") && host.hasSuffix("]")
            ? String(host.dropFirst().dropLast()) : host
        guard let address = ipv6(literal), let formatted = formatIPv6(address) else { return nil }
        return "[\(formatted)]"
    }

    private static func isValidName(_ name: String) -> Bool {
        // Underscores are tolerated for internal dev hosts.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789.-_")
        guard !name.isEmpty, name.rangeOfCharacter(from: allowed.inverted) == nil else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            !label.isEmpty && label.count <= 63 && !label.hasPrefix("-") && !label.hasSuffix("-")
        }
    }

    private static func isLocalName(_ name: String) -> Bool {
        var address = in_addr()
        let labels = name.split(separator: ".")
        let octets = labels.compactMap { label -> UInt8? in
            guard let number = UInt8(label), String(number) == label else { return nil }
            return number
        }
        if labels.count == 4, octets.count == 4 {
            switch (octets[0], octets[1]) {
            case (127, _), (10, _), (172, 16...31), (192, 168), (169, 254):
                return true
            default:
                return false
            }
        }
        // Some URL stacks accept integer, abbreviated, octal or hex IPv4 literals.
        // Keep those spellings out of the single-label hostname rule.
        guard inet_aton(name, &address) == 0 else { return false }
        return !name.contains(".") || name.hasSuffix(".local")
    }

    private static func ipv6(_ literal: String) -> in6_addr? {
        var address = in6_addr()
        guard !literal.contains("%"), !literal.utf8.contains(0), inet_pton(AF_INET6, literal, &address) == 1 else { return nil }
        return address
    }

    private static func formatIPv6(_ address: in6_addr) -> String? {
        var address = address
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &output, socklen_t(output.count)) != nil else { return nil }
        return String(decoding: output.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private static func isLocalIPv6(_ address: in6_addr) -> Bool {
        withUnsafeBytes(of: address) { bytes in
            bytes[0] & 0xfe == 0xfc
                || (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80)
                || (bytes[15] == 1 && bytes.prefix(15).allSatisfy { $0 == 0 })
        }
    }
}
