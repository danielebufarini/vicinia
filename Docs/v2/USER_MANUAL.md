# Vicinia 2.1 — User Manual

**Application version:** 2.1 (source release `v2.1.0`)  
**Platforms:** iPhone and iPad  
**Language:** English

Vicinia lets you view and control your Mac from an iPhone or iPad on your local network. It uses Apple's native High Performance Screen Sharing (HPSS) service, so you do not need to install a separate Vicinia server on your Mac.

With Vicinia, you can open applications, browse files in Finder, interact with websites, edit documents and use your Mac's desktop while away from your desk.

Version 2.1 adds an adaptive keyboard accessory bar with one-shot and locked Mac modifiers, symbols, function keys and navigation controls ([section 7.2](#72-keyboard-accessory-bar)).

Version 2.0 added remote audio, bidirectional clipboard synchronization, native file transfer and more precise desktop interaction. The **radial immersive controls** now provide eight dedicated commands, with a larger layout that can be moved locally without changing the desktop view. The two-finger double-tap gesture and five-second auto-hide behavior remain available.

This manual describes the 2.1 source release. App Store availability is separate. The keyboard accessory bar screenshots in [section 7.2](#72-keyboard-accessory-bar) show version 2.1 on iPad; the other screenshots were taken with version 2.0. See the [project README](../../README.md) for the release overview and the [Vicinia 1.1 user manual](../v1/USER_MANUAL.md) for the earlier release.

## Contents

- [1. System requirements](#1-system-requirements)
- [2. Prepare your Mac](#2-prepare-your-mac)
- [3. Connect to your Mac](#3-connect-to-your-mac)
- [4. Session controls](#4-session-controls)
- [5. Control the Mac with touch gestures](#5-control-the-mac-with-touch-gestures)
- [6. Adjust the remote display](#6-adjust-the-remote-display)
- [7. Use the keyboard](#7-use-the-keyboard)
- [8. Use a mouse, trackpad or Apple Pencil](#8-use-a-mouse-trackpad-or-apple-pencil)
- [9. Listen to Mac audio](#9-listen-to-mac-audio)
- [10. Use the shared clipboard](#10-use-the-shared-clipboard)
- [11. Transfer files](#11-transfer-files)
- [12. End or resume a session](#12-end-or-resume-a-session)
- [13. Security and privacy](#13-security-and-privacy)
- [14. Troubleshooting](#14-troubleshooting)
- [15. Frequently asked questions](#15-frequently-asked-questions)
- [16. Current limitations](#16-current-limitations)

## 1. System requirements

### iPhone or iPad

| Device | Target configuration |
| --- | --- |
| iPhone | A19 Pro or later, with iOS 27 or later |
| iPad | iPad Pro with M5 or later, with iPadOS 27 or later |

Vicinia is a universal application designed for both iPhone and iPad. The configurations above are the original hardware targets. The 2.1 source release requires iOS or iPadOS 27 or later; the remote Mac must run macOS 27 or later. Physical testing during development has included an iPhone Air with A19 Pro and an iPad Pro with M5. The final radial menu and native file transfer were checked on the iPad with a Mac. The keyboard accessory bar was checked on both devices with a Mac running macOS 27.2.1. Support for every device, keyboard layout or accessory combination is not guaranteed.

A physical keyboard and a mouse or trackpad are optional, but recommended for extended work, particularly for tasks that require keyboard shortcuts.

### Mac

You need:

- An Apple silicon Mac that supports High Performance Screen Sharing.
- macOS 27 or later.
- The built-in **Screen Sharing** service enabled.
- A macOS user account with permission to access Screen Sharing and its password.

### Network

Your iPhone or iPad and Mac must be able to communicate over a trusted local network. The Mac can use Ethernet or Wi-Fi, while the iPhone or iPad normally uses Wi-Fi.

Use the Mac's local IPv4 address for the most reliable connection. Version 2.1 is intended for local network use; direct access over the public Internet is not supported.

## 2. Prepare your Mac

Complete this configuration on your Mac before opening Vicinia for the first time.

### 2.1 Enable Screen Sharing

1. On your Mac, open the Apple menu () and select **System Settings**.
2. Select **General → Sharing**.
3. If **Remote Management** is enabled, turn it off before enabling Screen Sharing. macOS does not allow both services to be enabled together.
4. Open the information button (ⓘ) beside **Screen Sharing** and turn on the service.
5. Under **Allow access for**, select **Only these users** and add the macOS account you intend to use with Vicinia. This is preferable to allowing all users.
6. Select **Done**.

Vicinia uses your macOS account credentials. You do not need to enable the separate option **VNC viewers may control screen with password**, and you do not need to enable permission requests from other users.

If your Mac is managed by an organization, some sharing settings may be restricted. Contact its administrator if you cannot enable Screen Sharing.

For additional information, see Apple's [Turn Mac screen sharing on or off](https://support.apple.com/en-au/guide/mac-help/mh11848/mac) guide.

### 2.2 Find your Mac's address

1. On your Mac, open **System Settings → Network**.
2. Select the active Wi-Fi or Ethernet connection.
3. Open its details and locate the IP address (typically under **TCP/IP**).
4. Make a note of the local IPv4 address.

A typical local address looks like `192.168.1.25` or `10.0.0.15`. These are examples only; enter your own Mac's address in Vicinia.

Your router may assign a different address after a restart or network change. If this happens, use the new address. You may also configure a DHCP reservation on your router to keep the address stable.

### 2.3 Identify your macOS account

Use the user name of the authorized macOS account, preferably its short account name rather than its display name or Apple Account email address.

If you are unsure of the short name, open Terminal on the Mac while logged in to that account and enter:

```sh
whoami
```

The command displays the account name. Use the password you normally use to log in to that Mac account.

### 2.4 Keep the Mac available

Ensure the Mac is powered on, awake and connected to the network. A sleeping or disconnected Mac may be unreachable. For extended remote use, configure its energy or battery settings appropriately. Vicinia 2.1 does not provide a dedicated Wake-on-LAN feature.

## 3. Connect to your Mac

### 3.1 Open Vicinia

Launch Vicinia on your iPhone or iPad. On iPhone, the home screen contains a section titled **Connect to a Mac (LAN)**. On iPad, the same connection controls appear in a centered module.

![The connection screen on iPad. Enter your own Mac address and account details.](images/vicinia-login.PNG)

*The connection screen on iPad. Enter your own Mac address and account details.*

| Field or button | Purpose |
| --- | --- |
| **Host or IP address** | The Mac's local network address. Use IPv4 for the verified connection configuration. |
| **macOS user name** | The name of the authorized account on the Mac. |
| **Password** | The password of that macOS account. |
| **Connect** | Starts a remote desktop session. |
| **Forget pinned host key** | Removes the saved identity fingerprint for the address currently entered. See [section 13](#13-security-and-privacy). |

Enter all three fields. The **Connect** button is enabled only when none is empty.

Tap **Connect**. If iOS or iPadOS asks for permission to access the local network, allow it.

Vicinia remembers the last host address and user name you entered when connecting. It does not save your password for subsequent logins, so you need to enter it again for each new connection.

### 3.2 Verify the Mac's identity

The first time you connect to a particular host address, Vicinia displays a dialog titled **Verify this Mac**. It shows a SHA-256 fingerprint representing the Mac's RSA identity key.

![The first-connection Verify this Mac dialog. The displayed fingerprint is specific to the example Mac; compare your own Mac’s fingerprint independently.](images/vicinia-startup.PNG)

*The first-connection Verify this Mac dialog. The displayed fingerprint is specific to the example Mac; compare your own Mac’s fingerprint independently.*

1. Obtain the expected fingerprint independently from the Mac or its administrator through a trusted channel.
2. Compare the entire fingerprint shown by Vicinia with the expected fingerprint. Do not rely on just its first or last characters.
3. If the fingerprints match, tap **Trust and Pin**.
4. If they differ, or you cannot establish that the connection is trustworthy, tap **Cancel**.

Vicinia does not provide a separate host-side fingerprint retrieval utility in version 2.1. If you own the Mac and choose to accept a fingerprint without independently comparing it, you are using *trust on first use* (TOFU). This remembers the identity presented during the first connection but does not independently authenticate it. Only consider this on a network you control and trust.

Once accepted, the fingerprint is saved on the current iPhone or iPad for the host address you entered. Subsequent connections to that address are checked against the saved fingerprint. If the key changes, Vicinia refuses the connection rather than silently trusting the new identity.

### 3.3 Start using the remote desktop

After successful authentication and display negotiation, the Mac's desktop appears full screen. Vicinia requests landscape orientation at startup, which is usually the most convenient layout for remote desktop work.

You can now open applications and interact with the Mac. A virtual display is negotiated for the session, so its resolution and layout may differ from those of a physical monitor attached to your Mac.

The initial session uses **Retina** display mode and **Trackpad** input mode. The on-screen keyboard is initially hidden. The **radial controls** appear when the desktop opens and hide automatically after five seconds of inactivity; see [section 4](#4-session-controls).

![The remote Mac desktop displayed on iPad, with the radial controls hidden.](images/hero-ipad.PNG)

*The remote Mac desktop displayed on iPad, with the radial controls hidden.*

## 4. Session controls

Vicinia 2.1 uses **radial immersive controls** with eight dedicated commands. The menu appears over the remote desktop and can be moved out of the way without changing the remote pointer or the desktop view. The central **X** dismisses the menu without disconnecting.

When the controls are hidden, the remote desktop occupies the full screen without a persistent Vicinia overlay.

![The eight radial commands and central dismissal button on iPad.](images/radial-menu-ipad.PNG)

*The eight radial commands and central dismissal button on iPad.*

![The same radial controls on iPhone in landscape orientation.](images/radial-menu-iphone.jpeg)

*The same radial controls on iPhone in landscape orientation.*

### 4.1 Open and dismiss the radial controls

| Action | How to do it |
| --- | --- |
| **Open the radial controls** | Double-tap anywhere on the remote desktop with two fingers. |
| **Dismiss the radial controls** | Tap the **X** in the center, tap outside the menu, or double-tap with two fingers again. |
| **Let them hide automatically** | After **five seconds of inactivity**, the radial controls disappear. |
| **Move the menu** | Drag the free area between the central X and the surrounding buttons. |
| **Use a command** | Tap the corresponding radial button. Some buttons open a submenu. |

The controls appear when a session begins. You can reopen them with the same two-finger double tap. Dismissing the controls does not change the remote resolution, the current zoom or the pointer position.

The opening gesture is handled locally by Vicinia and is not sent to the Mac. There is no reserved keyboard shortcut for opening the menu; combinations such as **⌘⇧T** remain available to the remote Mac, subject to system shortcut handling.

On your first connection, a brief onboarding hint explains the two-finger double-tap gesture.

### 4.2 Radial buttons

The buttons are arranged clockwise from the top in the following order:

| Control | Function |
| --- | --- |
| **Display** | Opens the Retina, More Space and Fit commands. |
| **Pan** | Toggles one-finger local pan. The button indicates when pan is active. |
| **Input** | Opens the Trackpad and Direct input modes. |
| **Keyboard** | Shows or hides the on-screen keyboard. |
| **Close** | Disconnects from the Mac and returns to the connection screen. |
| **Audio** | Controls remote audio playback, when available. |
| **Clipboard** | Provides manual and automatic clipboard synchronization controls, when available. |
| **Files** | Provides native file transfer controls, when available. |
| **X** (center) | Dismisses the radial controls while keeping the remote session connected. |

The positions of the eight commands remain fixed. Some commands may be unavailable, depending on session capabilities. An unavailable command does not cause the other buttons to change position.

**Close** and the central **X** serve different purposes: use **X** to continue working without the menu, or **Close** to end the connection.

### 4.3 Display and input menus

Tap **Display** to select a display mode or adjust the local view.

| Option | Function |
| --- | --- |
| **Retina** | Requests a high-density desktop with larger, more readable macOS interface elements. |
| **More Space** | Requests a desktop with more usable workspace and smaller interface elements. |
| **Fit** | Resets local zoom and viewport offset to display the complete remote desktop. |

Tap **Input** to select **Trackpad** or **Direct**. Choosing either mode, even if it is already selected, turns off Local pan without changing the local zoom or viewport offset.

![The Display menu with Retina selected, and More Space and Fit available.](images/display-menu-ipad.PNG)

*The Display menu with Retina selected, and More Space and Fit available.*

![The Input menu with Trackpad selected and Direct available.](images/input-menu-ipad.PNG)

*The Input menu with Trackpad selected and Direct available.*

See [section 5](#5-control-the-mac-with-touch-gestures) for touch input and [section 6](#6-adjust-the-remote-display) for display settings.

### 4.4 Move the radial controls

1. Show the radial controls with a two-finger double tap.
2. Place one finger in the free interior area between the central **X** and the surrounding buttons. Do not start on a button.
3. Drag the menu to a convenient position and lift your finger.

The entire menu moves together and stays within the available screen area. Moving it does not send pointer movements, clicks or scrolling to the Mac. It does not change Local pan, the input mode or the zoomed desktop view.

The inactivity timer pauses during the drag and while a submenu is open. Under normal auto-hide conditions, the five-second timeout restarts when the interaction ends. The menu's new position is temporary: the next invocation uses its usual starting position.

### 4.5 Escape key and diagnostic overlays

There are no separate **Esc** or **HUD** buttons in the release radial controls. Use **Esc** on the keyboard accessory bar or a compatible physical keyboard. Developer-only diagnostic overlays are not part of the release interface.

### 4.6 Accessibility

- With VoiceOver, the remote desktop is presented as **Remote Mac desktop**. Use the available session-control accessibility actions to show or dismiss the menu.
- The eight commands have separate targets, and **Pan** indicates its active state. **X** dismisses the menu without ending the connection.
- The menu adapts to the available space and system accessibility text size. Labels may become tighter in unusually small windows.
- The controls respect device safe areas. Reduce Motion and other system accessibility settings can affect presentation and auto-hide behavior.

## 5. Control the Mac with touch gestures

Vicinia offers two input modes. Choose the one best suited to the task under **Input** in the radial controls. Turn off **Pan** (Local pan) before attempting to control the remote pointer.

### 5.1 Trackpad mode (default)

In Trackpad mode, the touchscreen behaves like a large trackpad. The pointer moves relative to your finger movements, and you can click at its current position regardless of where your finger taps the screen.

| Gesture | Action on the Mac |
| --- | --- |
| Slide one finger | Move the pointer. |
| Tap with one finger | Left-click at the current pointer position. |
| Tap twice in succession with one finger | Double-click at the current pointer position. |
| Tap with two fingers | Right-click at the current pointer position. |
| Slide two fingers vertically or horizontally | Scroll the remote content. |
| Press and hold with one finger, then move it | Prepare a drag, then press the remote left mouse button when movement begins. Lift your finger to release. |
| Pinch or spread two fingers | Zoom the local view of the desktop. |
| Double-tap with two fingers | Show or hide the radial controls. Nothing is sent to the Mac. |

A two-finger right-click is sent about a third of a second after you lift your fingers, once Vicinia can tell it apart from the two-finger double tap that shows or hides the radial controls. Neither tap of that double tap reaches the Mac.

For example, to open a folder in Finder, move the pointer over the folder and double-tap. To show its contextual menu, place the pointer over the folder and tap with two fingers.

Slow finger movements allow precise pointer placement. Faster strokes move the pointer farther through pointer acceleration. A long press prepares a drag; lifting without moving clicks instead. A high-contrast pointer indicator helps identify the drag state. Some Mac actions that require a stationary held button may behave differently.

Trackpad mode is useful for selecting small controls on an iPhone or for keeping the pointer visible rather than covering the target with your finger.

### 5.2 Direct mode

In Direct mode, your touch position corresponds to a location on the remote desktop, rather than moving the pointer relative to its previous location.

| Gesture | Action on the Mac |
| --- | --- |
| Tap an item | Move the pointer to that location and left-click. |
| Tap an item twice in succession | Double-click the item. |
| Tap with two fingers | Right-click at the gesture location. |
| Drag with one finger | Perform a left-button drag on the remote desktop. |
| Press and hold, then move your finger | Hold the left mouse button and drag. Lift your finger to release. |
| Slide two fingers vertically or horizontally | Scroll the remote content. |
| Pinch or spread two fingers | Zoom the local view of the desktop. |
| Double-tap with two fingers | Show or hide the radial controls. Nothing is sent to the Mac. |

A one-finger drag in Direct mode is not a scrolling gesture: it can select text, move an item or drag a window. Use two fingers when you intend to scroll.

Once a Direct-mode drag begins, adding a second finger does not turn it into a pinch. The pointer indicator may be hidden under your finger.

Direct mode is convenient for tapping larger controls, selecting objects and moving windows.

### 5.3 Drag files or windows within the Mac

You can move items entirely within the remote Mac:

1. In Trackpad mode, move the pointer over the item. Press and hold briefly until the left-button drag begins, then move your finger.
2. In Direct mode, touch and drag the item directly.
3. Lift your finger to release it at the destination.

This performs a normal macOS drag operation. Dragging alone does not transfer a file between devices. For native file copy, use the explicit Copy action described in [section 11](#11-transfer-files).

### 5.4 Scroll through remote content

Slide two fingers vertically, horizontally or diagonally to scroll. When native HPSS precision scrolling is available, a quick two-finger flick can continue scrolling after you lift your fingers. Vicinia uses a fallback scrolling path on connections without precision scrolling support.

Some two-finger movements can be interpreted as zoom rather than scroll, or vice versa. Lift your fingers and begin a new gesture if necessary.

## 6. Adjust the remote display

### 6.1 Retina and More Space

| Display mode | Best for | Effect |
| --- | --- | --- |
| **Retina** (default) | Reading, browsing and everyday use | Uses a high-density 2× desktop with larger macOS interface elements. |
| **More Space** | Multiple windows and applications requiring more room | Uses a 1× desktop with more logical workspace and smaller interface elements. |

To switch modes:

1. Show the radial controls with a two-finger double tap, then tap **Display**.
2. In the Display menu, select **Retina** or **More Space**.
3. Wait for the Mac to update the remote display.

During renegotiation, Vicinia may show **Updating display… Last complete desktop retained**. The old image remains visible while the new display becomes ready; wait before attempting further input.

The exact remote resolution depends on the available display area and the Mac's supported limits. A proportional fit may be used when the requested dimensions exceed those limits. The [desktop screenshot in section 3.3](#33-start-using-the-remote-desktop) shows the default Retina view. The following screenshot shows More Space selected, with multiple Mac windows visible.

![More Space provides additional logical workspace for multiple Mac windows; the Display menu shows the selected mode.](images/more-space-ipad.PNG)

*More Space provides additional logical workspace for multiple Mac windows; the Display menu shows the selected mode.*

### 6.2 Zoom in and out

Place two fingers on the desktop and spread them apart to zoom in. Pinch them together to zoom out.

The area between your fingers acts as the zoom anchor, and moving the two fingers together during a pinch lets you reposition the magnified view. Where the desktop reaches its boundaries, movement is constrained so the view remains usable.

Adding a third finger pauses a recognized pinch; lifting it allows zooming to resume without a jump. If an asymmetric pinch does not work in Direct mode, try Trackpad mode and place the stationary finger first, or place both fingers together before moving one.

Local magnification ranges from the fitted view up to 4× that view. Zooming does not change the actual remote desktop resolution or the zoom level of the application running on your Mac.

### 6.3 Pan the zoomed view

1. Zoom in until part of the remote desktop extends beyond your screen.
2. Open the radial controls and tap **Pan** to enable Local pan.
3. Drag one finger across the screen to reveal a different part of the desktop.
4. Tap **Pan** again to disable Local pan, or explicitly select **Trackpad** or **Direct** from **Input**.

While local pan is enabled, pointing gestures and mouse or Pencil input to the Mac are suppressed. This helps you reposition the view without accidentally clicking or dragging something on the Mac. Keyboard input is separate.

### 6.4 Return to the full desktop

Open the radial controls and tap **Display → Fit** to remove local magnification and return to the complete desktop view. Fit does not change the selected display mode and does not automatically turn off Local pan.

### 6.5 Change orientation

Rotate your iPhone or iPad between landscape and portrait as needed. Vicinia adapts the remote display to the available viewport, subject to system orientation restrictions and the Mac's display limits.

A display update may briefly interrupt remote input. If the desktop looks unexpectedly cropped, tap **Display → Fit**. Landscape is recommended for applications designed for a wide desktop.

Showing or hiding the software keyboard does not itself request a new remote resolution.

### 6.6 Desktop updates and cursor responsiveness

Vicinia can update the pointer independently of incoming desktop pictures. A static desktop may not need frequent new pictures, even while the pointer moves. When the stream provides reliable end-of-update information, Vicinia presents the parts of a desktop update together rather than displaying incomplete portions separately.

These improvements do not eliminate every rendering artifact. In particular, horizontal stripe artifacts can still occur on the Mac lock screen.

## 7. Use the keyboard

### 7.1 On-screen keyboard

1. Click or tap an editable field in a Mac application.
2. Open the radial controls and tap **Keyboard**.
3. Enter text using the iPhone or iPad keyboard.
4. To dismiss it, tap the hide button at the right end of the keyboard accessory bar or turn off **Keyboard** from the radial controls.

The on-screen keyboard supports basic ASCII text (English letters, numbers and standard punctuation), Return and Backspace. Vicinia disables automatic correction, capitalization and smart punctuation for remote text entry.

The keyboard accessory bar above the system keyboard adds Esc, Tab, the Mac modifiers, symbols, function keys and arrow keys. See [section 7.2](#72-keyboard-accessory-bar).

The virtual keyboard is intended for basic text entry. Accented characters, emoji, non-Latin text, dictation and input methods are not supported as a complete remote text-entry solution. The actual characters produced by key events can also depend on the Mac's active keyboard layout.

### 7.2 Keyboard accessory bar

**New in version 2.1.** This accessory bar replaces the smaller bar of Vicinia 2.0, which offered only Esc, a few symbols and the hide button.

The accessory bar appears directly above the iPhone or iPad keyboard whenever the keyboard is open, and disappears with it. It adds the Mac keys that the system keyboard does not provide. The system keyboard itself is unchanged: type letters, numbers, punctuation, Return and Backspace on it as before. Open and dismiss the keyboard as described in [section 7.1](#71-on-screen-keyboard).

#### iPad: full bar with expandable panels

On iPad, all the keys share one row, in five groups from left to right:

| Group | Keys |
| --- | --- |
| Keys | **Esc** and **Tab** (⇥). |
| Modifiers | Control (⌃), Option (⌥), Shift (⇧) and Command (⌘). |
| Panels | **#+=** (Symbols) and **F1…** (Function Keys). |
| Arrows | ←, ↑, ↓ and →. |
| Keyboard | Hide keyboard (keyboard icon). |

![The keyboard accessory bar above the iPad keyboard, over a remote Xcode editor.](images/keyboard-ipad.png)

*The keyboard accessory bar on iPad: Esc and Tab, the four modifiers, the Symbols and Functions buttons, the arrow keys and the hide button.*

Tap **#+=** or **F1…** to expand a panel above the row:

- **Symbols** adds one row: `@` `#` `[` `]` `{` `}` `\` `|` `~` `` ` `` `<` `>`.
- **Functions** adds two rows: F1 to F12, then Home, End, Page Up, Page Down and Forward Delete (⌦). Forward Delete deletes the character after the insertion point; Backspace on the system keyboard deletes the one before it.

Tap the same button again to close the panel, or tap the other button to switch panels. Only one panel is open at a time, and the button of the open panel is shown inverted. On iPad, an open panel stays open while you type and use its keys.

![The Symbols panel expanded above the accessory bar on iPad.](images/keyboard-ipad-symbols.png)

*The Symbols panel, open above the bar. The **#+=** button is shown inverted.*

![The Functions panel expanded above the accessory bar on iPad.](images/keyboard-ipad-functions.png)

*The Functions panel: F1 to F12, then Home, End, Page Up, Page Down and Forward Delete. The **F1…** button is shown inverted.*

#### iPhone: compact bar with popups

On iPhone, the bar is a single row: **Esc**, **Tab** and the four modifiers, followed by **Arrow Keys** (four-arrow icon), **#+=**, **F1…** and hide keyboard. The arrows, symbols and function keys open in a popup above the row:

- The arrows popup stays open while you use it, so you can press arrows repeatedly. Tap **Arrow Keys** again to close it.
- The **Symbols** and **Functions** popups close after you use one of their keys.
- Opening another popup replaces the one that is open.

On narrow screens, a popup can use more than one row. The keys of the main row always stay on one row.

The bar follows the available width, not the device model. On iPad, Vicinia uses the compact bar when its window is too narrow for the full one, for example when it shares the screen with another app.

#### Panels and keyboard changes

- Each time you open the keyboard, the bar starts with no panel open. Hiding the keyboard closes any open panel.
- Rotating the device or resizing Vicinia's window keeps an open panel as long as the bar keeps the same layout. When the bar switches between the full and the compact layout, the panel closes.
- Opening, closing or switching panels sends nothing to the Mac and does not change the remote display resolution.

#### One-shot and locked modifiers

Each modifier key has three states:

| State | How to set it | Appearance | Effect |
| --- | --- | --- | --- |
| Off | Tap an active modifier. | Plain key. | No effect. |
| One-shot | Tap an inactive modifier. | Blue. | Applies to the next action, then turns off. |
| Locked | Touch and hold the modifier for about half a second. | Blue, with a lock. | Applies to every action until you tap it again. |

A one-shot modifier applies to your next action on the Mac: a character typed on the system keyboard, a key on the accessory bar, a click or a drag. It turns off when that action ends; for a click or drag, that is when you lift your finger. Moving the pointer and using Vicinia's own controls, such as panels or the radial controls, do not use it.

A locked modifier is held down on the Mac from the moment you lock it until you tap it again. Use it for several shortcuts in a row, for selecting several items or for repeated drags.

When you type text with a one-shot modifier active, it applies to the first character only. A locked modifier applies to every character until you unlock it. While Shift is active, letters are sent as capitals.

#### Combine modifiers

Modifiers are independent, and you can tap or lock several of them together. For example, to redo with ⇧⌘Z:

1. Tap **⇧** and **⌘**. Both turn blue.
2. Type `z` on the system keyboard.
3. The Mac receives ⇧⌘Z, and both modifiers turn off.

You can also mix states. For example, lock **⌘** and tap **⇧**: Shift applies to the next action only, while Command stays locked.

#### Keyboard shortcuts

| Shortcut | How to enter it | Typical action on the Mac |
| --- | --- | --- |
| `⌘C`, `⌘V`, `⌘X` | Tap ⌘, then type `c`, `v` or `x`. | Copy, paste or cut within the Mac. |
| `⌘A`, `⌘S` | Tap ⌘, then type `a` or `s`. | Select all, save. |
| `⌘Z`, `⇧⌘Z` | Tap ⌘ (and ⇧ for redo), then type `z`. | Undo, redo. |
| `⌘Tab` | Lock ⌘, tap **Tab** until the app you want is selected, then tap ⌘ to unlock it. | Switch applications. |
| `⌘Space` | Tap ⌘, then tap the space bar. | Open Spotlight. |
| `⌃C` | Tap ⌃, then type `c`. | Interrupt a command in Terminal. |
| `⌥←`, `⌥→` | Tap ⌥, then an arrow. | Move the insertion point by word. |
| `⌘←`, `⌘→` | Tap ⌘, then an arrow. | Move to the start or end of the line. |
| `⇧` + arrow | Tap or lock ⇧, then use the arrows. | Extend the selection. |

The accessory bar sends these keys to the Mac directly, so iPhone and iPad do not intercept them. The result of each shortcut depends on the Mac application and its keyboard layout.

#### Modified clicks, selections and drags

Accessory modifiers also apply to clicks and drags made with the touch gestures of Trackpad and Direct modes ([section 5](#5-control-the-mac-with-touch-gestures)). There are no separate click or drag buttons.

| Action | Steps | Typical result in Finder |
| --- | --- | --- |
| Command-click | Tap ⌘, then click an item. | Adds the item to the selection or removes it. |
| Shift-click | Tap ⇧, then click another item. | Selects the range between the two items, in list view. |
| Control-click | Tap ⌃, then click an item. | Shows the contextual menu. |
| Option-drag | Tap ⌥, then drag an item to another folder. | Copies the item. See below. |

To select several separate items, lock ⌘, click each item, then tap ⌘ to unlock it.

A one-shot modifier stays active for the whole click or drag, until you lift your finger, and then turns off. A locked modifier stays active across clicks and drags.

#### Copy a file in Finder with Option-drag

In Finder, dragging a file to another folder on the same disk moves it. Holding Option while dragging copies it instead:

1. Tap **⌥**. To make several copies in a row, lock it instead.
2. Drag the file to the destination folder with the drag gesture of your input mode ([section 5.3](#53-drag-files-or-windows-within-the-mac)).
3. Lift your finger at the destination. Finder copies the file and leaves the original in place.
4. A one-shot ⌥ turns off when the drag ends. A locked ⌥ stays on until you tap it.

#### Arrow keys and repetition

Tap an arrow to move one step. Touch and hold an arrow to repeat it: after about half a second, it repeats about 15 times per second until you lift your finger. A one-shot modifier applies to every repetition and turns off when you lift your finger. For example, tap **⇧**, then hold **→** to extend the selection one character at a time for as long as you hold the arrow.

On iPhone, open **Arrow Keys** first. With VoiceOver, activating an arrow sends a single keystroke.

#### When modifiers turn off

Accessory modifiers turn off, and an arrow that is repeating stops:

- When you hide the keyboard, with the hide button or with **Keyboard** in the radial controls. Keys held on a physical keyboard are not affected.
- When Vicinia loses focus: for example, when you switch to another app, lock the device or a system alert appears.
- When you rotate the device, resize Vicinia's window, change the input mode or turn **Pan** on or off.
- When the session ends, or when Vicinia recovers input after an [input recovery notice](#74-input-recovery-notices).

In all these cases except hiding the keyboard, Vicinia also releases every key and mouse button that it holds on the Mac. Nothing is replayed afterwards: set the modifiers again if you still need them.

#### Accessibility

- With VoiceOver, each modifier reports its state: **Off**, **Next action** or **Locked**. Activate it to switch between off and one-shot, or use its **Lock** or **Unlock** action.
- A locked modifier shows a lock as well as a color, so you can tell it apart from a one-shot modifier without relying on color.
- The keys support the Large Content Viewer: with an accessibility text size, holding a key shows it enlarged. Holding a modifier also locks it.

#### Accessory bar limitations

- The bar has no Fn or Globe key. **F1…** opens the function keys F1–F12; it is not the Fn key.
- Text entry remains limited to the ASCII characters described in [section 7.1](#71-on-screen-keyboard).
- The bar was checked on iPad and iPhone with a Mac running macOS 27.2.1. Other macOS releases may interpret keys differently.
- Modifiers combined with a physical mouse, a physical trackpad or Apple Pencil have not been checked.

### 7.3 Physical keyboard

Pair or attach a compatible keyboard to your iPhone or iPad using the normal iOS or iPadOS procedure. Then open a Vicinia session and type into the remote application.

The implemented physical keyboard input includes:

- Basic ASCII characters.
- Return, Escape, Backspace and Tab.
- Arrow keys.
- Command, Option, Control and Shift modifiers.

Vicinia 2.1 sends the Option key of a physical keyboard as the key that macOS reads as Option. In Vicinia 2.0, it reaches a Mac running macOS 27.2.1 as Command. This correction has automated test coverage but has not yet been checked with a physical keyboard, and neither has the use of a physical keyboard together with the accessory bar of [section 7.2](#72-keyboard-accessory-bar).

Common Mac shortcuts include:

| Shortcut | Typical action on the Mac |
| --- | --- |
| `⌘C` | Copy within the Mac. |
| `⌘V` | Paste within the Mac. |
| `⌘Z` | Undo. |
| `⌘A` | Select all. |
| `⌘S` | Save. |
| `⌘F` | Find. |

These are macOS shortcut examples, not a guarantee that every combination is delivered by every keyboard. The local operating system may intercept certain shortcuts, and layout differences can affect the received characters.

Vicinia does not reserve a keyboard shortcut to open the radial menu. Combinations such as **⌘⇧T** can be passed to the Mac if the local operating system does not intercept them.

Copying and pasting within the remote Mac uses the Mac's clipboard. To copy supported text or images between the Mac and your iPhone or iPad, use the clipboard controls described in [section 10](#10-use-the-shared-clipboard).

Held physical keyboard modifiers remain active through ordinary touch releases and gesture transitions. Losing focus or disconnecting can still release held input.

### 7.4 Input recovery notices

If input accumulates faster than it can be sent, Vicinia can discard pending input to recover safely. You may see one of these notices:

- **Pending input was discarded. Recovering input…** — Wait; remote input is temporarily unavailable.
- **Pending input was discarded. Input is available again.** — Check what the Mac actually received before continuing.

Discarded actions are not automatically replayed. Inspect the document, text field or application, then repeat only the missing input. Avoid blindly repeating a potentially destructive command. If recovery does not complete, use **Close** and reconnect.

## 8. Use a mouse, trackpad or Apple Pencil

### 8.1 Physical mouse or trackpad

A compatible mouse or trackpad can make desktop tasks easier, especially when used with an iPad and physical keyboard.

1. Connect the accessory to your iPhone or iPad through the system's Bluetooth settings or a supported wired connection.
2. Open a Vicinia session.
3. Ensure Local pan (**Pan**) is disabled.
4. Move the pointer, click, drag or scroll using the accessory.

Vicinia implements relative pointer input when the system grants pointer lock, and position-based input when appropriate. Primary, secondary and middle mouse buttons and scrolling are supported by the input implementation, subject to device and accessory compatibility.

While the radial controls are hidden, Vicinia asks iPadOS to lock the pointer to the session, so that its movement goes to the Mac as relative motion. While the radial controls are visible, the pointer is released: it appears on the screen and can click the radial controls. Clicking the desktop then works with the pointer's position and dismisses the radial controls; the pointer returns to the Mac when the controls hide, after you release any mouse button you are holding. iPadOS decides whether a lock is granted (for example, not in every window arrangement).

To use the radial controls with a mouse or trackpad, show them with a two-finger double tap on the screen. Changing pointer lock releases any held mouse buttons on the Mac without releasing held keyboard keys. If the app loses focus, both keyboard keys and mouse buttons are released to prevent stuck input. A pointer lock may also be released when the app loses focus; this is not necessarily a connection failure.

### 8.2 Apple Pencil (iPad only)

On a compatible iPad, Apple Pencil is designed to provide direct pointer positioning and basic left-button interaction:

- Touch the desktop with the Pencil to position the pointer and press the left button.
- Move the Pencil while in contact to drag.
- Lift the Pencil to release the button.

Disable Local pan before using the Pencil. This is basic pointer input, not a graphics-tablet integration with pressure, tilt or advanced Pencil gestures. Physical mouse, trackpad and Apple Pencil behavior, including pointer-lock transitions with external pointing devices, remains unverified for the changes in version 2.0.

## 9. Listen to Mac audio

Vicinia can play audio from the remote Mac alongside the desktop picture. The audio path uses the native HPSS AAC-ELD stream and synchronizes playback with video.

### 9.1 Enable or mute audio

1. Connect to your Mac and show the radial controls.
2. Tap **Audio**, if available.
3. Select **Play Mac Audio** to enable playback or **Mute** to mute it locally.
4. Play a sound or video on the Mac and adjust the listening volume on your iPhone or iPad.

Muting playback in Vicinia controls what you hear on your device. It is not a substitute for changing the Mac application's own audio settings.

![The Audio menu with Mac Audio playing, and Mute and Play Mac Audio controls.](images/audio-ipad.PNG)

*The Audio menu with Mac Audio playing, and Mute and Play Mac Audio controls.*

### 9.2 Use headphones or change the output

Use the normal iOS or iPadOS audio output controls to choose your headphones or speakers. If you connect or disconnect headphones, check the selected output and volume before continuing.

Audio depends on the capabilities negotiated for the session. If the Audio command is unavailable, the current session does not expose that control. A microphone input path from the iPhone or iPad to the Mac is not described as a supported feature in this release.

If audio is missing or out of sync, see [section 14.4](#144-audio-and-clipboard-problems).

## 10. Use the shared clipboard

Vicinia can copy supported clipboard contents in both directions. You can transfer the clipboard manually or opt in to automatic synchronization.

This is separate from using Copy and Paste inside the remote Mac, which continues to work normally.

### 10.1 Supported clipboard contents

| Content | Support |
| --- | --- |
| Plain text | Supported, including Unicode text. |
| Web URLs | Supported. |
| Rich text and HTML | Supported within format and payload limits; appearance may vary between applications. |
| Images | Supported within payload and image dimension limits. |

Clipboard synchronization is not a general file transfer mechanism. Use [native file transfer](#11-transfer-files) for regular files. Unsupported or oversized clipboard contents may not transfer.

### 10.2 Copy from your iPhone or iPad to the Mac

1. Copy the text, URL or image in a local application on your iPhone or iPad.
2. Return to the active Vicinia session, or reconnect if the session has ended.
3. Show the radial controls and tap **Clipboard**.
4. Tap **Send Clipboard to Mac…** to send the local clipboard to the Mac.
5. Paste the content in the desired Mac application.

If iOS or iPadOS asks for permission to paste from another application, allow it only if you intend to share that content. If you deny access, Vicinia must respect that decision. Use the manual send action again when you are ready to grant permission.

### 10.3 Copy from the Mac to your iPhone or iPad

1. Select the desired content on the Mac and copy it using the Mac application's Copy command or **⌘C**.
2. Open **Clipboard** in the radial controls.
3. Tap **Get Mac Clipboard** to retrieve the Mac's clipboard.
4. Paste into the intended application on your iPhone or iPad.

Copying may replace the existing clipboard on the receiving device. Check the content before pasting, particularly when working with private or important data.

![The Clipboard menu with automatic synchronization, Get Mac Clipboard and Send Clipboard to Mac… actions.](images/clipboard-ipad.PNG)

*The Clipboard menu with automatic synchronization, Get Mac Clipboard and Send Clipboard to Mac… actions.*

### 10.4 Automatic synchronization

Open **Clipboard** and enable **Sync Automatically** if you want supported clipboard changes to be shared during the active session. Automatic synchronization is opt-in. It operates while Vicinia is in the foreground and has the necessary authorization.

Turn it off when you do not want clipboard contents shared automatically, for example when copying passwords, personal information or other confidential data. Switching apps or disconnecting does not provide a continuous background clipboard service.

If a permission or timeout notice still refers to **Options**, use **Clipboard** in the radial menu for the manual send action.

### 10.5 Clipboard limitations

Not every application accepts every clipboard format. If formatted text or an image does not paste as expected, try plain text, a smaller image or native file transfer as appropriate.

The HPSS clipboard exchange does not provide a confirmed request/reply correlation mechanism. In some circumstances a late reply from the Mac may replace the local clipboard with older remote content. If this happens, copy the desired content again and check it before pasting. See the [HPSS protocol documentation](../HPSS_PROTOCOL.md) for technical details.

## 11. Transfer files

Vicinia copies regular files between your iPhone or iPad and the Mac through the native macOS Screen Sharing service. No additional Mac agent is required.

### 11.1 Send files to the Mac

1. Open a session and show the radial controls.
2. Tap **Files → Send Files to Mac Desktop…**.
3. Select one or more files using the system document picker.
4. Confirm the selection in the picker to begin the transfer.
5. Open **Files → Transfers** to check progress and the reported result.
6. Locate the received files on the remote Mac desktop.

The Mac handles upload name conflicts. Vicinia displays the outcome reported by the Mac; do not assume that a same-named file has been replaced.

![The Files menu. Choose Send Files to Mac Desktop… to open the system document picker, or Transfers to view transfer results.](images/file-transfer-ipad.PNG)

*The Files menu. Choose Send Files to Mac Desktop… to open the system document picker, or Transfers to view transfer results.*

### 11.2 Copy files from the Mac to your device

1. In the remote Finder, select one or more regular files.
2. Begin a normal Finder drag using Trackpad or Direct mode. For Trackpad mode, press and hold, then move your finger to begin the drag.
3. Release the drag and use the explicit **Copy** action offered by Vicinia.
4. Wait for the transfer to complete. Use **Files → Transfers** to monitor it.
5. Open Apple's Files app on your iPhone or iPad and navigate to **On My iPad** or **On My iPhone → Vicinia → Download**.

The completed downloads are stored locally. You can subsequently open them, move them or share them using the normal Files app.

A Finder drag by itself does not copy files to your device. Use the explicit Copy action to start the transfer. There is no continuous drag-and-drop between the remote desktop and other local apps.

![After a remote Finder drag, the explicit Copy action offers to copy the selected file to iPad.](images/file-copy-from-mac-ipad.PNG)

*After a remote Finder drag, the explicit Copy action offers to copy the selected file to iPad.*

### 11.3 Monitor or cancel a transfer

Open **Files → Transfers** to view transfer progress, results or cancel a transfer.

Keep the session connected and Vicinia in the foreground until the transfer has completed. Transfers have no resume feature; if a transfer is interrupted, check its reported result and start a new transfer if necessary.

![The Transfers panel reporting a completed download and its location in Files.](images/transfers-ipad.PNG)

*The Transfers panel reporting a completed download and its location in Files.*

### 11.4 Resolve a local file name conflict

If a downloaded file has the same name as an existing local file, choose the appropriate action:

| Option | Effect |
| --- | --- |
| **Keep Both** | Keep the existing file and save the incoming file separately. |
| **Don't Save** | Do not save the conflicting incoming file. |
| **Replace** | Replace the existing file with the incoming file. |

Choose Replace only when you intend to overwrite the existing file. These choices concern local downloads; the Mac handles conflicts for files sent to it.

### 11.5 Supported files and limitations

- Regular files, including large files, are streamed during the active session.
- Folders, packages and symbolic links are excluded. If appropriate, create an archive on the source device and transfer that regular archive file instead.
- There is no interrupted-transfer resume.
- Check the transfer result before relying on the destination file or deleting the original.
- Physical transfer checks on iPad have included repeated downloads. Physical end-to-end file checksum and session-interruption checks remain outstanding.

If a transfer fails, keep the original file and check the connection, available storage, file type and transfer result before trying again.

## 12. End or resume a session

### 12.1 Disconnect

Show the radial controls with a two-finger double tap, then tap or click **Close** (the red button). Vicinia ends the connection and returns to the home screen.

Closing Vicinia's session is not the same as logging out of macOS, quitting Mac applications or shutting down the Mac. Save your work in the remote application and take any additional steps required to secure the Mac before disconnecting.

### 12.2 Reconnect

If the connection ends, you may see **Session ended** or **Session failed**, together with a status message.

1. Tap **Close**.
2. Check that the Mac is available and the local network is working.
3. Enter your macOS password again in the connection form.
4. Tap **Connect**.

The previously entered host and user name remain available. A matching pinned identity does not require another first-use trust decision.

### 12.3 Network interruptions and app switching

Vicinia can recover from certain temporary media or display interruptions. During recovery, the displayed desktop may not reflect the Mac's current state.

If no new picture arrives, Vicinia may show a message indicating how long it has been waiting. The media watchdog is configured to end the session after 10 seconds without media; this is not a guarantee that all types of connection failure are detected within 10 seconds.

Keep Vicinia in the foreground during important operations, including file transfers and clipboard synchronization. Switching apps, locking your device or losing the network may interrupt or end the session. Advanced automatic reconnection and continuous background operation are not available in version 2.1. If necessary, reconnect manually. An interrupted file transfer cannot be resumed automatically; check its result and start a new transfer if needed.

## 13. Security and privacy

### 13.1 How the connection is protected

Vicinia uses protected macOS account authentication, an encrypted control channel and encrypted media transport. It checks the Mac's identity against the fingerprint you have pinned for that address.

No Vicinia account or cloud relay is required. Use only Macs you own or have explicit permission to access. The app is intended for a trusted local network; do not treat encryption or first-use trust as a substitute for verifying the host's identity.

### 13.2 What Vicinia remembers

| Information | Behavior |
| --- | --- |
| Host address | The last entered address is remembered locally. |
| macOS user name | The last entered user name is remembered locally. |
| Password | Not retained for future logins; the password field is cleared when a connection is started. |
| Host identity fingerprint | Stored in the device's Keychain for the entered host address. It is not a saved password. |

There is no saved connection-profile list, automatic password login or Face ID-based connection unlocking in version 2.1.

### 13.3 What to do if the Mac's identity changes

A changed fingerprint may result from a legitimate Mac reconfiguration, an address being assigned to another computer or an attempted impersonation.

**Do not automatically remove a saved key after a mismatch.** First verify that the new key belongs to the Mac you intend to control.

Once you have independently confirmed a legitimate change:

1. Return to the Vicinia home screen.
2. Enter the exact host address whose key you want to remove.
3. Tap **Forget pinned host key**.
4. Check that the removal confirmation appears.
5. Enter your credentials and tap **Connect**.
6. Verify the new fingerprint and tap **Trust and Pin** only if it is correct.

Pins are associated with the host string entered in the connection form. Using a different address or host name for the same Mac may therefore require a new trust decision.

### 13.4 Clipboard and files

Manual clipboard synchronization sends or retrieves the contents you select. Automatic synchronization is optional; enable it only when you want to share clipboard changes with the connected Mac. The local operating system may ask for permission before Vicinia reads content copied from another app.

Received files are stored locally in the Vicinia Download folder. They remain your responsibility after disconnecting. Use Files to manage or remove them.

### 13.5 Recommended precautions

- Use a trusted home or office network.
- Restrict Screen Sharing access to the macOS accounts that need it.
- Do not forward Screen Sharing ports from your router to the public Internet.
- Do not disable your firewall or weaken authentication to solve a connection issue.
- Save your work and close the remote session when you finish.
- Do not share your password or unredacted diagnostic screenshots.

## 14. Troubleshooting

### 14.1 Connection problems

| Symptom | What to try |
| --- | --- |
| **Connect** is disabled. | Complete the host, user name and password fields. |
| The Mac cannot be reached. | Check that it is awake, Screen Sharing is enabled, both devices are on a reachable local network, and the IPv4 address is current. Avoid isolated guest Wi-Fi networks. |
| Local network permission was denied. | On the iPhone or iPad, open **Settings → Privacy & Security → Local Network** and enable access for Vicinia if it is listed. |
| Authentication fails. | Check your macOS short user name and password. Confirm that the account is allowed to use Screen Sharing. The password is not a separate VNC password. |
| **Verify this Mac** appears again. | Check whether you changed the address or removed the pin. Verify the complete fingerprint before accepting it. |
| The connection reports a changed host key. | Stop and investigate. Follow [section 13.3](#133-what-to-do-if-the-macs-identity-changes) only after confirming the new identity. |
| A host name or IPv6 address does not work. | Try the Mac's local IPv4 address instead. The form accepts host names, but live host-name and IPv6 connectivity have not been verified for this release. |
| The session fails during video or display setup. | Confirm the Mac and mobile device meet the requirements. Vicinia does not fall back to standard VNC when HPSS or its required video path is unavailable. |

### 14.2 Display and performance problems

| Symptom | What to try |
| --- | --- |
| Text or controls are too small. | Select **Display → Retina** or pinch to zoom in. |
| There is not enough desktop space. | Select **Display → More Space** and consider using landscape orientation. |
| Part of the desktop is outside the screen. | Tap **Display → Fit**, or enable Local pan to move around the zoomed view. |
| The desktop shows **Updating display…**. | Wait for the new display to become ready before interacting. |
| The picture is frozen or a media warning appears. | Wait briefly, check Wi-Fi and the Mac's network connection, and reconnect if the session ends or remains unusable. |
| Pointer or video feels slow. | Improve Wi-Fi signal, reduce competing network traffic, use Ethernet on the Mac if possible, and try **Display → Retina** or **Display → Fit** for easier interaction. Performance depends on the device, network and workload. |
| The radial controls are not visible. | Double-tap anywhere on the desktop with two fingers. With VoiceOver, use the available session-control accessibility action. |
| The radial controls cover part of the desktop. | Drag the free interior of the menu to move it, wait for auto-hide, tap the central **X**, tap outside the menu, or use a two-finger double tap. |

### 14.3 Input problems

| Symptom | What to try |
| --- | --- |
| Finger movements reposition the image instead of moving the pointer. | Tap **Pan** to turn Local pan off, or select an input mode from **Input**. |
| Touching a control clicks elsewhere. | Check the input mode. Use **Direct** for position-based touch or move the pointer first in **Trackpad** mode. |
| A one-finger swipe selects or drags items. | This is normal in Direct mode. Scroll with two fingers, or switch to Trackpad mode. |
| The on-screen keyboard is missing. | Tap **Keyboard** in the radial controls and select an editable field on the Mac. Check whether a physical keyboard is connected. |
| A symbol, accent or shortcut does not work. | Check the Mac's keyboard layout. Use the accessory symbols or a physical keyboard where appropriate. Full Unicode entry is not supported. For shortcuts, use the modifiers of the accessory bar ([section 7.2](#72-keyboard-accessory-bar)). |
| A shortcut or click includes an unexpected modifier. | Check the accessory bar: a blue modifier is active, and one with a lock stays active until you tap it. Tap it to turn it off, or hide the keyboard to turn all accessory modifiers off. |
| Text or actions are missing after an input recovery notice. | Wait for input to return, inspect the result on the Mac and repeat only the missing input. |
| A two-finger right-click appears slightly later than a one-finger click. | This is expected: Vicinia waits about a third of a second to distinguish it from the two-finger double tap that shows or hides the radial controls. |
| The mouse or trackpad pointer cannot reach the radial controls. | Show the radial controls with a two-finger double tap on the screen: the pointer is released while they are visible. |
| A mouse, trackpad or Pencil is not responding. | Check its system connection, turn off Local pan, and return Vicinia to the foreground. Reconnect the session if needed. |

### 14.4 Audio and clipboard problems

| Symptom | What to try |
| --- | --- |
| No Mac audio is audible. | Check that Audio is available, playback is enabled and not muted, the Mac is producing audio, and your device has the desired output selected and sufficient volume. |
| Sound or picture is delayed. | Check the network and device audio output. If playback remains unusable, reconnect. |
| The Clipboard command is unavailable. | Check the current session capabilities. Reconnect if necessary. |
| The local paste permission was denied. | Use Clipboard's manual send action when you intend to share the local content and allow the relevant system permission if prompted. |
| Formatted text or a large image does not transfer. | Try plain text, a smaller image or native file transfer. Format and payload limits apply. |
| The local clipboard contains older remote content. | Copy the intended content again and verify it before pasting. A late remote reply may replace local clipboard content. |
| A notice mentions Options. | Open **Clipboard** in the radial controls. |

### 14.5 File transfer problems

| Symptom | What to try |
| --- | --- |
| Files is unavailable. | Check whether the session exposes native file transfer. |
| A selected item cannot be sent. | Check that it is a supported regular file, not a folder, package or symbolic link. |
| Dragging in Finder does not download the file. | Release the remote drag and use the explicit **Copy** action in Vicinia. |
| A download cannot be found. | Check **Files → Transfers** for its result, then look in the system Files app under **On My iPad** or **On My iPhone → Vicinia → Download**. |
| A name conflict appears. | Choose Keep Both, Don't Save or Replace, as appropriate. |
| A transfer stops or fails. | Check connectivity and free storage. Keep the original file and retry if necessary. Interrupted transfers cannot be resumed. |

### 14.6 Report a problem

When reporting an issue to the developer, include:

- Vicinia version and build, and whether you use the source release or an App Store build.
- Your iPhone or iPad model and operating system version.
- Your Mac model and macOS version.
- Whether you use Wi-Fi, Ethernet or a combination.
- The display mode and input mode in use.
- The steps that reproduce the problem and the exact error or warning shown.
- A screenshot of the error, if useful, after removing sensitive information.

Never include your macOS password. Redact private desktop content, host details and identifying information before sharing screenshots or diagnostic material publicly.

## 15. Frequently asked questions

### Do I need to install anything on my Mac?

No. Vicinia uses the native macOS Screen Sharing service on a compatible Mac.

### What changed in Vicinia 2.1?

Version 2.1 adds an adaptive keyboard accessory bar for iPad and iPhone, with one-shot and locked Mac modifiers, symbols, function keys and navigation controls. Modifiers combine for keyboard shortcuts and apply to clicks, selections and drags. Option is now sent as the key that macOS Screen Sharing reads as Option. See [section 7.2](#72-keyboard-accessory-bar).

### What changed in Vicinia 2.0?

Version 2.0 adds remote audio, manual and opt-in automatic clipboard synchronization, native bidirectional file transfer, a larger repositionable eight-command radial menu, more precise scrolling and pointer movement, improved gesture handling and more coherent desktop updates. See the [README](../../README.md) for the release overview.

### Is Vicinia a standard VNC client?

No. Vicinia 2.1 uses Apple High Performance Screen Sharing and does not provide a standard VNC fallback.

### Can I use Vicinia outside my home or office?

Version 2.1 is designed for reachable local networks. Internet access, relay services and dedicated VPN access workflows are not supported release features. Do not expose your Mac's Screen Sharing service directly to the Internet.

### Can I use my Mac while its physical display is off?

A physical monitor does not need to remain illuminated for a virtual-display session, provided the Mac and its Screen Sharing service remain awake and reachable. Behavior depends on the Mac's configuration and power state; a sleeping Mac is not guaranteed to be reachable.

### Does Vicinia support audio from the Mac?

Yes. Mac audio playback is available when supported by the session, with local mute and audio/video synchronization.

### Can I copy text from my iPhone and paste it on my Mac?

Yes. Use **Clipboard** to send supported content manually, or enable automatic synchronization if desired.

### Can I transfer files between my Mac and iPad or iPhone?

Yes. Use **Files → Send Files to Mac Desktop…** to upload files, or drag files in remote Finder and choose the explicit **Copy** action to download them. See [section 11](#11-transfer-files).

### Can I save multiple Macs or log in using Face ID?

No. Version 2.1 remembers the last address and user name and stores trusted host identities, but does not provide a connection-profile manager or biometric login with saved credentials.

### Can I use Vicinia without a physical keyboard or mouse?

Yes, for basic pointing, clicking, scrolling, dragging and text entry. The keyboard accessory bar adds modifiers, function keys and navigation keys for shortcuts and special keys ([section 7.2](#72-keyboard-accessory-bar)). For extensive editing, a physical keyboard and pointing device are still recommended.

### Can I connect to several Macs at the same time?

No. Vicinia supports one active Mac session at a time, including when multiple app windows are open. Close the current session before connecting from another window or to another Mac.

### Can I use Vicinia with Windows or Linux?

No. Vicinia is a client for compatible Macs using Apple's native High Performance Screen Sharing service.

### Is version 2.1 available on the App Store?

This manual describes the Vicinia 2.1 source release, identified by Git tag `v2.1.0`. App Store availability is separate. Check the installed version before using this manual: version 2.0 does not include the keyboard accessory bar of [section 7.2](#72-keyboard-accessory-bar).

## 16. Current limitations

Vicinia 2.1 focuses on native High Performance Screen Sharing and the core remote desktop experience. The following are not included as supported features in this version:

- Automatic Mac discovery, saved connection profiles and local desktop previews.
- Face ID login and saved passwords for remote connections.
- Continuous inter-app drag-and-drop of files, folder transfers and interrupted-transfer resume.
- Complete Unicode keyboard entry, a Fn or Globe key and full accessory-free desktop operation. Shared clipboard synchronization can transfer supported Unicode text.
- Advanced automatic reconnection, background session continuity and dedicated remote-access/VPN workflows.
- Multiple simultaneous sessions, advanced multi-display management and standard VNC fallback.
- Dedicated cloud relay services or non-Mac host support.

The following limitations apply to existing features:

- Radial labels can be tighter when the available window area is small.
- Some two-finger gestures can still be interpreted as scrolling rather than zooming, or vice versa. Asymmetric pinch gestures may not work in Direct mode.
- In Trackpad mode a long press prepares a drag without immediately pressing the remote mouse button. Actions requiring a stationary held button may behave differently.
- Horizontal stripe artifacts can still occur on the Mac lock screen. More coherent desktop updates do not resolve every lock-screen rendering issue.
- Clipboard formats and payload sizes are bounded. A late remote clipboard reply may replace local clipboard contents with older remote data.
- Physical end-to-end file checksum and session-interruption checks remain outstanding. Folders, packages and symbolic links are excluded from native transfer.
- Physical mouse, physical trackpad and Apple Pencil behavior remains unverified for the changes in 2.0, including pointer-lock transitions with external pointing devices.
- In version 2.0, the Option key of a physical keyboard reaches a Mac running macOS 27.2.1 as Command. Version 2.1 corrects this, but the correction has not yet been checked with a physical keyboard.
- The keyboard accessory bar was checked with a Mac running macOS 27.2.1; other macOS releases may interpret keys differently. Accessory modifiers have not been checked with a physical keyboard, mouse, trackpad or Apple Pencil.
- Live host-name and IPv6 connectivity, extended-session resource behavior and delivery of very long physical text-input sequences remain limited in verification.

Actual compatibility and performance may vary with hardware, network and application workload.

For protocol-level information, see the [HPSS Protocol Documentation](../HPSS_PROTOCOL.md).

---

**Vicinia 2.1** — Control your Mac from your iPhone or iPad using native High Performance Screen Sharing, repositionable radial controls, a keyboard accessory bar with Mac modifiers, remote audio, shared clipboard and native file transfer.
