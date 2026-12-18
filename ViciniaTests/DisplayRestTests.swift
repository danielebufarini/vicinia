// Vicinia tests — the display link rests while nothing changes.
// SPDX-License-Identifier: MIT

import CoreVideo
import Foundation
import QuartzCore
import Testing
@testable import Vicinia

/// The decisions only: when the renderer lets the display link rest and what
/// wakes it. The link itself is not run here.
@MainActor
@Suite("Display rest")
struct DisplayRestTests {
    private static let layout = StripeLayout(rule: .codedStack, stripeCount: 1, canvasWidth: 8, canvasHeight: 8,
                                             pictureWidth: 8, pictureHeight: 8, cropTop: 0, visibleHeight: 8)
    private let mailbox = DesktopUpdateMailbox()
    private let renderer: DesktopRenderer

    init() throws {
        renderer = try DesktopRenderer(layer: CAMetalLayer(), mailbox: mailbox, stats: RenderStats(), evidence: EvidenceLog())
        mailbox.reset(generation: 1, layout: Self.layout)
    }

    /// One whole desktop update: its only stripe is submitted and decoded.
    nonisolated private func commit(_ ts: UInt32) {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 8, 8, kCVPixelFormatType_32BGRA, nil, &pb)
        mailbox.noteSubmitted(stripe: 0, rtpTimestamp: ts, generation: 1)
        mailbox.deliver(DecodedStripe(pixelBuffer: pb!, stripe: 0, rtpTimestamp: ts, generation: 1, auSequence: 0,
                                      submitNanos: 0, decodedNanos: 0))
    }

    private func idle(_ refreshes: Int) { for _ in 0..<refreshes { renderer.refreshWasIdle() } }

    /// It rests only after enough idle refreshes in a row; whatever needs a
    /// redraw wakes it at once and starts the count again; and a committed
    /// desktop that was not taken yet (held for pacing) is never slept on.
    /// One renderer for the three: creating one is the costly part here.
    /// The frame of a refresh is drawn a fixed time after the display-link
    /// callback, so that the input of that refresh is in it; a callback that
    /// ran late draws sooner, keeping the render reserve before the link's
    /// deadline, down to at once.
    @Test func theLateDrawKeepsItsRenderReserveBeforeTheLinksDeadline() {
        let late = DesktopRenderer.lateDrawNanos, reserve = Double(DesktopRenderer.renderReserveNanos) / 1e9
        let now: CFTimeInterval = 1_000
        #expect(late == 3_000_000)
        #expect(DesktopRenderer.lateDrawDelay(now: now, deadline: nil) == late)
        #expect(DesktopRenderer.lateDrawDelay(now: now, deadline: now + 1.0 / 120) == late)     // a 120 Hz refresh, on time
        #expect(DesktopRenderer.lateDrawDelay(now: now, deadline: now + 1.0 / 60) == late)
        let shortened = DesktopRenderer.lateDrawDelay(now: now, deadline: now + reserve + 0.001)
        #expect(shortened > 900_000 && shortened < 1_100_000)                                   // 1 ms left before the reserve
        #expect(DesktopRenderer.lateDrawDelay(now: now, deadline: now + reserve) == 0)
        #expect(DesktopRenderer.lateDrawDelay(now: now, deadline: now + 0.001) == 0)            // inside the reserve
        #expect(DesktopRenderer.lateDrawDelay(now: now, deadline: now - 0.020) == 0)            // already past
    }

    @Test func itRestsWhenIdleAndWakesForLocalChanges() throws {
        idle(DesktopRenderer.idleRefreshesBeforeRest - 1)
        #expect(!renderer.isResting)
        idle(1)
        #expect(renderer.isResting)

        renderer.moveCursor(to: CGPoint(x: 3, y: 4))
        #expect(!renderer.isResting && renderer.needsRedraw)
        renderer.needsRedraw = false                                    // as after the frame that drew it
        idle(DesktopRenderer.idleRefreshesBeforeRest - 1)
        #expect(!renderer.isResting)
        idle(1)
        #expect(renderer.isResting)
        renderer.showsPressIndicator = true
        #expect(!renderer.isResting)
        idle(DesktopRenderer.idleRefreshesBeforeRest)
        #expect(renderer.isResting)
        renderer.viewportPixels = CGRect(x: 0, y: 0, width: 8, height: 8)
        #expect(!renderer.isResting)

        commit(100)
        idle(DesktopRenderer.idleRefreshesBeforeRest + 5)
        #expect(!renderer.isResting)                                    // committed, untaken: the link keeps running
        _ = try #require(mailbox.take())
        idle(1)
        #expect(renderer.isResting)
    }

    /// A desktop committed on another thread while the link rests wakes it.
    @Test func aCommittedDesktopWakesIt() async throws {
        idle(DesktopRenderer.idleRefreshesBeforeRest)
        #expect(renderer.isResting)
        await Task.detached { commit(100) }.value
        for _ in 0..<400 where renderer.isResting { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!renderer.isResting)
    }

    /// Held, nothing wakes the link: no local change (the cursor moved or
    /// changed, the press indicator, the view's size) and no desktop committed
    /// meanwhile; and a cursor that changes then gets no texture. What changed
    /// is kept: taken up again, the link runs, a redraw is due and the cursor
    /// has its texture.
    @Test func heldNothingWakesItAndTakenUpAgainItDrawsWhatChanged() async throws {
        let cursor = CursorImage(width: 2, height: 2, hotspot: .zero, bgra: [UInt8](repeating: 0xff, count: 16))
        renderer.needsRedraw = false
        idle(DesktopRenderer.idleRefreshesBeforeRest)
        try #require(renderer.isResting && renderer.cursorTexture != nil)
        renderer.setHeld(true)
        #expect(renderer.isHeld)
        renderer.moveCursor(to: CGPoint(x: 3, y: 4))
        renderer.showsPressIndicator = true
        renderer.viewportPixels = CGRect(x: 0, y: 0, width: 8, height: 8)
        renderer.setCursor(cursor, visible: true)
        #expect(renderer.isResting && renderer.cursorTexture == nil)
        await Task.detached { commit(100) }.value
        try await Task.sleep(for: .milliseconds(100))                   // well past the hop a commit wakes the link by
        #expect(renderer.isResting)
        renderer.setHeld(true)                                          // again: nothing
        #expect(renderer.isResting && renderer.cursorTexture == nil)

        renderer.setHeld(false)
        #expect(!renderer.isHeld && !renderer.isResting && renderer.needsRedraw)
        let texture = try #require(renderer.cursorTexture)
        #expect(texture.width == 2 && texture.height == 2)
        #expect(renderer.cursorPoint == CGPoint(x: 3, y: 4) && renderer.viewportPixels.width == 8)
        renderer.needsRedraw = false                                    // as after the frame that drew it
        renderer.setHeld(false)                                         // again: nothing
        #expect(!renderer.needsRedraw)
        renderer.moveCursor(to: CGPoint(x: 5, y: 6))
        #expect(renderer.needsRedraw)                                   // local changes ask for a redraw as before
    }
}
