# Vicinia

Vicinia is a native iPhone and iPad app for accessing your Mac over the local
network. It uses Apple's High Performance Screen Sharing (HPSS) protocol.

You can work on your Mac directly from the touchscreen or use a keyboard,
mouse or trackpad.

## Vicinia 2.1

Vicinia 2.1 adds an adaptive keyboard accessory bar with Mac modifiers,
symbols, function keys and navigation controls. It builds on the native file
copy, remote audio, clipboard synchronization and more precise desktop
interaction of Vicinia 2.0.

Vicinia 2.1 is the current source release, identified by tag `v2.1.0`.
App Store availability is separate.

![Vicinia 2.0 displaying the Mac desktop on iPad](Docs/v2/images/hero-ipad.PNG)

For setup, gestures and step-by-step instructions, see the illustrated
[Vicinia 2.1 user manual](Docs/v2/USER_MANUAL.md).

### What's new in 2.1

- An adaptive keyboard accessory bar for iPad and iPhone.
- One-shot and locked Mac keyboard modifiers.
- Additional symbols, function keys and navigation controls.
- Combined modifiers, keyboard shortcuts, and modified clicks, selections and
  drags.
- More reliable input and modifier-state handling when focus, input mode,
  window size or the session changes.
- Option is sent as the key that macOS Screen Sharing reads as Option.

### Keyboard accessory bar

The bar sits directly above the iPhone or iPad keyboard and adds the Mac keys
that the system keyboard does not provide:

- **Esc** and **Tab**.
- The **Control**, **Option**, **Shift** and **Command** modifiers.
- **Symbols** (`#+=`): `@` `#` `[` `]` `{` `}` `\` `|` `~` `` ` `` `<` `>`.
- **Functions** (`F1…`): F1–F12, Home, End, Page Up, Page Down and Forward
  Delete (⌦).
- Left, up, down and right arrow keys, which repeat while you hold them.
- A button that hides the keyboard.

![The keyboard accessory bar above the iPad keyboard](Docs/v2/images/keyboard-ipad.png)

The layout adapts to the available width:

- **iPad.** All the keys share one row. **Symbols** expands one row above it
  and **Functions** two rows. A panel stays open while you type, until you
  close it, switch to the other panel or hide the keyboard.
- **iPhone, and iPad in a narrow window.** A compact row keeps Esc, Tab and
  the four modifiers within reach. The arrows, symbols and function keys open
  as temporary popups above it.

Tap a modifier to apply it once, to the next action. Touch and hold it to lock
it until you tap it again. Modifiers combine with each other and apply to text
typed on the system keyboard, to the accessory's keys and to clicks and drags
made with the existing touch gestures. For example: ⌘C, ⇧⌘Z, ⌘Tab, ⌘-click,
⇧-click, ⌃-click, or an Option-drag in Finder to copy a file. Hiding the
keyboard turns all accessory modifiers off. Losing focus or ending the session
also releases them on the Mac.

Option is now sent as the key that macOS reads as Option, from both the
accessory and a physical keyboard. The accessory bar was checked on iPad and
iPhone with a Mac running macOS 27.2.1. The physical keyboard correction has
automated test coverage but has not yet been checked with a physical keyboard.

See [Keyboard accessory bar](Docs/v2/USER_MANUAL.md#72-keyboard-accessory-bar)
in the user manual for complete instructions.

### What's new in 2.0

- Native file transfer between your device and the Mac.
- Remote audio playback with audio/video synchronization.
- Manual and opt-in automatic bidirectional clipboard synchronization.
- A larger, repositionable radial menu with dedicated display, input and
  session commands.
- Native HPSS precision scrolling with smooth vertical, horizontal and diagonal
  movement, and a fallback for connections without precision scrolling support.
- Scroll momentum, allowing a two-finger flick to continue scrolling after you
  lift your fingers when native precision scrolling is available.
- Native pinch-to-zoom recognition, with zoom anchored to the gesture's focal
  point. Adding a third finger pauses the zoom; lifting it allows zooming
  to resume without a jump.
- More consistent switching between pointer movement, scrolling, zooming and
  dragging in Trackpad and Direct input modes.
- Selecting **Trackpad** or **Direct** turns off one-finger local pan, returning
  control to the remote Mac without resetting the local view.
- A high-contrast pointer indicator when preparing a drag in Trackpad mode or
  dragging to move windows, resize them or select text.
- Pointer acceleration for relative finger movement in virtual Trackpad mode.
  Slow movement stays precise, and faster strokes move the pointer farther,
  with a smooth transition between the two.
- More consistent button handling as touch gestures change or are cancelled.
  When a pointer-lock change releases or cancels a touch's button press, the
  same touch sequence cannot press it again.
- Consecutive Trackpad long-press drags work at the same pointer position,
  without requiring an intervening pointer movement.
- Held physical keyboard modifiers stay active through ordinary touch releases
  and gesture transitions. Losing focus or disconnecting can still release
  held input.
- The cursor updates independently of incoming desktop frames. When its
  position, image and visibility stay the same, it avoids another redraw
  request.
- More coherent incremental desktop updates. When the stream provides reliable
  end-of-update information, Vicinia waits for all the pictures belonging to
  the update before displaying it together, rather than presenting parts
  of the same update separately. No additional playback buffer is used.

Clipboard synchronization supports text, web URLs, rich text, HTML, and images within payload and dimension limits. Rich-text interoperability may vary between applications.

If a clipboard permission or timeout notice refers to **Options**, open
**Clipboard** in the radial menu for the manual send action.

The observed HPSS clipboard exchange does not provide a confirmed request/reply correlation mechanism. Under certain conditions, a late reply may replace local clipboard content with stale remote data. See [HPSS Protocol Documentation](Docs/HPSS_PROTOCOL.md) for further details.

### Radial session controls

Double-tap with two fingers to show or hide the controls. From the top, the
menu runs clockwise through **Display**, **Pan**, **Input**, **Keyboard**,
**Close**, **Audio**, **Clipboard** and **Files**. Commands depend on session
capabilities and keep their positions. The central **X** dismisses the menu.
**Close** ends the session.

- **Display** offers **Retina** and **More Space** for remote display
  resolution. **Fit** resets the local zoom and viewport offset.
- **Pan** toggles one-finger local pan directly and shows when it is on.
- **Input** switches between **Trackpad** and **Direct**. Choosing either
  mode, including the current mode, turns off local pan without moving the
  viewport.
- Drag the open area between **X** and the commands to move the menu locally.
  It stays inside the available screen area. The five-second inactivity
  timeout pauses while you drag or use a submenu. The next invocation uses
  its normal placement.

![The eight-command radial menu on iPad](Docs/v2/images/radial-menu-ipad.PNG)

The same controls are available on [iPhone in landscape orientation](Docs/v2/images/radial-menu-iphone.jpeg).
See the [session controls](Docs/v2/USER_MANUAL.md#4-session-controls) and
[display settings](Docs/v2/USER_MANUAL.md#6-adjust-the-remote-display) in
the user manual.

### File transfer

Vicinia copies files in both directions using macOS Screen Sharing. The Mac
does not need an additional agent.

- **Send to Mac.** Open **Files › Send Files to Mac Desktop…** in the session
  controls and select one or more files in the system document picker.
- **Copy to your device.** Drag one or more files in the remote Finder, then
  release and tap the explicit **Copy** action in Vicinia. Completed downloads
  appear in Files under **On My iPad** or **On My iPhone**, then
  **Vicinia › Download**.
- **Manage transfers.** Open **Files › Transfers** to see progress, results or
  cancel a transfer. For a local name conflict, choose **Keep Both**,
  **Don't Save** or **Replace**. The Mac handles upload name conflicts and
  Vicinia shows the result it reports.

![A completed download in the Transfers panel on iPad](Docs/v2/images/transfers-ipad.PNG)

For both transfer directions, see [Transfer files](Docs/v2/USER_MANUAL.md#11-transfer-files)
in the user manual.

Vicinia streams regular files, including large files. Folders, packages and
symbolic links are excluded. Transfers run in the active session and have no
resume feature. File transfers, including consecutive downloads, were
checked on an iPad with a Mac. Physical end-to-end file checksum and
session-interruption checks remain outstanding.

### Known limitations

- Radial labels can be tighter when the available window area is small.
- In **Trackpad** mode, a long press prepares a drag without immediately
  pressing the remote mouse button. Move your finger to start dragging, or
  lift it without moving to click. macOS actions that require holding the mouse
  button down without moving may behave differently. A second finger can
  initiate scrolling or zooming before the drag begins.
- In **Direct** mode, a long press still presses the remote mouse button. Once
  the drag has started, adding a second finger does not turn it into a pinch.
  The drag indicator may also be obscured by your finger.
- Asymmetric pinch-to-zoom, where one finger remains still, may not work
  in **Direct** mode. This limitation was also observed in Vicinia 1.1.1.
  In **Trackpad** mode, place the stationary finger first, or place both fingers
  together before moving one. Adding a second finger after a pointer gesture
  has begun may not start a pinch.
- Some two-finger gestures can still be interpreted as scrolling rather than
  zooming, or vice versa.
- Horizontal stripe artifacts can still occur on the Mac lock screen. The
  improvements to desktop update coherence do not resolve every lock-screen
  rendering issue.
- Physical mouse, physical trackpad and Apple Pencil behavior remain
  unverified for these changes, including pointer-lock transitions with
  external pointing devices.
- In Vicinia 2.0, the Option key of a physical keyboard reaches a Mac running
  macOS 27.2.1 as Command. Vicinia 2.1 corrects this, but the correction has
  not yet been checked with a physical keyboard, and neither has a physical
  keyboard used together with the accessory bar.
- Accessory modifiers have not been checked with a physical mouse, a physical
  trackpad or Apple Pencil.
- The accessory bar has no Fn or Globe key. It was checked with a Mac running
  macOS 27.2.1; other macOS releases may interpret keys differently.

## Features

- High Performance Screen Sharing in Adaptive mode.
- Hardware-accelerated HEVC decoding, including 4:4:4, with Metal rendering.
- Encrypted connections with host-key verification.
- Remote mouse and keyboard input, with pointer lock.
- A keyboard accessory bar with Mac modifiers, symbols, function keys and
  arrow keys.
- Pinch to zoom and pan around the desktop.
- Repositionable radial session controls with direct local pan and display
  and input menus.
- Five-second auto-hide, with a two-finger double tap to show the controls.

Vicinia connects directly to your Mac over the local network. It does not
require Internet port forwarding.

## Requirements

- iPhone or iPad running iOS or iPadOS 27 or later.
- A Mac running macOS 27 or later with Screen Sharing enabled.

To build the app, you'll need Xcode 27 or later and Swift 6.4 or later.

## Getting started

Enable Screen Sharing on your Mac, then open Vicinia on your iPhone or iPad.
Enter your Mac's IP address or hostname and your macOS username and password.

The first time you connect, Vicinia asks you to verify the Mac's key fingerprint
before trusting it. The key is saved for future connections.

Once connected, double-tap with two fingers to show the [radial session
controls](#radial-session-controls).

The illustrated [Vicinia 2.1 user manual](Docs/v2/USER_MANUAL.md) covers
Mac setup, host identity verification, session controls, display modes,
keyboard input and the keyboard accessory bar, audio, clipboard and file
transfer. The
[Vicinia 1.1 user manual](Docs/v1/USER_MANUAL.md) remains available for
users of the earlier release.

## Building from source

First, build the C dependencies from the repository root:

```sh
./build-deps.sh
```

The script builds OpenSSL 3.5.9 (`libcrypto`) and libSRTP 2.8.1 for arm64 iOS
devices and simulators. The dependencies are built locally in `Vendor/`.

Open `Vicinia.xcodeproj` in Xcode, select the Vicinia scheme and choose your
device or simulator. Set up code signing if you're building for a physical
device.

You can also build from the command line:

```sh
xcodebuild -project Vicinia.xcodeproj -scheme Vicinia -configuration Debug \
  -destination 'id=<simulator-udid>' -derivedDataPath build/standard-debug build
```

For a physical device, use its UDID instead and add
`-allowProvisioningUpdates`. The Metal shaders are compiled at runtime, so
there's no need to install the separate Metal Toolchain.

## Testing

The repository includes Swift regression tests. To run them, open
`Vicinia.xcodeproj` in Xcode and choose Product > Test, or run from the
command line:

```sh
xcodebuild -project Vicinia.xcodeproj -scheme Vicinia -configuration Debug \
  -destination 'platform=iOS Simulator,name=iPhone Air' -derivedDataPath build/test test
```

To run the tests on a connected device, use its UDID as the destination
instead. The hardware-decoding test is skipped on simulators.

## Roadmap

Vicinia is being developed incrementally.

### Available in 2.1

- Keyboard accessory bar with one-shot and locked modifiers, symbols,
  function and navigation keys, arrow repeat and adaptive iPad and iPhone
  layouts.
- Option sent as the key macOS reads as Option, from the accessory and from
  a physical keyboard.

### Available in 2.0

- Native file transfer in both directions.
- Repositionable radial session controls.
- Remote audio playback with audio/video synchronization.
- Bidirectional clipboard synchronization.
- Native precision scrolling and scroll momentum.
- Refined touch gestures, local zoom and drag feedback.
- Touch Trackpad pointer acceleration and improved button and modifier handling.
- More coherent desktop updates and frame pacing improvements.
- Native pinch recognition, third-finger handling and more consistent input-mode
  switching.

### Next priorities

- **Connections.** Find nearby Macs with Bonjour, manage saved Macs and add
  connections manually.

### Planned features

- **Pointer and gesture interaction:** further refinements to pointer behavior
  and transitions between touch and external pointing devices.
- Local desktop previews.
- Face ID and Keychain integration.
- Native text entry beyond ASCII and further physical keyboard support.
- Live Text for the remote desktop.
- Focus Zones and Workspaces.
- Customizable radial session controls.
- App Intents, widgets and Shortcuts integration.
- Clipboard Shelf for clipboard history.
- Improved Apple Pencil support.
- Session recovery and continuity.
- Adaptive image quality and improved handling of network jitter.
- GPU, memory and energy efficiency improvements.
- HDR and multiple displays, where supported.
- Accessibility and haptic feedback improvements.

The roadmap may change as development progresses. No release dates are set
for these features.

## License

Vicinia is released under the [MIT License](LICENSE).

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for the licenses of the
third-party components used by the app.
