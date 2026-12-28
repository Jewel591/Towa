# Towa for Mac

[简体中文](README.zh-Hans.md) · [Website](https://gettowa.app) · [App Store](https://apps.apple.com/app/id6844894540) · [Download for Mac](https://github.com/Jewel591/Towa/releases/latest/download/Towa.dmg)

**Remotely control your Mac from an iPhone, an iPad, or another Mac.** Towa shows your Mac's screen live on the device you're using, so you can check on a build, send a prompt to a coding agent, or work on the desktop away from your desk.

![A MacBook Pro in a coding session, shown live in Towa on an iPad and an iPhone](docs/images/towa.webp)

All features are currently free. This repository holds the source code of the Mac app. The iPhone and iPad app is not included.

## Features

- **See your Mac live.** Pinch to zoom in up to 6× when text is hard to read.
- **Read code on a phone.** On iPhone, the Mac window you're using resizes to fit your screen. It returns to its original size when you disconnect.
- **Send the next prompt.** Write several lines on your iPhone or iPad, then send them to the front window on your Mac, such as Claude, Codex, or a terminal.
- **Control the desktop by touch.** Tap, scroll, and drag directly, or switch to trackpad mode. Esc, ⌃C, and Command shortcuts sit above the keyboard.
- **Use one Mac from another.** Share one display, keyboard, and trackpad over Thunderbolt, Ethernet, or Wi-Fi.
- **Connect directly.** Sessions are encrypted and don't go through a Towa server. There is no account.

## Get started

Install Towa on both devices.

| Device | Requires | Get it |
|---|---|---|
| iPhone, iPad | iOS 26 or iPadOS 26, or later | [App Store](https://apps.apple.com/app/id6844894540) |
| Mac | macOS 26 or later | [Towa.dmg](https://github.com/Jewel591/Towa/releases/latest/download/Towa.dmg), signed and notarized |

1. **On your Mac**, open Towa and turn on **Share This Mac**. Allow **Screen Recording** to show the screen, and **Accessibility** to control it. macOS 27 calls the second one **Device Control and Data Access**.
2. **On your iPhone or iPad**, join the same network, open Towa, and allow local network access.
3. **Choose your Mac** and enter the six-digit code it shows. You pair only once.

**To use another Mac**, install Towa 0.2 or later on both and connect them to the same network or with a Thunderbolt cable. In 0.3, turn on **Share This Mac** on one and select it under **Other Macs** on the other.

**Away from home**, put your iPhone or iPad and your Mac on one private network, such as Tailscale. On your iPhone or iPad, choose **Connect by Address** and enter your Mac's address on that network.

If another Mac doesn’t appear in the list, choose **Connect by Address…** under **Other Macs** and enter its host name or IP address.

The [setup guide](https://gettowa.app/#setup) covers permissions and connection problems.

## Build from source

You need a Mac with the full version of Xcode. The project is checked in and has no Swift packages to download.

```sh
git clone https://github.com/Jewel591/Towa.git
cd Towa
xcodebuild -project Mac/TowaMac.xcodeproj -scheme TowaMac -destination platform=macOS \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build-for-testing
```

This builds **Towa Community**, which has its own icon and identity and is separate from the official app. See [BUILD.md](BUILD.md) for signing, the microphone driver, and tests.

The source is published in snapshots and can be behind the latest release. Check the version in `Mac/project.yml` before building. Mac-to-Mac connections require 0.2 or later. Connecting by address from a Mac requires 0.3 or later. Official builds also include parts that are not published here, such as updates and error reporting.

`Mac/` is the app. `Towa/` has the few files it shares with the iPhone and iPad app. The [protocol](docs/Towa-LAN.md) (in Chinese) describes pairing, encryption, and messages.

## License

Towa for Mac is source-available under the [Towa Community License 1.0](LICENSE). It is not an OSI-approved open source license.

- **You can** read, change, and build it, use it for free yourself or inside your company, and share it for free under the same license.
- **You can't** commercialize it. Don't sell it, charge for access to it, or build a paid product or service on it. The same applies to modified versions and derivative works.

This is a summary. The license is written in Chinese, and that text applies. An [English translation](LICENSE.en.md) is provided for reference. [BRANDING.md](BRANDING.md) covers the name and icon.

## Contribute

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request. Report security problems privately, as described in [SECURITY.md](SECURITY.md). For help using Towa, go to [support](https://www.weisenjoy.com/support).
