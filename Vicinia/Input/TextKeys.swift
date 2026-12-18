// Vicinia — text as the key symbols the Mac types it from.
// SPDX-License-Identifier: MIT
import Foundation

/// The Mac takes text one key event per character, with no message for a
/// whole string. A printable ASCII or Latin-1 character is its own key
/// symbol (X11 keysym); any other is a Unicode key symbol, which carries one
/// UTF-16 unit. The Mac types the character with a key of its current
/// keyboard layout when the layout has one, and as the character itself
/// otherwise.
enum TextKeys {
    /// The Unicode scalars of one character that are converted. A character
    /// of real text has a few (a letter and its marks, an emoji sequence);
    /// one made of endless marks is cut here. The cut is still more than can
    /// wait to be sent at once, so such a text ends as any too long one does.
    static let longestCharacter = 1024

    /// The key symbols of one character, in order: one per UTF-16 unit. The
    /// character is composed first, because the Mac composes nothing itself:
    /// a letter and its combining accent become the accented letter. A
    /// character beyond the Basic Multilingual Plane is two units. Return and
    /// Tab are their keys; any other control character types nothing.
    ///
    /// Text is converted one character at a time (a character composes the
    /// same alone as inside its text), so nothing is ever held for a whole
    /// string. A character is taken up to `longestCharacter`, so the work on
    /// one is bounded as well.
    static func symbols(for character: Character) -> [UInt32] {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: character.unicodeScalars.prefix(longestCharacter))
        return String(scalars).precomposedStringWithCanonicalMapping.utf16.compactMap { unit in
            switch unit {
            case 0x0a: 0xff0d
            case 0x09: 0xff09
            case 0x20...0x7e, 0xa0...0xff: UInt32(unit)
            case 0x00...0x1f, 0x7f...0x9f: nil
            default: 0x0100_0000 | UInt32(unit)
            }
        }
    }
}
