// Vicinia — the Mac address as typed: a host name, an IPv4 address or an
// IPv6 address (with an optional interface zone), and an optional port.
// SPDX-License-Identifier: MIT

import Foundation

extension ConnectionEndpoint {
    static let defaultPort: UInt16 = 5900

    enum InputError: Error, Equatable, Sendable {
        case empty
        case invalidHost
        case invalidPort

        var message: String {
            switch self {
            case .empty: String(localized: "Enter the Mac's name or address.")
            case .invalidHost: String(localized: "The Mac's name or address is not valid.")
            case .invalidPort: String(localized: "The port must be a number from 1 to 65535.")
            }
        }
    }

    /// Accepts `host`, `host:port`, an IPv6 address such as `fe80::1%en0`, and
    /// `[IPv6]:port`; surrounding spaces are ignored. Without a port the
    /// standard port applies; a port that is given must be valid, never
    /// replaced. The host is kept as written (brackets removed): it is resolved
    /// only when connecting.
    static func parse(_ text: String) -> Result<ConnectionEndpoint, InputError> {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return .failure(.empty) }
        // Control characters (NUL among them) are refused anywhere in the text,
        // before any part of it reaches a C-string conversion or the network:
        // whatever is validated below is then the whole text, never a prefix.
        guard !input.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
            return .failure(.invalidHost)
        }
        let host: Substring
        var portText: Substring?
        if input.hasPrefix("[") {
            guard let close = input.firstIndex(of: "]") else { return .failure(.invalidHost) }
            host = input[input.index(after: input.startIndex) ..< close]
            let rest = input[input.index(after: close)...]
            if !rest.isEmpty {
                guard rest.first == ":" else { return .failure(.invalidHost) }
                portText = rest.dropFirst()
            }
            guard isIPv6(host) else { return .failure(.invalidHost) }
        } else if input.count(where: { $0 == ":" }) > 1 {
            host = input[...]
            guard isIPv6(host) else { return .failure(.invalidHost) }
        } else if let colon = input.firstIndex(of: ":") {
            host = input[..<colon]
            portText = input[input.index(after: colon)...]
            guard isHostName(host) else { return .failure(.invalidHost) }
        } else {
            host = input[...]
            guard isHostName(host) else { return .failure(.invalidHost) }
        }
        var port = defaultPort
        if let portText {
            guard !portText.contains(where: { "/\\@?#[]%".contains($0) }) else { return .failure(.invalidHost) }   // e.g. a URL
            guard (1...5).contains(portText.count), portText.allSatisfy({ ("0"..."9").contains($0) }),
                  let value = UInt16(portText), value > 0 else { return .failure(.invalidPort) }
            port = value
        }
        return .success(ConnectionEndpoint(host: String(host), port: port))
    }

    /// What `parse` reads back as this endpoint.
    var inputText: String {
        guard port != Self.defaultPort else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    /// A host name or IPv4 address: labels of 1 to 63 bytes, at most 253 bytes
    /// in all, with one optional trailing dot (kept as written by `parse`).
    private static func isHostName(_ host: Substring) -> Bool {
        let name = host.hasSuffix(".") ? host.dropLast() : host
        guard !name.isEmpty, name.utf8.count <= 253,
              !name.contains(where: { $0.isWhitespace || "/\\@?#[]%,;".contains($0) }) else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { (1...63).contains($0.utf8.count) }
    }

    /// An IPv6 address, optionally followed by `%zone`. `parse` has already
    /// refused control characters, so the C string `inet_pton` reads is the
    /// complete address.
    private static func isIPv6(_ text: Substring) -> Bool {
        let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        if parts.count == 2 {
            let zone = parts[1]
            guard !zone.isEmpty, !zone.contains(where: { $0.isWhitespace || "/\\@?#[]%:".contains($0) }) else { return false }
        }
        var address = in6_addr()
        return String(parts[0]).withCString { inet_pton(AF_INET6, $0, &address) } == 1
    }
}
