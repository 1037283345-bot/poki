# Checking re-signed Poki storage

Use an external build with the widget retained. An AltStore source does not grant entitlements. The unsigned Beta IPA alone is not a prepared Classic artifact. Before testing, confirm the app and widget executables both carry the requested `com.apple.security.application-groups` entitlement from the matching signing archive. A signer must provision the **same** group for both. Do not share provisioning profiles, keys or real user data.

The app and widget resolve the configured group or its unambiguous team-suffixed replacement using the embedded profile and, when present, `ALTAppGroups`. The OS must return a container. A missing or ambiguous group does not authorize another app's group. Update snapshots read the actual extension Info files and still require the profile to authorize the group. Keychain services keep their original names. New items use the OS default access group. Replacement reads the existing item's access group and refuses an ambiguous match. A different team or application identifier cannot recover the original keychain.

## Simulator regression

Run `node --test test/poki-update-info.test.mjs` on macOS. For the end-to-end fixture, use a disposable iPhone simulator and the [iOS build prerequisites](../AGENTS.md). Build `PokiExternal` for testing with `POKI_BUNDLE_ID=org.example.poki.ALTTEAM POKI_APP_GROUP=group.nz.zheha.poki.ALTTEAM` and ad hoc Simulator signing. Use a copy of the built app.

1. In the copy's app and `PlugIns/PokiWidgets.appex` plists set `PokiAppGroup` to `group.nz.zheha.poki` and `ALTAppGroups` to an array containing `group.com.rileytestut.AltStore.ALTTEAM` and `group.nz.zheha.poki.ALTTEAM`. Add a synthetic XML `embedded.mobileprovision` fixture in each bundle with `TeamIdentifier` set to `["ALTTEAM"]` and `Entitlements` containing `com.apple.security.application-groups` set to `["group.nz.zheha.poki.ALTTEAM"]`. This simulates a stale custom key and an exact team match. The fixture is not a device provisioning profile.
2. For each generation 0, 1 and 2, set both `CFBundleVersion` values to 100 plus the generation. Run `codesign --force -s - --timestamp=none` on the widget, then the app. Verify with `codesign --verify --deep --strict`. Install with `xcrun simctl install` on the same simulator without uninstalling.
3. On each launch set `SIMCTL_CHILD_POKI_REFRESH_GENERATION` to the generation and run `-XCTest PokiTests.ResignedStorageTests` using the test bundle injection environment in `native/ios-app/scripts/app-tests.sh`. Both cases must pass without skips. The host checks the embedded widget metadata, reads the preceding generation's shared file, group defaults and keychain value, then writes the next generation. This does not run the widget process or sign with an Apple team.

## Separate device gates

Only on an authorized test phone, repeat independently with AltStore Classic and SideStore. Do not use a production install or replace a certificate belonging to other apps.

1. Use a fresh test identity, keep extensions when prompted and record the app, widget and group identifiers privately. Check the widget ID is a child of the app. Check that the profile and signed entitlements agree on the same group in both targets.
2. Create a disposable account entry and a local chat. Change the in-app display language, start a visible Live Activity and confirm the widget displays the changed language and a fresh shared thumbnail. Do not treat text carried only in the activity payload as a file-sharing test.
3. Refresh in place with the original account. Classic requires AltServer on USB or the same Wi-Fi. SideStore's usual on-phone refresh depends on its own VPN. With VPN unavailable mark that path blocked, not passed. Never use Poki Setup or the phone's SelfSigner in place of the signer being tested.
4. Reopen and check the profile expiry advanced, identifiers stayed stable, account and chat are readable, and a new activity can display changed shared data. Repeat steps 3 and 4 once more. If the current automation path cannot produce the activity, record widget rendering as unverified. Stop on identity drift, a missing entitlement or any request to delete the app.
