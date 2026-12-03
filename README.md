# Vicinia

Vicinia is a native iPhone and iPad app for accessing your Mac over the local
network. It uses Apple's High Performance Screen Sharing (HPSS) protocol.

You can work on your Mac directly from the touchscreen or use a keyboard,
mouse or trackpad.

## Vicinia 2.0 Alpha

This experimental branch introduces remote audio playback, bidirectional
clipboard synchronization, more precise scrolling and touch gestures, and
more coherent desktop updates, and native file transfer.

Vicinia 2.0 is under active development. Features and behavior may change before the stable release.

For the current stable version, see the `main` branch.

### What's new in 2.0 Alpha

- Native file transfer between your device and the Mac.
- Remote audio playback with audio/video synchronization.
- Manual and opt-in automatic bidirectional clipboard synchronization.
- Updated radial session controls with dedicated Audio and Keyboard menus.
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

The observed HPSS clipboard exchange does not provide a confirmed request/reply correlation mechanism. Under certain conditions, a late reply may replace local clipboard content with stale remote data. See [HPSS Protocol Documentation](Docs/HPSS_PROTOCOL.md) for further details.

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

The Alpha streams regular files, including large files. Folders, packages and
symbolic links are excluded. Transfers run in the active session and have no
resume feature. File transfers, including consecutive downloads, were
checked on an iPad with a Mac. Physical
end-to-end checksum and session-interruption checks remain outstanding.

### Known limitations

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

## Features

- High Performance Screen Sharing in Adaptive mode.
- Hardware-accelerated HEVC decoding, including 4:4:4, with Metal rendering.
- Encrypted connections with host-key verification.
- Remote mouse and keyboard input, with pointer lock.
- Pinch to zoom and pan around the desktop.
- Radial immersive session controls with Retina, Fit and Close actions.
- Five-second auto-hide, with a two-finger double tap to show the controls.

Vicinia 1.1 connects directly to your Mac over the local network. It does not
require Internet port forwarding.

## What's new in Vicinia 1.1

Version 1.1 replaces the previous floating toolbar with compact **radial
immersive controls**, keeping the remote desktop clear when you are working.

- **Retina** opens session settings: Retina or More Space display mode,
  one-finger local pan, Trackpad or Direct input, and the on-screen keyboard.
- **Fit** resets the local zoom and pan to show the full remote desktop.
- **Close** ends the remote session and returns to the connection screen.
- The **X** in the center dismisses the menu without disconnecting.

Double-tap anywhere on the remote desktop with **two fingers** to show or hide
the radial controls. They also hide automatically after **five seconds of
inactivity**. The former Esc and HUD buttons are no longer part of the release
controls; Escape remains available from the on-screen keyboard accessory bar
or a physical keyboard.

![Vicinia 1.1 radial immersive controls](Docs/v1/images/vicinia-radial-controls.jpg)

## Requirements

- iPhone or iPad running iOS or iPadOS 27 or later.
- A Mac running macOS 27 or later with Screen Sharing enabled.

To build the app, you'll need Xcode 27 or later and Swift 6.4 or later.

## Getting started

Enable Screen Sharing on your Mac, then open Vicinia on your iPhone or iPad.
Enter your Mac's IP address or hostname and your macOS username and password.

The first time you connect, Vicinia asks you to verify the Mac's key fingerprint
before trusting it. The key is saved for future connections.

Once connected, double-tap with two fingers to show or hide the radial controls.
Tap **Retina** to adjust display and input settings, **Fit** to reset the local
view, or **Close** to disconnect. The controls disappear automatically after
five seconds of inactivity.

See the [user manual](Docs/v1/USER_MANUAL.md) for setup instructions, gestures
and troubleshooting.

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

Vicinia is being developed incrementally. The following features are available
in the 2.0 Alpha branch, with further improvements planned.

### Available in 2.0 Alpha

- Native file transfer in both directions.
- Remote audio playback with audio/video synchronization.
- Bidirectional clipboard synchronization.
- Native precision scrolling and scroll momentum.
- Refined touch gestures, local zoom and drag feedback.
- Touch Trackpad pointer acceleration and improved button and modifier handling.
- More coherent desktop updates and frame pacing improvements.
- Native pinch recognition, third-finger handling and more consistent input-mode
  switching.

### Next priorities

- **Drag and drop and the transfer shelf:** dragging files between local apps
  and the remote Mac, with a shelf for completed transfers.

### Planned features

- **Pointer and gesture interaction:** further refinements to pointer behavior
  and transitions between touch and external pointing devices.
- Bonjour discovery, saved Macs and local desktop previews.
- Face ID and Keychain integration.
- Improved keyboard accessory controls.
- Live Text for the remote desktop.
- Focus Zones and Workspaces.
- Customizable radial session controls.
- App Intents, widgets and Shortcuts integration.
- Clipboard shelf.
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
