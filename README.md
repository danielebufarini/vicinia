# Vicinia

Vicinia is a native iPhone and iPad app for accessing your Mac over the local
network. It uses Apple's High Performance Screen Sharing (HPSS) protocol.

**Less interface. More Mac.**

Vicinia is designed to keep the remote desktop in focus, with natural touch
gestures and controls within easy reach. Use your iPhone or iPad on its own,
or add a physical keyboard, mouse or trackpad when you prefer.

## Vicinia 2.2.2

Vicinia 2.2.2 types the characters of your keyboard layout, accented letters
and symbols included, and repeats a key held on a physical keyboard. It shows
the pointer as soon as the desktop appears, adds a Tracking Speed setting,
reports file transfers in a short note and keeps Mac audio off until you turn
it on. It also corrects a rare sign-in failure.

Vicinia 2.2.1 added a lighter video mode for slower connections, kept a
session open during a brief visit to another app and gave you control over
when your device sends clipboard content to the Mac.

Vicinia 2.2 introduced a catalog of your Macs in place of the connection form, with
nearby discovery, optional saved passwords and large desktop previews for
saved Macs. It also does less work while the Mac's desktop is still. It
builds on the keyboard accessory bar of Vicinia 2.1 and on
the native file copy, remote audio, clipboard synchronization and more precise
desktop interaction of Vicinia 2.0.

Vicinia 2.2.2 is identified by tag `v2.2.2`. App Store availability is separate.

![Vicinia 2.0 displaying the Mac desktop on iPad](Docs/v2/images/hero-ipad.PNG)

For setup, gestures and step-by-step instructions, see the illustrated
[Vicinia 2.2.2 user manual](Docs/v2/USER_MANUAL.md).

### Designed for iPhone and iPad

- **Direct interaction.** Pinch to zoom without selecting a zoom mode. Show
  eight dedicated session controls with a two-finger double tap; they hide
  automatically when you return to your desktop.
- **No physical keyboard required for everyday controls.** Use the system
  keyboard and its dedicated Mac accessory bar, with one-shot and locked
  modifiers for shortcuts, selections and drags. See the [keyboard accessory
  bar](#keyboard-accessory-bar) and the [known limitations](#known-limitations).
- **Efficiency by design.** Native hardware video decoding and Metal rendering
  help avoid unnecessary processing. Vicinia 2.2 also stops redrawing an
  unchanged desktop when nothing changes locally. Mac audio is off until you
  turn it on, because it uses battery for as long as it is on, also when the
  Mac is silent. Further efficiency work aims
  to reduce energy use without sacrificing picture quality or responsiveness;
  battery-life improvements have not yet been measured.

### What's new in 2.2.2

- Text is no longer limited to ASCII. The system keyboard and a physical
  keyboard type the characters of their layout, accented letters and symbols
  included, whatever the Mac's own keyboard layout is. In a password field on
  the Mac, only the characters of the Mac's active layout are accepted.
- A key held on a physical keyboard repeats. Forward Delete, Home, End,
  Page Up, Page Down, F1–F20 and the numeric keypad reach the Mac where the
  keyboard has them and the system passes them on.
- The catalog can be used from a hardware keyboard with Tab, the arrow keys
  and Return.
- The pointer is shown from the start, at the centre of the desktop. After an
  automatic reconnection, Vicinia goes on in the input mode you were using
  and, on the same desktop, with the pointer where you left it.
- **Tracking Speed** (Slow, Normal or Fast) sets how far the pointer travels
  in Trackpad mode and with a mouse or trackpad locked to the session.
- Progress and the result of a file transfer appear in a short note at the
  top of the desktop. No panel opens over the desktop when a copy starts.
- The Display menu shows **Scaled to Fit** while the Mac's display limit
  applies. Where the system does not rotate the window, a session started in
  portrait begins at once in portrait.
- Mac audio is off until you turn it on, because the audio output uses
  battery for as long as it is on. Your choice is saved for each saved Mac,
  and two short notes explain it.
- The pointer you move is drawn slightly later within each screen refresh, so
  that a touch arriving just after the draw does not wait for the next
  refresh. On one iPad Pro, the time from a touch to the pointer on screen
  fell by about 8 ms in two of three measured sessions and was unchanged in
  the third. iPhone and other devices were not measured.
- Fixed a rare sign-in failure that could cause a correct password to be
  rejected and a saved password to be removed. The correction was verified
  with deterministic tests, and a normal sign-in to a Mac was successfully
  tested on an iPad. The rare condition has not yet been observed in a live
  sign-in with the corrected version.

These changes were checked on one iPad Pro with one Mac running macOS 27.3,
and physical keyboard input with one Bluetooth keyboard with an Italian
layout. They were not checked on iPhone. See the
[known limitations](#known-limitations) and [Connections](#connections) for
what was and was not checked.

### What's new in 2.2.1

- Choose **Internet** for a saved Mac to request a lighter picture. Vicinia
  allows more time to recover the first picture when packets arrive late.
- With your device unlocked, a session can stay open for up to 25 seconds
  while you switch apps, subject to system limits. After an automatic
  reconnection, Vicinia can restore your zoom and position.
- With **Share Clipboard** on, pasting on the remote desktop can send
  your device's copy, even if you copied it before connecting. The Mac's
  existing clipboard may not arrive when you connect.

### What's new in 2.2

- A catalog of your Macs: **My Macs** for the Macs you save and **Nearby** for
  unsaved Macs found on the local network with Bonjour. My Macs is always
  available; Nearby appears only when there are unsaved discovered Macs.
- Connections by host name, IPv4 address or IPv6 address, including a port
  other than 5900.
- An optional saved password for each saved Mac, kept in this device's
  Keychain.
- An automatically captured desktop preview for each saved Mac, kept only on
  this device.
- When the system interrupts a session with a saved Mac, Vicinia can reconnect
  to that Mac on your return, provided the resume intent is still valid. A
  lost connection is retried for up to a minute.
- The Mac's identity is saved on first use, without a fingerprint
  confirmation, and checked on every later connection.
- More accurate reception reports and rate-control feedback sent to the Mac.
- Less work while nothing changes: Vicinia stops redrawing while the Mac's
  desktop is still and resumes at the next change, touch or pointer movement.
  Incoming video is handled with fewer copies and timer wake-ups. No regression in picture
  quality or responsiveness was observed in the checks performed.

See [Connections](#connections) below.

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
iPhone with a Mac running macOS 27.2.1, and a physical keyboard on iPad with a
Mac running macOS 27.3.

Text is no longer limited to ASCII. The system keyboard and a physical
keyboard type the characters of their layout, accented letters and symbols
included, whatever the Mac's own keyboard layout is. A key held on a physical
keyboard repeats, the navigation and function keys reach the Mac, and the
catalog can be used from a hardware keyboard with Tab, the arrow keys and
Return. See the [user manual](Docs/v2/USER_MANUAL.md) for the details and the
limits.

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

With **Share Clipboard** on, new copies made on the Mac during the session transfer automatically. The Mac’s existing clipboard may not arrive when you connect. Your first paste can send something copied on your device before connecting and replace the Mac’s clipboard. Use **Get Mac Clipboard** first if you need the Mac’s copy. A copy made on the device leaves it only when you paste on the remote desktop, with `⌘V` on a physical keyboard (Caps Lock off) or **Paste** on the keyboard accessory bar, or when you use **Send Clipboard to Mac…**.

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
- **Audio** offers **Play Mac Audio** and **Mute**. Mac audio is off until you
  turn it on, and your choice is saved for that Mac. While it is on, the audio
  output of your device runs for the whole session, also when the Mac is
  silent, and that uses battery: turn it off when you no longer need it. A
  short note says so each time you turn audio on. Another explains, once, how
  to turn audio on.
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
- **Follow a transfer.** Progress and the result of each transfer appear in a
  short note at the top centre of the desktop, which can lie over part of the
  Mac's menu bar. The note takes no touches, and no panel opens over the
  desktop.
- **Manage transfers.** Open **Files › Transfers** to see every transfer or
  cancel one. For a local name conflict, Vicinia asks you to choose
  **Keep Both**, **Don't Save** or **Replace**. The Mac handles upload name
  conflicts and Vicinia shows the result it reports.

![A completed download in the Transfers panel on iPad](Docs/v2/images/transfers-ipad.PNG)

For both transfer directions, see [Transfer files](Docs/v2/USER_MANUAL.md#11-transfer-files)
in the user manual.

Vicinia streams regular files, including large files. Folders, packages and
symbolic links are excluded. Transfers run in the active session and have no
resume feature. Transfers in both directions, a name conflict and a cancelled
transfer were checked on an iPad with a Mac, and the contents of small files
were compared with the originals. The contents of a large file and a session
interrupted during a transfer were not checked.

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
- The pointer shown at the start, automatic reconnection in the same input
  mode, the transfer note, starting in portrait, the display limit and
  Tracking Speed were checked on one iPad Pro in full screen with a Mac
  running macOS 27.3: not on iPhone, and not in an iPad window that is not
  full screen. Tracking Speed was checked with a finger only, not with a
  mouse or a trackpad.
- In Vicinia 2.0, the Option key of a physical keyboard reaches a Mac running
  macOS 27.2.1 as Command. Vicinia 2.1 corrects this. The correction, and a
  physical keyboard used together with the accessory bar, were checked with a
  Bluetooth keyboard on an iPad and a Mac running macOS 27.3, not on iPhone.
- Accessory modifiers have not been checked with a physical mouse, a physical
  trackpad or Apple Pencil.
- The accessory bar has no Fn or Globe key. It was checked with a Mac running
  macOS 27.2.1; other macOS releases may interpret keys differently.

## Connections

Vicinia 2.2 introduced a catalog in place of the connection form. It lists
your Macs.

- **My Macs** lists the Macs you have saved, most recently connected first,
  with large desktop previews in a spacious iPad window. Search filters the
  selected tab. Add a Mac from the toolbar; edit, rename or remove it from its
  context menu or with a swipe.
- **Nearby** appears only while at least one unsaved Mac announces Screen
  Sharing with Bonjour. A saved Mac appears only in **My Macs**, with a green
  Bonjour presence indicator while it is seen. This does not guarantee that
  the Mac is reachable or that a connection will succeed.
- **Add Mac** accepts a host name, an IPv4 address or an IPv6 address,
  including a scoped link-local address such as `fe80::1%en0`. Enter a port
  other than 5900 under **Advanced**, or in the address as `host:5901` or
  `[2001:db8::1]:5901`.
- Vicinia asks for the macOS account password when you connect, unless you
  saved it. A Mac chosen under **Nearby** that is not saved yet can be added to
  My Macs with **Save to My Macs**; it is saved once its desktop first appears.
- After its first connection, a saved Mac shows a small picture of its desktop.
- **Settings** holds the pointer, tracking speed, display, audio and clipboard
  settings for every Mac. Each saved Mac can keep **Default** or choose its
  own. **Tracking Speed** (Slow, Normal or Fast) applies to finger movement in
  Trackpad mode and to a mouse or trackpad locked to the session. Mac audio
  is off unless you turn it on, there, for one Mac or during a session.
- **Cancel** stops a connection until the Mac's desktop appears.
- Only one Mac session runs at a time, across all Vicinia windows.

![Vicinia 2.2 connection catalog on iPad, showing a saved Mac with its desktop preview and green Bonjour indicator](Docs/v2/images/catalog-my-macs.png)

### Saved passwords

**Save Password** is off by default. Turn it on when you connect to a Mac that
is saved, or that you save with **Save to My Macs**, and Vicinia saves the
password after the first complete authenticated desktop appears. The next
connection to that Mac uses it without asking while it remains valid. If the
Mac rejects it, Vicinia stops using it and asks for the password. Choose
**Forget Saved Password** in the Mac's context menu to revoke it. Vicinia
confirms removal only when Keychain deletion succeeds or the item is absent;
if deletion fails, the password is no longer used and the failure is reported.

Saved passwords are kept in this device's Keychain. They are never
synchronized to other devices, can be read only while the device is unlocked,
and need a device passcode: without one, **Save Password** cannot be turned
on, and removing the passcode removes the saved passwords.

Vicinia has no lock of its own. To require Face ID, Touch ID or your passcode
to open Vicinia, use the system's **Require Face ID** (or **Require Touch ID**,
or **Require Passcode**): touch and hold Vicinia's icon on the Home Screen.
This protects opening the app; Vicinia does not ask for Face ID before using a
saved password. With Require Face ID off, the remote desktop may remain visible
when you open the app switcher directly from a session. Vicinia adds no privacy
cover of its own; with native protection enabled, shielding and authentication
are controlled by the system.

### Leaving Vicinia and reconnecting

When you switch to another app with the device unlocked, Vicinia keeps the
session for up to about 25 seconds, if the system allows it. Meanwhile nothing
is drawn, played or sent to the Mac. If you return in time, the same session
continues with a fresh picture. After that time, and at once when the device
locks, the session ends.

When you return to that window after the session has ended, Vicinia reconnects
to the same saved Mac if the resume intent is still valid, the window is
active and protected data is available. It uses a valid saved password, goes
on in the input mode you were using, and restores the zoom, the position and
the pointer's place you left when the desktop still has the same shape.
Without a saved password it asks for one and starts a new session with
the default view. It does not reconnect after **Close**, **Cancel**,
authentication failure, an identity mismatch or a cold launch.

With **Require Face ID** on, a kept session continues once the system reports
the window active, which can be a moment before Face ID finishes; the system's
own cover is in front until then. If Face ID does not succeed, nothing resumes.

If an established connection to a saved Mac is lost while you use it, Vicinia
tries again for up to a minute, showing **Reconnecting…** with **Cancel**.
If it cannot reconnect, choose **Try Again** or **Close**. A saved Mac
without a saved password asks for it instead.

### Desktop pictures

Each saved Mac shows a small picture of its desktop, taken when its desktop
first appears if it has none yet, and refreshed when you close the session or
the scene is about to become inactive. No picture is taken when the session
ends on its own, goes directly into the background or the device locks. The pictures are kept only on this device, in a folder excluded
from backups. A picture is deleted with its Mac, and when the Mac's address,
account or saved identity changes. There is no setting to turn the pictures
off; use **Require Face ID** to keep them, and the rest of Vicinia, from
people who can open your device.

### Network and validation

Nearby Macs need Local Network access. They are found only on networks that
carry Bonjour between this device and the Mac; on other networks, add the Mac
by its name or address. If you already use a VPN that makes your Mac
reachable, you can enter the Mac's address as reached through it and set
**Connection** to **Internet** for that Mac, which asks the Mac for a lighter
picture. Whether a complete session works depends on the VPN.

Saved Macs are kept in a versioned file. Vicinia 2.1 keeps a file saved by
this version unchanged and does not save changes to it.

The original catalog, nearby discovery, the Local Network permission and connections
by host name and IPv6 address were checked on an iPad Pro and an iPhone Air
with one Mac running macOS 27.2.1. Saved passwords, **Require Face ID**,
reconnection after leaving Vicinia and desktop pictures were checked on the
iPad only, as was the final catalog layout.

Short visits to another app were checked on iPad Pro over a local network and a VPN. Energy use was not measured.
With **Internet** selected, an iPad Pro running iPadOS 27.3 connected to one Mac running macOS 27.3 over WireGuard.
Connections started over a cellular hotspot. During a longer session over home Wi-Fi with the VPN on, video sometimes took several seconds to recover.
These checks did not cover iPhone or other VPNs.

A second Mac and a port other than 5900 have not been checked with a real Mac. The catalog was checked from a
Bluetooth keyboard on one iPad, with saved Macs: not on iPhone, and the Nearby tab was not reached from the keyboard in that check.
VoiceOver has not been checked in the catalog.

The efficiency changes were compared with the previous build on one iPad Pro:
processor use and wake-ups fell markedly while the desktop was still, and
wake-ups fell while it was changing. Graphics processor use, energy use and
battery life were not measured, and no improvement in them is claimed. The
Mac may keep sending updates for several seconds after a change, so the
idle saving applies only once the desktop has settled.

Battery use with Mac audio was measured once, on one iPad Pro with a still
desktop and a silent Mac: the whole device used about 7.1 % of its battery per
hour with Mac audio on and 6.5 % with it off. This is why Mac audio is off
until you turn it on. Other devices and audio outputs, a Mac that plays sound
and muted audio were not measured. The notes about Mac audio were checked on an
iPad Pro, also in a narrow window with larger text. They were not checked on
iPhone in their final position at the top of the session, nor with VoiceOver.
In a narrow window, the session controls can cover part of the first note for a
few seconds when a session starts.

## Features

- High Performance Screen Sharing in Adaptive mode.
- A catalog of saved and nearby Macs, with optional saved passwords and
  desktop pictures.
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
require Internet port forwarding. It has no account, cloud relay, advertising
or analytics; see the [application privacy policy](https://danielebufarini.codeberg.page/vicinia/app-privacy.html).

## Requirements

- An iPhone running iOS 27 or later, or an iPad running iPadOS 27 or later.
- A Mac running macOS 27.3 or later with High Performance Screen Sharing
  supported and Screen Sharing enabled.

No additional processor generation or device model is required. Actual
compatibility and performance depend on the device's available hardware and
HPSS capabilities; not every compatible device has been physically tested.

To build the app, you'll need Xcode 27 or later and Swift 6.4 or later.

## Getting started

Enable Screen Sharing on your Mac, then open Vicinia on your iPhone or iPad.
Choose a saved Mac in **My Macs**, an unsaved Mac under **Nearby**, or tap
**Add Mac** and enter its name or address, then enter your macOS account name and password. (Vicinia 2.1 and
earlier use a connection form instead; their own README describes it.)

The first time Vicinia connects to a Mac at an address, it saves the identity
the Mac presents, without asking you, but only after the Mac has accepted
your account and Vicinia has verified the Mac's sign-in proof.
That first identity is not checked against anything saved before: this is
trust on first use. If another device intercepted that first connection,
Vicinia could save the wrong identity, and a local network or a VPN does not
rule this out. On every later connection to that address, the Mac must present
the saved identity; if it differs, Vicinia stops before sending your account
name or password and lets you review the change. Forgetting the saved identity
is always your explicit choice, and Vicinia does not reconnect afterwards.
Removing the last saved Mac that uses an identity forgets that identity too,
as the confirmation says; while another saved Mac uses it, it is kept.

Once connected, double-tap with two fingers to show the [radial session
controls](#radial-session-controls).

The illustrated [Vicinia 2.2.2 user manual](Docs/v2/USER_MANUAL.md) covers
Mac setup, connecting and saved Macs, saved passwords, host identity, session controls, display modes,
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

### Available in 2.2.2

- Text entry with the characters of the keyboard layout, key repeat and
  navigation, function and keypad keys on a physical keyboard.
- Catalog navigation from a hardware keyboard.
- Pointer shown from the start, input mode and pointer place kept across an
  automatic reconnection, and a Tracking Speed setting.
- File transfer progress and results in a note on the desktop.
- Mac audio off until it is turned on.
- Correction of a rare sign-in failure with a correct password.

### Available in 2.2.1

- Per-Mac Internet video mode and improved recovery at startup.
- Brief session continuity and view restoration after reconnection.
- Paste-driven clipboard sharing from the device to the Mac.

### Available in 2.2

- Catalog of saved and nearby Macs, with Bonjour discovery and connections by
  host name, IPv4 or IPv6 address and port.
- Optional saved passwords in the device Keychain and optional native Require
  Face ID protection for the app.
- Conditional automatic reconnection to the same saved Mac.
- Desktop pictures of saved Macs.
- More accurate reception and rate-control feedback.
- Lower processor use and fewer wake-ups while the desktop is still.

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

### Planned features

The priorities that follow Vicinia 2.2.2 have not been set yet. Work under
consideration includes the following.

- Transitions between touch and external pointing devices, which remain
  unverified with a physical mouse, trackpad or Apple Pencil.
- Additional recovery improvements for constrained networks.
- HDR, then multiple displays, where supported by HPSS.
- App Intents, widgets and Shortcuts integration.
- Native multitouch and digitizer input, conditional on demonstrated HPSS
  support.

Energy efficiency remains an ongoing design priority, with further GPU,
memory and energy improvements guided by measurements. Accessibility,
haptic feedback, Live Text, Focus Zones and further Apple Pencil improvements
remain possible future work without a scheduled release.

The roadmap may change as development progresses. No release dates are set
for these features.

## License

Vicinia is released under the [MIT License](LICENSE).

See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for the licenses of the
third-party components used by the app.
