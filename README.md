# Good Display

A minimal macOS menu bar app for two jobs:

- Turn the built-in display or an external display on and off.
- Control display brightness with the keyboard brightness keys or a slider.

Resolution and scaling stay with macOS.

Requires macOS 14 or later.

## Install

1. Open `Good Display.dmg`.
2. Drag **Good Display** to **Applications**.
3. Open the app from Applications.

The app has no Dock icon, controls are in the  menu bar.

### Enable keyboard brightness keys

macOS requires Accessibility permission before an app can intercept the brightness keys.

1. Open the Good Display menu.
2. Click **Enable brightness keys**.
3. In System Settings, enable **Good Display** under **Privacy & Security > Accessibility**.

The app starts intercepting the keys within a few seconds. macOS still handles the keys normally when the permission is not granted.

If you rebuild the app, macOS may ask for Accessibility permission again because the code signature changes.

### If the brightness keys stop working

macOS ties Accessibility permission to the app binary. After a rebuild or a manual replacement, the old Good Display entry can stay listed but no longer apply.

1. Open **System Settings > Privacy & Security > Accessibility**.
2. Turn **Good Display** off and on again.
3. If that does not help, remove the entry with the minus button, then add `/Applications/Good Display.app` with the plus button.

The app writes diagnostics to `~/Library/Logs/GoodDisplay.log`.

## Use

- Toggle a display with the switch next to its name.
- Drag a brightness slider, or press the brightness keys. The keys control the display that contains the mouse pointer.
- External displays show the native macOS brightness OSD. For the built-in display, macOS shows its own OSD.

macOS 26 and later also ship a newer SystemBanner OSD. That OSD is a private, entitlement-gated system service, so local apps can only use the native OSDUIHelper OSD shown here.
- The app refuses to turn off the last active display.

## Notes

- Turning a display off removes it from the desktop until you turn it back on. macOS keeps the display listed so the switch can bring it back.
- For the built-in display and Apple displays, the app uses the system brightness service.
- For other external displays, the app sends DDC/CI commands over I2C. This works on Apple silicon Macs. Some monitors or cables do not support DDC.
- Display on/off changes last until you log out or restart. They are not saved permanently.
- The app uses private display APIs. It is not sandboxed and cannot be distributed on the Mac App Store.
- The app is ad-hoc signed, not notarized. It opens without a Gatekeeper warning on the Mac that built it. On another Mac, Gatekeeper blocks the first launch until you allow it in System Settings > Privacy & Security.

## Build

Requires Xcode command line tools.

```sh
./Scripts/build-app.sh   # builds build/Good Display.app
./Scripts/make-dmg.sh    # builds build/Good Display.dmg
```
