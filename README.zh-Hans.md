# Towa for Mac

[English](README.md) · [官网](https://gettowa.app/zh-Hans) · [App Store](https://apps.apple.com/app/id6844894540) · [下载 Mac 版](https://github.com/Jewel591/Towa/releases/latest/download/Towa.dmg)

**在 iPhone 和 iPad 上，远程控制你的 Mac。** Towa 把 Mac 的画面显示在你手中的设备上。离开书桌，也能查看进度、给编程助手发提示词，或直接操作桌面。

![一台 MacBook Pro 正在进行编程会话，iPad 和 iPhone 上的 Towa 实时显示同一个桌面](docs/images/towa.webp)

本仓库是 **Mac 版**的社区源码，不包含 iPhone 和 iPad 版。`Mac/` 是应用本身，`Towa/` 只有协议、配对与加密等两端共用的少量文件。

## 获取 Towa

两端都要安装。目前全部功能免费。

| 设备 | 系统要求 | 下载 |
|---|---|---|
| iPhone、iPad | iOS 26 或 iPadOS 26 | [App Store](https://apps.apple.com/app/id6844894540) |
| Mac | macOS 26 | [Towa.dmg](https://github.com/Jewel591/Towa/releases/latest/download/Towa.dmg)，已签名并公证 |

连接时，先在 Mac 上打开 Towa，允许屏幕录制和辅助功能，再在 iPhone 或 iPad 上选择这台 Mac，输入它显示的六位数配对码。完整步骤见[设置指南](https://gettowa.app/zh-Hans#setup)。

## 如何连接

- 两台设备直接相连，不经过 Towa 服务器，也不需要账户。
- 在同一网络中，Towa 会自动找到你的 Mac。在外时，让两端加入同一个专用网络，例如 Tailscale。
- 会话全程加密。配对、加密与消息格式见[协议说明](docs/Towa-LAN.md)。

## 从源码构建

需要一台装有完整 Xcode 的 Mac。工程已生成，无需下载 Swift 包。

```sh
xcodebuild -project Mac/TowaMac.xcodeproj -scheme TowaMac -destination platform=macOS \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build-for-testing
```

构建出的是 **Towa Community**，它使用独立的图标和应用标识，与官方版互不影响。签名、麦克风驱动与测试见 [BUILD.md](BUILD.md)。

源码按快照发布，可能落后于最新正式版。官方版还包含未在这里公开的部分，例如更新和错误上报。

## 许可

源码采用 [Towa 社区许可协议 1.0](LICENSE)。它不是 OSI 认可的开源许可证。

- **可以**：查看、修改和构建，供个人或公司内部免费使用，并按同一协议免费分享。
- **不可以**：出售、对使用收费，或把它做进收费的产品或服务。

以上为摘要，以许可协议全文为准。名称与图标的使用见 [BRANDING.md](BRANDING.md)。

## 参与贡献

提交拉取请求前，请先阅读[贡献指南](CONTRIBUTING.md)。安全问题请按[安全说明](SECURITY.md)私下报告。使用中遇到问题，请前往[支持页面](https://www.weisenjoy.com/support)。
