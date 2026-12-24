# Build Towa Community from source

[简体中文](BUILD.zh-Hans.md)

You need a Mac with the full version of Xcode. Open a terminal in the folder that contains this file. The project is already generated, and there are no Swift packages to download. It runs on macOS 26 or later and was last checked with Xcode 27.3.

You need XcodeGen 2.44.1 only if you change the project definition. In that case, run `xcodegen generate --spec Mac/project.yml`.

## Check that it builds, without a developer account

```sh
xcodebuild -project Mac/TowaMac.xcodeproj -scheme TowaMac -destination platform=macOS CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build-for-testing
```

This produces an ad hoc signed Mac app. To run the Mac unit tests, replace `build-for-testing` at the end with `test`.

## Use it with your devices

1. Open `Mac/TowaMac.xcodeproj` in Xcode, then select the TowaMac scheme and your Mac. Choose the same development team for the app and the driver. Start the app and allow Screen Recording and Accessibility when asked. macOS 27 calls the second one Device Control and Data Access.
2. Install Towa on your iPhone or iPad from the [App Store](https://apps.apple.com/app/id6844894540). Your own build has a separate identity, so you need to pair again even if you already use the official app. To connect from another network, you need to provide a network that both devices can reach.
3. To use your iPhone or iPad as a microphone for the Mac, both the app and the driver need a valid Apple signature from the same team. An ad hoc signed build can't install or remove the system driver. After signing, you can run `Scripts/check-microphone-driver "/full/path/to/TowaCommunity.app"`. It checks the driver in a temporary folder and doesn't change system folders. See the [notes on the Mac app](docs/Towa-Mac.md) (in Chinese).

This version does not include official updates, App Store promotion, remote error reporting, or support. See [BRANDING.md](BRANDING.md) and [SECURITY.md](SECURITY.md).
