# Windows and Linux desktop UI

Status: native widget screens approved by the user on 2026-12-04. The full platform goal in
`tasks/plan.md` remains open.

The requested result is an installable Harness desktop app on Windows and Linux. It must connect
to a supported Harness backend and let its user supervise agents without depending on a terminal
for ordinary work. The existing macOS SwiftUI client continues separately.

## Approved direction

Build native widget screens like the macOS client. The builder's toolkit choice is Avalonia,
using the existing .NET core and backend contracts. `Harness.Core` remains BCL-only; the desktop
application owns its UI dependencies. NuGet currently provides `Avalonia.Desktop` and
`Avalonia.Themes.Fluent` 12.2.1, which will be pinned for the initial application.

The interface must cover the existing board, chat, runs, approvals, memory and administration
workflows. Reusing the backend contracts does not mean embedding the web interface or opening a
browser tab in place of these screens. System-browser authentication remains appropriate for
passkey and OIDC ceremonies, provided the native app receives the verified result.

The current interface is the visual reference:

![Existing Harness board](../../../screenshots/onboarding/board.png)

![Existing Harness approvals](../../../screenshots/onboarding/approvals.png)

## Required native behavior

- First launch offers a usable backend connection flow and explains connection failures.
  Remote connections require HTTPS; HTTP is limited to loopback. Certificate validation stays on.
- Sign-in must authenticate the app that the user is operating. Email-code, passkey and configured
  OIDC flows must work through the actual backend. Opening a separate sign-in page alone does not
  prove that the desktop app received an authenticated session.
- The app exposes the existing product workflows. Project lists include both owned projects and
  projects granted by another organisation. Server authorization remains authoritative.
- Runs and approvals show current state and useful errors. Dangerous actions retain the backend's
  passkey step-up and approval requirements. A failed refresh must not silently look successful.
- Chat, board and other live views refresh through the existing realtime contract. Logout,
  connection changes and revoked sessions close subscriptions and clear the previous user's data.
  A late response from one backend or organisation must not replace another one's state.
- Navigation and forms work by keyboard, controls have accessible names, and status is conveyed
  in words as well as color. Use the existing design system and system fonts.
- A configured backend URL must not require a developer checkout or hand-editing a file for
  normal first use. Connection settings and credentials must not be written into the repository.

## Implementation boundaries

The current `Harness.Core` remains BCL-only. Its validated-origin API can be used by a launcher
or by native controls. Do not duplicate its credential handling or invent a second server API.
This project does not require a new native Windows agent sandbox. Windows may connect to an
existing supported backend; Linux may bundle the supported backend after its install path passes.

The native implementation uses the supported toolkit and current backend contracts.
For system-browser authentication, complete a verified, short-lived, single-use handoff
bound to the initiating app request. Do not put raw session credentials in callback URLs or turn
an email session into a fresh passkey session. Any required backend authentication work is part
of this option, not an item to conceal behind a browser button.

## Proof before completion

Build and install packages on both Windows and Linux. Observe the actual app window, connection,
sign-in, board/chat use, a run lifecycle, an approval with step-up, failure recovery and logout.
Use real ephemeral backends and keep the existing security checks intact. Cross-compilation,
constructor validation and screenshots of the web app alone do not prove a desktop platform.

Verify update/uninstall behavior and absence of orphaned app-owned processes. Record signatures
and package checks separately from application behavior. The missing Apple/Windows trusted
signing identities remain external prerequisites; do not label unsigned packages as signed.

The builder settles ordinary control layout, code organization and packaging commands using
native widgets and existing project conventions. The user's UI choice is approved; implementation
continues through the existing multi-agent goal without another choice of execution method.
