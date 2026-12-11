// Vicinia — a password the person asked to save, from Connect until its
// session's first desktop. It is a second copy, apart from the one the
// session signs in with, and write-only: it can be stored once or wiped,
// never handed to a session, never used to reconnect. It is stored only once
// the Mac accepted the password and its first desktop appeared, while the
// session that proved it still holds and the Mac is saved as it was. A write
// that completes after any of that changed is deleted again: exactly the
// item written. A new Mac is saved with its password in one change.
// SPDX-License-Identifier: MIT

import Foundation

@MainActor
final class PendingCredentialSave {
    enum Outcome: Equatable, Sendable {
        /// Stored under this reference and attached to the profile, on disk.
        case saved(String)
        /// Nothing was written: wiped, the session no longer holds, or the write failed.
        case notSaved
        /// Written, then deleted again; the status of that deletion.
        case withdrawn(String, OSStatus)
    }

    /// The profile the session saves to (an existing Mac, or a new one).
    let binding: ProfileBinding
    private let credentials: CredentialStore
    private var secret: SecretBytes?

    init(_ secret: SecretBytes, binding: ProfileBinding, credentials: CredentialStore) {
        self.secret = secret
        self.binding = binding
        self.credentials = credentials
    }

    var isWiped: Bool { secret == nil }

    func wipe() {
        secret?.wipe()
        secret = nil
    }

    /// At the session's first desktop. `session` tells whether the session
    /// still holds (not closed, still the one session, protected data
    /// available); it is asked before the write and again after it.
    func save(session: @MainActor () -> Bool) async -> Outcome {
        guard session(), let secret else {
            wipe()
            return .notSaved
        }
        self.secret = nil                                       // consumed for storage
        let reference = UUID().uuidString
        guard await credentials.add(secret, as: reference) == errSecSuccess else { return .notSaved }
        if session(), await binding.attachCredential(reference) { return .saved(reference) }
        return .withdrawn(reference, await credentials.delete(reference))
    }
}
