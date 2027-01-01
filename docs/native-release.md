# Native release packages

Run the `native packages` workflow manually from Actions. Choose `unsigned` for package checks or `signed` when the trusted signing runners are ready. The workflow uploads the selected app packages and SHA-256 files as Actions artifacts. Tag releases use the separate `release` workflow.

Windows and Linux packages are self-contained .NET desktop builds. Extract the archive and run `Harness.Desktop.exe` on Windows or `Harness.Desktop` on Linux. macOS is a universal SwiftUI `.app` inside a DMG. Android is a release APK. iOS is an archive exported as an IPA. Linux packages are always unsigned and have a checksum; the `unsigned` suffix stays in the filename even when the workflow runs in signed mode.

The native packages workflow runs the macOS package check from the final read-only mounted DMG. Signed mode notarizes and staples the DMG before the check and verifies the mounted app signature. The check verifies the minimum OS in each Mach-O slice and starts the bundled Zig backend with a fresh `HARNESS_HOME`. After killing the app, it checks that the backend exits, releases the profile lock and closes its listener. It reopens the same profile, compares the instance ID from `/api/health`, and shuts down the relaunched app normally. See the [macOS client notes](../desktop/macos/README.md) for backend support and open features.

Tag release builds currently produce unsigned macOS and iOS packages and debug and unsigned Android packages. The tag workflow does not import artifacts from the signed native packages workflow. Before using a signed artifact for public distribution, verify the approved signing and target-device receipts for that exact artifact.

## Android signing key

The Android release key is a developer-managed signing key, not a certificate issued by a public authority. The signing helper refuses to replace an existing key directory. If `~/.config/harness/signing/android/` already exists, keep using that key and do not run key creation again. Create the key once on a trusted machine with Android SDK build-tools, Python 3 and a Java keytool:

```sh
scripts/android-release.sh create-key
scripts/android-release.sh sign android/app/build/outputs/apk/release/app-release-unsigned.apk
scripts/check-android-release.sh android/app/build/outputs/apk/release/app-release-unsigned.apk
```

The default key and password files are in `~/.config/harness/signing/android/`, with directory mode `0700` and file mode `0600`. To use another private directory, set `HARNESS_ANDROID_SIGNING_DIR`. Creation uses an exclusive lock and publishes the completed key/password pair with one same-filesystem rename. It rechecks the final directory after acquiring the lock, so a delayed second creator refuses to overwrite a pair that the first creator just published. If interrupted during key generation, the private staging directory and lock are retained. Before removing a stale lock, check for a complete staged pair with `keytool -list -keystore <stage>/release.jks -storepass:file <stage>/password -alias harness-release`; move a verified pair to the configured key directory and then remove the lock. When the final directory already exists, leave it and any verified staged pair in place; the helper will refuse creation and release only the lock it created after rechecking the destination. The helper prints no password. Keep an encrypted backup of both `release.jks` and `password` outside the build machine. Losing either prevents signing updates that install over an existing app. The signed artifact contains only the APK and its basename-based checksum, never the key or password.

`check-android-release.sh` is a runnable signing check. It requires a real release APK and installed Android tools, uses temporary signing directories, races two real key creations and requires exactly one winner, confirms recreation leaves the private key/password unchanged without printing their hashes, signs the APK and checks that the signer fingerprint matches the generated keystore. It also checks concurrent signing to one output, refuses an existing APK or checksum, verifies the checksum, confirms a failed APK verification leaves no final APK or checksum, and tests recovery after an APK was published without its checksum. If signing is interrupted, an `<output>.lock/` directory can remain. Check its `pid` file and confirm that process has exited before removing the stale lock; never remove a lock while its signer is active.

If the signed APK exists but its `.sha256` file is missing, verify the signing process is no longer active and remove its stale lock only after checking the recorded PID:

```sh
lock='path/to/signed.apk.lock'
pid="$(cat "$lock/pid")"
if kill -0 "$pid" 2>/dev/null; then
  printf 'Signing process is still active; leave the lock in place.\n' >&2
  exit 1
fi
rm "$lock/pid"
rmdir "$lock"
scripts/android-release.sh recover-checksum path/to/signed.apk
```

`recover-checksum` verifies the APK signature and confirms its signer matches the configured release key before creating a basename-only checksum. It refuses corrupt or differently signed APKs and never replaces an existing APK or checksum.

For the workflow's signed Android build, provision that directory on a dedicated Linux runner in the `harness-signing` runner group with labels `self-hosted`, `Linux` and `X64`. Keep the key and password outside the checkout and runner artifact directories. Android direct-install updates are tied to this key. A Play Store release would require its separate app-signing setup and account; see [Play App Signing](https://developer.android.com/studio/publish/app-signing#app-signing-google-play).

## Apple and Windows identities

Signed builds require dedicated, access-controlled runners. Do not copy signing files into the repository or workflow artifacts. Set up a GitHub `native-signing` environment with required reviewers, deployment branches restricted to `main`, and admin bypass disabled. Put the runners in an organization runner group limited to `juslintek/harness` and `juslintek/harness/.github/workflows/native-packages.yml@refs/heads/main`; runner labels alone do not restrict access. The workflow targets the group named `harness-signing`. Signed mode is manual and the hosted preflight rejects any ref other than `main` and missing public identity configuration before platform jobs start. It cannot confirm runner availability or inspect runner-local identities; if the restricted runner group or environment protections are unavailable on the account plan, keep signed CI disabled and use the owner-run procedure below. A run with no matching approved runner will remain queued, and that is not signing evidence.

| Platform | Runner | Required configuration |
| --- | --- | --- |
| macOS | `self-hosted`, `macOS`, `ARM64`, `harness-signing` | Install a Developer ID Application identity and configure a `notarytool` keychain profile. Set repository variables `HARNESS_MACOS_SIGNING_IDENTITY`, `HARNESS_MACOS_TEAM_ID` and `HARNESS_NOTARY_PROFILE`. The job checks the app and DMG Team ID and Developer ID authority, submits the DMG for notarization, staples the ticket and runs Gatekeeper assessment. |
| iOS | Same macOS runner | Install an Apple Distribution identity and matching App Store provisioning profile with Push Notifications enabled for `dev.harness.mobile`. Set `HARNESS_IOS_TEAM_ID` and `HARNESS_IOS_PROFILE_NAME`. The job uses manual signing, exports an IPA, then checks the exported app's signer Team ID, Apple Distribution authority, profile name and profile Team ID. |
| Windows | `self-hosted`, `Windows`, `X64`, `harness-signing` | Install a trusted Authenticode certificate in the runner certificate store. Set `HARNESS_WINDOWS_SIGNING_THUMBPRINT`. The job signs the executable with a timestamp, runs Authenticode verification and checks the valid signature's thumbprint. |

The Apple and Windows identities are external prerequisites. Enroll the organization in the [Apple Developer Program](https://developer.apple.com/programs/enroll/), create [Developer ID certificates](https://developer.apple.com/help/account/certificates/create-developer-id-certificates/) for macOS and an [App Store provisioning profile](https://developer.apple.com/help/account/provisioning-profiles/create-an-app-store-provisioning-profile/) for `dev.harness.mobile`, then configure [notarization](https://developer.apple.com/documentation/security/notarizing_macos_software_before_distribution) on the isolated macOS runner. Windows needs an existing trusted Authenticode certificate, or a separately configured [Microsoft Trusted Signing](https://learn.microsoft.com/en-us/azure/trusted-signing/overview) account and certificate profile. The signed-mode preflight fails before platform jobs start when required public identity settings are absent; runner-local certificates, profiles and notary credentials are checked by the signing steps.

If the GitHub account cannot enforce the runner-group and environment restrictions above, do not use signed mode in Actions. Build the unsigned packages with the workflow, then run the corresponding signing and verification steps from `native-packages.yml` on the enrolled owner-controlled host. For macOS, mount the unsigned DMG, copy `Harness.app` out, sign its three resource executables and main executable with the identity above, reassemble the DMG, submit it through `notarytool`, staple and validate it, then run `spctl --assess --type open`. For iOS, use the workflow's `xcodebuild archive` and `-exportArchive` commands on the enrolled Mac with the matching profile, then verify the exported app Team ID and embedded profile. For Windows, run `signtool sign` and `signtool verify`, then confirm `Get-AuthenticodeSignature` reports `Valid` and the configured thumbprint. Android uses the local helper above. Keep the signer and profile files on that host.

Unsigned artifacts are named `unsigned`; they are not suitable for normal end-user installation on platforms that require trusted signing.

The Android signer prints the verified APK certificate fingerprint and compares it with the certificate in the configured release keystore before writing the checksum. Linux .NET archives are checksum-verified only. No package-signing identity or installation format is configured for Linux in this workflow.
