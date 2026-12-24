# 从源码构建 Towa Community

[English](BUILD.md)

在安装完整 Xcode 的 Mac 上解压源码，进入含本文件的目录。工程已生成，无需下载 Swift 包。部署目标为 macOS 26 或更高版本。验证环境使用 Xcode 27.3。仅修改工程定义时需要 XcodeGen 2.44.1，运行 `xcodegen generate --spec Mac/project.yml`。

## 无开发者账号的编译检查

```sh
xcodebuild -project Mac/TowaMac.xcodeproj -scheme TowaMac -destination platform=macOS CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build-for-testing
```

此命令生成临时签名的 Mac 应用。将末尾的 `build-for-testing` 换为 `test` 可在本机执行 Mac 单测。

## 在设备上使用

1. 在 Xcode 打开 Mac/TowaMac.xcodeproj，选择 TowaMac 和本机。主机与驱动选择同一开发团队。启动主机后按提示授予屏幕录制和辅助功能权限。辅助功能在 macOS 27 中称为「设备控制和数据访问」。
2. 在 iPhone 或 iPad 上从 [App Store](https://apps.apple.com/app/id6844894540) 安装 Towa。自构建版使用独立身份，需要重新配对。跨网连接需自行提供可达网络。
3. 手机麦克风转发需要有效的 Apple 签名及相同的团队标识。临时签名不能安装或移除系统驱动。正式签名后可执行 `Scripts/check-microphone-driver "/完整路径/TowaCommunity.app"`，在临时目录验证驱动，不改动系统目录。详见 [Mac 权限说明](docs/Towa-Mac.md)。

本版本不包含官方更新、商店推广、远程错误上报和支持服务。请参阅 [品牌说明](BRANDING.zh-Hans.md) 与 [安全说明](SECURITY.zh-Hans.md)。
