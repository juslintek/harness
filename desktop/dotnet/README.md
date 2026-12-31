# Harness desktop clients

`Harness.Core` is a BCL-only .NET client for the Harness backend. The Avalonia application in
`Harness.Desktop` uses native controls and keeps one in-memory API client for the current server.
It accepts HTTPS remote origins and HTTP only for localhost or a loopback IP. Certificate checks
stay enabled. Server origins, email addresses, verification codes and session cookies are not saved
to disk.

## Windows and Linux native app

Install the .NET 10 SDK. From this directory, build and run the app with:

```sh
dotnet build Harness.Desktop/Harness.Desktop.csproj
dotnet run --project Harness.Desktop/Harness.Desktop.csproj
```

On first launch, enter the Harness server origin. The app checks `/api/health` before showing the
sign-in form. The exact connected origin remains visible during sign-in. Sign in with the default
browser or request an email code and enter it in the app. In Account, choose **Verify identity in
browser** and approve with a passkey for the same account. The app confirms verification after the
server reports fresh verification on the existing desktop session. The server does not reveal whether
an unknown email is registered, so the app does not promise that a code was delivered. Email
delivery depends on the server's SMTP configuration. A server administrator must provision the
first account and configure email delivery before a user can complete sign-in.

Sign out clears the app's local account state even if the server is unavailable; an unconfirmed
server revocation is shown as an error. Closing the window cancels pending requests and disposes
the current API client. The app never starts or stops a remote backend.

The workspace lets a signed-in user choose an organisation and one of its available projects,
including projects granted from another organisation. The board has seven task columns, task
creation and actions, and a native editor for title, description, estimate and assignee. Field saves
use the task's current edit hash; a stale save keeps the draft for explicit review, reapply or
reload. Selection changes cancel stale requests, and losing project access clears the protected
project and task state. Chat has native channel/unread navigation, history paging, threads, message
composition, server-resolved mention insertion, and group/DM creation against the chat API. The
backends support message edits through the chat API. Message editing and revocation in this
client remain open, along with memory, administration and trusted signing.
Instance admins can open **Runs** to start a run with an agent, an absolute repository path on the
server, a prompt, and an optional model. The same screen shows recent runs, details, and events, and
lets admins cancel active runs. When the server requires browser verification, finish verification
and then select **Start run** or **Cancel run** again. **Approvals** shows
requests the server allows the current account to see. If a decision requires verification,
complete **Verify identity in browser** and then choose Approve or Deny again.
The unsigned ARM64 Linux package ran on Debian 12 with fixture-backed browser consent, chat,
board actions, and approval decisions after a native loopback step-up. A separate ARM64 run
used Debian's `xdg-open` and Chromium with a virtual passkey for native sign-in and step-up
of the same session. OIDC, Windows, and Linux x64 workspace execution still need target proof.

## Desktop session check

The assert-based check starts temporary local backends and exercises email sign-in, account state,
logout, cookie isolation, cancellation after the verification cookie is set, pending connection
switches, disposal and incomplete health replies. The browser sign-in and step-up check uses the
TypeScript backend, a software passkey and real desktop loopback callbacks. It checks approval, denial,
cancellation and a server switch during verification. Workspace scenarios use a private TypeScript
server fixture to check organisation and granted-project selection, task actions and editing,
stale-save review, chat message/mention/thread/read/group API flows, realtime refresh, session changes
and revoked-project clearing. The fixture runs
with Bun. It enrolls disposable accounts in ephemeral server homes; it never uses an existing
server or real account.

```sh
dotnet build Harness.Desktop.Check/Harness.Desktop.Check.csproj
dotnet run --project Harness.Desktop.Check/Harness.Desktop.Check.csproj
```

The check looks for `zig/zig-out/bin/harness` in this checkout or a parent directory. To use a
previously built backend binary, set `HARNESS_BIN` to its path. It runs the session against a real
backend and native-control checks under Avalonia Headless. This does not prove Windows or Linux
runtime UI behavior.

## Shared .NET core

- `BackendProcess` starts and stops a locally owned `harness serve` process.
- `ApiClient` validates origins, does not follow redirects, and stores cookies in its own
  in-memory container.
- Core checks against a real backend:

```sh
dotnet run --project Harness.Core.Check
```

The Windows stop path for `BackendProcess`, target-OS behavior and release packaging need separate
verification.
