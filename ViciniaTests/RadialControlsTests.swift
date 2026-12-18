// Vicinia tests — radial immersive controls: placement, safe areas,
// orientation/size adaptation, common-ancestor gesture coordination,
// outside-tap local dismissal without blocking remote desktop gestures,
// two-finger double-tap over radial controls, inactivity timeout suppression,
// pointer-lock handover, accessibility, Release HUD/Esc absence, Escape
// key preservation, and Mac audio coexistence.
// SPDX-License-Identifier: MIT

import Foundation
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import Vicinia

@MainActor
private final class SafeAreaTestWindow: UIWindow {
    var customSafeAreaInsets: UIEdgeInsets
    init(windowScene: UIWindowScene, frame: CGRect, safeAreaInsets: UIEdgeInsets) {
        self.customSafeAreaInsets = safeAreaInsets
        super.init(windowScene: windowScene)
        self.frame = frame
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override var safeAreaInsets: UIEdgeInsets { customSafeAreaInsets }
}

/// Deterministic `UITouch` sample for driving real UIKit delegate / touch paths.
@MainActor
private final class TouchSample: UITouch {
    private weak var sampleView: UIView?
    private let samplePoint: CGPoint
    private let sampleType: UITouch.TouchType
    private let samplePhase: UITouch.Phase

    init(view: UIView?, pointInView: CGPoint, type: UITouch.TouchType = .direct, phase: UITouch.Phase = .began) {
        self.sampleView = view
        self.samplePoint = pointInView
        self.sampleType = type
        self.samplePhase = phase
        super.init()
    }

    override var view: UIView? { sampleView }
    override var type: UITouch.TouchType { sampleType }
    override var phase: UITouch.Phase { samplePhase }

    override func location(in target: UIView?) -> CGPoint {
        guard let sampleView else { return samplePoint }
        guard let target else { return sampleView.convert(samplePoint, to: nil) }
        return sampleView.convert(samplePoint, to: target)
    }
}

/// Deterministic `UIEvent` carrying explicit touches for multi-touch verification.
@MainActor
private final class TouchEventSample: UIEvent {
    private let sampleTouches: Set<UITouch>
    init(touches: Set<UITouch>) {
        self.sampleTouches = touches
        super.init()
    }
    override var allTouches: Set<UITouch>? { sampleTouches }
}

@MainActor
private final class PanGestureSample: UIPanGestureRecognizer {
    var sampleState: UIGestureRecognizer.State = .changed
    var delta = CGPoint(x: 24, y: 18)
    var fingers = 1
    /// The landed finger, which follows `point` as a real touch would.
    var finger: FingerSet?
    var point = CGPoint(x: 120, y: 200) { didSet { finger?.points[0] = point } }
    override var state: UIGestureRecognizer.State {
        get { sampleState }
        set { sampleState = newValue }
    }
    override var numberOfTouches: Int { fingers }
    override func location(in view: UIView?) -> CGPoint { point }
    /// Two fingers 80 points apart around `point`.
    override func location(ofTouch index: Int, in view: UIView?) -> CGPoint { CGPoint(x: point.x + (index == 0 ? -40 : 40), y: point.y) }
    override func translation(in view: UIView?) -> CGPoint { delta }
    override func setTranslation(_ translation: CGPoint, in view: UIView?) { delta = translation }
}

@MainActor
private func makeRadialToolbar(
    _ schedule: ManualSchedule,
    defaults: UserDefaults = TestDefaults().defaults,
    assistive: @escaping @MainActor () -> Bool = { false }
) -> SessionToolbar {
    SessionToolbar(defaults: defaults, assistiveTechnologyRunning: assistive, schedule: schedule.schedule)
}

@MainActor
private func findViews<T: UIView>(_ type: T.Type, in root: UIView) -> [T] {
    var result: [T] = []
    if let match = root as? T { result.append(match) }
    for subview in root.subviews {
        result.append(contentsOf: findViews(type, in: subview))
    }
    return result
}

@MainActor
private func settleWindow(_ window: UIWindow, until condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(3)
    repeat {
        window.layoutIfNeeded()
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    } while ContinuousClock.now < deadline
    return condition()
}

/// Drives a recognizer's own target/action cleanly through a subclassed state override.
@MainActor
private func fireTapRecognizer(_ recognizer: UITapGestureRecognizer,
                               on target: AnyObject,
                               selector: String,
                               at pointInView: CGPoint = .zero,
                               state: UIGestureRecognizer.State = .ended) {
    let sample = TapSample()
    sample.sampleState = state
    sample.point = pointInView
    _ = target.perform(NSSelectorFromString(selector), with: sample)
}

@Suite("Radial menu layout and placement")
struct RadialMenuLayoutTests {
    @Test
    func diameterAdaptsToAvailableSpaceAndAccessibilityText() {
        let iPhoneLandscape = RadialMenuLayout(
            containerSize: CGSize(width: 912, height: 420),
            safeAreaInsets: EdgeInsets(top: 0, leading: 68, bottom: 20, trailing: 68),
            anchor: CGPoint(x: 456, y: 210)
        )
        #expect(iPhoneLandscape.diameter == 240 && iPhoneLandscape.itemDiameter == 56)
        #expect(iPhoneLandscape.hubDiameter >= 44 && iPhoneLandscape.itemDiameter >= 44)
        #expect(iPhoneLandscape.center == CGPoint(x: 456, y: 210))

        let iPadLandscape = RadialMenuLayout(
            containerSize: CGSize(width: 1194, height: 834),
            safeAreaInsets: EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0),
            anchor: CGPoint(x: 600, y: 420)
        )
        #expect(iPadLandscape.diameter == RadialMenuLayout.preferredDiameter)
        #expect(iPadLandscape.center == CGPoint(x: 600, y: 420))

        let accessibility = RadialMenuLayout(
            containerSize: CGSize(width: 420, height: 912),
            safeAreaInsets: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0),
            anchor: CGPoint(x: 210, y: 450),
            isAccessibilityTextSize: true
        )
        #expect(accessibility.diameter == 264 && accessibility.itemDiameter == 62)

        // Tight container adapts smoothly without dropping below 44x44 targets.
        let compact = RadialMenuLayout(
            containerSize: CGSize(width: 212, height: 212),
            safeAreaInsets: EdgeInsets(),
            anchor: CGPoint(x: 106, y: 106)
        )
        #expect(compact.diameter == 188)
        #expect(compact.hubDiameter >= 44 && compact.itemDiameter >= 44)

        let extreme = RadialMenuLayout(
            containerSize: CGSize(width: 160, height: 160),
            safeAreaInsets: EdgeInsets(),
            anchor: CGPoint(x: 80, y: 80)
        )
        #expect(extreme.hubDiameter >= 44 && extreme.itemDiameter >= 44)
        #expect(extreme.diameter <= 160)

        let narrow = RadialMenuLayout(safeRect: CGRect(x: 0, y: 0, width: 140, height: 200), anchor: nil)
        #expect(narrow.safeRect.contains(narrow.menuFrame))
        #expect(narrow.orbitRadius > (narrow.itemDiameter + narrow.hubDiameter) / 2)
        let top = narrow.center(for: .display), next = narrow.center(for: .pan)
        #expect(hypot(top.x - next.x, top.y - next.y) >= narrow.itemDiameter - 0.01)
    }

    @Test
    func radialCommandsAreNonOverlappingAndContainedWithinMenuCircle() {
        for (size, isAX) in [
            (CGSize(width: 912, height: 420), false),
            (CGSize(width: 420, height: 912), true),
            (CGSize(width: 1194, height: 834), false),
            (CGSize(width: 160, height: 160), false),
        ] {
            let layout = RadialMenuLayout(
                containerSize: size,
                safeAreaInsets: EdgeInsets(),
                anchor: CGPoint(x: size.width / 2, y: size.height / 2),
                isAccessibilityTextSize: isAX
            )
            #expect(layout.hubDiameter >= 44 && layout.itemDiameter >= 44)
            let commands = RadialMenuLayout.Command.allCases
            #expect(commands == [.display, .pan, .input, .keyboard, .close, .audio, .clipboard, .files])
            for (slot, command) in commands.enumerated() {
                let offset = layout.offset(for: command)
                let angleFromTop = (atan2(offset.height, offset.width) * 180 / .pi + 450)
                    .truncatingRemainder(dividingBy: 360)
                #expect(abs(angleFromTop - CGFloat(slot * 45)) < 0.01)
                let c = layout.center(for: command)
                let distFromHub = hypot(c.x - layout.center.x, c.y - layout.center.y)
                #expect(distFromHub >= (layout.hubDiameter + layout.itemDiameter) / 2 + 3.9)
                #expect(distFromHub + layout.itemDiameter / 2 <= layout.radius + 0.5)
            }
            for i in 0..<commands.count {
                for j in (i + 1)..<commands.count {
                    let a = layout.center(for: commands[i]), b = layout.center(for: commands[j])
                    let separation = hypot(a.x - b.x, a.y - b.y)
                    #expect(separation >= layout.itemDiameter - 0.01)
                }
            }
        }
    }

    @Test
    func clampsEdgeAndCornerAnchorsInsideSafeAreasInPortraitAndLandscape() {
        let cases: [(CGSize, EdgeInsets)] = [
            (CGSize(width: 912, height: 420), EdgeInsets(top: 0, leading: 68, bottom: 20, trailing: 68)),   // iPhone landscape
            (CGSize(width: 420, height: 912), EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)),   // iPhone portrait
            (CGSize(width: 1194, height: 834), EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0)),  // iPad landscape
            (CGSize(width: 834, height: 1194), EdgeInsets(top: 24, leading: 0, bottom: 20, trailing: 0)),  // iPad portrait
        ]
        for (size, insets) in cases {
            let safeRect = CGRect(
                x: insets.leading, y: insets.top,
                width: size.width - insets.leading - insets.trailing,
                height: size.height - insets.top - insets.bottom
            )
            let anchors: [CGPoint?] = [
                nil,
                CGPoint(x: 0, y: 0),
                CGPoint(x: size.width, y: 0),
                CGPoint(x: 0, y: size.height),
                CGPoint(x: size.width, y: size.height),
                CGPoint(x: -40, y: size.height / 2),
                CGPoint(x: size.width + 40, y: size.height / 2),
            ]
            for anchor in anchors {
                let layout = RadialMenuLayout(
                    containerSize: size,
                    safeAreaInsets: insets,
                    anchor: anchor
                )
                #expect(safeRect.contains(layout.menuFrame))
                #expect(layout.menuFrame.minX >= safeRect.minX + RadialMenuLayout.edgeMargin - 0.5)
                #expect(layout.menuFrame.maxX <= safeRect.maxX - RadialMenuLayout.edgeMargin + 0.5)
                #expect(layout.menuFrame.minY >= safeRect.minY + RadialMenuLayout.edgeMargin - 0.5)
                #expect(layout.menuFrame.maxY <= safeRect.maxY - RadialMenuLayout.edgeMargin + 0.5)
            }
        }
    }

    @Test
    func orientationRotationReclampsPreviouslyAnchoredMenuInsideNewSafeArea() {
        let landscapeAnchor = CGPoint(x: 820, y: 200)
        let landscape = RadialMenuLayout(
            containerSize: CGSize(width: 912, height: 420),
            safeAreaInsets: EdgeInsets(top: 0, leading: 68, bottom: 20, trailing: 68),
            anchor: landscapeAnchor
        )
        #expect(landscape.safeRect.contains(landscape.menuFrame))

        // Rotate to portrait keeping the same activation anchor: menu reclamps cleanly inside portrait safe rect.
        let portrait = RadialMenuLayout(
            containerSize: CGSize(width: 420, height: 912),
            safeAreaInsets: EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0),
            anchor: landscapeAnchor
        )
        #expect(portrait.safeRect.contains(portrait.menuFrame))
        #expect(portrait.center.x <= 420 - RadialMenuLayout.edgeMargin - portrait.radius + 0.5)
    }
}

@Suite("Radial toolbar state and dismissal")
@MainActor
struct RadialToolbarStateTests {
    @Test func toggleRecordsActivationPointAndPreservesItDuringHideTransition() throws {
        let timers = ManualSchedule(), toolbar = makeRadialToolbar(timers)
        #expect(toolbar.anchorPoint == nil && !toolbar.canDismiss)
        toolbar.dismiss() // pinned while pending
        #expect(toolbar.isVisible)

        toolbar.sessionEstablished(offeringHint: false)
        #expect(toolbar.canDismiss && toolbar.anchorPoint == nil)
        toolbar.dismiss()
        #expect(!toolbar.isVisible && !toolbar.canDismiss && timers.live.isEmpty)

        let firstPoint = CGPoint(x: 240, y: 180)
        toolbar.toggle(at: firstPoint)
        #expect(toolbar.isVisible && toolbar.anchorPoint == firstPoint && timers.live.count == 1)

        // Hiding keeps the last anchor so exit animation stays in place.
        toolbar.dismiss()
        #expect(!toolbar.isVisible && toolbar.anchorPoint == firstPoint && timers.live.isEmpty)

        // Re-opening without an anchor (e.g. VoiceOver) returns to default placement.
        toolbar.toggle()
        #expect(toolbar.isVisible && toolbar.anchorPoint == nil)

        // Ending the session pins Close and resets anchor.
        toolbar.toggle(at: firstPoint)
        toolbar.sessionEnded()
        #expect(toolbar.isVisible && !toolbar.canDismiss && toolbar.anchorPoint == nil)
        toolbar.dismiss()
        #expect(toolbar.isVisible) // Close stays reachable after session ends
    }

    @Test func dismissWorksWithAssistiveTechnologyAndClearsHintAndTimers() {
        @MainActor final class Flag { var active = true }
        let assistive = Flag()
        let timers = ManualSchedule(), store = TestDefaults()
        defer { store.remove() }
        let toolbar = makeRadialToolbar(timers, defaults: store.defaults, assistive: { assistive.active })
        toolbar.sessionEstablished(offeringHint: true)
        #expect(toolbar.isVisible && toolbar.showsHint && timers.live.count == 1) // hint only; no auto-hide
        toolbar.dismiss()
        #expect(!toolbar.isVisible && !toolbar.showsHint && timers.live.isEmpty)
        assistive.active = false
        toolbar.toggle(at: CGPoint(x: 300, y: 200))
        #expect(toolbar.isVisible && timers.live.count == 1 && timers.live.first?.delay == .seconds(5))
    }

    @Test func centerDismissButtonPressSuspendsTimeoutAndTapDismissesLocally() throws {
        let timers = ManualSchedule(), toolbar = makeRadialToolbar(timers)
        toolbar.sessionEstablished(offeringHint: false)
        let dismissButton = SessionDismissButton(toolbar: toolbar)
        dismissButton.onDismiss = { toolbar.dismiss() }
        #expect(dismissButton.accessibilityLabel == "Dismiss session controls")
        #expect(dismissButton.accessibilityIdentifier == "radial.dismiss")
        #expect(dismissButton.showsLargeContentViewer)

        let deadline = try #require(timers.live.first)
        dismissButton.sendActions(for: .touchDown)
        #expect(toolbar.isControlPressed && deadline.cancelled && timers.live.isEmpty)
        timers.fire(deadline)
        #expect(toolbar.isVisible)

        // Dragging off cancels press and restarts timeout without dismissing.
        dismissButton.sendActions(for: .touchUpOutside)
        #expect(!toolbar.isControlPressed && toolbar.isVisible && timers.live.count == 1)

        // Tapping center dismisses immediately with no lingering timers.
        dismissButton.sendActions(for: .touchDown)
        dismissButton.sendActions(for: .touchUpInside)
        #expect(!toolbar.isVisible && !toolbar.isControlPressed && timers.live.isEmpty)
    }

    @Test func desktopGestureReportsActivationPointWithoutForwardingRemoteInput() throws {
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        controller.attach(view)
        defer { controller.stop() }
        controller.toolbar.sessionEstablished(offeringHint: false)
        controller.toolbar.dismiss()

        var remoteEvents: [ViewInput] = []
        let originalOnInput = view.onInput
        view.onInput = { event in remoteEvents.append(event); originalOnInput?(event) }

        let tap = TapSample()
        tap.point = CGPoint(x: 310, y: 175)
        tap.send(to: view, "toolbarToggled:")
        #expect(controller.toolbar.isVisible)
        #expect(controller.toolbar.anchorPoint == CGPoint(x: 310, y: 175))
        #expect(remoteEvents.isEmpty)

        tap.send(to: view, "toolbarToggled:")
        #expect(!controller.toolbar.isVisible)
        #expect(remoteEvents.isEmpty)
    }

    /// Two-finger touch events over radial buttons
    /// must never trigger toolbar actions or open a menu, while
    /// single-finger touches continue activating commands normally.
    @Test func multiTouchOverRadialControlsNeverActivatesCommandsAndSingleTapStillWorks() throws {
        let timers = ManualSchedule()
        let controller = SessionController(toolbar: makeRadialToolbar(timers))
        controller.toolbar.sessionEstablished(offeringHint: false)
        let layout = RadialMenuLayout(
            containerSize: CGSize(width: 800, height: 400),
            safeAreaInsets: EdgeInsets(),
            anchor: CGPoint(x: 400, y: 200)
        )
        var closes = 0
        let container = RadialMenuContainerView(controller: controller, layout: layout, showsAudio: true) { closes += 1 }
        container.layoutIfNeeded()

        // Every radial control enables multi-touch so two fingers landing on
        // the same button are both forwarded to the ancestor toggle recognizer.
        #expect(container.controls.count == 7)
        #expect(container.audioButton != nil)
        for control in container.controls {
            #expect(control.isMultipleTouchEnabled)
        }

        let allFrames = container.commandButtons.mapValues(\.frame)
        container.update(controller: controller, layout: layout, showsAudio: false) { closes += 1 }
        container.layoutIfNeeded()
        #expect(container.audioButton == nil)
        #expect(container.commandButtons.mapValues(\.frame) == allFrames.filter { $0.key != .audio })
        container.update(controller: controller, layout: layout, showsAudio: true) { closes += 1 }
        container.layoutIfNeeded()

        // Simulate a two-finger direct touch touching down and lifting over each control.
        for button in container.controls {
            let center = CGPoint(x: button.bounds.midX, y: button.bounds.midY)
            let t1 = TouchSample(view: button, pointInView: center, type: .direct, phase: .began)
            let t2 = TouchSample(view: container, pointInView: CGPoint(x: 20, y: 20), type: .direct, phase: .began)
            let beganEvent = TouchEventSample(touches: [t1, t2])
            button.touchesBegan([t1], with: beganEvent)
            #expect(button.sawMultiTouch && !controller.toolbar.isControlPressed)
            if let menuButton = button as? SessionMenuControl, let interaction = menuButton.contextMenuInteraction {
                #expect(menuButton.contextMenuInteraction(interaction, configurationForMenuAtLocation: center) == nil)
            }
            if let audioControl = button as? AudioMenuControl, let interaction = audioControl.contextMenuInteraction {
                #expect(audioControl.contextMenuInteraction(interaction, configurationForMenuAtLocation: center) == nil)
            }
            let e1 = TouchSample(view: button, pointInView: center, type: .direct, phase: .ended)
            let e2 = TouchSample(view: container, pointInView: CGPoint(x: 20, y: 20), type: .direct, phase: .ended)
            button.touchesEnded([e1], with: TouchEventSample(touches: [e1, e2]))
        }
        #expect(!controller.keyboardShown && !controller.panEnabled && closes == 0 && controller.toolbar.isVisible)

        // Single-finger primary activation still works for Close, Dismiss, and Keyboard.
        container.closeButton.sendActions(for: .touchDown)
        container.closeButton.sendActions(for: .touchUpInside)
        #expect(closes == 1)

        container.dismissButton.sendActions(for: .touchDown)
        container.dismissButton.sendActions(for: .touchUpInside)
        #expect(!controller.toolbar.isVisible)

        controller.toolbar.toggle(at: nil)
        #expect(controller.toolbar.isVisible)
        container.keyboardButton.sendActions(for: .touchDown)
        container.keyboardButton.sendActions(for: .touchUpInside)
        #expect(controller.keyboardShown && !controller.toolbar.isVisible)
    }
}

@Suite("Radial controls live view, gesture coordination, Release policy and Escape preservation", .serialized)
@MainActor
struct RadialControlsLiveViewTests {
    @Test func longCommandLabelsClearTheGlassRimAtSystemTextSize() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        let category = UIApplication.shared.preferredContentSizeCategory
        let controller = SessionController()
        let layout = RadialMenuLayout(safeRect: CGRect(x: 0, y: 0, width: 420, height: 600),
                                      anchor: nil, isAccessibilityTextSize: category.isAccessibilityCategory)
        let container = RadialMenuContainerView(controller: controller, layout: layout) {}
        host.view.addSubview(container)
        container.layoutIfNeeded()
        let clipboard = SessionMenuControl(controller: controller, kind: .clipboard)
        clipboard.frame = CGRect(x: 0, y: 0, width: layout.itemDiameter, height: layout.itemDiameter)
        host.view.addSubview(clipboard)

        for (button, title) in [(container.keyboardButton as SessionToolbarControl, "Keyboard"), (clipboard, "Clipboard")] {
            button.layoutIfNeeded()
            let label = try #require(button.titleLabel)
            #expect(label.attributedText?.string == title || label.text == title)
            let naturalSize = label.sizeThatFits(CGSize(width: 1000, height: 1000))
            #expect(naturalSize.width <= label.bounds.width + 0.5)

            // Measure the rendered label ink in the production button, including UIKit's alignment.
            let format = UIGraphicsImageRendererFormat()
            format.scale = 3
            format.opaque = false
            let rendered = UIGraphicsImageRenderer(size: button.bounds.size, format: format).image { image in
                let origin = label.convert(label.bounds.origin, to: button)
                image.cgContext.translateBy(x: origin.x, y: origin.y)
                label.layer.render(in: image.cgContext)
            }
            let bitmap = try #require(rendered.cgImage)
            let width = bitmap.width, height = bitmap.height
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            try pixels.withUnsafeMutableBytes { data in
                let context = try #require(CGContext(data: data.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(bitmap, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
            var outermost: CGFloat = 0
            for y in 0..<height {
                for x in 0..<width where pixels[(y * width + x) * 4 + 3] > 64 {
                    outermost = max(outermost, hypot(CGFloat(x) + 0.5 - CGFloat(width) / 2,
                                                    CGFloat(y) + 0.5 - CGFloat(height) / 2) / format.scale)
                }
            }
            let clearance = layout.itemDiameter / 2 - outermost
            print("\(title), \(category.rawValue), \(layout.itemDiameter) pt item: \(clearance) pt rendered title clearance")
            #expect(outermost > 0 && clearance > 0)
        }
    }

    @Test func repositioningStaysLocalAndEndsWithTheCurrentPresentation() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let insets = UIEdgeInsets(top: 0, left: 68, bottom: 20, right: 68)
        let window = SafeAreaTestWindow(windowScene: scene, frame: CGRect(x: 0, y: 0, width: 912, height: 420),
                                        safeAreaInsets: insets)
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        let toolbar = controller.toolbar
        var closes = 0
        let host = SessionHostingController(rootView: SessionView(source: SessionSource(id: "radial-reposition", clipURL: nil),
                                                                  controller: controller, onClose: { closes += 1 }))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try #require(await settleWindow(window) { toolbar.canDismiss && toolbar.isDismissalPending })
        let initialAnchor = CGPoint(x: 456, y: 200)
        toolbar.dismiss()
        try #require(await settleWindow(window) { findViews(RadialMenuContainerView.self, in: host.view).isEmpty })
        toolbar.toggle(at: initialAnchor)
        try #require(await settleWindow(window) { findViews(RadialMenuContainerView.self, in: host.view).first?.window === window })
        let menu = try #require(findViews(RadialMenuContainerView.self, in: host.view).first)
        let desktop = try #require(findViews(DesktopView.self, in: host.view).first)
        let coordinator = try #require(menu.gestureCoordinator)
        let renderer = try #require(controller.renderer)
        renderer.zoom = 2
        renderer.pan = CGPoint(x: 30, y: -12)
        var remote: [ViewInput] = []
        let wiredInput = desktop.onInput
        desktop.onInput = { event in remote.append(event); wiredInput?(event) }
        let pan = PanGestureSample()
        let recognize = menu.repositionRecognizer
        #expect(recognize.view === menu && !menu.isDescendant(of: desktop))
        #expect(!menu.gestureRecognizerShouldBegin(recognize))
        #expect(!coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: recognize))
        #expect(recognize.maximumNumberOfTouches == 1 && recognize.allowedScrollTypesMask.isEmpty)

        func center() -> CGPoint { menu.convert(menu.dismissButton.center, to: window) }
        func surface() -> CGPoint {
            CGPoint(x: menu.bounds.midX, y: (menu.displayButton.frame.maxY + menu.dismissButton.frame.minY) / 2)
        }
        func admitted(_ point: CGPoint, hit: UIView? = nil) -> Bool {
            let view = hit ?? window.hitTest(menu.convert(point, to: window), with: nil)
            let touch = TouchSample(view: view, pointInView: view.map { menu.convert(point, to: $0) } ?? point)
            return menu.gestureRecognizer(recognize, shouldReceive: touch)
        }
        func fire(_ state: UIGestureRecognizer.State, at point: CGPoint) {
            pan.sampleState = state
            pan.point = point
            _ = menu.perform(NSSelectorFromString("handleReposition:"), with: pan)
        }

        try #require(await settleWindow(window) { abs(center().x - initialAnchor.x) < 0.5 && abs(center().y - initialAnchor.y) < 0.5 })
        let isAccessibilitySize = UIApplication.shared.preferredContentSizeCategory.isAccessibilityCategory
        let layout = RadialMenuLayout(safeRect: window.bounds.inset(by: insets), anchor: initialAnchor,
                                      isAccessibilityTextSize: isAccessibilitySize)
        let hub = menu.dismissButton.center
        #expect(!admitted(hub))
        for slot in RadialMenuLayout.Command.allCases {
            let offset = layout.offset(for: slot)
            let point = CGPoint(x: hub.x + offset.width, y: hub.y + offset.height)
            #expect(!admitted(point))
            // Reserved slots still exclude their inward halves even with no button to hit.
            let inward = CGPoint(x: hub.x + offset.width * 0.90, y: hub.y + offset.height * 0.90)
            #expect(!admitted(inward, hit: menu))
        }
        #expect(!admitted(CGPoint(x: menu.bounds.midX, y: 2), hit: menu))
        #expect(!admitted(.zero))
        let interaction = try #require(menu.displayButton.contextMenuInteraction)
        menu.displayButton.contextMenuInteraction(interaction, willDisplayMenuFor: UIContextMenuConfiguration(), animator: nil)
        #expect(!admitted(surface(), hit: menu))
        menu.displayButton.contextMenuInteraction(interaction, willEndFor: UIContextMenuConfiguration(), animator: nil)

        let anchor = center()
        let contact = menu.convert(surface(), to: window)
        try #require(window.hitTest(contact, with: nil) === menu && admitted(surface()) && menu.gestureRecognizerShouldBegin(recognize))
        let previousTimer = try #require(timers.live.first)
        fire(.began, at: CGPoint(x: contact.x + 8, y: contact.y))
        #expect(center() == anchor && toolbar.repositionedCenter == nil)
        #expect(toolbar.isControlPressed && previousTimer.cancelled && timers.live.isEmpty)
        timers.fire(previousTimer)
        #expect(toolbar.isVisible)

        // Move across the location that was occupied by Display at touch-down.
        let crossing = menu.convert(menu.displayButton.center, to: window)
        fire(.changed, at: crossing)
        let translatedCenter = CGPoint(x: anchor.x + (crossing.x - contact.x), y: anchor.y + (crossing.y - contact.y))
        try #require(await settleWindow(window) { abs(center().y - translatedCenter.y) < 0.5 })
        #expect(abs(center().x - translatedCenter.x) < 0.5)
        #expect(toolbar.isControlPressed && timers.live.isEmpty)
        fire(.changed, at: CGPoint(x: 2000, y: 2000))
        let clamped = layout.clampedCenter(CGPoint(x: 2000, y: 2000))
        try #require(await settleWindow(window) { abs(center().x - clamped.x) < 0.5 && abs(center().y - clamped.y) < 0.5 })
        #expect(layout.safeRect.contains(menu.convert(menu.bounds, to: window)))
        fire(.ended, at: .zero)
        #expect(!toolbar.isControlPressed && timers.live.first?.delay == .seconds(5))
        #expect(toolbar.repositionedCenter == clamped && toolbar.isVisible)
        #expect(remote.isEmpty && renderer.zoom == 2 && renderer.pan == CGPoint(x: 30, y: -12))
        #expect(!controller.panEnabled && controller.trackpad && !controller.keyboardShown && closes == 0)

        func beginAgain() throws {
            try #require(admitted(surface(), hit: menu))
            fire(.began, at: menu.convert(surface(), to: window))
            try #require(toolbar.isControlPressed)
        }
        try beginAgain()
        fire(.cancelled, at: .zero)
        #expect(!toolbar.isControlPressed && timers.live.first?.delay == .seconds(5))

        try beginAgain()
        toolbar.setSceneActive(false)
        fire(.changed, at: .zero)
        #expect(toolbar.repositionedCenter == clamped && !toolbar.isControlPressed && timers.live.isEmpty)
        toolbar.setSceneActive(true)
        try #require(await settleWindow(window) { timers.live.first?.delay == .seconds(5) })

        try beginAgain()
        let rotated = CGRect(x: 0, y: 0, width: 420, height: 912)
        let rotatedInsets = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
        window.customSafeAreaInsets = rotatedInsets
        window.frame = rotated
        host.view.setNeedsLayout()
        try #require(await settleWindow(window) {
            !toolbar.isControlPressed && rotated.inset(by: rotatedInsets).contains(menu.convert(menu.bounds, to: window))
        })
        #expect(timers.live.first?.delay == .seconds(5))

        try beginAgain()
        toolbar.dismiss()
        fire(.changed, at: .zero)
        #expect(!toolbar.isControlPressed && timers.live.isEmpty)
        try #require(await settleWindow(window) { findViews(RadialMenuContainerView.self, in: host.view).isEmpty })
        toolbar.toggle()
        let defaultCenter = RadialMenuLayout(safeRect: rotated.inset(by: rotatedInsets), anchor: nil,
                                             isAccessibilityTextSize: isAccessibilitySize).center
        try #require(await settleWindow(window) {
            guard let reopened = findViews(RadialMenuContainerView.self, in: host.view).first else { return false }
            let point = reopened.convert(reopened.dismissButton.center, to: window)
            return hypot(point.x - defaultCenter.x, point.y - defaultCenter.y) < 0.5
        })
        #expect(toolbar.repositionedCenter == nil)
        let reopened = try #require(findViews(RadialMenuContainerView.self, in: host.view).first)
        let endOwner = ObjectIdentifier(reopened)
        try #require(toolbar.beginRepositioning(control: endOwner))
        toolbar.sessionEnded()
        toolbar.moveRepositioning(to: .zero, control: endOwner)
        #expect(!toolbar.isControlPressed && timers.live.isEmpty && toolbar.repositionedCenter == nil)
    }

    /// Gesture routing in an actual UIWindow with SwiftUI and UIKit views:
    /// - Outside points hit `DesktopView` directly (no blocking full-screen backdrop).
    /// - Common-ancestor coordinator owns outside single-tap dismissal and two-finger
    ///   double-tap across both `DesktopView` and the radial buttons.
    /// - Recognizer failure dependencies block only remote single-tap click while
    ///   keeping drag, pan, pinch, scroll, long-press, hover, and right-click unblocked.
    @Test func hitTestingGestureCoordinationAndRemoteGesturesWhileRadialMenuIsVisible() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let insets = UIEdgeInsets(top: 0, left: 68, bottom: 20, right: 68)
        let window = SafeAreaTestWindow(
            windowScene: scene,
            frame: CGRect(x: 0, y: 0, width: 912, height: 420),
            safeAreaInsets: insets
        )
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        var closed = 0
        var pointerLockHistory: [Bool] = []
        weak var hostRef: SessionHostingController?
        let host = SessionHostingController(rootView: SessionView(
            source: SessionSource(id: "radial-live-view", clipURL: nil),
            controller: controller,
            onClose: { closed += 1 },
            onPointerLockPreference: { pointerLockHistory.append($0); hostRef?.pointerLockRequested = $0 }
        ))
        hostRef = host
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        try #require(await settleWindow(window) {
            findViews(RadialMenuContainerView.self, in: host.view).count == 1
                && controller.toolbar.stage == .established
                && findViews(RadialMenuContainerView.self, in: host.view).first?.gestureCoordinator?.hostView != nil
        })

        let desktop = try #require(findViews(DesktopView.self, in: host.view).first)
        let radialContainer = try #require(findViews(RadialMenuContainerView.self, in: host.view).first)
        let coordinator = try #require(radialContainer.gestureCoordinator)
        let ancestor = try #require(coordinator.hostView)

        // 1. Common-ancestor gesture ownership.
        #expect(desktop.isDescendant(of: ancestor))
        #expect(radialContainer.isDescendant(of: ancestor))
        for control in radialContainer.controls {
            #expect(control.isDescendant(of: ancestor))
            #expect(control.isMultipleTouchEnabled)
            #expect(control.gestureRecognizerShouldBegin(coordinator.radialTwoFingerDoubleTap))
        }
        #expect(ancestor.gestureRecognizers?.contains(coordinator.outsideDismissTap) == true)
        #expect(ancestor.gestureRecognizers?.contains(coordinator.radialTwoFingerDoubleTap) == true)

        // DesktopView keeps its original 3 tap recognizers unchanged.
        let desktopTaps = desktop.gestureRecognizers?.compactMap { $0 as? UITapGestureRecognizer } ?? []
        #expect(desktopTaps.count == 3)

        // 2. Hit-testing while visible: outside points hit DesktopView directly;
        //    only the circular radial medallion owns hits inside its radius.
        let safeMarginPoint = CGPoint(x: 16, y: 16)
        let outsidePoint = CGPoint(x: 120, y: 300)
        #expect(window.hitTest(safeMarginPoint, with: nil) === desktop)
        #expect(window.hitTest(outsidePoint, with: nil) === desktop)

        let containerCornerInWindow = radialContainer.convert(CGPoint(x: 2, y: 2), to: window)
        #expect(window.hitTest(containerCornerInWindow, with: nil) === desktop) // outside circle inside square bounds

        for control in radialContainer.controls {
            let center = control.convert(CGPoint(x: control.bounds.midX, y: control.bounds.midY), to: window)
            #expect(window.hitTest(center, with: nil)?.isDescendant(of: control) == true)
        }
        // Points inside the circular medallion between buttons hit radialContainer (never DesktopView).
        let hubCenter = radialContainer.dismissButton.center
        let ringGapBetweenHubAndDisplay = CGPoint(
            x: hubCenter.x,
            y: (radialContainer.displayButton.frame.maxY + radialContainer.dismissButton.frame.minY) / 2
        )
        let gapLocal = CGPoint(x: hubCenter.x, y: (radialContainer.closeButton.frame.minY + radialContainer.dismissButton.frame.maxY) / 2)
        #expect(window.hitTest(radialContainer.convert(ringGapBetweenHubAndDisplay, to: window), with: nil) === radialContainer)
        let gapInWindow = radialContainer.convert(gapLocal, to: window)
        #expect(window.hitTest(gapInWindow, with: nil) === radialContainer)

        // 3. Touch filtering and recognizer failure dependencies.
        let desktopTouch = TouchSample(view: desktop, pointInView: desktop.convert(outsidePoint, from: window))
        let desktopMouseTouch = TouchSample(view: desktop, pointInView: desktop.convert(outsidePoint, from: window), type: .indirectPointer)
        let menuTouch = TouchSample(view: radialContainer.displayButton, pointInView: CGPoint(x: 32, y: 32))
        let keyboardTouch = TouchSample(view: radialContainer.keyboardButton, pointInView: CGPoint(x: 32, y: 32))
        let closeTouch = TouchSample(view: radialContainer.closeButton, pointInView: CGPoint(x: 32, y: 32))
        let dismissTouch = TouchSample(view: radialContainer.dismissButton, pointInView: CGPoint(x: 24, y: 24))
        let ringGapTouch = TouchSample(view: radialContainer, pointInView: gapLocal)

        // outsideDismissTap receives only touches on DesktopView outside the radial circle.
        #expect(coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: desktopTouch))
        #expect(coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: desktopMouseTouch))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: menuTouch))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: keyboardTouch))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: closeTouch))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: dismissTouch))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: ringGapTouch))
        #expect(coordinator.outsideDismissTap.delaysTouchesBegan && coordinator.outsideDismissTap.cancelsTouchesInView)

        // outsideDismissTap suppresses ONLY DesktopView's single-tap click; pan, pinch,
        // long-press, scroll wheel, hover, and right-click remain unblocked!
        #expect(coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldBeRequiredToFailBy: desktop.singleTapRecognizer))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldBeRequiredToFailBy: desktop.panRecognizer))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldBeRequiredToFailBy: desktop.pinchRecognizer))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldBeRequiredToFailBy: desktop.longPressRecognizer))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldBeRequiredToFailBy: desktop.rightTapRecognizer))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldBeRequiredToFailBy: desktop.toolbarToggleRecognizer))
        for recognizer in desktop.gestureRecognizers ?? [] where recognizer !== desktop.singleTapRecognizer {
            #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldBeRequiredToFailBy: recognizer))
        }

        // radialTwoFingerDoubleTap receives touches on DesktopView AND all radial controls.
        #expect(coordinator.radialTwoFingerDoubleTap.numberOfTouchesRequired == 2)
        #expect(coordinator.radialTwoFingerDoubleTap.numberOfTapsRequired == 2)
        #expect(coordinator.radialTwoFingerDoubleTap.allowedTouchTypes == [NSNumber(value: UITouch.TouchType.direct.rawValue)])
        #expect(coordinator.radialTwoFingerDoubleTap.delaysTouchesEnded && coordinator.radialTwoFingerDoubleTap.cancelsTouchesInView)
        for touch in [desktopTouch, menuTouch, keyboardTouch, closeTouch, dismissTouch, ringGapTouch] {
            #expect(coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldReceive: touch))
        }
        #expect(coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: desktop.toolbarToggleRecognizer))
        #expect(coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: desktop.rightTapRecognizer))
        #expect(coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: desktop.singleTapRecognizer))
        #expect(coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: coordinator.outsideDismissTap))
        #expect(coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: radialContainer.ringTapRecognizer))
        #expect(!coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: desktop.panRecognizer))
        #expect(!coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: desktop.pinchRecognizer))
        #expect(!coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: desktop.longPressRecognizer))
        // Non-long-press recognizers on SessionMenuControl (e.g. menu presentation) yield to two-finger double tap.
        for recognizer in radialContainer.displayButton.gestureRecognizers ?? [] {
            let isLongHold = (recognizer as? UILongPressGestureRecognizer).map { $0.minimumPressDuration > 0.1 } ?? false
            #expect(coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldBeRequiredToFailBy: recognizer) == !isLongHold)
        }

        // Pressing a radial control or opening a command menu suspends outside tap dismissal.
        radialContainer.keyboardButton.sendActions(for: .touchDown)
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: desktopTouch))
        radialContainer.keyboardButton.sendActions(for: .touchCancel)
        #expect(coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: desktopTouch))
        controller.toolbar.setMenuOpen(true)
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: desktopTouch))
        controller.toolbar.setMenuOpen(false)
        #expect(coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: desktopTouch))

        // 4. Remote drag, local pan, pinch, and two-finger scroll remain available while radial menu is visible!
        var remoteInputs: [ViewInput] = []
        let wiredOnInput = desktop.onInput
        desktop.onInput = { event in remoteInputs.append(event); wiredOnInput?(event) }

        let renderer = try #require(controller.renderer)
        let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 1600, canvasHeight: 800,
                                  pictureWidth: 1600, pictureHeight: 200, cropTop: 0, visibleHeight: 200)
        renderer.shown = DesktopSnapshot(updateSequence: 1, rtpTimestamp: 1, generation: 1, layout: layout,
                                         stripes: [nil, nil, nil, nil], changedStripes: [], newestSubmitNanos: 0)
        renderer.viewportPixels = CGRect(x: 0, y: 0, width: 912, height: 420)

        // Pinch-to-zoom while radial menu is visible.
        let pinch = PinchSample()
        pinch.send(to: desktop, .began, at: outsidePoint)
        pinch.send(to: desktop, .changed, scale: 1.5, at: outsidePoint)
        pinch.send(to: desktop, .ended, at: outsidePoint)
        #expect(renderer.zoom > 1.4 && controller.toolbar.isVisible)

        // Local pan while radial menu is visible.
        controller.panEnabled = true
        desktop.panEnabled = true
        let pan = PanGestureSample()
        pan.sampleState = .changed; pan.fingers = 1; pan.delta = CGPoint(x: 30, y: 20)
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        #expect(renderer.pan != .zero && controller.toolbar.isVisible)
        controller.panEnabled = false
        desktop.panEnabled = false

        // Each gesture below is its own touch sequence: its first finger lands on the desktop.
        var landed: FingerTouch?
        func touchDown() {
            landed?.touchPhase = .ended
            let finger = FingerSet([pan.point])
            pan.finger = finger
            landed = land(desktop, finger, 0)
        }

        // Trackpad pointer move while radial menu is visible.
        remoteInputs.removeAll()
        touchDown()
        pan.sampleState = .changed; pan.fingers = 1; pan.delta = CGPoint(x: 15, y: 10)
        pan.point.x += 15; pan.point.y += 10
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        #expect(remoteInputs.contains { if case .relative = $0 { true } else { false } })
        #expect(controller.toolbar.isVisible) // pointer motion alone never dismisses

        // Direct-mode 1-finger drag while radial menu is visible emits button-down and absolute drag.
        controller.trackpad = false
        desktop.trackpad = false
        remoteInputs.removeAll()
        pan.point = outsidePoint
        // A synthetic eligible landing: the drag's finger lands with the view's
        // admission cleared, restored at once. This window's controller has no
        // session and still refuses every remote input, so this checks what the
        // view emits, not admission, and the menu stays up.
        let sessionAdmission = desktop.admitsInput
        desktop.admitsInput = nil
        touchDown()
        desktop.admitsInput = sessionAdmission
        pan.sampleState = .began; pan.fingers = 1
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        pan.sampleState = .changed; pan.point = CGPoint(x: outsidePoint.x + 20, y: outsidePoint.y + 12)
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        pan.sampleState = .ended
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        #expect(remoteInputs.contains { if case .button(_, 1, false, _) = $0 { true } else { false } })
        #expect(remoteInputs.contains { if case .absolute = $0 { true } else { false } })
        #expect(remoteInputs.contains { if case .pointerRelease = $0 { true } else { false } })
        #expect(!remoteInputs.contains { if case .release = $0 { true } else { false } })
        controller.trackpad = true
        desktop.trackpad = true

        // Two-finger scroll while radial menu is visible delivers wheel events
        // once the pair is classified.
        remoteInputs.removeAll()
        touchDown()
        pan.sampleState = .changed; pan.fingers = 2; pan.delta = CGPoint(x: 0, y: 24)
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        pan.point.y += 24; pan.delta = CGPoint(x: 0, y: 24)
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        #expect(remoteInputs.contains { if case .wheel = $0 { true } else { false } })

        // Ring gap tap inside the medallion refreshes timeout locally without remote input.
        remoteInputs.removeAll()
        let beforeRingTap = try #require(timers.live.first)
        fireTapRecognizer(radialContainer.ringTapRecognizer, on: radialContainer, selector: "handleRingGapTap:", at: gapLocal)
        #expect(controller.toolbar.isVisible && beforeRingTap.cancelled && timers.live.count == 1 && remoteInputs.isEmpty)

        // 5. Outside single-tap dismisses locally with zero remote click and restores pointer lock!
        remoteInputs.removeAll()
        #expect(!host.prefersPointerLocked)
        fireTapRecognizer(coordinator.outsideDismissTap, on: coordinator, selector: "handleOutsideDismissTap:", at: outsidePoint)
        // Immediately (mid-exit animation): container stops intercepting and coordinator stops receiving!
        #expect(!controller.toolbar.isVisible)
        #expect(!radialContainer.point(inside: radialContainer.dismissButton.center, with: nil))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: desktopTouch))
        #expect(!coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldReceive: menuTouch))
        #expect(remoteInputs.isEmpty)

        try #require(await settleWindow(window) {
            findViews(RadialMenuContainerView.self, in: host.view).isEmpty
                && host.prefersPointerLocked
        })
        // Coordinator recognizers are cleanly detached from the ancestor when hidden.
        #expect(ancestor.gestureRecognizers?.contains(coordinator.outsideDismissTap) != true)
        #expect(ancestor.gestureRecognizers?.contains(coordinator.radialTwoFingerDoubleTap) != true)
        #expect(pointerLockHistory == [false, true])

        // 6. Re-open via two-finger double tap near edge, then close via two-finger double tap over radial menu:
        //    no command activates, no remote input leaks, and pointer lock hands over cleanly!
        let edgeTap = TapSample()
        edgeTap.point = CGPoint(x: 10, y: 10)
        edgeTap.send(to: desktop, "toolbarToggled:")
        try #require(await settleWindow(window) {
            guard controller.toolbar.isVisible,
                  let container = findViews(RadialMenuContainerView.self, in: host.view).first,
                  container.gestureCoordinator?.hostView != nil else { return false }
            let center = container.dismissButton.convert(CGPoint(x: container.dismissButton.bounds.midX, y: container.dismissButton.bounds.midY), to: window)
            return window.hitTest(center, with: nil)?.isDescendant(of: container.dismissButton) == true
        })
        #expect(!host.prefersPointerLocked)

        let reopened = try #require(findViews(RadialMenuContainerView.self, in: host.view).first)
        let reopenedCoordinator = try #require(reopened.gestureCoordinator)
        // Simulate button touchDown started on Close just before two-finger double tap resolves.
        reopened.closeButton.sendActions(for: .touchDown)
        #expect(controller.toolbar.isControlPressed)
        fireTapRecognizer(reopenedCoordinator.radialTwoFingerDoubleTap, on: reopenedCoordinator, selector: "handleTwoFingerDoubleTap:")
        #expect(!controller.toolbar.isVisible && !controller.toolbar.isControlPressed && closed == 0 && remoteInputs.isEmpty)
        try #require(await settleWindow(window) {
            findViews(RadialMenuContainerView.self, in: host.view).isEmpty && host.prefersPointerLocked
        })
        #expect(pointerLockHistory == [false, true, false, true])

        // 7. Auto-dismissal (5-second inactivity timeout) detaches recognizers and restores pointer lock,
        //    while a held remote button defers pointer lock until release.
        desktop.onToolbarToggle?()
        try #require(await settleWindow(window) {
            findViews(RadialMenuContainerView.self, in: host.view).count == 1 && !host.prefersPointerLocked
        })
        controller.toolbar.setRemoteButtonHeld(true)
        timers.fire(try #require(timers.live.first))
        try #require(await settleWindow(window) {
            findViews(RadialMenuContainerView.self, in: host.view).isEmpty
        })
        #expect(!host.prefersPointerLocked) // remote button still held
        controller.toolbar.setRemoteButtonHeld(false)
        try #require(await settleWindow(window) { host.prefersPointerLocked })
        #expect(ancestor.gestureRecognizers?.contains(reopenedCoordinator.outsideDismissTap) != true)
    }

    @Test func radialMenuCommandsPlacementHitTestingAndAccessibilityInLiveWindow() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let insets = UIEdgeInsets(top: 0, left: 68, bottom: 20, right: 68)
        let window = SafeAreaTestWindow(
            windowScene: scene,
            frame: CGRect(x: 0, y: 0, width: 912, height: 420),
            safeAreaInsets: insets
        )
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        var closed = 0, endedBeforeDismissal: [Bool] = []
        let host = SessionHostingController(rootView: SessionView(
            source: SessionSource(id: "radial-live", clipURL: nil),
            controller: controller,
            onClose: { closed += 1; endedBeforeDismissal.append(controller.toolbar.stage == .ended) }
        ))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        try #require(await settleWindow(window) {
            findViews(RadialMenuContainerView.self, in: host.view).count == 1
                && findViews(SessionDismissButton.self, in: host.view).count == 1
                && controller.toolbar.stage == .established
        })

        let desktop = try #require(findViews(DesktopView.self, in: host.view).first)
        var remoteInputs: [ViewInput] = []
        let wiredOnInput = desktop.onInput
        desktop.onInput = { event in remoteInputs.append(event); wiredOnInput?(event) }

        let menuButton = try #require(findViews(RadialMenuContainerView.self, in: host.view).first?.displayButton)
        let actionButtons = findViews(SessionActionButton.self, in: host.view)
        let dismissButton = try #require(findViews(SessionDismissButton.self, in: host.view).first)
        let radialContainer = try #require(findViews(RadialMenuContainerView.self, in: host.view).first)

        // Replay omits Audio, Clipboard and Files without moving the other slots.
        #expect(radialContainer.controls.map(\.accessibilityIdentifier) == [
            "radial.display", "radial.pan", "radial.input", "radial.keyboard", "radial.close", "radial.dismiss",
        ])
        #expect(findViews(AudioMenuControl.self, in: host.view).isEmpty)
        #expect(Set(actionButtons.compactMap { $0.configuration?.title }) == ["Pan", "Keyboard", "Close"])
        #expect(menuButton.radialSymbolName == "display" && menuButton.configuration?.image != nil)

        // Accessibility labels, values, hints, identifiers, SF Symbols, traversal order, and >= 44x44 targets.
        let keyboardButton = try #require(actionButtons.first { $0.configuration?.title == "Keyboard" })
        let closeButton = try #require(actionButtons.first { $0.configuration?.title == "Close" })
        #expect(keyboardButton.radialSymbolName == "keyboard" && keyboardButton.configuration?.image != nil)
        #expect(closeButton.radialSymbolName == "rectangle.portrait.and.arrow.right" && closeButton.configuration?.image != nil)
        #expect(dismissButton.radialSymbolName == "xmark" && dismissButton.configuration?.image != nil)
        #expect(menuButton.accessibilityLabel == "Display")
        #expect(menuButton.accessibilityIdentifier == "radial.display")
        #expect(menuButton.accessibilityHint == "Opens resolution and Fit options.")
        #expect(keyboardButton.accessibilityLabel == "Keyboard")
        #expect(keyboardButton.accessibilityIdentifier == "radial.keyboard")
        #expect(keyboardButton.accessibilityValue == "Hidden")
        #expect(keyboardButton.accessibilityHint == "Shows the on-screen keyboard.")
        #expect(!keyboardButton.accessibilityTraits.contains(.selected))
        #expect(closeButton.accessibilityLabel == "Close")
        #expect(closeButton.accessibilityHint == "Ends the session.")
        #expect(dismissButton.accessibilityLabel == "Dismiss session controls")
        #expect(dismissButton.isEnabled)
        #expect((radialContainer.accessibilityElements as? [NSObject]) == radialContainer.controls)
        for control in radialContainer.controls {
            #expect(control.bounds.width >= 44 && control.bounds.height >= 44)
        }

        let renderer = try #require(controller.renderer)
        let menuItems = try #require(menuButton.menu?.children as? [UIAction])
        #expect(menuItems.map(\.title) == ["Retina", "More Space", "Fit"])
        #expect(menuItems.map(\.state) == [.on, .off, .off])
        renderer.zoom = 2.5
        menuItems[1].performWithSender(nil, target: nil)
        try #require(await settleWindow(window) {
            (menuButton.menu?.children[1] as? UIAction)?.state == .on
        })
        #expect(controller.profile == .moreSpace && renderer.zoom == 2.5)

        let fitAction = try #require(menuButton.menu?.children[2] as? UIAction)
        fitAction.performWithSender(nil, target: nil)
        #expect(renderer.zoom == 1 && controller.profile == .moreSpace)
        #expect(controller.toolbar.isVisible && timers.live.first?.delay == .seconds(5))
        let retina = try #require(menuButton.menu?.children[0] as? UIAction)
        retina.performWithSender(nil, target: nil)
        #expect(controller.profile == .retina)

        // Keyboard opens the software keyboard and immediately dismisses radial controls
        // without dismissing the newly opened software keyboard.
        keyboardButton.sendActions(for: .touchDown)
        keyboardButton.sendActions(for: .touchUpInside)
        try #require(await settleWindow(window) {
            !controller.toolbar.isVisible
                && findViews(RadialMenuContainerView.self, in: host.view).isEmpty
                && desktop.keyboardShown
        })
        #expect(controller.keyboardShown && desktop.keyboardShown)
        #expect(desktop.inputView == nil && desktop.inputAccessoryView != nil)
        #expect(timers.live.isEmpty && remoteInputs.isEmpty)

        // Re-open near top-left edge via two-finger double tap: clamps inside safe areas
        // and Keyboard reflects the open state through accessibility.
        let edgeTap = TapSample()
        edgeTap.point = CGPoint(x: 10, y: 10)
        edgeTap.send(to: desktop, "toolbarToggled:")
        try #require(await settleWindow(window) {
            guard controller.toolbar.isVisible,
                  let dismiss = findViews(SessionDismissButton.self, in: host.view).first else { return false }
            let center = dismiss.convert(CGPoint(x: dismiss.bounds.midX, y: dismiss.bounds.midY), to: window)
            return window.hitTest(center, with: nil)?.isDescendant(of: dismiss) == true
        })
        let reopenedDismiss = try #require(findViews(SessionDismissButton.self, in: host.view).first)
        let reopenedMenu = try #require(findViews(RadialMenuContainerView.self, in: host.view).first?.displayButton)
        let reopenedKeyboard = try #require(findViews(SessionActionButton.self, in: host.view).first { $0.configuration?.title == "Keyboard" })
        let reopenedClose = try #require(findViews(SessionActionButton.self, in: host.view).first { $0.configuration?.title == "Close" })
        #expect(reopenedKeyboard.accessibilityValue == "Shown")
        #expect(reopenedKeyboard.accessibilityHint == "Hides the on-screen keyboard.")
        #expect(reopenedKeyboard.accessibilityTraits.contains(.selected))
        let safeRect = window.bounds.inset(by: insets)
        for control in [reopenedDismiss as UIView, reopenedMenu, reopenedKeyboard, reopenedClose] {
            let rect = control.convert(control.bounds, to: window)
            #expect(safeRect.contains(rect))
        }

        // Activating Keyboard again hides the software keyboard and dismisses radial controls.
        reopenedKeyboard.sendActions(for: .touchDown)
        reopenedKeyboard.sendActions(for: .touchUpInside)
        try #require(await settleWindow(window) {
            !controller.toolbar.isVisible
                && findViews(RadialMenuContainerView.self, in: host.view).isEmpty
                && !desktop.keyboardShown
        })
        #expect(!controller.keyboardShown && !desktop.keyboardShown)
        #expect(desktop.inputView != nil && desktop.inputAccessoryView == nil)

        // Re-open and verify VoiceOver Escape gesture and central X hub dismiss locally with zero remote input.
        edgeTap.send(to: desktop, "toolbarToggled:")
        try #require(await settleWindow(window) { findViews(RadialMenuContainerView.self, in: host.view).count == 1 })
        let escapeContainer = try #require(findViews(RadialMenuContainerView.self, in: host.view).first)
        #expect(escapeContainer.accessibilityPerformEscape())
        try #require(await settleWindow(window) {
            !controller.toolbar.isVisible && findViews(RadialMenuContainerView.self, in: host.view).isEmpty
        })
        #expect(remoteInputs.isEmpty && closed == 0)

        edgeTap.send(to: desktop, "toolbarToggled:")
        try #require(await settleWindow(window) {
            guard let dismiss = findViews(SessionDismissButton.self, in: host.view).first else { return false }
            let center = dismiss.convert(CGPoint(x: dismiss.bounds.midX, y: dismiss.bounds.midY), to: window)
            return window.hitTest(center, with: nil)?.isDescendant(of: dismiss) == true
        })
        let finalDismiss = try #require(findViews(SessionDismissButton.self, in: host.view).first)
        let dismissCenter = finalDismiss.convert(CGPoint(x: finalDismiss.bounds.midX, y: finalDismiss.bounds.midY), to: window)
        #expect(window.hitTest(dismissCenter, with: nil)?.isDescendant(of: finalDismiss) == true)
        finalDismiss.sendActions(for: .touchDown)
        finalDismiss.sendActions(for: .touchUpInside)
        try #require(await settleWindow(window) {
            !controller.toolbar.isVisible && findViews(SessionDismissButton.self, in: host.view).isEmpty
        })
        #expect(remoteInputs.isEmpty && closed == 0)
        #expect(window.hitTest(dismissCenter, with: nil) === desktop)

        // Remote desktop gestures work normally once dismissed.
        let clickTap = TapSample()
        clickTap.point = CGPoint(x: 400, y: 200)
        clickTap.send(to: desktop, "tapped:")
        clickTap.send(to: desktop, "rightTapped:")
        let clickMasks = remoteInputs.compactMap { input -> UInt8? in
            if case .click(_, let mask, _, _) = input { return mask }
            return nil
        }
        #expect(clickMasks == [1, 4])

        // Close, last because it ends the session: it stops the session before
        // asking for the dismissal (distinct from the central X dismissal).
        edgeTap.send(to: desktop, "toolbarToggled:")
        var finalClose: SessionActionButton?
        try #require(await settleWindow(window) {
            finalClose = findViews(SessionActionButton.self, in: host.view).first { $0.configuration?.title == "Close" }
            return finalClose != nil
        })
        finalClose?.sendActions(for: .touchDown)
        finalClose?.sendActions(for: .touchUpInside)
        #expect(closed == 1 && endedBeforeDismissal == [true] && controller.toolbar.isVisible)
    }

    @Test(arguments: [
        (CGSize(width: 420, height: 912), UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)),
        (CGSize(width: 912, height: 420), UIEdgeInsets(top: 0, left: 68, bottom: 20, right: 68)),
        (CGSize(width: 834, height: 1194), UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0)),
        (CGSize(width: 1194, height: 834), UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0)),
    ])
    func adaptsAcrossOrientationsAndDeviceSizesWithoutClipping(_ size: CGSize, _ insets: UIEdgeInsets) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = SafeAreaTestWindow(windowScene: scene, frame: CGRect(origin: .zero, size: size), safeAreaInsets: insets)
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        let host = SessionHostingController(rootView: SessionView(
            source: SessionSource(id: "radial-orient", clipURL: nil),
            controller: controller,
            onClose: {}
        ))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        try #require(await settleWindow(window) {
            findViews(RadialMenuContainerView.self, in: host.view).count == 1
                && controller.toolbar.stage == .established
        })

        // Re-open anchored at the bottom-right corner and verify safe-area containment.
        controller.toolbar.dismiss()
        try #require(await settleWindow(window) {
            findViews(SessionDismissButton.self, in: host.view).isEmpty
        })
        controller.toolbar.toggle(at: CGPoint(x: size.width, y: size.height))
        let safeRect = window.bounds.inset(by: insets)
        try #require(await settleWindow(window) {
            let current: [UIView] = findViews(SessionToolbarControl.self, in: host.view)
            guard current.count == 6, let dismiss = findViews(SessionDismissButton.self, in: host.view).first else { return false }
            let dismissRect = dismiss.convert(dismiss.bounds, to: window)
            return dismissRect.width >= 44 && dismissRect.height >= 44 && dismissRect.midY > safeRect.midY
        })
        let controls: [UIView] = findViews(SessionToolbarControl.self, in: host.view)
        #expect(controls.count == 6) // Five always-available commands and center dismiss
        for control in controls {
            let rect = control.convert(control.bounds, to: window)
            #expect(rect.width >= 44 && rect.height >= 44)
            #expect(safeRect.contains(rect))
        }

        // Rotate / swap dimensions live and verify controls remain cleanly inside the new safe area.
        let rotated = CGSize(width: size.height, height: size.width)
        let rotatedInsets = UIEdgeInsets(top: insets.left, left: insets.top, bottom: insets.right, right: insets.bottom)
        window.customSafeAreaInsets = rotatedInsets
        window.frame = CGRect(origin: .zero, size: rotated)
        host.view.setNeedsLayout()
        let rotatedSafeRect = window.bounds.inset(by: rotatedInsets)
        try #require(await settleWindow(window) {
            let current: [UIView] = findViews(SessionToolbarControl.self, in: host.view)
            return current.count == 6 && current.allSatisfy { rotatedSafeRect.contains($0.convert($0.bounds, to: window)) }
        })
    }

    @Test func dynamicTypeAccessibilitySizePreservesNonOverlappingRadialLayout() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let insets = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)
        let window = SafeAreaTestWindow(
            windowScene: scene,
            frame: CGRect(x: 0, y: 0, width: 420, height: 912),
            safeAreaInsets: insets
        )
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        controller.setProfile(.moreSpace)
        let host = UIHostingController(rootView: SessionView(
            source: SessionSource(id: "radial-ax5", clipURL: nil),
            controller: controller,
            onClose: {}
        ).environment(\.dynamicTypeSize, .accessibility5))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        try #require(await settleWindow(window) {
            findViews(SessionToolbarControl.self, in: host.view).count == 6
                && controller.toolbar.stage == .established
        })

        let safeRect = window.bounds.inset(by: insets)
        let controls = findViews(SessionToolbarControl.self, in: host.view)
        let frames = controls.map { $0.convert($0.bounds, to: window) }
        for frame in frames {
            #expect(frame.width >= 44 && frame.height >= 44)
            #expect(safeRect.contains(frame))
        }
        // Circular controls must not overlap each other even at AX5 Dynamic Type.
        for i in 0..<frames.count {
            for j in (i + 1)..<frames.count {
                let a = frames[i], b = frames[j]
                let distance = hypot(a.midX - b.midX, a.midY - b.midY)
                #expect(distance >= (a.width + b.width) / 2 + 2)
            }
        }
        // Controls remain within the compact accessibility medallion.
        let union = frames.reduce(CGRect.null) { $0.union($1) }
        #expect(union.width <= RadialMenuLayout.accessibilityDiameter && union.height <= RadialMenuLayout.accessibilityDiameter)
    }

    @Test func hudAndEscAreAbsentFromProductionSessionView() {
        let view = SessionView(source: SessionSource(id: "release-check", clipURL: nil), onClose: {})
        let labels = Set(Mirror(reflecting: view).children.compactMap(\.label))
        #if (DEBUG && VICINIA_DEVELOPER_TOOLS) || VICINIA_MEASUREMENT_TOOLS
        #expect(labels.contains(where: { $0.hasSuffix("showHUD") }))
        #else
        #expect(!labels.contains(where: { $0.hasSuffix("showHUD") }))
        #endif
    }

    @Test func hardwareEscapeAndKeyboardAccessoryEscapeRemainIntact() throws {
        let view = DesktopView(frame: CGRect(x: 0, y: 0, width: 800, height: 400))
        var keys: [(UInt32, Bool)] = []
        view.onInput = { input in
            if case .key(let symbol, let down) = input { keys.append((symbol, down)) }
        }

        // Physical hardware Escape key path.
        view.keyDown(.keyboardEscape, symbol: 0xff1b)
        view.keyUp(.keyboardEscape)
        #expect(keys.count == 2 && keys[0] == (0xff1b, true) && keys[1] == (0xff1b, false))

        // On-screen keyboard accessory bar Escape path.
        keys.removeAll()
        view.keyboardShown = true
        let accessory = try #require(view.inputAccessoryView as? KeyboardAccessoryView)
        let esc = try #require(accessory.button(for: .escape))
        esc.sendActions(for: .touchUpInside)
        #expect(keys.count == 2 && keys[0] == (0xff1b, true) && keys[1] == (0xff1b, false))
    }

    /// An external first-responder dismissal (e.g. iPadOS system keyboard dismiss
    /// key or sheet takeover) clears both `DesktopView.keyboardShown` and
    /// `SessionController.keyboardShown` without fighting UIKit's resignation, so
    /// the radial Keyboard control stays truthful and re-opens on the very next tap.
    @Test func externalFirstResponderDismissalClearsKeyboardStateAndAllowsImmediateReopen() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = SafeAreaTestWindow(
            windowScene: scene,
            frame: CGRect(x: 0, y: 0, width: 912, height: 420),
            safeAreaInsets: UIEdgeInsets(top: 0, left: 68, bottom: 20, right: 68)
        )
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        let host = SessionHostingController(rootView: SessionView(
            source: SessionSource(id: "radial-keyboard-dismissal", clipURL: nil),
            controller: controller,
            onClose: {}
        ))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }

        try #require(await settleWindow(window) {
            findViews(SessionActionButton.self, in: host.view).count == 3
                && controller.toolbar.stage == .established
        })
        let desktop = try #require(findViews(DesktopView.self, in: host.view).first)
        let keyboardButton = try #require(findViews(SessionActionButton.self, in: host.view).first { $0.configuration?.title == "Keyboard" })

        // Open keyboard via radial Keyboard command (dismisses radial controls immediately).
        keyboardButton.sendActions(for: .touchDown)
        keyboardButton.sendActions(for: .touchUpInside)
        try #require(await settleWindow(window) {
            !controller.toolbar.isVisible && desktop.keyboardShown && desktop.isFirstResponder
        })
        #expect(controller.keyboardShown && desktop.keyboardShown && desktop.isFirstResponder)

        // Simulate external first-responder resignation (e.g. iPadOS keyboard dismiss key).
        let resigned = desktop.resignFirstResponder()
        #expect(resigned)
        #expect(!desktop.isFirstResponder)
        #expect(!desktop.keyboardShown && !controller.keyboardShown)

        // Re-open radial menu: Keyboard truthfully reports Hidden and single tap immediately re-opens.
        controller.toolbar.toggle(at: nil)
        try #require(await settleWindow(window) {
            findViews(SessionActionButton.self, in: host.view).count == 3
        })
        let reopenedKeyboard = try #require(findViews(SessionActionButton.self, in: host.view).first { $0.configuration?.title == "Keyboard" })
        #expect(reopenedKeyboard.accessibilityValue == "Hidden")
        #expect(!reopenedKeyboard.accessibilityTraits.contains(.selected))

        reopenedKeyboard.sendActions(for: .touchDown)
        reopenedKeyboard.sendActions(for: .touchUpInside)
        try #require(await settleWindow(window) {
            !controller.toolbar.isVisible && desktop.keyboardShown && desktop.isFirstResponder
        })
        #expect(controller.keyboardShown && desktop.keyboardShown && desktop.isFirstResponder)
    }

    /// Choosing Trackpad or Direct in the Input menu, even the mode already in
    /// use, turns local pan off, so one-finger input reaches the Mac again. The
    /// local zoom and pan stay as they were, and the Pan button still
    /// toggles. The view's own observers end the current input once for each
    /// setting that changed: local pan, and the mode when it differs.
    @Test(arguments: [true, false])
    func choosingAnInputModeTurnsLocalPanOffAndRestoresRemoteInput(_ chooseTrackpad: Bool) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = SafeAreaTestWindow(windowScene: scene, frame: CGRect(x: 0, y: 0, width: 912, height: 420),
                                        safeAreaInsets: UIEdgeInsets(top: 0, left: 68, bottom: 20, right: 68))
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        let host = SessionHostingController(rootView: SessionView(
            source: SessionSource(id: "radial-input-mode", clipURL: nil),
            controller: controller,
            onClose: {},
            onPointerLockPreference: { _ in }
        ))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        try #require(await settleWindow(window) {
            controller.toolbar.stage == .established
                && findViews(RadialMenuContainerView.self, in: host.view).count == 1
                && findViews(DesktopView.self, in: host.view).count == 1
        })
        let desktop = try #require(findViews(DesktopView.self, in: host.view).first)
        let container = try #require(findViews(RadialMenuContainerView.self, in: host.view).first)
        let panButton = container.panButton
        let inputButton = container.inputButton
        func togglePan() {
            panButton.sendActions(for: .touchDown)
            panButton.sendActions(for: .touchUpInside)
        }
        #expect(inputButton.accessibilityLabel == "Input" && inputButton.accessibilityValue == "Trackpad")
        let input = try #require(inputButton.menu)
        #expect(input.options.contains(.singleSelection))
        #expect(input.children.map(\.title) == ["Trackpad", "Direct"])
        #expect((input.children as? [UIAction])?.map(\.state) == [.on, .off])
        #expect(panButton.menu == nil && panButton.accessibilityValue == "Off")
        #expect(!panButton.accessibilityTraits.contains(.selected))
        let inactiveIcon = panButton.radialSymbolName
        func isRelease(_ input: ViewInput) -> Bool { if case .release = input { true } else { false } }

        let renderer = try #require(controller.renderer)
        let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 1600, canvasHeight: 800,
                                  pictureWidth: 1600, pictureHeight: 200, cropTop: 0, visibleHeight: 200)
        renderer.shown = DesktopSnapshot(updateSequence: 1, rtpTimestamp: 1, generation: 1, layout: layout,
                                         stripes: [nil, nil, nil, nil], changedStripes: [], newestSubmitNanos: 0)
        renderer.viewportPixels = CGRect(x: 0, y: 0, width: 912, height: 420)
        renderer.zoom = 2
        var remote: [ViewInput] = []
        let wired = desktop.onInput
        desktop.onInput = { event in remote.append(event); wired?(event) }
        #expect(controller.trackpad && !controller.panEnabled)

        // With Local pan enabled, a finger pans the zoomed view and a tap stays local.
        togglePan()
        try #require(await settleWindow(window) { desktop.panEnabled })
        #expect(panButton.accessibilityValue == "On" && panButton.accessibilityTraits.contains(.selected))
        #expect(panButton.radialSymbolName != inactiveIcon && panButton.configuration?.image != nil)
        #expect(inputButton.menu === input)
        remote.removeAll()
        let pan = PanGestureSample()
        pan.sampleState = .changed; pan.fingers = 1; pan.delta = CGPoint(x: 30, y: 20)
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        let tap = TapSample()
        tap.point = CGPoint(x: 160, y: 300)
        tap.send(to: desktop, "tapped:")
        let zoom = renderer.zoom, panned = renderer.pan
        #expect(panned != .zero && remote.isEmpty)

        // Choosing an input mode turns local pan off and keeps the viewport.
        let mode = try #require(input.children[chooseTrackpad ? 0 : 1] as? UIAction)
        mode.performWithSender(nil, target: nil)
        try #require(await settleWindow(window) { !desktop.panEnabled && desktop.trackpad == chooseTrackpad })
        #expect(inputButton.accessibilityValue == (chooseTrackpad ? "Trackpad" : "Direct"))
        #expect(panButton.accessibilityValue == "Off" && !panButton.accessibilityTraits.contains(.selected))
        #expect(!controller.panEnabled && controller.trackpad == chooseTrackpad)
        #expect(renderer.zoom == zoom && renderer.pan == panned)
        #expect(remote.filter(isRelease).count == (chooseTrackpad ? 1 : 2) && remote.allSatisfy(isRelease))

        // A tap clicks and a one-finger stroke reaches the Mac instead of panning the view.
        remote.removeAll()
        tap.send(to: desktop, "tapped:")
        #expect(remote.contains { if case .click = $0 { true } else { false } })
        remote.removeAll()
        pan.point = CGPoint(x: 160, y: 300)
        let finger = FingerSet([pan.point])
        pan.finger = finger
        // A synthetic eligible landing: the stroke's finger lands with the
        // view's admission cleared, restored at once. This window's controller
        // has no session and still refuses every remote input, so this checks
        // what the view emits, not admission.
        let sessionAdmission = desktop.admitsInput
        desktop.admitsInput = nil
        let touch = land(desktop, finger, 0)
        desktop.admitsInput = sessionAdmission
        pan.sampleState = .began; pan.delta = .zero
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        pan.sampleState = .changed; pan.point = CGPoint(x: 175, y: 310); pan.delta = CGPoint(x: 15, y: 10)
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        pan.sampleState = .ended; pan.delta = .zero
        _ = desktop.perform(NSSelectorFromString("moved:"), with: pan)
        touch.touchPhase = .ended
        #expect(renderer.pan == panned)
        if chooseTrackpad {
            #expect(remote.contains { if case .relative = $0 { true } else { false } })
        } else {
            #expect(remote.contains { if case .button(_, 1, false, _) = $0 { true } else { false } })
        }

        // Direct Pan toggling leaves the mode alone.
        togglePan()
        try #require(await settleWindow(window) { desktop.panEnabled })
        #expect(controller.trackpad == chooseTrackpad)
        togglePan()
        try #require(await settleWindow(window) { !desktop.panEnabled })
        #expect(controller.trackpad == chooseTrackpad && desktop.trackpad == chooseTrackpad)

        togglePan()
        try #require(await settleWindow(window) { desktop.panEnabled })
        remote.removeAll()
        let activeMode = try #require(inputButton.menu?.children[chooseTrackpad ? 0 : 1] as? UIAction)
        #expect(activeMode.state == .on)
        activeMode.performWithSender(nil, target: nil)
        try #require(await settleWindow(window) { !desktop.panEnabled })
        #expect(desktop.trackpad == chooseTrackpad && renderer.zoom == zoom && renderer.pan == panned)
        #expect(remote.count == 1 && remote.allSatisfy(isRelease))
    }
}

/// Live accessory actions and audio lifecycles coexist with the radial controls.
@Suite("Radial controls and Mac audio coexistence", .serialized)
@MainActor
struct RadialAudioCoexistenceTests {
    /// Distinct loopback IPv4 literal so `HostKeyPinStore` never races with
    /// `SessionControlTests` (`127.0.0.1`) while `MediaTransport.bind` stays literal IPv4.
    private static let pinHost = "127.0.0.77"

    private func eventually(_ timeout: Duration = .seconds(5), _ condition: @Sendable () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    private func settle(_ window: UIWindow, timeout: Duration = .seconds(8), until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        repeat {
            window.layoutIfNeeded()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        return condition()
    }

    @Test func audioAttentionNoticeUsesRadialControlsWordingAndPreservesConditions() {
        for state: AudioPipeline.State in [.interrupted(.system), .interrupted(.routeLost), .interrupted(.mediaServices)] {
            #expect(state.needsAttention && state.canResume)
            #expect(state.notice.contains("Resume it from Audio in session controls."))
            #expect(!state.notice.localizedCaseInsensitiveContains("toolbar"))
            #expect(state.statusBadge == .attention && state.statusBadge.symbolName == "exclamationmark")
        }
        let failed = AudioPipeline.State.failed("Audio output unavailable.")
        #expect(failed.needsAttention && failed.canResume)
        #expect(failed.notice == "Audio output unavailable. The desktop is not affected.")
        #expect(failed.statusBadge == .attention && failed.statusBadge.symbolName == "exclamationmark")
        #expect(AudioPipeline.State.playing.statusBadge == .active && AudioPipeline.State.playing.statusBadge.symbolName == "waveform")
        #expect(AudioPipeline.State.negotiating.statusBadge == .negotiating && AudioPipeline.State.negotiating.statusBadge.symbolName == "ellipsis")
        #expect(AudioPipeline.State.muted.statusBadge == .muted && AudioPipeline.State.muted.statusBadge.symbolName == "speaker.slash.fill")
        #expect(AudioPipeline.State.disabled.statusBadge == .inactive && AudioPipeline.State.disabled.statusBadge.symbolName == "minus")
        #expect(AudioPipeline.State.unavailable.statusBadge == .inactive && AudioPipeline.State.unavailable.statusBadge.symbolName == "minus")
        // Non-color-only invariant: every distinct visual status category has a unique SF Symbol glyph.
        let distinctBadges: [AudioPipeline.State.StatusBadge] = [.active, .negotiating, .muted, .inactive, .attention]
        #expect(Set(distinctBadges.map(\.symbolName)).count == distinctBadges.count)
        for calm: AudioPipeline.State in [.disabled, .negotiating, .playing, .muted, .unavailable] {
            #expect(!calm.needsAttention && !calm.canResume)
        }
    }

    @Test func audioControlUsesMusicNoteAndSuspendsTimeout() throws {
        let timers = ManualSchedule()
        let controller = SessionController(toolbar: makeRadialToolbar(timers))
        controller.toolbar.sessionEstablished(offeringHint: false)

        let audioButton = AudioMenuControl(controller: controller)
        #expect(audioButton.configuration?.title == "Audio")
        #expect(audioButton.radialSymbolName == "music.note" && audioButton.configuration?.image != nil)
        #expect(audioButton.accessibilityLabel == "Mac audio")
        #expect(audioButton.accessibilityHint == "Opens Mac audio options.")
        #expect(audioButton.accessibilityIdentifier == "radial.audio")
        #expect(audioButton.showsLargeContentViewer)
        let initialMenu = try #require(audioButton.menu)
        audioButton.refresh()
        #expect(audioButton.menu === initialMenu)

        // Pressing Audio and opening its menu suspend the 5-second auto-hide timer.
        let deadline = try #require(timers.live.first)
        let interaction = try #require(audioButton.contextMenuInteraction)
        audioButton.sendActions(for: .touchDown)
        #expect(controller.toolbar.isControlPressed && deadline.cancelled && timers.live.isEmpty)
        audioButton.contextMenuInteraction(interaction, willDisplayMenuFor: UIContextMenuConfiguration(), animator: nil)
        audioButton.sendActions(for: .touchCancel)
        #expect(controller.toolbar.isMenuOpen && !controller.toolbar.isControlPressed && timers.live.isEmpty)
        timers.fire(deadline)
        #expect(controller.toolbar.isVisible)
        audioButton.contextMenuInteraction(interaction, willEndFor: UIContextMenuConfiguration(), animator: nil)
        #expect(!controller.toolbar.isMenuOpen && timers.live.count == 1 && timers.live.first?.delay == .seconds(5))
    }

    /// The controls on screen follow the display limit: the Display menu
    /// gains and loses its note while it is shown, when nothing else that the
    /// controls show has changed.
    @Test func theDisplayMenuOnScreenFollowsTheDisplayLimit() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = SafeAreaTestWindow(windowScene: scene, frame: CGRect(x: 0, y: 0, width: 1194, height: 834), safeAreaInsets: .zero)
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        defer { controller.stop() }
        let desktop = DesktopView(frame: .zero)
        controller.attach(desktop)
        try #require(controller.renderer != nil)
        func show(_ points: CGSize, _ orientation: String) {
            desktop.onGeometry?(ViewportGeometry(boundsPoints: points, displayScale: 2, safeArea: .zero,
                                                 drawablePixels: CGSize(width: points.width * 2, height: points.height * 2),
                                                 interfaceOrientation: orientation, maximumFramesPerSecond: 60))
        }
        show(CGSize(width: 1164, height: 600), "landscapeRight")
        controller.toolbar.sessionEstablished(offeringHint: false)
        let host = UIHostingController(rootView: SessionRadialControlsOverlay(controller: controller, showsAudio: false, onClose: {}))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        func entries() -> [String] {
            findViews(SessionMenuControl.self, in: host.view).first { $0.accessibilityIdentifier == "radial.display" }?
                .menu?.children.map(\.title) ?? []
        }
        try #require(await settleWindow(window) { entries() == ["Retina", "More Space", "Fit"] })
        show(CGSize(width: 600, height: 1164), "portrait")                  // 2328 pixels tall: more than 2160
        try #require(controller.displayLimited)
        #expect(await settleWindow(window) { entries() == ["Retina", "More Space", "Fit", "Scaled to Fit"] })
        show(CGSize(width: 1164, height: 600), "landscapeRight")
        #expect(await settleWindow(window) { entries() == ["Retina", "More Space", "Fit"] })
    }

    @Test(arguments: [
        (CGSize(width: 420, height: 912), UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0), false),
        (CGSize(width: 912, height: 420), UIEdgeInsets(top: 0, left: 68, bottom: 20, right: 68), false),
        (CGSize(width: 834, height: 1194), UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0), false),
        (CGSize(width: 1194, height: 834), UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0), false),
        (CGSize(width: 420, height: 912), UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0), true),
    ])
    func audioSlotStaysFixedAcrossOrientationsDeviceSizesAndAccessibilityText(
        _ size: CGSize, _ insets: UIEdgeInsets, _ isAX5: Bool
    ) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = SafeAreaTestWindow(windowScene: scene, frame: CGRect(origin: .zero, size: size), safeAreaInsets: insets)
        let timers = ManualSchedule(), controller = SessionController(toolbar: makeRadialToolbar(timers))
        controller.toolbar.sessionEstablished(offeringHint: false)
        let baseOverlay = SessionRadialControlsOverlay(controller: controller, showsAudio: true, onClose: {})
        let rootView: AnyView = isAX5
            ? AnyView(baseOverlay.environment(\.dynamicTypeSize, .accessibility5))
            : AnyView(baseOverlay)
        let host = UIHostingController(rootView: rootView)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        try #require(await settleWindow(window) {
            findViews(SessionToolbarControl.self, in: host.view).count == 7
                && findViews(AudioMenuControl.self, in: host.view).count == 1
        })

        // Re-open anchored at the bottom-right corner and verify safe-area containment & zero overlap.
        controller.toolbar.dismiss()
        try #require(await settleWindow(window) { findViews(SessionToolbarControl.self, in: host.view).isEmpty })
        controller.toolbar.toggle(at: CGPoint(x: size.width, y: size.height))
        let safeRect = window.bounds.inset(by: insets)
        try #require(await settleWindow(window) {
            let current = findViews(SessionToolbarControl.self, in: host.view)
            guard current.count == 7, let dismiss = findViews(SessionDismissButton.self, in: host.view).first else { return false }
            let rect = dismiss.convert(dismiss.bounds, to: window)
            return rect.width >= 44 && rect.height >= 44 && rect.midY > safeRect.midY
        })

        let controls = findViews(SessionToolbarControl.self, in: host.view)
        let frames = controls.map { $0.convert($0.bounds, to: window) }
        for frame in frames {
            #expect(frame.width >= 44 && frame.height >= 44)
            #expect(safeRect.contains(frame))
        }
        for i in 0..<frames.count {
            for j in (i + 1)..<frames.count {
                let a = frames[i], b = frames[j]
                let distance = hypot(a.midX - b.midX, a.midY - b.midY)
                #expect(distance >= (a.width + b.width) / 2 + 2)
            }
        }
        let union = frames.reduce(CGRect.null) { $0.union($1) }
        #expect(union.width <= RadialMenuLayout.accessibilityDiameter && union.height <= RadialMenuLayout.accessibilityDiameter)

        // Rotate live and confirm all available controls stay inside the rotated safe area.
        let rotated = CGSize(width: size.height, height: size.width)
        let rotatedInsets = UIEdgeInsets(top: insets.left, left: insets.top, bottom: insets.right, right: insets.bottom)
        window.customSafeAreaInsets = rotatedInsets
        window.frame = CGRect(origin: .zero, size: rotated)
        host.view.setNeedsLayout()
        let rotatedSafeRect = window.bounds.inset(by: rotatedInsets)
        try #require(await settleWindow(window) {
            let current = findViews(SessionToolbarControl.self, in: host.view)
            return current.count == 7 && current.allSatisfy { rotatedSafeRect.contains($0.convert($0.bounds, to: window)) }
        })
    }

    @Test func liveSessionExposesEightCommandsAndPreservesAccessoryBehavior() async throws {
        try? HostKeyPinStore.forget(host: Self.pinHost)
        let directory = FileManager.default.temporaryDirectory.appending(path: "vicinia-radial-audio-\(UUID().uuidString)")
        let store = ProfileStore(directory: directory, legacyDefaults: nil)
        // The person turned Mac audio on for every Mac; this Mac has no choice of its own yet.
        try store.setDefaults(ProfilePreferences(audio: AudioPreference(enabled: true))).get()
        let binding = store.binding(host: Self.pinHost, username: "tester")
        let otherID = try store.create(endpoint: ConnectionEndpoint(host: "other.invalid", port: ConnectionEndpoint.defaultPort),
                                       username: "tester").get()
        let other = try #require(store.binding(for: otherID))
        other.save(ProfilePreferences(audio: AudioPreference(enabled: true)))

        let hostServer = try FakeHost(behavior: .valid)
        var advertisedCommands = [UInt8](repeating: 0, count: 22)
        let copyType = Int(FileCopyWire.messageType)
        advertisedCommands[6 + copyType / 8] = 0x80 >> (copyType % 8)
        let peer = FakeControlPeer(serverName: advertisedCommands)
        hostServer.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await hostServer.start()
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        let timers = ManualSchedule()
        let defaults = TestDefaults()
        let audioSession = FakeAudioSession()
        let controller = SessionController(
            channel: channel,
            evidence: EvidenceLog(),
            toolbar: makeRadialToolbar(timers, defaults: defaults.defaults),
            makeAudio: { AudioPipeline(enabled: $0, session: audioSession, output: .offline) },
            slot: LiveSessionSlot()  // parallel suites: not the app's single-session owner
        )

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let insets = UIEdgeInsets(top: 0, left: 68, bottom: 20, right: 68)
        let window = SafeAreaTestWindow(
            windowScene: scene,
            frame: CGRect(x: 0, y: 0, width: 912, height: 420),
            safeAreaInsets: insets
        )
        var closes = 0, stoppedBeforeDismissal: [Bool] = []
        let liveSource = SessionSource(
            id: "radial-live-audio",
            clipURL: nil,
            live: LiveRequest(endpoint: ConnectionEndpoint(host: Self.pinHost, port: ConnectionEndpoint.defaultPort), username: "tester",
                              password: SecretBytes("correct horse"), profile: binding)
        )
        let viewHost = SessionHostingController(rootView: SessionView(
            source: liveSource,
            controller: controller,
            onClose: { closes += 1; stoppedBeforeDismissal.append(controller.session == nil) }
        ))
        window.rootViewController = viewHost
        window.isHidden = false

        defer {
            window.isHidden = true
            window.rootViewController = nil
            controller.stop()
            hostServer.stop()
            defaults.remove()
            try? FileManager.default.removeItem(at: directory)
            try? HostKeyPinStore.forget(host: Self.pinHost)
        }

        // Lay out the hosting window so `DesktopSurface` attaches, reports geometry, and starts live auth
        // (allow >3s in case the simulator scene starts in portrait and `startLive` waits out its 3s landscape grace).
        try #require(await settle(window, timeout: .seconds(12)) { controller.phase == .awaitingRandomAccess })

        // Establish the first presented desktop.
        let session = try #require(controller.session)
        let layout = StripeLayout(rule: .codedStack, stripeCount: 4, canvasWidth: 2328, canvasHeight: 1200,
                                  pictureWidth: 2336, pictureHeight: 304, cropTop: 0, visibleHeight: 304)
        let mailbox = controller.mailbox
        try #require(await eventually(.seconds(3)) {
            mailbox.reset(generation: 11, layout: layout)
            await session.markPresented(DesktopPresentation(generation: 11, offerID: 1,
                                                            geometry: FakeControlPeer.geometry,
                                                            nanos: DispatchTime.now().uptimeNanoseconds))
            return await MainActor.run { controller.inputReady && controller.phase == .streaming }
        })
        let audio = try #require(controller.audio)
        try #require(await eventually(.seconds(3)) { audio.snapshot.running && audio.snapshot.accepting })
        try #require(await settleWindow(window) {
            findViews(RadialMenuContainerView.self, in: viewHost.view).count == 1
                && findViews(AudioMenuControl.self, in: viewHost.view).count == 1
                && controller.toolbar.stage == .established
                && controller.audioState == .negotiating
        })

        let container = try #require(findViews(RadialMenuContainerView.self, in: viewHost.view).first)
        let controls = container.controls
        let audioButton = try #require(container.audioButton)
        let keyboardButton = container.keyboardButton
        let closeButton = container.closeButton
        let dismissButton = container.dismissButton
        let clipboardButton = try #require(container.commandButtons[.clipboard] as? SessionMenuControl)
        let filesButton = try #require(container.commandButtons[.files] as? SessionMenuControl)
        #expect(controls.dropLast().compactMap { $0.configuration?.title } == [
            "Display", "Pan", "Input", "Keyboard", "Close", "Audio", "Clipboard", "Files",
        ])
        #expect(controls.last === dismissButton && dismissButton.radialSymbolName == "xmark")
        #expect(audioButton.radialSymbolName == "music.note" && keyboardButton.radialSymbolName == "keyboard")
        #expect(closeButton.radialSymbolName == "rectangle.portrait.and.arrow.right")
        #expect(controls.allSatisfy { $0.configuration?.image != nil })
        #expect((container.accessibilityElements as? [NSObject]) == controls)
        for (slot, button) in controls.dropLast().enumerated() {
            let x = button.center.x - dismissButton.center.x
            let y = button.center.y - dismissButton.center.y
            let angle = (atan2(y, x) * 180 / .pi + 450).truncatingRemainder(dividingBy: 360)
            #expect(abs(angle - CGFloat(slot * 45)) < 0.01)
        }

        let clipboard = try #require(controller.clipboard)
        let files = try #require(controller.files)
        try #require(await settleWindow(window) { clipboard.isAuthorized && files.macAccepts == true })
        let clipboardItems = try #require(clipboardButton.menu?.children as? [UIAction])
        let filesItems = try #require(filesButton.menu?.children as? [UIAction])
        #expect(clipboardItems.map(\.title) == ["Send Clipboard to Mac…", "Get Mac Clipboard", "Share Clipboard"])
        #expect(filesItems.map(\.title) == ["Send Files to Mac Desktop…", "Transfers"])
        #expect((clipboardItems + filesItems).allSatisfy { !$0.attributes.contains(.disabled) })
        clipboardItems[0].performWithSender(nil, target: nil)
        #expect(controller.clipboardSendShown)
        controller.clipboardSendShown = false
        clipboardItems[2].performWithSender(nil, target: nil)
        #expect(clipboard.automaticSync)
        try #require(await settleWindow(window) { (clipboardButton.menu?.children.last as? UIAction)?.state == .on })
        let sync = try #require(clipboardButton.menu?.children.last as? UIAction)
        sync.performWithSender(nil, target: nil)
        #expect(!clipboard.automaticSync)
        clipboardItems[1].performWithSender(nil, target: nil)
        try #require(await eventually(.seconds(2)) { await peer.received.contains(ClipboardWire.request) })
        filesItems[0].performWithSender(nil, target: nil)
        #expect(controller.filePickerShown)
        controller.filePickerShown = false
        filesItems[1].performWithSender(nil, target: nil)
        #expect(controller.transfersShown)
        controller.transfersShown = false

        // All nine controls fit inside the window and leave the desktop gestures intact.
        let safeRect = window.bounds.inset(by: insets)
        let frames = controls.map { $0.convert($0.bounds, to: window) }
        for frame in frames {
            #expect(frame.width >= 44 && frame.height >= 44)
            #expect(safeRect.contains(frame))
        }
        for i in 0..<frames.count {
            for j in (i + 1)..<frames.count {
                let a = frames[i], b = frames[j]
                let distance = hypot(a.midX - b.midX, a.midY - b.midY)
                #expect(distance >= (a.width + b.width) / 2 + 2)
            }
        }
        let desktop = try #require(findViews(DesktopView.self, in: viewHost.view).first)
        let coordinator = try #require(container.gestureCoordinator)
        let audioCenterInWindow = audioButton.convert(CGPoint(x: audioButton.bounds.midX, y: audioButton.bounds.midY), to: window)
        #expect(window.hitTest(audioCenterInWindow, with: nil)?.isDescendant(of: audioButton) == true)
        let diagonalGapLocal = CGPoint(
            x: dismissButton.center.x,
            y: (container.displayButton.frame.maxY + dismissButton.frame.minY) / 2
        )
        #expect(window.hitTest(container.convert(diagonalGapLocal, to: window), with: nil) === container)
        let audioTouch = TouchSample(view: audioButton, pointInView: CGPoint(x: audioButton.bounds.midX, y: audioButton.bounds.midY))
        let desktopTouch = TouchSample(view: desktop, pointInView: desktop.convert(CGPoint(x: 120, y: 300), from: window))
        #expect(coordinator.gestureRecognizer(coordinator.radialTwoFingerDoubleTap, shouldReceive: audioTouch))
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: audioTouch))
        audioButton.sendActions(for: .touchDown)
        #expect(!coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: desktopTouch))
        audioButton.sendActions(for: .touchCancel)
        #expect(coordinator.gestureRecognizer(coordinator.outsideDismissTap, shouldReceive: desktopTouch))

        // 3. First-class Audio command keeps `music.note`, renders a compact non-color-only
        //    status badge inside its bounds, and supports Mute/Unmute, first-tap Resume Audio
        //    on route loss, and per-Mac preference persistence.
        try #require(await settleWindow(window) {
            audioButton.accessibilityValue == "Waiting for audio from the Mac"
        })
        #expect(!audioButton.statusBadgeView.isHidden)
        #expect(!audioButton.statusBadgeView.isUserInteractionEnabled)
        #expect(!audioButton.statusBadgeView.isAccessibilityElement)
        #expect(audioButton.bounds.contains(audioButton.statusBadgeView.frame))
        #expect(audioButton.radialSymbolName == "music.note")
        #expect(audioButton.statusBadge == .negotiating && audioButton.statusBadgeSymbolName == "ellipsis")
        let initialActions = try #require(audioButton.menu?.children as? [UIAction])
        #expect(audioButton.menu?.title == "Mac Audio: Waiting for audio from the Mac")
        #expect(initialActions.map(\.title) == ["Play Mac Audio", "Mute"])
        #expect(initialActions[0].state == .on && !initialActions[0].attributes.contains(.disabled))
        #expect(initialActions[1].state == .off && !initialActions[1].attributes.contains(.disabled))

        // Mute via the Audio radial command updates state, badge glyph, and restarts 5s dismissal.
        let beforeMuteTimer = try #require(timers.live.first { $0.delay == SessionToolbar.autoHideDelay })
        initialActions[1].performWithSender(nil, target: nil)
        let afterMuteTimers = timers.live.filter { $0.delay == SessionToolbar.autoHideDelay }
        #expect(beforeMuteTimer.cancelled && afterMuteTimers.count == 1)
        try #require(await eventually(.seconds(2)) { await controller.audioState == .muted })
        try #require(await settleWindow(window) { audioButton.accessibilityValue == "Muted" })
        #expect(audioButton.radialSymbolName == "music.note")
        #expect(audioButton.statusBadge == .muted && audioButton.statusBadgeSymbolName == "speaker.slash.fill")
        #expect(controller.audioMuted)
        // Unmute again.
        let mutedActions = try #require(audioButton.menu?.children as? [UIAction])
        mutedActions[1].performWithSender(nil, target: nil)
        try #require(await eventually(.seconds(2)) { await controller.audioState == .negotiating })
        #expect(!controller.audioMuted)

        // Trigger a route-loss interruption: attention badge appears, Resume Audio recovers on first tap.
        audio.enqueueSystemEvent(.routeLost)
        audio.sync()
        try #require(await eventually(.seconds(2)) { await controller.audioState == .interrupted(.routeLost) })
        try #require(await settleWindow(window) {
            audioButton.menu?.children.map(\.title).first == "Resume Audio"
        })
        #expect(audioButton.radialSymbolName == "music.note")
        #expect(audioButton.statusBadge == .attention && audioButton.statusBadgeSymbolName == "exclamationmark")
        let interruptedActions = try #require(audioButton.menu?.children as? [UIAction])
        #expect(interruptedActions.map(\.title) == ["Resume Audio", "Play Mac Audio", "Mute"])
        interruptedActions[0].performWithSender(nil, target: nil)
        try #require(await eventually(.seconds(2)) {
            let state = await controller.audioState
            return audio.snapshot.running && audio.snapshot.accepting && state == .negotiating
        })
        try #require(await settleWindow(window) {
            audioButton.menu?.children.map(\.title) == ["Play Mac Audio", "Mute"]
        })
        #expect(audioButton.statusBadge == .negotiating && audioButton.statusBadgeSymbolName == "ellipsis")

        // Disable Mac Audio via Play Mac Audio: shows inactive badge and persists only for this Mac's profile.
        let playingActions = try #require(audioButton.menu?.children as? [UIAction])
        playingActions[0].performWithSender(nil, target: nil)
        try #require(await eventually(.seconds(2)) { await controller.audioState == .disabled })
        #expect(store.profile(binding.profileID)?.preferences.audio == AudioPreference(enabled: false))
        #expect(store.profile(other.profileID)?.preferences.audio == AudioPreference(enabled: true))
        try #require(await settleWindow(window) { audioButton.accessibilityValue == "Off" })
        #expect(audioButton.radialSymbolName == "music.note")
        #expect(audioButton.statusBadge == .inactive && audioButton.statusBadgeSymbolName == "minus")
        // Re-enable before radial lifecycle checks.
        let disabledActions = try #require(audioButton.menu?.children as? [UIAction])
        disabledActions[0].performWithSender(nil, target: nil)
        try #require(await eventually(.seconds(2)) { audio.snapshot.running && audio.snapshot.accepting })
        // Feed real AAC-ELD frames to verify the live `.playing` -> `.active` ("waveform") badge too.
        for i in 0..<3 {
            let pkt = AudioPacket(sequence: UInt16(i + 1), timestamp: UInt32(i * 480), ssrc: 9,
                                  payload: Data(AudioFixture.accessUnits[i]),
                                  arrival: UInt64(i) * 10_000_000, mediaGeneration: 1)
            #expect(audio.accept(pkt))
            audio.sync()
        }
        try #require(await eventually(.seconds(2)) { await controller.audioState == .playing })
        try #require(await settleWindow(window) { audioButton.accessibilityValue == "Playing" })
        #expect(audioButton.radialSymbolName == "music.note")
        #expect(audioButton.statusBadge == .active && audioButton.statusBadgeSymbolName == "waveform")

        // 4. First-class Keyboard command opens software keyboard, immediately dismisses radial
        //    controls without dismissing the keyboard or disturbing audio/session lifetime, and toggles closed again.
        let lifetime = try #require(controller.lifetime)
        let originalAuth = try #require(lifetime.authorization)
        #expect(audioButton.radialSymbolName == "music.note")
        keyboardButton.sendActions(for: .touchDown)
        keyboardButton.sendActions(for: .touchUpInside)
        try #require(await settleWindow(window) {
            !controller.toolbar.isVisible
                && findViews(RadialMenuContainerView.self, in: viewHost.view).isEmpty
                && desktop.keyboardShown
        })
        #expect(controller.keyboardShown && desktop.keyboardShown && desktop.inputView == nil && desktop.inputAccessoryView != nil)
        #expect(lifetime.authorization == originalAuth && audio.snapshot.running && audio.snapshot.accepting)

        let tap = TapSample()
        tap.point = CGPoint(x: 300, y: 200)
        tap.send(to: desktop, "toolbarToggled:")
        try #require(await settleWindow(window) {
            controller.toolbar.isVisible
                && findViews(RadialMenuContainerView.self, in: viewHost.view).count == 1
                && findViews(AudioMenuControl.self, in: viewHost.view).count == 1
        })
        let reopenedKeyboard = try #require(findViews(SessionActionButton.self, in: viewHost.view).first { $0.configuration?.title == "Keyboard" })
        #expect(reopenedKeyboard.accessibilityValue == "Shown" && reopenedKeyboard.accessibilityTraits.contains(.selected))
        reopenedKeyboard.sendActions(for: .touchDown)
        reopenedKeyboard.sendActions(for: .touchUpInside)
        try #require(await settleWindow(window) {
            !controller.toolbar.isVisible
                && findViews(RadialMenuContainerView.self, in: viewHost.view).isEmpty
                && !desktop.keyboardShown
        })
        #expect(!controller.keyboardShown && !desktop.keyboardShown)
        #expect(lifetime.authorization == originalAuth && audio.snapshot.running && audio.snapshot.accepting)

        // 5. Radial visibility cycles (re-open, outside dismiss, 5s auto-hide)
        //    never revoke SessionLifetime or stop AudioPipeline.
        tap.send(to: desktop, "toolbarToggled:")
        try #require(await settleWindow(window) {
            controller.toolbar.isVisible && findViews(RadialMenuContainerView.self, in: viewHost.view).count == 1
        })
        let reopenedContainer = try #require(findViews(RadialMenuContainerView.self, in: viewHost.view).first)
        let reopenedCoordinator = try #require(reopenedContainer.gestureCoordinator)
        fireTapRecognizer(reopenedCoordinator.outsideDismissTap, on: reopenedCoordinator, selector: "handleOutsideDismissTap:", at: CGPoint(x: 120, y: 300))
        try #require(await settleWindow(window) { !controller.toolbar.isVisible && findViews(RadialMenuContainerView.self, in: viewHost.view).isEmpty })
        #expect(lifetime.authorization == originalAuth && audio.snapshot.running && audio.snapshot.accepting)

        tap.send(to: desktop, "toolbarToggled:")
        try #require(await settleWindow(window) {
            controller.toolbar.isVisible && findViews(RadialMenuContainerView.self, in: viewHost.view).count == 1
        })
        let autoHide = try #require(timers.live.first { $0.delay == SessionToolbar.autoHideDelay })
        timers.fire(autoHide)
        try #require(await settleWindow(window) { !controller.toolbar.isVisible && findViews(RadialMenuContainerView.self, in: viewHost.view).isEmpty })
        #expect(lifetime.authorization == originalAuth && audio.snapshot.running && audio.snapshot.accepting)

        // 6. Revoked clipboard and file access disable their send items in place.
        tap.send(to: desktop, "toolbarToggled:")
        try #require(await settleWindow(window) { findViews(SessionActionButton.self, in: viewHost.view).count == 3 })
        #expect(closes == 0)
        let finalContainer = try #require(findViews(RadialMenuContainerView.self, in: viewHost.view).first)
        let slots = finalContainer.commandButtons.mapValues(\.frame)
        clipboard.revoke(.background)
        files.revoke(.background)
        let finalClipboard = try #require(finalContainer.commandButtons[.clipboard] as? SessionMenuControl)
        let finalFiles = try #require(finalContainer.commandButtons[.files] as? SessionMenuControl)
        try #require(await settleWindow(window) {
            (finalClipboard.menu?.children.first as? UIAction)?.attributes.contains(.disabled) == true
                && (finalFiles.menu?.children.first as? UIAction)?.attributes.contains(.disabled) == true
        })
        #expect((finalClipboard.menu?.children[1] as? UIAction)?.attributes.contains(.disabled) == true)
        #expect((finalClipboard.menu?.children[2] as? UIAction)?.attributes.contains(.disabled) == false)
        #expect((finalFiles.menu?.children[1] as? UIAction)?.attributes.contains(.disabled) == false)
        #expect(finalContainer.commandButtons.mapValues(\.frame) == slots)

        // 7. Radial Close, last because it ends the session: the session stops
        //    before the dismissal is requested (distinct from central X dismiss).
        let reopenedClose = try #require(findViews(SessionActionButton.self, in: viewHost.view).first { $0.configuration?.title == "Close" })
        reopenedClose.sendActions(for: .touchDown)
        reopenedClose.sendActions(for: .touchUpInside)
        #expect(closes == 1 && stoppedBeforeDismissal == [true])

        await store.flush()
        await session.disconnect()
        await channel.close()
    }
}

/// Close from the session's own controls: the session stops, and its
/// connection attempt is revoked, before the dismissal is requested. A late,
/// valid sign-in result then neither saves the Mac's identity nor continues
/// the session; a sign-in accepted before the Close keeps what it saved.
@Suite("Close during and after sign-in", .serialized)
@MainActor
struct SessionCloseTests {
    /// What the dismissal request found when it was made.
    private struct Dismissal: Equatable {
        /// The controller had stopped: it let go of its session (only its stop
        /// does) and holds no live claim.
        let stopped: Bool
        /// The session's connection attempt was already revoked.
        let revoked: Bool
    }

    @MainActor private final class Rig {
        let window: SafeAreaTestWindow, controller: SessionController, viewHost: SessionHostingController
        let mac: FakeHost, slot: LiveSessionSlot, evidence: EvidenceLog
        let proof: SendGate, sends: Recorder<Int>, trustID: String, defaults: TestDefaults
        /// The session the dismissal checks (the controller lets go of it when it stops).
        var session: HPSSSession?
        var dismissals: [Dismissal] = []

        init(window: SafeAreaTestWindow, controller: SessionController, viewHost: SessionHostingController, mac: FakeHost,
             slot: LiveSessionSlot, evidence: EvidenceLog, proof: SendGate, sends: Recorder<Int>, trustID: String, defaults: TestDefaults) {
            self.window = window; self.controller = controller; self.viewHost = viewHost; self.mac = mac; self.slot = slot
            self.evidence = evidence; self.proof = proof; self.sends = sends; self.trustID = trustID; self.defaults = defaults
        }

        var radialClose: SessionActionButton? { findViews(RadialMenuContainerView.self, in: viewHost.view).first?.closeButton }

        func dispose() {
            proof.open()
            window.isHidden = true
            window.rootViewController = nil
            controller.stop()
            mac.stop()
            defaults.remove()
            try? HostKeyPinStore.forget(host: trustID)
        }
    }

    /// The session view of a live request, hosted in a window as the app
    /// presents it; the control channel is injected so that the SRP proof
    /// (the fourth control send) can be held, and the configured endpoint
    /// names a test-only identity.
    private func present(_ behavior: FakeHost.Behavior = .valid, holdProof: Bool, savedIdentity: Bool = false) async throws -> Rig {
        let mac = try FakeHost(behavior: behavior)
        let peer = FakeControlPeer()
        mac.afterAuthentication = { channel, key in await peer.serve(channel, wrapKey: key) }
        let port = try await mac.start()
        let trustID = "close-test-\(UUID().uuidString).invalid"
        if savedIdentity { try HostKeyPinStore.pin(host: trustID, fingerprint: mac.fingerprint) }
        let channel = ControlChannel(host: "127.0.0.1", port: port)
        let proof = SendGate(), sends = Recorder<Int>()
        if holdProof { proof.close() }
        await channel.gateSends {
            sends.add(1)
            if sends.all.count == 4 { await proof.pass() }
        }
        let defaults = TestDefaults(), slot = LiveSessionSlot(), evidence = EvidenceLog(), audioSession = FakeAudioSession()
        let controller = SessionController(
            channel: channel, evidence: evidence, toolbar: makeRadialToolbar(ManualSchedule(), defaults: defaults.defaults),
            makeAudio: { AudioPipeline(enabled: $0, session: audioSession, output: .offline) },
            pasteboard: FakePasteboard(), slot: slot)  // parallel suites: not the app's single-session owner
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = SafeAreaTestWindow(windowScene: scene, frame: CGRect(x: 0, y: 0, width: 912, height: 420), safeAreaInsets: .zero)
        var rig: Rig?
        let source = SessionSource(id: "close-\(UUID().uuidString)", clipURL: nil,
                                   live: LiveRequest(endpoint: ConnectionEndpoint(host: trustID, port: ConnectionEndpoint.defaultPort),
                                                     username: "tester", password: SecretBytes("correct horse")))
        let viewHost = SessionHostingController(rootView: SessionView(source: source, controller: controller, onClose: {
            guard let rig else { return }
            rig.dismissals.append(Dismissal(stopped: !rig.slot.isLive && rig.controller.session == nil,
                                            revoked: rig.session?.trustGate.isRevoked == true))
        }))
        let made = Rig(window: window, controller: controller, viewHost: viewHost, mac: mac, slot: slot, evidence: evidence,
                       proof: proof, sends: sends, trustID: trustID, defaults: defaults)
        rig = made
        window.rootViewController = viewHost
        window.isHidden = false
        return made
    }

    /// The window is laid out so the session surface attaches and the live
    /// request starts (allowing for the landscape grace at start).
    private func settle(_ window: UIWindow, timeout: Duration = .seconds(12), until condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        repeat {
            window.layoutIfNeeded()
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        return condition()
    }

    /// Waits for `condition` without giving up the main actor (bounded): work
    /// queued for it, such as the disconnect the controller starts when it
    /// stops, cannot run meanwhile. The order this enforces does not depend on
    /// how long anything takes.
    private static func holdingMainActor(_ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return false }
            usleep(1_000)
        }
        return true
    }

    private static func tap(_ button: UIControl) {
        button.sendActions(for: .touchDown)
        button.sendActions(for: .touchUpInside)
    }

    /// Close while the SRP proof is still unanswered, first use and saved
    /// identity alike. The Mac then accepts the sign-in (valid proof, M2), but
    /// only after the Close: nothing is saved, the saved identity is kept, and
    /// ClientInit is never sent.
    @Test(arguments: [false, true])
    func closeDuringSignInLetsALateValidResultChangeNothing(_ savedIdentity: Bool) async throws {
        let rig = try await present(holdProof: true, savedIdentity: savedIdentity)
        defer { rig.dispose() }
        try #require(await settle(rig.window) { rig.proof.waiting == 1 && rig.radialClose != nil })
        let session = try #require(rig.controller.session)
        rig.session = session
        Self.tap(try #require(rig.radialClose))
        #expect(rig.dismissals == [Dismissal(stopped: true, revoked: true)])
        // The proof goes out and the Mac answers it. The main actor is kept
        // until the session has decided on that late result, so the
        // controller's disconnect cannot reach the session first.
        rig.proof.open()
        #expect(Self.holdingMainActor { rig.evidence.value("auth.outcome") != nil })
        #expect(rig.mac.proofs.all == [true] && rig.evidence.value("auth.m2Verified") == "true")
        #expect(rig.evidence.value("auth.outcome") == (savedIdentity
            ? "M2 verified; discarded: session closed during authentication" : "M2 verified; identity not saved"))
        await session.awaitTeardown()
        #expect(try HostKeyPinStore.pinned(host: rig.trustID) == (savedIdentity ? rig.mac.fingerprint : nil))
        #expect(rig.sends.all.count == 4)                                         // no ClientInit
        #expect(rig.evidence.value("session.phase.encryptedControl") == nil)
        #expect(rig.controller.issue == nil)
    }

    /// A sign-in accepted before the Close keeps the identity it saved. Close
    /// again, and the view's disappearance, change nothing more.
    @Test func closeAfterSignInKeepsTheSavedIdentityAndRepeatsHarmlessly() async throws {
        let rig = try await present(holdProof: false)
        defer { rig.dispose() }
        try #require(await settle(rig.window) { rig.controller.phase == .awaitingRandomAccess && rig.radialClose != nil })
        #expect(try HostKeyPinStore.pinned(host: rig.trustID) == rig.mac.fingerprint)
        let session = try #require(rig.controller.session)
        rig.session = session
        let close = try #require(rig.radialClose)
        Self.tap(close)
        Self.tap(close)
        #expect(rig.dismissals == [Dismissal(stopped: true, revoked: true), Dismissal(stopped: true, revoked: true)])
        await session.awaitTeardown()
        try #require(await settle(rig.window, timeout: .seconds(3)) { !rig.slot.isLive && !rig.slot.isTearingDown })
        rig.window.isHidden = true
        rig.window.rootViewController = nil                                      // disappearance: the fallback stop
        #expect(try HostKeyPinStore.pinned(host: rig.trustID) == rig.mac.fingerprint)
        #expect(rig.controller.issue == nil && rig.mac.proofs.all == [true] && !rig.slot.isLive)
    }

    /// The panel shown after a session ended closes through the same stop,
    /// before its dismissal. Its SwiftUI button has no accessibility element
    /// in process (none exists without an assistive technology running), so
    /// its action, the view's `close`, is invoked as the button invokes it.
    @Test func theEndedSessionPanelClosesThroughTheSameStop() async throws {
        let rig = try await present(.wrongPassword, holdProof: false)
        defer { rig.dispose() }
        try #require(await settle(rig.window) { rig.controller.phase == .failed && rig.controller.terminalTitle != nil })
        let session = try #require(rig.controller.session)                       // kept until the person closes
        rig.session = session
        rig.viewHost.rootView.close()
        #expect(rig.dismissals == [Dismissal(stopped: true, revoked: true)])
        rig.viewHost.rootView.close()                                             // again: one stop, one more dismissal request
        #expect(rig.dismissals.count == 2 && rig.controller.session == nil)
        #expect(try HostKeyPinStore.pinned(host: rig.trustID) == nil)
    }
}
