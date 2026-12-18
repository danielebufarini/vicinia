// Vicinia — text and physical keys for the Mac: the key symbols of text,
// what the responder types, which symbol a physical key is, the identity of
// a held key, key repeat, and what of it all reaches the Mac.
// SPDX-License-Identifier: MIT
import Testing
import UIKit
@testable import Vicinia

/// The keys the view sent to the controller.
private enum Key: Equatable, CustomStringConvertible {
    case down(UInt32), up(UInt32)
    var description: String {
        switch self {
        case .down(let key): "↓\(String(key, radix: 16))"
        case .up(let key): "↑\(String(key, radix: 16))"
        }
    }
}

private func stroke(_ key: UInt32) -> [Key] { [.down(key), .up(key)] }

private extension Hand {
    var keys: [Key] {
        inputs.compactMap { if case .key(let key, let down) = $0 { down ? .down(key) : .up(key) } else { nil } }
    }
}

/// A key of a physical keyboard, as UIKit reports it in a press: what it
/// types with the modifiers held, and what it types without them.
private final class KeySample: UIKey {
    private let code: UIKeyboardHIDUsage
    private let typed: String
    private let unmodified: String
    private let flags: UIKeyModifierFlags
    init(_ code: UIKeyboardHIDUsage, typed: String, unmodified: String, flags: UIKeyModifierFlags) {
        self.code = code
        self.typed = typed
        self.unmodified = unmodified
        self.flags = flags
        super.init()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override var keyCode: UIKeyboardHIDUsage { code }
    override var characters: String { typed }
    override var charactersIgnoringModifiers: String { unmodified }
    override var modifierFlags: UIKeyModifierFlags { flags }
}

private final class PressSample: UIPress {
    private let sample: KeySample
    init(_ sample: KeySample) { self.sample = sample; super.init() }
    override var key: UIKey? { sample }
}

private extension DesktopView {
    /// A physical key goes down through UIKit's press callback, which maps
    /// it to its key symbol.
    func press(_ code: UIKeyboardHIDUsage, _ typed: String = "", unmodified: String? = nil, _ flags: UIKeyModifierFlags = []) {
        pressesBegan([PressSample(KeySample(code, typed: typed, unmodified: unmodified ?? typed, flags: flags))], with: nil)
    }
    func lift(_ code: UIKeyboardHIDUsage) {
        pressesEnded([PressSample(KeySample(code, typed: "", unmodified: "", flags: []))], with: nil)
    }
}

private let shift: UInt32 = 0xffe1, control: UInt32 = 0xffe3, option: UInt32 = 0xffe7, command: UInt32 = 0xffeb
private let leftArrow: UInt32 = 0xff51

/// The key symbols of a text: those of its characters, in order.
private func symbols(_ text: String) -> [UInt32] { text.flatMap { TextKeys.symbols(for: $0) } }

@Suite("Text as key symbols")
struct TextKeySymbolTests {
    @Test func printableASCIIIsItsOwnSymbol() {
        let text = "az AZ 09 {}[]()<>|\\~`@#$%^&*_+-=;:'\",./?!"
        #expect(symbols(text) == text.unicodeScalars.map(\.value))
    }

    @Test func accentedLatinLettersAreTheirOwnSymbols() {
        #expect(symbols("àèéìòùÀÈÉç§°£") == [0xe0, 0xe8, 0xe9, 0xec, 0xf2, 0xf9, 0xc0, 0xc8, 0xc9, 0xe7, 0xa7, 0xb0, 0xa3])
    }

    @Test func otherCharactersAreUnicodeSymbols() {
        #expect(symbols("€“”—łΩ") == [0x0100_20ac, 0x0100_201c, 0x0100_201d, 0x0100_2014, 0x0100_0142, 0x0100_03a9])
    }

    /// The Mac composes nothing: a letter and its combining accent go as the
    /// accented letter. A pair with no composed form stays two symbols.
    @Test func textIsComposedFirst() {
        #expect(symbols("e\u{301}") == [0xe9])
        #expect(symbols("x\u{301}") == [0x78, 0x0100_0301])
        #expect(symbols("cafe\u{301} e\u{300}") == [0x63, 0x61, 0x66, 0xe9, 0x20, 0xe8])
    }

    @Test func aCharacterBeyondTheBasicPlaneIsItsTwoUnits() {
        #expect(symbols("😀") == [0x0100_d83d, 0x0100_de00])
    }

    @Test func returnAndTabAreKeysAndOtherControlCharactersTypeNothing() {
        #expect(symbols("a\n\tb\u{7}\u{1b}\u{7f}\u{85}c") == [0x61, 0xff0d, 0xff09, 0x62, 0x63])
        #expect(symbols("a\r\nb") == [0x61, 0xff0d, 0x62])
    }

    /// One character can be a letter and any number of combining marks. It
    /// is converted up to a fixed length, however long it is.
    @Test func aCharacterOfEndlessMarksIsCut() {
        let endless = Character("a" + String(repeating: "\u{301}", count: 100_000))
        let keys = TextKeys.symbols(for: endless)
        #expect(keys.first == 0xe1)                                  // á, composed
        #expect(keys.count == TextKeys.longestCharacter - 1)         // the letter and its first accent are one
        #expect(keys.dropFirst().allSatisfy { $0 == 0x0100_0301 })
    }
}

@Suite("Text typed on the desktop")
@MainActor struct TypedTextTests {
    /// What the system keyboard delivers is typed character by character, in
    /// order, each as one keystroke: accents and symbols included.
    @Test func everyCharacterIsOneKeystrokeInOrder() {
        let hand = Hand(trackpad: true, [])
        hand.view.insertText("Perché 5 € {x}?\n")
        let symbols: [UInt32] = [0x50, 0x65, 0x72, 0x63, 0x68, 0xe9, 0x20, 0x35, 0x20, 0x0100_20ac, 0x20, 0x7b, 0x78, 0x7d, 0x3f, 0xff0d]
        #expect(hand.keys == symbols.flatMap(stroke))
    }

    /// Text that an input method composed arrives once, committed: it is
    /// typed once, with nothing for the keys that composed it.
    @Test func committedTextIsTypedOnce() {
        let hand = Hand(trackpad: true, [])
        hand.view.insertText("è")
        #expect(hand.keys == stroke(0xe8))
    }

    @Test func anArmedModifierAppliesToTheFirstCharacterOnly() {
        let hand = Hand(trackpad: true, [])
        hand.view.toggleModifier(.command)
        hand.view.insertText("éà")
        #expect(hand.keys == [.down(command)] + stroke(0xe9) + [.up(command)] + stroke(0xe0))
    }

    /// A reset of input from inside the insertion (as a full queue does)
    /// discards the rest of the text: nothing of it follows the reset.
    @Test func aResetDiscardsTheRestOfTheText() {
        let hand = Hand(trackpad: true, [])
        var count = 0
        let view = hand.view
        view.onInput = { [weak hand, weak view] input in
            hand?.inputs.append(input)
            count += 1
            if count == 3 { view?.cancelInput() }
        }
        hand.view.insertText("àèìòù")
        #expect(hand.keys == stroke(0xe0) + [.down(0xe8)])
        #expect(hand.releases == 1)
    }

    /// Once the controller takes no input the rest of a text is discarded:
    /// its first character is offered and nothing more, however long it is.
    @Test func theRestOfATextIsDiscardedOnceInputIsClosed() {
        let hand = Hand(trackpad: true, [])
        hand.view.admitsInput = { _ in false }
        hand.view.insertText(String(repeating: "è", count: 100_000))
        #expect(hand.keys == stroke(0xe8))
    }
}

@Suite("Physical keys")
@MainActor struct PhysicalKeyTests {
    /// The keys that type nothing are the Mac's keys by their place. UIKit
    /// reports a name for them as their characters, which is never typed.
    @Test func keysThatTypeNothingGoByTheirPlace() {
        let hand = Hand(trackpad: true, [])
        var expected: [Key] = []
        func check(_ code: UIKeyboardHIDUsage, _ name: String, _ symbol: UInt32) {
            hand.view.press(code, name)
            hand.view.lift(code)
            expected += stroke(symbol)
        }
        let functionKeys: [UIKeyboardHIDUsage] = [.keyboardF1, .keyboardF2, .keyboardF3, .keyboardF4, .keyboardF5, .keyboardF6,
                                                  .keyboardF7, .keyboardF8, .keyboardF9, .keyboardF10, .keyboardF11, .keyboardF12,
                                                  .keyboardF13, .keyboardF14, .keyboardF15, .keyboardF16, .keyboardF17,
                                                  .keyboardF18, .keyboardF19, .keyboardF20]
        for (n, code) in functionKeys.enumerated() { check(code, "UIKeyInputF\(n + 1)", 0xffbe + UInt32(n)) }
        check(.keyboardHome, "UIKeyInputHome", 0xff50)
        check(.keyboardEnd, "UIKeyInputEnd", 0xff57)
        check(.keyboardPageUp, "UIKeyInputPageUp", 0xff55)
        check(.keyboardPageDown, "UIKeyInputPageDown", 0xff56)
        check(.keyboardDeleteForward, "UIKeyInputDelete", 0xffff)
        check(.keyboardDeleteOrBackspace, "\u{8}", 0xff08)
        check(.keyboardReturnOrEnter, "\r", 0xff0d)
        check(.keypadEnter, "\r", 0xff8d)
        check(.keypadNumLock, "", 0xff0b)
        check(.keyboardEscape, "UIKeyInputEscape", 0xff1b)
        check(.keyboardUpArrow, "UIKeyInputUpArrow", 0xff52)
        #expect(hand.keys == expected)
    }

    /// A key without a character is not the Mac's: a dead key, Caps Lock, a
    /// key the Mac has no key for.
    @Test func aKeyWithoutACharacterSendsNothing() {
        let hand = Hand(trackpad: true, [])
        for (code, name) in [(UIKeyboardHIDUsage.keyboardE, "Dead"), (.keyboardCapsLock, ""), (.keyboardF24, "UIKeyInputF24"),
                             (.keyboardHelp, "UIKeyInputHelp"), (.keyboardApplication, "")] {
            hand.view.press(code, name)
            hand.view.lift(code)
        }
        #expect(hand.inputs.isEmpty)
    }

    /// A key that types a character is that character in the keyboard's
    /// layout, with the modifiers held: an Italian key, Shift, Option.
    @Test func aCharacterKeyIsTheCharacterItTypes() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardOpenBracket, "è", unmodified: "è")
        hand.view.lift(.keyboardOpenBracket)
        hand.view.press(.keyboardLeftShift)
        hand.view.press(.keyboardOpenBracket, "é", unmodified: "è", .shift)
        hand.view.lift(.keyboardOpenBracket)
        hand.view.lift(.keyboardLeftShift)
        hand.view.press(.keyboardLeftAlt)
        hand.view.press(.keyboardE, "€", unmodified: "e", .alternate)
        hand.view.lift(.keyboardE)
        hand.view.lift(.keyboardLeftAlt)
        hand.view.press(.keyboardSpacebar, " ")
        hand.view.lift(.keyboardSpacebar)
        #expect(hand.keys == stroke(0xe8) + [.down(shift)] + stroke(0xe9) + [.up(shift), .down(option)]
                + stroke(0x0100_20ac) + [.up(option)] + stroke(0x20))
    }

    /// In a Command or Control shortcut the key is its unmodified character,
    /// whatever the other modifiers would make it type.
    @Test(arguments: [UIKeyModifierFlags.command, .control])
    func aShortcutKeyIsItsUnmodifiedCharacter(_ modifier: UIKeyModifierFlags) {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardC, "ç", unmodified: "c", [modifier, .alternate])
        hand.view.lift(.keyboardC)
        #expect(hand.keys == stroke(0x63))
    }

    /// With Control and without Command the Mac reads Shift from the character
    /// alone: with Shift the letter is sent as its capital. Without Shift, and
    /// for a key that is not a letter, the character goes as the keyboard reports it.
    @Test func aControlShortcutLetterIsItsCapitalWithShift() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardA, "\u{1}", unmodified: "a", [.control, .shift])
        hand.view.lift(.keyboardA)
        hand.view.press(.keyboardA, "\u{1}", unmodified: "a", [.control])
        hand.view.lift(.keyboardA)
        hand.view.press(.keyboardHyphen, "\u{1f}", unmodified: "-", [.control, .shift])
        hand.view.lift(.keyboardHyphen)
        #expect(hand.keys == stroke(0x41) + stroke(0x61) + stroke(0x2d))
    }

    /// With Command the letter goes as the keyboard reports it.
    @Test func aCommandShortcutLetterIsSentAsReported() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardZ, "z", unmodified: "z", [.command, .shift])
        hand.view.lift(.keyboardZ)
        hand.view.press(.keyboardC, "C", unmodified: "C", [.command, .alphaShift])
        hand.view.lift(.keyboardC)
        hand.view.press(.keyboardA, "\u{1}", unmodified: "a", [.command, .control, .shift])
        hand.view.lift(.keyboardA)
        #expect(hand.keys == stroke(0x7a) + stroke(0x43) + stroke(0x61))
    }

    /// The accessory's Shift counts like the keyboard's own. The Mac takes
    /// Shift from the character, so a letter goes as its capital: for that
    /// key when Shift is armed, for every key when it is locked. A key that
    /// is no letter goes as the keyboard reports it.
    @Test func aLetterIsItsCapitalWithTheAccessorysShift() {
        let hand = Hand(trackpad: true, [])
        hand.view.toggleModifier(.shift)
        hand.view.press(.keyboardA, "a")
        hand.view.lift(.keyboardA)
        hand.view.press(.keyboardA, "a")
        hand.view.lift(.keyboardA)
        #expect(hand.keys == [.down(shift)] + stroke(0x41) + [.up(shift)] + stroke(0x61))
        hand.inputs.removeAll()
        hand.view.lockModifier(.shift)
        hand.view.press(.keyboardOpenBracket, "è")
        hand.view.lift(.keyboardOpenBracket)
        hand.view.press(.keyboard1, "1")
        hand.view.lift(.keyboard1)
        #expect(hand.keys == [.down(shift)] + stroke(0xc8) + stroke(0x31))
    }

    /// An armed modifier is taken only by a key that begins while nothing
    /// else is in progress. A key that does not take the armed Shift keeps
    /// its small letter, and Shift stays armed.
    @Test func aKeyThatDoesNotTakeTheArmedShiftKeepsItsLetter() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardB, "b")
        hand.view.toggleModifier(.shift)
        hand.view.press(.keyboardA, "a")
        #expect(hand.keys == [.down(0x62), .down(0x61)])
        #expect(hand.view.modifierState(.shift) == .armed)
    }

    /// Control and Shift make the letter its capital whichever of the
    /// keyboard and the accessory holds each of them.
    @Test func controlAndShiftAreOneShortcutAcrossTheKeyboardAndTheAccessory() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardLeftControl)
        hand.view.toggleModifier(.shift)
        hand.view.press(.keyboardA, "\u{1}", unmodified: "a", .control)
        hand.view.lift(.keyboardA)
        hand.view.lift(.keyboardLeftControl)
        #expect(hand.keys == [.down(control), .down(shift)] + stroke(0x41) + [.up(shift), .up(control)])
        hand.inputs.removeAll()
        hand.view.toggleModifier(.control)
        hand.view.press(.keyboardLeftShift)
        hand.view.press(.keyboardA, "A", unmodified: "a", .shift)
        hand.view.lift(.keyboardA)
        hand.view.lift(.keyboardLeftShift)
        #expect(hand.keys == [.down(shift), .down(control)] + stroke(0x41) + [.up(control), .up(shift)])
    }

    /// The accessory's Command makes a shortcut like the keyboard's: the key
    /// is its unmodified character, whatever Option would make it type, and
    /// with Shift the letter goes as the keyboard reports it.
    @Test func theAccessorysCommandMakesAShortcut() {
        let hand = Hand(trackpad: true, [])
        hand.view.toggleModifier(.command)
        hand.view.press(.keyboardLeftAlt)
        hand.view.press(.keyboardC, "ç", unmodified: "c", .alternate)
        hand.view.lift(.keyboardC)
        hand.view.lift(.keyboardLeftAlt)
        #expect(hand.keys == [.down(option), .down(command)] + stroke(0x63) + [.up(command), .up(option)])
        hand.inputs.removeAll()
        hand.view.toggleModifier(.command)
        hand.view.toggleModifier(.shift)
        hand.view.press(.keyboardZ, "z")
        hand.view.lift(.keyboardZ)
        #expect(hand.keys == [.down(shift), .down(command)] + stroke(0x7a) + [.up(command), .up(shift)])
    }

    /// A dead accent types nothing by itself. With the next key UIKit
    /// reports what the two make: the accented letter, which is one key, or
    /// both characters when they do not combine. Those are typed as text:
    /// nothing is held, and nothing repeats or goes up later.
    @Test func aDeadAccentAndAKeyItDoesNotCombineWithAreTyped() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboard9, "", unmodified: "9", .alternate)
        hand.view.lift(.keyboard9)
        #expect(hand.keys.isEmpty)
        hand.view.press(.keyboardX, "`x", unmodified: "x")
        #expect(hand.keys == stroke(0x60) + stroke(0x78))
        hand.clock.now += 2
        hand.view.advanceKeyRepeat()
        hand.view.lift(.keyboardX)
        #expect(hand.keys == stroke(0x60) + stroke(0x78))
    }

    /// In a shortcut the key after a dead accent is its unmodified
    /// character, one key held like any other: the accent is not typed.
    @Test func aShortcutKeyAfterADeadAccentIsItsUnmodifiedCharacter() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboard9, "`9", unmodified: "9", .control)
        #expect(hand.keys == [.down(0x39)])
        hand.view.lift(.keyboard9)
        #expect(hand.keys == stroke(0x39))
    }

    /// A key whose one character is two key symbols is typed the same way.
    @Test func aKeyOfACharacterOfTwoSymbolsIsTyped() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardX, "𝒳")
        hand.view.lift(.keyboardX)
        #expect(hand.keys == stroke(0x0100_d835) + stroke(0x0100_dcb3))
    }

    /// A physical key is one down and one up: it types nothing besides.
    @Test func aPhysicalKeyIsOneDownAndOneUp() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardA, "a")
        #expect(hand.keys == [.down(0x61)])
        hand.view.lift(.keyboardA)
        #expect(hand.keys == stroke(0x61))
    }

    /// A key reported down again before its up, typing something else by
    /// then, first goes up with the symbol it went down with.
    @Test func aKeyDownAgainFirstGoesUpWithItsOwnSymbol() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardA, "a")
        hand.view.press(.keyboardA, "A", unmodified: "a", .shift)
        #expect(hand.keys == [.down(0x61), .up(0x61), .down(0x41)])
        hand.view.lift(.keyboardA)
        hand.view.lift(.keyboardA)
        #expect(hand.keys == [.down(0x61), .up(0x61), .down(0x41), .up(0x41)])
    }

    /// Two keys of one symbol hold it once: one down, and the up when the
    /// last of them lifts, in either order.
    @Test(arguments: [[UIKeyboardHIDUsage.keyboard1, .keypad1], [.keypad1, .keyboard1]])
    func twoKeysOfOneSymbolHoldItOnce(_ lifts: [UIKeyboardHIDUsage]) {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboard1, "1")
        hand.view.press(.keypad1, "1")
        #expect(hand.keys == [.down(0x31)])
        hand.view.lift(lifts[0])
        #expect(hand.keys == [.down(0x31)])
        hand.view.lift(lifts[1])
        #expect(hand.keys == stroke(0x31))
    }
}

@Suite("Physical key repeat")
@MainActor struct PhysicalKeyRepeatTests {
    /// One step of the repeat timer after `seconds`.
    private func step(_ hand: Hand, after seconds: TimeInterval) {
        hand.clock.now += seconds
        hand.view.advanceKeyRepeat()
    }

    /// The timer's ticks come a little late or early, never exactly one interval
    /// apart: each of them still repeats the key.
    @Test func aTickALittleEarlyStillRepeats() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardA, "a")
        step(hand, after: DesktopView.keyRepeatDelay)
        step(hand, after: DesktopView.keyRepeatInterval + 0.002)    // a late tick
        step(hand, after: DesktopView.keyRepeatInterval - 0.002)    // the next, on time
        step(hand, after: DesktopView.keyRepeatInterval - 0.002)    // and an early one
        #expect(hand.keys == Array(repeating: .down(0x61), count: 5))
    }

    /// An accessory arrow repeats at the same cadence, by the same rule.
    @Test func anAccessoryArrowRepeatsAtTheSameCadence() {
        let hand = Hand(trackpad: true, [])
        let arrow = hand.view.beginKeyRepeat(leftArrow)
        step(hand, after: DesktopView.keyRepeatDelay)
        step(hand, after: DesktopView.keyRepeatInterval + 0.002)
        step(hand, after: DesktopView.keyRepeatInterval - 0.002)
        step(hand, after: DesktopView.keyRepeatInterval - 0.002)
        hand.view.endKeyRepeat(arrow)
        #expect(hand.keys == Array(repeating: stroke(leftArrow), count: 5).flatMap { $0 })
    }

    /// A key held down repeats after the delay, then at the interval: each
    /// repeat is one more key-down, and the key goes up once, when it lifts.
    @Test func aHeldKeyRepeatsAsFurtherKeyDownsUntilItLifts() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardA, "a")
        step(hand, after: DesktopView.keyRepeatDelay - 0.01)
        #expect(hand.keys == [.down(0x61)])
        step(hand, after: 0.01)
        step(hand, after: DesktopView.keyRepeatInterval / 4)        // not due yet
        step(hand, after: DesktopView.keyRepeatInterval)
        step(hand, after: DesktopView.keyRepeatInterval)
        #expect(hand.keys == [.down(0x61), .down(0x61), .down(0x61), .down(0x61)])
        hand.view.lift(.keyboardA)
        step(hand, after: 1)
        #expect(hand.keys == [.down(0x61), .down(0x61), .down(0x61), .down(0x61), .up(0x61)])
    }

    @Test func aKeyThatTypesNothingRepeatsToo() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardDeleteOrBackspace)
        step(hand, after: DesktopView.keyRepeatDelay)
        hand.view.lift(.keyboardDeleteOrBackspace)
        #expect(hand.keys == [.down(0xff08), .down(0xff08), .up(0xff08)])
    }

    /// A modifier never repeats, and a key repeats with its modifiers held.
    @Test func aModifierDoesNotRepeatAndStaysHeldWhileItsKeyDoes() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardLeftGUI)
        step(hand, after: 2)
        #expect(hand.keys == [.down(command)])
        hand.view.press(.keyboardZ, "z", .command)
        step(hand, after: DesktopView.keyRepeatDelay)
        step(hand, after: DesktopView.keyRepeatInterval)
        hand.view.lift(.keyboardZ)
        hand.view.lift(.keyboardLeftGUI)
        #expect(hand.keys == [.down(command), .down(0x7a), .down(0x7a), .down(0x7a), .up(0x7a), .up(command)])
    }

    /// The last key pressed is the one that repeats. Lifting an earlier key
    /// leaves it repeating; lifting it ends the repeat, and a key still held
    /// from before does not start again.
    @Test func theLastKeyPressedRepeats() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardA, "a")
        step(hand, after: DesktopView.keyRepeatDelay)
        hand.view.press(.keyboardB, "b")
        step(hand, after: DesktopView.keyRepeatInterval)            // b has its own delay
        #expect(hand.keys == [.down(0x61), .down(0x61), .down(0x62)])
        hand.view.lift(.keyboardA)
        step(hand, after: DesktopView.keyRepeatDelay)
        #expect(hand.keys == [.down(0x61), .down(0x61), .down(0x62), .up(0x61), .down(0x62)])
        hand.view.press(.keyboardC, "c")
        hand.view.lift(.keyboardC)
        step(hand, after: 2)
        #expect(hand.keys == [.down(0x61), .down(0x61), .down(0x62), .up(0x61), .down(0x62)] + stroke(0x63))
        hand.view.lift(.keyboardB)
        #expect(hand.keys.last == .up(0x62))
    }

    /// While earlier input still waits to be sent a repeat is skipped, not
    /// queued: a slow connection slows the repeat down.
    @Test func aRepeatIsSkippedWhileInputWaits() {
        let hand = Hand(trackpad: true, [])
        var pending = true
        hand.view.inputPending = { pending }
        hand.view.press(.keyboardA, "a")
        step(hand, after: DesktopView.keyRepeatDelay)
        step(hand, after: DesktopView.keyRepeatInterval)
        #expect(hand.keys == [.down(0x61)])
        pending = false
        step(hand, after: DesktopView.keyRepeatInterval)
        #expect(hand.keys == [.down(0x61), .down(0x61)])
    }

    /// A reset of input ends the repeat with everything else: the key is
    /// forgotten, and its later key-up sends nothing.
    @Test func aResetEndsTheRepeat() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardA, "a")
        hand.view.cancelInput()
        step(hand, after: 2)
        hand.view.lift(.keyboardA)
        #expect(hand.keys == [.down(0x61)] && hand.releases == 1)
    }

    /// A key the controller refuses (input closed) holds nothing and does
    /// not repeat.
    @Test func aRefusedKeyDoesNotRepeat() {
        let hand = Hand(trackpad: true, [])
        hand.view.admitsInput = { _ in false }
        hand.view.press(.keyboardA, "a")
        hand.view.admitsInput = nil
        step(hand, after: 2)
        hand.view.lift(.keyboardA)
        #expect(hand.inputs.isEmpty)
    }

    /// Closing the software keyboard ends what is the keyboard's own. A
    /// physical key is not: it stays down and goes on repeating.
    @Test func closingTheKeyboardLeavesAPhysicalKeyRepeating() {
        let hand = Hand(trackpad: true, [])
        hand.view.keyboardShown = true
        hand.view.press(.keyboardA, "a")
        hand.view.keyboardShown = false
        step(hand, after: DesktopView.keyRepeatDelay)
        hand.view.lift(.keyboardA)
        #expect(hand.keys == [.down(0x61), .down(0x61), .up(0x61)])
    }

    /// One key repeats at a time. An accessory arrow that is down keeps its
    /// press, its armed modifier and its repeat when a physical key goes down
    /// over it: that key is held, and does not repeat, even once the arrow lifts.
    @Test func aPhysicalKeyPressedOverAnAccessoryArrowDoesNotRepeat() {
        let hand = Hand(trackpad: true, [])
        hand.view.toggleModifier(.command)
        let arrow = hand.view.beginKeyRepeat(leftArrow)
        hand.view.press(.keyboardA, "a")
        step(hand, after: DesktopView.keyRepeatDelay)
        #expect(hand.keys == [.down(command)] + stroke(leftArrow) + [.down(0x61)] + stroke(leftArrow))
        hand.view.endKeyRepeat(arrow)
        step(hand, after: 2)
        hand.view.lift(.keyboardA)
        #expect(hand.keys == [.down(command)] + stroke(leftArrow) + [.down(0x61)] + stroke(leftArrow) + [.up(command), .up(0x61)])
    }

    /// An accessory arrow pressed while a physical key repeats takes the
    /// repeat: the key stays down, silent, until its own key-up.
    @Test func anAccessoryArrowTakesTheRepeatFromAPhysicalKey() {
        let hand = Hand(trackpad: true, [])
        hand.view.press(.keyboardA, "a")
        let arrow = hand.view.beginKeyRepeat(leftArrow)
        step(hand, after: DesktopView.keyRepeatDelay)
        hand.view.endKeyRepeat(arrow)
        step(hand, after: 2)
        hand.view.lift(.keyboardA)
        #expect(hand.keys == [.down(0x61)] + stroke(leftArrow) + stroke(leftArrow) + [.up(0x61)])
    }
}

/// Text and keys through the controller and its queue to the Mac's side of
/// the connection, as the key events it receives.
@Suite("Text and keys on the wire", .serialized)
@MainActor struct TextOnTheWireTests {
    private typealias KeyEvent = FakeControlPeer.KeyEvent
    private let rigs = SessionControlTests()

    private func live(_ body: @MainActor (SessionControlTests.ControllerRig) async throws -> Void) async throws {
        try await rigs.withController(pinHost: "127.0.0.84", body)
    }
    private func pair(_ key: UInt32) -> [KeyEvent] { [.init(key: key, down: true), .init(key: key, down: false)] }
    /// The key events the Mac received once `last` is among them.
    private func received(_ rig: SessionControlTests.ControllerRig, until last: KeyEvent) async throws -> [KeyEvent] {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            await rig.controller.inputTask?.value
            let keys = await rig.peer.keyEvents(from: rig.base)
            if keys.last == last { return keys }
            try await Task.sleep(for: .milliseconds(5))
        }
        return await rig.peer.keyEvents(from: rig.base)
    }

    /// Accents, a symbol outside Latin-1 and a character beyond the Basic
    /// Plane arrive as their key symbols, a down and an up each, in order.
    @Test func typedTextArrivesAsItsKeySymbols() async throws {
        try await live { rig in
            rig.view.insertText("è€😀\n")
            let keys = try await received(rig, until: .init(key: 0xff0d, down: false))
            #expect(keys == [0xe8, 0x0100_20ac, 0x0100_d83d, 0x0100_de00, 0xff0d].flatMap(pair))
        }
    }

    /// The queue holds 512 events: 128 characters of two key symbols each
    /// fill it and are all sent; one more is a full queue, which discards
    /// the text, releases what is held and leaves the session usable.
    @Test(arguments: [128, 129]) func charactersOfTwoSymbolsFillTheQueueAtHalfTheCount(_ count: Int) async throws {
        try await live { rig in
            rig.view.insertText(String(repeating: "😀", count: count))
            #expect(rig.controller.inputReady == (count == 128))
            #expect(rig.controller.inputOverflowNotice == (count == 128 ? nil : .recovering))
            await rig.controller.inputTask?.value
            #expect(rig.controller.inputReady && rig.controller.phase == .streaming)
            rig.view.insertText("z")
            let keys = try await received(rig, until: .init(key: 0x7a, down: false))
            let sent: [UInt32] = count == 128 ? Array(repeating: [0x0100_d83d, 0x0100_de00], count: count).flatMap { $0 } : []
            #expect(keys == (sent + [0x7a]).flatMap(pair))
        }
    }

    /// An armed modifier takes two of the queue's events, around the first
    /// character: 255 characters then fill the queue, and 256 overflow it.
    /// The overflow forgets the modifier with everything else, and nothing
    /// of the text or of the modifier reaches the Mac.
    @Test(arguments: [255, 256]) func anArmedModifierCountsInTheQueue(_ count: Int) async throws {
        try await live { rig in
            rig.view.toggleModifier(.option)
            rig.view.insertText(String(repeating: "x", count: count))
            #expect(rig.controller.inputReady == (count == 255))
            #expect(rig.view.modifierState(.option) == .off)
            await rig.controller.inputTask?.value
            #expect(rig.controller.inputReady && rig.controller.phase == .streaming)
            rig.view.insertText("z")
            let keys = try await received(rig, until: .init(key: 0x7a, down: false))
            let first: [KeyEvent] = [.init(key: option, down: true)] + pair(0x78) + [.init(key: option, down: false)]
            let sent = count == 255 ? first + Array(repeating: pair(0x78), count: count - 1).flatMap { $0 } : []
            #expect(keys == sent + pair(0x7a))
        }
    }

    /// A held physical key reaches the Mac as one key-down, a further
    /// key-down for every repeat, and one key-up when it lifts.
    @Test func aHeldPhysicalKeyRepeatsAsKeyDownsOnTheWire() async throws {
        try await live { rig in
            var now: TimeInterval = 100
            rig.view.uptime = { now }
            rig.view.keyDown(.keyboardA, symbol: 0x61)
            for step in [DesktopView.keyRepeatDelay, DesktopView.keyRepeatInterval, DesktopView.keyRepeatInterval] {
                await rig.controller.inputTask?.value       // a repeat waits for what is queued
                now += step
                rig.view.advanceKeyRepeat()
            }
            rig.view.keyUp(.keyboardA)
            let keys = try await received(rig, until: .init(key: 0x61, down: false))
            #expect(keys == Array(repeating: KeyEvent(key: 0x61, down: true), count: 4) + [.init(key: 0x61, down: false)])
        }
    }
}
