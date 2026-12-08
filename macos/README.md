# GTAVI 电台字幕 · macOS

适用于搭载 Apple 芯片的 Mac，系统要求 macOS 12 或更新版本。应用用 Mac 当前的默认麦克风收音，在本机离线识别并显示中英字幕。电台节目、电台音乐和 NPC 对话库随 App 提供。

## 使用

1. 解压 `GTAVI-Radio-Subtitles-macOS-arm64.zip`，把 `GTAVI Radio Subtitles.app` 拖到「应用程序」。如果系统阻止打开，请在尝试打开后到「系统设置 → 隐私与安全性」点「仍要打开」。构建使用临时签名，未经过 Apple 公证。
2. 把麦克风靠近游戏外放，或者在「系统设置 → 声音 → 输入」选择外接麦克风。打开 App，点击「开始监听」并允许麦克风访问。
3. 要启用警用电台，从上游 [资源包发布页](https://github.com/cuicui-V5/gtavi-radio-zh-android/releases/tag/packs-v1.0.0) 下载 `police_pack.zip`，在窗口点击「导入警用 ZIP…」选择它。随后可以随时勾选或取消「警用电台」。警用库解压后占约 2.21 GB。

## 用 iPhone 看字幕

1. 让 iPhone 和 Mac 接入同一个 Wi-Fi 或路由器，在 Mac 上勾选「共享字幕到 iPhone」。如果 macOS 提示访问本地网络，选择允许。
2. 点击「隔空投送链接…」，选中 iPhone 并接受链接。也可以点「复制链接」，发到 iPhone 后用 Safari 打开。同一个链接可以给多台 iPhone 使用。
3. 在 Mac 上开始监听。网页会自动更新，只传送字幕和识别状态。关闭共享或退出 App 后，旧链接失效。Mac 换网络后，重新开启共享并发送新链接。

## 构建

在装有 Xcode 或 Xcode Command Line Tools 的 Apple 芯片 Mac 上运行：

```sh
bash macos/build.sh
```

脚本会下载并校验上游 `v1.1.1` APK，从中取出基础库，然后生成 `dist/macos/GTAVI Radio Subtitles.app` 和分发用 ZIP。如果已经下载该 APK，可用 `GTAVI_RELEASE_APK=/绝对路径/app-release.apk` 指定文件。GitHub Actions 的 **Build macOS arm64** 也会构建并保存同名 ZIP。
