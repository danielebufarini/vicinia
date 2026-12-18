// Vicinia — home screen: the connection catalog. My Macs (saved connections)
// and Macs nearby that announce Screen Sharing (one or the other, chosen at
// the heading, while a nearby Mac is not saved), with search, Add Mac,
// Settings and Help: a grid at regular width, a list at compact width or
// height and at accessibility text sizes. A saved Mac shows the preview stored for it,
// else a generic symbol, and a badge while it is seen nearby; a nearby Mac
// that a saved one names is listed once, as saved. Every connection goes through the one app-wide
// session reservation and asks for the password, unless the Mac has a saved
// one, read only once the session is reserved. Only a
// session that ended in the background reconnects by itself, in its own
// window, when that window is in use again; nothing connects at launch.
// Developer builds also offer sample replay and viewport measurement.
// SPDX-License-Identifier: MIT

import SwiftUI

struct RootView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    #if DEBUG && VICINIA_DEVELOPER_TOOLS
    @State private var clips: [URL] = []
    #endif
    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    @State private var autoplayHandled = false
    #endif
    @State private var search = ""
    /// The list chosen while unsaved nearby Macs offer the choice.
    @State private var tab = CatalogTab.myMacs
    @FocusState private var searchFocused: Bool
    @State private var sheet: CatalogSheet?
    /// A connection confirmed in the credential sheet, started once the sheet is gone.
    @State private var handoff = CredentialHandoff()
    @State private var removal: ProfileStore.RemovalConfirmation?
    @State private var renaming: UUID?
    @State private var renameText = ""
    /// Several saved Macs (accounts) use the address of the nearby Mac chosen.
    @State private var choice: [UUID]?
    @State private var notice: String?
    /// Why the last session of a saved Mac failed: shown on it until it
    /// connects again; never saved.
    @State private var issues: [UUID: ConnectionIssue] = [:]
    @State private var appeared = false
    /// This catalog, for nearby discovery (which runs while some catalog is
    /// shown in an active scene and no session is in progress).
    @State private var catalogID = UUID()
    /// This view's own window: a session is presented in the window that asked for it.
    @State private var anchor = WindowAnchor()
    /// The grid's content width, which sets how many saved Macs share a row.
    @State private var gridWidth: CGFloat = 0

    private var store: ProfileStore { .shared }
    private var discovery: DiscoveryService { .shared }
    private var previews: MacPreviewStore { .shared }

    private var usesGrid: Bool { Self.usesGrid(horizontalSizeClass, dynamicTypeSize, height: verticalSizeClass) }

    var body: some View {
        NavigationStack {
            Group {
                if usesGrid { grid } else { list }
            }
            .navigationTitle("Vicinia")
            .searchable(text: $search, prompt: Text("Search Macs"))
            .searchFocused($searchFocused)
            .toolbar { toolbar }
        }
        .background(WindowReader(anchor: anchor))
        .background {
            // ⌘F: the search field (the button itself is not shown).
            Button("Search") { searchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        .sheet(item: $sheet, onDismiss: startPending) { sheetContent($0) }
        .confirmationDialog(removalTitle, isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
                            titleVisibility: .visible, presenting: removal) { confirmation in
            Button("Remove", role: .destructive) { Task { await remove(confirmation) } }
        } message: { confirmation in
            Text(Self.removalMessage(confirmation, name: name(of: confirmation.profileID)))
        }
        .confirmationDialog("Which account?", isPresented: Binding(get: { choice != nil }, set: { if !$0 { choice = nil } }),
                            titleVisibility: .visible, presenting: choice) { ids in
            ForEach(ids, id: \.self) { id in
                if let profile = store.profile(id) {
                    Button(Self.accountChoice(profile)) { requestConnect(id) }
                }
            }
        } message: { _ in
            Text("Several saved Macs use this address. Choose the one to connect with.")
        }
        .alert("Rename Mac", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
               presenting: renaming) { id in
            TextField("Name", text: $renameText)
            Button("Rename") { rename(id) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Leave the name empty to show it as “Mac”.")
        }
        .onAppear {
            appeared = true
            updateDiscovery()
            // Never when the saved Macs could not be read: they are not known to be gone.
            if store.loadIssue == nil { previews.sweep(keeping: Set(store.document.profiles.map(\.id))) }
            #if DEBUG && VICINIA_DEVELOPER_TOOLS
            reload()
            #endif
            #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
            handleAutoplay()
            #endif
        }
        .onDisappear {
            appeared = false
            handoff.abandon()                   // a connection not started yet never starts later
            updateDiscovery()
        }
        .onChange(of: scenePhase) { updateDiscovery() }
        // Without unsaved nearby Macs the choice is over: the next one starts at My Macs.
        .onChange(of: offersNearby) { if !offersNearby { tab = .myMacs } }
        // A session of this window ended in the background reconnects once the
        // window is active and protected data available, whichever comes last.
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { note in
            if (note.object as? UIScene) === anchor.window?.windowScene { resumeIfIntended() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            resumeIfIntended()
        }
    }

    // MARK: layouts

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button { sheet = .add } label: { Label("Add Mac", systemImage: "plus") }
                .keyboardShortcut("n", modifiers: .command)
            Button { sheet = .settings } label: { Label("Settings", systemImage: "gearshape") }
            Button { sheet = .help } label: { Label("Help", systemImage: "questionmark.circle") }
            #if DEBUG && VICINIA_DEVELOPER_TOOLS
            Button("Refresh", action: reload)
            #endif
        }
    }

    private var grid: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                notices.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 12) {
                    tabs.font(.title2.bold())
                    if shownTab == .nearby {
                        if Self.nearbySection(discovery.status, visible: visibleNearby.count) == .macs {
                            tiles {
                                ForEach(visibleNearby) { mac in
                                    nearbyButton(mac) { MacTile(content: nearbyContent(mac)) }
                                }
                            }
                        } else {
                            nearbyState
                        }
                    } else if Self.myMacsSection(saved: store.document.profiles.count, visible: visibleMacs.count) != .macs {
                        myMacsEmpty
                    } else {
                        tiles {
                            ForEach(visibleMacs) { profile in
                                macButton(profile) { MacTile(content: tileContent(profile)) }
                            }
                        }
                    }
                }
                if tellsNearby { nearbyState }
                #if DEBUG && VICINIA_DEVELOPER_TOOLS
                developerToolsBox
                #endif
            }
            // The whole width, whatever the content's own: it sets the columns.
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
            .padding(24)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
    }

    private var list: some View {
        List {
            if hasNotices {
                Section { notices }
            }
            Section {
                if shownTab == .nearby {
                    if Self.nearbySection(discovery.status, visible: visibleNearby.count) == .macs {
                        ForEach(visibleNearby) { mac in
                            nearbyButton(mac) { MacRow(content: nearbyContent(mac)) }
                        }
                    } else {
                        nearbyState
                    }
                } else if Self.myMacsSection(saved: store.document.profiles.count, visible: visibleMacs.count) != .macs {
                    myMacsEmpty
                } else {
                    ForEach(visibleMacs) { profile in
                        macButton(profile) { MacRow(content: tileContent(profile)) }
                            .swipeActions(edge: .trailing) {
                                Button("Remove", systemImage: "trash", role: .destructive) { requestRemoval(profile.id) }
                                    .disabled(store.loadIssue != nil || store.isReadOnly)
                                Button("Edit", systemImage: "pencil") { sheet = .edit(profile.id) }
                                    .disabled(store.isReadOnly)
                            }
                    }
                }
            } header: {
                tabs
            }
            if tellsNearby {
                Section { nearbyState }
            }
            #if DEBUG && VICINIA_DEVELOPER_TOOLS
            Section("Recorded HPSS clips (Diagnostics)") {
                if clips.isEmpty {
                    Text("No .vclip files. Copy one into Library/Application Support/Diagnostics of the app container.")
                        .foregroundStyle(.secondary)
                }
                ForEach(clips, id: \.self) { url in
                    Button(url.lastPathComponent) { present(SessionSource(id: url.path(), clipURL: url)) }
                }
            }
            Section("Diagnostics") {
                Button("Measure session viewport") { present(SessionSource(id: "measure", clipURL: nil)) }
            }
            #endif
        }
    }

    /// The heading is the choice: My Macs, and Nearby beside it while some
    /// nearby Mac is not saved, both in the heading's own type (a segmented
    /// control takes no font and does not follow the text size).
    private var tabs: some View {
        HStack(spacing: 20) {
            tabButton("My Macs", .myMacs)
            if offersNearby { tabButton("Nearby", .nearby) }
        }
    }

    private func tabButton(_ title: LocalizedStringKey, _ value: CatalogTab) -> some View {
        Button { tab = value } label: {
            Text(title)
                .foregroundStyle(shownTab == value ? Color.primary : .secondary)
                .padding(.vertical, 8).contentShape(.rect)       // a taller target than the text
        }
        .buttonStyle(.plain)
        .focusable()                            // a hardware keyboard reaches each list's heading, and Return is its tap
        .onKeyPress(.return) { tab = value; return .handled }
        .padding(.vertical, -8)
        .accessibilityAddTraits(shownTab == value ? [.isHeader, .isSelected] : [])
    }

    /// Saved and nearby Macs share one grid: the same columns, the same tile size.
    private func tiles<Tiles: View>(@ViewBuilder _ content: () -> Tiles) -> some View {
        let columns = Self.savedColumns(width: gridWidth)
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16), count: columns), spacing: 16, content: content)
            .frame(maxWidth: Self.savedGridMaxWidth(columns: columns))
    }

    private var hasNotices: Bool {
        notice != nil || store.loadIssue != nil || store.lastWriteError != nil
    }

    @ViewBuilder private var notices: some View {
        if let text = Self.storeNotice(store.loadIssue) {
            Label(text, systemImage: "exclamationmark.triangle").font(.footnote)
        }
        if let error = store.lastWriteError {
            Label(error, systemImage: "exclamationmark.triangle").font(.footnote)
        }
        if let notice {
            HStack(alignment: .firstTextBaseline) {
                Label(notice, systemImage: "info.circle").font(.footnote)
                Spacer()
                Button("Dismiss", systemImage: "xmark") { self.notice = nil }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }
    }

    @ViewBuilder private var myMacsEmpty: some View {
        if Self.myMacsSection(saved: store.document.profiles.count, visible: visibleMacs.count) == .nothing {
            ContentUnavailableView {
                Label("No Macs Yet", systemImage: "desktopcomputer")
            } description: {
                Text(store.isReadOnly
                     ? "Saved Macs can't be changed right now. You can still connect to a Mac by its name or address."
                     : "Add a Mac by its name or address, or choose one nearby.")
            } actions: {
                Button(store.isReadOnly ? "Connect to a Mac" : "Add Mac") { sheet = .add }
            }
        } else {
            ContentUnavailableView.search(text: search)
        }
    }

    @ViewBuilder private var nearbyState: some View {
        switch discovery.status {
        case .populated, .searching:
            if Self.nearbySection(discovery.status, visible: visibleNearby.count) == .noMatch {
                Text("No nearby Macs match your search.").foregroundStyle(.secondary)
            } else {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for Macs with Screen Sharing turned on…").foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        case .idle:
            Text("Nearby Macs are shown while no session is open.").foregroundStyle(.secondary)
        case .empty:
            NearbyNotice(title: "No Macs Found Nearby",
                         message: "Check that Screen Sharing is turned on and that the Mac is on the same network as this device, or add it by its name or address.") {
                Button("Add Mac") { sheet = .add }
                Button("Help") { sheet = .help }
                Button("Try Again") { discovery.retry() }
            }
        case .denied:
            NearbyNotice(title: "Local Network Access Is Off",
                         message: "Vicinia needs Local Network access to find Macs nearby and to connect to Macs on your network. Turn it on in Settings › Privacy & Security › Local Network.") {
                if let settings = URL(string: UIApplication.openSettingsURLString) {
                    Link("Open Settings", destination: settings)
                }
                Button("Try Again") { discovery.retry() }
                Button("Help") { sheet = .help }
            }
        case .unavailable:
            NearbyNotice(title: "Nearby Macs Unavailable",
                         message: "Vicinia can't look for nearby Macs right now. You can still add a Mac by its name or address.") {
                Button("Try Again") { discovery.retry() }
                Button("Add Mac") { sheet = .add }
            }
        }
    }

    // MARK: Macs

    private var visibleMacs: [ConnectionProfile] {
        Self.sorted(store.document.profiles).filter { Self.matches($0, search) }
    }

    /// Nearby Macs no saved Mac names: one that a saved Mac names is shown once, as saved.
    private var unmatchedNearby: [NearbyMac] {
        Self.unmatched(discovery.macs, among: store.document.profiles)
    }

    private var visibleNearby: [NearbyMac] {
        unmatchedNearby.filter { Self.matches($0, search) }
    }

    private var tellsNearby: Bool { Self.tellsNearby(discovery.status, saved: store.document.profiles.count) }

    /// Nearby Macs that are not saved make Nearby a list of its own, whatever the search.
    private var offersNearby: Bool { !unmatchedNearby.isEmpty }

    private var shownTab: CatalogTab { Self.shownTab(tab, unmatched: unmatchedNearby.count) }

    /// Macs, saved or nearby, get large tiles: as many columns as keep each
    /// tile at least 600 pt wide in `width`; one when even one is narrower.
    static func savedColumns(width: CGFloat) -> Int {
        max(1, Int((width + 16) / (600 + 16)))
    }

    /// The grid is at most 800 pt per column, so that one tile
    /// still fits a landscape screen; it stays at the leading edge.
    static func savedGridMaxWidth(columns: Int) -> CGFloat {
        CGFloat(columns) * (800 + 16) - 16
    }

    /// The nearby Macs that no saved profile names by their advertised host
    /// and port (`NearbyMac.matches`). Nothing else pairs them: not a name,
    /// not an address.
    static func unmatched(_ macs: [NearbyMac], among profiles: [ConnectionProfile]) -> [NearbyMac] {
        macs.filter { mac in !profiles.contains { mac.matches($0.endpoint) } }
    }

    /// Nearby has no section of its own. Below My Macs the catalog tells
    /// only what the person can act on: that Local Network access is off,
    /// that the browse failed, that a session is open; and, until a Mac is
    /// saved, that it is looking or found none.
    static func tellsNearby(_ status: DiscoveryService.Status, saved: Int) -> Bool {
        switch status {
        case .populated: false
        case .searching, .empty: saved == 0
        case .idle, .denied, .unavailable: true
        }
    }

    /// The two lists of Macs, chosen between while both have something to offer.
    enum CatalogTab { case myMacs, nearby }

    /// Nearby is shown in place of My Macs only while it is chosen and some
    /// nearby Mac is not saved.
    static func shownTab(_ chosen: CatalogTab, unmatched: Int) -> CatalogTab {
        unmatched > 0 ? chosen : .myMacs
    }

    /// A grid where there is room for one; a list at compact width, at
    /// compact height and at accessibility text sizes.
    static func usesGrid(_ sizeClass: UserInterfaceSizeClass?, _ typeSize: DynamicTypeSize,
                         height: UserInterfaceSizeClass? = .regular) -> Bool {
        sizeClass == .regular && height != .compact && !typeSize.isAccessibilitySize
    }

    /// What a section shows: its Macs; that it has none (each section says
    /// why in its own way); or that none matches the search.
    enum SectionContent: Equatable { case macs, nothing, noMatch }

    static func myMacsSection(saved: Int, visible: Int) -> SectionContent {
        visible > 0 ? .macs : saved == 0 ? .nothing : .noMatch
    }

    /// Nearby Macs are listed only while the browse sees them; otherwise
    /// the section tells the discovery state.
    static func nearbySection(_ status: DiscoveryService.Status, visible: Int) -> SectionContent {
        guard status == .populated else { return .nothing }
        return visible > 0 ? .macs : .noMatch
    }

    static func matches(_ mac: NearbyMac, _ search: String) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return true }
        return mac.name.localizedStandardContains(text) || mac.host.localizedStandardContains(text)
    }

    /// Most recently connected first, then by name; never connected last.
    static func sorted(_ profiles: [ConnectionProfile]) -> [ConnectionProfile] {
        profiles.sorted { a, b in
            switch (a.lastSuccessfulConnection, b.lastSuccessfulConnection) {
            case let (x?, y?) where x != y: x > y
            case (_?, nil): true
            case (nil, _?): false
            default: displayName(a).localizedStandardCompare(displayName(b)) == .orderedAscending
            }
        }
    }

    static func matches(_ profile: ConnectionProfile, _ search: String) -> Bool {
        let text = search.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return true }
        return [displayName(profile), profile.endpoint.host, profile.username ?? ""].contains { $0.localizedStandardContains(text) }
    }

    /// The name the person gave it, or simply “Mac” (its address is in Edit).
    static func displayName(_ profile: ConnectionProfile) -> String {
        if let name = profile.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty { return name }
        return String(localized: "Mac")
    }

    static func accountChoice(_ profile: ConnectionProfile) -> String {
        let name = displayName(profile)
        guard let account = profile.username else { return String(localized: "\(name) (no account saved)") }
        return String(localized: "\(name) (\(account))")
    }

    private func name(of id: UUID) -> String {
        store.profile(id).map(Self.displayName) ?? String(localized: "this Mac")
    }

    private func tileContent(_ profile: ConnectionProfile) -> MacTileContent {
        MacTileContent(name: Self.displayName(profile), detail: Self.account(of: profile, among: store.document.profiles),
                       lastConnection: .some(profile.lastSuccessfulConnection),
                       nearby: discovery.isNearby(profile.endpoint), issue: issues[profile.id],
                       preview: previews.revisions[profile.id].map { (profile.id, $0) })
    }

    /// What tells a saved Mac from another saved Mac with the same name: its
    /// account. Its address is never shown for that (it is in Edit).
    static func account(of profile: ConnectionProfile, among profiles: [ConnectionProfile]) -> String? {
        let name = displayName(profile)
        let shared = profiles.contains { $0.id != profile.id && displayName($0).localizedCaseInsensitiveCompare(name) == .orderedSame }
        return shared ? profile.username : nil
    }

    private func nearbyContent(_ mac: NearbyMac) -> MacTileContent {
        MacTileContent(name: mac.name, detail: mac.endpoint.inputText, lastConnection: nil, nearby: false, issue: nil)
    }

    private func macButton<Label: View>(_ profile: ConnectionProfile, @ViewBuilder label: () -> Label) -> some View {
        let content = tileContent(profile)
        return Button { requestConnect(profile.id) } label: { label() }
            .buttonStyle(.plain)
            .focusable()                        // a hardware keyboard reaches the card, and Return is its tap
            .onKeyPress(.return) { requestConnect(profile.id); return .handled }
            .contextMenu {
                Button("Connect", systemImage: "play.display") { requestConnect(profile.id) }
                Button("Edit", systemImage: "pencil") { sheet = .edit(profile.id) }
                    .disabled(store.isReadOnly)
                Button("Rename", systemImage: "character.cursor.ibeam") { startRename(profile) }
                    .disabled(store.isReadOnly)
                if store.savedCredential(of: profile.id) != nil {
                    Button("Forget Saved Password", systemImage: "key.slash") { forgetPassword(profile.id) }
                        .disabled(store.isReadOnly || store.isRemoving(profile.id))
                }
                Divider()
                Button("Remove", systemImage: "trash", role: .destructive) { requestRemoval(profile.id) }
                    .disabled(store.loadIssue != nil || store.isReadOnly)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(content.name))
            .accessibilityValue(Text(content.accessibilityValue))
            .accessibilityHint(Text("Connects to this Mac."))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: Text("Edit")) { if !store.isReadOnly { sheet = .edit(profile.id) } }
            .accessibilityAction(named: Text("Rename")) { if !store.isReadOnly { startRename(profile) } }
            .accessibilityAction(named: Text("Remove")) { requestRemoval(profile.id) }
    }

    private func nearbyButton<Label: View>(_ mac: NearbyMac, @ViewBuilder label: () -> Label) -> some View {
        let content = nearbyContent(mac)
        return Button { requestConnect(mac) } label: { label() }
            .buttonStyle(.plain)
            .focusable()
            .onKeyPress(.return) { requestConnect(mac); return .handled }
            .contextMenu {
                Button("Connect", systemImage: "play.display") { requestConnect(mac) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(content.name))
            .accessibilityValue(Text(content.accessibilityValue))
            .accessibilityHint(Text("Connects to this nearby Mac."))
            .accessibilityAddTraits(.isButton)
    }

    // MARK: actions

    private func updateDiscovery() {
        discovery.setCatalog(catalogID, visible: appeared && scenePhase == .active)
    }

    /// A saved Mac connects with its saved password when it has one;
    /// otherwise, or when that cannot be used, the password is asked for.
    private func requestConnect(_ id: UUID) {
        guard let profile = store.profile(id) else { return }
        notice = nil
        guard !redirectedToSession() else { return }
        let target = ConnectTarget.saved(profile)
        guard store.savedCredential(of: id) != nil else {
            sheet = .connect(target)
            return
        }
        Task { await connectSaved(target) }
    }

    /// This window is active and protected data is available.
    private var canConnect: Bool {
        anchor.window?.windowScene?.activationState == .foregroundActive && UIApplication.shared.isProtectedDataAvailable
    }

    /// Connects `target` with its saved password, as an attempt of `run` if given.
    private func connectSaved(_ target: ConnectTarget, run: RetryRun? = nil) async {
        guard let id = target.savedID else { return }
        let window = anchor.window
        let result = await Self.connectSaved(target, in: window, store: store, credentials: .shared, run: run,
                                             canConnect: { canConnect },
                                             onExit: { exit in sessionEnded(exit, profile: id) },
                                             reconnect: { reconnect($0) },
                                             onRejected: { askPassword(target, rejected: true) },
                                             present: { SessionPresenter.present($0, in: window) })
        switch result {
        case .presented: issues[id] = nil
        case .askPassword: askPassword(target)
        case .stopped(let reason): if let reason { notice = reason }
        }
    }

    /// One attempt of `run`, for the Mac it reconnects as it is saved now.
    private func reconnect(_ run: RetryRun) {
        let intent = run.intent
        guard let profile = store.profile(intent.profileID) else { return run.end() }
        let target = ConnectTarget(destination: .saved(profile.id, profile.endpoint, account: profile.username),
                                   title: Self.displayName(profile), address: profile.endpoint.inputText,
                                   account: intent.account, identity: intent.identity)
        Task { await connectSaved(target, run: run) }
    }

    /// The credential sheet for `target`, once no ended session view covers this window.
    private func askPassword(_ target: ConnectTarget, rejected: Bool = false) {
        SessionPresenter.dismissEndedSession(in: anchor.window) { sheet = .connect(target, rejected: rejected) }
    }

    /// Takes this window's intent to reconnect, once, when everything allows it.
    private func resumeIfIntended() {
        guard let scene = anchor.window?.windowScene else { return }
        let sceneID = scene.session.persistentIdentifier
        switch Self.resumption(scene: sceneID, canConnect: canConnect, store: store) {
        case .connectSaved(let target):
            guard let id = target.savedID else { return }
            // Attempt 0 of a new run, whose budget starts now.
            let intent = LiveSessionSlot.ResumeIntent(scene: sceneID, profileID: id, endpoint: target.endpoint,
                                                      account: target.account, identity: target.identity)
            RetryRun(intent: intent, slot: .shared) { reconnect($0) }.start()
        case .askPassword(let target): askPassword(target)
        case nil: break
        }
    }

    /// A nearby Mac: its one saved profile as saved, a choice between several,
    /// or a new connection to the advertised host and port.
    private func requestConnect(_ mac: NearbyMac) {
        notice = nil
        switch mac.route(among: store.document.profiles) {
        case .saved(let id): requestConnect(id)
        case .choose(let ids): choice = ids
        case .unsaved(let endpoint, let name):
            requestUnsaved(endpoint, name: name, account: nil)
        }
    }

    private func requestUnsaved(_ endpoint: ConnectionEndpoint, name: String?, account: String?) {
        guard !redirectedToSession() else { return }
        sheet = .connect(.unsaved(endpoint, name: name, account: account))
    }

    /// true: another window's session took the request (or refused it), so
    /// nothing is read or reserved here; this window says so.
    private func redirectedToSession() -> Bool {
        let redirect = Self.redirect(from: anchor.window) { scene in
            Self.activateScene(scene) {
                if notice == Self.redirectedNotice { notice = Self.busyNotice }     // it could not be brought forward
            }
        }
        guard let redirect else { return false }
        notice = redirect
        return true
    }

    private func startPending() {
        guard let connection = handoff.take() else { return }
        connect(connection)
    }

    /// Admits the connection as the credential sheet showed it, reserving the
    /// one session before anything else; nothing is saved, consumed or
    /// presented when that is refused.
    private func connect(_ connection: PendingConnection) {
        if redirectedToSession() {
            connection.password.wipe()
            connection.savePassword?.wipe()
            return
        }
        switch Self.admit(connection, in: anchor.window, store: store) {
        case .refused(let reason):
            notice = reason
        case .admitted(let claim, let binding, let endpoint):
            let shownOn = connection.target.savedID ?? binding.profileID
            issues[shownOn] = nil
            let pendingSave = Self.passwordSave(for: connection, binding: binding, store: store)
            let source = SessionSource(
                id: "live-\(UUID().uuidString)", clipURL: nil,
                live: LiveRequest(endpoint: endpoint, username: connection.account, password: connection.password,
                                  profile: binding, claim: claim,
                                  onExit: { exit in sessionEnded(exit, profile: shownOn) },
                                  reconnect: { reconnect($0) }, pendingSave: pendingSave))
            if !SessionPresenter.present(source, in: anchor.window) {
                connection.password.wipe()
                pendingSave?.wipe()
                LiveSessionSlot.shared.finish(claim)    // never presented: never started
                notice = String(localized: "The session could not be opened in this window. Try again.")
            }
        }
    }

    /// The second copy of a password the person asked to save, for the
    /// session admitted with `binding`: only for a Mac that is saved or will
    /// be, while saved Macs can be written. Otherwise it is wiped now.
    static func passwordSave(for connection: PendingConnection, binding: ProfileBinding, store: ProfileStore,
                             credentials: CredentialStore = .shared) -> PendingCredentialSave? {
        guard let secret = connection.savePassword else { return nil }
        guard connection.target.savedID != nil || connection.save, !store.isReadOnly else {
            secret.wipe()
            return nil
        }
        return PendingCredentialSave(secret, binding: binding, credentials: credentials)
    }

    enum Admission {
        /// Reserved, with the profile it belongs to (attached to the claim)
        /// and the endpoint the password was entered for.
        case admitted(LiveSessionSlot.Claim, ProfileBinding, ConnectionEndpoint)
        /// Nothing was reserved, saved or started, and the password was wiped.
        case refused(String)
    }

    /// Admits a connection confirmed in the credential sheet, in one
    /// main-actor turn, so nothing can change between the checks and the
    /// reservation. It goes ahead only while what the sheet showed still
    /// holds: a saved Mac still names the endpoint and account it showed and
    /// is not being removed, no profile being removed would receive the
    /// session's writes, and the Mac identity saved for the endpoint is still
    /// the one the sheet was shown for (or none was saved then and one is now,
    /// which the session checks). Then the one session is reserved, owning
    /// the endpoint's identity, and the profile is attached to the claim. The
    /// session connects to the endpoint the password was entered for, never
    /// to one read again from the profile.
    static func admit(_ connection: PendingConnection, in window: UIWindow?, store: ProfileStore,
                      slot: LiveSessionSlot = .shared, pins: ProfileStore.PinAccess = .keychain) -> Admission {
        let target = connection.target
        func refuse(_ reason: String) -> Admission {
            connection.password.wipe()
            connection.savePassword?.wipe()
            return .refused(reason)
        }
        if case .saved(let id, let endpoint, let account) = target.destination {
            guard let profile = store.profile(id) else { return refuse(Self.removedNotice) }
            guard profile.endpoint == endpoint, profile.username == account, !store.isRemoving(id) else {
                return refuse(Self.changedNotice)
            }
        }
        guard target.identity.stillAuthorizes(.current(for: target.endpoint, pins: pins)) else { return refuse(Self.changedNotice) }
        let binding = Self.binding(for: connection, endpoint: target.endpoint, in: store)
        guard !store.isRemoving(binding.profileID) else { return refuse(Self.changedNotice) }
        switch Self.reserveLiveSession(in: window, trust: HostTrust.identifier(for: target.endpoint), slot: slot) {
        case .refused(let reason):
            return refuse(reason)
        case .reserved(let claim):
            slot.attach(binding.profileID, to: claim)               // not removable while its session lasts
            return .admitted(claim, binding, target.endpoint)
        }
    }

    enum SavedConnection: Equatable {
        /// Presented, with the saved password.
        case presented
        /// Ask for the password instead: nothing usable was read, nothing stays reserved.
        case askPassword
        /// Nothing connects: refused with what to say, or stopped silently (nil).
        case stopped(String?)
    }

    /// Connects a saved Mac with its saved password, without asking. In
    /// order: this window and protected data allow it; the Mac is still the
    /// one tapped, with the same identity and a saved password; the one
    /// session is reserved (and owns the profile) before anything is read;
    /// the use is recorded on disk, and everything is checked again before
    /// the password is read off the main actor; then, in one main-actor
    /// turn, everything is checked once more and the session presented with
    /// it. Any failure wipes what was read and releases the reservation; a
    /// request no longer admitted reads nothing. The session tells once whether the Mac
    /// accepted the password (its use then ends) or refused it (it is never
    /// used again and is deleted).
    /// `run`: the reconnection this is an attempt of (its own reservation
    /// does not end it). An attempt that presents nothing ends the run, or,
    /// when the window went out of use meanwhile, ends it leaving one intent
    /// to reconnect afresh. `reconnect`: how the session's loss is retried.
    static func connectSaved(_ target: ConnectTarget, in window: UIWindow?, store: ProfileStore,
                             credentials: CredentialStore, slot: LiveSessionSlot = .shared,
                             pins: ProfileStore.PinAccess = .keychain, run: RetryRun? = nil,
                             canConnect: @MainActor () -> Bool,
                             onExit: @escaping @MainActor @Sendable (SessionExit) -> Void,
                             reconnect: (@MainActor @Sendable (RetryRun) -> Void)? = nil,
                             onRejected: @escaping @MainActor @Sendable () -> Void = {},
                             present: @MainActor (SessionSource) -> Bool) async -> SavedConnection {
        let result = await admitSaved(target, in: window, store: store, credentials: credentials, slot: slot,
                                      pins: pins, run: run, canConnect: canConnect, onExit: onExit, reconnect: reconnect,
                                      onRejected: onRejected, present: present)
        if let run {
            switch result {
            case .presented: break
            case .stopped where !canConnect(): _ = run.interrupt()
            case .askPassword, .stopped: run.end()          // asking for the password ends it too
            }
        }
        return result
    }

    private static func admitSaved(_ target: ConnectTarget, in window: UIWindow?, store: ProfileStore,
                                   credentials: CredentialStore, slot: LiveSessionSlot, pins: ProfileStore.PinAccess,
                                   run: RetryRun?, canConnect: @MainActor () -> Bool,
                                   onExit: @escaping @MainActor @Sendable (SessionExit) -> Void,
                                   reconnect: (@MainActor @Sendable (RetryRun) -> Void)?,
                                   onRejected: @escaping @MainActor @Sendable () -> Void,
                                   present: @MainActor (SessionSource) -> Bool) async -> SavedConnection {
        guard canConnect(), run?.isActive != false else { return .stopped(nil) }
        guard case .saved(let id, let endpoint, let account?) = target.destination else { return .askPassword }
        guard store.profile(id) != nil else { return .stopped(Self.removedNotice) }
        func unchanged() -> Bool {
            guard let profile = store.profile(id) else { return false }
            return profile.endpoint == endpoint && profile.username == account && !store.isRemoving(id)
                && target.identity.stillAuthorizes(.current(for: endpoint, pins: pins))
        }
        guard unchanged(), let binding = store.binding(for: id) else { return .stopped(Self.changedNotice) }
        guard let reference = store.savedCredential(of: id) else { return .askPassword }
        let claim: LiveSessionSlot.Claim
        switch Self.reserveLiveSession(in: window, trust: HostTrust.identifier(for: endpoint), slot: slot, run: run) {
        case .refused(let reason): return .stopped(reason)
        case .reserved(let reserved): claim = reserved
        }
        slot.attach(id, to: claim)                                  // not removable while its session lasts
        // Everything that admitted the request, checked again after each wait.
        func stillAdmitted() -> Bool {
            !Task.isCancelled && slot.holds(claim) && canConnect() && unchanged()
                && store.savedCredential(of: id) == reference && SessionPresenter.presenter(in: window) != nil
                && run?.isActive != false
        }
        guard await store.beginCredentialUse(reference) else {
            // Its use could not be recorded: the password is asked for if nothing else changed.
            let ask = stillAdmitted()
            slot.finish(claim)
            return ask ? .askPassword : .stopped(nil)
        }
        // Recording the use was a wait: a request no longer admitted reads
        // nothing. Its use never reached the Mac, so it ends with the
        // password kept.
        guard stillAdmitted() else {
            store.endCredentialUse(reference, discard: false)
            slot.finish(claim)
            return .stopped(nil)
        }
        let read = await credentials.read(reference)
        guard stillAdmitted(), case .secret(let secret) = read else {
            // Nothing reaches the Mac. An item that is gone is no longer referred to;
            // one that cannot be read now is kept, and asked for this time only.
            var absent = false
            switch read {
            case .secret(let unused): unused.wipe()
            case .absent: absent = true
            case .unavailable: break
            }
            let ask = stillAdmitted()
            store.endCredentialUse(reference, discard: absent)
            slot.finish(claim)
            return ask ? .askPassword : .stopped(nil)
        }
        let use = SavedCredentialUse { resolution in
            let rejected = resolution == .rejected
            if rejected { slot.revokeResume() }                     // nothing reconnects with it
            store.endCredentialUse(reference, discard: rejected)
            if rejected { Task { onRejected() } }                   // once the session has ended, the password is asked for
        }
        let source = SessionSource(
            id: "live-\(UUID().uuidString)", clipURL: nil,
            live: LiveRequest(endpoint: endpoint, username: account, password: secret, profile: binding, claim: claim,
                              onExit: onExit, savedCredential: use, retryRun: run, reconnect: reconnect))
        guard present(source) else {
            secret.wipe()
            slot.finish(claim)                                      // never presented: never started
            store.endCredentialUse(reference, discard: false)
            return .stopped(String(localized: "The session could not be opened in this window. Try again."))
        }
        return .presented
    }

    enum Resumption: Equatable {
        case connectSaved(ConnectTarget)
        case askPassword(ConnectTarget)
    }

    /// The intent to reconnect left in `scene`, taken once only when this
    /// window is active and protected data is available (otherwise it stays
    /// pending); nil when there is none or what it names
    /// changed meanwhile (it is then dropped). It reconnects with the saved
    /// password if the Mac has one; otherwise the password is asked for.
    static func resumption(scene: String, canConnect: Bool, store: ProfileStore,
                           slot: LiveSessionSlot = .shared, pins: ProfileStore.PinAccess = .keychain) -> Resumption? {
        guard canConnect, let intent = slot.takeResume(scene: scene),
              let profile = store.profile(intent.profileID), profile.endpoint == intent.endpoint,
              !store.isRemoving(profile.id), intent.identity.stillAuthorizes(.current(for: intent.endpoint, pins: pins))
        else { return nil }
        let target = ConnectTarget(destination: .saved(profile.id, profile.endpoint, account: profile.username),
                                   title: Self.displayName(profile), address: profile.endpoint.inputText,
                                   account: intent.account, identity: intent.identity)
        let saved = profile.username == intent.account && store.savedCredential(of: profile.id) != nil
        return saved ? .connectSaved(target) : .askPassword(target)
    }

    static let removedNotice = String(localized: "This Mac was removed, so Vicinia did not connect.")
    static let changedNotice = String(localized: "This Mac or its saved identity changed after its password was asked for, so Vicinia did not connect. Connect again to review it.")

    /// The profile a connection belongs to: a saved Mac as saved (another
    /// account typed for it is a new connection, saved at its first desktop,
    /// and so is a password saved for a Mac saved without an account: a saved
    /// password belongs to an account), a nearby Mac to save at its first
    /// desktop, or nothing saved at all.
    static func binding(for connection: PendingConnection, endpoint: ConnectionEndpoint, in store: ProfileStore) -> ProfileBinding {
        switch connection.target.destination {
        case .saved(let id, _, _):
            if let profile = store.profile(id),
               profile.username == connection.account || (profile.username == nil && connection.savePassword == nil),
               let binding = store.binding(for: id) {
                return binding
            }
            return store.binding(host: endpoint.host, port: endpoint.port, username: connection.account)
        case .unsaved(_, let name):
            return connection.save
                ? store.binding(host: endpoint.host, port: endpoint.port, username: connection.account, name: name)
                : store.unsavedBinding()
        }
    }

    private func sessionEnded(_ exit: SessionExit, profile: UUID) {
        switch exit {
        case .closed(let issue):
            guard let issue, issue != .cancelled else { return }       // Close and Cancel are not failures
            if store.profile(profile) != nil { issues[profile] = issue } else { notice = issue.message }
        case .reviewIdentity(let endpoint, let presented):
            sheet = .review(endpoint, presented: presented)
        }
    }

    private func forgetPassword(_ id: UUID) {
        let name = name(of: id)
        Task { if let told = await Self.forgetSavedPassword(of: id, name: name, in: store) { notice = told } }
    }

    /// Forgets the saved password of one Mac, as the person asked: its
    /// reference is cleared and written, then the item deleted. What to tell
    /// once the outcome of all of that is known, or nil when nothing was tried.
    static func forgetSavedPassword(of id: UUID, name: String, in store: ProfileStore) async -> String? {
        guard store.profile(id)?.credentialReference != nil else { return nil }
        return forgetPasswordNotice(await store.forgetCredential(of: id), name: name)
    }

    /// Says that the password was forgotten only when its item is gone.
    static func forgetPasswordNotice(_ outcome: ProfileStore.ForgetOutcome, name: String) -> String {
        switch outcome {
        case .forgotten: String(localized: "The saved password for “\(name)” was forgotten.")
        case .notDeleted: String(localized: "Vicinia stopped using the saved password for “\(name)”, but couldn't delete it from this device.")
        case .notSaved: String(localized: "Vicinia stopped using the saved password for “\(name)”, but the change couldn't be saved, so it may be used again after Vicinia restarts.")
        case .unchanged: String(localized: "The saved password for “\(name)” can't be forgotten right now. Nothing changed.")
        }
    }

    private func requestRemoval(_ id: UUID) {
        switch store.removal(of: id) {
        case .success(let confirmation): removal = confirmation
        case .failure(let refusal): notice = Self.removalNotice(.failure(refusal), name: name(of: id))
        }
    }

    private var removalTitle: Text {
        Text("Remove “\(removal.map { name(of: $0.profileID) } ?? "")”?")
    }

    private func remove(_ confirmation: ProfileStore.RemovalConfirmation) async {
        let shown = name(of: confirmation.profileID)
        let result = await store.remove(confirmation)
        if case .success = result { issues[confirmation.profileID] = nil }
        notice = Self.removalNotice(result, name: shown)
    }

    private func startRename(_ profile: ConnectionProfile) {
        renameText = profile.name ?? ""
        renaming = profile.id
    }

    private func rename(_ id: UUID) {
        let name = renameText.trimmingCharacters(in: .whitespaces)
        if case .failure(let error) = store.rename(id, to: name.isEmpty ? nil : name) {
            notice = MacEditor.message(error)
        }
    }

    private func present(_ source: SessionSource) {
        SessionPresenter.present(source, in: anchor.window)
    }

    @ViewBuilder private func sheetContent(_ sheet: CatalogSheet) -> some View {
        switch sheet {
        case .add:
            MacEditor(profileID: nil) { endpoint, name, account in requestUnsaved(endpoint, name: name, account: account) }
        case .edit(let id):
            MacEditor(profileID: id) { _, _, _ in }
        case .connect(let target, let rejected):
            CredentialSheet(target: target, canSave: !store.isReadOnly, rejected: rejected) { account, password, save, savePassword in
                handoff.hold(PendingConnection(target: target, account: account, password: password, save: save,
                                               savePassword: savePassword))
                self.sheet = nil
            }
        case .review(let endpoint, let presented):
            IdentityReviewSheet(endpoint: endpoint, presented: presented)
        case .settings:
            CatalogSettings()
        case .help:
            CatalogHelp()
        }
    }

    // MARK: messages

    enum Reservation: Equatable {
        case reserved(LiveSessionSlot.Claim)
        case refused(String)
    }

    /// The single-session claim for a request made in `window`, taken before
    /// any side effect: refused when another window's session is live, or when
    /// this window cannot present a session now. `trust` (the endpoint's trust
    /// identifier) is owned by the claim until its teardown has completed.
    static func reserveLiveSession(in window: UIWindow?, trust: String? = nil, slot: LiveSessionSlot = .shared,
                                   run: RetryRun? = nil) -> Reservation {
        guard SessionPresenter.presenter(in: window) != nil else {
            return .refused(String(localized: "The session could not be opened in this window. Try again."))
        }
        guard let claim = slot.claim(trust: trust, run: run, scene: window?.windowScene?.session.persistentIdentifier) else {
            return .refused(busyNotice)
        }
        return .reserved(claim)
    }

    static let busyNotice = String(localized: "Another Mac session is open in another window. Close it there before connecting here.")
    static let redirectedNotice = String(localized: "Another window has a Mac session open, so Vicinia brought it forward. Close that session before connecting here.")

    /// A connection requested in `window` while another window's session is
    /// reserved, connecting or live is never made here: before anything is
    /// read or reserved, that window is brought forward instead (`activate`:
    /// false when it cannot be). What to say here, or nil when the request may
    /// go ahead (no such session, or it is this window's own). A session
    /// still closing, or an intent to reconnect, does not hold the request.
    static func redirect(from window: UIWindow?, slot: LiveSessionSlot = .shared, activate: (String) -> Bool) -> String? {
        guard slot.isLive else { return nil }
        guard let owner = slot.liveScene else { return busyNotice }
        guard owner != window?.windowScene?.session.persistentIdentifier else { return nil }
        return activate(owner) ? redirectedNotice : busyNotice
    }

    /// Asks the system to bring the window of `scene` forward; false when it
    /// is not open. `failed` is called if the system then refuses.
    static func activateScene(_ scene: String, failed: @escaping @MainActor @Sendable () -> Void) -> Bool {
        guard let session = UIApplication.shared.openSessions.first(where: { $0.persistentIdentifier == scene }) else {
            return false
        }
        UIApplication.shared.activateSceneSession(for: UISceneSessionActivationRequest(session: session)) { _ in
            Task { @MainActor in failed() }
        }
        return true
    }

    /// Saved Mac settings that could not be read are kept, never overwritten; say so.
    static func storeNotice(_ issue: ProfileStore.LoadIssue?) -> String? {
        switch issue {
        case .unreadable(let aside?): String(localized: "Saved Mac settings could not be read. They were kept as \(aside); defaults apply.")
        case .unreadable(nil): String(localized: "Saved Mac settings could not be read. They were kept unchanged; defaults apply.")
        case .newerSchema: String(localized: "Saved Mac settings come from a newer Vicinia. They are kept unchanged; changes are not saved.")
        case nil: nil
        }
    }

    /// What the removal confirmation says, including whether the Mac's saved
    /// identity is forgotten too.
    static func removalMessage(_ confirmation: ProfileStore.RemovalConfirmation, name: String) -> String {
        let address = confirmation.endpoint.inputText
        if confirmation.forgetsIdentity {
            return String(localized: "“\(name)” is removed from My Macs, and the Mac identity saved for \(address) is forgotten too: no other saved Mac uses it. The next connection to that address saves the Mac's identity again.")
        }
        if !confirmation.unreadable.isEmpty {
            return String(localized: "“\(name)” is removed from My Macs. The Mac identity saved for \(address) could not be read, so it is kept.")
        }
        if !confirmation.shared.isEmpty {
            return String(localized: "“\(name)” is removed from My Macs. The Mac identity saved for \(address) is kept because other saved Macs use it.")
        }
        return String(localized: "“\(name)” is removed from My Macs.")
    }

    /// What happened, after a removal was confirmed.
    static func removalNotice(_ result: Result<ProfileStore.IdentityOutcome, ProfileStore.RemovalRefusal>, name: String) -> String {
        switch result {
        case .success(.forgotten): String(localized: "“\(name)” was removed, and its saved Mac identity was forgotten.")
        case .success(.kept): String(localized: "“\(name)” was removed. Its saved Mac identity is kept because other saved Macs use it.")
        case .success(.retained): String(localized: "“\(name)” was removed. Its saved Mac identity was kept because it could not be checked or forgotten.")
        case .success(.none): String(localized: "“\(name)” was removed.")
        case .failure(.notSaved): String(localized: "“\(name)” could not be removed because the change could not be saved. Nothing was forgotten.")
        case .failure(.changed): String(localized: "“\(name)” or its saved identity changed, so nothing was removed. Try again.")
        case .failure(.inUse): String(localized: "A session for “\(name)” is open or still closing. Close it, then try again.")
        case .failure(.unavailable): String(localized: "Saved Macs can't be changed right now, so nothing was removed.")
        case .failure(.notFound): String(localized: "“\(name)” was already removed.")
        }
    }

    /// Why nothing was forgotten for `endpoint`.
    static func repairNotice(_ refusal: ProfileStore.RepairRefusal, _ endpoint: ConnectionEndpoint) -> String {
        let address = endpoint.inputText
        return switch refusal {
        case .nothingSaved: String(localized: "No Mac identity is saved for \(address), so nothing was forgotten.")
        case .inUse: String(localized: "A session for \(address) is open or still closing. Close it, then try again.")
        case .unavailable: String(localized: "Saved Mac settings could not be read reliably, so no identity was forgotten.")
        case .changed: String(localized: "The identity saved for \(address), or the connections that use it, changed. Nothing was forgotten; review it again.")
        case .failed: String(localized: "The identity saved for \(address) could not be read or forgotten, so it was kept.")
        }
    }

    /// Names the address and the saved connections that use its identity.
    static func repairMessage(_ repair: ProfileStore.IdentityRepair) -> String {
        let address = repair.endpoint.inputText
        return switch repair.profiles.count {
        case 0: String(localized: "Vicinia will forget the Mac identity saved for \(address). Only this identity is forgotten, and Vicinia does not reconnect.")
        case 1: String(localized: "Vicinia will forget the Mac identity saved for \(address). 1 saved Mac connection uses it and saves the Mac's identity again when it next connects. Only this identity is forgotten, and Vicinia does not reconnect.")
        case let n: String(localized: "Vicinia will forget the Mac identity saved for \(address). \(n) saved Mac connections use it and save the Mac's identity again when they next connect. Only this identity is forgotten, and Vicinia does not reconnect.")
        }
    }

    // MARK: developer tools

    #if DEBUG && VICINIA_DEVELOPER_TOOLS
    /// Developer-tools sections for the grid layout; the list shows the same actions.
    private var developerToolsBox: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recorded HPSS clips (Diagnostics)").font(.headline)
            if clips.isEmpty {
                Text("No .vclip files. Copy one into Library/Application Support/Diagnostics of the app container.")
                    .foregroundStyle(.secondary)
            }
            ForEach(clips, id: \.self) { url in
                Button(url.lastPathComponent) { present(SessionSource(id: url.path(), clipURL: url)) }
            }
            Divider()
            Text("Diagnostics").font(.headline)
            Button("Measure session viewport") { present(SessionSource(id: "measure", clipURL: nil)) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 12))
    }

    /// Sample discovery for the developer-tools samples section and Refresh button.
    private func reload() {
        let folder = DiagnosticsStorage.directory
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        clips = files.filter { $0.pathExtension == "vclip" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    #endif

    #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
    /// Launch arguments for scripted physical tests: `-autoplay <file.vclip>`
    /// or `-autoplay measure`.
    private func handleAutoplay() {
        guard !autoplayHandled, let name = UserDefaults.standard.string(forKey: "autoplay") else { return }
        autoplayHandled = true
        if name == "measure" {
            present(SessionSource(id: "measure", clipURL: nil))
        } else {
            let url = DiagnosticsStorage.directory.appending(path: name)
            present(SessionSource(id: url.path(), clipURL: url))
        }
    }
    #endif
}

/// What the catalog shows over itself.
enum CatalogSheet: Identifiable {
    case add
    case edit(UUID)
    /// `rejected`: the Mac refused the saved password, which was removed.
    case connect(ConnectTarget, rejected: Bool = false)
    case review(ConnectionEndpoint, presented: String?)
    case settings
    case help

    var id: String {
        switch self {
        case .add: "add"
        case .edit(let id): "edit-\(id.uuidString)"
        case .connect(let target, _): "connect-\(target.id.uuidString)"
        case .review(let endpoint, _): "review-\(endpoint.inputText)"
        case .settings: "settings"
        case .help: "help"
        }
    }
}

/// A Mac the person asked to connect to, as the credential sheet shows it:
/// fixed when the sheet is made, and checked again before the session is
/// admitted.
struct ConnectTarget: Equatable {
    enum Destination: Equatable {
        /// A saved Mac, with the endpoint and account saved for it when the
        /// sheet was made: connects to that endpoint, only while the profile
        /// still names it and that account (a rename does not matter).
        case saved(UUID, ConnectionEndpoint, account: String?)
        /// A Mac not saved (nearby, or typed while saved Macs are read-only).
        case unsaved(ConnectionEndpoint, name: String?)
    }

    /// The Mac identity saved for the endpoint when the sheet was made.
    enum Identity: Equatable {
        /// None saved: the first connection saves the one the Mac presents.
        case firstUse
        case saved(fingerprint: String)
        /// The Keychain could not be read (the session itself then stops before signing in).
        case unreadable

        static func current(for endpoint: ConnectionEndpoint, pins: ProfileStore.PinAccess = .keychain) -> Identity {
            do {
                return try pins.pinned(HostTrust.identifier(for: endpoint)).map { .saved(fingerprint: $0) } ?? .firstUse
            } catch {
                return .unreadable
            }
        }

        /// Whether connecting with the identity saved `now` is what the sheet
        /// was shown for: the same state, or none saved then and one now (the
        /// session then checks the Mac against it, so nothing is accepted that
        /// would not have been). A saved identity that is gone, replaced or
        /// unreadable now is not.
        func stillAuthorizes(_ now: Identity) -> Bool {
            switch (self, now) {
            case (.firstUse, .saved): true
            default: self == now
            }
        }
    }

    let id = UUID()
    let destination: Destination
    let title: String
    let address: String
    /// Prefilled account name.
    let account: String
    let identity: Identity

    /// The endpoint the password is entered for.
    var endpoint: ConnectionEndpoint {
        switch destination {
        case .saved(_, let endpoint, _), .unsaved(let endpoint, _): endpoint
        }
    }

    /// No identity is known to be saved for the address: the first-use explanation applies.
    var firstUse: Bool { if case .saved = identity { false } else { true } }

    var savedID: UUID? { if case .saved(let id, _, _) = destination { id } else { nil } }

    /// A saved Mac, as it is saved now.
    @MainActor static func saved(_ profile: ConnectionProfile, pins: ProfileStore.PinAccess = .keychain) -> ConnectTarget {
        ConnectTarget(destination: .saved(profile.id, profile.endpoint, account: profile.username), title: RootView.displayName(profile),
                      address: profile.endpoint.inputText, account: profile.username ?? "",
                      identity: .current(for: profile.endpoint, pins: pins))
    }

    /// A Mac not saved, at `endpoint`.
    @MainActor static func unsaved(_ endpoint: ConnectionEndpoint, name: String?, account: String?,
                        pins: ProfileStore.PinAccess = .keychain) -> ConnectTarget {
        ConnectTarget(destination: .unsaved(endpoint, name: name), title: name ?? endpoint.inputText,
                      address: endpoint.inputText, account: account ?? "", identity: .current(for: endpoint, pins: pins))
    }
}

/// A connection confirmed with its password; the password is consumed by the
/// session's sign-in, or wiped when the connection does not start.
struct PendingConnection {
    let target: ConnectTarget
    let account: String
    let password: SecretBytes
    /// Save an unsaved Mac to My Macs after its first presented desktop.
    let save: Bool
    /// A second copy of the password, to save after the Mac accepted it (nil: not saved).
    var savePassword: SecretBytes? = nil
}

/// The connection confirmed in a credential sheet, from Connect until the
/// sheet has gone: then taken once and started. If the catalog goes away
/// first, it is abandoned and its password wiped, so a later dismissal finds
/// nothing to start. A taken connection belongs to whoever took it.
@MainActor final class CredentialHandoff {
    private var pending: PendingConnection?

    /// A view's stored default: created wherever the view value is.
    nonisolated init() {}

    /// Holds `connection`; one held before is abandoned.
    func hold(_ connection: PendingConnection) {
        abandon()
        pending = connection
    }

    /// The held connection, once.
    func take() -> PendingConnection? {
        defer { pending = nil }
        return pending
    }

    /// Wipes the held password (and its copy to save) and drops the connection.
    func abandon() {
        pending?.password.wipe()
        pending?.savePassword?.wipe()
        pending = nil
    }
}

/// One Mac in the grid or the list: its picture (a saved Mac's stored
/// preview, else a generic Mac symbol), its name, and its status in words.
struct MacTileContent {
    let name: String
    /// A saved Mac: its account, only where another saved Mac has its name
    /// (never its address). A nearby Mac: the address it announces.
    let detail: String?
    /// `.some(nil)`: a saved Mac never connected; nil: not a saved Mac.
    let lastConnection: Date??
    /// A saved Mac that announces Screen Sharing on this network now. It was
    /// seen, nothing more: not signed in to, not checked, maybe not reachable.
    let nearby: Bool
    let issue: ConnectionIssue?
    /// A saved Mac's stored preview, with the number that changes with its picture.
    var preview: (id: UUID, revision: Int)? = nil

    var accessibilityValue: String {
        var parts: [String] = []
        if nearby { parts.append(String(localized: "Seen on this network, not checked")) }
        if let issue { parts.append(issue.shortTitle) }
        switch lastConnection {
        case .some(.some(let date)): parts.append(String(localized: "Last connected \(date.formatted(.relative(presentation: .named)))"))
        case .some(.none): parts.append(String(localized: "Never connected"))
        case .none: break
        }
        if let detail { parts.append(detail) }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder var status: some View {
        if let issue {
            Label(issue.shortTitle, systemImage: "exclamationmark.triangle")
        }
        switch lastConnection {
        case .some(.some(let date)): Text("Last connected \(date, format: .relative(presentation: .named))")
        case .some(.none): Text("Never connected")
        case .none: EmptyView()
        }
    }
}

/// A Mac's picture, 16:10: the stored preview fitted whole inside it, or a
/// generic Mac symbol while there is none. A saved Mac seen nearby carries a
/// green badge with a symbol (its meaning is in the accessibility value; it
/// is never color alone).
private struct MacPicture: View {
    let content: MacTileContent
    var compact = false
    @State private var picture: UIImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: compact ? 6 : 10, style: .continuous)
        shape.fill(Color(.tertiarySystemFill))
            .aspectRatio(16.0 / 10.0, contentMode: .fit)
            .overlay {
                if let picture {
                    Image(uiImage: picture).resizable().scaledToFit()
                } else {
                    Image(systemName: "desktopcomputer")
                        .font(compact ? .title3 : .system(size: 34))
                        .foregroundStyle(.tint)
                }
            }
            .clipShape(shape)
            .overlay(alignment: .topTrailing) {
                if content.nearby {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: compact ? 8 : 11, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(compact ? 3 : 5)
                        .background(Color(.systemGreen), in: .circle)
                        .padding(compact ? -3 : 6)
                }
            }
            .accessibilityHidden(true)
            // Read when the tile appears and whenever the stored picture changes.
            .task(id: content.preview?.revision) {
                if let id = content.preview?.id { picture = await MacPreviewStore.shared.image(for: id) } else { picture = nil }
            }
    }
}

private struct MacTile: View {
    let content: MacTileContent

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MacPicture(content: content)
            VStack(alignment: .leading, spacing: 3) {
                Text(content.name).font(.headline).lineLimit(2)
                if let detail = content.detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                VStack(alignment: .leading, spacing: 4) { content.status }
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .padding(10)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
        .contentShape(.rect(cornerRadius: 16))
        .hoverEffect()
    }
}

private struct MacRow: View {
    let content: MacTileContent
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// The picture is twice as wide, except at accessibility text sizes,
    /// where the text keeps the room.
    private var pictureWidth: CGFloat {
        dynamicTypeSize.isAccessibilitySize ? 64 : 128
    }

    var body: some View {
        HStack(spacing: 14) {
            MacPicture(content: content, compact: true)
                .frame(width: pictureWidth)
            VStack(alignment: .leading, spacing: 3) {
                Text(content.name).font(.headline)
                if let detail = content.detail {
                    Text(detail).font(.subheadline).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) { content.status }
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
        .padding(.vertical, 4)
    }
}

/// A nearby-discovery state with what the person can do about it.
private struct NearbyNotice<Actions: View>: View {
    let title: LocalizedStringKey
    let message: LocalizedStringKey
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(message).font(.subheadline).foregroundStyle(.secondary)
            ViewThatFits {
                HStack(spacing: 12) { actions }
                VStack(alignment: .leading, spacing: 8) { actions }
            }
            .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The window that hosts a view, read from UIKit (SwiftUI does not expose it).
/// It is still that window while a full-screen session view covers the view
/// (UIKit then takes the view out of the window): the session is presented,
/// replaced and reconnected in it.
@MainActor final class WindowAnchor {
    weak var window: UIWindow?
    /// A view's stored default: created wherever the view value is.
    nonisolated init() {}
}

private struct WindowReader: UIViewRepresentable {
    let anchor: WindowAnchor

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.anchor = anchor
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) { view.anchor = anchor }

    final class AnchorView: UIView {
        weak var anchor: WindowAnchor? { didSet { noteWindow() } }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            noteWindow()
        }
        private func noteWindow() {
            if let window { anchor?.window = window }
        }
    }
}
