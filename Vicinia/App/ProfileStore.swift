// Vicinia — saved Mac connection profiles and their per-Mac preferences:
// a versioned JSON document written atomically in Application Support (never
// in Documents). Profiles hold non-secret data only: no password, key or
// trust material is stored here; a saved password is referred to by an opaque
// random reference to its Keychain item, which belongs to one profile only.
// A reference a profile stops using (its address or account changed, it was
// forgotten or the profile removed) is deleted from the Keychain only once
// that change is known to be on disk. A saved password the Mac refused stays
// recorded as in use, in the document too, until its Keychain item is known
// to be deleted. Resolving or saving a profile never touches
// the host-key pin store; only removing the last profile that uses a saved
// identity, once the removal is on disk, or an explicit repair, forgets that
// identity, as confirmed. A profile stays in the document, and so in every
// check, until its removal is known to be on disk; an identity a profile
// stopped using cannot be forgotten by a repair until that change is too.
// SPDX-License-Identifier: MIT

import Foundation
import Observation

/// The logical endpoint as entered; it is resolved at connection time and
/// never identifies a Mac by itself.
struct ConnectionEndpoint: Codable, Hashable, Sendable {
    var host: String
    var port: UInt16
}

struct AudioPreference: Codable, Hashable, Sendable {
    var enabled: Bool
}

/// Display settings use a nested record in the profile schema.
struct DisplayPreference: Codable, Hashable, Sendable {
    enum Profile: String, Codable, Sendable { case retina, moreSpace }
    var profile: Profile
}

struct PointerPreference: Codable, Hashable, Sendable {
    enum Mode: String, Codable, Sendable { case trackpad, direct }
    var mode: Mode
}

/// How far the pointer travels for a relative movement that Vicinia turns
/// into pointer motion itself: a finger in Trackpad mode and a locked mouse,
/// whose movement the system reports raw. A pointing device that moves the
/// system's own pointer follows the system's tracking speed instead.
struct TrackingPreference: Codable, Hashable, Sendable {
    enum Speed: String, Codable, Sendable {
        case slow, normal, fast
        /// Normal is exactly 1: the movement as it always was.
        var gain: CGFloat {
            switch self {
            case .slow: 0.5
            case .normal: 1
            case .fast: 2
            }
        }
    }
    var speed: Speed
}

struct ClipboardPreference: Codable, Hashable, Sendable {
    var automaticSync: Bool
}

/// How a Mac is reached. It is chosen for one Mac at a time, never for every
/// Mac: not set means Local Network.
struct ConnectionPreference: Codable, Hashable, Sendable {
    var mode: ConnectionMode
}

/// Per-Mac preferences. `nil` means never set: the global default applies,
/// and without one the feature's default.
struct ProfilePreferences: Codable, Equatable, Sendable {
    var audio: AudioPreference?
    var display: DisplayPreference?
    var pointer: PointerPreference?
    /// Not set, as in every document saved before it existed, means Normal.
    var tracking: TrackingPreference?
    var clipboard: ClipboardPreference?
    var connection: ConnectionPreference?

    /// This profile's choices, each one falling back to `defaults`. The same
    /// merge keeps a Mac's saved choices when a session saves some of them,
    /// which is why the connection is carried along; a session takes its
    /// connection from the Mac's own preferences only.
    func resolved(over defaults: ProfilePreferences) -> ProfilePreferences {
        ProfilePreferences(audio: audio ?? defaults.audio, display: display ?? defaults.display,
                           pointer: pointer ?? defaults.pointer, tracking: tracking ?? defaults.tracking,
                           clipboard: clipboard ?? defaults.clipboard,
                           connection: connection ?? defaults.connection)
    }

    /// The video stream a session of this Mac asks for.
    var connectionMode: ConnectionMode { connection?.mode ?? .localNetwork }
}

/// A saved Mac connection with optional per-feature settings.
struct ConnectionProfile: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var name: String?
    var endpoint: ConnectionEndpoint
    var username: String?
    /// Reference to a Keychain item, never the secret itself.
    var credentialReference: String?
    /// Association with an accepted host-key pin; the pin itself stays in the pin store.
    var hostTrustIdentifier: String?
    var lastSuccessfulConnection: Date?
    var preferences: ProfilePreferences
    let created: Date
}

struct ProfileDocument: Codable, Equatable, Sendable {
    /// 2 added `defaults`. Earlier Vicinia versions keep a schema 2 document
    /// unchanged and do not save changes to it.
    static let currentSchema = 2
    var schemaVersion = ProfileDocument.currentSchema
    var profiles: [ConnectionProfile] = []
    /// The V1 `host`/`user` defaults were adopted (once).
    var migratedLegacyDefaults = false
    /// Preferences for every Mac whose profile does not set its own.
    var defaults = ProfilePreferences()
    /// The saved password a connection is signing in with, written before it
    /// is read. It is cleared once the Mac accepted it or the attempt ended
    /// without an answer; one the Mac refused stays here until its Keychain
    /// item is known to be deleted. One found here at launch was never
    /// answered for, or was refused and not deleted yet: it is not used
    /// again, and its item is deleted.
    var credentialInUse: String?
}

extension ProfileDocument {
    /// Schema 1 has no `defaults`: none are set.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        profiles = try c.decode([ConnectionProfile].self, forKey: .profiles)
        migratedLegacyDefaults = try c.decode(Bool.self, forKey: .migratedLegacyDefaults)
        defaults = try c.decodeIfPresent(ProfilePreferences.self, forKey: .defaults) ?? ProfilePreferences()
        credentialInUse = try c.decodeIfPresent(String.self, forKey: .credentialInUse)
    }
}

/// The profile a live session belongs to: its identity, the preference
/// snapshot taken at connection time, and writers that can change only this
/// profile's record, and only while it still names the endpoint and account
/// the session connected to (a rename does not matter).
struct ProfileBinding: Sendable {
    let profileID: UUID
    let preferences: ProfilePreferences
    /// The global defaults at connection time; `preferences` wins where set.
    var defaults = ProfilePreferences()
    /// Saves the preferences the session set (each non-nil one) for this
    /// profile only; the others stay as they are saved.
    let save: @MainActor @Sendable (ProfilePreferences) -> Void
    /// The first desktop of a session was presented: saves a new profile, and
    /// records the access and the trust association of an unchanged endpoint.
    let recordSuccessfulConnection: @MainActor @Sendable () -> Void
    /// A new profile, saved only at its session's first desktop.
    var isNew = false
    /// false: a Mac the person chose not to save; nothing reconnects to it.
    var isSaved = true
    /// At the first desktop, once `reference` holds the password the person
    /// asked to save: attaches it to the saved profile, or saves the new
    /// profile with it (and the access recorded) in one change. True once on
    /// disk; when false, nothing written refers to it.
    var attachCredential: @MainActor @Sendable (String) async -> Bool = { _ in false }
    /// The profile is saved now and still names the endpoint and account this
    /// binding was made for (a rename does not matter).
    var isCurrent: @MainActor @Sendable () -> Bool = { false }
}

@MainActor
@Observable
final class ProfileStore {
    enum LoadIssue: Equatable, Sendable {
        /// The file could not be decoded; it was kept under `setAsideName`.
        case unreadable(setAsideName: String?)
        /// Written by a newer Vicinia: kept untouched, changes stay in memory.
        case newerSchema(Int)
    }

    enum ChangeError: Error, Equatable, Sendable {
        case notFound
        /// Another profile has this endpoint and account.
        case duplicate(UUID)
        /// A session of this profile is open or still closing, or its removal is being saved.
        case inUse
        /// The saved Macs are read-only (written by a newer Vicinia, or could not be set aside).
        case readOnly
    }

    /// What removing a profile did to the saved identity it used.
    enum IdentityOutcome: Equatable, Sendable {
        /// None was saved.
        case none
        /// Kept: other profiles use it.
        case kept(sharedWith: Int)
        case forgotten
        /// Kept: it could not be read or deleted, or it changed, gained a user
        /// or was taken by a session while the removal was saved.
        case retained
    }

    /// Removing one profile, as shown to the person before they confirm; the
    /// removal happens only while all of it still holds.
    struct RemovalConfirmation: Equatable, Sendable {
        let profileID: UUID
        let endpoint: ConnectionEndpoint
        let username: String?
        /// The identity recorded for the profile; it can differ from the one its address names.
        let recordedTrust: String?
        /// Saved identities that only this profile uses, with the fingerprint
        /// shown: forgotten with it.
        let forgets: [String: String]
        /// Identities it uses that other saved profiles use too: kept.
        let shared: [String: Set<UUID>]
        /// Identities that could not be read: kept.
        let unreadable: Set<String>

        /// The confirmation must say that the Mac's saved identity is forgotten too.
        var forgetsIdentity: Bool { !forgets.isEmpty }
    }

    /// Why a profile was not removed; nothing changed.
    enum RemovalRefusal: Error, Equatable, Sendable {
        case notFound
        /// A session of this profile, or one that uses the identity it would
        /// forget, is reserved, connecting, open or closing; or another removal
        /// is being saved.
        case inUse
        /// The saved Macs are read-only or could not be read reliably.
        case unavailable
        /// The profile, its identity or the profiles that share it changed
        /// after the confirmation was shown.
        case changed
        /// The change could not be saved: the profile and its identity are kept.
        case notSaved
    }

    /// Forgetting one endpoint's saved identity, as shown to the person.
    struct IdentityRepair: Equatable, Sendable {
        let endpoint: ConnectionEndpoint
        let trustIdentifier: String
        /// Saved profiles that use this identity: by their address, or by the
        /// identity recorded for them.
        let profiles: Set<UUID>
        /// The saved fingerprint the confirmation was shown for.
        let fingerprint: String
    }

    /// Why an identity was not forgotten; nothing changed.
    enum RepairRefusal: Error, Equatable, Sendable {
        /// No identity is saved for the address.
        case nothingSaved
        /// A session for the address is reserved, connecting, open or closing,
        /// the removal of a profile that uses the identity is being saved, or
        /// a change that stopped a profile using it is still being saved.
        case inUse
        /// The saved connections could not be read reliably, or a change that
        /// stopped a profile using the identity could not be saved, so the file
        /// may still say the profile uses it.
        case unavailable
        /// The identity, or the connections that use it, changed after the
        /// confirmation was shown.
        case changed
        /// The Keychain could not be read, or the identity could not be deleted; it is kept.
        case failed
    }

    /// The host-key pin store, replaceable in tests.
    struct PinAccess: Sendable {
        var pinned: @Sendable (String) throws -> String?
        var forget: @Sendable (String) throws -> Void
        static let keychain = PinAccess(pinned: { try HostKeyPinStore.pinned(host: $0) },
                                        forget: { try HostKeyPinStore.forget(host: $0) })
    }

    /// An unsaved profile, until its session presents a desktop.
    @MainActor private final class Draft {
        var profile: ConnectionProfile?
        init(_ profile: ConnectionProfile?) { self.profile = profile }
    }

    private(set) var document = ProfileDocument()
    private(set) var loadIssue: LoadIssue?
    private(set) var lastWriteError: String?
    @ObservationIgnored let fileURL: URL
    @ObservationIgnored private let readOnly: Bool
    @ObservationIgnored private let writes: DispatchQueue
    @ObservationIgnored private let write: @Sendable (Data, URL) throws -> Void
    @ObservationIgnored private let inUse: @MainActor (UUID) -> Bool
    @ObservationIgnored private let ownsTrust: @MainActor (String) -> Bool
    @ObservationIgnored private let pins: PinAccess
    /// Deletes the Keychain item of a reference no saved profile uses any
    /// more; true only when it is known to be gone.
    @ObservationIgnored private let purgeCredential: @MainActor (String) async -> Bool
    /// Revokes the intent to reconnect a session of a profile whose endpoint,
    /// account or saved password changed, or that is being removed.
    @ObservationIgnored private let revokeResume: @MainActor (UUID) -> Void
    /// Deletes the stored preview of a profile that was removed, that names
    /// another Mac or account now, or whose Mac's saved identity was forgotten.
    @ObservationIgnored private let revokePreview: @MainActor (UUID) -> Void
    /// References a profile in `document` stopped using, each with the first
    /// write whose snapshot includes that change: the item is deleted once a
    /// write from that one on succeeds, never earlier (the file may still
    /// refer to it until then).
    @ObservationIgnored private var pendingPurge: [String: UInt64] = [:]
    /// Removed in this run: never saved again by a session that still refers to it.
    @ObservationIgnored private var removed: Set<UUID> = []
    /// The removal being written, until its write has settled (one at a time),
    /// with the identities its profile uses: by its address and as recorded.
    @ObservationIgnored private var removing: (profile: UUID, trust: Set<String>)?
    /// A change made while a removal was being written: the document is written
    /// once that write has settled, never as a competing snapshot meanwhile.
    @ObservationIgnored private var deferredWrite = false
    /// Identities a profile in `document` stopped using (another address, or
    /// another recorded identity) while the file may still say it uses them.
    /// Each maps to the first write whose snapshot includes that change; it
    /// stays until a write from that one on succeeds, so neither an earlier
    /// write nor a failed or unknown outcome settles it, and until then no
    /// repair forgets the identity. Kept in memory only: a restart reads the
    /// file, and every identity it may name was kept meanwhile.
    @ObservationIgnored private var unsettledTrust: [String: UInt64] = [:]
    /// Write order: the outcome of a write is reported only if no later write
    /// has reported first, so `lastWriteError` tells the newest outcome.
    @ObservationIgnored private var writeSequence: UInt64 = 0
    @ObservationIgnored private var reportedSequence: UInt64 = 0

    static var defaultDirectory: URL { URL.applicationSupportDirectory.appending(path: "Profiles") }
    static let shared = ProfileStore(directory: defaultDirectory, legacyDefaults: .standard)

    /// Loads synchronously (a few kilobytes). An unreadable file is set aside,
    /// not overwritten; a newer schema is never written back.
    init(directory: URL, legacyDefaults: UserDefaults?, now: Date = Date(),
         write: @escaping @Sendable (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) },
         inUse: @escaping @MainActor (UUID) -> Bool = { LiveSessionSlot.shared.isInUse($0) },
         ownsTrust: @escaping @MainActor (String) -> Bool = { LiveSessionSlot.shared.ownsTrust($0) },
         pins: PinAccess = .keychain,
         purgeCredential: @escaping @MainActor (String) async -> Bool = { await CredentialStore.shared.purge(reference: $0) },
         revokeResume: @escaping @MainActor (UUID) -> Void = { LiveSessionSlot.shared.revokeResume(profile: $0) },
         revokePreview: @escaping @MainActor (UUID) -> Void = { MacPreviewStore.shared.revoke($0) }) {
        fileURL = directory.appending(path: "profiles.json")
        writes = DispatchQueue(label: "it.danielebufarini.vicinia.profiles", qos: .utility)
        self.write = write
        self.inUse = inUse
        self.ownsTrust = ownsTrust
        self.pins = pins
        self.purgeCredential = purgeCredential
        self.revokeResume = revokeResume
        self.revokePreview = revokePreview
        let fm = FileManager.default
        var readOnly = false
        if fm.fileExists(atPath: fileURL.path(percentEncoded: false)) {
            switch (try? Data(contentsOf: fileURL)).map(Self.decode) ?? .failure(.unreadable) {
            case .success(var doc):
                doc.schemaVersion = ProfileDocument.currentSchema        // written as such with the next change
                document = doc
            case .failure(.newerSchema(let version)):
                loadIssue = .newerSchema(version)
                readOnly = true
            case .failure(.unreadable):
                let aside = "profiles-unreadable-\(Self.stamp(now))-\(UUID().uuidString).json"
                let moved = (try? fm.moveItem(at: fileURL, to: directory.appending(path: aside))) != nil
                loadIssue = .unreadable(setAsideName: moved ? aside : nil)
                readOnly = !moved                       // never overwrite data that could not be kept
            }
        }
        self.readOnly = readOnly
        if !readOnly, !document.migratedLegacyDefaults { migrateLegacyDefaults(legacyDefaults) }
        if !readOnly, let unanswered = document.credentialInUse {
            // The run that began this use ended before the Mac's answer was recorded, or before
            // the item of a password the Mac refused was known to be deleted. The use stays
            // recorded until the item is gone, so each launch tries again.
            for i in document.profiles.indices where document.profiles[i].credentialReference == unanswered {
                document.profiles[i].credentialReference = nil
            }
            release(unanswered)
            persist()
        }
    }

    enum DecodeFailure: Error { case unreadable, newerSchema(Int) }

    nonisolated static func decode(_ data: Data) -> Result<ProfileDocument, DecodeFailure> {
        struct Version: Decodable { let schemaVersion: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: data) else { return .failure(.unreadable) }
        guard version.schemaVersion > 0 else { return .failure(.unreadable) }
        guard version.schemaVersion <= ProfileDocument.currentSchema else { return .failure(.newerSchema(version.schemaVersion)) }
        guard let doc = try? Self.decoder.decode(ProfileDocument.self, from: data) else { return .failure(.unreadable) }
        return .success(doc)
    }

    private nonisolated static var decoder: JSONDecoder {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }

    private nonisolated static var encoder: JSONEncoder {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e
    }

    private static func stamp(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date).replacingOccurrences(of: ":", with: "")
    }

    /// V1 kept only the last `host` and `user`. They become one profile, with
    /// no credential and no trust association; the defaults themselves stay.
    private func migrateLegacyDefaults(_ defaults: UserDefaults?) {
        document.migratedLegacyDefaults = true
        if let host = defaults?.string(forKey: "host"), !host.isEmpty {
            let user = defaults?.string(forKey: "user")
            let endpoint = (try? ConnectionEndpoint.parse(host).get()) ?? ConnectionEndpoint(host: host, port: ConnectionEndpoint.defaultPort)
            document.profiles.append(ConnectionProfile(
                id: UUID(), name: nil, endpoint: endpoint,
                username: user?.isEmpty == false ? user : nil, credentialReference: nil, hostTrustIdentifier: nil,
                lastSuccessfulConnection: nil, preferences: ProfilePreferences(), created: Date()))
        }
        persist()
    }

    func profile(_ id: UUID) -> ConnectionProfile? { document.profiles.first { $0.id == id } }

    private func index(_ id: UUID) -> Int? { document.profiles.firstIndex { $0.id == id } }

    private static func account(_ username: String?) -> String? { username?.isEmpty == false ? username : nil }

    private func duplicate(of endpoint: ConnectionEndpoint, _ account: String?, except id: UUID? = nil) -> UUID? {
        document.profiles.first { $0.id != id && $0.endpoint == endpoint && $0.username == account }?.id
    }

    /// Explicit changes are refused rather than kept only in memory.
    var isReadOnly: Bool { readOnly }

    /// The removal of this profile is being written: it is not edited, renamed
    /// or connected to meanwhile.
    func isRemoving(_ id: UUID) -> Bool { removing?.profile == id }

    /// Saves a new profile at once (explicit creation).
    func create(name: String? = nil, endpoint: ConnectionEndpoint, username: String?) -> Result<UUID, ChangeError> {
        guard !readOnly else { return .failure(.readOnly) }
        let account = Self.account(username)
        if let other = duplicate(of: endpoint, account) { return .failure(.duplicate(other)) }
        let profile = ConnectionProfile(
            id: UUID(), name: name, endpoint: endpoint, username: account, credentialReference: nil,
            hostTrustIdentifier: nil, lastSuccessfulConnection: nil, preferences: ProfilePreferences(), created: Date())
        document.profiles.append(profile)
        persist()
        return .success(profile.id)
    }

    func rename(_ id: UUID, to name: String?) -> Result<Void, ChangeError> {
        guard !readOnly else { return .failure(.readOnly) }
        guard let i = index(id) else { return .failure(.notFound) }
        guard !isRemoving(id) else { return .failure(.inUse) }
        document.profiles[i].name = name
        persist()
        return .success(())
    }

    /// Changes where a profile connects. Trust never moves with it: a changed
    /// endpoint drops the trust association.
    func edit(_ id: UUID, endpoint: ConnectionEndpoint, username: String?) -> Result<Void, ChangeError> {
        guard !readOnly else { return .failure(.readOnly) }
        guard let i = index(id) else { return .failure(.notFound) }
        guard !isRemoving(id) else { return .failure(.inUse) }
        let account = Self.account(username)
        if let other = duplicate(of: endpoint, account, except: id) { return .failure(.duplicate(other)) }
        let before = document.profiles[i]
        // A session of this Mac left to reconnect on return no longer does.
        // Nor is its preview kept: it pictured the Mac and account it named until now.
        if before.endpoint != endpoint || before.username != account {
            revokeResume(id)
            revokePreview(id)
        }
        if before.endpoint != endpoint { document.profiles[i].hostTrustIdentifier = nil }
        // A saved password belongs to the Mac and account it was proved for.
        if before.endpoint != endpoint || before.username != account, let reference = before.credentialReference {
            document.profiles[i].credentialReference = nil
            release(reference)
        }
        document.profiles[i].endpoint = endpoint
        document.profiles[i].username = account
        unsettle(before, document.profiles[i])
        persist()
        return .success(())
    }

    /// One profile's own preferences, as chosen in its editor (nil: Default).
    func setPreferences(_ id: UUID, _ preferences: ProfilePreferences) -> Result<Void, ChangeError> {
        guard !readOnly else { return .failure(.readOnly) }
        guard let i = index(id) else { return .failure(.notFound) }
        guard !isRemoving(id) else { return .failure(.inUse) }
        document.profiles[i].preferences = preferences
        persist()
        return .success(())
    }

    /// Preferences for every Mac whose profile does not set its own; never
    /// copied into profiles.
    func setDefaults(_ defaults: ProfilePreferences) -> Result<Void, ChangeError> {
        guard !readOnly else { return .failure(.readOnly) }
        document.defaults = defaults
        persist()
        return .success(())
    }

    /// What removing a profile would do, to show before it is confirmed:
    /// each identity it uses (the one its address names and the one recorded
    /// for it) is kept while another saved profile uses it, and is otherwise
    /// forgotten with it. Refused while a session of the profile, or one that
    /// uses an identity it would forget, is reserved, connecting, open or
    /// closing, while another removal is being written, and while the saved
    /// Macs are read-only or unreliable. A Keychain that cannot be read keeps
    /// the identity.
    func removal(of id: UUID) -> Result<RemovalConfirmation, RemovalRefusal> {
        guard loadIssue == nil, !readOnly else { return .failure(.unavailable) }
        guard let profile = profile(id) else { return .failure(.notFound) }
        guard removing == nil, !inUse(id) else { return .failure(.inUse) }
        var forgets: [String: String] = [:], shared: [String: Set<UUID>] = [:], unreadable: Set<String> = []
        for trustID in Set([HostTrust.identifier(for: profile.endpoint), profile.hostTrustIdentifier].compactMap(\.self)) {
            let others = references(to: trustID).subtracting([id])
            if !others.isEmpty { shared[trustID] = others; continue }
            guard !ownsTrust(trustID) else { return .failure(.inUse) }
            do {
                if let saved = try pins.pinned(trustID) { forgets[trustID] = saved }
            } catch {
                unreadable.insert(trustID)
            }
        }
        return .success(RemovalConfirmation(
            profileID: id, endpoint: profile.endpoint, username: profile.username, recordedTrust: profile.hostTrustIdentifier,
            forgets: forgets, shared: shared, unreadable: unreadable))
    }

    /// Removes the profile exactly as `confirmation` showed it. Refused, with
    /// nothing changed, unless what `removal(of:)` shows now is the same.
    ///
    /// The document without the profile is written to disk first, while the
    /// profile stays in `document`: every check made meanwhile still sees it
    /// (duplicates, the profiles that use an identity), its removal is the only
    /// one under way, it cannot be edited or connected to, its identities
    /// cannot be forgotten by a repair, and other changes are kept in memory
    /// and written only once the write has settled, so no other snapshot can
    /// drop or bring back a profile meanwhile.
    ///
    /// If the write fails, or its outcome is unknown, the profile never left,
    /// the document is written again and no identity is touched
    /// (`.notSaved`). Otherwise the profile leaves `document` and, in the same
    /// main-actor turn, each identity in `forgets` is deleted, only if no
    /// saved profile uses it, no session owns it and it is still the one
    /// shown; otherwise it is kept (`.retained`), as it is if the delete fails
    /// or another identity of the profile could not be read. A removed
    /// profile is never saved again by a session that still refers to it.
    func remove(_ confirmation: RemovalConfirmation) async -> Result<IdentityOutcome, RemovalRefusal> {
        let id = confirmation.profileID
        switch removal(of: id) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let current): guard current == confirmation else { return .failure(.changed) }
        }
        guard let i = index(id) else { return .failure(.notFound) }
        var next = document
        next.profiles.remove(at: i)
        removing = (id, Set([HostTrust.identifier(for: confirmation.endpoint), confirmation.recordedTrust].compactMap(\.self)))
        revokeResume(id)
        let stored = await persistNow(next)
        removing = nil
        guard stored else {
            // The file may hold either version: the document as it is now (with the profile and
            // every change made meanwhile) is written again. No identity is touched.
            deferredWrite = false
            persist()
            return .failure(.notSaved)
        }
        let credential = document.profiles.first { $0.id == id }?.credentialReference
        document.profiles.removeAll { $0.id == id }
        removed.insert(id)
        revokePreview(id)
        if let credential { Task { await purge(credential) } }            // the file no longer refers to it
        // From the write's completion to the deletes, one main-actor turn: no session is admitted
        // and no profile changes meanwhile. The file now holds `next`, written after every earlier
        // change, in which no profile uses an identity in `forgets` (that is how it was shown);
        // a profile that took one up since is in `document`. So an identity in `forgets` that no
        // profile in `document` uses is used by none, on disk either.
        var forgotten = 0
        for (trustID, fingerprint) in confirmation.forgets
        where references(to: trustID).isEmpty && !ownsTrust(trustID) && (try? pins.pinned(trustID)) == fingerprint {
            if (try? pins.forget(trustID)) != nil { forgotten += 1 }
        }
        if deferredWrite {
            deferredWrite = false
            persist()
        }
        if !confirmation.forgets.isEmpty {
            let all = forgotten == confirmation.forgets.count && confirmation.unreadable.isEmpty
            return .success(all ? .forgotten : .retained)
        }
        if !confirmation.unreadable.isEmpty { return .success(.retained) }
        let sharing = confirmation.shared.values.reduce(into: Set<UUID>()) { $0.formUnion($1) }
        return .success(sharing.isEmpty ? .none : .kept(sharedWith: sharing.count))
    }

    /// The saved identity of `endpoint` and the profiles that use it, to show
    /// before it is forgotten. Refused when there is nothing to forget, when a
    /// session for it is under way or the removal of a profile that uses it is
    /// being written, when a profile stopped using it in a change not known to
    /// be on disk (the list would leave that profile out), or when the saved
    /// connections or the identity cannot be read reliably.
    func identityRepair(for endpoint: ConnectionEndpoint) -> Result<IdentityRepair, RepairRefusal> {
        let trustID = HostTrust.identifier(for: endpoint)
        guard loadIssue == nil else { return .failure(.unavailable) }
        guard !ownsTrust(trustID), !removalUses(trustID) else { return .failure(.inUse) }
        let saved: String?
        do { saved = try pins.pinned(trustID) } catch { return .failure(.failed) }
        guard let saved else { return .failure(.nothingSaved) }
        if let refusal = unsettledRefusal(trustID) { return .failure(refusal) }
        return .success(IdentityRepair(endpoint: endpoint, trustIdentifier: trustID,
                                       profiles: references(to: trustID), fingerprint: saved))
    }

    /// Forgets exactly the identity in `repair`, as the person confirmed it,
    /// and nothing else; nothing reconnects. Refused, with nothing changed,
    /// when a session for it is reserved, connecting, open or closing, when the
    /// removal of a profile that uses it is being written, when a profile
    /// stopped using it in a change not known to be on disk (also after the
    /// confirmation was shown), when the saved connections cannot be read
    /// reliably, or when the identity or the connections that use it are no
    /// longer what the confirmation showed.
    /// Everything happens in one main-actor turn: no session is admitted and
    /// no profile changes between the checks and the delete, and only a
    /// session that owns the identity can save it.
    func forget(_ repair: IdentityRepair) -> Result<Void, RepairRefusal> {
        let trustID = repair.trustIdentifier
        guard loadIssue == nil else { return .failure(.unavailable) }
        guard !ownsTrust(trustID), !removalUses(trustID) else { return .failure(.inUse) }
        guard references(to: trustID) == repair.profiles else { return .failure(.changed) }
        let current: String?
        do { current = try pins.pinned(trustID) } catch { return .failure(.failed) }
        guard let current else { return .failure(.nothingSaved) }
        guard current == repair.fingerprint else { return .failure(.changed) }
        if let refusal = unsettledRefusal(trustID) { return .failure(refusal) }
        guard (try? pins.forget(trustID)) != nil else { return .failure(.failed) }
        // A preview pictured the Mac this identity stood for.
        for id in repair.profiles { revokePreview(id) }
        var changed = false
        for i in document.profiles.indices where document.profiles[i].hostTrustIdentifier == repair.trustIdentifier {
            let before = document.profiles[i]
            document.profiles[i].hostTrustIdentifier = nil
            unsettle(before, document.profiles[i])
            changed = true
        }
        if changed { persist() }
        return .success(())
    }

    /// The profile whose removal is being written uses `trustID`.
    private func removalUses(_ trustID: String) -> Bool { removing?.trust.contains(trustID) == true }

    /// The identities `profile` uses: the one its address names and the one recorded for it.
    private static func trust(of profile: ConnectionProfile) -> Set<String> {
        Set([HostTrust.identifier(for: profile.endpoint), profile.hostTrustIdentifier].compactMap(\.self))
    }

    /// A saved profile changed from `before` to `after` in `document`, not on
    /// disk yet: every identity it no longer uses stays unsettled until the
    /// first write queued from now on, which includes the change, or a later
    /// one succeeds. A repeated change moves that write later, never earlier.
    private func unsettle(_ before: ConnectionProfile, _ after: ConnectionProfile) {
        for trustID in Self.trust(of: before).subtracting(Self.trust(of: after)) {
            unsettledTrust[trustID] = writeSequence + 1
        }
    }

    /// Why `trustID` cannot be forgotten now, because a profile stopped using
    /// it in a change not known to be on disk: `.inUse` while the write that
    /// includes the change waits for a removal or the newest write is still
    /// under way, `.unavailable` once the newest write reported without any
    /// write from that one on having succeeded. Nil when nothing is unsettled.
    private func unsettledRefusal(_ trustID: String) -> RepairRefusal? {
        guard let first = unsettledTrust[trustID] else { return nil }
        return writeSequence < first || reportedSequence < writeSequence ? .inUse : .unavailable
    }

    /// Profiles that use `trustID`: by their address or by their recorded identity.
    private func references(to trustID: String) -> Set<UUID> {
        Set(document.profiles.filter { HostTrust.identifier(for: $0.endpoint) == trustID || $0.hostTrustIdentifier == trustID }.map(\.id))
    }

    // MARK: saved passwords

    /// The reference of `id`'s saved password, only while no other saved
    /// profile refers to the same item (a password is never shared; a
    /// duplicate makes both ineligible).
    func savedCredential(of id: UUID) -> String? {
        guard let reference = profile(id)?.credentialReference,
              document.profiles.filter({ $0.credentialReference == reference }).count == 1 else { return nil }
        return reference
    }

    /// The reference stopped being used by a change of `document` not on disk
    /// yet: its item is deleted once a write that includes the change succeeds.
    private func release(_ reference: String) {
        pendingPurge[reference] = writeSequence + 1
    }

    /// Attaches a password just saved as `reference` to the profile, while it
    /// still names the endpoint and account the session proved it for, and
    /// writes the change; true only when it is known to be on disk. A
    /// password it replaces is deleted once that write succeeded. On false,
    /// nothing changed in the document and the caller deletes the new item.
    func attachCredential(_ reference: String, to id: UUID, endpoint: ConnectionEndpoint, account: String?) async -> Bool {
        guard !readOnly, removing == nil, !removed.contains(id), let i = index(id), names(i, endpoint, account) else { return false }
        let previous = document.profiles[i].credentialReference
        document.profiles[i].credentialReference = reference
        revokeResume(id)
        if let previous { release(previous) }
        guard await persistNow(document) else {
            // The file may hold either version; this one never refers to the new item.
            if let j = index(id), document.profiles[j].credentialReference == reference {
                document.profiles[j].credentialReference = previous
                if let previous { pendingPurge[previous] = nil }
                persist()
            }
            return false
        }
        return true
    }

    /// Records on disk that `reference` is about to sign in, before it is
    /// read. False (it is then not used) when that cannot be written or
    /// another use is open.
    func beginCredentialUse(_ reference: String) async -> Bool {
        guard !readOnly, removing == nil, document.credentialInUse == nil else { return false }
        document.credentialInUse = reference
        guard await persistNow(document) else {
            // The file may hold either version; this one never used it.
            if document.credentialInUse == reference {
                document.credentialInUse = nil
                persist()
            }
            return false
        }
        return document.credentialInUse == reference
    }

    /// The use of `reference` ended. `discard`: the Mac refused it, or its
    /// item is gone, so no saved profile refers to it any more, from now on,
    /// and the item is deleted once that is on disk. The use stays recorded,
    /// here and in the file, until the item is known to be gone: a restart
    /// before that discards it again and tries the deletion again, and no
    /// saved password signs in meanwhile, so nothing replaces the record.
    func endCredentialUse(_ reference: String, discard: Bool) {
        guard document.credentialInUse == reference else { return }
        if discard {
            for i in document.profiles.indices where document.profiles[i].credentialReference == reference {
                document.profiles[i].credentialReference = nil
                revokeResume(document.profiles[i].id)
            }
            release(reference)
        } else {
            document.credentialInUse = nil
        }
        persist()
    }

    /// What forgetting a profile's saved password did.
    enum ForgetOutcome: Equatable, Sendable {
        /// No saved profile refers to it, on disk either, and its item is gone.
        case forgotten
        /// No saved profile refers to it, on disk either, but its item could not be deleted.
        case notDeleted
        /// Not referred to in this run only: the change could not be written.
        case notSaved
        /// Nothing changed: none is saved for the profile, or the saved Macs cannot change now.
        case unchanged
    }

    /// Forgets the saved password of one profile, as the person asked: the
    /// reference is cleared at once and written, then the item is deleted.
    /// `.forgotten` only once the item is known to be gone.
    func forgetCredential(of id: UUID) async -> ForgetOutcome {
        guard !readOnly, removing == nil, let i = index(id), let reference = document.profiles[i].credentialReference else { return .unchanged }
        document.profiles[i].credentialReference = nil
        revokeResume(id)
        guard await persistNow(document) else {
            release(reference)                                           // deleted once a later write succeeds
            return .notSaved
        }
        return await purge(reference) ? .forgotten : .notDeleted
    }

    /// Deletes the item of a reference that no saved profile uses any more,
    /// on disk either; true only when it is known to be gone. Only then is
    /// the use recorded for a refused or unanswered password cleared, so a
    /// launch that still finds the record tries again.
    private func purge(_ reference: String) async -> Bool {
        guard await purgeCredential(reference) else { return false }
        if document.credentialInUse == reference {
            document.credentialInUse = nil
            persist()
        }
        return true
    }

    /// A saved profile's session binding; nil once it was removed. It
    /// captures the profile's endpoint and account now.
    func binding(for id: UUID) -> ProfileBinding? {
        profile(id).map { makeBinding($0, draft: nil) }
    }

    /// A new connection's profile: the one with exactly this endpoint and
    /// account name, or a new one (named `name`) that is saved only at its
    /// session's first presented desktop. An existing profile is never edited
    /// or merged here, and trust is never touched.
    func binding(host: String, port: UInt16 = ConnectionEndpoint.defaultPort, username: String,
                 name: String? = nil) -> ProfileBinding {
        let endpoint = ConnectionEndpoint(host: host, port: port)
        let account = Self.account(username)
        if let existing = document.profiles.first(where: { $0.endpoint == endpoint && $0.username == account }) {
            return makeBinding(existing, draft: nil)
        }
        let draft = ConnectionProfile(
            id: UUID(), name: name, endpoint: endpoint, username: account, credentialReference: nil,
            hostTrustIdentifier: nil, lastSuccessfulConnection: nil, preferences: ProfilePreferences(), created: Date())
        return makeBinding(draft, draft: Draft(draft))
    }

    /// A connection the person chose not to save: the global defaults apply
    /// and nothing it does is written.
    func unsavedBinding() -> ProfileBinding {
        ProfileBinding(profileID: UUID(), preferences: ProfilePreferences(), defaults: document.defaults,
                       save: { _ in }, recordSuccessfulConnection: {}, isSaved: false)
    }

    private func makeBinding(_ profile: ConnectionProfile, draft: Draft?) -> ProfileBinding {
        let id = profile.id, endpoint = profile.endpoint, account = profile.username
        return ProfileBinding(
            profileID: id, preferences: profile.preferences, defaults: document.defaults,
            save: { [weak self] preferences in
                self?.update(id, draft, endpoint: endpoint, account: account) { $0.preferences = preferences.resolved(over: $0.preferences) }
            },
            recordSuccessfulConnection: { [weak self] in self?.recordSuccess(id, draft, endpoint: endpoint, account: account) },
            isNew: draft != nil,
            attachCredential: { [weak self] reference in
                await self?.attach(reference, to: id, draft, endpoint: endpoint, account: account) ?? false
            },
            isCurrent: { [weak self] in
                guard let self, !isRemoving(id), let i = index(id) else { return false }
                return names(i, endpoint, account)
            })
    }

    /// See `ProfileBinding.attachCredential`. A new profile is saved (once;
    /// not beside an identical profile saved meanwhile) with the reference,
    /// the access and the trust association in one write.
    private func attach(_ reference: String, to id: UUID, _ draft: Draft?, endpoint: ConnectionEndpoint,
                        account: String?) async -> Bool {
        guard let new = draft?.profile else {
            return await attachCredential(reference, to: id, endpoint: endpoint, account: account)
        }
        guard !readOnly, removing == nil, !removed.contains(id), index(id) == nil,
              duplicate(of: new.endpoint, new.username) == nil else { return false }
        draft?.profile = nil
        var profile = new
        profile.credentialReference = reference
        profile.lastSuccessfulConnection = Date()
        profile.hostTrustIdentifier = HostTrust.identifier(for: endpoint)
        document.profiles.append(profile)
        guard await persistNow(document) else {
            // The file may hold either version; this one keeps the new Mac without the password.
            if let i = index(id), document.profiles[i].credentialReference == reference {
                document.profiles[i].credentialReference = nil
                persist()
            }
            return false
        }
        return true
    }

    /// Whether the saved profile `i` still names the endpoint and account a session captured.
    private func names(_ i: Int, _ endpoint: ConnectionEndpoint, _ account: String?) -> Bool {
        document.profiles[i].endpoint == endpoint && document.profiles[i].username == account
    }

    /// Changes the owned fields of one saved profile, while it still names the
    /// session's endpoint and account, or of the unsaved draft. A missing
    /// profile is never recreated.
    private func update(_ id: UUID, _ draft: Draft?, endpoint: ConnectionEndpoint, account: String?,
                        _ change: (inout ConnectionProfile) -> Void) {
        if let i = index(id) {
            guard names(i, endpoint, account) else { return }          // retargeted: another Mac or account now
            change(&document.profiles[i])
            persist()
        } else if var pending = draft?.profile {
            change(&pending)
            draft?.profile = pending
        }
    }

    /// Saves the draft (once; not beside an identical profile saved
    /// meanwhile), then records the access and the trust association, only
    /// while the profile still names the endpoint and account the session used.
    private func recordSuccess(_ id: UUID, _ draft: Draft?, endpoint: ConnectionEndpoint, account: String?) {
        if let pending = draft?.profile {
            draft?.profile = nil
            if !removed.contains(id), index(id) == nil, duplicate(of: pending.endpoint, pending.username) == nil {
                document.profiles.append(pending)
            }
        }
        guard let i = index(id), names(i, endpoint, account) else { return }
        let before = document.profiles[i]
        document.profiles[i].lastSuccessfulConnection = Date()
        document.profiles[i].hostTrustIdentifier = HostTrust.identifier(for: endpoint)
        unsettle(before, document.profiles[i])                         // a recorded identity it replaced
        persist()
    }

    private nonisolated static let writeFailure = String(localized: "Mac preferences could not be saved.")

    private nonisolated static func store(_ document: ProfileDocument, at url: URL,
                                          _ write: @Sendable (Data, URL) throws -> Void) -> Bool {
        do {
            let data = try encoder.encode(document)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try write(data, url)
            return true
        } catch {
            return false
        }
    }

    /// Queues a write of the document as it is now; while a removal is being
    /// written, the write waits until that one has settled.
    private func persist() {
        guard !readOnly else { return }
        guard removing == nil else { deferredWrite = true; return }
        let url = fileURL, write = self.write, document = self.document
        writeSequence += 1
        let sequence = writeSequence
        writes.async { [weak self] in
            let failure = Self.store(document, at: url, write) ? nil : Self.writeFailure
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.report(failure, of: sequence) } }
        }
    }

    /// Writes `snapshot`, after every write queued before it; true only when
    /// it is known to be on disk.
    private func persistNow(_ snapshot: ProfileDocument) async -> Bool {
        guard !readOnly else { return false }
        let url = fileURL, write = self.write
        writeSequence += 1
        let sequence = writeSequence
        let stored = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            writes.async { c.resume(returning: Self.store(snapshot, at: url, write)) }
        }
        report(stored ? nil : Self.writeFailure, of: sequence)
        return stored
    }

    /// Records the outcome of write `sequence` as the current write status,
    /// unless a later write has already reported its own. A success settles
    /// every change its snapshot includes, whenever it reports.
    func report(_ failure: String?, of sequence: UInt64) {
        if failure == nil {
            unsettledTrust = unsettledTrust.filter { $0.value > sequence }
            let settled = pendingPurge.filter { $0.value <= sequence }.keys
            for reference in settled {
                pendingPurge[reference] = nil
                Task { await purge(reference) }
            }
        }
        guard sequence > reportedSequence else { return }
        reportedSequence = sequence
        lastWriteError = failure
    }

    /// Waits until the writes queued so far, and their reported outcome, are done (tests).
    func flush() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            writes.async { DispatchQueue.main.async { c.resume() } }
        }
    }
}
