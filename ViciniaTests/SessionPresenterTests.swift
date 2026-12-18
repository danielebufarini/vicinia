// Vicinia — geometry errors may arrive outside the main executor.
// SPDX-License-Identifier: MIT

import Foundation
import Testing
@testable import Vicinia

private enum GeometryTestError: Error { case rejected }

@Suite("Session presentation")
struct SessionPresenterTests {
    @Test("Geometry error callback created on MainActor runs off main")
    @MainActor func geometryErrorOffMain() async {
        let callback: @Sendable (Error) -> Void = SessionPresenter.geometryRequestErrorHandler
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                #expect(!Thread.isMainThread)
                callback(GeometryTestError.rejected)
                continuation.resume()
            }
        }
    }

    /// A refused landscape request is delivered wherever UIKit chooses; the
    /// session is told on the main actor, and its start then stops waiting
    /// for a rotation.
    @Test("A refusal delivered off main reaches the session on the main actor")
    @MainActor func aRefusalOffMainEndsTheWaitForLandscape() async {
        let controller = SessionController()
        defer { controller.stop() }
        let view = SessionView(source: SessionSource(id: "refusal", clipURL: nil), controller: controller, onClose: {})
        let refused = view.expectLandscape()
        #expect(controller.awaitsLandscape)
        let handler = SessionPresenter.geometryRefusal {
            MainActor.assertIsolated()
            refused()
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                #expect(!Thread.isMainThread)
                handler(GeometryTestError.rejected)
                continuation.resume()
            }
        }
        for _ in 0..<200 where controller.awaitsLandscape { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(!controller.awaitsLandscape)
    }
}
