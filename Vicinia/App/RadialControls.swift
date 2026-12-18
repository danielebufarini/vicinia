// Vicinia — compact Liquid Glass radial session controls, layout and
// gesture coordination with `DesktopView`.
// SPDX-License-Identifier: MIT

import SwiftUI
import UIKit

/// Fixed clockwise command slots with adaptive size and safe-area clamping.
struct RadialMenuLayout: Equatable, Sendable {
    enum Command: Int, CaseIterable, Sendable {
        case display, pan, input, keyboard, close, audio, clipboard, files
    }

    static let preferredDiameter: CGFloat = 240
    static let preferredItemDiameter: CGFloat = 56
    static let accessibilityDiameter: CGFloat = 264
    static let accessibilityItemDiameter: CGFloat = 62
    static let minimumCompactDiameter: CGFloat = 160
    static let minimumTargetSize: CGFloat = 44
    static let edgeMargin: CGFloat = 12
    static let minimumHubClearance: CGFloat = 4
    static let preferredAdjacentClearance: CGFloat = 8

    let safeRect: CGRect
    let diameter: CGFloat
    let hubDiameter: CGFloat
    let itemDiameter: CGFloat
    let orbitRadius: CGFloat
    private let placementRect: CGRect
    /// Clamped center of the radial menu in window coordinates.
    let center: CGPoint

    var radius: CGFloat { diameter / 2 }

    var menuFrame: CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: diameter, height: diameter)
    }

    var hubFrame: CGRect {
        CGRect(x: center.x - hubDiameter / 2, y: center.y - hubDiameter / 2,
               width: hubDiameter, height: hubDiameter)
    }

    init(containerSize: CGSize, safeAreaInsets: EdgeInsets, anchor: CGPoint?,
         isAccessibilityTextSize: Bool = false) {
        let minX = safeAreaInsets.leading
        let maxX = max(minX, containerSize.width - safeAreaInsets.trailing)
        let minY = safeAreaInsets.top
        let maxY = max(minY, containerSize.height - safeAreaInsets.bottom)
        let safeRect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        self.init(safeRect: safeRect, anchor: anchor, isAccessibilityTextSize: isAccessibilityTextSize)
    }

    init(safeRect: CGRect, anchor: CGPoint?, isAccessibilityTextSize: Bool = false) {
        self.safeRect = safeRect
        let desired = isAccessibilityTextSize ? Self.accessibilityDiameter : Self.preferredDiameter
        let desiredItem = isAccessibilityTextSize ? Self.accessibilityItemDiameter : Self.preferredItemDiameter
        let compact = Self.minimumCompactDiameter
        let insetX = min(Self.edgeMargin, max(0, (safeRect.width - compact) / 2))
        let insetY = min(Self.edgeMargin, max(0, (safeRect.height - compact) / 2))
        let insetRect = safeRect.insetBy(dx: insetX, dy: insetY)
        let available = min(insetRect.width, insetRect.height)
        let resolvedDiameter = min(desired, available)
        // For windows below the compact size, scale the ring and hit regions
        // together to preserve clearance and stay inside the safe area.
        let sizingDiameter = max(compact, resolvedDiameter)
        let scale = resolvedDiameter / sizingDiameter
        let radius = resolvedDiameter / 2
        let sizingRadius = sizingDiameter / 2
        let targetSize = Self.minimumTargetSize
        let halfStep = sin(.pi / CGFloat(Command.allCases.count))
        let compactOrbit = targetSize / (2 * halfStep)
        let ringPadding = min(8, (sizingDiameter * 0.04).rounded(), sizingRadius - compactOrbit - targetSize / 2)
        let usableRadius = sizingRadius - ringPadding
        let hub = max(targetSize, (sizingDiameter * 0.22).rounded())
        let maxItemForHub = usableRadius - hub / 2 - Self.minimumHubClearance
        let maxItemForNeighbors = (2 * halfStep * usableRadius - Self.preferredAdjacentClearance) / (1 + halfStep)
        let itemLimit = min(desiredItem, (sizingDiameter * 0.25).rounded())
        let item = max(targetSize, min(itemLimit, min(maxItemForHub, maxItemForNeighbors).rounded(.down)))

        let placementRect = insetRect.insetBy(dx: radius, dy: radius)
        let target = anchor ?? CGPoint(x: placementRect.maxX, y: placementRect.minY)

        self.diameter = resolvedDiameter
        self.hubDiameter = hub * scale
        self.itemDiameter = item * scale
        self.orbitRadius = (usableRadius - item / 2) * scale
        self.placementRect = placementRect
        self.center = Self.clamp(target, in: placementRect)
    }

    func clampedCenter(_ point: CGPoint) -> CGPoint {
        Self.clamp(point, in: placementRect)
    }

    private static func clamp(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: min(rect.maxX, max(rect.minX, point.x)), y: min(rect.maxY, max(rect.minY, point.y)))
    }

    /// Hit admission in coordinates relative to the center of the radial menu.
    func containsDragSurface(_ point: CGPoint) -> Bool {
        let distance = hypot(point.x, point.y)
        guard distance > hubDiameter / 2, distance <= orbitRadius else { return false }
        return Command.allCases.allSatisfy { command in
            let slot = offset(for: command)
            return hypot(point.x - slot.width, point.y - slot.height) > itemDiameter / 2
        }
    }

    /// Polar angle in screen coordinates (0 = right, -π/2 = top, +π/2 = bottom).
    func angle(for command: Command) -> CGFloat {
        CGFloat(command.rawValue) * .pi / 4 - .pi / 2
    }

    func offset(for command: Command) -> CGSize {
        let theta = angle(for: command)
        return CGSize(width: cos(theta) * orbitRadius, height: sin(theta) * orbitRadius)
    }

    func center(for command: Command) -> CGPoint {
        let delta = offset(for: command)
        return CGPoint(x: center.x + delta.width, y: center.y + delta.height)
    }

    func frame(for command: Command) -> CGRect {
        let point = center(for: command)
        return CGRect(x: point.x - itemDiameter / 2, y: point.y - itemDiameter / 2,
                      width: itemDiameter, height: itemDiameter)
    }
}

@MainActor
private enum RadialHaptics {
    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light, intensity: CGFloat = 0.7) {
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred(intensity: intensity)
    }
}

enum RadialControlStyle: Equatable {
    case command
    case activeCommand
    case destructiveCommand
    case dismissHub
}

/// A native Liquid Glass session control. Every radial item is a UIKit glass
/// button because `UIControl` reports the whole press (touch, mouse or
/// trackpad: touch-down to touch-up or cancel), while SwiftUI's glass button
/// styles report neither presses nor, for `Menu`, its opening; automatic
/// dismissal must wait for both, without adding any gesture recognizer.
class SessionToolbarControl: UIButton {
    private(set) weak var toolbar: SessionToolbar?
    /// Circular hit testing prevents corner overlap inside the compact radial
    /// layout while keeping standalone button frames rectangular by default.
    var usesCircularHitRegion = false
    /// Supplied by the owning radial container so a two-finger gesture cannot
    /// inadvertently activate a single-finger command.
    var radialMultiTouchInProgress: (() -> Bool)?
    /// SF Symbol name applied by `configureRadialAppearance`.
    private(set) var radialSymbolName: String?
    private(set) var sawMultiTouch = false
    private var isPressing = false {
        didSet { if oldValue != isPressing { toolbar?.setControlPressed(isPressing, control: ObjectIdentifier(self)) } }
    }

    init(toolbar: SessionToolbar?) {
        self.toolbar = toolbar
        super.init(frame: .zero)
        var configuration = UIButton.Configuration.glass()
        configuration.cornerStyle = .capsule
        self.configuration = configuration
        isMultipleTouchEnabled = true
        isPointerInteractionEnabled = true
        showsLargeContentViewer = true
        addInteraction(UILargeContentViewerInteraction())
        addAction(UIAction { [weak self] _ in self?.isPressing = true }, for: .touchDown)
        addAction(UIAction { [weak self] _ in self?.isPressing = false }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configureRadialAppearance(title: String?, symbolName: String, style: RadialControlStyle) {
        var config: UIButton.Configuration
        let symbolPointSize: CGFloat
        let symbolWeight: UIImage.SymbolWeight
        switch style {
        case .command:
            config = .glass()
            config.baseForegroundColor = .label
            symbolPointSize = 16
            symbolWeight = .semibold
        case .activeCommand:
            config = .prominentGlass()
            config.baseBackgroundColor = .systemBlue
            config.baseForegroundColor = .white
            symbolPointSize = 16
            symbolWeight = .semibold
        case .destructiveCommand:
            config = .prominentGlass()
            config.baseBackgroundColor = .systemRed
            config.baseForegroundColor = .white
            symbolPointSize = 16
            symbolWeight = .semibold
        case .dismissHub:
            config = .clearGlass()
            config.baseForegroundColor = .label
            symbolPointSize = 15
            symbolWeight = .bold
        }
        config.cornerStyle = .capsule
        config.image = UIImage(
            systemName: symbolName,
            withConfiguration: UIImage.SymbolConfiguration(pointSize: symbolPointSize, weight: symbolWeight)
        )
        config.imagePlacement = .top
        config.imagePadding = title == nil ? 0 : 2
        config.title = title
        config.titleAlignment = .center
        config.titleLineBreakMode = .byTruncatingTail
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2)
        if title != nil {
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                let base = UIFont.systemFont(ofSize: 10, weight: .semibold)
                outgoing.font = UIFontMetrics(forTextStyle: .caption2).scaledFont(for: base, maximumPointSize: 11.5)
                return outgoing
            }
        }
        configuration = config
        radialSymbolName = symbolName
        largeContentTitle = title
        largeContentImage = UIImage(systemName: symbolName)
    }

    override func updateConfiguration() {
        super.updateConfiguration()
        titleLabel?.adjustsFontSizeToFitWidth = true
        titleLabel?.minimumScaleFactor = 0.72
        titleLabel?.numberOfLines = 1
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            sawMultiTouch = false
            isPressing = false // a removed control never keeps a press
        }
    }

    /// Allow the ancestor two-finger double-tap toggle recognizer to begin even
    /// when fingers touch down over a radial button, while preserving UIKit's
    /// default single-tap button protection.
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer.view !== self,
           let tap = gestureRecognizer as? UITapGestureRecognizer,
           tap.numberOfTouchesRequired == 2,
           tap.numberOfTapsRequired == 2 {
            return true
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    private static func isMultiTouchDirectEvent(_ event: UIEvent?) -> Bool {
        guard let allTouches = event?.allTouches else { return false }
        var directCount = 0
        for touch in allTouches where touch.type == .direct {
            directCount += 1
            if directCount > 1 { return true }
        }
        return false
    }

    func cancelActiveInteraction() {
        sawMultiTouch = false
        isPressing = false
        cancelTracking(with: nil)
    }

    func handleMultiTouchDetected(with event: UIEvent?) {
        sawMultiTouch = true
        isPressing = false
        cancelTracking(with: event)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if Self.isMultiTouchDirectEvent(event) || radialMultiTouchInProgress?() == true {
            handleMultiTouchDetected(with: event)
            super.touchesCancelled(touches, with: event)
            return
        }
        sawMultiTouch = false
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if sawMultiTouch || Self.isMultiTouchDirectEvent(event) || radialMultiTouchInProgress?() == true {
            handleMultiTouchDetected(with: event)
            super.touchesCancelled(touches, with: event)
            return
        }
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if sawMultiTouch || Self.isMultiTouchDirectEvent(event) || radialMultiTouchInProgress?() == true {
            handleMultiTouchDetected(with: event)
            sawMultiTouch = false
            super.touchesCancelled(touches, with: event)
            return
        }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        sawMultiTouch = false
        isPressing = false
        super.touchesCancelled(touches, with: event)
    }

    /// Hidden controls (also while their removal animates): touches and clicks
    /// pass through to the desktop.
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard toolbar?.isVisible != false, super.point(inside: point, with: event) else { return false }
        guard usesCircularHitRegion, bounds.width > 0, bounds.height > 0 else { return true }
        let rx = bounds.width / 2, ry = bounds.height / 2
        let dx = (point.x - bounds.midX) / rx
        let dy = (point.y - bounds.midY) / ry
        return dx * dx + dy * dy <= 1
    }
}

/// A first-level action that runs without opening a menu.
final class SessionActionButton: SessionToolbarControl {
    var action: () -> Void = {}

    override init(toolbar: SessionToolbar?) {
        super.init(toolbar: toolbar)
        addAction(UIAction { [weak self] _ in
            guard let self, !self.sawMultiTouch, self.radialMultiTouchInProgress?() != true else { return }
            RadialHaptics.impact(.light, intensity: 0.7)
            self.toolbar?.controlUsed()
            self.action()
        }, for: .primaryActionTriggered)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// Central hub of the radial menu: dismisses the controls locally without
/// forwarding any touch or click to the remote Mac.
final class SessionDismissButton: SessionToolbarControl {
    var onDismiss: () -> Void = {}

    override init(toolbar: SessionToolbar?) {
        super.init(toolbar: toolbar)
        configureRadialAppearance(title: nil, symbolName: "xmark", style: .dismissHub)
        accessibilityLabel = String(localized: "Dismiss session controls")
        accessibilityHint = String(localized: "Hides the session controls without affecting the remote Mac.")
        accessibilityIdentifier = "radial.dismiss"
        largeContentTitle = String(localized: "Dismiss")
        addAction(UIAction { [weak self] _ in
            guard let self, !self.sawMultiTouch, self.radialMultiTouchInProgress?() != true else { return }
            RadialHaptics.impact(.light, intensity: 0.6)
            self.onDismiss()
        }, for: .primaryActionTriggered)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
}

/// A first-level command with a native menu. UIKit reports presentation and
/// dismissal so the toolbar timeout stays suspended during menu interaction.
final class SessionMenuControl: SessionToolbarControl {
    enum Kind: String, Sendable {
        case display, input, clipboard, files
    }

    private let kind: Kind
    private weak var controller: SessionController?
    private enum MenuState: Equatable {
        case display(DisplayProfile, limited: Bool)
        case input(trackpad: Bool)
        case clipboard(ready: Bool, automatic: Bool)
        case files(ready: Bool)
    }
    private var shown: MenuState?

    init(controller: SessionController, kind: Kind) {
        self.controller = controller
        self.kind = kind
        super.init(toolbar: controller.toolbar)
        showsMenuAsPrimaryAction = true
        let title: String
        let symbol: String
        switch kind {
        case .display:
            title = String(localized: "Display")
            symbol = "display"
            accessibilityHint = String(localized: "Opens resolution and Fit options.")
        case .input:
            title = String(localized: "Input")
            symbol = "cursorarrow"
            accessibilityHint = String(localized: "Opens Trackpad and Direct input modes.")
        case .clipboard:
            title = String(localized: "Clipboard")
            symbol = "doc.on.clipboard"
        case .files:
            title = String(localized: "Files")
            symbol = "doc.on.doc"
        }
        accessibilityLabel = title
        accessibilityIdentifier = "radial.\(kind.rawValue)"
        configureRadialAppearance(title: title, symbolName: symbol, style: .command)
        refresh()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Unrelated controller updates never replace a menu that may be open.
    func refresh() {
        guard let controller else { return }
        let state: MenuState = switch kind {
        case .display: .display(controller.profile, limited: controller.displayLimited)
        case .input: .input(trackpad: controller.trackpad)
        case .clipboard: .clipboard(ready: controller.clipboard?.isAuthorized == true,
                                    automatic: controller.clipboard?.automaticSync == true)
        case .files: .files(ready: controller.files?.isAuthorized == true && controller.files?.macAccepts != false)
        }
        guard shown != state else { return }
        shown = state

        let children: [UIAction]
        switch state {
        case .display(let selected, let limited):
            accessibilityValue = selected.rawValue
            children = DisplayProfile.allCases.map { profile in
                menuAction(profile.rawValue, state: selected == profile ? .on : .off) { $0.setProfile(profile) }
            } + [menuAction(String(localized: "Fit"), symbol: "arrow.up.left.and.arrow.down.right") { $0.fit() }]
                + (limited ? [Self.displayLimitNote] : [])
        case .input(let trackpad):
            let trackpadTitle = String(localized: "Trackpad")
            let directTitle = String(localized: "Direct")
            accessibilityValue = trackpad ? trackpadTitle : directTitle
            // Reselecting a mode also returns one-finger input to the Mac.
            children = [
                menuAction(trackpadTitle, state: trackpad ? .on : .off) {
                    $0.panEnabled = false
                    $0.trackpad = true
                },
                menuAction(directTitle, state: trackpad ? .off : .on) {
                    $0.panEnabled = false
                    $0.trackpad = false
                },
            ]
        case .clipboard(let ready, let automatic):
            children = [
                menuAction(String(localized: "Send Clipboard to Mac…"), enabled: ready) { $0.presentClipboardSend() },
                menuAction(String(localized: "Get Mac Clipboard"), enabled: ready) { $0.receiveClipboard() },
                menuAction(String(localized: "Share Clipboard"), state: automatic ? .on : .off) {
                    $0.setClipboardAutomaticSync(!automatic)
                },
            ]
        case .files(let ready):
            children = [
                menuAction(String(localized: "Send Files to Mac Desktop…"), enabled: ready) { $0.presentFilePicker() },
                menuAction(String(localized: "Transfers")) { $0.presentTransfers() },
            ]
        }
        menu = UIMenu(options: kind == .input ? .singleSelection : [], children: children)
    }

    /// Told in the Display menu while it holds: this view needs more pixels
    /// than the Mac's display can have (3840 × 2160), so the desktop is not
    /// shown pixel for pixel.
    private static var displayLimitNote: UIAction {
        UIAction(title: String(localized: "Scaled to Fit"),
                 subtitle: String(localized: "The Mac's display is limited to 3840 × 2160 pixels."),
                 attributes: .disabled) { _ in }
    }

    private func menuAction(_ title: String, symbol: String? = nil, enabled: Bool = true,
                            state: UIMenuElement.State = .off,
                            perform: @escaping @MainActor (SessionController) -> Void) -> UIAction {
        UIAction(title: title, image: symbol.flatMap { UIImage(systemName: $0) },
                 attributes: enabled ? [] : .disabled, state: state) { [weak controller] _ in
            guard let controller else { return }
            controller.toolbar.controlUsed()
            perform(controller)
        }
    }

    override func cancelActiveInteraction() {
        super.cancelActiveInteraction()
        contextMenuInteraction?.dismissMenu()
    }

    override func handleMultiTouchDetected(with event: UIEvent?) {
        super.handleMultiTouchDetected(with: event)
        contextMenuInteraction?.dismissMenu()
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                         configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard !sawMultiTouch, radialMultiTouchInProgress?() != true else { return nil }
        return super.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration,
                                         animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
        controller?.toolbar.setMenuOpen(true)
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration,
                                         animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        controller?.toolbar.setMenuOpen(false)
    }

    /// The radial menu appeared: VoiceOver moves to its primary control.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if kind == .display, window != nil, UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .layoutChanged, argument: self)
        }
    }
}

/// Coordinates local radial dismissal gestures on the lowest common UIKit
/// ancestor of `DesktopView` and `RadialMenuContainerView`, without blocking
/// remote drag, pan, pinch, scroll, or hover gestures on `DesktopView`.
@MainActor
final class SessionRadialGestureCoordinator: NSObject, UIGestureRecognizerDelegate {
    private(set) weak var toolbar: SessionToolbar?
    private(set) weak var desktopView: DesktopView?
    private(set) weak var radialContainer: RadialMenuContainerView?
    private(set) weak var hostView: UIView?

    /// Single tap outside the radial menu: consumes the tap locally and
    /// prevents `DesktopView`'s remote single-tap / hardware click while
    /// leaving drags, pinches, pans, scrolls, and long-presses unblocked.
    let outsideDismissTap: UITapGestureRecognizer
    /// Two-finger double tap on the common ancestor: toggles the visible
    /// radial controls reliably whether fingers land on `DesktopView`, over
    /// radial buttons, or straddling the radial boundary.
    let radialTwoFingerDoubleTap: UITapGestureRecognizer

    var isTrackingMultiTouch: Bool {
        radialTwoFingerDoubleTap.numberOfTouches >= 2
    }

    init(toolbar: SessionToolbar, desktopView: DesktopView?, radialContainer: RadialMenuContainerView) {
        self.toolbar = toolbar
        self.desktopView = desktopView
        self.radialContainer = radialContainer
        outsideDismissTap = UITapGestureRecognizer()
        radialTwoFingerDoubleTap = UITapGestureRecognizer()
        super.init()

        outsideDismissTap.addTarget(self, action: #selector(handleOutsideDismissTap(_:)))
        outsideDismissTap.numberOfTouchesRequired = 1
        outsideDismissTap.numberOfTapsRequired = 1
        outsideDismissTap.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue),
            NSNumber(value: UITouch.TouchType.indirectPointer.rawValue),
        ]
        // Delay `DesktopView.touchesBegan` (hardware mouse / Pencil) until
        // single-tap vs drag resolves; UIKit still delivers touches immediately
        // to `DesktopView`'s pan, pinch, long-press, and scroll recognizers.
        outsideDismissTap.delaysTouchesBegan = true
        outsideDismissTap.cancelsTouchesInView = true
        outsideDismissTap.delegate = self

        radialTwoFingerDoubleTap.addTarget(self, action: #selector(handleTwoFingerDoubleTap(_:)))
        radialTwoFingerDoubleTap.numberOfTouchesRequired = 2
        radialTwoFingerDoubleTap.numberOfTapsRequired = 2
        radialTwoFingerDoubleTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        radialTwoFingerDoubleTap.delaysTouchesEnded = true
        radialTwoFingerDoubleTap.cancelsTouchesInView = true
        radialTwoFingerDoubleTap.delegate = self
    }

    func attach(to host: UIView, desktopView: DesktopView?) {
        self.desktopView = desktopView
        if hostView === host,
           outsideDismissTap.view === host,
           radialTwoFingerDoubleTap.view === host {
            return
        }
        detach()
        hostView = host
        host.addGestureRecognizer(outsideDismissTap)
        host.addGestureRecognizer(radialTwoFingerDoubleTap)
    }

    func detach() {
        outsideDismissTap.view?.removeGestureRecognizer(outsideDismissTap)
        radialTwoFingerDoubleTap.view?.removeGestureRecognizer(radialTwoFingerDoubleTap)
        hostView = nil
    }

    static func lowestCommonSuperview(_ a: UIView, _ b: UIView?) -> UIView {
        guard let b else { return a }
        var ancestors: Set<ObjectIdentifier> = []
        var cursor: UIView? = a
        while let view = cursor {
            ancestors.insert(ObjectIdentifier(view))
            cursor = view.superview
        }
        cursor = b
        while let view = cursor {
            if ancestors.contains(ObjectIdentifier(view)) {
                return view
            }
            cursor = view.superview
        }
        return a
    }

    @objc private func handleOutsideDismissTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended,
              let toolbar, toolbar.canDismiss, !toolbar.isMenuOpen, !toolbar.isControlPressed else { return }
        if let radialContainer, radialContainer.containsInCircle(recognizer.location(in: radialContainer)) {
            return
        }
        RadialHaptics.impact(.light, intensity: 0.6)
        toolbar.dismiss()
    }

    @objc private func handleTwoFingerDoubleTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, let toolbar, toolbar.canDismiss else { return }
        radialContainer?.cancelActiveInteractions()
        RadialHaptics.impact(.light, intensity: 0.6)
        toolbar.toggle(at: nil)
    }

    // MARK: UIGestureRecognizerDelegate

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let toolbar, toolbar.canDismiss else { return false }
        guard let touchView = touch.view else { return false }

        if gestureRecognizer === outsideDismissTap {
            guard !toolbar.isMenuOpen, !toolbar.isControlPressed else { return false }
            guard let desktopView, touchView.isDescendant(of: desktopView) else { return false }
            if let radialContainer, radialContainer.containsInCircle(touch.location(in: radialContainer)) {
                return false
            }
            return true
        }

        if gestureRecognizer === radialTwoFingerDoubleTap {
            let inDesktop = desktopView.map { touchView.isDescendant(of: $0) } ?? false
            let inRadial = radialContainer.map { touchView.isDescendant(of: $0) } ?? false
            return inDesktop || inRadial
        }

        return false
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let toolbar, toolbar.canDismiss else { return false }
        if gestureRecognizer === outsideDismissTap {
            guard !toolbar.isMenuOpen, !toolbar.isControlPressed else { return false }
            if let radialContainer, radialContainer.containsInCircle(gestureRecognizer.location(in: radialContainer)) {
                return false
            }
            return true
        }
        if gestureRecognizer === radialTwoFingerDoubleTap {
            return true
        }
        return false
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === outsideDismissTap {
            // Outside single-tap suppresses only `DesktopView`'s remote single-tap
            // click. Pan, pinch, long-press, scroll, hover, and right-click
            // remain unblocked and proceed natively.
            return desktopView.map { otherGestureRecognizer === $0.singleTapRecognizer } ?? false
        }

        if gestureRecognizer === radialTwoFingerDoubleTap {
            if otherGestureRecognizer === outsideDismissTap { return true }
            if let radialContainer, otherGestureRecognizer === radialContainer.ringTapRecognizer { return true }
            if let desktopView {
                if otherGestureRecognizer === desktopView.toolbarToggleRecognizer
                    || otherGestureRecognizer === desktopView.rightTapRecognizer
                    || otherGestureRecognizer === desktopView.singleTapRecognizer {
                    return true
                }
            }
            // Prevent a radial button's immediate menu-presentation recognizer
            // from opening on Tap 1 of a two-finger double tap while preserving
            // normal single-tap activation and long-press Large Content Viewer.
            if let targetView = otherGestureRecognizer.view, Self.isInsideToolbarControl(targetView) {
                if let longPress = otherGestureRecognizer as? UILongPressGestureRecognizer,
                   longPress.minimumPressDuration > 0.1 {
                    return false
                }
                return true
            }
            return false
        }

        return false
    }

    private static func isInsideToolbarControl(_ view: UIView) -> Bool {
        var cursor: UIView? = view
        while let current = cursor {
            if current is SessionToolbarControl { return true }
            cursor = current.superview
        }
        return false
    }
}

/// Circular UIKit container strictly bounded to the radial menu medallion.
/// Owns the command slots and center dismiss control, absorbs taps in the ring
/// gaps and leaves points outside the circle transparent to `DesktopView`.
final class RadialMenuContainerView: UIView, UIGestureRecognizerDelegate {
    private weak var controller: SessionController?
    private var layout: RadialMenuLayout
    private(set) var commandButtons: [RadialMenuLayout.Command: SessionToolbarControl] = [:]
    let displayButton: SessionMenuControl
    let panButton: SessionActionButton
    let inputButton: SessionMenuControl
    var audioButton: AudioMenuControl? { commandButtons[.audio] as? AudioMenuControl }
    let keyboardButton: SessionActionButton
    let closeButton: SessionActionButton
    let dismissButton: SessionDismissButton
    let ringTapRecognizer: UITapGestureRecognizer
    let repositionRecognizer = UIPanGestureRecognizer()
    private var repositionTouchStart: CGPoint?
    private var repositionCenterStart: CGPoint?
    private(set) var gestureCoordinator: SessionRadialGestureCoordinator?

    var controls: [SessionToolbarControl] {
        RadialMenuLayout.Command.allCases.compactMap { commandButtons[$0] } + [dismissButton]
    }

    init(controller: SessionController, layout: RadialMenuLayout, showsAudio: Bool = false, onClose: @escaping () -> Void) {
        self.controller = controller
        self.layout = layout
        displayButton = SessionMenuControl(controller: controller, kind: .display)
        panButton = SessionActionButton(toolbar: controller.toolbar)
        inputButton = SessionMenuControl(controller: controller, kind: .input)
        keyboardButton = SessionActionButton(toolbar: controller.toolbar)
        closeButton = SessionActionButton(toolbar: controller.toolbar)
        dismissButton = SessionDismissButton(toolbar: controller.toolbar)
        ringTapRecognizer = UITapGestureRecognizer()
        super.init(frame: CGRect(origin: .zero, size: CGSize(width: layout.diameter, height: layout.diameter)))

        backgroundColor = .clear
        isOpaque = false
        isMultipleTouchEnabled = true
        isAccessibilityElement = false

        panButton.accessibilityLabel = String(localized: "Local pan (one finger)")
        panButton.accessibilityIdentifier = "radial.pan"

        keyboardButton.configureRadialAppearance(
            title: String(localized: "Keyboard"),
            symbolName: "keyboard",
            style: .command
        )
        keyboardButton.accessibilityLabel = String(localized: "Keyboard")
        keyboardButton.accessibilityIdentifier = "radial.keyboard"

        closeButton.configureRadialAppearance(
            title: String(localized: "Close"),
            symbolName: "rectangle.portrait.and.arrow.right",
            style: .destructiveCommand
        )
        closeButton.accessibilityLabel = String(localized: "Close")
        closeButton.accessibilityHint = String(localized: "Ends the session.")
        closeButton.accessibilityIdentifier = "radial.close"

        commandButtons = [
            .display: displayButton, .pan: panButton, .input: inputButton,
            .keyboard: keyboardButton, .close: closeButton,
        ]
        for control in controls {
            control.usesCircularHitRegion = true
            addSubview(control)
        }

        ringTapRecognizer.addTarget(self, action: #selector(handleRingGapTap(_:)))
        ringTapRecognizer.numberOfTouchesRequired = 1
        ringTapRecognizer.numberOfTapsRequired = 1
        ringTapRecognizer.allowedTouchTypes = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.pencil.rawValue),
            NSNumber(value: UITouch.TouchType.indirectPointer.rawValue),
        ]
        ringTapRecognizer.delegate = self
        addGestureRecognizer(ringTapRecognizer)

        // A touch belongs to its original hit view throughout the drag. Keeping
        // this recognizer on the radial container leaves DesktopView untouched.
        repositionRecognizer.maximumNumberOfTouches = 1
        repositionRecognizer.allowedTouchTypes = ringTapRecognizer.allowedTouchTypes
        repositionRecognizer.allowedScrollTypesMask = []
        repositionRecognizer.delegate = self
        repositionRecognizer.addTarget(self, action: #selector(handleReposition(_:)))
        addGestureRecognizer(repositionRecognizer)

        update(controller: controller, layout: layout, showsAudio: showsAudio, onClose: onClose)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(controller: SessionController, layout: RadialMenuLayout, showsAudio: Bool = false, onClose: @escaping () -> Void) {
        if self.controller !== controller || self.layout.safeRect != layout.safeRect || self.layout.diameter != layout.diameter
            || (repositionCenterStart != nil && controller.toolbar.repositioningControl != ObjectIdentifier(self)) {
            cancelRepositioning()
        }
        self.controller = controller
        let layoutChanged = self.layout != layout
        self.layout = layout
        updateAvailability(.audio, available: showsAudio) { AudioMenuControl(controller: controller) }
        updateAvailability(.clipboard, available: controller.clipboard != nil) {
            SessionMenuControl(controller: controller, kind: .clipboard)
        }
        updateAvailability(.files, available: controller.files != nil) {
            SessionMenuControl(controller: controller, kind: .files)
        }
        let visibleControls = controls
        if (accessibilityElements as? [SessionToolbarControl]) != visibleControls {
            accessibilityElements = visibleControls
        }
        for case let menu as SessionMenuControl in visibleControls {
            menu.refresh()
        }
        audioButton?.refresh()
        updatePanAppearance(active: controller.panEnabled)
        panButton.action = { [weak self, weak controller] in
            guard let controller else { return }
            controller.panEnabled.toggle()
            self?.updatePanAppearance(active: controller.panEnabled)
        }
        keyboardButton.action = { [weak controller] in
            guard let controller else { return }
            controller.keyboardShown.toggle()
            controller.toolbar.dismiss()
        }
        keyboardButton.accessibilityValue = controller.keyboardShown
            ? String(localized: "Shown")
            : String(localized: "Hidden")
        keyboardButton.accessibilityHint = controller.keyboardShown
            ? String(localized: "Hides the on-screen keyboard.")
            : String(localized: "Shows the on-screen keyboard.")
        keyboardButton.accessibilityTraits = controller.keyboardShown ? [.button, .selected] : [.button]
        closeButton.action = onClose
        dismissButton.onDismiss = { [weak toolbar = controller.toolbar] in toolbar?.dismiss() }
        dismissButton.isEnabled = controller.toolbar.canDismiss
        if layoutChanged {
            setNeedsLayout()
        }
        if window != nil {
            attachGestureCoordinatorIfNeeded()
        }
    }

    private func updateAvailability(_ command: RadialMenuLayout.Command, available: Bool,
                                    makeControl: () -> SessionToolbarControl) {
        if let existing = commandButtons[command] {
            guard !available else { return }
            existing.cancelActiveInteraction()
            existing.radialMultiTouchInProgress = nil
            existing.removeFromSuperview()
            commandButtons[command] = nil
        } else {
            guard available else { return }
            let control = makeControl()
            control.usesCircularHitRegion = true
            commandButtons[command] = control
            addSubview(control)
        }
        setNeedsLayout()
    }

    private func updatePanAppearance(active: Bool) {
        guard panButton.configuration?.title == nil || panButton.isSelected != active else { return }
        panButton.isSelected = active
        panButton.configureRadialAppearance(title: String(localized: "Pan"),
                                            symbolName: active ? "hand.point.up.left.fill" : "hand.point.up.left",
                                            style: active ? .activeCommand : .command)
        panButton.accessibilityValue = active ? String(localized: "On") : String(localized: "Off")
        panButton.accessibilityTraits = active ? [.button, .selected] : [.button]
    }

    func attachGestureCoordinatorIfNeeded() {
        guard window != nil, let controller else { return }
        let coordinator: SessionRadialGestureCoordinator
        if let existing = gestureCoordinator, existing.toolbar === controller.toolbar {
            coordinator = existing
        } else {
            gestureCoordinator?.detach()
            coordinator = SessionRadialGestureCoordinator(
                toolbar: controller.toolbar,
                desktopView: controller.desktopView,
                radialContainer: self
            )
            gestureCoordinator = coordinator
        }
        for control in controls {
            control.radialMultiTouchInProgress = { [weak coordinator] in
                coordinator?.isTrackingMultiTouch == true
            }
        }
        let host = SessionRadialGestureCoordinator.lowestCommonSuperview(self, controller.desktopView)
        coordinator.attach(to: host, desktopView: controller.desktopView)
    }

    func detachGestureCoordinator() {
        cancelRepositioning()
        gestureCoordinator?.detach()
        gestureCoordinator = nil
        for control in controls {
            control.radialMultiTouchInProgress = nil
        }
    }

    func cancelActiveInteractions() {
        cancelRepositioning()
        for control in controls {
            control.cancelActiveInteraction()
        }
    }

    func containsInCircle(_ point: CGPoint) -> Bool {
        guard bounds.width > 0, bounds.height > 0 else { return false }
        let rx = bounds.width / 2, ry = bounds.height / 2
        let dx = (point.x - bounds.midX) / rx
        let dy = (point.y - bounds.midY) / ry
        return dx * dx + dy * dy <= 1
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            attachGestureCoordinatorIfNeeded()
        } else {
            detachGestureCoordinator()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if window != nil {
            attachGestureCoordinatorIfNeeded()
        }
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let itemSize = CGSize(width: layout.itemDiameter, height: layout.itemDiameter)
        let hubSize = CGSize(width: layout.hubDiameter, height: layout.hubDiameter)

        func centeredFrame(offset: CGSize, size: CGSize) -> CGRect {
            CGRect(x: center.x + offset.width - size.width / 2,
                   y: center.y + offset.height - size.height / 2,
                   width: size.width, height: size.height)
        }

        for (command, button) in commandButtons {
            button.frame = centeredFrame(offset: layout.offset(for: command), size: itemSize)
        }
        dismissButton.frame = centeredFrame(offset: .zero, size: hubSize)
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard controller?.toolbar.isVisible == true else { return false }
        return containsInCircle(point)
    }

    override func accessibilityPerformEscape() -> Bool {
        guard let toolbar = controller?.toolbar, toolbar.canDismiss else { return false }
        toolbar.dismiss()
        return true
    }

    @objc private func handleRingGapTap(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended, let toolbar = controller?.toolbar, toolbar.isVisible else { return }
        toolbar.controlUsed()
    }

    @objc private func handleReposition(_ recognizer: UIPanGestureRecognizer) {
        guard let toolbar = controller?.toolbar else { return }
        let control = ObjectIdentifier(self)
        switch recognizer.state {
        case .began:
            guard repositionTouchStart != nil, toolbar.beginRepositioning(control: control) else { return }
            repositionCenterStart = layout.center
        case .changed:
            guard let window, let touchStart = repositionTouchStart, let centerStart = repositionCenterStart else { return }
            let point = recognizer.location(in: window)
            let center = CGPoint(x: centerStart.x + (point.x - touchStart.x), y: centerStart.y + (point.y - touchStart.y))
            toolbar.moveRepositioning(to: layout.clampedCenter(center), control: control)
        case .ended, .cancelled, .failed:
            finishRepositioning()
        default:
            break
        }
    }

    private func finishRepositioning() {
        repositionTouchStart = nil
        repositionCenterStart = nil
        controller?.toolbar.endRepositioning(control: ObjectIdentifier(self))
    }

    private func cancelRepositioning() {
        guard repositionTouchStart != nil else { return }
        finishRepositioning()
        repositionRecognizer.isEnabled = false
        repositionRecognizer.isEnabled = true
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === repositionRecognizer else { return super.gestureRecognizerShouldBegin(gestureRecognizer) }
        return repositionTouchStart != nil && controller?.toolbar.canStartRepositioning == true
            && gestureCoordinator?.isTrackingMultiTouch != true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard touch.view === self, controller?.toolbar.isVisible == true else { return false }
        if gestureRecognizer === ringTapRecognizer { return true }
        guard gestureRecognizer === repositionRecognizer, controller?.toolbar.canStartRepositioning == true, let window else { return false }
        let point = touch.location(in: self)
        guard layout.containsDragSurface(CGPoint(x: point.x - bounds.midX, y: point.y - bounds.midY)) else { return false }
        repositionTouchStart = touch.location(in: window)
        return true
    }
}

private struct RadialMenuRepresentable: UIViewRepresentable {
    let controller: SessionController
    let layout: RadialMenuLayout
    let showsAudio: Bool
    let onClose: () -> Void
    /// Observed triggers forwarded from SwiftUI so button state stays in sync.
    let profile: DisplayProfile
    let displayLimited: Bool
    let panEnabled: Bool
    let trackpad: Bool
    let keyboardShown: Bool
    let audioState: AudioPipeline.State?
    let audioEnabled: Bool
    let audioMuted: Bool
    let hasClipboard: Bool
    let clipboardReady: Bool
    let clipboardAutomatic: Bool
    let hasFiles: Bool
    let filesReady: Bool
    let canDismiss: Bool
    let repositioningControl: ObjectIdentifier?

    func makeUIView(context: Context) -> RadialMenuContainerView {
        RadialMenuContainerView(controller: controller, layout: layout, showsAudio: showsAudio, onClose: onClose)
    }

    func updateUIView(_ view: RadialMenuContainerView, context: Context) {
        view.update(controller: controller, layout: layout, showsAudio: showsAudio, onClose: onClose)
    }

    static func dismantleUIView(_ uiView: RadialMenuContainerView, coordinator: ()) {
        uiView.detachGestureCoordinator()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: RadialMenuContainerView, context: Context) -> CGSize? {
        CGSize(width: layout.diameter, height: layout.diameter)
    }
}

/// Floating Liquid Glass radial controls overlay: positions around the
/// two-finger double-tap activation point (or upper-trailing safe corner by
/// default), adapts to safe areas, orientation and Dynamic Type, and leaves
/// all points outside the circular menu transparent to `DesktopView`.
struct SessionRadialControlsOverlay: View {
    let controller: SessionController
    var showsAudio = false
    let onClose: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var overlayAnimation: Animation {
        reduceMotion
            ? .easeInOut(duration: 0.18)
            : .spring(response: 0.26, dampingFraction: 0.82)
    }

    private var radialTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .scale(scale: 0.84).combined(with: .opacity)
    }

    var body: some View {
        GeometryReader { proxy in
            let safeRect = proxy.frame(in: .global)
            let layout = RadialMenuLayout(
                safeRect: safeRect,
                anchor: controller.toolbar.repositionedCenter ?? controller.toolbar.anchorPoint,
                isAccessibilityTextSize: dynamicTypeSize.isAccessibilitySize
            )
            let localCenter = CGPoint(
                x: layout.center.x - safeRect.minX,
                y: layout.center.y - safeRect.minY
            )
            ZStack(alignment: .topLeading) {
                Group {
                    if controller.toolbar.isVisible {
                        radialMenu(layout: layout)
                            .transition(radialTransition)
                    }
                }
                .frame(width: layout.diameter, height: layout.diameter)
                .position(x: localCenter.x, y: localCenter.y)
                .animation(overlayAnimation, value: controller.toolbar.isVisible)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: controller.toolbar.isVisible) { oldValue, newValue in
                if !oldValue, newValue, controller.toolbar.stage == .established {
                    RadialHaptics.impact(.light, intensity: 0.7)
                }
            }
        }
    }

    private func radialMenu(layout: RadialMenuLayout) -> some View {
        ZStack {
            Circle()
                .fill(.clear)
                .frame(width: layout.diameter, height: layout.diameter)
                .glassEffect(.regular, in: .circle)
                .overlay {
                    Circle()
                        .strokeBorder(.primary.opacity(0.14), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.24), radius: 18, x: 0, y: 8)
                .allowsHitTesting(false)

            RadialMenuRepresentable(
                controller: controller,
                layout: layout,
                showsAudio: showsAudio,
                onClose: onClose,
                profile: controller.profile,
                displayLimited: controller.displayLimited,
                panEnabled: controller.panEnabled,
                trackpad: controller.trackpad,
                keyboardShown: controller.keyboardShown,
                audioState: showsAudio ? controller.audioState : nil,
                audioEnabled: showsAudio ? controller.audioEnabled : false,
                audioMuted: showsAudio ? controller.audioMuted : false,
                hasClipboard: controller.clipboard != nil,
                clipboardReady: controller.clipboard?.isAuthorized == true,
                clipboardAutomatic: controller.clipboard?.automaticSync == true,
                hasFiles: controller.files != nil,
                filesReady: controller.files?.isAuthorized == true && controller.files?.macAccepts != false,
                canDismiss: controller.toolbar.canDismiss,
                repositioningControl: controller.toolbar.repositioningControl
            )
            .frame(width: layout.diameter, height: layout.diameter)
        }
        .frame(width: layout.diameter, height: layout.diameter)
        .allowsHitTesting(controller.toolbar.isVisible)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Session controls"))
        .accessibilityHidden(!controller.toolbar.isVisible)
        .accessibilityAction(.escape) {
            controller.toolbar.dismiss()
        }
    }
}
