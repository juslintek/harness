# Native desktop chat proof

The before and after frames show the actual Avalonia `MainWindow` controls at 1180×820, rendered with Avalonia Headless and Skia on macOS against disposable fake data. The before frame is from `71397d0e`; the after frame is from `0b473eba2266a352c449bf4b8dd78e86966eb964`. These frames show the Chat UI change. They do not prove a native OS window or Windows/Linux GUI behavior.

![Before the Chat UI change](before.png)

![After the Chat UI change](after.png)

The Linux frame is a direct capture from the unchanged Linux ARM64 package running in an X11 window on Debian 12 under Xvfb. It was built from `0b473eba2266a352c449bf4b8dd78e86966eb964`, native package run [47558461686](https://github.com/juslintek/harness/actions/runs/47558461686), job `145794027370`, artifact `15949070515`. The artifact ZIP SHA-256 is `29130fff92d9d39a523de0240960b0bf60e22ec9886b2d6b293f73010265fffd`; the packaged tar SHA-256 is `ceb220c1884e0e8fb5cfb413092b6d09eb8355877d42169727ab2486b6ccd51d`. Both matched the recorded GitHub/package and VM checksums. The frame is unaltered.

![Linux ARM64 native thread reply](linux-arm64-thread-reply.png)

The disposable localhost fixture used fake accounts, organisation, project, tasks and messages. The Linux app showed the expected unreachable-origin error, signed in using the fixture's private email-code pipe, selected the fake Owner project, loaded the board and chat, sent a root message and a thread reply. Both writes returned HTTP 201; a read-only SQLite check confirmed both fake records and the thread relationship. No real email, external account, provider or agent was used. The app session used only in-memory cookies. The owned VM processes and temporary data were removed; installed test dependencies remain.

## Reproduction

For the packaged Linux UI proof, run the published Linux ARM64 app on Debian 12 with X11/Xvfb and the existing disposable TypeScript fixture, sign in with the fixture's email-code flow, select the seeded Owner organisation and project, open the general chat, send a root message, open its thread, and send a reply. Confirm the two HTTP 201 fixture receipts and their SQLite rows. The screenshot is a direct capture of that window.

For the automated desktop checks, from `desktop/dotnet` run:

```sh
dotnet build Harness.Desktop.Check/Harness.Desktop.Check.csproj
dotnet run --project Harness.Desktop.Check/Harness.Desktop.Check.csproj
```

This runs the existing real-backend and Avalonia Headless checks, including Chat message, mention, thread and read flows. The checker requires Bun and looks for `zig/zig-out/bin/harness` in this checkout or a parent directory; set `HARNESS_BIN` to a previously built backend if needed. See [desktop client instructions](../../desktop/dotnet/README.md) and the [native desktop plan](../superpowers/plans/2026-12-04-native-desktop.md).

The one-off macOS capture used a local temporary capture patch and is not part of this repository. Its private reproduction scripts are machine-local; they are not commands for a clean checkout.
