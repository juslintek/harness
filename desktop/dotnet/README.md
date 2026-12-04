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
email sign-in form. The exact connected origin remains visible during sign-in. Request an email
code, then enter it to see the account and active session state. The server does not reveal whether
an unknown email is registered, so the app does not promise that a code was delivered. Email
delivery depends on the server's SMTP configuration. A server administrator must provision the
first account and configure email delivery before a user can complete sign-in.

Sign out clears the app's local account state even if the server is unavailable; an unconfirmed
server revocation is shown as an error. Closing the window cancels pending requests and disposes
the current API client. The app never starts or stops a remote backend.

This checkpoint implements connection, email-code sign-in, account/session display, sign out and
server switching. Native board, chat, runs, approvals, memory, administration, passkey/OIDC handoff,
platform packaging, Windows/Linux runtime verification and signing remain unfinished. The app is
currently unsigned.

## Desktop session check

The assert-based check starts temporary local backends and exercises email sign-in, account state,
logout, cookie isolation, cancellation after the verification cookie is set, pending connection
switches, disposal and incomplete health replies. It enrolls disposable accounts in ephemeral
server homes; it never uses an existing server or real account.

```sh
dotnet build Harness.Desktop.Check/Harness.Desktop.Check.csproj
dotnet run --project Harness.Desktop.Check/Harness.Desktop.Check.csproj
```

The check looks for `zig/zig-out/bin/harness` in this checkout or a parent directory. To use a
previously built backend binary, set `HARNESS_BIN` to its path. It runs the session against a real
backend and a native-control regression under Avalonia Headless. This does not prove Windows or
Linux runtime UI behavior.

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
