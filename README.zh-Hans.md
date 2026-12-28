# Towa for Mac

[English](README.md) · [官网](https://gettowa.app/zh-Hans) · [App Store](https://apps.apple.com/app/id6844894540) · [下载 Mac 版](https://github.com/Jewel591/Towa/releases/latest/download/Towa.dmg)

**在 iPhone、iPad 或另一台 Mac 上，远程控制你的 Mac。** Towa 把 Mac 的画面实时显示在你正在用的设备上。离开书桌，也能查看进度、给编程助手发提示词，或直接操作桌面。

![一台 MacBook Pro 正在进行编程会话，iPad 和 iPhone 上的 Towa 实时显示同一个桌面](docs/images/towa.webp)

目前全部功能免费。本仓库是 Mac 版的源码，不包含 iPhone 和 iPad 版。

## 功能

- **实时查看 Mac 画面。** 看不清时，双指张开最多可放大到 6 倍。
- **在手机上看清代码。** 在 iPhone 上，正在使用的 Mac 窗口会自动适配手机屏幕，断开后恢复原来的大小。
- **发送下一条提示词。** 在 iPhone 或 iPad 上写好多行内容，发送到 Mac 当前的窗口，例如 Claude、Codex 或终端。
- **用手指直接操作桌面。** 可以轻点、滚动和拖移，也可以切换到触控板模式。Esc、⌃C 和 Command 快捷键就在键盘上方。
- **在一台 Mac 上使用另一台 Mac。** 通过雷雳、有线网络或 Wi-Fi 连接，共用一台显示器、键盘和触控板。
- **设备之间直接连接。** 会话全程加密，不经过 Towa 服务器，也不需要账户。

## 开始使用

两台设备都要安装 Towa。

| 设备 | 系统要求 | 下载 |
|---|---|---|
| iPhone、iPad | iOS 26、iPadOS 26 或更高版本 | [App Store](https://apps.apple.com/app/id6844894540) |
| Mac | macOS 26 或更高版本 | [Towa.dmg](https://github.com/Jewel591/Towa/releases/latest/download/Towa.dmg)，已签名并经 Apple 公证 |

1. **在 Mac 上**打开 Towa，打开**共享这台 Mac**。允许**屏幕录制**以显示画面，允许**辅助功能**以进行控制。后者在 macOS 27 中称为**设备控制和数据访问**。
2. **在 iPhone 或 iPad 上**连接同一网络，打开 Towa，允许访问本地网络。
3. **选择你的 Mac**，输入它显示的六位数配对码。只需配对一次。

**使用另一台 Mac**：两台都安装 Towa 0.2 或更高版本，连接同一网络或用雷雳线相连。在 0.3 版中，在一台上打开**共享这台 Mac**，在另一台的**其他 Mac**中选择它。

**不在家时**：让 iPhone 或 iPad 与 Mac 加入同一个专用网络，例如 Tailscale。然后在 iPhone 或 iPad 上选择**通过地址连接**，输入 Mac 在该网络中的地址。

如果另一台 Mac 没有出现在列表中，在「其他 Mac」中选择「通过地址连接…」，输入对方的主机名或 IP 地址。

权限说明与连接问题见[设置指南](https://gettowa.app/zh-Hans#setup)。

## 从源码构建

需要一台装有完整 Xcode 的 Mac。工程已生成，无需下载 Swift 包。

```sh
git clone https://github.com/Jewel591/Towa.git
cd Towa
xcodebuild -project Mac/TowaMac.xcodeproj -scheme TowaMac -destination platform=macOS \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build-for-testing
```

构建出的是 **Towa Community**，它使用独立的图标和应用标识，与官方版互不影响。签名、麦克风驱动与测试见 [BUILD.zh-Hans.md](BUILD.zh-Hans.md)。

源码按快照发布，可能落后于最新正式版。构建前请查看 `Mac/project.yml` 中的版本号。Mac 互联需要 0.2 或更高版本，从 Mac 通过地址连接需要 0.3 或更高版本。官方版还包含未在这里公开的部分，例如更新和错误上报。

`Mac/` 是应用本身，`Towa/` 是与 iPhone 和 iPad 版共用的少量文件。配对、加密与消息格式见[协议说明](docs/Towa-LAN.md)。

## 许可

源码采用 [Towa 社区许可协议 1.0](LICENSE)。它不是 OSI 认可的开源许可证。

- **可以**：查看、修改和构建，供个人或公司内部免费使用，并按同一协议免费分享。
- **不可以**：商业化。不得出售、对使用收费，或在它的基础上开发收费的产品或服务。修改版和衍生作品同样适用。

以上为摘要，以许可协议全文为准。名称与图标的使用见 [BRANDING.zh-Hans.md](BRANDING.zh-Hans.md)。

## 参与贡献

提交拉取请求前，请先阅读[贡献指南](CONTRIBUTING.zh-Hans.md)。安全问题请按[安全说明](SECURITY.zh-Hans.md)私下报告。使用中遇到问题，请前往[支持页面](https://www.weisenjoy.com/support)。
