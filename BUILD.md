# 从源码安装 · Build from source

[简体中文](README.md) · [English instructions](#english) · [English overview](README.en.md)

## 下载安装包 · Download the apps

Mac 下载 `WuyuDisplay-macOS-universal.dmg`，将应用拖到「应用程序」。此包同时包含 Apple 芯片和 Intel 版本，采用临时签名，未经 Apple 公证。若 Gatekeeper 拦截且已核对下载来源和校验值，可在「系统设置 → 隐私与安全性」按系统提示为该应用单独授权。Apple 芯片版本可在应用内安装随包提供的麦克风驱动。[Apple 的应用授权说明](https://support.apple.com/zh-cn/102445)

On Mac, open `WuyuDisplay-macOS-universal.dmg` and drag the app to Applications. The DMG contains both Apple silicon and Intel builds. It uses ad hoc signing and is not notarized. If Gatekeeper blocks it and you have verified the download and checksum, follow the per-app prompt in System Settings → Privacy & Security. The included microphone driver is available on Apple silicon. [Apple’s instructions for opening apps](https://support.apple.com/en-us/102445)

本地也可运行 `./build-dmg.sh` 生成通用 DMG。 / Run `./build-dmg.sh` to reproduce the universal DMG locally.

## 下载 IPA · Download the IPA

[发行页](https://github.com/yeshiwuyu233/WuyuDisplay/releases)提供 `WuyuDisplay-iPad-unsigned.ipa`。请用自己的 Apple 签名安装，Mac 端可下载安装包或按下方步骤构建。可在项目根目录运行 `./build-ipa.sh` 生成未签名 IPA。

Download `WuyuDisplay-iPad-unsigned.ipa` from [Releases](https://github.com/yeshiwuyu233/WuyuDisplay/releases) and sign it with your Apple account before installing. Use the Mac DMG or build the Mac app as shown below. Run `./build-ipa.sh` from the repository root to build the unsigned IPA locally.

## 准备

在 Mac 上安装完整的 Xcode 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。本次使用 Xcode 27 和 Apple 芯片 Mac 验证。首次构建需要联网获取 Sparkle。若系统只选中了命令行工具，在当前终端设置 `export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"`，按实际安装位置调整。

1. 运行下方「构建」命令，生成工程和 Mac 菜单栏应用。工程与方案沿用 OpenSidecar 名称。
2. 在 Xcode 里选 **OpenSidecariOS → Signing & Capabilities**，启用自动签名，选自己的开发团队。若标识符不可用，换成自己的唯一 Bundle Identifier。选择已连接的 iPad，按 ⌘R。如果设备提示，请按系统说明启用开发者模式或信任开发者。重新生成工程会覆盖 Xcode 内的手动设置。
3. 若要回传麦克风，先完成下方[可选步骤](#mic)。在项目根目录运行 `./run.sh` 启动 Mac 端，然后按[首次连接](README.md#第一次连接)操作。避免同时运行多个 Mac 发送端。

## English

Install the full Xcode app and [XcodeGen](https://github.com/yonaskolb/XcodeGen). This snapshot was built with Xcode 27 on Apple silicon. The first build fetches Sparkle. If only Command Line Tools are selected, set `export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"` in your terminal, adjusting the path as needed.

1. Run the build commands below. Project and scheme names retain the original OpenSidecar prefix.
2. In Xcode, select **OpenSidecariOS → Signing & Capabilities**. Enable automatic signing and choose your team. If the bundle identifier is unavailable, use a unique one. Select your connected iPad and press ⌘R. Follow device prompts for Developer Mode or developer trust. Regenerating the project overwrites manual Xcode settings.
3. For microphone input, do the [optional step](#mic) first. Start the Mac app with `./run.sh` from the repository root, then follow [Your first connection](README.en.md#your-first-connection). Run only one sender at a time.

## 构建 · Build

```sh
git clone https://github.com/yeshiwuyu233/WuyuDisplay.git
cd WuyuDisplay
./generate.sh
xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecarMac \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
open OpenSidecar.xcodeproj
```

<a id="mic"></a>
## 可选麦克风驱动 · Optional microphone driver

仅适用于上述 Apple 芯片 Mac 的本地 Debug 构建。退出发送端，在授予权限前将驱动嵌入应用。重新构建后如驱动丢失，请重复此步骤。只用扬声器可跳过。

For the local Apple silicon Debug build above, quit the sender and embed the driver before granting permissions. Repeat if a rebuild removes the driver. Skip this for speaker playback alone.

```sh
./AudioDriver/build-driver.sh
app="build/Build/Products/Debug/Wuyu Display Dev.app"
ditto dist/WuyuAudio.driver "$app/Contents/Resources/WuyuAudio.driver"
codesign --force --sign - \
  --requirements '=designated => identifier "com.wuyu.display.mac.debug"' \
  --entitlements Mac/OpenSidecarMac.entitlements "$app"
codesign --verify --deep --strict "$app"
```

运行 `./run.sh` 后，在 Mac 音频面板点「一键安装」。此操作需要管理员授权，会将驱动安装到 `/Library/Audio/Plug-Ins/HAL/WuyuAudio.driver` 并重启系统音频服务，短暂中断音频。请避开通话和录音。移除时退出应用，在 Finder 中只移走上述驱动并重启 Mac。

After `./run.sh`, click **一键安装** in the Mac audio panel. This requires administrator approval, installs the driver at `/Library/Audio/Plug-Ins/HAL/WuyuAudio.driver` and restarts system audio. Expect a brief interruption. Avoid active calls or recordings. To uninstall, quit the app, move only that driver out of the HAL folder in Finder and restart the Mac.

## 验证 · Tests

```sh
xcodebuild -project OpenSidecar.xcodeproj -scheme OpenSidecarMac \
  -configuration Debug -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= test
xcrun clang -framework CoreAudio -framework CoreFoundation \
  AudioDriver/test-driver.c -o build/driver-test
build/driver-test
```
