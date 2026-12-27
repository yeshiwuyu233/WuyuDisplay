# 设备兼容性 · Device compatibility

[English Overview](README.md) · [简体中文总览](README.zh-CN.md) · [English](#english)

Mac 与 iPad 无需同代或同芯片。Mac 运行发送端，iPad 运行接收端。建议两端使用同一发行版。优先用数据线连接并信任电脑，也可在同一可信局域网使用 Wi-Fi。

| 设备或功能 | 条件与验证范围 |
| --- | --- |
| Mac 发送端 | 工程最低目标为 macOS 14 Sonoma。发布源码已通过 Apple 芯片和 Intel 编译。Apple M4 Mac mini 已真机验证。Intel 版已在 M4 上通过 Rosetta 启动，尚未在 Intel 真机上验证串流。 |
| iPad 接收端 | IPA 最低为 iPadOS 15。iPad Pro 11 英寸第 3 代已验证 USB 扩展屏和音频。iPad Air 2、iPad mini 4 等旧设备可达到系统版本门槛，尚未做真机验证。 |
| 视频编码与帧率 | Intel 发送端使用 H.264。Apple 芯片发送端在双方硬件支持时可用 HEVC，否则走 H.264。默认帧率参考 iPad 面板，60 Hz 屏也可用。120 Hz 需要支持 ProMotion 的 iPad，实际帧率取决于负载与链路。 |
| 扬声器与麦克风 | 本版 Mac 系统声音采集要求 macOS 14.2 或更新。iPad 麦克风回传需要在 Mac 上安装可选驱动，仓库随附驱动构建目前只支持 Apple 芯片。 |
| 冻结与批注 | 默认渲染器的冻结取帧要求 iPadOS 17.4 或更新。 |

老款 Lightning iPad 可尝试能传数据的 Lightning 线。本版未实测 Lightning。USB-C 插头也需要配合支持数据传输的线。

[Apple 的 macOS Sonoma 兼容机型](https://support.apple.com/105113) · [识别 iPad 型号](https://support.apple.com/108043)

## English

The Mac and iPad can be from different generations. The Mac runs the sender, and the iPad runs the receiver. Use the same release on both devices. Start with a USB data cable and trust the computer when prompted. Wi-Fi also works on a trusted local network.

| Device or feature | Requirements and validation |
| --- | --- |
| Mac sender | The deployment target is macOS 14 Sonoma. The release source compiles for Apple silicon and Intel. Streaming was tested on an Apple M4 Mac mini. The Intel executable launched under Rosetta on the M4. Streaming on physical Intel hardware remains untested. |
| iPad receiver | The IPA targets iPadOS 15 or later. USB extended display and audio were tested on an 11-inch iPad Pro (3rd generation). Older devices such as iPad Air 2 and iPad mini 4 meet the OS requirement and remain untested. |
| Codec and refresh rate | Intel senders use H.264. Apple silicon senders can use HEVC when both devices support it and fall back to H.264. The default follows the iPad display, including 60 Hz panels. 120 Hz requires ProMotion and depends on load and link quality. |
| Speakers and microphone | Mac system audio capture requires macOS 14.2 or later. iPad microphone forwarding needs the optional Mac driver. The included driver build targets Apple silicon. |
| Freeze and annotate | Freezing a frame in the default renderer requires iPadOS 17.4 or later. |

For a Lightning iPad, try a data-capable Lightning cable. Lightning has not been tested for this release. A USB-C cable also needs to support data transfer.

[Apple's macOS Sonoma compatibility list](https://support.apple.com/105113) · [Identify your iPad model](https://support.apple.com/108043)
