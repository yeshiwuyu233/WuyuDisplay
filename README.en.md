<div align="center">
<img src="iOS/Assets.xcassets/AppIcon.appiconset/icon-1024.png" alt="Wuyu Display" width="100">

# Wuyu Display

**Use your iPad as a second Mac display, complete with keyboard, speakers and microphone.**

[简体中文](README.md) · English · [Build and install](BUILD.md#english) · [Gestures](#gestures)
</div>

Keep your editor on the Mac and drag the preview to your iPad. When the charts you need are scattered across a monitor, select just those regions and watch them side by side. To point out a detail, freeze a frame on iPad, circle it and share the image.

**Download the universal Mac DMG and the unsigned iPad IPA.** Sign the iPad app with your own Apple account, or install it from Xcode. See the [releases](https://github.com/yeshiwuyu233/WuyuDisplay/releases) and [device compatibility](COMPATIBILITY.md#english). Start with a USB data cable. Use Wi-Fi only on a trusted LAN. The streaming protocol does not provide peer authentication or TLS encryption.

## Your first connection

1. [Build both apps](BUILD.md#english) from the same revision.
2. Open Wuyu Display on an unlocked iPad, connect it to your Mac with a USB data cable and trust the computer when prompted.
3. Open Wuyu Display in the Mac menu bar. Allow screen recording. Grant Accessibility if you want to control the Mac from iPad. Restart the app if prompted.
4. Check the device list and select extended display mode. In **System Settings → Displays**, arrange the virtual display on the same side as the iPad. Drag a window across that edge.

> For Wi-Fi, join the same trusted network and allow Local Network access. If the device is missing, try USB first to check that both apps are running.

## Everyday controls

The controls currently use Chinese labels. Look for these names in the floating menu.

| Task | How |
| --- | --- |
| Read small text | Pinch to zoom up to 4× locally without changing Mac resolution. |
| Watch multiple charts | In the Mac session row, click the dashed rectangle and choose **框选监视区域**. Select up to four regions on a separate source display, each at up to 30 fps. Selections clear on disconnect. |
| Mark up a frame | Choose **冻结与批注**. Draw with a finger or Pencil, undo or share, then tap Play to resume. Marks stay off the Mac desktop. |
| Send missing keys | Open **键盘** for Esc, F1 and other function keys. |
| Prevent accidental input | Under **触控与浮窗**, select **仅键鼠** for keyboard and pointer input or **仅显示** for viewing only. The menu remains accessible. |
| Listen through iPad | Enable the speaker under **声音** and allow Mac system audio capture. No microphone driver is required. |
| Use the iPad mic in a Mac call | [Install the optional driver](BUILD.md#mic), allow microphone access on iPad and select **Wuyu Display Mic** in the calling app. |

## Gestures

| Gesture | Action |
| --- | --- |
| Tap the floating button | Open or close the controls |
| Hold for about 0.35 seconds, then drag | Move the button. It snaps near an edge. |
| Two-finger tap | Right-click |
| Two-finger drag | Scroll at 1× or pan when zoomed in |
| Three-finger swipe left or right | Switch Mac desktops |
| Three-finger swipe up or down | Mission Control or Show Desktop, depending on Mac shortcuts |
| Three-finger double tap | Open settings |

## Compatibility and support

- Deployment targets start at macOS 14 and iPadOS 15. Freezing a frame with the default renderer requires iPadOS 17.4 or later.
- HEVC and H.264 are supported. Compatible devices can request 120 Hz. Actual frame rates depend on the display, content, encoder load and connection.
- Virtual displays can be created after Mac login. Keep another way to log in or recover a headless Mac mini.
- When reporting a problem, include device models, OS versions, connection type and steps to reproduce. Redact personal details from screenshots and logs.

## Credits

Wuyu Display is an independent derivative of [OpenDisplay](https://github.com/peetzweg/opendisplay/tree/063609adeac885fb03c11d2a6a82421ed37fcef7) focused on the Mac sender and iPad receiver. Changes include two-way audio, a virtual microphone, floating controls, region monitoring, annotation, high-refresh streaming and keyboard and pointer handling. This snapshot omits the upstream website, release pipelines for other platforms and upstream Git history.

Original work © 2026 Philip Poloczek and contributors. See the Git history here for changes. Distributed under [GPL-3.0](LICENSE).
