// Vicinia 1.0 — universal iPad/iPhone HPSS client.
// SPDX-License-Identifier: MIT

import SwiftUI

@main
struct ViciniaApp: App {
    init() {
        // Before any scene: the app's own earlier diagnostic output leaves Documents, which Files shows.
        DiagnosticsStorage.moveEarlierOutput()
        Task.detached(priority: .utility) { FileTransferStorage.shared.removeEarlierStaging() }
        LiveSessionSlot.shared.observeSceneDisconnections()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}
