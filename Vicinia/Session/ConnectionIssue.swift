// Vicinia — why a Mac connection could not be made or ended, classified from
// the typed failure. What it shows and logs never contains an address, an
// account name, a fingerprint or underlying error text. Only a controlled
// reconnection retries, and only an issue its classification calls
// recoverable; never on the text of an error.
// SPDX-License-Identifier: MIT

import Foundation
import Network

enum ConnectionIssue: Equatable, Sendable {
    case cancelled
    /// The path reported no local network access (denied, or not allowed yet).
    case localNetworkDenied
    case resolutionFailed
    case unreachable
    case timedOut
    case authenticationFailed
    /// The Mac presented another identity than the one saved for its address.
    /// `beforeSignIn`: refused before the account was sent; otherwise another
    /// identity was saved for the address while this session signed in.
    case identityMismatch(beforeSignIn: Bool)
    case verificationFailed
    case unsupportedHost
    case otherConsoleUser
    case mediaPathFailed
    case sessionBusy(SessionBusy)
    case connectionClosed
    case other

    enum SessionBusy: Equatable, Sendable {
        case otherWindow
        case previousClosing
    }

    init(classifying error: any Error) {
        switch error {
        case is CancellationError: self = .cancelled
        case let e as ChannelError: self = Self.classify(e)
        case let e as AuthFailure: self = Self.classify(e)
        case let e as HostKeyError: self = Self.classify(e, beforeSignIn: false)
        case let e as SessionFailure: self = Self.classify(e)
        case is RecordError, is CryptoError, is SRPError: self = .verificationFailed
        case is SRTPError: self = .mediaPathFailed
        default: self = .other
        }
    }

    private static func classify(_ e: ChannelError) -> ConnectionIssue {
        switch e {
        case .connectFailed(let f): classify(f)
        case .timeout: .timedOut
        case .closed: .connectionClosed
        case .overflow: .other
        }
    }

    /// The failure first, then the last waiting reason; a deadline alone is a timeout.
    static func classify(_ f: ConnectFailure) -> ConnectionIssue {
        if f.localNetworkDenied { return .localNetworkDenied }
        for error in [f.error, f.waiting].compactMap(\.self) {
            switch error {
            case .dns(let code):
                return Int(code) == kDNSServiceErr_PolicyDenied ? .localNetworkDenied : .resolutionFailed
            case .posix(let code):
                switch code {
                case .ECONNREFUSED, .EHOSTUNREACH, .ENETUNREACH, .EHOSTDOWN, .ENETDOWN: return .unreachable
                case .ETIMEDOUT: return .timedOut
                default: continue
                }
            default: continue
            }
        }
        return f.timedOut ? .timedOut : .unreachable
    }

    private static func classify(_ e: AuthFailure) -> ConnectionIssue {
        switch e {
        case .typeNotOffered, .unsupportedVersion: .unsupportedHost
        case .rejected: .authenticationFailed
        case .protocolViolation, .invalidServerProof, .srp: .verificationFailed
        case .hostKey(let k): classify(k, beforeSignIn: true)
        }
    }

    private static func classify(_ e: HostKeyError, beforeSignIn: Bool) -> ConnectionIssue {
        switch e {
        case .changed: .identityMismatch(beforeSignIn: beforeSignIn)
        case .conflictAtCommit: .identityMismatch(beforeSignIn: false)
        case .malformed, .notRSA2048, .encryption, .keychain: .verificationFailed
        }
    }

    private static func classify(_ e: SessionFailure) -> ConnectionIssue {
        switch e {
        case .otherConsoleUser: .otherConsoleUser
        case .noMediaInit, .offerRefused, .noAnswer, .adaptiveUnavailable: .unsupportedHost
        case .mediaLost, .mediaPathUnavailable: .mediaPathFailed
        case .protocolViolation: .other
        }
    }

    /// Whether a controlled reconnection may try again after this issue. The
    /// path, the network or the media can recover by themselves; a refusal,
    /// a cancellation or anything about the Mac's identity or the account
    /// cannot, and is never retried. A name that did not resolve is retried
    /// only inside a reconnection of a session that had resolved it before
    /// (`inRetryRun`), never on a first connection, where it is a typing error.
    func isRecoverable(inRetryRun: Bool) -> Bool {
        switch self {
        case .unreachable, .timedOut, .connectionClosed, .mediaPathFailed: true
        case .resolutionFailed: inRetryRun
        case .cancelled, .localNetworkDenied, .authenticationFailed, .identityMismatch, .verificationFailed,
             .unsupportedHost, .otherConsoleUser, .sessionBusy, .other: false
        }
    }

    /// Stable and redacted, for diagnostics.
    var code: String {
        switch self {
        case .cancelled: "cancelled"
        case .localNetworkDenied: "local-network-denied"
        case .resolutionFailed: "resolution-failed"
        case .unreachable: "unreachable"
        case .timedOut: "timed-out"
        case .authenticationFailed: "authentication-failed"
        case .identityMismatch(let before): before ? "identity-mismatch" : "identity-conflict-at-commit"
        case .verificationFailed: "verification-failed"
        case .unsupportedHost: "unsupported-host"
        case .otherConsoleUser: "other-console-user"
        case .mediaPathFailed: "media-path-failed"
        case .sessionBusy(.otherWindow): "session-busy-other-window"
        case .sessionBusy(.previousClosing): "session-busy-previous-closing"
        case .connectionClosed: "connection-closed"
        case .other: "other"
        }
    }

    var message: String {
        switch self {
        case .cancelled:
            String(localized: "The connection was cancelled.")
        case .localNetworkDenied:
            String(localized: "Vicinia can't use the local network. Allow Local Network access for Vicinia in Settings › Privacy & Security › Local Network, then connect again.")
        case .resolutionFailed:
            String(localized: "The Mac's name could not be found. Check the name, or use the Mac's IP address.")
        case .unreachable:
            String(localized: "The Mac could not be reached. Check that it is turned on and reachable from this device, and that Screen Sharing is on.")
        case .timedOut:
            String(localized: "The Mac did not respond in time.")
        case .authenticationFailed:
            String(localized: "The Mac did not accept the user name or password.")
        case .identityMismatch(beforeSignIn: true):
            String(localized: "This Mac's identity does not match the one saved for this address, so Vicinia stopped before signing in. If the Mac was reinstalled or the address now belongs to another Mac, forget the saved identity, then connect again.")
        case .identityMismatch(beforeSignIn: false):
            String(localized: "Another identity was saved for this address while Vicinia was signing in, so the session was closed.")
        case .verificationFailed:
            String(localized: "Vicinia could not verify the connection to the Mac, so it was closed.")
        case .unsupportedHost:
            String(localized: "This Mac does not offer a screen sharing session that Vicinia supports.")
        case .otherConsoleUser:
            String(localized: "Another user is logged in at the Mac. Vicinia can't connect while another user is logged in.")
        case .mediaPathFailed:
            String(localized: "The Mac's video could not be received. Close the session and connect again.")
        case .sessionBusy(.otherWindow):
            String(localized: "Another Mac session is open in another window. Close it there before connecting here.")
        case .sessionBusy(.previousClosing):
            String(localized: "The previous Mac session is still closing. Try again in a moment.")
        case .connectionClosed:
            String(localized: "The connection to the Mac was closed.")
        case .other:
            String(localized: "The connection to the Mac ended unexpectedly.")
        }
    }
}
