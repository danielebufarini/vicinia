# Vicinia 2.2.2 — User Manual

**Application version:** 2.2.2 (tag `v2.2.2`)\
**Platforms:** iPhone and iPad  
**Language:** English

Vicinia lets you view and control your Mac from an iPhone or iPad on your local network. It uses Apple's native High Performance Screen Sharing (HPSS) service, so you do not need to install a separate Vicinia server on your Mac.

With Vicinia, you can open applications, browse files in Finder, interact with websites, edit documents and use your Mac's desktop while away from your desk. Vicinia is designed to keep the remote desktop in focus: pinch directly to zoom, bring up session controls when needed, and use the system keyboard with Mac modifiers for shortcuts, selections and drags. A physical keyboard, mouse or trackpad is optional; the available input features and their limitations are described in [sections 5–8](#5-control-the-mac-with-touch-gestures).

Version 2.2.2 types the characters of your keyboard layout, repeats a key held on a physical keyboard, shows the pointer from the start, adds **Tracking Speed**, reports file transfers in a short note and keeps Mac audio off until you turn it on ([section 7](#7-use-the-keyboard), [section 3.5](#35-manage-your-macs), [section 9](#9-listen-to-mac-audio), [section 11](#11-transfer-files)). It also corrects a rare sign-in failure.

Version 2.2.1 added an **Internet** setting for slower connections, kept sessions open during brief app switches when possible and let you send your device’s clipboard by pasting on the Mac.

Version 2.2 introduced a catalog of your Macs, with nearby discovery, optional saved passwords, large desktop previews for saved Macs and conditional reconnection when you return to Vicinia ([section 3](#3-connect-to-your-mac), [section 12](#12-end-or-resume-a-session)). It also does less work while the Mac's desktop is still ([section 6.6](#66-desktop-updates-and-cursor-responsiveness)).

Version 2.1 added an adaptive keyboard accessory bar with one-shot and locked Mac modifiers, symbols, function keys and navigation controls ([section 7.2](#72-keyboard-accessory-bar)).

Version 2.0 added remote audio, bidirectional clipboard synchronization, native file transfer and more precise desktop interaction. The **radial immersive controls** now provide eight dedicated commands, with a larger layout that can be moved locally without changing the desktop view. The two-finger double-tap gesture and five-second auto-hide behavior remain available.

This manual describes Vicinia 2.2.2. Vicinia 2.1 and earlier use a connection form instead of the catalog of [section 3](#3-connect-to-your-mac). App Store availability is separate. The keyboard accessory bar screenshots in [section 7.2](#72-keyboard-accessory-bar) show version 2.1 on iPad; the catalog screenshots in section 3 show version 2.2; the other screenshots were taken with version 2.0. See the [project README](../../README.md) for the release overview and the [Vicinia 1.1 user manual](../v1/USER_MANUAL.md) for the earlier release.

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

| Device | Operating system requirement |
| --- | --- |
| iPhone | iOS 27 or later |
| iPad | iPadOS 27 or later |

Vicinia is a universal application designed for both iPhone and iPad. There is no additional minimum processor generation or device model. The required hardware and HPSS capabilities must be available; compatibility and performance may vary by device. Vicinia 2.2.2 requires iOS or iPadOS 27 or later; the remote Mac must run macOS 27.3 or later. Checks with macOS 27.3 covered session continuity, clipboard text, video, text entry, a physical keyboard, the pointer, Tracking Speed and file transfers on one iPad Pro, within the limits of [section 16](#16-current-limitations). Physical testing during development has included an iPhone Air with A19 Pro and an iPad Pro with M5. The final radial menu and native file transfer were checked on the iPad with a Mac. The keyboard accessory bar and the original connection catalog were checked on both devices with a Mac running macOS 27.2.1; the final catalog layout, saved passwords, reconnection after leaving Vicinia and desktop pictures were checked on the iPad only. Support for every device, keyboard layout or accessory combination is not guaranteed.

A physical keyboard, mouse or trackpad is optional. The touchscreen and the keyboard accessory bar support common desktop operations, including Mac shortcuts and modified clicks and drags. Physical peripherals may be useful for extended work, and text entry has the limitations described in [section 7](#7-use-the-keyboard).

### Mac

You need:

- A Mac that supports High Performance Screen Sharing.
- macOS 27.3 or later.
- The built-in **Screen Sharing** service enabled.
- A macOS user account with permission to access Screen Sharing and its password.

### Network

Your iPhone or iPad and Mac must be able to communicate over a trusted local network. The Mac can use Ethernet or Wi-Fi, while the iPhone or iPad normally uses Wi-Fi.

Use the Mac's local IPv4 address for the most reliable connection. Vicinia is intended for local network use; direct access over the public Internet is not supported.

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

Ensure the Mac is powered on, awake and connected to the network. A sleeping or disconnected Mac may be unreachable. For extended remote use, configure its energy or battery settings appropriately. Vicinia does not provide a dedicated Wake-on-LAN feature.

## 3. Connect to your Mac

### 3.1 Open Vicinia

Launch Vicinia on your iPhone or iPad. The home screen opens on **My Macs**.

- **My Macs** lists the Macs you have saved, the most recently connected first. A spacious iPad window uses a grid with large cards; compact windows and accessibility text sizes use a list. Each saved Mac shows its name (or its address if unnamed), a desktop preview when available ([section 3.6](#36-desktop-pictures)), last connection and any connection failure. A green Bonjour indicator appears while a saved Mac is discovered nearby.
- **Nearby** is a separate tab that appears only while at least one unsaved Mac announces Screen Sharing with Bonjour. Nearby cards use the same size as saved cards and show a generic picture. A saved Mac appears only in My Macs. If no unsaved discovered Mac remains, Vicinia returns to My Macs.

![My Macs with a saved desktop preview and green Bonjour presence indicator](images/catalog-my-macs.png)

*Vicinia 2.2 on iPad: My Macs, with a large saved desktop preview.*

![My Macs empty state with the Nearby tab available](images/catalog-empty.png)

*With no saved Macs, add one manually or select Nearby.*

![Nearby tab with an unsaved discovered Mac](images/catalog-nearby.png)

*Nearby shows discovered Macs not already saved.*

The toolbar provides **Add Mac** (⌘N), **Settings** and **Help**. Search (⌘F) filters the selected tab by name or address, and saved Macs also by account.

With a hardware keyboard, press Tab to reach the lists, then use the arrow keys to move between **My Macs**, **Nearby** and the cards. Return shows the selected list or opens the selected Mac.

When Vicinia first looks for nearby Macs, iOS or iPadOS asks for permission to access the local network. Allow it: without Local Network access, Vicinia can neither find nearby Macs nor connect to Macs on your network. If access is off, a notice below My Macs explains this and offers **Open Settings**.

A Mac appears under **Nearby** only while it is seen. Being listed, or showing the green Bonjour indicator, does not mean that the Mac is online or that a connection will succeed. Nearby Macs are found only on networks that carry Bonjour between your device and the Mac; Bonjour usually does not cross routers or VPNs. Add other Macs by name or address. Vicinia looks for nearby Macs only while the home screen is shown and no session is open.

### 3.2 Add a Mac

Tap **Add Mac** and fill in:

| Field | Purpose |
| --- | --- |
| **Name** | Optional. Shown in My Macs; without a name, the address is shown. |
| **Hostname or IP address** | The Mac's host name (for example, `Studio.local`), IPv4 address or IPv6 address. A link-local IPv6 address includes its network interface, for example `fe80::1%en0`. |
| **Account name** | Optional. The macOS account to sign in with; you can also enter it when connecting. |
| **Advanced › Port** | Leave it empty for the standard Screen Sharing port, 5900. You can also include a port in the address, as `Studio.local:5901` or `[2001:db8::1]:5901`. |
| **Connection** | **Local Network**, the default, gives the best picture. Choose **Internet** for a Mac you reach through a VPN, a cellular connection or another slow or unreliable network: Vicinia then asks the Mac for a lighter picture. The choice is saved for this Mac and applies from the next connection. |
| **Settings for This Mac** | Pointer, tracking speed, display, audio and clipboard choices for this Mac; see [section 3.5](#35-manage-your-macs). |

Tap **Save**. The Mac is saved at once; you do not need to connect. The same address and account cannot be saved twice. The same address with another account is a separate saved Mac; both use the Mac's saved identity.

### 3.3 Connect

Tap a Mac in **My Macs** or choose **Connect** from its context menu. Under **Nearby**, select an unsaved Mac to connect to the address and port it announces. **Save to My Macs**, on by default, saves it under its announced name once its desktop first appears. Turn it off to connect without saving.

Enter the account name and password, then tap **Connect**. To have Vicinia remember the password for this Mac, turn on **Save Password** first ([section 3.7](#37-saved-passwords)). A saved Mac with a saved password connects without asking.

While Vicinia connects, a progress message and **Cancel** appear. **Cancel** stops the connection and returns to your Macs. Vicinia reconnects by itself only in the cases of [section 12.2](#122-reconnect).

Only one Mac session runs at a time, in all Vicinia windows. To connect from another window, close the session there first.

If the connection fails, the session panel explains why, for example that the Mac could not be reached, that the account name or password was not accepted, or that Local Network access is off, and offers a related action such as **Open Settings**. After you tap **Close**, the reason remains shown on the saved Mac until it connects again.

#### The Mac's identity

The first time Vicinia connects to a Mac at an address, it saves the identity the Mac presents, without asking you. It saves it only after the Mac has accepted your account and Vicinia has verified the Mac's sign-in proof. That first identity is not checked against anything saved before: this is *trust on first use*. If another device intercepted that first connection, Vicinia could save the wrong identity; using a local network or a VPN does not rule this out. Connect for the first time on a network you control and trust.

On every later connection to that address, the Mac must present the saved identity. If it presents another one, Vicinia stops before sending your account name or password and keeps the saved identity; see [section 13.3](#133-what-to-do-if-the-macs-identity-changes).

### 3.4 Start using the remote desktop

After successful authentication and display negotiation, the Mac's desktop appears full screen. Vicinia requests landscape orientation at startup, which is usually the most convenient layout for remote desktop work. Where the system does not rotate the window, as on the iPad Pro that was checked, the session starts in the orientation it has.

The pointer is shown from the start at the centre of the desktop, as an arrow; it takes the shape of the Mac's pointer when the Mac sends one. The first movement in Trackpad mode starts from there.

You can now open applications and interact with the Mac. A virtual display is negotiated for the session, so its resolution and layout may differ from those of a physical monitor attached to your Mac.

The session starts with the display and input modes chosen for this Mac, or in **Settings** for every Mac; without a choice, **Retina** display mode and **Trackpad** input mode. The on-screen keyboard is initially hidden. The **radial controls** appear when the desktop opens and hide automatically after five seconds of inactivity; see [section 4](#4-session-controls).

![The remote Mac desktop displayed on iPad, with the radial controls hidden.](images/hero-ipad.PNG)

*The remote Mac desktop displayed on iPad, with the radial controls hidden.*

### 3.5 Manage your Macs

Open a saved Mac's context menu, or swipe it in the list, to **Edit**, **Rename** or **Remove** it. A Mac with a saved password also offers **Forget Saved Password** in its context menu.

- **Edit** changes the name, address, port, account, connection and the settings for this Mac. If you change the address or port, the Mac at the new address is verified separately: Vicinia saves its identity the first time it connects there, and the identity saved for the old address is not moved. **Mac Identity** shows the identity saved for the address and lets you forget it; see [section 13.3](#133-what-to-do-if-the-macs-identity-changes).
- **Remove** asks for confirmation. If no other saved Mac uses the same address, the confirmation says that the Mac's saved identity is forgotten too; otherwise the identity is kept for the other saved Macs. If the change cannot be saved, nothing is removed and nothing is forgotten. A Mac cannot be removed while its session is open or still closing.

**Settings** holds the **Pointer**, **Tracking Speed**, **Display**, **Mac Audio** and **Share Clipboard** choices for every Mac. Each saved Mac uses **Default**, which follows these settings, unless you choose otherwise for that Mac. **Tracking Speed** (**Slow**, **Normal** or **Fast**) sets how far the Mac's pointer travels for a movement of your finger in Trackpad mode, or of a mouse or trackpad whose pointer is locked to the session ([section 8.1](#81-physical-mouse-or-trackpad)); **Normal** is the speed of earlier versions. It takes effect at the next connection. **Mac Audio** is off unless you turn it on: here for every Mac, for one saved Mac, or during a session. Turning Mac audio on or off, or automatic clipboard synchronization, during a session saves that choice for the Mac; changing the display or input mode during a session applies to that session only.

Saved Macs are kept on this device in a versioned file. If you return to Vicinia 2.1, it keeps the file unchanged and does not save changes to it. If the file cannot be read, Vicinia keeps it under another name, starts with an empty list and says so on the home screen. While saved Macs cannot be changed, **Add Mac** connects without saving.

### 3.6 Desktop pictures

After its first connection, a saved Mac shows a preview of its desktop in **My Macs**, also while the Mac is offline.

- Vicinia takes the picture when the Mac's desktop first appears, if it has none yet, and refreshes it when you close the session or the scene is about to become inactive. No picture is taken when the session ends on its own, goes directly into the background or the device locks.
- Pictures are kept only on this device, in a folder excluded from backups. They are not synchronized or sent anywhere.
- A picture is deleted with its Mac, and when the Mac's address, account or saved identity changes.

There is no setting to turn the pictures off. To keep them, and the rest of Vicinia, from people who can open your device, use the system's **Require Face ID** ([section 13.6](#136-require-face-id-to-open-vicinia)).

### 3.7 Saved passwords

**Save Password** appears when you connect to a saved Mac, or to a Mac you save with **Save to My Macs**. It is off by default.

1. Turn on **Save Password** and connect.
2. Vicinia saves the password after the first complete authenticated desktop appears, and uses it the next time you connect to that Mac while the password remains valid.
3. If the Mac no longer accepts the saved password, Vicinia revokes it and asks you for the password.

To revoke a saved password, choose **Forget Saved Password** in the Mac's context menu. Vicinia confirms removal only if Keychain deletion succeeds or the item is already absent. If deletion fails, it reports the failure and stops using that password. Removing a saved Mac also revokes its associated password.

Saved passwords need a device passcode. Without one, **Save Password** cannot be turned on, and Vicinia explains that you need to set a passcode in Settings. Passwords are kept in this device's Keychain, never synchronized to other devices, readable only while the device is unlocked, and removed by the system if you remove the device passcode. Vicinia does not ask for Face ID before using a saved password; to protect opening the app, see [section 13.6](#136-require-face-id-to-open-vicinia).

## 4. Session controls

Vicinia uses **radial immersive controls** with eight dedicated commands. The menu appears over the remote desktop and can be moved out of the way without changing the remote pointer or the desktop view. The central **X** dismisses the menu without disconnecting.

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
| **Close** | Disconnects from the Mac and returns to your Macs. |
| **Audio** | Controls remote audio playback, when available. |
| **Clipboard** | Provides the manual clipboard commands and the **Share Clipboard** setting, when available. |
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

Slow finger movements allow precise pointer placement. Faster strokes move the pointer farther through pointer acceleration. To make every movement travel less or more, choose **Tracking Speed** in **Settings** or in the settings of a Mac ([section 3.5](#35-manage-your-macs)). A long press prepares a drag; lifting without moving clicks instead. A high-contrast pointer indicator helps identify the drag state. Some Mac actions that require a stationary held button may behave differently.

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

The exact remote resolution depends on the available display area and the Mac's supported limits. A proportional fit may be used when the requested dimensions exceed those limits: the Mac's display is limited to 3840 × 2160 pixels, which a tall portrait view can exceed. While this applies, the Display menu shows **Scaled to Fit**, and the desktop is not shown pixel for pixel. The [desktop screenshot in section 3.4](#34-start-using-the-remote-desktop) shows the default Retina view. The following screenshot shows More Space selected, with multiple Mac windows visible.

![More Space provides additional logical workspace for multiple Mac windows; the Display menu shows the selected mode.](images/more-space-ipad.PNG)

*More Space provides additional logical workspace for multiple Mac windows; the Display menu shows the selected mode.*

### 6.2 Zoom in and out

Place two fingers on the desktop and spread them apart to zoom in. Pinch them together to zoom out. You do not need to open a menu or activate a zoom mode first.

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

From version 2.2, Vicinia stops redrawing the screen while the Mac's desktop is still and nothing changes locally, and starts again at the next desktop update, touch, pointer movement, zoom or pan. This reduces processor use and wake-ups while you read or think; no regression in picture quality or responsiveness was observed in the checks performed. The Mac may keep sending updates for several seconds after a change, so the idle reduction applies only once the desktop has settled. Graphics processor use, energy use and battery life were not measured.

These improvements do not eliminate every rendering artifact. In particular, horizontal stripe artifacts can still occur on the Mac lock screen.

## 7. Use the keyboard

### 7.1 On-screen keyboard

1. Click or tap an editable field in a Mac application.
2. Open the radial controls and tap **Keyboard**.
3. Enter text using the iPhone or iPad keyboard.
4. To dismiss it, tap the hide button at the right end of the keyboard accessory bar or turn off **Keyboard** from the radial controls.

The on-screen keyboard types the characters of its Latin layouts, accented letters and symbols included (for example è, é, ç, ü, €), as well as Return and Backspace. Vicinia disables automatic correction, capitalization and smart punctuation for remote text entry.

The keyboard accessory bar above the system keyboard adds Esc, Tab, the Mac modifiers, symbols, function keys and arrow keys. See [section 7.2](#72-keyboard-accessory-bar).

Vicinia offers the keyboards with Latin letters. The emoji keyboard, keyboards of other scripts, dictation and input methods that compose text before entering it are not available for remote text entry.

Each character reaches the Mac as one key. The Mac types it with its own keyboard layout when that layout has the character, and enters it directly otherwise, so the two layouts do not need to match. The exception is a password field on the Mac: there the Mac accepts only the characters that its active keyboard layout can type.

### 7.2 Keyboard accessory bar

**New in version 2.1.** This accessory bar replaces the smaller bar of Vicinia 2.0, which offered only Esc, a few symbols and the hide button.

The accessory bar appears directly above the iPhone or iPad keyboard whenever the keyboard is open, and disappears with it. The four Mac modifiers stay directly accessible on both the full and compact bars, without opening a separate modifier menu. The bar adds the Mac keys that the system keyboard does not provide. The system keyboard itself is unchanged: type letters, numbers, punctuation, Return and Backspace on it as before. Open and dismiss the keyboard as described in [section 7.1](#71-on-screen-keyboard).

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

#### Paste key

While **Share Clipboard** is on ([section 10.4](#104-share-clipboard)), the bar also shows **Paste**, before the hide button. It can send your device’s copy to the Mac before pasting, even if you copied it before connecting. It is the system's paste button, so iOS or iPadOS does not ask for permission.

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
- Text entry is limited to the keyboards described in [section 7.1](#71-on-screen-keyboard).
- The bar was checked on iPad and iPhone with a Mac running macOS 27.2.1. Other macOS releases may interpret keys differently.
- Modifiers combined with a physical mouse, a physical trackpad or Apple Pencil have not been checked.

### 7.3 Physical keyboard

Pair or attach a compatible keyboard to your iPhone or iPad using the normal iOS or iPadOS procedure. Then open a Vicinia session and type into the remote application.

The implemented physical keyboard input includes:

- The characters your keyboard layout types, accented letters and symbols included (for example è, é, €, {, ~). An accent key that waits for a letter combines with the next letter as usual; when the next key does not combine with it, both characters are typed. As with the on-screen keyboard, the Mac's layout does not need to match yours, except in password fields ([section 7.1](#71-on-screen-keyboard)).
- Return, Escape, Backspace, Forward Delete and Tab.
- Arrow keys, Home, End, Page Up, Page Down, F1–F20 and the numeric keypad, where the keyboard has them and iOS or iPadOS passes them to Vicinia.
- Command, Option, Control and Shift modifiers.
- Key repeat. A key held down repeats after about half a second, about 15 times per second, until you release it. The Mac treats it as a key held on its own keyboard: in many Mac text fields a held letter is entered once, while arrows, Delete, digits and punctuation repeat.

Option with a character key types the character your layout assigns to that combination (for example ⌥E for € on an Italian keyboard). The Mac does not receive it as an Option shortcut. Option with keys that type nothing, such as ⌥← to move by a word, reaches the Mac as Option.

Caps Lock acts on your keyboard: the Mac receives the capital letters, not the Caps Lock key. The Fn or Globe key is not sent to the Mac, and combinations that need it may not reach Vicinia: with the Bluetooth keyboard that was checked, Fn with an arrow key did not, while Fn with Backspace arrived as Forward Delete.

Vicinia 2.1 sends the Option key of a physical keyboard as the key that macOS reads as Option. In Vicinia 2.0, it reaches a Mac running macOS 27.2.1 as Command. Physical keyboard input was checked with a Bluetooth keyboard with an Italian layout on an iPad and a Mac running macOS 27.3. Other keyboards and layouts and the iPhone have not been checked.

A modifier that is on in the accessory bar of [section 7.2](#72-keyboard-accessory-bar) also applies to the keys of the physical keyboard: **⇧** in the bar with a letter key types the capital letter, and **⌘** or **⌃** in the bar with a key makes the shortcut. **⇧** and **⌥** in the bar do not change the symbol that a physical key types; use the keyboard's own Shift and Option for that. This combination was checked with a Bluetooth keyboard on an iPad and a Mac running macOS 27.3, not on iPhone.

Common Mac shortcuts include:

| Shortcut | Typical action on the Mac |
| --- | --- |
| `⌘C` | Copy within the Mac. |
| `⌘V` | Paste on the Mac. With **Share Clipboard** on, the first paste can bring over a copy made before connecting ([section 10.4](#104-share-clipboard)). |
| `⌘Z` | Undo. |
| `⌘A` | Select all. |
| `⌘S` | Save. |
| `⌘F` | Find. |

These are macOS shortcut examples, not a guarantee that every combination is delivered by every keyboard. The local operating system may intercept certain shortcuts, and layout differences can affect the received characters.

Vicinia does not reserve a keyboard shortcut to open the radial menu. Combinations such as **⌘⇧T** can be passed to the Mac if the local operating system does not intercept them.

Copying and pasting within the remote Mac uses the Mac's clipboard. To copy supported text or images between the Mac and your iPhone or iPad, see [section 10](#10-use-the-shared-clipboard). With Caps Lock on, `⌘V` always pastes what the Mac already has.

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

While the radial controls are hidden, Vicinia asks iPadOS to lock the pointer to the session, so that its movement goes to the Mac as relative motion. While the radial controls are visible, the pointer is released: it appears on the screen and can click the radial controls. Clicking the desktop then works with the pointer's position and dismisses the radial controls; the pointer returns to the Mac when the controls hide, after you release any mouse button you are holding. iPadOS decides whether a lock is granted (for example, not in every window arrangement). While the pointer is locked, its movement follows Vicinia's **Tracking Speed** ([section 3.5](#35-manage-your-macs)); while it is not, the pointer is the system's own and follows the tracking speed chosen in the Settings app.

To use the radial controls with a mouse or trackpad, show them with a two-finger double tap on the screen. Changing pointer lock releases any held mouse buttons on the Mac without releasing held keyboard keys. If the app loses focus, both keyboard keys and mouse buttons are released to prevent stuck input. A pointer lock may also be released when the app loses focus; this is not necessarily a connection failure.

### 8.2 Apple Pencil (iPad only)

On a compatible iPad, Apple Pencil is designed to provide direct pointer positioning and basic left-button interaction:

- Touch the desktop with the Pencil to position the pointer and press the left button.
- Move the Pencil while in contact to drag.
- Lift the Pencil to release the button.

Disable Local pan before using the Pencil. This is basic pointer input, not a graphics-tablet integration with pressure, tilt or advanced Pencil gestures. Physical mouse, trackpad and Apple Pencil behavior, including pointer-lock transitions with external pointing devices, remains unverified for the changes in version 2.0.

## 9. Listen to Mac audio

Vicinia can play audio from the remote Mac alongside the desktop picture. The audio path uses the native HPSS AAC-ELD stream and synchronizes playback with video.

Mac audio is off until you turn it on. While it is on, the audio output of your device runs for the whole session, also when the Mac is silent, and that uses battery. Turn it on when you want to hear the Mac, and off when you no longer need it.

### 9.1 Enable or mute audio

1. Connect to your Mac and show the radial controls.
2. Tap **Audio**, if available.
3. Select **Play Mac Audio** to enable playback or **Mute** to mute it locally.
4. Play a sound or video on the Mac and adjust the listening volume on your iPhone or iPad.

Muting playback in Vicinia controls what you hear on your device. It is not a substitute for changing the Mac application's own audio settings. Muting does not stop the audio output, which keeps running. To stop it, turn **Play Mac Audio** off.

Your choice of **Play Mac Audio** is saved for a saved Mac, so its next session starts the same way. To hear every Mac without turning audio on each time, choose **On** for **Mac Audio** in **Settings**; see [section 3.5](#35-manage-your-macs).

The first time a session starts with Mac audio off, a short note on the desktop says how to turn it on. Each time you turn Mac audio on, a short note reminds you to turn it off when you no longer need it. The notes go away by themselves and do not appear when Vicinia reconnects automatically.

![The Audio menu with Mac Audio playing, and Mute and Play Mac Audio controls.](images/audio-ipad.PNG)

*The Audio menu with Mac Audio playing, and Mute and Play Mac Audio controls.*

### 9.2 Use headphones or change the output

Use the normal iOS or iPadOS audio output controls to choose your headphones or speakers. If you connect or disconnect headphones, check the selected output and volume before continuing.

Audio depends on the capabilities negotiated for the session. If the Audio command is unavailable, the current session does not expose that control. A microphone input path from the iPhone or iPad to the Mac is not described as a supported feature in this release.

If audio is missing or out of sync, see [section 14.4](#144-audio-and-clipboard-problems).

## 10. Use the shared clipboard

Vicinia can copy supported clipboard contents in both directions. You can transfer the clipboard manually or turn on **Share Clipboard**, which brings new copies made on the Mac during the session to your device and sends a copy made on your device when you paste on the Mac.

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

![The Clipboard menu with the sharing setting, Get Mac Clipboard and Send Clipboard to Mac… actions.](images/clipboard-ipad.PNG)

*The Clipboard menu. The picture shows the **Share Clipboard** setting under its earlier name, Sync Automatically.*

### 10.4 Share Clipboard

Open **Clipboard** and enable **Share Clipboard** if you want the clipboard shared during the active session. Earlier versions call this setting Sync Automatically. It is opt-in, and it works while Vicinia is in the foreground and has the necessary authorization. The two directions differ:

- **From the Mac to your device.** New copies made on the Mac during the session transfer automatically. When you connect, the Mac’s existing clipboard may replace your device’s copy. Initial delivery is not guaranteed.
- **From your device to the Mac.** Nothing you copy on the device leaves it until you paste on the Mac. Copy in a local app, return to the session and paste on the remote desktop: with **`⌘V`** on a physical keyboard, or with **Paste** on the [keyboard accessory bar](#72-keyboard-accessory-bar). Vicinia sends the new copy once, ahead of the paste, and the Mac pastes it. **Send Clipboard to Mac…** remains available at any time.

**Check before your first paste.** If the Mac’s clipboard hasn’t arrived, Vicinia may treat something you copied before connecting as new. Pasting can then replace the Mac’s clipboard with that copy. To use the Mac’s contents, tap **Get Mac Clipboard** and check the result first. When Vicinia sees no new shareable copy on the device, the Mac pastes its own clipboard. If Vicinia cannot tell which copy is newer, it does not paste and says so: paste again for the Mac's clipboard, or use **Send Clipboard to Mac…** for yours.

Three cases paste what the Mac already has, without bringing a new copy from the device: `⌘V` with **Caps Lock on**; `⌘V` typed with the ⌘ key of the accessory bar and the on-screen keyboard; and other paste shortcuts of Mac applications, such as Paste and Match Style. Use **Paste** on the accessory bar, or turn Caps Lock off.

Turn **Share Clipboard** off when you do not want clipboard contents shared this way, for example when copying passwords, personal information or other confidential data. With it off, `⌘V` is only the Mac's own paste and the **Paste** key is not shown. Switching apps or disconnecting does not provide a continuous background clipboard service.

Paste from the device has been checked on an iPad with a physical keyboard and a Mac running macOS 27.2.1 and again with both systems on 27.3. It has not yet been checked on iPhone.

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
5. Follow progress and the reported result in the note at the top of the desktop ([section 11.3](#113-monitor-or-cancel-a-transfer)).
6. Locate the received files on the remote Mac desktop.

The Mac handles upload name conflicts. Vicinia displays the outcome reported by the Mac; do not assume that a same-named file has been replaced.

![The Files menu. Choose Send Files to Mac Desktop… to open the system document picker, or Transfers to view transfer results.](images/file-transfer-ipad.PNG)

*The Files menu. Choose Send Files to Mac Desktop… to open the system document picker, or Transfers to view transfer results.*

### 11.2 Copy files from the Mac to your device

1. In the remote Finder, select one or more regular files.
2. Begin a normal Finder drag using Trackpad or Direct mode. For Trackpad mode, press and hold, then move your finger to begin the drag.
3. Release the drag and use the explicit **Copy** action offered by Vicinia.
4. Wait for the transfer to complete. The copy starts at once; its progress and result appear in the note at the top of the desktop ([section 11.3](#113-monitor-or-cancel-a-transfer)).
5. Open Apple's Files app on your iPhone or iPad and navigate to **On My iPad** or **On My iPhone → Vicinia → Download**.

The completed downloads are stored locally. You can subsequently open them, move them or share them using the normal Files app.

A Finder drag by itself does not copy files to your device. Use the explicit Copy action to start the transfer. There is no continuous drag-and-drop between the remote desktop and other local apps.

![After a remote Finder drag, the explicit Copy action offers to copy the selected file to iPad.](images/file-copy-from-mac-ipad.PNG)

*After a remote Finder drag, the explicit Copy action offers to copy the selected file to iPad.*

### 11.3 Monitor or cancel a transfer

While a transfer runs, a short note at the top centre of the desktop shows its name and progress; it can lie over part of the Mac's menu bar. When it ends, the note says how it ended: where the file was saved, or why it was not. The note takes no touches, which go to the Mac as usual, and it goes away by itself. A transfer that ended while Vicinia was in the background is reported when you return to the session.

If a file with the same name is already in **Download**, Vicinia asks whether to keep both, replace it or not save it. Nothing is saved until you choose.

Open **Files → Transfers** to see every transfer of the session and its result, or to cancel one.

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
- Transfers in both directions, a name conflict with each of its three choices and a cancelled transfer were checked on an iPad, and the contents of small files were compared with the originals. The contents of a large file and a session interrupted during a transfer were not checked.

If a transfer fails, keep the original file and check the connection, available storage, file type and transfer result before trying again.

## 12. End or resume a session

### 12.1 Disconnect

Show the radial controls with a two-finger double tap, then tap or click **Close** (the red button). Vicinia ends the connection and returns to the home screen.

Closing Vicinia's session is not the same as logging out of macOS, quitting Mac applications or shutting down the Mac. Save your work in the remote application and take any additional steps required to secure the Mac before disconnecting.

After **Close**, Vicinia does not reconnect by itself.

### 12.2 Reconnect

Vicinia reconnects by itself only to a saved Mac, in two cases:

- **You leave Vicinia for longer than a short visit to another app, or lock the device, during a session.** The session ends (see [section 12.3](#123-network-interruptions-and-app-switching)). When you return to that active foreground window, Vicinia reconnects to the same Mac if the resume intent is still valid and protected data is available. With a valid saved password it goes on in the input mode you were using, and restores the zoom, the position and the pointer's place you left, when the desktop still has the same shape. Without one it asks for the password and starts a new session with the default view.
- **An established connection is lost while you use it.** Vicinia shows **Reconnecting…** and tries again for up to a minute. Tap **Cancel** to stop. If it cannot reconnect, **Could not reconnect** appears with **Try Again** and **Close**. A Mac without a saved password asks for it instead.

Vicinia does not reconnect after **Close** or **Cancel**, after Vicinia was closed in the app switcher, or after authentication failure, an identity mismatch, or a change to the Mac or its saved identity, and it never connects by itself when it starts. A Mac that is not saved is never reconnected automatically.

To reconnect yourself:

1. Tap **Close**.
2. Check that the Mac is available and the local network is working.
3. Tap the Mac in **My Macs**, and enter your macOS password if Vicinia asks for it.
4. Tap **Connect**.

The Mac's saved identity is checked on every connection, including automatic reconnections; nothing needs to be confirmed when it matches.

### 12.3 Network interruptions and app switching

Vicinia can recover from certain temporary media or display interruptions. During recovery, the displayed desktop may not reflect the Mac's current state.

If no new picture arrives, Vicinia may show a message indicating how long it has been waiting. The media watchdog is configured to end the session after 10 seconds without media; this is not a guarantee that all types of connection failure are detected within 10 seconds.

Keep Vicinia in the foreground during important operations, including file transfers and clipboard synchronization. When you switch to another app with the device unlocked, Vicinia keeps the session for up to about 25 seconds, if the system allows it. Meanwhile nothing is drawn, played, typed or copied, and a file transfer in progress stops. If you return in time, the same session continues with a fresh picture. After that time, and at once when the device locks, the session ends; opening Control Center does not end it. With **Require Face ID** on, a kept session continues once the system reports the window active, which can be a moment before Face ID finishes, behind the system's own cover; if Face ID does not succeed, nothing resumes. Losing the network may also end the session. Sessions do not otherwise continue in the background; [section 12.2](#122-reconnect) describes when Vicinia reconnects. An interrupted file transfer cannot be resumed automatically; check its result and start a new transfer if needed.

## 13. Security and privacy

### 13.1 How the connection is protected

Vicinia uses protected macOS account authentication, an encrypted control channel and encrypted media transport. It checks the Mac's identity against the identity saved for that address the first time Vicinia connected ([section 3.3](#33-connect)).

No Vicinia account or cloud relay is required. Use only Macs you own or have explicit permission to access. The app is intended for a trusted local network; encryption does not make the first connection's identity trustworthy, so make that first connection on a network you trust.

### 13.2 What Vicinia remembers

| Information | Behavior |
| --- | --- |
| Saved Macs | Name, address, port, account name, last connection and the settings for each Mac, stored on this device. The last address and user name remembered by earlier versions become one saved Mac. |
| Password | Saved only if you turn on **Save Password**, after the first complete authenticated desktop appears: in this device's Keychain, never synchronized, readable only while the device is unlocked and only with a device passcode ([section 3.7](#37-saved-passwords)). Otherwise it is used for one connection and cleared from the password field when the connection starts. |
| Desktop pictures | One small picture per saved Mac, kept only on this device and excluded from backups ([section 3.6](#36-desktop-pictures)). |
| Mac identity | Stored in the device's Keychain for each address and port. It is not a saved password. |
| Nearby Macs and connection problems | Shown while the app runs; never saved. |

Vicinia has no account, cloud relay, advertising or analytics, and the developer receives none of this information. The [application privacy policy](https://danielebufarini.codeberg.page/vicinia/app-privacy.html) describes this in full.

A saved password is used without asking for Face ID. Vicinia has no lock of its own; to require Face ID, Touch ID or your passcode to open it, see [section 13.6](#136-require-face-id-to-open-vicinia).

### 13.3 What to do if the Mac's identity changes

If the Mac at an address presents another identity than the one saved for it, Vicinia stops before sending your account name or password, keeps the saved identity and explains that the Mac's identity has changed. This can happen when the Mac was reinstalled or its identity was reset, or when the address now belongs to another Mac. It can also mean that another device is intercepting the connection.

**Do not forget the saved identity until you know why it changed.**

1. Tap **Review…**. Vicinia shows the address, the saved and the presented fingerprints, and the saved Macs that use the saved identity.
2. Check with the Mac, or its administrator, that the change is expected. Vicinia does not provide a separate host-side fingerprint retrieval utility.
3. To accept the change, tap **Forget Saved Identity…** and confirm. Vicinia forgets only that identity, and only if it is still the one shown and no session for the address is open or closing. It does not reconnect.
4. Connect again. As on a first connection, Vicinia saves the identity the Mac then presents, once sign-in succeeds ([section 3.3](#33-connect)).

You can also forget a saved Mac's identity in **Edit → Mac Identity**. Identities are saved for each address and port: the same Mac reached by another name, address or port has a separate identity.

### 13.4 Clipboard and files

The manual clipboard commands send or retrieve the contents you select. **Share Clipboard** is optional; turn it on only when you want to share the clipboard with the connected Mac. Even then, what you copy on your device is sent only when you paste on the Mac or use the manual send action. The local operating system may ask for permission before Vicinia reads content copied from another app.

Received files are stored locally in the Vicinia Download folder. They remain your responsibility after disconnecting. Use Files to manage or remove them.

### 13.5 Recommended precautions

- Use a trusted home or office network.
- Restrict Screen Sharing access to the macOS accounts that need it.
- Do not forward Screen Sharing ports from your router to the public Internet.
- Do not disable your firewall or weaken authentication to solve a connection issue.
- Save your work and close the remote session when you finish.
- Do not share your password or unredacted diagnostic screenshots.
- If you save passwords, turn on **Require Face ID** for Vicinia ([section 13.6](#136-require-face-id-to-open-vicinia)).

### 13.6 Require Face ID to open Vicinia

iOS and iPadOS can require Face ID, Touch ID or the device passcode to open an app. Vicinia relies on this system protection and has no lock of its own. It is optional and recommended, particularly if you save passwords.

1. On the Home Screen, touch and hold the Vicinia icon.
2. Tap **Require Face ID** (or **Require Touch ID**, or **Require Passcode**) and confirm.

The system then asks for authentication when you open Vicinia; when and how it asks is system behavior. While you save a password and this protection is off, the password sheet explains how to turn it on. With Require Face ID off, opening the app switcher directly from a session can leave the desktop visible. Vicinia adds no cover of its own; when native protection is enabled, shielding and authentication are controlled by the system.

## 14. Troubleshooting

### 14.1 Connection problems

| Symptom | What to try |
| --- | --- |
| **Connect** is disabled. | Enter the account name and password. |
| **Save Password** cannot be turned on. | Set a passcode on the device in Settings. Saved passwords need a device passcode. |
| Vicinia says the saved password was not accepted. | The Mac refused it, so Vicinia stopped using it. Enter the current password, and turn on **Save Password** again if you want to save it. |
| A Mac is not listed under **Nearby**. | Check that Screen Sharing is on and that both devices are on the same network; Bonjour usually does not cross routers or VPNs. Tap **Try Again**, or add the Mac by name or address. |
| A catalog notice says Local Network access is off. | Tap **Open Settings** and turn on Local Network access for Vicinia. |
| Saved Macs cannot be changed. | The home screen explains why, for example a file saved by a newer Vicinia. **Add Mac** still connects without saving. |
| The Mac cannot be reached. | Check that it is awake, Screen Sharing is enabled, both devices are on a reachable local network, and the IPv4 address is current. Avoid isolated guest Wi-Fi networks. |
| Local network permission was denied. | On the iPhone or iPad, open **Settings → Privacy & Security → Local Network** and enable access for Vicinia if it is listed. |
| Authentication fails. | Check your macOS short user name and password. Confirm that the account is allowed to use Screen Sharing. The password is not a separate VNC password. |
| The Mac's identity has changed. | Stop and investigate. Follow [section 13.3](#133-what-to-do-if-the-macs-identity-changes) only after confirming the new identity. |
| A host name or IPv6 address does not work. | Try the Mac's local IPv4 address instead. Host names and IPv6 addresses are accepted, but their live connectivity has had limited verification. |
| The Mac’s video could not be received. | Close the session, check your connection and connect again. A slow or unreliable network can delay the first picture even after the Mac accepts the connection. |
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
| No Mac audio is audible. | Mac audio is off until you turn it on: choose **Play Mac Audio** from **Audio** in the session controls. Then check that Audio is available, playback is not muted, the Mac is producing audio, and your device has the desired output selected and sufficient volume. |
| Sound or picture is delayed. | Check the network and device audio output. If playback remains unusable, reconnect. |
| The Clipboard command is unavailable. | Check the current session capabilities. Reconnect if necessary. |
| The local paste permission was denied. | Use Clipboard's manual send action when you intend to share the local content and allow the relevant system permission if prompted. |
| Formatted text or a large image does not transfer. | Try plain text, a smaller image or native file transfer. Format and payload limits apply. |
| A copy made on your device is not pasted on the Mac. | Check that **Share Clipboard** is on and that Caps Lock is off, or use **Paste** on the keyboard accessory bar or **Send Clipboard to Mac…**. If the Mac’s clipboard replaced yours when you connected, copy the item again. |
| The local clipboard contains older remote content. | Copy the intended content again and verify it before pasting. A late remote reply may replace local clipboard content. |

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

### What changed in Vicinia 2.2.2?

The on-screen and physical keyboards type the characters of their layout, accented letters and symbols included, and a key held on a physical keyboard repeats ([section 7](#7-use-the-keyboard)). The catalog can be used from a hardware keyboard ([section 3.1](#31-open-vicinia)). The pointer is shown from the start, and an automatic reconnection goes on in the input mode you were using ([section 3.4](#34-start-using-the-remote-desktop), [section 12](#12-end-or-resume-a-session)). **Tracking Speed** sets how far the pointer travels ([section 3.5](#35-manage-your-macs)). File transfers are reported in a short note at the top of the desktop ([section 11.3](#113-monitor-or-cancel-a-transfer)). The Display menu shows **Scaled to Fit** while the Mac's display limit applies ([section 6](#6-adjust-the-remote-display)). Mac audio is off until you turn it on ([section 9](#9-listen-to-mac-audio)).

The pointer you move is drawn slightly later within each screen refresh, so that a touch arriving just after the draw does not wait for the next refresh. On one iPad Pro, the time from a touch to the pointer on screen fell by about 8 ms in two of three measured sessions and was unchanged in the third; iPhone and other devices were not measured.

Fixed a rare sign-in failure that could cause a correct password to be rejected and a saved password to be removed. The correction was verified with deterministic tests, and a normal sign-in to a Mac was successfully tested on an iPad. The rare condition has not yet been observed in a live sign-in with the corrected version. If a saved password was removed in this way, enter it again and choose to save it.

### What changed in Vicinia 2.2.1?

Choose **Internet** for a lighter picture and extra time to recover the first picture on unreliable connections ([section 3.2](#32-add-a-mac)). With **Share Clipboard** on, your first paste can send content copied before connecting ([section 10.4](#104-share-clipboard)). A brief visit to another app can keep the same session. If Vicinia reconnects automatically, it can restore your view ([section 12](#12-end-or-resume-a-session)).

### What changed in Vicinia 2.2?

Version 2.2 replaces the connection form with a catalog of saved and nearby Macs, adds optional saved passwords in the device Keychain, a desktop preview for each saved Mac and conditional automatic reconnection to the same saved Mac, sends more accurate reception and rate-control feedback to the Mac, and does less work while the Mac's desktop is still. See [section 3](#3-connect-to-your-mac) and [section 12.2](#122-reconnect).

### What changed in Vicinia 2.1?

Version 2.1 adds an adaptive keyboard accessory bar for iPad and iPhone, with one-shot and locked Mac modifiers, symbols, function keys and navigation controls. Modifiers combine for keyboard shortcuts and apply to clicks, selections and drags. Option is now sent as the key that macOS Screen Sharing reads as Option. See [section 7.2](#72-keyboard-accessory-bar).

### What changed in Vicinia 2.0?

Version 2.0 adds remote audio, manual and opt-in automatic clipboard synchronization, native bidirectional file transfer, a larger repositionable eight-command radial menu, more precise scrolling and pointer movement, improved gesture handling and more coherent desktop updates. See the [README](../../README.md) for the release overview.

### Is Vicinia a standard VNC client?

No. Vicinia uses Apple High Performance Screen Sharing and does not provide a standard VNC fallback.

### Can I use Vicinia outside my home or office?

Vicinia is designed for reachable local networks. If you already use a VPN that makes your Mac reachable from your device, you can add the Mac by the address it has through that VPN. For such a Mac, set **Connection** to **Internet** when you add or edit it ([section 3.2](#32-add-a-mac)). Only one VPN has been checked. Whether a complete session works depends on the VPN. Vicinia provides no VPN setup or relay service. Do not expose your Mac's Screen Sharing service directly to the Internet.

### Can I use my Mac while its physical display is off?

A physical monitor does not need to remain illuminated for a virtual-display session, provided the Mac and its Screen Sharing service remain awake and reachable. Behavior depends on the Mac's configuration and power state; a sleeping Mac is not guaranteed to be reachable.

### Does Vicinia support audio from the Mac?

Yes. Mac audio playback is available when supported by the session, with local mute and audio/video synchronization. It is off until you turn it on, because it uses battery for as long as it is on; see [section 9](#9-listen-to-mac-audio).

### Can I copy text from my iPhone and paste it on my Mac?

Yes. Use **Clipboard** to send supported content manually, or enable **Share Clipboard** and paste on the Mac with `⌘V` or the **Paste** key of the keyboard accessory bar.

### Can I transfer files between my Mac and iPad or iPhone?

Yes. Use **Files → Send Files to Mac Desktop…** to upload files, or drag files in remote Finder and choose the explicit **Copy** action to download them. See [section 11](#11-transfer-files).

### Can I save multiple Macs or log in using Face ID?

You can save several Macs, each with its own account and settings ([section 3.5](#35-manage-your-macs)), and optionally its password ([section 3.7](#37-saved-passwords)). Vicinia does not ask for Face ID before using a saved password. To require Face ID to open Vicinia, use the system's **Require Face ID** ([section 13.6](#136-require-face-id-to-open-vicinia)).

### Can I use Vicinia without a physical keyboard or mouse?

Yes. Use touch gestures to point, click, scroll, drag and zoom, and the system keyboard with Vicinia's accessory bar for typing and Mac shortcuts. Its one-shot and locked modifiers also work with touch clicks, selections and drags, so you can select multiple items in Finder, switch applications and use editing shortcuts without a physical keyboard ([section 7.2](#72-keyboard-accessory-bar)). Physical accessories are optional. For extensive editing, they may be more convenient; text-entry and other input limitations are listed in [sections 7](#7-use-the-keyboard) and [16](#16-current-limitations).

### Can I connect to several Macs at the same time?

No. Vicinia supports one active Mac session at a time, including when multiple app windows are open. Close the current session before connecting from another window or to another Mac.

### Can I use Vicinia with Windows or Linux?

No. Vicinia is a client for compatible Macs using Apple's native High Performance Screen Sharing service.

### Is version 2.2.2 available on the App Store?

This manual describes Vicinia 2.2.2, identified by Git tag `v2.2.2`. App Store availability is separate. Check the installed version before using this manual: version 2.1 and earlier use a connection form instead of the catalog of [section 3](#3-connect-to-your-mac), and version 2.0 does not include the keyboard accessory bar of [section 7.2](#72-keyboard-accessory-bar).

## 16. Current limitations

Vicinia 2.2.2 focuses on native High Performance Screen Sharing and the core remote desktop experience. The following are not included as supported features in this version:

- A lock of Vicinia's own, or Face ID before a saved password is used. Protection when opening the app is the system's **Require Face ID**.
- Continuous inter-app drag-and-drop of files, folder transfers and interrupted-transfer resume.
- Complete Unicode keyboard entry, a Fn or Globe key and full accessory-free desktop operation. Shared clipboard synchronization can transfer supported Unicode text.
- Background session continuity beyond the short time of [section 12.3](#123-network-interruptions-and-app-switching), automatic reconnection beyond the cases of [section 12.2](#122-reconnect), and dedicated remote-access/VPN workflows.
- Multiple simultaneous sessions, advanced multi-display management and standard VNC fallback.
- Dedicated cloud relay services or non-Mac host support.

The following limitations apply to existing features:

- Radial labels can be tighter when the available window area is small.
- Some two-finger gestures can still be interpreted as scrolling rather than zooming, or vice versa. Asymmetric pinch gestures may not work in Direct mode.
- In Trackpad mode a long press prepares a drag without immediately pressing the remote mouse button. Actions requiring a stationary held button may behave differently.
- Horizontal stripe artifacts can still occur on the Mac lock screen. More coherent desktop updates do not resolve every lock-screen rendering issue.
- Clipboard formats and payload sizes are bounded. A late remote clipboard reply may replace local clipboard contents with older remote data.
- The contents of a large transferred file and a session interrupted during a transfer have not been checked. Folders, packages and symbolic links are excluded from native transfer.
- Physical mouse, physical trackpad and Apple Pencil behavior remains unverified for the changes in 2.0 and later, including pointer-lock transitions with external pointing devices.
- In version 2.0, the Option key of a physical keyboard reaches a Mac running macOS 27.2.1 as Command. Version 2.1 corrects this; the correction was checked with a Bluetooth keyboard on an iPad and a Mac running macOS 27.3.
- The keyboard accessory bar was checked with a Mac running macOS 27.2.1; other macOS releases may interpret keys differently. Accessory modifiers were checked with a physical keyboard on an iPad only, and have not been checked with a physical mouse, trackpad or Apple Pencil.
- Live host-name and IPv6 connectivity, extended-session resource behavior and delivery of very long physical text-input sequences remain limited in verification.
- The original connection catalog, nearby discovery, the Local Network permission flow and connections by host name and IPv6 address were checked on an iPad Pro and an iPhone Air with one Mac running macOS 27.2.1. Saved passwords, **Require Face ID**, reconnection after leaving Vicinia and desktop pictures were checked on the iPad only, not on iPhone; the final catalog layout was also checked on the iPad only.
- Short visits to another app were checked on iPad Pro over a local network and a VPN. Energy use was not measured. With **Internet** selected, an iPad Pro running iPadOS 27.3 connected to one Mac running macOS 27.3 over WireGuard. Connections started over a cellular hotspot. During a longer session over home Wi-Fi with the VPN on, video sometimes took several seconds to recover. These checks did not cover iPhone or other VPNs. A second Mac and a Screen Sharing service on a port other than 5900 have not been checked with a real Mac.
- Battery use with Mac audio was measured once, on one iPad Pro with a still desktop and a silent Mac: the whole device used about 7.1 % of its battery per hour with Mac audio on and 6.5 % with it off. Other devices and audio outputs, a Mac that plays sound and muted audio were not measured. The notes about Mac audio were checked on an iPad Pro, also in a narrow window with larger text. They were not checked on iPhone in their final position at the top of the session, nor with VoiceOver. In a narrow window, the session controls can cover part of the first note for a few seconds when a session starts.
- The catalog was checked from a Bluetooth keyboard on one iPad, with saved Macs: not on iPhone, and the **Nearby** tab was not reached from the keyboard in that check. VoiceOver has not been checked in the catalog.
- The pointer shown at the start, automatic reconnection in the same input mode, the transfer note, starting in portrait, the display limit and Tracking Speed were checked on one iPad Pro in full screen with a Mac running macOS 27.3: not on iPhone, and not in an iPad window that is not full screen. Tracking Speed was checked with a finger only, not with a mouse or a trackpad.
- With **Require Face ID** off, a session left directly for the app switcher can still appear there. Vicinia has no independent app-switcher cover; native protection behaviour is controlled by iOS or iPadOS.
- Nearby discovery depends on Bonjour reaching your device, and a Mac shown nearby may still be unreachable.

Actual compatibility and performance may vary with hardware, network and application workload.

For protocol-level information, see the [HPSS Protocol Documentation](../HPSS_PROTOCOL.md).

---

**Vicinia 2.2.2** — Control your Mac from your iPhone or iPad using native High Performance Screen Sharing, a catalog of your Macs, repositionable radial controls, a keyboard accessory bar with Mac modifiers, remote audio, shared clipboard and native file transfer.
