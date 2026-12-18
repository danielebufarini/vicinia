// Vicinia — the catalog's sheets: the password for one connection, adding
// and editing a saved Mac (with its own preferences and saved identity),
// reviewing a Mac identity that changed, the defaults for every Mac, and
// setup help. A password is saved only when the person asks, and only once
// the Mac accepted it; identities are forgotten only as confirmed, through
// the profile store.
// SPDX-License-Identifier: MIT

import SwiftUI

// MARK: - Credentials

/// The account and password for one connection. The password is handed to the
/// session as a single-use secret and cleared here. Only when the person turns
/// on Save Password is a second copy kept, to be saved once the Mac accepted
/// it (see `PendingCredentialSave`); Save Password is off by default.
struct CredentialSheet: View {
    let target: ConnectTarget
    /// An unsaved Mac can be saved to My Macs, and a password saved (not while saved Macs are read-only).
    let canSave: Bool
    /// The Mac refused the saved password, which was removed.
    let rejected: Bool
    /// `savePassword`: the copy to save, when the person asked to save it.
    let onConnect: (_ account: String, _ password: SecretBytes, _ save: Bool, _ savePassword: SecretBytes?) -> Void

    @Environment(\.dismiss) private var dismiss
    /// The system already asks for Face ID, Touch ID or the passcode to open Vicinia.
    @Environment(\.isUserAuthenticationEnabled) private var appProtected
    @State private var account: String
    @State private var password = ""
    @State private var save = true
    @State private var savePassword = false
    /// A password can be saved only on a device with a passcode.
    @State private var deviceHasPasscode = false
    @FocusState private var focus: Field?
    private enum Field { case account, password }

    init(target: ConnectTarget, canSave: Bool, rejected: Bool = false,
         onConnect: @escaping (String, SecretBytes, Bool, SecretBytes?) -> Void) {
        self.target = target
        self.canSave = canSave
        self.rejected = rejected
        self.onConnect = onConnect
        _account = State(initialValue: target.account)
    }

    private var isUnsaved: Bool { target.savedID == nil }
    private var trimmedAccount: String { account.trimmingCharacters(in: .whitespaces) }
    private var canConnect: Bool { !trimmedAccount.isEmpty && !password.isEmpty }
    /// Only for a Mac that is saved or will be.
    private var offersSavePassword: Bool { canSave && (!isUnsaved || save) }
    private var savesPassword: Bool { offersSavePassword && deviceHasPasscode && savePassword }

    var body: some View {
        NavigationStack {
            Form {
                if rejected {
                    Section {
                        Label("The saved password was not accepted", systemImage: "exclamationmark.triangle")
                    } footer: {
                        Text("Vicinia removed it. Enter the password to connect.")
                    }
                }
                Section {
                    LabeledContent("Mac", value: target.title)
                    LabeledContent("Address", value: target.address)
                }
                Section {
                    TextField("Account name", text: $account, prompt: Text("macOS account name"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focus, equals: .account)
                        .submitLabel(.next)
                        .onSubmit { focus = .password }
                    SecureField("Password", text: $password)
                        .focused($focus, equals: .password)
                        .submitLabel(.go)
                        .onSubmit(connect)
                } footer: {
                    Text(passwordFooter)
                }
                if isUnsaved, canSave {
                    Section {
                        Toggle("Save to My Macs", isOn: $save)
                    } footer: {
                        Text(savesPassword ? "Saved with its password once the Mac's desktop first appears."
                                           : "Saved once the Mac's desktop first appears, without the password.")
                    }
                }
                if offersSavePassword {
                    Section {
                        Toggle("Save Password", isOn: $savePassword)
                            .disabled(!deviceHasPasscode)
                    } footer: {
                        if let savePasswordFooter { Text(savePasswordFooter) }
                    }
                }
                if target.firstUse {
                    Section {
                        Text("The first time Vicinia connects to a Mac at this address, it saves the identity the Mac presents and checks it on every later connection. If it ever differs, Vicinia stops before sending your account name or password.")
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("Connect")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Connect", action: connect).disabled(!canConnect) }
            }
            .onAppear {
                deviceHasPasscode = CredentialStore.deviceHasPasscode
                focus = trimmedAccount.isEmpty ? .account : .password
            }
        }
    }

    private var passwordFooter: String {
        savesPassword ? String(localized: "Vicinia saves the password on this device once the Mac accepts it.")
                      : String(localized: "The password is used for this connection only.")
    }

    /// Why a password cannot be saved, or, with one being saved and Vicinia
    /// not protected by the system, how to protect it.
    private var savePasswordFooter: String? {
        if !deviceHasPasscode { return String(localized: "To save passwords, set a passcode on this device in Settings.") }
        return savesPassword && !appProtected ? CatalogHelp.appProtection : nil
    }

    private func connect() {
        guard canConnect else { return }
        let secret = SecretBytes(password)
        let copy = savesPassword ? SecretBytes(password) : nil
        password = ""                                   // credential lifetime: until consumed by the sign-in
        onConnect(trimmedAccount, secret, isUnsaved && canSave && save, copy)
    }
}

// MARK: - Add and edit

/// Adding a Mac saves it at once (no connection needed); editing keeps its
/// identity (UUID). A changed address is verified separately: no saved
/// identity moves with it.
struct MacEditor: View {
    /// nil: add a Mac.
    let profileID: UUID?
    /// Saved Macs are read-only: the address entered is connected to without saving.
    let onConnectUnsaved: (_ endpoint: ConnectionEndpoint, _ name: String?, _ account: String?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var port = ""
    @State private var account = ""
    @State private var preferences = ProfilePreferences()
    @State private var original: ConnectionProfile?
    @State private var error: String?
    @State private var loaded = false
    @State private var identity: Result<ProfileStore.IdentityRepair, ProfileStore.RepairRefusal>?
    @State private var confirmingForget = false
    @State private var identityNotice: String?
    @State private var passwordNotice: String?

    private var store: ProfileStore { .shared }
    private var connectsOnly: Bool { store.isReadOnly && profileID == nil }

    /// The endpoint entered: any form the address parser accepts (a port in
    /// the address is used when Port is left at the standard port, and must
    /// agree with it otherwise).
    static func endpoint(address: String, port: String) -> Result<ConnectionEndpoint, ConnectionEndpoint.InputError> {
        let portText = port.trimmingCharacters(in: .whitespaces)
        var chosen = ConnectionEndpoint.defaultPort
        if !portText.isEmpty {
            guard (1...5).contains(portText.count), portText.allSatisfy({ ("0"..."9").contains($0) }),
                  let value = UInt16(portText), value > 0 else { return .failure(.invalidPort) }
            chosen = value
        }
        switch ConnectionEndpoint.parse(address) {
        case .failure(let error): return .failure(error)
        case .success(var endpoint):
            if endpoint.port == ConnectionEndpoint.defaultPort {
                endpoint.port = chosen
            } else if chosen != ConnectionEndpoint.defaultPort, chosen != endpoint.port {
                return .failure(.invalidPort)
            }
            return .success(endpoint)
        }
    }

    static func message(_ error: ProfileStore.ChangeError) -> String {
        switch error {
        case .notFound: String(localized: "This Mac was removed.")
        case .duplicate: String(localized: "A saved Mac already uses this address and account.")
        case .inUse: String(localized: "A session for this Mac is open or still closing.")
        case .readOnly: String(localized: "Saved Macs can't be changed right now.")
        }
    }

    private var entered: ConnectionEndpoint? { try? Self.endpoint(address: address, port: port).get() }
    private var addressChanged: Bool {
        guard let original, let entered else { return false }
        return entered != original.endpoint
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if !connectsOnly {
                        TextField("Name", text: $name, prompt: Text("Name (optional)"))
                    }
                    TextField("Hostname or IP address", text: $address, prompt: Text("Hostname or IP address"))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    TextField("Account name", text: $account, prompt: Text("Account name (optional)"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } footer: {
                    if addressChanged {
                        Text("The Mac at the new address is verified separately: Vicinia saves its identity the first time it connects there. The identity saved for the old address is not moved.")
                    } else if connectsOnly {
                        Text("Saved Macs can't be changed right now, so this Mac is not saved.")
                    }
                }
                Section {
                    DisclosureGroup("Advanced") {
                        TextField("Port", text: $port, prompt: Text(verbatim: "\(ConnectionEndpoint.defaultPort)"))
                            .keyboardType(.numberPad)
                    }
                } footer: {
                    Text("Screen Sharing uses port \(String(ConnectionEndpoint.defaultPort)) unless the Mac was set up otherwise.")
                }
                if !connectsOnly {
                    Section {
                        Picker("Connection", selection: Self.connectionMode($preferences)) {
                            Text("Local Network").tag(ConnectionMode.localNetwork)
                            Text("Internet").tag(ConnectionMode.internet)
                        }
                    } footer: {
                        Text("Choose Internet when you reach this Mac through a VPN, a cellular connection or another slow or unreliable network. Vicinia then asks the Mac for a lighter picture. Local Network gives the best picture.")
                    }
                    PreferencesSection(title: "Settings for This Mac", preferences: $preferences,
                                       inherited: store.document.defaults.resolved(over: .featureDefaults),
                                       footer: "Default follows the settings for every Mac.")
                }
                if let profileID, original != nil, store.savedCredential(of: profileID) != nil || passwordNotice != nil {
                    Section {
                        if store.savedCredential(of: profileID) != nil {
                            LabeledContent("Saved Password") {
                                Button("Remove", role: .destructive) { forgetPassword(profileID) }
                                    .disabled(store.isReadOnly || store.isRemoving(profileID))
                            }
                        }
                        if let passwordNotice { Text(passwordNotice).font(.footnote) }
                    }
                }
                if original != nil { identitySection }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle") }
                }
            }
            .navigationTitle(profileID == nil ? (connectsOnly ? "Connect to a Mac" : "Add Mac") : "Edit Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(connectsOnly ? "Continue" : "Save", action: save)
                        .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || (profileID != nil && store.isReadOnly))
                }
            }
            .confirmationDialog("Forget Saved Identity?", isPresented: $confirmingForget, titleVisibility: .visible) {
                Button("Forget Identity", role: .destructive, action: forgetIdentity)
            } message: {
                if case .success(let repair)? = identity { Text(RootView.repairMessage(repair)) }
            }
            .onAppear(perform: load)
        }
    }

    @ViewBuilder private var identitySection: some View {
        Section {
            switch identity {
            case .success(let repair)?:
                LabeledContent("Saved identity") { Fingerprint(value: repair.fingerprint) }
                Button("Forget Saved Identity…", role: .destructive) { confirmingForget = true }
            case .failure(.nothingSaved)?:
                Text("No identity is saved for this address yet. Vicinia saves the Mac's identity the first time it connects.")
            case .failure(.inUse)?:
                Text("A session for this address is open or still closing.")
            case .failure?, nil:
                Text("The saved identity can't be read right now.")
            }
            if let identityNotice { Text(identityNotice).font(.footnote) }
        } header: {
            Text("Mac Identity")
        } footer: {
            Text("Vicinia checks that the Mac at this address presents the identity saved the first time it connected.")
        }
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        guard let profileID, let profile = store.profile(profileID) else { return }
        original = profile
        name = profile.name ?? ""
        address = profile.endpoint.host
        port = profile.endpoint.port == ConnectionEndpoint.defaultPort ? "" : String(profile.endpoint.port)
        account = profile.username ?? ""
        preferences = profile.preferences
        identity = store.identityRepair(for: profile.endpoint)
    }

    private func save() {
        let endpoint: ConnectionEndpoint
        switch Self.endpoint(address: address, port: port) {
        case .failure(let failure): error = failure.message; return
        case .success(let value): endpoint = value
        }
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let trimmedAccount = account.trimmingCharacters(in: .whitespaces)
        let shownName = trimmedName.isEmpty ? nil : trimmedName
        if connectsOnly {
            dismiss()
            onConnectUnsaved(endpoint, shownName, trimmedAccount.isEmpty ? nil : trimmedAccount)
            return
        }
        if let failure = Self.commit(editing: profileID, loaded: original, endpoint: endpoint, name: shownName,
                                     account: trimmedAccount, preferences: preferences, in: store) {
            error = Self.message(failure); return
        }
        dismiss()
    }

    /// The connection mode of the preferences being edited. Local Network is
    /// the unset choice: choosing it stores nothing.
    static func connectionMode(_ preferences: Binding<ProfilePreferences>) -> Binding<ConnectionMode> {
        Binding(get: { preferences.wrappedValue.connectionMode },
                set: { preferences.wrappedValue.connection = $0 == .localNetwork ? nil : ConnectionPreference(mode: $0) })
    }

    /// Saves what the editor shows. Opened for a saved Mac, it only ever
    /// changes that Mac: refused when the Mac was gone before the editor
    /// loaded it, is gone now, or is being removed, so an edit never becomes a
    /// new Mac. Opened to add a Mac, it creates one. nil when saved.
    static func commit(editing profileID: UUID?, loaded original: ConnectionProfile?, endpoint: ConnectionEndpoint,
                       name: String?, account: String, preferences: ProfilePreferences,
                       in store: ProfileStore) -> ProfileStore.ChangeError? {
        guard let profileID else {
            switch store.create(name: name, endpoint: endpoint, username: account) {
            case .failure(let failure): return failure
            case .success(let id):
                if preferences != ProfilePreferences(), case .failure(let failure) = store.setPreferences(id, preferences) {
                    return failure
                }
                return nil
            }
        }
        guard let original, original.id == profileID, store.profile(profileID) != nil else { return .notFound }
        guard !store.isRemoving(profileID) else { return .inUse }
        if endpoint != original.endpoint || (account.isEmpty ? nil : account) != original.username,
           case .failure(let failure) = store.edit(profileID, endpoint: endpoint, username: account) {
            return failure
        }
        if name != original.name, case .failure(let failure) = store.rename(profileID, to: name) { return failure }
        if preferences != original.preferences, case .failure(let failure) = store.setPreferences(profileID, preferences) {
            return failure
        }
        return nil
    }

    private func forgetPassword(_ id: UUID) {
        let name = original.map(RootView.displayName) ?? ""
        Task { passwordNotice = await RootView.forgetSavedPassword(of: id, name: name, in: store) }
    }

    /// Exactly the identity shown, if it is still what was shown (checked by the store).
    private func forgetIdentity() {
        guard case .success(let repair)? = identity else { return }
        identityNotice = switch store.forget(repair) {
        case .success: String(localized: "The saved identity was forgotten. The next connection saves the Mac's identity again.")
        case .failure(let refusal): RootView.repairNotice(refusal, repair.endpoint)
        }
        identity = store.identityRepair(for: repair.endpoint)
    }
}

// MARK: - Identity review

/// A Mac presented another identity than the one saved for its address.
/// Shows the address, both fingerprints and the saved Macs that use the saved
/// identity; forgetting it is confirmed and checked again by the store.
/// Nothing reconnects.
struct IdentityReviewSheet: View {
    let endpoint: ConnectionEndpoint
    /// What the Mac presented, when known.
    let presented: String?

    @Environment(\.dismiss) private var dismiss
    @State private var repair: Result<ProfileStore.IdentityRepair, ProfileStore.RepairRefusal>?
    @State private var confirming = false
    @State private var outcome: String?

    private var store: ProfileStore { .shared }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("The Mac at \(endpoint.inputText) presented an identity that differs from the one saved for this address, so Vicinia stopped before sending your account name or password.")
                    Text("This happens when the Mac was reinstalled or its identity was reset, or when the address now belongs to another Mac. It can also mean that another device is intercepting the connection. If you aren't sure why it changed, check the Mac before you forget the saved identity.")
                        .font(.footnote)
                }
                Section("Identities") {
                    LabeledContent("Saved") {
                        if case .success(let shown)? = repair { Fingerprint(value: shown.fingerprint) } else { Text("None") }
                    }
                    LabeledContent("Presented") {
                        if let presented { Fingerprint(value: presented) } else { Text("Not available") }
                    }
                }
                if case .success(let shown)? = repair {
                    Section("Saved Macs That Use It") {
                        let profiles = shown.profiles.compactMap { store.profile($0) }
                        if profiles.isEmpty {
                            Text("None")
                        } else {
                            ForEach(RootView.sorted(profiles)) { profile in
                                Text(RootView.accountChoice(profile))
                            }
                        }
                    }
                }
                if let outcome {
                    Section { Text(outcome) }
                }
                Section {
                    Button("Forget Saved Identity…", role: .destructive) { confirming = true }
                        .disabled(!canForget)
                } footer: {
                    Text("Vicinia does not reconnect. The next connection to this address saves the identity the Mac presents then.")
                }
            }
            .navigationTitle("Mac Identity Changed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .confirmationDialog("Forget Saved Identity?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Forget Identity", role: .destructive, action: forget)
            } message: {
                if case .success(let shown)? = repair { Text(RootView.repairMessage(shown)) }
            }
            .onAppear(perform: load)
        }
    }

    private var canForget: Bool { if case .success? = repair { true } else { false } }

    private func load() {
        repair = store.identityRepair(for: endpoint)
        if case .failure(let refusal)? = repair, outcome == nil { outcome = RootView.repairNotice(refusal, endpoint) }
    }

    private func forget() {
        guard case .success(let shown)? = repair else { return }
        outcome = switch store.forget(shown) {
        case .success: String(localized: "The identity saved for \(endpoint.inputText) was forgotten. The next connection saves the Mac's identity again.")
        case .failure(let refusal): RootView.repairNotice(refusal, endpoint)
        }
        repair = store.identityRepair(for: endpoint)
    }
}

/// A SHA-256 fingerprint, in groups of four, selectable.
struct Fingerprint: View {
    let value: String

    static func grouped(_ hex: String) -> String {
        stride(from: 0, to: hex.count, by: 4).map { offset in
            let start = hex.index(hex.startIndex, offsetBy: offset)
            return String(hex[start ..< (hex.index(start, offsetBy: 4, limitedBy: hex.endIndex) ?? hex.endIndex)])
        }.joined(separator: " ")
    }

    var body: some View {
        Text(Self.grouped(value.uppercased()))
            .font(.footnote.monospaced())
            .multilineTextAlignment(.trailing)
            .textSelection(.enabled)
    }
}

// MARK: - Settings and help

extension ProfilePreferences {
    /// What applies when neither the Mac's own settings nor the settings for
    /// every Mac choose anything.
    @MainActor static let featureDefaults = ProfilePreferences(
        audio: AudioPreference(enabled: AudioPipeline.defaultEnabled),
        display: DisplayPreference(profile: .retina),
        pointer: PointerPreference(mode: .trackpad),
        tracking: TrackingPreference(speed: .normal),
        clipboard: ClipboardPreference(automaticSync: ClipboardBridge.defaultAutomaticSync))
}

/// Pointer, tracking speed, display, audio and clipboard choices; Default leaves a choice
/// unset (nil), so the next level applies and nothing is copied.
struct PreferencesSection: View {
    let title: LocalizedStringKey
    @Binding var preferences: ProfilePreferences
    /// What Default means here (complete).
    let inherited: ProfilePreferences
    let footer: LocalizedStringKey

    var body: some View {
        Section {
            Picker("Pointer", selection: $preferences.pointer) {
                Text("Default (\(Self.title(inherited.pointer)))").tag(PointerPreference?.none)
                Text("Trackpad").tag(PointerPreference?.some(PointerPreference(mode: .trackpad)))
                Text("Direct").tag(PointerPreference?.some(PointerPreference(mode: .direct)))
            }
            Picker("Tracking Speed", selection: $preferences.tracking) {
                Text("Default (\(Self.title(inherited.tracking)))").tag(TrackingPreference?.none)
                Text("Slow").tag(TrackingPreference?.some(TrackingPreference(speed: .slow)))
                Text("Normal").tag(TrackingPreference?.some(TrackingPreference(speed: .normal)))
                Text("Fast").tag(TrackingPreference?.some(TrackingPreference(speed: .fast)))
            }
            Picker("Display", selection: $preferences.display) {
                Text("Default (\(Self.title(inherited.display)))").tag(DisplayPreference?.none)
                Text("Retina").tag(DisplayPreference?.some(DisplayPreference(profile: .retina)))
                Text("More Space").tag(DisplayPreference?.some(DisplayPreference(profile: .moreSpace)))
            }
            Picker("Mac Audio", selection: $preferences.audio) {
                Text("Default (\(Self.onOff(inherited.audio?.enabled)))").tag(AudioPreference?.none)
                Text("On").tag(AudioPreference?.some(AudioPreference(enabled: true)))
                Text("Off").tag(AudioPreference?.some(AudioPreference(enabled: false)))
            }
            Picker("Share Clipboard", selection: $preferences.clipboard) {
                Text("Default (\(Self.onOff(inherited.clipboard?.automaticSync)))").tag(ClipboardPreference?.none)
                Text("On").tag(ClipboardPreference?.some(ClipboardPreference(automaticSync: true)))
                Text("Off").tag(ClipboardPreference?.some(ClipboardPreference(automaticSync: false)))
            }
        } header: {
            Text(title)
        } footer: {
            Text(footer)
        }
    }

    static func title(_ pointer: PointerPreference?) -> String {
        pointer?.mode == .direct ? String(localized: "Direct") : String(localized: "Trackpad")
    }

    static func title(_ tracking: TrackingPreference?) -> String {
        switch tracking?.speed {
        case .slow: String(localized: "Slow")
        case .fast: String(localized: "Fast")
        default: String(localized: "Normal")
        }
    }

    static func title(_ display: DisplayPreference?) -> String {
        display?.profile == .moreSpace ? String(localized: "More Space") : String(localized: "Retina")
    }

    static func onOff(_ value: Bool?) -> String {
        value == true ? String(localized: "On") : String(localized: "Off")
    }
}

/// The settings for every Mac, Local Network access, and About.
struct CatalogSettings: View {
    @Environment(\.dismiss) private var dismiss
    @State private var defaults = ProfileStore.shared.document.defaults
    @State private var error: String?

    private var store: ProfileStore { .shared }

    var body: some View {
        NavigationStack {
            Form {
                PreferencesSection(title: "Settings for Every Mac", preferences: $defaults, inherited: .featureDefaults,
                                   footer: "A Mac's own settings, chosen when you edit it, take precedence over these.")
                    .disabled(store.isReadOnly)
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle") }
                }
                Section {
                    if let settings = URL(string: UIApplication.openSettingsURLString) {
                        Link("Open Vicinia Settings", destination: settings)
                    }
                } header: {
                    Text("Local Network")
                } footer: {
                    Text("Vicinia uses Local Network access to find Macs nearby and to connect to Macs on your network.")
                }
                Section("About") {
                    LabeledContent("Version", value: Self.version)
                    Text("Vicinia is released under the MIT License. It includes OpenSSL 3.5.9 (Apache License 2.0) and libSRTP 2.8.1 (BSD 3-Clause License); their notices are in THIRD_PARTY_NOTICES.md in the source repository.")
                        .font(.footnote)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done", action: done) }
            }
        }
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    private func done() {
        if defaults != store.document.defaults, case .failure(let failure) = store.setDefaults(defaults) {
            error = MacEditor.message(failure)
            return
        }
        dismiss()
    }
}

/// Setting up the Mac and this device.
struct CatalogHelp: View {
    @Environment(\.dismiss) private var dismiss

    /// How to have the system protect Vicinia; Vicinia has no lock of its own.
    static let appProtection = String(localized: "To require Face ID, Touch ID or your passcode to open Vicinia, touch and hold its icon on the Home Screen, then tap Require Face ID (or Touch ID, or Passcode).")

    var body: some View {
        NavigationStack {
            List {
                Section("On the Mac") {
                    Text("Open System Settings › General › Sharing and turn on Screen Sharing.")
                    Text("In Screen Sharing's options, allow access for your account, or for all users.")
                    Text("Vicinia uses High Performance screen sharing. A Mac that offers only standard screen sharing (VNC) is not enough: if Vicinia reports that the Mac does not offer a supported session, check that the Mac supports High Performance screen sharing.")
                }
                Section("On this device") {
                    Text("Allow Local Network access for Vicinia in Settings › Privacy & Security › Local Network. Without it, Vicinia can't find Macs nearby or connect to Macs on your network.")
                }
                Section("Connecting") {
                    Text("Macs with Screen Sharing turned on usually appear under Nearby. You can also choose Add Mac and enter the Mac's name (for example, Studio.local) or its IP address.")
                    Text("A Mac you saved stays in My Macs and shows a green badge while Vicinia sees it on this network. The badge means only that the Mac announced itself: Vicinia has not signed in to it or checked that it can be reached.")
                    Text("After the first connection, a saved Mac shows a small picture of its desktop, kept only on this device. It is refreshed when you close the session or leave Vicinia.")
                    Text("Vicinia asks for your Mac account password when you connect. If you turn on Save Password, Vicinia saves it on this device once the Mac accepts it and uses it the next time you connect to that Mac. A saved password the Mac no longer accepts is removed.")
                    Text("Saved passwords stay on this device and need a device passcode. \(Self.appProtection)")
                    Text("The first time Vicinia connects to a Mac at an address, it saves the identity the Mac presents. On every later connection it checks that identity before sending your account name or password, and stops if it differs.")
                    Text("If you already use a VPN that makes the Mac reachable from this device, you can enter the Mac's address as reached through it and set Connection to Internet for that Mac. Whether a complete session works depends on the VPN: Vicinia has been checked with one VPN only.")
                    Text("With Share Clipboard on, what you copy on the Mac reaches this device, and what you copy here goes to the Mac when you paste there: with ⌘V on a keyboard, or with Paste above the on-screen keyboard. With Caps Lock on, ⌘V pastes what the Mac already has.")
                }
                Section("Keyboard") {
                    Text("⌘N adds a Mac, ⌘F searches, and Return connects to the selected Mac.")
                }
            }
            .navigationTitle("Help")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

extension ConnectionIssue {
    /// A few words for a saved Mac's status after a failed connection.
    var shortTitle: String {
        switch self {
        case .cancelled: String(localized: "Cancelled")
        case .localNetworkDenied: String(localized: "Local Network access is off")
        case .resolutionFailed: String(localized: "Name not found")
        case .unreachable: String(localized: "Couldn't reach the Mac")
        case .timedOut: String(localized: "The Mac didn't respond")
        case .authenticationFailed: String(localized: "Account name or password not accepted")
        case .identityMismatch: String(localized: "Mac identity changed")
        case .verificationFailed: String(localized: "Connection couldn't be verified")
        case .unsupportedHost: String(localized: "Session type not supported")
        case .otherConsoleUser: String(localized: "Another user is logged in")
        case .mediaPathFailed: String(localized: "Video couldn't be received")
        case .sessionBusy: String(localized: "Another session is open")
        case .connectionClosed, .other: String(localized: "The connection ended")
        }
    }
}
