<div align="center">

<img src="iOS/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="104" alt="Wuyu Display app icon">

# Wuyu Display

**Extend your Mac desktop to an iPad over USB or Wi-Fi—with touch, Magic Keyboard, two-way audio, and live region monitoring.**

**English** · [简体中文](README.zh-CN.md)

[![Platform](https://img.shields.io/badge/Platform-macOS_14%2B_%7C_iPadOS_15%2B-1B365D?style=flat-square)](COMPATIBILITY.md#english)
[![Capture](https://img.shields.io/badge/Engine-ScreenCaptureKit_%2B_VideoToolbox-2A7B88?style=flat-square)](#how-data-moves)
[![Release](https://img.shields.io/badge/Release-v1.37.2--wuyu.1-C8962E?style=flat-square)](https://github.com/yeshiwuyu233/WuyuDisplay/releases)
[![Swift](https://img.shields.io/badge/Language-Swift-3776AB?style=flat-square)](project.yml)
[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-64748B?style=flat-square)](LICENSE)

[Quick Start](#quick-start) · [Features & Controls](#features-and-controls) · [Compatibility](#compatibility) · [Development Story](#development-story) · [Build & Contribute](#build-and-contribute)

[Download Universal Mac DMG](https://github.com/yeshiwuyu233/WuyuDisplay/releases/download/v1.37.2-wuyu.1/WuyuDisplay-macOS-universal.dmg) · [Download iPad IPA](https://github.com/yeshiwuyu233/WuyuDisplay/releases/download/v1.37.2-wuyu.1/WuyuDisplay-iPad-unsigned.ipa) · [Install & Build](BUILD.md#english) · [Releases & Checksums](https://github.com/yeshiwuyu233/WuyuDisplay/releases)

</div>

---

Wuyu Display is a free, open-source second-display app based on OpenDisplay. Drag a document or browser preview to your iPad and keep editing on your Mac. Pick a few charts from a Mac display and watch them side by side on the iPad. When you need to explain something, freeze the frame, mark it up, and share the image.

## Quick start

1. On the Mac, open the universal DMG and drag Wuyu Display to Applications. The current package uses ad hoc signing and has not been notarized. [Installation guide](BUILD.md#english)
2. For iPad, sign the unsigned IPA with your own Apple account before installing it. You can also build and install from Xcode using your own development team. [Signing and installation](BUILD.md#下载-ipa--download-the-ipa)
3. Open both apps. Unlock the iPad, plug in a data-capable USB cable, and trust the computer when prompted. For Wi-Fi, put both devices on the same trusted network and allow Local Network access.
4. Open Wuyu Display from the Mac menu bar and allow screen recording. Grant Accessibility if you want to control the Mac from iPad. Reopen the app if prompted.
5. Choose **扩展屏 (Extend)** in the Mac app. Arrange the virtual display in **System Settings → Displays**, then drag a window across. To show the same image on both screens, choose **镜像 (Mirror)**.

## Features and controls

The tables below include the Chinese labels shown in the current app.

| Feature | How to use it |
| --- | --- |
| Extend, mirror, and adjust picture quality | Select the display mode on the Mac. On iPad, open **画质** in the floating menu to follow the Mac setting or choose a preset for detail, balance, or motion. |
| Floating menu and function keys | Tap to open or close it. Hold for about 0.35 seconds and drag. It snaps near an edge and remembers positions separately in portrait and landscape. Open **键盘** for Esc, F1, and other shortcuts. |
| Touch, keyboard, and trackpad | Tap with two fingers to right-click and drag with two fingers to scroll. Pinch to zoom locally up to 4×, then pan with two fingers. Choose **仅键鼠** for keyboard and pointer input or **仅显示** for view-only mode. |
| Region monitoring | Click the dashed rectangle in the Mac’s extended-display session and select **框选监视区域**. Choose up to four areas on a separate source display, at up to 30 fps each. Selections clear on disconnect. |
| Freeze and annotate | Open **冻结与批注**. Draw with a finger or Pencil, undo a mark, or share the image. Tap Play to resume the live view. |
| Two-way audio | Open **声音** to manage sound. The iPad speakers can play Mac system audio. Install the optional driver, enable microphone standby, and select **Wuyu Display Mic** in a Mac app. iPad capture starts when a Mac app opens that input and stops when the last app releases it. [Driver instructions](BUILD.md#mic) |
| Automatic pointer crossing | In the floating menu, open **触控与浮窗** and enable **允许触控板跨屏 (Allow trackpad crossing)** in full-screen mode. Move the Magic Keyboard pointer across the shared edge in either direction. Arrange the screens in macOS Displays settings. |
| iPad as the only display | In an extended session with one physical Mac display, choose **仅使用 iPad 屏幕**. The Mac temporarily disconnects the physical display and moves its windows to the iPad. Choose **恢复 Mac 主屏** to restore it. Disconnecting the iPad also restores it. |
| Return to the app home screen | Choose **返回主界面** to go back to Wuyu Display’s home screen. Use the resume button to return to the stream. |

Swipe left or right with three fingers to switch Mac desktops. Swipe up or down with three fingers for Mission Control or Show Desktop, depending on your Mac shortcuts. Double-tap with three fingers to open settings.

## Compatibility

The Mac and iPad can be from different generations. Use the same release on both. These are the OS requirements and the setups tested so far.

| Device or feature | Requirements and test coverage |
| --- | --- |
| Mac sender | macOS 14 Sonoma or later. The DMG includes Apple silicon and Intel builds. The Intel executable launched under Rosetta on M4. Streaming on a physical Intel Mac remains untested. |
| iPad receiver | iPadOS 15 or later. USB extended display and two-way audio were tested with an M4 Mac mini and an 11-inch iPad Pro (3rd generation). Older iPads and Lightning cables remain untested. |
| Refresh rate and codecs | 60 Hz displays are supported. 120 Hz requires ProMotion, and the actual rate depends on content, encoder load, and connection quality. Intel uses H.264. Apple silicon can use HEVC when both ends support it. |
| Two-way audio | Mac system audio capture requires macOS 14.2 or later. The included virtual microphone driver is built for Apple silicon. |
| Freeze frames and headless use | Freezing a frame with the default renderer requires iPadOS 17.4 or later. The virtual display starts after Mac login. Keep another way to log in or recover the Mac if it has no physical display. |

[See the compatibility guide for device and connection details.](COMPATIBILITY.md#english)

## Development story

| Stage | What changed and why |
| --- | --- |
| Extended display and high refresh | The project started with OpenDisplay’s virtual display, capture, and connection code. We negotiated resolution and refresh rate from the iPad panel. To investigate hitches during scrolling and window dragging, we looked at frame timing across capture, encoding, and display, then adjusted the encoder queue and the timing of frame replays after drops. |
| Two-way audio | We added Mac system audio, iPad microphone forwarding, and a virtual Core Audio input. We instrumented capture, sending, receiving, and playback, then moved USB audio to a separate connection with a shared-connection fallback. The speaker buffer gradually shrinks on a stable link and grows when packet arrival timing varies. |
| Input and on-screen tools | We refined Magic Keyboard, trackpad, and touch controls. On iPad, we tested tapping the floating menu, holding and dragging it, tapping again after a drag, and restoring its position. We added region monitoring, frame annotation, and input modes that prevent accidental touches. |
| Wake recovery and packaging | We fixed an issue where the iPad audio engine could stay stopped after suspension. We tested returning from the background and verified microphone packets over USB. The release adds a universal Mac DMG and a self-signable iPad IPA. We verified the downloads and installed a copy of the IPA with a local development signature. |

## How data moves

```mermaid
flowchart LR
    mac["Mac · Virtual display / screen capture"] -->|VideoToolbox encoding| video["USB or trusted Wi-Fi"]
    video --> ipad["iPad · Decode and display"]
    ipad -->|Keyboard, trackpad, and touch| mac
    speaker["Mac · System audio"] -->|PCM audio| output["iPad · Speakers"]
    mic["iPad · Microphone"] -->|PCM audio| driver["Mac · Wuyu Display Mic"]
```

The Mac uses ScreenCaptureKit for capture and VideoToolbox for encoding. The iPad decodes and presents video and handles touch and audio. Audio can use a separate USB connection when both ends support it. Use Wi-Fi streaming on a trusted LAN. The main session does not provide TLS or device authentication.

## Troubleshooting

- **USB device missing.** Unlock the iPad, bring Wuyu Display to the foreground, try a data-capable cable, and check that Finder recognizes it. If it connects with a black screen, check the Mac’s screen recording permission and display settings.
- **No sound from the iPad.** Check **声音** in the floating menu and allow system audio capture on the Mac. Speaker playback works without the microphone driver.
- **Microphone missing on Mac.** On Apple silicon, install the optional driver, enable the mic on both ends, and grant microphone access on iPad. Select **Wuyu Display Mic** in Sound settings or your calling app.
- **Scrolling stutters or the picture feels slow.** Try USB to rule out Wi-Fi interference, then test the **流畅** picture preset. Include the connection type, devices, and OS versions when sharing diagnostics.

## Build and contribute

`Mac/` contains the sender, `iOS/` the iPad receiver, `Shared/` the shared protocol and receiver code, `AudioDriver/` the optional Core Audio driver, and `MacTests/` the unit tests.

Install Xcode and XcodeGen, then run `./generate.sh` to create the Xcode project. Use `./build-dmg.sh` for the Mac DMG and `./build-ipa.sh` for the unsigned IPA. The release passed 364 Mac unit tests on Apple silicon, and the download files were verified. [Build and test commands](BUILD.md#english)

Use [GitHub Issues](https://github.com/yeshiwuyu233/WuyuDisplay/issues) to report problems or share results for another device. Include the release, device models, OS versions, USB or Wi-Fi, steps to reproduce, and what you expected to happen. Redact personal information from logs and screenshots.

## Credits and license

Wuyu Display is an independent derivative of [OpenDisplay](https://github.com/peetzweg/opendisplay/tree/063609adeac885fb03c11d2a6a82421ed37fcef7) focused on the Mac sender and iPad receiver. Original work © 2026 Philip Poloczek and contributors. The source is distributed under [GPL-3.0](LICENSE). See the [commit history](https://github.com/yeshiwuyu233/WuyuDisplay/commits/main/) and [releases](https://github.com/yeshiwuyu233/WuyuDisplay/releases) for Wuyu Display changes.
