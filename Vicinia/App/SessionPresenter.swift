// Vicinia — presents the session full screen from UIKit so that the session
// controller (not SwiftUI's cover controller, which reports portrait only)
// declares every orientation; rotation/viewport changes then reach the view.
// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit

final class SessionHostingController: UIHostingController<SessionView> {
    /// Requested only while the session is immersive (`SessionToolbar.prefersPointerLock`):
    /// a locked pointer cannot reach the visible toolbar, and its clicks would go to the Mac.
    var pointerLockRequested = false {
        didSet { if oldValue != pointerLockRequested { setNeedsUpdateOfPrefersPointerLocked() } }
    }
    override var prefersPointerLocked: Bool { pointerLockRequested }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { .all }
    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
}

@MainActor
enum SessionPresenter {
    // UIKit may deliver geometry errors outside the main executor.
    static let geometryRequestErrorHandler = { @Sendable (error: Error) in
        print("[vicinia] landscape request: \(error)")
    }

    /// The handler of a refused landscape request: wherever UIKit delivers
    /// the error, `refused` runs on the main actor.
    static func geometryRefusal(_ refused: @escaping @MainActor @Sendable () -> Void) -> @Sendable (Error) -> Void {
        let log = geometryRequestErrorHandler
        return { error in
            log(error)
            Task { @MainActor in refused() }
        }
    }

    /// The controller that presents a session for a request made in `window`:
    /// the top of that window's own presentation chain, never another scene's.
    /// nil when the window is gone or is in the middle of a transition.
    static func presenter(in window: UIWindow?) -> UIViewController? {
        guard let window, window.windowScene != nil, var top = window.rootViewController else { return nil }
        while let p = top.presentedViewController { top = p }
        guard !top.isBeingDismissed, !top.isBeingPresented else { return nil }
        return top
    }

    /// Presents the session over the requesting window. A session view
    /// already shown there whose session has ended (in the background, to
    /// reconnect on return) is replaced in place: a new view with a new
    /// controller, nothing of the old one kept but, for a reconnection of the
    /// same Mac, the person's view of its desktop. false: nothing was presented
    /// (the caller still owns whatever it reserved for the session).
    @discardableResult
    static func present(_ source: SessionSource, in window: UIWindow?) -> Bool {
        guard let top = presenter(in: window) else { return false }
        let ref = HostRef()
        if let shown = top as? SessionHostingController {
            guard shown.rootView.hasEnded else { return false }
            let viewport = shown.rootView.handOver(to: source)
            ref.host = shown
            let successor = view(for: source, in: ref)
            if let viewport { successor.restore(viewport) }
            shown.rootView = successor
            return true
        }
        let content = view(for: source, in: ref)
        let landscapeRefused = content.expectLandscape()
        let host = SessionHostingController(rootView: content)
        ref.host = host
        host.modalPresentationStyle = .fullScreen
        top.present(host, animated: true) {
            // Start in landscape; geometry follows rotation afterwards. Where
            // the system does not rotate (an iPad window), the session is
            // told, so that its start does not wait for landscape.
            host.setNeedsUpdateOfSupportedInterfaceOrientations()
            guard let scene = host.view.window?.windowScene else { return landscapeRefused() }
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight),
                                        errorHandler: geometryRefusal(landscapeRefused))
        }
        return top.presentedViewController === host    // UIKit refused it otherwise
    }

    @MainActor private final class HostRef { weak var host: SessionHostingController? }

    /// The view of `source` in the host `ref` names, dismissing it when closed.
    private static func view(for source: SessionSource, in ref: HostRef) -> SessionView {
        /// How the session was left; reported once the session is no longer on screen.
        @MainActor final class Exit { var value = SessionExit.closed(nil) }
        let exit = Exit()
        return SessionView(source: source, onClose: {
            ref.host?.dismiss(animated: true) { source.live?.onExit?(exit.value) }
        }, onExit: { exit.value = $0 }, onPointerLockPreference: { ref.host?.pointerLockRequested = $0 })
    }

    /// Dismisses the ended session view shown in `window` (the password is
    /// asked for instead of reconnecting); `then` runs once nothing covers
    /// the window's own content.
    static func dismissEndedSession(in window: UIWindow?, then done: @escaping @MainActor () -> Void) {
        guard let shown = presenter(in: window) as? SessionHostingController, shown.rootView.hasEnded else {
            done()
            return
        }
        shown.dismiss(animated: true) { MainActor.assumeIsolated { done() } }
    }
}
