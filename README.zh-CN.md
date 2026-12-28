<div align="center">

<img src="iOS/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="104" alt="Wuyu Display 应用图标">

# Wuyu Display

**用 iPad 扩展 Mac 桌面，并把 iPad 的触控、键盘、扬声器和麦克风带进工作流。**

[English](README.md) · **简体中文**

[![Platform](https://img.shields.io/badge/平台-macOS_14%2B_%7C_iPadOS_15%2B-1B365D?style=flat-square)](COMPATIBILITY.md)
[![Capture](https://img.shields.io/badge/核心-ScreenCaptureKit_%2B_VideoToolbox-2A7B88?style=flat-square)](#数据怎么走)
[![Release](https://img.shields.io/badge/版本-v1.37.1--wuyu.4-C8962E?style=flat-square)](https://github.com/yeshiwuyu233/WuyuDisplay/releases)
[![Swift](https://img.shields.io/badge/语言-Swift-3776AB?style=flat-square)](project.yml)
[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-64748B?style=flat-square)](LICENSE)

[首次连接](#首次连接) · [功能与操作](#功能与操作) · [兼容性](#兼容性) · [开发过程](#开发过程) · [构建与贡献](#构建与贡献)

[下载 Mac 通用 DMG](https://github.com/yeshiwuyu233/WuyuDisplay/releases/download/v1.37.1-wuyu.4/WuyuDisplay-macOS-universal.dmg) · [下载 iPad IPA](https://github.com/yeshiwuyu233/WuyuDisplay/releases/download/v1.37.1-wuyu.4/WuyuDisplay-iPad-unsigned.ipa) · [安装与构建](BUILD.md) · [发行记录与校验值](https://github.com/yeshiwuyu233/WuyuDisplay/releases)

</div>

---

Wuyu Display 是免费的开源扩展屏工具，基于 OpenDisplay 开发。把文档或浏览器预览拖到 iPad，Mac 主屏就能继续写代码或编辑文件。也可以从 Mac 屏幕框出几个图表，在 iPad 上并排看。有内容要解释时，冻结一帧，直接圈画并分享。

## 首次连接

1. 在 **Mac** 上打开通用 DMG，把 Wuyu Display 拖到「应用程序」。当前安装包采用临时签名，未经 Apple 公证。[安装说明](BUILD.md)
2. 为 **iPad** 下载未签名 IPA，用自己的 Apple 账号签名后安装。也可以用自己的开发团队从 Xcode 构建和安装。[签名与安装说明](BUILD.md#下载-ipa--download-the-ipa)
3. 打开两端应用，用支持数据传输的线连接设备。解锁 iPad，并按提示信任电脑。使用 Wi-Fi 时，两端须在同一可信局域网，并允许本地网络访问。
4. 从 Mac 菜单栏打开 Wuyu Display，授予屏幕录制权限。要用 iPad 控制 Mac 时，再授权辅助功能。按系统提示重新打开应用。
5. 在 Mac 端选择「扩展屏」，到「系统设置 → 显示器」调整虚拟屏的位置，然后把一个窗口拖过去。只需显示同一内容时，可以选「镜像」。

## 功能与操作

| 功能 | 在哪里用 |
| --- | --- |
| 扩展、镜像与画质 | Mac 端切换显示模式。iPad 浮窗 →「画质」可跟随 Mac，或选清晰、均衡、流畅。 |
| 浮窗与键盘 | 轻点展开或收起，按住约 0.35 秒后拖动。松手时靠边吸附，横竖屏分别记住位置。「键盘」提供 Esc、F1 等按键。 |
| 触控、键盘与触控板 | 双指轻点为右键，双指滑动可滚动。捏合可在 iPad 本地放大至 4 倍，放大后用双指平移。「仅键鼠」和「仅显示」可防止误触。 |
| 局部监视 | 在 Mac 扩展屏连接行点虚线矩形，选「框选监视区域」。从独立源屏选取最多四块区域，每块最高 30 fps。断开后需重新选区。 |
| 冻结与批注 | 在浮窗里冻结当前画面，用手指或 Pencil 批注。可撤销、分享图片，再点播放恢复实时画面。 |
| 双向音频 | 浮窗 →「声音」。iPad 扬声器接收 Mac 系统音频。安装可选驱动并打开麦克风待命。在 Mac 应用里选择 **Wuyu Display Mic** 后，iPad 会在有应用取音时开始采集，最后一个应用停止取音后自动关闭采集。[驱动说明](BUILD.md#mic) |
| 自动跨屏 | 在浮窗的「触控与浮窗」开启「允许触控板跨屏」，在全屏串流时使用。用妙控键盘触控板把指针移过两块屏的接缝，即可往返。在 macOS「显示器」设置里可以调整两块屏的位置。 |
| 仅使用 iPad 屏幕 | Mac 只接一块实体显示器时，在扩展屏会话的浮窗里选「仅使用 iPad 屏幕」。实体屏会暂时断开，窗口移到 iPad。点「恢复 Mac 主屏」或断开 iPad 后即可恢复实体屏。 |
| 返回应用首页 | 浮窗 →「返回主界面」。回到 Wuyu Display 的首页，点继续连接可回到串流。 |

三指左右滑动可切换 Mac 桌面。三指上下滑动可触发调度中心或显示桌面，具体取决于 Mac 的快捷键配置。三指双击打开设置。

## 兼容性

Mac 和 iPad 可以跨代搭配。两端建议使用同一发行版。系统版本门槛和当前的真机覆盖范围如下。

| 设备或功能 | 当前范围 |
| --- | --- |
| Mac 发送端 | macOS 14 Sonoma 起。DMG 含 Apple 芯片和 Intel 版本。Intel 程序已在 M4 上通过 Rosetta 启动，物理 Intel Mac 串流待验证。 |
| iPad 接收端 | iPadOS 15 起。M4 Mac mini 与 11 英寸 iPad Pro（第 3 代）已验证 USB 扩展屏和双向音频。老款 iPad 和 Lightning 连接仍待真机覆盖。 |
| 高刷与视频编码 | 支持 60 Hz 屏。120 Hz 需要 ProMotion，实际帧率受内容、编码负载和连接影响。Intel 使用 H.264，Apple 芯片在两端支持时可用 HEVC。 |
| 双向音频 | Mac 系统声音采集需 macOS 14.2 起。内置虚拟麦克风驱动只为 Apple 芯片构建。 |
| 冻结与无屏使用 | 默认渲染器冻结画面需 iPadOS 17.4 起。虚拟屏在 Mac 登录后创建。无实体显示器时请保留另一种登录或恢复方式。 |

更多机型和连接条件见[设备兼容性](COMPATIBILITY.md)。

## 开发过程

| 阶段 | 遇到的问题与处理 |
| --- | --- |
| 扩展屏与高刷 | 从 OpenDisplay 的虚拟屏、屏幕采集和连接模块出发，按 iPad 面板协商分辨率和帧率。排查滚动和拖窗的卡顿时，分开看采集、编码和显示的帧间隔，再调整编码排队与丢帧后的重放时机。 |
| 双向音频 | 加入 Mac 系统声音转发、iPad 麦克风回传和 Core Audio 虚拟输入。给采集、发送、接收和播放加诊断，随后把 USB 音频放到独立连接，保留共用连接作为回退。播放缓冲在链路稳定时逐步缩短，来包间隔波动时增加余量。 |
| 输入和工具 | 完善妙控键盘、触控板和触摸操作。在真机上分别验证浮窗轻点、长按拖动、拖动后轻点及位置记忆，再加上局部监视、冻结批注和防误触模式。 |
| 唤醒和发行 | 修复 iPad 从系统挂起回来后音频引擎可能不启动的问题，复测后台返回和 USB 麦克风数据。发布包加入通用 Mac DMG 和自行签名的 iPad IPA，校验下载文件，并用本机开发签名复测 IPA 安装。 |

## 数据怎么走

```mermaid
flowchart LR
    mac["Mac · 虚拟屏 / 屏幕采集"] -->|VideoToolbox 编码| video["USB 或可信 Wi-Fi"]
    video --> ipad["iPad · 解码与显示"]
    ipad -->|键盘、触控板与触摸| mac
    speaker["Mac · 系统声音"] -->|PCM 音频| output["iPad · 扬声器"]
    mic["iPad · 麦克风"] -->|PCM 音频| driver["Mac · Wuyu Display Mic"]
```

Mac 发送端使用 ScreenCaptureKit 采集、VideoToolbox 编码。iPad 端负责解码、显示、触控和音频。两端支持时，音频可走独立 USB 连接。当前 Wi-Fi 串流适合可信局域网，主会话未提供 TLS 或设备身份验证，请避免在公共网络使用。

## 常见问题

- **USB 连不上。** 解锁 iPad，确认应用在前台，换一根能传数据的线，并检查 Finder 是否识别设备。若能连接但黑屏，检查 Mac 的屏幕录制授权和显示器设置。
- **iPad 扬声器没声音。** 检查浮窗「声音」和 Mac 的系统音频录制权限。扬声器无需安装麦克风驱动。
- **Mac 找不到 iPad 麦克风。** 确认 Mac 使用 Apple 芯片且已安装驱动。打开两端麦克风开关，并在 iPad 允许访问麦克风。在 Mac 的「声音 → 输入」或通话软件里选 **Wuyu Display Mic**。
- **感觉卡顿或延迟高。** 用 USB 排除无线波动，测试浮窗里的「流畅」档。反馈时附上应用诊断中的连接类型、设备和系统版本。

## 构建与贡献

`Mac/` 是发送端，`iOS/` 是 iPad 接收端，`Shared/` 放两端共用的协议和接收逻辑，`AudioDriver/` 是可选 Core Audio 驱动，`MacTests/` 是单元测试。

安装 Xcode 和 XcodeGen 后，用 `./generate.sh` 生成工程。可用 `./build-dmg.sh` 打包 Mac，用 `./build-ipa.sh` 生成未签名 IPA。发布前在 Apple 芯片上通过了 364 项 Mac 单元测试，并校验了发布包。[构建与测试命令](BUILD.md)

欢迎通过 [GitHub Issues](https://github.com/yeshiwuyu233/WuyuDisplay/issues) 提交问题或机型验证结果。请注明所用发行版、设备型号、系统版本、USB 或 Wi-Fi、复现步骤和预期结果。上传日志或截图前请遮盖个人信息。

## 来源与许可

Wuyu Display 是 [OpenDisplay](https://github.com/peetzweg/opendisplay/tree/063609adeac885fb03c11d2a6a82421ed37fcef7) 的独立衍生项目，重点维护 Mac 发送端和 iPad 接收端。原项目 © 2026 Philip Poloczek 及贡献者。源代码按 [GPL-3.0](LICENSE) 发布。Wuyu Display 的修改见[提交历史](https://github.com/yeshiwuyu233/WuyuDisplay/commits/main/)和[发行记录](https://github.com/yeshiwuyu233/WuyuDisplay/releases)。
