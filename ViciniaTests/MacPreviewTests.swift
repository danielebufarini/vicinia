// Vicinia tests — saved Mac previews: the store (one bounded picture per
// profile, written in one step in a directory excluded from backups, gone
// with the profile), the still picture of the whole desktop without local
// overlays, and the session that takes a preview at its first desktop when
// the Mac has none and refreshes it when it is closed or left. Each test
// uses its own directory.
// SPDX-License-Identifier: MIT

import CoreVideo
import Foundation
import Metal
import Testing
import UIKit
@testable import Vicinia

/// A directory of its own, removed with the test. The name contains a space, like Application Support.
private final class PreviewDirectory: Sendable {
    let url = FileManager.default.temporaryDirectory.appending(path: "vicinia previews \(UUID().uuidString)")
    var previews: URL { url.appending(path: "MacPreviews") }
    deinit { try? FileManager.default.removeItem(at: url) }

    var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: previews.path(percentEncoded: false))) ?? []).sorted() }
    func preview(_ id: UUID) -> URL { previews.appending(path: "\(id.uuidString).jpg") }
    func bytes(_ id: UUID) -> Data? { try? Data(contentsOf: preview(id)) }
}

/// A plain picture; `level` tells two of them apart.
private func picture(_ width: Int = 1600, _ height: Int = 1000, level: CGFloat = 0.4) -> CGImage {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(gray: level, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(gray: 1 - level, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width / 4, height: height / 4))
    return context.makeImage()!
}

private func settle() async { try? await Task.sleep(for: .milliseconds(150)) }

@MainActor
@Suite("Mac preview store")
struct MacPreviewStoreTests {
    /// One bounded JPEG named by the profile, in a directory excluded from
    /// backups, found again after a restart.
    @Test func aPreviewIsStoredBoundedAndOutOfBackups() async throws {
        let d = PreviewDirectory(), store = MacPreviewStore(directory: d.previews), id = UUID()
        #expect(store.revisions[id] == nil)
        #expect(await store.save(picture(3200, 2000), for: id, capture: store.beginCapture(of: id)))
        #expect(store.revisions[id] != nil && d.names == ["\(id.uuidString).jpg"])
        let data = try #require(d.bytes(id))
        let stored = try #require(UIImage(data: data)?.cgImage)
        #expect(stored.width == MacPreviewStore.maximumSide && stored.height == 600)       // 16:10 kept, never cropped
        #expect(data.count <= MacPreviewStore.maximumBytes)
        #expect(try d.previews.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let shown = await store.image(for: id), absent = await store.image(for: UUID())
        #expect(shown != nil && absent == nil)
        let restarted = MacPreviewStore(directory: d.previews)
        #expect(restarted.revisions[id] != nil)
        #expect(await restarted.image(for: id) != nil)
    }

    /// A later picture takes the place of the earlier one in one step; one
    /// that cannot be written leaves the earlier one.
    @Test func aLaterPictureReplacesTheEarlierOneOrLeavesIt() async throws {
        let d = PreviewDirectory(), store = MacPreviewStore(directory: d.previews), id = UUID()
        #expect(await store.save(picture(level: 0.2), for: id, capture: store.beginCapture(of: id)))
        let first = try #require(d.bytes(id)), revision = store.revisions[id]
        #expect(await store.save(picture(level: 0.8), for: id, capture: store.beginCapture(of: id)))
        let second = try #require(d.bytes(id))
        #expect(second != first && store.revisions[id] != revision && d.names == ["\(id.uuidString).jpg"])
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: d.previews.path(percentEncoded: false))
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d.previews.path(percentEncoded: false)) }
        #expect(await store.save(picture(level: 0.5), for: id, capture: store.beginCapture(of: id)) == false)
        #expect(d.bytes(id) == second && d.names == ["\(id.uuidString).jpg"])
    }

    /// A picture that is ready after a later capture of the same Mac began,
    /// or after the Mac's preview was given up, is obsolete and never
    /// written: not over the newer picture, and not back where none should be.
    /// Another Mac's captures do not matter.
    @Test func thePictureOfAnObsoleteCaptureIsNeverWritten() async throws {
        let d = PreviewDirectory(), store = MacPreviewStore(directory: d.previews), id = UUID(), other = UUID()
        let earlier = store.beginCapture(of: id)
        _ = store.beginCapture(of: other)
        let later = store.beginCapture(of: id)
        #expect(await store.save(picture(level: 0.8), for: id, capture: later))
        let newer = try #require(d.bytes(id))
        #expect(await store.save(picture(level: 0.2), for: id, capture: earlier) == false)
        #expect(d.bytes(id) == newer)

        let underWay = store.beginCapture(of: id), unrelated = store.beginCapture(of: other)
        store.revoke(id)                                                                  // edited, removed or its identity repaired
        #expect(await store.save(picture(level: 0.2), for: id, capture: underWay) == false)
        #expect(d.names.isEmpty && store.revisions[id] == nil)
        #expect(await store.save(picture(), for: other, capture: unrelated))
        #expect(await store.save(picture(), for: id, capture: store.beginCapture(of: id)))  // its next capture is kept
        #expect(d.names.count == 2)
    }

    /// A profile that was removed, or names another Mac or account, keeps no
    /// picture; nothing of another's is touched.
    @Test func aRevokedProfileKeepsNoPicture() async {
        let d = PreviewDirectory(), store = MacPreviewStore(directory: d.previews), a = UUID(), b = UUID()
        for id in [a, b] { #expect(await store.save(picture(), for: id, capture: store.beginCapture(of: id))) }
        store.revoke(a)
        #expect(d.names == ["\(b.uuidString).jpg"] && store.revisions[a] == nil && store.revisions[b] != nil)
    }

    /// The launch sweep removes whatever is not a saved Mac's picture, once.
    @Test func theSweepKeepsOnlyThePicturesOfSavedMacs() async throws {
        let d = PreviewDirectory(), kept = UUID(), gone = UUID()
        let first = MacPreviewStore(directory: d.previews)
        for id in [kept, gone] { #expect(await first.save(picture(), for: id, capture: first.beginCapture(of: id))) }
        let leftover = d.previews.appending(path: "leftover")
        try Data("x".utf8).write(to: leftover)
        try Data().write(to: d.previews.appending(path: "\(kept.uuidString).declined"))   // as an earlier build left it

        let store = MacPreviewStore(directory: d.previews)
        store.sweep(keeping: [kept])
        #expect(d.names == ["\(kept.uuidString).jpg"] && store.revisions.keys.elementsEqual([kept]))
        try Data("x".utf8).write(to: leftover)
        store.sweep(keeping: [])                                                          // once per launch
        #expect(d.names.count == 2)
    }

    /// No preview exceeds the stored side or, whatever it shows, the byte limit.
    @Test func aPreviewIsBounded() throws {
        let wide = try #require(MacPreviewStore.jpeg(picture(4000, 1000)).flatMap { UIImage(data: $0)?.cgImage })
        #expect(wide.width == 960 && wide.height == 240)
        let small = try #require(MacPreviewStore.jpeg(picture(640, 400)).flatMap { UIImage(data: $0)?.cgImage })
        #expect(small.width == 640 && small.height == 400)                                // never enlarged
        // Noise compresses worst: a deterministic picture of it, at the largest stored size.
        let side = MacPreviewStore.maximumSide
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var noise = [UInt8](repeating: 255, count: side * side * 4)
        for i in noise.indices where i % 4 != 3 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            noise[i] = UInt8(truncatingIfNeeded: state >> 33)
        }
        let provider = try #require(CGDataProvider(data: Data(noise) as CFData))
        let image = try #require(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                         provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let worst = MacPreviewStore.jpeg(image)
        #expect((worst?.count ?? 0) <= MacPreviewStore.maximumBytes)
        #expect(worst.map { $0.count > 200_000 } ?? true)                                 // it was not an easy picture
    }
}

@MainActor
@Suite("Desktop still picture")
struct DesktopStillTests {
    nonisolated private static let pixelFormat = kCVPixelFormatType_444YpCbCr8BiPlanarFullRange

    nonisolated private static func buffer(width: Int, height: Int, luma: UInt8) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true, kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, pixelFormat, attributes as CFDictionary, &pb) == kCVReturnSuccess,
              let pb, CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        for (plane, value) in [(0, luma), (1, UInt8(128))] {                              // neutral chroma: a grey
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane) else { return nil }
            memset(base, Int32(value), CVPixelBufferGetBytesPerRowOfPlane(pb, plane) * CVPixelBufferGetHeightOfPlane(pb, plane))
        }
        return pb
    }

    /// Whether Metal here can read the planes of a 4:4:4 biplanar buffer, as the renderer does.
    nonisolated static let mapsDecodedBuffers: Bool = {
        guard let device = MTLCreateSystemDefaultDevice(), let pb = buffer(width: 16, height: 16, luma: 0) else { return false }
        var cache: CVMetalTextureCache?, texture: CVMetalTexture?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return false }
        return CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, pb, nil, .rg8Unorm, 16, 16, 1, &texture) == kCVReturnSuccess
            && texture.flatMap(CVMetalTextureGetTexture) != nil
    }()

    private static let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 1600, canvasHeight: 800,
                                             pictureWidth: 1600, pictureHeight: 200, cropTop: 0, visibleHeight: 200)
    private static let levels: [UInt8] = [40, 90, 150, 220]

    private func renderer(layer: CAMetalLayer = CAMetalLayer(),
                          stripes present: [Bool] = [true, true, true, true]) throws -> DesktopRenderer {
        let mailbox = DesktopUpdateMailbox(), stats = RenderStats()
        let renderer = try DesktopRenderer(layer: layer, mailbox: mailbox, stats: stats, evidence: EvidenceLog())
        mailbox.reset(generation: 1, layout: Self.layout)
        let stripes: [DecodedStripe?] = try Self.levels.enumerated().map { i, level in
            guard present[i] else { return nil }
            let pb = try #require(Self.buffer(width: 1600, height: 200, luma: level))
            return DecodedStripe(pixelBuffer: pb, stripe: i, rtpTimestamp: 1, generation: 1, auSequence: 1, submitNanos: 0, decodedNanos: 0)
        }
        renderer.shown = DesktopSnapshot(updateSequence: 1, rtpTimestamp: 1, generation: 1, layout: Self.layout,
                                        stripes: stripes, changedStripes: [], newestSubmitNanos: 0)
        stats.update { $0.lastPresented = RenderStats.UpdateID(generation: 1, rtpTimestamp: 1) }
        return renderer
    }

    /// The grey of the pixel at (x, y), from the picture's own bytes.
    private func grey(_ image: CGImage, _ x: Int, _ y: Int) throws -> Int {
        let data = try #require(image.dataProvider?.data as Data?)
        return Int(data[y * image.bytesPerRow + x * 4 + 1])
    }

    /// The whole desktop, stripe by stripe, whatever the local view shows:
    /// no cursor, no press indicator, no zoom or pan.
    @Test(.enabled(if: DesktopStillTests.mapsDecodedBuffers, "needs Metal mapping of 4:4:4 biplanar buffers (physical device)"))
    func theStillIsTheWholeDesktopWithoutLocalOverlays() async throws {
        let renderer = try renderer()
        renderer.viewportPixels = CGRect(x: 0, y: 0, width: 800, height: 400)
        renderer.moveCursor(to: CGPoint(x: 100, y: 100))
        renderer.setCursor(nil, visible: true)
        renderer.showsPressIndicator = true
        renderer.changeZoom(by: 3)
        renderer.changePan(by: CGPoint(x: 120, y: 60))
        let image = try #require(await renderer.still())
        #expect(image.width == 1600 && image.height == 800)
        for (i, level) in Self.levels.enumerated() {
            for x in [0, 100, 105, 799, 1599] {
                for y in [i * 200, i * 200 + 100, i * 200 + 105, i * 200 + 199] {
                    let value = try grey(image, x, y)
                    #expect(abs(value - Int(level)) <= 2, "stripe \(i) at \(x),\(y)")
                }
            }
        }
    }

    /// A desktop larger than the limit is scaled down whole.
    @Test(.enabled(if: DesktopStillTests.mapsDecodedBuffers, "needs Metal mapping of 4:4:4 biplanar buffers (physical device)"))
    func aLargeDesktopIsScaledDownWhole() async throws {
        let mailbox = DesktopUpdateMailbox(), stats = RenderStats()
        let renderer = try DesktopRenderer(layer: CAMetalLayer(), mailbox: mailbox, stats: stats, evidence: EvidenceLog())
        let layout = StripeLayout(rule: .codedStack, stripeCount: 2, canvasWidth: 3840, canvasHeight: 2160,
                                  pictureWidth: 3840, pictureHeight: 1080, cropTop: 0, visibleHeight: 1080)
        mailbox.reset(generation: 5, layout: layout)
        let stripes: [DecodedStripe?] = try [UInt8(60), 200].enumerated().map { i, level in
            DecodedStripe(pixelBuffer: try #require(Self.buffer(width: 3840, height: 1080, luma: level)), stripe: i,
                          rtpTimestamp: 9, generation: 5, auSequence: 1, submitNanos: 0, decodedNanos: 0)
        }
        renderer.shown = DesktopSnapshot(updateSequence: 1, rtpTimestamp: 9, generation: 5, layout: layout,
                                        stripes: stripes, changedStripes: [], newestSubmitNanos: 0)
        stats.update { $0.lastPresented = RenderStats.UpdateID(generation: 5, rtpTimestamp: 9) }
        let image = try #require(await renderer.still())
        #expect(image.width == DesktopRenderer.stillMaximumSide && image.height == 1080)
        let upper = try grey(image, 960, 200), lower = try grey(image, 960, 900)
        #expect(abs(upper - 60) <= 2 && abs(lower - 200) <= 2)
    }

    /// No still without a desktop presented in this generation, from a
    /// desktop that is no longer current, or from one that is not whole.
    @Test func noStillUnlessTheDesktopIsCurrentPresentedAndWhole() async throws {
        let unpresented = try renderer()
        unpresented.stats.update { $0.lastPresented = nil }
        #expect(await unpresented.still() == nil)
        let earlier = try renderer()
        earlier.stats.update { $0.lastPresented = RenderStats.UpdateID(generation: 0, rtpTimestamp: 1) }
        #expect(await earlier.still() == nil)
        let stale = try renderer()
        stale.mailbox.reset(generation: 2, layout: Self.layout)
        #expect(await stale.still() == nil)
        let partial = try renderer(stripes: [true, true, false, true])
        #expect(await partial.still() == nil)
        let stopped = try renderer()
        stopped.stop()
        #expect(await stopped.still() == nil)
    }

    /// Held, nothing is drawn and no still is made: the frame of a refresh
    /// that was waiting for its late draw is dropped, and a refresh delivered
    /// afterwards schedules none, whatever changes meanwhile. The desktop
    /// shown, the zoom and the pan are kept, and the first refresh after
    /// drawing is taken up again draws them.
    @Test(.enabled(if: DesktopStillTests.mapsDecodedBuffers, "needs Metal mapping of 4:4:4 biplanar buffers (physical device)"))
    func heldNothingIsDrawnAndTheNextRefreshDrawsOnceTakenUpAgain() async throws {
        let layer = CAMetalLayer()
        let renderer = try renderer(layer: layer)
        layer.drawableSize = CGSize(width: 800, height: 400)
        renderer.viewportPixels = CGRect(x: 0, y: 0, width: 800, height: 400)
        renderer.changeZoom(by: 2)
        renderer.changePan(by: CGPoint(x: 40, y: -20))
        let viewport = renderer.viewportTransform
        /// One refresh of the display, as the display link delivers it.
        func refresh() throws {
            renderer.scheduleDraw(into: try #require(layer.nextDrawable()), target: CACurrentMediaTime() + 1.0 / 60)
        }
        /// Whether the redraw that was due has been drawn (only a drawn frame clears it).
        func drawn() async -> Bool {
            for _ in 0..<200 where renderer.needsRedraw { try? await Task.sleep(for: .milliseconds(5)) }
            return !renderer.needsRedraw
        }
        try refresh()
        try #require(await drawn())                                     // refreshes do draw here: what follows shows something

        renderer.needsRedraw = true
        try refresh()
        renderer.setHeld(true)                                          // before that refresh's late draw
        try refresh()                                                   // one more, delivered as the link was paused
        renderer.moveCursor(to: CGPoint(x: 100, y: 100))
        renderer.setCursor(nil, visible: true)
        renderer.viewportPixels = CGRect(x: 0, y: 0, width: 800, height: 400)
        try await Task.sleep(for: .milliseconds(150))                   // many times the late draw's wait
        #expect(renderer.needsRedraw && renderer.shown != nil)
        #expect(await renderer.still() == nil)
        #expect(renderer.viewportTransform == viewport)

        renderer.setHeld(false)
        #expect(renderer.needsRedraw && renderer.viewportTransform == viewport)
        try refresh()
        #expect(await drawn())
        #expect(await renderer.still() != nil)
    }
}

@MainActor
@Suite("Mac preview of a session", .serialized)
struct MacPreviewSessionTests {
    private static let pinHost = "127.0.0.80"
    private static let endpoint = ConnectionEndpoint(host: pinHost, port: ConnectionEndpoint.defaultPort)
    private let rigs = SessionControlTests()

    @MainActor private final class Stills {
        var calls = 0
        var next: CGImage?
        init(_ next: CGImage?) { self.next = next }
        var take: @MainActor () async -> CGImage? { { [self] in calls += 1; return next } }
    }

    /// A still that is asked for and answered when the test says.
    @MainActor private final class ParkedStill {
        private var continuation: CheckedContinuation<CGImage?, Never>?
        var isWaiting: Bool { continuation != nil }
        var take: @MainActor () async -> CGImage? { { [self] in await withCheckedContinuation { continuation = $0 } } }
        func answer(_ image: CGImage?) { continuation?.resume(returning: image); continuation = nil }
    }

    @MainActor private struct World {
        let directory: PreviewDirectory
        let previews: MacPreviewStore
        let profiles: ProfileStore
        let credentials: CredentialStore
    }

    private func world() -> World {
        let d = PreviewDirectory(), previews = MacPreviewStore(directory: d.previews)
        let credentials = CredentialStore(keychain: FakeKeychain().access)
        let profiles = ProfileStore(directory: d.url.appending(path: "Profiles"), legacyDefaults: nil,
                                    inUse: { _ in false }, ownsTrust: { _ in false }, purgeCredential: { _ in true },
                                    revokeResume: { _ in }, revokePreview: { previews.revoke($0) })
        return World(directory: d, previews: previews, profiles: profiles, credentials: credentials)
    }

    /// The Mac the rig connects to, as saved.
    private func saveMac(_ w: World) throws -> UUID {
        try w.profiles.create(name: "Studio", endpoint: Self.endpoint, username: "tester").get()
    }

    private func eventually(_ timeout: Duration = .seconds(8), _ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    /// One session of `id`, to its first presented desktop and until `body` returns.
    private func session(_ w: World, _ id: UUID, still: @escaping @MainActor () async -> CGImage?,
                         _ body: @MainActor (SessionController) async throws -> Void) async throws {
        let binding: ProfileBinding = try #require(w.profiles.binding(for: id))
        try await rigs.withController(pinHost: Self.pinHost, profile: binding, previews: w.previews, still: still) {
            try await body($0.controller)
        }
    }

    enum Leaving: String, CaseIterable, Sendable { case closed, sceneLeavesActive }

    /// The first desktop of a saved Mac that has no preview leaves one. The
    /// preview is then the desktop as the session was closed, or as its
    /// scene stopped being active; a later first desktop takes none.
    @Test(arguments: Leaving.allCases)
    func thePreviewIsTheDesktopAsItWasLeft(_ leaving: Leaving) async throws {
        let w = world(), id = try saveMac(w), stills = Stills(picture(level: 0.2))
        var first: Data?
        try await session(w, id, still: stills.take) { c in
            try #require(await eventually { w.previews.revisions[id] != nil })
            first = w.directory.bytes(id)
            #expect(c.phase == .streaming && stills.calls == 1)
            stills.next = picture(level: 0.8)
            switch leaving {
            case .closed: c.stop()
            case .sceneLeavesActive: c.sceneObserved(.willDeactivate)
            }
            #expect(stills.calls == 2)                                                    // taken in that turn, before any teardown
            try #require(await eventually { w.directory.bytes(id) != first })
            if leaving == .sceneLeavesActive { #expect(c.phase == .streaming && !c.hasEnded) }   // transient system UI: the session goes on
        }
        let left = try #require(w.directory.bytes(id))
        #expect(first != nil && left != first)
        stills.next = picture(level: 0.5)
        try await session(w, id, still: stills.take) { c in
            await settle()
            #expect(stills.calls == 2 && w.directory.bytes(id) == left)                   // it has one: its first desktop takes none
            c.stop()
            try #require(await eventually { w.directory.bytes(id) != left })
        }
        #expect(stills.calls == 3 && w.directory.names == ["\(id.uuidString).jpg"])
    }

    /// Without a whole, current desktop nothing is kept and nothing is lost:
    /// the session goes on and closes as usual, and an earlier preview stays.
    @Test func withoutAWholeDesktopTheEarlierPreviewStays() async throws {
        let w = world(), id = try saveMac(w), stills = Stills(nil)
        try await session(w, id, still: stills.take) { c in
            try #require(await eventually { stills.calls == 1 })
            await settle()
            #expect(c.phase == .streaming && !c.hasEnded && c.issue == nil && w.previews.revisions[id] == nil)
        }
        #expect(w.directory.names.isEmpty)
        stills.next = picture(level: 0.2)
        try await session(w, id, still: stills.take) { c in
            try #require(await eventually { w.previews.revisions[id] != nil })
            let kept = w.directory.bytes(id)
            stills.next = nil                                                             // nothing whole when it is closed
            c.stop()
            await settle()
            #expect(stills.calls == 3 && kept != nil && w.directory.bytes(id) == kept)
        }
    }

    /// A session that ends by itself (the Mac hangs up), is kept in the
    /// background and ends there at its limit, or is locked takes no picture
    /// then: the earlier one stays.
    enum Ending: String, CaseIterable, Sendable { case macHangsUp, background, deviceLocked }
    @Test(arguments: Ending.allCases)
    func aSessionThatEndsOtherwiseKeepsTheEarlierPreview(_ ending: Ending) async throws {
        let w = world(), id = try saveMac(w), stills = Stills(picture(level: 0.2)), clock = ManualClock()
        let binding: ProfileBinding = try #require(w.profiles.binding(for: id))
        try await rigs.withController(pinHost: Self.pinHost, profile: binding, retryClock: clock.clock,
                                      previews: w.previews, still: stills.take) { rig in
            let c = rig.controller
            try #require(await eventually { w.previews.revisions[id] != nil })
            let first = w.directory.bytes(id)
            stills.next = picture(level: 0.8)
            switch ending {
            case .macHangsUp:
                await rig.peer.hangUp()
                try #require(await eventually { c.phase == .failed })
            case .background:
                c.sceneObserved(.didEnterBackground)
                await settle()
                #expect(!c.hasEnded && stills.calls == 1)                             // kept: no picture there
                clock.advance(by: SessionController.backgroundHold)
                try #require(await eventually { c.hasEnded })
            case .deviceLocked: c.sceneObserved(.protectedDataWillBecomeUnavailable)
            }
            await settle()
            #expect(stills.calls == 1 && w.directory.bytes(id) == first)
        }
        #expect(stills.calls == 1)                                                        // nor when the ended session is closed
    }

    /// A Mac the person chose not to save has no preview.
    @Test func aMacThatIsNotSavedGetsNoPreview() async throws {
        let w = world(), stills = Stills(picture())
        try await rigs.withController(pinHost: Self.pinHost, profile: w.profiles.unsavedBinding(), previews: w.previews,
                                      still: stills.take) { _ in await settle() }
        #expect(stills.calls == 0 && w.directory.names.isEmpty)
    }

    /// A new Mac is saved at its first desktop, and has its preview from
    /// that same desktop: with or without a password to save first.
    @Test(arguments: [false, true]) func aNewMacIsSavedAndThenHasItsPreview(_ savingPassword: Bool) async throws {
        let w = world(), stills = Stills(picture())
        let binding = w.profiles.binding(host: Self.pinHost, username: "tester", name: "New")
        #expect(binding.isNew && !binding.isCurrent())
        let save = savingPassword ? PendingCredentialSave(SecretBytes("correct horse"), binding: binding, credentials: w.credentials) : nil
        try await rigs.withController(pinHost: Self.pinHost, profile: binding, pendingSave: save, previews: w.previews,
                                      still: stills.take) { _ in
            try #require(await eventually { w.previews.revisions[binding.profileID] != nil })
            #expect(stills.calls == 1)
        }
        #expect(w.profiles.profile(binding.profileID) != nil)
    }

    enum Change: String, CaseIterable, Sendable { case macEdited, accountEdited, removed }

    /// The picture of a session that was closed is still kept when it is
    /// ready after the teardown began; not once its profile names another
    /// Mac or account, or is gone.
    @Test func aPictureReadyAfterTheSessionClosedIsKept() async throws {
        let w = world(), id = try saveMac(w), parked = ParkedStill()
        try await session(w, id, still: parked.take) { c in
            try #require(await eventually { parked.isWaiting })
            c.stop()
            #expect(c.hasEnded)
            parked.answer(picture())
            try #require(await eventually { w.previews.revisions[id] != nil })
        }
        #expect(w.directory.names == ["\(id.uuidString).jpg"])
    }

    @Test(arguments: Change.allCases)
    func aPictureReadyAfterItsProfileChangedIsNotKept(_ change: Change) async throws {
        let w = world(), id = try saveMac(w), parked = ParkedStill()
        try await session(w, id, still: parked.take) { c in
            try #require(await eventually { parked.isWaiting })
            c.stop()
            switch change {
            case .macEdited:
                try w.profiles.edit(id, endpoint: ConnectionEndpoint(host: "other.invalid", port: 5900), username: "tester").get()
            case .accountEdited: try w.profiles.edit(id, endpoint: Self.endpoint, username: "someone").get()
            case .removed:
                _ = try await w.profiles.remove(try w.profiles.removal(of: id).get()).get()
            }
            parked.answer(picture())
            await settle()
            #expect(w.previews.revisions[id] == nil && w.directory.names.isEmpty)
        }
    }

    /// A profile edited away and back while a picture was on its way names
    /// its Mac and account again, but the picture is of what was given up:
    /// it is not kept.
    @Test func aPictureFromBeforeItsPreviewWasGivenUpIsNotKept() async throws {
        let w = world(), id = try saveMac(w), parked = ParkedStill()
        try await session(w, id, still: parked.take) { c in
            try #require(await eventually { parked.isWaiting })
            c.stop()
            try w.profiles.edit(id, endpoint: ConnectionEndpoint(host: "other.invalid", port: 5900), username: "tester").get()
            try w.profiles.edit(id, endpoint: Self.endpoint, username: "tester").get()
            #expect(w.profiles.binding(for: id)?.isCurrent() == true)
            parked.answer(picture())
            await settle()
            #expect(w.previews.revisions[id] == nil && w.directory.names.isEmpty)
        }
    }

    /// The picture of an earlier session that is ready only after a later
    /// session of the same Mac took its own does not replace it.
    @Test func aLaterSessionsPictureIsNotReplacedByAnEarlierSessions() async throws {
        let w = world(), id = try saveMac(w), parked = ParkedStill(), stills = Stills(picture(level: 0.8))
        try await session(w, id, still: parked.take) { c in
            try #require(await eventually { parked.isWaiting })
            c.stop()                                                                      // its picture is still on its way
        }
        try await session(w, id, still: stills.take) { _ in
            try #require(await eventually { w.previews.revisions[id] != nil })           // none stored yet: its first desktop
        }
        let newer = try #require(w.directory.bytes(id)), revision = w.previews.revisions[id]
        parked.answer(picture(level: 0.2))
        await settle()
        #expect(stills.calls == 1 && w.directory.bytes(id) == newer && w.previews.revisions[id] == revision)
    }

    /// A capture that ends at once with no picture (no whole desktop yet)
    /// does not stop the session's later ones: the desktop as it is left is
    /// still taken.
    @Test func aCaptureThatEndsAtOnceDoesNotStopLaterOnes() async throws {
        let w = world(), id = try saveMac(w), stills = Stills(nil)
        try await session(w, id, still: stills.take) { c in
            try #require(await eventually { stills.calls == 1 })
            #expect(w.previews.revisions[id] == nil)
            c.sceneObserved(.willDeactivate)                                              // again nothing whole
            c.sceneObserved(.didActivate)
            #expect(stills.calls == 2)
            stills.next = picture()
            c.stop()
            #expect(stills.calls == 3)
            try #require(await eventually { w.previews.revisions[id] != nil })
        }
    }

    /// A preview that cannot be stored is not kept, and the session is not disturbed.
    @Test func aStorageFailureLeavesTheSessionAsItIs() async throws {
        let w = world(), id = try saveMac(w), stills = Stills(picture())
        try FileManager.default.createDirectory(at: w.directory.url, withIntermediateDirectories: true)
        try Data().write(to: w.directory.previews)                                        // a file where the directory would be
        try await session(w, id, still: stills.take) { c in
            try #require(await eventually { stills.calls == 1 })
            await settle()
            #expect(c.phase == .streaming && !c.hasEnded && c.issue == nil)
            #expect(w.previews.revisions[id] == nil && w.directory.bytes(id) == nil)
        }
    }

    /// Two saved Macs with the same name (two accounts on one Mac) each keep
    /// their own picture; an edited profile loses its own and takes a new
    /// one at its next first desktop.
    @Test func macsWithTheSameNameKeepTheirOwnPreviews() async throws {
        let w = world(), stills = Stills(picture(level: 0.2))
        let a = try saveMac(w)
        let b = try w.profiles.create(name: "Studio", endpoint: Self.endpoint, username: "other").get()
        try await session(w, a, still: stills.take) { _ in
            try #require(await eventually { w.previews.revisions[a] != nil })
        }
        #expect(w.previews.revisions[b] == nil && w.directory.bytes(b) == nil)
        _ = try await w.profiles.remove(try w.profiles.removal(of: b).get()).get()
        #expect(w.directory.bytes(a) != nil)                                              // removing one leaves the other's
        try w.profiles.edit(a, endpoint: Self.endpoint, username: "someone").get()
        #expect(w.directory.names.isEmpty && w.previews.revisions[a] == nil)
    }
}
