// Vicinia tests — the home screen is the connection catalog in every build,
// with no transitional host/user/password form left; development and
// diagnostic sections appear only with the VICINIA_DEVELOPER_TOOLS opt-in.
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import Vicinia

@Suite("Home screen production cleanup")
struct HomeScreenTests {
    /// Stored-property labels of RootView (backing storage of `@State clips`
    /// is reflected with a compiler-added underscore prefix). Developer-tools
    /// state is compiled in only with `VICINIA_DEVELOPER_TOOLS`, so the labels
    /// observe which configuration the app module was built with. Suffix
    /// matching keeps the test independent of the exact prefix mangling.
    @MainActor private static func storageLabels() -> Set<String> {
        Set(Mirror(reflecting: RootView()).children.compactMap(\.label))
    }

    /// The catalog replaced the transitional form: no address, account or
    /// password is held by the home screen itself (the password lives only in
    /// the credential sheet until the session consumes it).
    @Test("The catalog replaces the transitional connection form in every configuration")
    @MainActor func catalogStateReplacesTheForm() {
        let labels = Self.storageLabels()
        #expect(labels.contains(where: { $0.hasSuffix("search") }))
        #expect(labels.contains(where: { $0.hasSuffix("sheet") }))
        for removed in ["host", "user", "password"] {
            #expect(!labels.contains(where: { $0.hasSuffix(removed) }), "transitional state \(removed)")
        }
    }

    @Test("Sample-discovery state requires the developer-tools opt-in")
    @MainActor func sampleStateDeveloperToolsOnly() {
        let labels = Self.storageLabels()
        #if DEBUG && VICINIA_DEVELOPER_TOOLS
        #expect(labels.contains(where: { $0.hasSuffix("clips") }))
        #else
        #expect(!labels.contains(where: { $0.hasSuffix("clips") }))
        #endif
    }
}
