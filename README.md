# Towa for Mac

[简体中文](README.zh-Hans.md) · [Website](https://gettowa.app) · [App Store](https://apps.apple.com/app/id6844894540) · [Download for Mac](https://github.com/Jewel591/Towa/releases/latest/download/Towa.dmg)

**Remotely control your Mac from an iPhone or iPad.** Towa shows your Mac's screen on the device in your hand, so you can check on a build, send a prompt to a coding agent, or work on the desktop away from your desk.

![A MacBook Pro in a coding session, shown live in Towa on an iPad and an iPhone](docs/images/towa.webp)

This repository holds the community source code of the **Mac app**. The iPhone and iPad app is not part of it. `Mac/` is the app, and `Towa/` has the few files for the protocol, pairing and encryption that it shares with the other end.

## Get Towa

Install Towa on both ends. All features are currently free.

| Device | Requires | Get it |
|---|---|---|
| iPhone, iPad | iOS 26 or iPadOS 26 | [App Store](https://apps.apple.com/app/id6844894540) |
| Mac | macOS 26 | [Towa.dmg](https://github.com/Jewel591/Towa/releases/latest/download/Towa.dmg), signed and notarized |

To connect, open Towa on the Mac and allow Screen Recording and Accessibility. Then choose the Mac on your iPhone or iPad and enter the six-digit code it shows. The [setup guide](https://gettowa.app/#setup) has every step.

## How it connects

- Your devices connect directly. Nothing passes through a Towa server, and there is no account.
- On the same network, Towa finds the Mac for you. Elsewhere, put both devices on one private network, such as Tailscale.
- Sessions are encrypted. The [protocol](docs/Towa-LAN.md) (in Chinese) describes pairing, encryption and messages.

## Build from source

You need a Mac with the full version of Xcode. The project is checked in and has no Swift packages to download.

```sh
xcodebuild -project Mac/TowaMac.xcodeproj -scheme TowaMac -destination platform=macOS \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build-for-testing
```

This builds **Towa Community**, which has its own icon and identity and is separate from the official app. See [BUILD.md](BUILD.md) for signing, the microphone driver and tests.

The source is published in snapshots, so it can be behind the latest release. Official builds also include parts that are not published here, such as updates and error reporting.

## License

The source is available under the [Towa Community License 1.0](LICENSE). It is not an OSI-approved open source license.

- **You can** read, change and build it, use it for free yourself or inside your company, and share it for free under the same license.
- **You can't** sell it, charge for access to it, or make it part of a paid product or service.

This is a summary. The license is written in Chinese, and that text is the one that applies. [BRANDING.md](BRANDING.md) covers the name and icon.

## Contribute

Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request. Report security problems privately, as described in [SECURITY.md](SECURITY.md). For help using Towa, go to [support](https://www.weisenjoy.com/support).
