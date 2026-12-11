// Vicinia — the keyboard accessory above the software keyboard: Escape, Tab,
// the four modifiers, arrows, symbols and function keys, in a full layout when
// the keyboard is wide enough and a compact one otherwise; and the Paste key,
// while a paste brings this device's clipboard to the Mac.
// SPDX-License-Identifier: MIT
import UIKit

/// A modifier the accessory holds on the Mac, in acquisition order (releases
/// run in reverse). It always uses the left-side keysym, so a physical
/// right-side modifier remains a key of its own. The Mac's screen sharing
/// server reads Meta as Option and both Alt and Super as Command.
enum VirtualModifier: CaseIterable, Hashable {
    case control, option, shift, command

    var keysym: UInt32 {
        switch self {
        case .control: 0xffe3  // Control_L
        case .option: 0xffe7   // Meta_L: Option on the Mac
        case .shift: 0xffe1    // Shift_L
        case .command: 0xffeb  // Super_L: Command, as on the physical keyboard path
        }
    }
    var symbol: String {
        switch self {
        case .control: "⌃"
        case .option: "⌥"
        case .shift: "⇧"
        case .command: "⌘"
        }
    }
    var name: String {
        switch self {
        case .control: String(localized: "Control")
        case .option: String(localized: "Option")
        case .shift: String(localized: "Shift")
        case .command: String(localized: "Command")
        }
    }
}

/// `armed` applies the modifier to the next remote key, click or drag and ends
/// with it; `locked` holds it until it is tapped again.
enum ModifierState: Equatable { case off, armed, locked }

enum AccessoryPanel: Equatable { case symbols, functions, navigation }

/// `full`: one primary row with every group; a panel adds rows above it and
/// stays open while typing. `compact`: Escape, Tab and the modifiers stay
/// direct, while arrows, symbols and function keys open a temporary row above.
enum AccessoryPresentation: Equatable { case full, compact }

struct AccessoryKey: Hashable {
    enum Action: Hashable { case key(UInt32), arrow(UInt32), modifier(VirtualModifier), panel(AccessoryPanel), paste, hide }
    let action: Action
    let title: String
    let symbolName: String?
    let label: String

    init(_ action: Action, _ title: String, label: String? = nil, symbol: String? = nil) {
        self.action = action
        self.title = title
        self.symbolName = symbol
        self.label = label ?? title
    }

    // X11 keysyms (RFC 6143 §7.5.4); F1–F12 are consecutive from 0xffbe.
    static let escape = AccessoryKey(.key(0xff1b), String(localized: "Esc"), label: String(localized: "Escape"))
    static let tab = AccessoryKey(.key(0xff09), String(localized: "Tab"))
    static let modifiers = VirtualModifier.allCases.map { AccessoryKey(.modifier($0), $0.symbol, label: $0.name) }
    static let arrows = [
        AccessoryKey(.arrow(0xff51), "←", label: String(localized: "Left Arrow")),
        AccessoryKey(.arrow(0xff52), "↑", label: String(localized: "Up Arrow")),
        AccessoryKey(.arrow(0xff54), "↓", label: String(localized: "Down Arrow")),
        AccessoryKey(.arrow(0xff53), "→", label: String(localized: "Right Arrow")),
    ]
    static let symbols = "@#[]{}\\|~`<>".unicodeScalars.map { AccessoryKey(.key($0.value), String($0)) }
    static let functionKeys = (1...12).map { AccessoryKey(.key(0xffbd + UInt32($0)), "F\($0)") }
    static let navigationKeys = [
        AccessoryKey(.key(0xff50), String(localized: "Home")),
        AccessoryKey(.key(0xff57), String(localized: "End")),
        AccessoryKey(.key(0xff55), String(localized: "Page Up")),
        AccessoryKey(.key(0xff56), String(localized: "Page Down")),
        AccessoryKey(.key(0xffff), "⌦", label: String(localized: "Forward Delete")),
    ]
    static let symbolsPanel = AccessoryKey(.panel(.symbols), "#+=", label: String(localized: "Symbols"))
    static let functionsPanel = AccessoryKey(.panel(.functions), "F1…", label: String(localized: "Function Keys"))
    static let navigationPanel = AccessoryKey(.panel(.navigation), "", label: String(localized: "Arrow Keys"),
                                              symbol: "arrow.up.and.down.and.arrow.left.and.right")
    /// Its place in the layout only: the key itself is the system's paste control.
    static let paste = AccessoryKey(.paste, "", label: String(localized: "Paste"))
    static let hide = AccessoryKey(.hide, "", label: String(localized: "Hide Keyboard"), symbol: "keyboard.chevron.compact.down")
}

/// Key frames for a width: rows from top to bottom, an open panel above the
/// primary row. Each frame is the key's whole touch target and lies within the
/// width. The primary row is one row at every width, its keys sharing it,
/// the Paste key included while it is shown. A panel's keys never get
/// narrower than the minimum width: a panel row that does not fit wraps instead.
struct AccessoryLayout: Equatable {
    struct Slot: Equatable {
        let key: AccessoryKey
        let frame: CGRect
    }
    static let keyHeight: CGFloat = 44
    static let margin: CGFloat = 4
    static let padding: CGFloat = 4
    static let fullKeyWidth: CGFloat = 44
    /// The narrowest a panel key gets: about the software keyboard's own key
    /// pitch on phones.
    static let compactKeyWidth: CGFloat = 38
    static let groupGap: CGFloat = 12
    /// The full primary row: 13 keys in 5 groups.
    static let fullMinimumWidth = 13 * fullKeyWidth + 4 * groupGap + 2 * margin

    let presentation: AccessoryPresentation
    let slots: [Slot]
    let height: CGFloat

    /// The Paste key is one more key of the full row, at the same width.
    static func presentation(width: CGFloat, idiom: UIUserInterfaceIdiom, paste: Bool = false) -> AccessoryPresentation {
        idiom == .pad && width >= fullMinimumWidth + (paste ? fullKeyWidth : 0) ? .full : .compact
    }

    init(width: CGFloat, idiom: UIUserInterfaceIdiom, panel: AccessoryPanel?, paste: Bool = false) {
        presentation = Self.presentation(width: width, idiom: idiom, paste: paste)
        let gap = presentation == .full ? Self.groupGap : 0
        var slots: [Slot] = []
        var y = Self.padding
        for row in Self.rows(presentation, panel: panel, paste: paste, available: width - 2 * Self.margin) {
            let count = row.reduce(0) { $0 + $1.count }
            let keyWidth = max(0, (width - 2 * Self.margin - CGFloat(row.count - 1) * gap) / CGFloat(count))
            var x = Self.margin
            for group in row {
                for key in group {
                    slots.append(Slot(key: key, frame: CGRect(x: x, y: y, width: keyWidth, height: Self.keyHeight)))
                    x += keyWidth
                }
                x += gap
            }
            y += Self.keyHeight
        }
        self.slots = slots
        height = y + Self.padding
    }

    /// Each row is a list of key groups.
    private static func rows(_ presentation: AccessoryPresentation, panel: AccessoryPanel?, paste: Bool,
                             available: CGFloat) -> [[[AccessoryKey]]] {
        let last: [AccessoryKey] = paste ? [.paste, .hide] : [.hide]
        switch presentation {
        case .full:
            let panelRows: [[[AccessoryKey]]] = switch panel {
            case .symbols: [[AccessoryKey.symbols]]
            case .functions: [[AccessoryKey.functionKeys], [AccessoryKey.navigationKeys]]
            case .navigation, nil: []
            }
            return panelRows + [[[.escape, .tab], AccessoryKey.modifiers, [.symbolsPanel, .functionsPanel],
                                 AccessoryKey.arrows, last]]
        case .compact:
            let popup: [[AccessoryKey]] = switch panel {
            case .navigation: [AccessoryKey.arrows]
            case .symbols: [AccessoryKey.symbols]
            case .functions: [AccessoryKey.functionKeys, AccessoryKey.navigationKeys]
            case nil: []
            }
            let direct = [.escape, .tab] + AccessoryKey.modifiers
            let more: [AccessoryKey] = [.navigationPanel, .symbolsPanel, .functionsPanel] + last
            // The direct keys never move to a second row: the primary row stays
            // one row at any width.
            return popup.flatMap { wrapped($0, available) }.map { [$0] } + [[direct, more]]
        }
    }

    /// Splits keys into the fewest balanced rows whose keys keep the minimum width.
    private static func wrapped(_ keys: [AccessoryKey], _ available: CGFloat) -> [[AccessoryKey]] {
        let perRow = max(1, Int(available / compactKeyWidth))
        guard keys.count > perRow else { return [keys] }
        let rows = (keys.count + perRow - 1) / perRow
        let size = (keys.count + rows - 1) / rows
        return stride(from: 0, to: keys.count, by: size).map { Array(keys[$0..<min($0 + size, keys.count)]) }
    }
}

/// The accessory itself. It only presents keys and reports them; the desktop
/// view owns every remote effect. Panels, popups and layout send nothing.
final class KeyboardAccessoryView: UIView {
    var onKey: ((UInt32) -> Void)?
    /// An arrow went down; returns the press that its release ends.
    var onArrowDown: ((UInt32) -> Int)?
    var onArrowUp: ((Int) -> Void)?
    var onModifierTap: ((VirtualModifier) -> Void)?
    var onModifierHold: ((VirtualModifier) -> Void)?
    var onHide: (() -> Void)?
    /// A panel opened, closed or switched and the accessory's height changed.
    var onHeightChange: (() -> Void)?
    /// The Paste key was used: the clipboard's items, as the system's paste
    /// control hands them over (no paste prompt, no read by the app).
    var onPaste: (([NSItemProvider]) -> Void)?
    /// The Paste key is part of the primary row.
    var showsPaste = false { didSet { if oldValue != showsPaste { relayout() } } }
    private let pasteTarget = PasteTarget()
    /// The Paste key, made when first shown. Its look is the system's own.
    private(set) var pasteControl: UIPasteControl?
    var idiom = UIDevice.current.userInterfaceIdiom { didSet { relayout() } }
    private(set) var panel: AccessoryPanel?
    private(set) var layout: AccessoryLayout
    private var buttons: [AccessoryKey: AccessoryKeyButton] = [:]
    private var states: [VirtualModifier: ModifierState] = [:]
    /// The press each held arrow started.
    private var arrowPresses: [AccessoryKey: Int] = [:]
    /// Counts invalidations (`invalidateInteractions`): a touch or a long press
    /// that began before the latest one does nothing when it completes.
    private var invalidations = 0

    override init(frame: CGRect) {
        layout = AccessoryLayout(width: frame.width, idiom: UIDevice.current.userInterfaceIdiom, panel: nil)
        super.init(frame: frame)
        // The keyboard sizes the accessory from its intrinsic height.
        autoresizingMask = .flexibleHeight
        backgroundColor = .clear
        addInteraction(UILargeContentViewerInteraction())
        relayout()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: layout.height) }

    override func layoutSubviews() {
        super.layoutSubviews()
        relayout()
    }

    /// The visible button for a key, if the current layout shows it.
    func button(for key: AccessoryKey) -> UIButton? {
        guard let button = buttons[key], !button.isHidden else { return nil }
        return button
    }

    func showModifiers(_ states: [VirtualModifier: ModifierState]) {
        self.states = states
        for key in AccessoryKey.modifiers { if let button = buttons[key] { style(button) } }
    }

    /// Input was reset: a key's touch or a modifier's long press already under
    /// way belongs to the input that ended, so it does nothing when it
    /// completes, and no arrow is held. Each long press is also cancelled
    /// outright. Fresh touches and accessibility actions work at once.
    func invalidateInteractions() {
        invalidations += 1
        arrowPresses.removeAll()
        for button in buttons.values {
            for case let hold as UILongPressGestureRecognizer in button.gestureRecognizers ?? [] where hold.isEnabled {
                hold.isEnabled = false
                hold.isEnabled = true
            }
        }
    }

    /// The keyboard closed: no panel is kept, no arrow is held and no touch
    /// under way acts.
    func reset() {
        invalidateInteractions()
        guard panel != nil else { return }
        panel = nil
        restyle()
        relayout()
    }

    private func toggle(_ next: AccessoryPanel) {
        panel = panel == next ? nil : next
        panelChanged()
    }

    /// The keyboard follows the accessory's own size at once, but reports its
    /// new frame (and the safe area above it) only once its input views are
    /// reloaded, which `onHeightChange` asks for. The keyboard's layout pass
    /// runs first: a reload before it reports a shrinking accessory too low.
    private func panelChanged() {
        let height = layout.height
        restyle()
        relayout()
        guard layout.height != height else { return }
        superview?.layoutIfNeeded()
        onHeightChange?()
    }

    /// Lays out for the current width. A panel belongs to its presentation:
    /// a change between full and compact closes it, while any other change of
    /// width keeps it.
    private func relayout() {
        let presentation = AccessoryLayout.presentation(width: bounds.width, idiom: idiom, paste: showsPaste)
        if presentation != layout.presentation, panel != nil { panel = nil; restyle() }
        let next = AccessoryLayout(width: bounds.width, idiom: idiom, panel: panel, paste: showsPaste)
        var shown = Set<AccessoryKey>()
        pasteControl?.isHidden = !showsPaste
        for slot in next.slots {
            if slot.key == .paste {
                // Inset like the visible part of every other key.
                (pasteControl ?? makePasteControl()).frame = slot.frame.insetBy(dx: 2, dy: 2)
                continue
            }
            let button = buttons[slot.key] ?? makeButton(slot.key)
            button.frame = slot.frame
            button.isHidden = false
            shown.insert(slot.key)
        }
        for (key, button) in buttons where !shown.contains(key) {
            button.isHidden = true
            if let press = arrowPresses.removeValue(forKey: key) { onArrowUp?(press) }
        }
        let resized = next.height != layout.height
        layout = next
        if resized { invalidateIntrinsicContentSize() }
    }

    private func makePasteControl() -> UIPasteControl {
        let configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .capsule
        let control = UIPasteControl(configuration: configuration)
        pasteTarget.onPaste = { [weak self] in self?.onPaste?($0) }
        control.target = pasteTarget
        addSubview(control)
        pasteControl = control
        return control
    }

    private func makeButton(_ key: AccessoryKey) -> AccessoryKeyButton {
        let button = AccessoryKeyButton(key: key)
        button.isPointerInteractionEnabled = true
        button.showsLargeContentViewer = true
        button.largeContentTitle = key.title.isEmpty ? key.label : key.title
        button.largeContentImage = key.symbolName.flatMap { UIImage(systemName: $0) }
        button.accessibilityLabel = key.label
        button.addAction(UIAction { [weak self, weak button] _ in
            guard let self, let button else { return }
            button.touchStart = invalidations
            button.touchPending = true
        }, for: .touchDown)
        button.addAction(UIAction { [weak button] _ in button?.touchPending = false }, for: [.touchUpOutside, .touchCancel])
        /// A tap's action, unless its touch began before the latest invalidation.
        func tapped(_ action: @escaping (KeyboardAccessoryView) -> Void) -> UIAction {
            UIAction { [weak self, weak button] _ in
                guard let self, let button, completes(button) else { return }
                action(self)
            }
        }
        switch key.action {
        case .key(let keysym):
            button.addAction(tapped { $0.keyTapped(key, keysym) }, for: .touchUpInside)
        case .arrow(let keysym):
            button.addAction(UIAction { [weak self] _ in self?.arrowDown(key, keysym) }, for: .touchDown)
            button.addAction(UIAction { [weak self] _ in self?.arrowUp(key) }, for: [.touchUpInside, .touchUpOutside, .touchCancel])
            // VoiceOver activation is one keystroke, not a held arrow.
            button.activation = { [weak self] in self?.onKey?(keysym) }
        case .modifier(let modifier):
            button.addAction(tapped { $0.onModifierTap?(modifier) }, for: .touchUpInside)
            // Recognizing cancels the button's touch, so a lock is never also a tap.
            let hold = UILongPressGestureRecognizer(target: self, action: #selector(modifierHeld(_:)))
            hold.minimumPressDuration = 0.5
            button.addGestureRecognizer(hold)
        case .panel(let panel):
            button.addAction(tapped { $0.toggle(panel) }, for: .touchUpInside)
        case .paste: break                                  // never a button: see `pasteControl`
        case .hide:
            button.addAction(tapped { $0.onHide?() }, for: .touchUpInside)
        }
        buttons[key] = button
        addSubview(button)
        style(button)
        return button
    }

    /// Ends a key's touch: false when it began before the latest invalidation,
    /// so its completion does nothing. An activation without a touch, as
    /// accessibility performs it, always completes.
    private func completes(_ button: AccessoryKeyButton) -> Bool {
        defer { button.touchPending = false }
        return !button.touchPending || button.touchStart == invalidations
    }

    /// In the compact layout a symbol or function popup closes once one of its
    /// keys is used; arrows keep theirs open for repeated use. A keystroke
    /// that resets input keeps the popup, as every reset does.
    private func keyTapped(_ key: AccessoryKey, _ keysym: UInt32) {
        let current = invalidations
        onKey?(keysym)
        guard current == invalidations, layout.presentation == .compact, panel == .symbols || panel == .functions,
              key != .escape, key != .tab else { return }
        panel = nil
        panelChanged()
    }

    private func arrowDown(_ key: AccessoryKey, _ keysym: UInt32) {
        if let press = arrowPresses.removeValue(forKey: key) { onArrowUp?(press) }
        if let press = onArrowDown?(keysym) { arrowPresses[key] = press }
    }

    private func arrowUp(_ key: AccessoryKey) {
        if let press = arrowPresses.removeValue(forKey: key) { onArrowUp?(press) }
    }

    /// A long press always begins with a touch on its key; one whose touch
    /// began before the latest invalidation locks nothing.
    @objc private func modifierHeld(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let button = g.view as? AccessoryKeyButton,
              case .modifier(let modifier) = button.key.action,
              button.touchStart.map({ $0 == invalidations }) ?? true else { return }
        onModifierHold?(modifier)
    }

    private func restyle() { for button in buttons.values { style(button) } }

    private func style(_ button: AccessoryKeyButton) {
        let key = button.key
        var state = ModifierState.off, selected = false
        switch key.action {
        case .modifier(let modifier): state = states[modifier] ?? .off
        case .panel(let panel): selected = self.panel == panel
        default: break
        }
        let active = state != .off
        // An active modifier is blue glass. The trigger of the open panel is a
        // plain inverted key: glass would wash out its dark legend.
        var c: UIButton.Configuration = active ? .prominentGlass() : selected ? .filled() : .glass()
        c.cornerStyle = .capsule
        if active || selected { c.baseBackgroundColor = active ? .systemBlue : .label }
        c.baseForegroundColor = active ? .white : selected ? .systemBackground : .label
        // The visible key is inset within its touch target, which keeps the full slot.
        c.background.backgroundInsets = NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2)
        c.contentInsets = NSDirectionalEdgeInsets(top: 2, leading: 2, bottom: 2, trailing: 2)
        if let symbol = key.symbolName {
            c.image = UIImage(systemName: symbol)
            c.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        } else {
            c.title = key.title
            // Keyboard legends: a glyph large, a short name smaller, a longer
            // name smaller still and on two lines when its key is narrow.
            let size: CGFloat = key.title.count == 1 ? 18 : key.title.count <= 4 ? 14 : 13
            c.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer {
                var attributes = $0
                attributes.font = UIFont.systemFont(ofSize: size, weight: .medium)
                return attributes
            }
            c.titleLineBreakMode = .byWordWrapping
            c.titleAlignment = .center
        }
        if state == .locked {
            // The lock glyph tells locked from armed without relying on color.
            c.image = UIImage(systemName: "lock.fill")
            c.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 8, weight: .bold)
            c.imagePlacement = .top
            c.imagePadding = 0
        }
        button.configuration = c
        button.accessibilityTraits = active || selected ? [.button, .selected] : .button
        if case .modifier(let modifier) = key.action {
            button.accessibilityValue = switch state {
            case .off: String(localized: "Off")
            case .armed: String(localized: "Next action")
            case .locked: String(localized: "Locked")
            }
            let name = state == .locked ? String(localized: "Unlock") : String(localized: "Lock")
            button.accessibilityCustomActions = [UIAccessibilityCustomAction(name: name) { [weak self] _ in
                guard let self else { return false }
                if state == .locked { onModifierTap?(modifier) } else { onModifierHold?(modifier) }
                return true
            }]
        }
    }
}

/// What the paste control pastes into. It is not a view: a responder that
/// declares a paste configuration also accepts drops, which the accessory
/// and the desktop do not.
private final class PasteTarget: NSObject, UIPasteConfigurationSupporting {
    var pasteConfiguration: UIPasteConfiguration? =
        UIPasteConfiguration(acceptableTypeIdentifiers: ClipboardFormats.pasteTypes.map(\.identifier))
    var onPaste: (([NSItemProvider]) -> Void)?
    /// The control asks at every change of the clipboard and stays disabled
    /// without an answer. Always: with nothing here to bring over, the key
    /// is still the Mac's own paste.
    func canPaste(_ itemProviders: [NSItemProvider]) -> Bool { true }
    func paste(itemProviders: [NSItemProvider]) { onPaste?(itemProviders) }
}

/// One accessory key. VoiceOver activation of an arrow performs `activation`,
/// a single keystroke, in place of the press-and-hold of a touch.
final class AccessoryKeyButton: UIButton {
    let key: AccessoryKey
    var activation: (() -> Void)?
    /// The accessory's invalidation count when the latest touch on the key
    /// began, and whether that touch is still down.
    fileprivate var touchStart: Int?
    fileprivate var touchPending = false

    init(key: AccessoryKey) {
        self.key = key
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func accessibilityActivate() -> Bool {
        guard let activation else { return super.accessibilityActivate() }
        activation()
        return true
    }
}
