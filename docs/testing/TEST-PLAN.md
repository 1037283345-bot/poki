# Poki integration test build · 15 December 2026

This is an unsigned **test build**, not a release. Use an approved, expendable iPhone and a test Apple Account and team that have never signed your production Poki. Poki Setup can assign the same App Group to apps signed by the same team, even with different bundle IDs. Never replace an existing install, revoke a certificate, or delete data for this test. Do not use an iPad. Use a benign labeled fixture and test data only.

## Download and install

- [ ] Record the iPhone OS/build, Poki build, free/paid profile class, expiry and App Group availability locally. Exclude personal apps from the test and stop on an unexpected target, trust request or signing prompt.
- [ ] Use the **Poki-unsigned** artifact from the `iOS IPA` workflow run on `dev/integration-2026-12-15`. Confirm its commit matches the build announcement. Download and unpack the artifact into a new folder:

  ```sh
  gh run download RUN_ID --repo josssphzhou/poki --name Poki-unsigned --dir poki-integration
  cd poki-integration
  shasum -a 256 -c SHA256SUMS
  ```

  Expect `Poki-external-unsigned.ipa`, `Poki-signing.zip`, and `SHA256SUMS`. This edition has a widget but no packet tunnel. Stop on a checksum mismatch.
- [ ] With only the approved test iPhone connected over USB and unlocked, turn off the loopback VPN/proxy and any loopback recovery Shortcut. Use Poki Setup's bundled CLI to sign and install the local IPA. Trust the host and enable Developer Mode on the test iPhone if prompted. Complete any reboot and unlock. Check the Apple Account and team locally before installing.

  ```sh
  SETUP="/Applications/Poki Setup.app/Contents/MacOS/poki-setup"
  "$SETUP" phones
  "$SETUP" teams
  "$SETUP" install --ipa "$PWD/Poki-external-unsigned.ipa" --signing-zip "$PWD/Poki-signing.zip"
  ```

  If not signed in, sign in to the test Apple Account with Poki Setup first. Do not use `--seed-ddi`, scan a pairing QR code or select a different install source. If this control writes a pairing file, do not use it to claim a clean no-pairing run. Read the actual version/build from **Signing & Updates** on the iPhone after opening the app.
- [ ] **Separate install-only control for poki#1009.** On a separate, new test installation, from a checkout of the integration branch with Node.js 24 or later, run `node bin/install-iphone.mjs run --install-only --json`. This command selects the configured release, **not** the integration IPA. Keep `--install-only` on retries. Expect `scope: installation` and `automation: not_checked`, no model transfer, relay deployment or loopback wait. Record the source and build separately. Don't post the raw JSON.

## Computer Preparation and no-loopback

- [ ] **Clean negative control.** For an independent clean test, sign the same IPA with Poki Setup without running its full install flow. Install the signed app using Xcode's USB installation tool without launching it or attaching a debugger. If these tools mount an image, reboot unplugged before checking the missing-image case. Verify clean app storage, no phone-side pairing file or mirror, and no cached DDI using booleans only. Don't remove production trust or data. If the clean conditions are uncertain, mark this control untested.

  ```sh
  "$SETUP" sign --ipa "$PWD/Poki-external-unsigned.ipa" \
    --signing-zip "$PWD/Poki-signing.zip" --out "$PWD/Poki-lab-signed.ipa" --udid TEST_UDID
  mkdir signed-lab
  ditto -x -k Poki-lab-signed.ipa signed-lab
  xcrun devicectl device install app --device TEST_UDID signed-lab/Payload/Poki.app
  ```

- [ ] On a fresh launch, verify **Computer Preparation** and **Quick Requests** are off in **Settings → Advanced → Testing Options**. Choose **Start with Chat**. Enable Computer Preparation, fully quit and reopen. In this Debug lab build, verify **Let Poki learn** (Teach Poki) is now visible and off by default. No proxy, pairing, image download, automatic recording or renewal prompt should be required. Basic chat, the in-app browser, approved voice/connector actions and a Shortcut should remain usable. A missing image blocks phone input but not basic use.
- [ ] **Mount only.** Close Xcode and other automatic mounting tools. Trust USB and enable UI Automation and Developer Mode with any required restart completed. Run `"$SETUP" ddi --udid TEST_UDID`. Do not reinstall or export a pairing record. Check testmanagerd and Instruments service readiness independently when available. Report any service you could not verify. Unplug, close helpers and turn off wireless debugging before the first prepared launch.
- [ ] **Offline fixture.** Open from the Home Screen with no debugger and no companion. Check for no reflected probes, pairing reads or connection to port 8100. Decline authorization first: expect no input or automatic retry. Stop, reopen and authorize in iOS. Read the fixture label and screenshot, tap once, verify the changed label, type a harmless value and read it back. Use a deterministic local command if available; if a network model is necessary, report internet on but companion and loopback off. Enter any passcode only in the iOS prompt.
- [ ] **Lifetime.** Stop and verify the banner closes. Repeat after background/foreground, termination and cold launch, still unplugged. Verify fresh authorization, no stale approval and no duplicate input. Check voice/client status independently from automation. Passive recording should stay suspended and permitted saved history should remain unchanged.
- [ ] **Reboot.** Reboot disconnected and unlock once. Record the image marker, framework load, authorization and actual read separately. If the image is missing, expect preparation guidance, zero input and continued basic use. Mount only again over USB, unplug and retry. A surviving marker with a failed session is not a pass.
- [ ] **Operation parity:** Compare the existing connected route and the prepared route on approved fixture tasks after disconnect and after cold reopen. Check clear/paste, OCR, gestures, waits, returning to an app, a diverged routine, and safe handoff. Record expected and actual effect, not screen content. Decline and Stop while pending must send nothing.
- [ ] **App names:** Try `find_app`, launch by name, duplicate names, uninstall and foreground refresh with a benign fixture not built into Poki. Partial results do not prove that an app is absent. From the integration checkout, run `cargo build --locked --manifest-path desktop/Cargo.toml -p poki-setup-cli`, then `desktop/target/debug/poki-setup cache-app-names --udid TEST_UDID` on the approved trusted matching test installation. Unplug and reopen. Local names must win, and an unverified cached match must not launch. Report any House Arrest or team errors without sharing inventory.
- [ ] **Trust and disconnect:** Unplug and check basic use, explicit recording gaps and no install replay. Unplugging is not revocation. Test revoked trust only on the approved expendable setup and never reset a personal device. Expect explicit re-trust instructions, not automatic pairing; a revoked client must not resume when Poki comes to the foreground.

## Feature checks

- [ ] **Switch targeting:** Use a harmless labeled switch in Settings or the fixture. Ask Poki to toggle it once from off and once from on. Confirm the visible switch changes each time, not an adjacent row, and the readback agrees. Include a SwiftUI switch if available.
- [ ] **Quick Requests:** With the switch off, check that ordinary text chat still uses its normal route. Turn it on and try an exact known app open and “What iOS version is this?” Confirm the open and the version against the actual app and Settings. An ambiguous or compound request must use the regular route rather than execute part of the request. Verify owner approval and normal unavailable handling are not bypassed.
- [ ] **Teach Poki:** Use Computer Preparation, enable Live Activities and choose the allowed `local.pokimcp.axfixture` app from the [AX fixture project](../../experiments/background-ax-probe/project.yml). Enable **Let Poki learn**, choose a short demonstration, start and authorize locally, and check the indicator. Open the fixture, wait 2 s, toggle Switch, wait 2 s, type `demo` into Field and return within 30 seconds. Review should show two guesses and no original typed value. Remove a guess, discard, and verify there is no skill or History row. Repeat, supply a safe replacement and save. Reset the fixture, do a fresh look, run the skill with `text_1` set to `replayed`, and check both resulting values. An input receipt alone is not a pass.
- [ ] **Teach Poki stop and redaction:** Repeat with a secure field, slider, lost accessibility session, excluded app, dismissed Live Activity and locked screen. Check there is no secret or savable partial skill after sensitive, unsupported or failed reads. Also try refusal, app termination and stopping mid-read: expect no delayed sample or restart. Turning **Let Poki learn** off must discard the draft.
- [ ] **Longer learning (poki#1027):** Request ten minutes on a test iPhone. Record the actual system grant/refusal, start delay, progress, owner cancellation, expiration and last read. No grant must mean no recording and no automatic fallback. Repeat for an hour only if approved. If granted, check the chosen app restriction, lock pause, visible activity, and explicit review before saving a skill or app-scoped note. No passive History write. The separate History background experiments in poki#1021 are not in this build.
- [ ] **Re-signing:** In a separate fixture install with a test identity, use AltStore Classic or SideStore to install and refresh the *same IPA* twice with the same signer and team. Seed a harmless chat/preference and exercise the app/widget shared view before and after each refresh. Check the bundle family, shared data, widget rendering/actions, and profile expiry. Record unavailable app groups or signer limitations explicitly. If SideStore needs a VPN, keep that check separate and turn it off before repeating no-loopback automation. Do not count refresh as developer-image preparation.
- [ ] **Senses:** With prior consent and synthetic records, verify saved activity still reads when Computer Preparation suspends passive collection, a gap doesn't turn into invented context and no new passive records are written for a benign fixture in that state. Verify lock and app exclusion stop capture and prevent a query from returning protected records. Run connected capture separately from no-loopback mode; compare pause, reconnect and resumed capture.
- [ ] **Idle and battery (poki#1028):** On the same unplugged test iPhone, match brightness, network, battery range and thermal state. Finish one call and one task, return Home, lock and lay the phone flat for 30 min. Run matched windows with Screen History **on**, then **off**, and otherwise the same settings. Use an approved working Local Connection and only synthetic data for the History-on arm; Computer Preparation deliberately suspends capture, so do not count that as History on. Record battery percentage at start and end, last task/call end, whether the process actually suspended and time to suspension (or unknown). In separate instrumented runs, also record audio/location assertions at 30 s, background audio duration, wakeups/min, CPU and network bytes. Check chat after unlock. Repeat unplugged overnight without Instruments and compare Settings → Battery with an app-off control. Do not infer suspension or battery improvement from CPU alone.
- [ ] **Keep-alive controls:** Compare separate runs with a pending approval, active task, active voice, trusted client and enabled relay. Check that approvals, notifications and responses still work. On the existing Local Connection route only, opt into Screen History, lock for 10 minutes, request a tunnel check, change Wi-Fi to cellular and unlock. Expect no locked reads, prompt check response, and resumed capture without duplicates. The Rust held-loop fix (poki#1023) is not evidence of suspension or improved battery life. Follow the [battery issue checklist](https://github.com/JosssphZhou/poki/issues/1018) when collecting these results.

## Report back

- [ ] Reply in the announcement thread with **pass / fail / untested per checkbox**, minimum steps to reproduce, iOS version/build, Poki version/build, free/paid profile class, signer, and whether USB, loopback, companion and internet were on. Attach only sanitized error codes or synthetic evidence. Do not share pairing files, Apple Account info, passcodes, profile contents, device IDs, private screenshots or raw installer logs. Repeat on another approved image family or signing class only if available; do not infer support from a different configuration.
