# Harness for macOS

Native SwiftUI shell around the Zig backend. It starts `harness serve` as a child
process on a random loopback port and signs in with the email code flow.
macOS 14+, Swift 6, no third-party dependencies.

Build the backend (about 2 minutes):

    cd zig && zig build -Doptimize=ReleaseSafe -Dembed-ui=false

Tests run against the real binary (`HARNESS_BIN`, else `zig/zig-out/bin/harness`;
a missing binary fails the tests):

    cd desktop/macos && swift test

Run the app:

    cd desktop/macos && HARNESS_BIN=$PWD/../../zig/zig-out/bin/harness swift run HarnessMac

Against the TypeScript server instead (needs bun and `bun install` in `code/`):

    cd desktop/macos && HARNESS_SERVER_DIR=$PWD/../../code swift run HarnessMac

`swift test` also boots that server on a home seeded by `Tests/support/seed.ts`; it fails, not
skips, when bun or `code/node_modules` is missing.

Data lives in `~/Library/Application Support/Harness`; set `HARNESS_HOME` for a scratch directory
(`HOME` does not move it). Packaged mode expects configured SMTP and does not show sign-in codes in
Backend Log. For first administrator setup, use `harness enroll` in Terminal. When `HARNESS_SERVER_DIR`
explicitly selects the development TypeScript server, codes without SMTP appear in Backend Log.

The sidebar has an organisation picker and a board per project (columns, inspector, move by
context menu or drag and drop, live refresh over WebSocket). The Zig backend answers 501 for
these and the app says so.

Chat (org channels, teams, projects, groups, DMs) has a channel list with unread badges, messages with
paging ("Load earlier"), a composer (Return sends, Shift-Return newline), threads in the inspector,
New Channel (creates a group) and live refresh. Same 501 handling as the board.

Monitor section: Approvals (shown to instance admins and org owners or admins; the sidebar badge counts
waiting ones) and Runs (instance admins only). Runs is a table with a detail inspector that loads events
incrementally (`?after=<last rowid>`) and refetches on the `runs` and `run:<id>` WebSocket topics. Stop run
asks first. Starting a run, stopping one and deciding an approval all need a fresh passkey check, which an
email-code session never has; the app shows that and offers "Open in Browser" (`/#/runs/<id>`,
`/#/approvals/<id>`). The browser has its own session, so it needs a passkey sign-in there. Native passkey
and OIDC sign-in remain unfinished. There is no New Run for the same reason.

Monitor data is cleared when the backend confirms that a session or role is no longer authorized. A
temporary refresh failure keeps the last snapshot visible as read-only data with a retry message.

Not done: Now screen, Memory, Logs, Usage, Hiring, Policies, Settings, chat @mentions, message editing,
starting a DM, picking members for a new group, DM names shown as the other person, an `.app` bundle
with the binary in `Contents/Resources`,
code signing, and cleanup of a backend left behind when the app is SIGKILLed.
