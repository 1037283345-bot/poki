# Poki iPhone App Guide

English | [简体中文](iphone-guide.zh-CN.md) | [繁體中文](iphone-guide.zh-TW.md) | [日本語](iphone-guide.ja.md) | [한국어](iphone-guide.ko.md) | [Español](iphone-guide.es.md)

This guide covers full system requirements, installation details, updating, common questions, known limits, and task examples for the Poki iPhone app.

See what changed in each version in [CHANGELOG.md](../CHANGELOG.md).

## What you need

| | Requirement |
| --- | --- |
| iPhone | iOS 18 or later, so iPhone XS, XR, SE (2nd generation) or newer. Poki has been tested on physical iPhones with iOS 27. |
| Computer | A Mac with macOS 14 or later, or a Windows PC (x64) with Apple Devices or iTunes installed. The agent install on a Mac also needs Node.js 24 or later. |
| Cable and account | A USB data cable and an Apple Account. With a free account the signature lasts 7 days, and Poki Setup can renew it for you. |
| Connection | USB is enough for installation and renewal from Poki Setup. Phone automation, Screen History and installing updates from inside Poki still need a working Local Connection to the iPhone’s developer services. |
| Model account | Your own. Signing in with a ChatGPT Plus or Pro plan is the easiest start. You can also paste an API key from Anthropic, OpenAI, Gemini, DeepSeek, OpenRouter, or OpenCode Go, or use your own OpenAI-compatible server. A Claude subscription cannot sign in, so use an Anthropic API key instead. |

On iOS 27 and later Poki controls the iPhone through its native services. On iOS 18 to 26 it uses an XCTest session instead, which needs UI Automation turned on in the iPhone's Developer settings. The app also installs on iPad with iPadOS 18 or later.

The iPhone app uses your own model account. Your coding agent's subscription does not automatically connect that account to Poki. If you only want Poki MCP in your existing coding agent, follow [MCP installation](install.md) instead; MCP uses that client's model access.

## Installation details

### One-click installation (recommended)

For installation without Local Connection, use [Poki Setup](#with-poki-setup) below. The full agent flow also checks phone automation and asks you to finish model setup.

Tell your agent, such as Claude Code or Codex:

```text
Install Poki on my iPhone from https://github.com/JosssphZhou/poki
```

The agent follows the [install-poki skill](../skills/install-poki/SKILL.md) and runs `bin/install-iphone.mjs`, which does every step it can by itself. You only do what iOS asks of you: type your Apple Account into a Poki Setup window on the Mac, tap Trust and turn on Developer Mode on the iPhone, trust the developer, and open Poki. When Poki first opens it asks for Automation Mode: tap Continue and enter the iPhone passcode. If you cancel, turn Poki on again to be asked again. The agent tells you each step in a sentence when it comes up. A free Apple Account works.

The current installer selects Beta. Historical Stable, Alpha, and Pre-alpha preferences also resolve to Beta. It stops if no Beta is available. Older installed copies of Poki Setup may retain their previous channel behavior; read the version selected by your run.

No Node.js 24, or on Windows? The same prompt works once Poki Setup is installed: the agent then uses the command line tool inside Poki Setup. Poki Setup's own menu also copies a prompt for your agent (`Poki > Copy Prompt for Your Agent` on a Mac, `Settings > Use an agent` on Windows).

If GitHub answers 403 or 429 while the installer reads Poki's releases, it is usually GitHub's hourly limit on anonymous requests, which everyone on your network shares. Switch to another network or proxy node and run it again, or wait an hour.

### With Poki Setup

Download Poki Setup for macOS (`.dmg`) or Windows (`.exe`, contributed by [ZhehanZhang](https://github.com/ZhehanZhang)) from the newest [Beta release](https://github.com/JosssphZhou/poki/releases) that includes the installer, then follow its window. See [Poki Setup](../desktop/README.md) for the steps.

Connect by USB, unlock the phone, tap Trust and follow the Developer Mode and signing prompts. **VPN & Device Management** is where iOS lets you trust the developer. You do not need to install a VPN. On a Mac with Node.js 24 or later, an agent can run `node bin/install-iphone.mjs run --install-only --json` from this checkout for a first install. This skips model transfer, the Local Connection check and relay setup. An installed app is not proof that Poki can control other apps.

### Run your first task

After the installer has verified the installed version and you have finished the local connection and model-account steps, open Poki and send:

```text
Create a new note in Notes titled "Poki Demo" with these three lines: Milk, Eggs, Coffee. Open the note when finished. Leave existing notes unchanged.
```

Check the new note in Notes: the title must be "Poki Demo" and the body must contain Milk, Eggs, and Coffee on separate lines. A completion message alone is not proof. If Notes is unavailable or setup is incomplete, finish that step first. After an interruption, check whether the note already exists before trying again.

## Common questions

**Can I install Poki from Windows?** Yes. Poki Setup for Windows installs, pairs, and renews Poki like the Mac version. Install Apple Devices or iTunes first so the PC can find the iPhone. See [Poki Setup](../desktop/README.md).

**Do I still need the computer after installing?** Without Local Connection, use the original computer and signing account for renewal and updates. Plug in by USB if the paired phone does not appear over Wi-Fi. A new signature does not restore phone automation.

**Does a free Apple Account work, and what is the 7-day limit?** A free account works, but Apple signs apps from it for 7 days only. While it is open, Poki Setup checks for renewal every 6 hours once 2 days or fewer are left, with the password saved, the computer awake and the iPhone reachable. Without a renewal, Poki stops opening when the signature ends, so it warns you in its last 2 days. See [No paid developer account](../skills/install-poki/SKILL.md#no-paid-developer-account).

**Which iPhone and iOS do I need?** iOS 18 or later, so iPhone XS, XR, SE (2nd generation) or newer, and iPad with iPadOS 18 or later. Physical testing so far has been on iOS 27; iOS 18 to 26 use a different control path that has not been tested on a physical iPhone yet. See [Verification and known limits](verification.md).

**Do I need my own model account?** Yes. Sign in with a ChatGPT Plus or Pro plan, or paste an API key from Anthropic, OpenAI, Gemini, DeepSeek, OpenRouter, or OpenCode Go, or use your own OpenAI-compatible server. Talking with Poki also needs a voice model key. See [What you need](#what-you-need).

**No update shows up, for example on a network in mainland China. What now?** Poki looks for updates on GitHub, and some networks cannot reach it or hit GitHub's 403 and 429 limits. Try another network or proxy node, or update from the computer with Renew in Poki Setup. See [Update Poki](#update-poki).

**Will Poki change things on my iPhone, and does it ask first?** Poki works in your real apps and does what you ask, including sending messages, and the screen contents go to the model service you set up. Payments, deletions in menus and confirmation dialogs, and actions in Wallet always need your confirmation. When full screen details are unavailable (for example, a voice tap using only a button name), matching deletions also ask for confirmation. For other sensitive steps, such as sending a message or typing a password, you choose in `Settings > Approvals` how Poki asks, or whether it asks. See [Known issues](#known-issues).

### Open Approvals while composing a message

If the keyboard or dictation covers the chat controls, dismiss the keyboard or stop dictation. Open the conversations drawer, tap **Settings**, then open **Approvals** under **Safety and Access**. After first-run setup, you can also open `poki://approvals` on the iPhone, for example from a Shortcuts action that opens a URL. The link opens the page without changing your approval settings.

If you are using an outside agent, open that page yourself on the iPhone. The agent can give you the link, and approval changes stay in Poki's settings.

## Update Poki

**Keep the original signing identity.** For a Poki Setup installation, use the same computer, Apple Account and developer team that installed this copy. Keep the original signing certificate and its private key in Poki Setup. If the team differs or Setup asks to replace a certificate, stop and check the original installation before continuing. Do not delete the app or revoke a certificate to fix a connection problem. For a third-party installation, renew with the original signer instead.

**Computer renewal does not require Local Connection.** Leave VPN settings alone. Connect and unlock the phone over USB if it does not appear on Wi-Fi. Installing a renewal from inside Poki is a different path and still needs Local Connection.

- **On the iPhone with a working Local Connection.** Open Poki's signing and updates page: `Settings > Signing & Updates` in current builds. Older builds may place it under Connection. When a newer build is out, the page offers to download and install it. If it asks you to sign in first, Poki was installed from a computer and the iPhone does not have your Apple Account yet. Sign in with the account you installed with, or update from the computer instead.
- **From the computer.** Renew in Poki Setup installs the newest build on its channel over the installed app. On a Mac you can also tell your agent "Update Poki on my iPhone"; the install-poki skill has a separate update path that checks the installed version and signing identity first.
- If an update stops at "Finishing the update", swipe Poki away in the app switcher and open it again, then check the version in Settings. If the version did not change, update from Poki Setup on the computer. Do not delete Poki to fix an update: deleting it deletes its conversations.

The release channels and how a build moves from Alpha to Beta are in [Release channels](release-channels.md).

## Try a task

Open Poki and type a task in the message field, such as "Check tomorrow's weather and tell me if I need an umbrella", or tap one of the apps on the home page to start a task in it. Poki works in the app on your screen, shows each step in the Dynamic Island and on the Lock Screen, and asks for approval according to your settings.

You can also call Poki without opening it: press and hold the Action Button to talk to it, or use Talk to Poki and Send Task to Poki from Shortcuts and Siri. A task sent that way replies with a notification. On iPhone Duo in Split View, Poki can work across two apps side by side.

> **Note:** Poki controls your real iPhone. If you ask it to send messages or make payments, it will.

## Known issues

- Poki operates your real iPhone. If you ask it to send messages or make payments, it will. Screen contents are sent to the model service you set up.
- If you cannot sign in to your Apple Account on the iPhone, renew and update from Poki Setup on the computer.
- Physical iPhone support has been verified only on iPhones using the Chinese interface, in portrait orientation. Landscape is not supported.
- This release has not been tested on a physical iPhone below iOS 27, or on an iPad. On older and smaller iPhones, the three-dimensional bear and the home page animations may run warmer or slower. Low Power Mode and Reduce Motion show a still picture of the bear instead.
- With a free Apple Account the signature lasts 7 days. Keep Poki Setup on the computer able to reach the iPhone, or renew by hand before it expires.
- Reading Poki's releases from GitHub can fail with 403 or 429, usually because many people share one network. Switch network or proxy node and try again, or wait an hour.

### Local Connection compatibility

Do not rely on proxy settings to restore a missing connection. [Clash for iOS TestFlight 1.0.21 (247)](https://t.me/clashbyclash/176) removed local loopback. Its [documentation](https://clash.md/zh/guide/config/inbound) limits that setting to other platforms. Older setup steps are not a fix for affected builds.

If Local Connection fails after a restart, use Poki Setup for renewal. A saved pairing record or a downloaded developer disk image does not prove that the phone can reach its own services. Check **Settings > Setup > Local Connection** before trying an automation task.

<details>
<summary>Historical connection settings for older Clash builds only. Not recommended for new installations.</summary>

More limits, with test results, are in [Verification and known limits](verification.md).

### Use Local Connection with Clash for iOS

In Clash for iOS, use the settings for your active configuration.

1. Open **Configuration Center** and tap the info button next to the active configuration.
2. Open **Inbound** and tap **Loopback Address**. Clash TestFlight **1.0.20 (237)** was verified to open **Tunnel Address > Loopback Address** directly.
3. If the row opens **VPN & Routing**, go to **Advanced > Tunnel Address > Loopback Address**. If your version has neither entry, use the YAML method below.
4. Select **Override**, add `10.7.0.1`, and tap **Save**.
5. Reconnect Clash and retry **Local Connection** in Poki.

**Override Range / Coverage** controls the TUN routing range (`route-address`). Enter the Poki address in **Loopback Address**.

Alternatively, edit the active profile's source YAML:

```yaml
tun:
  loopback-address:
    - 10.7.0.1
```

If the profile already defines `tun` or `loopback-address`, merge the address into the existing section or list. Save the profile, disconnect Clash, and reconnect it. Then open Poki's **Settings > Setup > Local Connection** and retry.

If the connection still fails, check **More > Connection Behavior > VPN** in Clash. If local TCP fails repeatedly while **Include All Networks** is enabled, you can test with it off and reconnect. Check whether a Clash module overrides that setting.

Clash automatically adds a host route for the IPv4 loopback address. The address sends connections back to the iPhone itself. For routing details and the effects on IPv6, see [Clash's loopback documentation](https://clash.md/zh/guide/config/inbound). The report in [#873](https://github.com/JosssphZhou/poki/issues/873) verified local HTTP loopback with Clash 1.0.20 (235) on a physical iPhone.

</details>

If Poki shows **Enter Your Passcode Next** when you turn on automation or run the first task, tap **Continue**. If Poki is waiting for confirmation and the alert does not appear, open **Settings > Setup** and tap **Continue** there. Enter your iPhone passcode when iOS asks.

### Recover from a developer image mounted by Xcode

If an automation task on iOS 18 fails with `developer_framework_unavailable` and names `lib_TestingInterop.dylib`, check whether Xcode or another developer tool recently connected to the iPhone. Poki Setup can copy its developer image into Poki while another image remains mounted. Reinstalling Poki does not clear the mounted image.

If Poki Setup has already copied its image, disconnect the USB cable, restart and unlock the iPhone, and verify Local Connection before retrying automation. Open Poki and start a task to trigger the runner's image preparation. The Developer Disk Image page can show that the image is downloaded before the runner has made its tools available.

This recovery worked for the iOS 18.7.3 and Xcode 26.3 combination reported in [#852](https://github.com/JosssphZhou/poki/issues/852).

## Roadmap

This lists directions, not dates. Released features are documented in [CHANGELOG.md](../CHANGELOG.md).

**Released in 0.4 Beta**

- The iPhone app runs tasks without the computer after setup, with approvals on the Lock Screen and in the Dynamic Island.
- Install with your agent or Poki Setup on a Mac or Windows PC, using a free Apple Account.
- Native control on iOS 27 and later, plus web tasks in Poki's built-in browser.
- A home page with the three-dimensional bear, voice conversations, the Action Button, archived conversations, iPhone Duo Split View, adjustable interface size, and dark mode.

**In progress**

- More reliable update delivery and unified update handling.
- The interface in more languages.

**Planned**

- More iPhones, iOS versions, and screen languages verified on real devices.
- More model providers.

## Other tools

[Poki MCP](poki-mcp.md) connects a computer's agent to an iPhone or the iOS Simulator; this earlier tool is no longer updated.

[Poki Agent](poki-mcp.md#try-a-task-with-poki-agent) is the terminal agent with iMessage and Telegram channels; setup and usage remain in the linked guide.

## Disclaimer

Poki is an independent open-source project. It is not affiliated with, or endorsed by, Apple, OpenAI, or the makers of any app or website it operates. iPhone is a trademark of Apple Inc.

Automating third-party apps and websites may violate their terms of service. Decide for yourself whether to use Poki with a given service. You are responsible for what it does on your device and accounts, including messages it sends, changes it makes, and any account restrictions that result.

Poki is provided "as is", without warranty, as set out in the AGPL-3.0 license.

## License

Poki's code is open source under the [AGPL-3.0-only license](../LICENSE).

The Poki bear, the app icon, and Poki's other artwork are not covered by that license. You can use screenshots to write about Poki; a fork needs its own name and artwork. See [BRAND.md](../BRAND.md).

Copyright (c) 2026 Joseph Zhou (周瑟夫) and contributors. Open-source dependencies and third-party assets retain their respective licenses; see [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md). To contribute, see [CONTRIBUTING.md](../CONTRIBUTING.md).
