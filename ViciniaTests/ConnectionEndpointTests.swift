// Vicinia tests — the Mac address as typed, the identity name it is saved
// under, and the classification of connection failures.
// SPDX-License-Identifier: MIT

import Foundation
import Network
import Testing
@testable import Vicinia

/// Host name limits: a 63-byte label, and a 253-byte name (four labels).
private let longestLabel = String(repeating: "a", count: 63)
private let longestName = [63, 63, 63, 61].map { String(repeating: "b", count: $0) }.joined(separator: ".")

@Suite("Connection endpoints and issues")
struct ConnectionEndpointTests {
    private static func parsed(_ text: String) -> ConnectionEndpoint? { try? ConnectionEndpoint.parse(text).get() }

    @Test(arguments: [
        ("mac.local", "mac.local", UInt16(5900)),
        ("  Mac-mini.local  ", "Mac-mini.local", 5900),        // surrounding spaces ignored, case kept
        ("mac.local.", "mac.local.", 5900),                     // trailing dot kept
        ("mac.local:5901", "mac.local", 5901),
        ("192.168.1.20", "192.168.1.20", 5900),
        ("192.168.1.20:1", "192.168.1.20", 1),
        ("192.168.1.20:65535", "192.168.1.20", 65535),
        ("::1", "::1", 5900),
        ("fe80::1%en0", "fe80::1%en0", 5900),
        ("[fe80::1%en0]", "fe80::1%en0", 5900),
        ("[fe80::1%en0]:5901", "fe80::1%en0", 5901),
        ("[2001:db8::20]:5900", "2001:db8::20", 5900),
        ("fd00::20", "fd00::20", 5900),
        (longestLabel + ".local", longestLabel + ".local", 5900),
        (longestName, longestName, 5900),
        (longestName + ".", longestName + ".", 5900),            // the trailing dot is not counted
        (longestName + ":5901", longestName, 5901),
    ] as [(String, String, UInt16)])
    func validAddressesParse(_ text: String, _ host: String, _ port: UInt16) throws {
        let endpoint = try ConnectionEndpoint.parse(text).get()
        #expect(endpoint == ConnectionEndpoint(host: host, port: port))
        #expect(Self.parsed(endpoint.inputText) == endpoint)    // what is shown reads back the same
    }

    @Test(arguments: [
        ("", ConnectionEndpoint.InputError.empty), ("   ", .empty),
        ("mac.local:0", .invalidPort), ("mac.local:65536", .invalidPort), ("mac.local:", .invalidPort),
        ("mac.local:59a", .invalidPort), ("mac.local:+80", .invalidPort), ("[::1]:", .invalidPort),
        ("[::1]:99999", .invalidPort),
        ("mac local", .invalidHost), (":5900", .invalidHost), ("[mac.local]:5901", .invalidHost),
        ("[::1", .invalidHost), ("[::1]5901", .invalidHost), ("fe80::1%", .invalidHost),
        ("fe80::zz", .invalidHost), ("user@mac.local", .invalidHost), ("vnc://mac.local", .invalidHost),
        (longestLabel + "a.local", .invalidHost), (longestName + "c", .invalidHost),
        (String(repeating: "é", count: 32) + ".local", .invalidHost),   // 64 bytes in one label
        ("mac..local", .invalidHost), (".mac.local", .invalidHost), ("mac.local..", .invalidHost), (".", .invalidHost),
        ("mac\u{0}.local", .invalidHost), ("mac\n.local", .invalidHost), ("fe80::1\u{0}junk", .invalidHost),
        ("fe80::1%en0\u{0}", .invalidHost), ("fe80::1%en\u{1}0", .invalidHost), ("[::1\u{7F}]:5901", .invalidHost),
        ("mac.local:59\u{0}", .invalidHost),
    ] as [(String, ConnectionEndpoint.InputError)])
    func invalidAddressesAreRefusedNeverReplaced(_ text: String, _ error: ConnectionEndpoint.InputError) {
        #expect(ConnectionEndpoint.parse(text) == .failure(error))
    }

    /// The standard port keeps the exact key of every earlier pin; other
    /// ports, spellings and zones are separate identities, never merged.
    @Test func identityNamesKeepEarlierPinsAndSeparateEverythingElse() {
        func id(_ host: String, _ port: UInt16 = 5900) -> String { HostTrust.identifier(for: ConnectionEndpoint(host: host, port: port)) }
        #expect(id("mac.local") == "mac.local")
        #expect(id("MAC.local") == "MAC.local" && id("mac.local.") == "mac.local.")
        #expect(id("fe80::1%en0") == "fe80::1%en0")
        #expect(id("mac.local", 5901) == "[mac.local]:5901")
        #expect(id("fe80::1%en0", 5901) == "[fe80::1%en0]:5901")
        let distinct = [id("mac.local"), id("MAC.local"), id("mac.local."), id("mac.local", 5901),
                        id("::1"), id("0:0:0:0:0:0:0:1"), id("fe80::1%en0"), id("fe80::1%en1")]
        #expect(Set(distinct).count == distinct.count)
    }

    // MARK: classification

    @Test func connectionFailuresAreClassifiedFromTheirTypedReason() {
        func issue(_ f: ConnectFailure) -> ConnectionIssue { ConnectionIssue(classifying: ChannelError.connectFailed(f)) }
        let policyDenied = DNSServiceErrorType(kDNSServiceErr_PolicyDenied)
        let noSuchRecord = DNSServiceErrorType(kDNSServiceErr_NoSuchRecord)
        #expect(issue(ConnectFailure(localNetworkDenied: true, timedOut: true)) == .localNetworkDenied)
        #expect(issue(ConnectFailure(error: .dns(policyDenied))) == .localNetworkDenied)
        #expect(issue(ConnectFailure(waiting: .dns(noSuchRecord), timedOut: true)) == .resolutionFailed)
        #expect(issue(ConnectFailure(error: .posix(.ECONNREFUSED))) == .unreachable)
        #expect(issue(ConnectFailure(waiting: .posix(.EHOSTUNREACH), timedOut: true)) == .unreachable)
        #expect(issue(ConnectFailure(waiting: .posix(.ENETUNREACH), timedOut: true)) == .unreachable)
        #expect(issue(ConnectFailure(error: .posix(.ETIMEDOUT))) == .timedOut)
        // Still waiting with no reported reason (as while a permission prompt is
        // pending): a timeout, never a denial.
        #expect(issue(ConnectFailure(timedOut: true)) == .timedOut)
    }

    @Test func sessionFailuresAreClassified() {
        #expect(ConnectionIssue(classifying: CancellationError()) == .cancelled)
        #expect(ConnectionIssue(classifying: ChannelError.timeout("ServerInit")) == .timedOut)
        #expect(ConnectionIssue(classifying: ChannelError.closed("peer closed")) == .connectionClosed)
        #expect(ConnectionIssue(classifying: AuthFailure.rejected("SecurityResult 1")) == .authenticationFailed)
        #expect(ConnectionIssue(classifying: AuthFailure.hostKey(.changed(pinned: "aa", presented: "bb")))
                == .identityMismatch(beforeSignIn: true))
        #expect(ConnectionIssue(classifying: HostKeyError.conflictAtCommit) == .identityMismatch(beforeSignIn: false))
        #expect(ConnectionIssue(classifying: HostKeyError.keychain(-25300)) == .verificationFailed)
        for e in [AuthFailure.invalidServerProof, .srp(.group), .protocolViolation("x"), .hostKey(.notRSA2048)] {
            #expect(ConnectionIssue(classifying: e) == .verificationFailed)
        }
        #expect(ConnectionIssue(classifying: RecordError.integrity(seq: 1)) == .verificationFailed)
        for e in [AuthFailure.typeNotOffered([30]), .unsupportedVersion] {
            #expect(ConnectionIssue(classifying: e) == .unsupportedHost)
        }
        for e in [SessionFailure.noMediaInit, .noAnswer, .offerRefused("x"), .adaptiveUnavailable("x")] {
            #expect(ConnectionIssue(classifying: e) == .unsupportedHost)
        }
        #expect(ConnectionIssue(classifying: SessionFailure.otherConsoleUser) == .otherConsoleUser)
        #expect(ConnectionIssue(classifying: SessionFailure.mediaLost("x")) == .mediaPathFailed)
        #expect(ConnectionIssue(classifying: SessionFailure.mediaPathUnavailable) == .mediaPathFailed)
    }

    /// What is shown and logged carries no address, account, fingerprint or raw error.
    @Test func messagesAndCodesCarryNoConnectionDetails() {
        let all: [ConnectionIssue] = [.cancelled, .localNetworkDenied, .resolutionFailed, .unreachable, .timedOut,
                                      .authenticationFailed, .identityMismatch(beforeSignIn: true),
                                      .identityMismatch(beforeSignIn: false), .verificationFailed, .unsupportedHost,
                                      .otherConsoleUser, .mediaPathFailed, .sessionBusy(.otherWindow),
                                      .sessionBusy(.previousClosing), .connectionClosed, .other]
        #expect(Set(all.map(\.code)).count == all.count)
        for issue in all {
            #expect(!issue.message.isEmpty)
            for fragment in ["127.0.0.1", "::1", "tester", "SecurityResult", "Error Domain", "posix"] {
                #expect(!issue.message.contains(fragment) && !issue.code.contains(fragment))
            }
        }
    }

    // MARK: the control channel

    /// A port that refuses: the attempt ends at its deadline as unreachable; no retry.
    @Test func aRefusedPortIsClassifiedUnreachable() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let port = try await withCheckedThrowingContinuation { (c: CheckedContinuation<UInt16, Error>) in
            nonisolated(unsafe) var resumed = false
            listener.stateUpdateHandler = { state in
                guard !resumed else { return }
                if case .ready = state, let p = listener.port { resumed = true; c.resume(returning: p.rawValue) }
                if case .failed(let e) = state { resumed = true; c.resume(throwing: e) }
            }
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: DispatchQueue(label: "vicinia.tests.refused"))
        }
        // Cancelling is asynchronous: connect only once the listener is gone,
        // so nothing listens on `port` any more.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .cancelled = $0 { c.resume() } }
            listener.cancel()
        }
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        do {
            try await channel.open(timeout: .seconds(2))
            Issue.record("A refused port must not connect")
        } catch {
            #expect(ConnectionIssue(classifying: error) == .unreachable)
        }
        await channel.close()
    }

    /// Port 0 is refused at once; nothing substitutes the standard port.
    @Test func portZeroIsNeverConnected() async {
        let channel = ControlChannel(host: "127.0.0.1", port: 0)
        await #expect(throws: ChannelError.connectFailed(ConnectFailure(error: .posix(.EINVAL)))) {
            try await channel.open(timeout: .seconds(2))
        }
        #expect(await channel.lastStateDescription == "setup")   // never started
    }

    @Test func onlyRecoverableIssuesAreRetriedAndANameOnlyInsideAReconnection() {
        let recoverable: [ConnectionIssue] = [.unreachable, .timedOut, .connectionClosed, .mediaPathFailed]
        let permanent: [ConnectionIssue] = [
            .cancelled, .localNetworkDenied, .authenticationFailed, .identityMismatch(beforeSignIn: true),
            .identityMismatch(beforeSignIn: false), .verificationFailed, .unsupportedHost, .otherConsoleUser,
            .sessionBusy(.otherWindow), .sessionBusy(.previousClosing), .other,
        ]
        for issue in recoverable {
            #expect(issue.isRecoverable(inRetryRun: true) && issue.isRecoverable(inRetryRun: false), "\(issue.code)")
        }
        for issue in permanent {
            #expect(!issue.isRecoverable(inRetryRun: true) && !issue.isRecoverable(inRetryRun: false), "\(issue.code)")
        }
        #expect(ConnectionIssue.resolutionFailed.isRecoverable(inRetryRun: true))
        #expect(!ConnectionIssue.resolutionFailed.isRecoverable(inRetryRun: false))
        // Classified from the typed failure, never from text.
        #expect(ConnectionIssue(classifying: AuthFailure.rejected("SecurityResult")).isRecoverable(inRetryRun: true) == false)
        #expect(ConnectionIssue(classifying: ChannelError.timeout("ServerInit")).isRecoverable(inRetryRun: true))
    }

}
