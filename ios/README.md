# Harness for iPhone and iPad

Use iOS or iPadOS 18 or later. Connect to the exact HTTPS origin configured on your Harness server. On a phone, localhost refers to the phone itself.

1. In Harness on the web, open your account and start mobile pairing.
2. On the device, choose Connect, then Open Connect & Pair. Scan the QR code or paste the server address and pairing code. For a new account, choose enrollment and save the recovery codes before closing the sheet.
3. Confirm the organization in the header. Use Workspace → Account to manage paired devices. Forget removes the session from this device. Revoke invalidates the device session on the server.

For notifications, enable Push Notifications on the Apple app ID and use the matching provisioning profile. Open Workspace → Account → Push Targets & Relay, enable notifications, then enter the [relay URL and signing key](../docs/distribution.md#self-hosting-toolspush-relayrelayts-for-apnsfcm). Debug builds use the APNs sandbox. Distribution builds use production.

## Build and verify

Run `xcodegen generate` in this directory and open `Harness.xcodeproj`. For a physical device select a development team with a matching app ID and profile. An unsigned CI archive cannot be installed on a stock device. See [native release signing](../docs/native-release.md) for distribution.

The iPhone and iPad CI jobs each build both test targets, start a temporary Bun server and check that approving a request and posting a message changed its database. To reproduce on a configured simulator host, run `HARNESS_IOS_UDID=<simulator-udid> bun scripts/gate-mobile.ts --ios-only` from `code/` after installing the locked Bun dependencies.

Before distribution, test the signed build on hardware. Check camera pairing, a biometric prompt for a sensitive action, session restoration after relaunch, and approval notification actions with the app closed. The foreground local hub is for temporary testing. Run agent processes on the server.
