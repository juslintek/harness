# Harness for macOS

Native SwiftUI shell around the Zig backend. It starts `harness serve` as a child
process on a random loopback port. Sign in with an email code or Continue in Browser.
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

Data lives in `~/Library/Application Support/Harness`. Set `HARNESS_HOME` for a scratch directory.
For first administrator setup, use `harness enroll` in Terminal. Use **Continue in Browser** with
the bundled Zig backend. Its email delivery currently writes to the backend console, and the packaged
app hides those codes. When `HARNESS_SERVER_DIR` selects the development TypeScript server, codes
without SMTP appear in Backend Log.

The sidebar has an organisation picker and a board per project (columns, inspector, move by
context menu or drag and drop, live refresh over WebSocket). Zig serves the board and task
details. Moving tasks still requires the TypeScript backend.

Chat (org channels, teams, projects, groups, DMs) has a channel list with unread badges, messages with
paging ("Load earlier"), a composer (Return sends, Shift-Return newline), threads in the inspector,
New Channel (creates a group with optional members), New Direct Message, peer names for DMs,
and live refresh.
Type @ in a channel or reply to see channel members. Use the arrow keys
and Return or Tab to insert a handle, Escape to close the suggestions, or click a name.
Edit Message and Edit Reply open a separate draft for messages attributed to your account.
Save Changes preserves the original message and thread. The backend checks write access and authorship.

Monitor section: Approvals (shown to instance admins and org owners or admins; the sidebar badge counts
waiting ones) and Runs (instance admins only). Runs is a table with a detail inspector that loads events
incrementally (`?after=<last rowid>`) and refetches on the `runs` and `run:<id>` WebSocket topics. Stop run
asks first. Stopping a run and deciding an approval require a fresh passkey check.
**Verify in Browser** on the Account screen verifies the current app session. There is also
an **Open in Browser** link to do the action in the web app with its own session.
Choose **New Run** in Runs to select an installed, linked agent, enter an absolute repository path
on the Harness server, and supply a prompt and optional model. If the server requires a fresh
passkey check, the app opens browser verification for the current desktop session and keeps the
draft. Select **Start Run** again once verification succeeds. A successful start opens the new
run in the inspector. Use the Bun backend for local run creation on macOS. Zig sandbox launch
currently requires the opt-in Linux runner. Agent account selection and OIDC sign-in against Zig
remain open.

Usage is read-only and available to instance admins. It shows input, output and cache tokens,
event counts and reported USD cost. Group by agent, model or run, and choose the last 7 days,
last 30 days or all time. A group with unreported cost shows Unknown.

Logs searches run events across the instance for instance admins. Results show the event kind,
timestamp and backend-provided snippet, grouped by run. Edit the query to clear the previous
results and cancel any search in progress.

Monitor data is cleared when the backend confirms that a session or role is no longer authorized. A
temporary refresh failure keeps the last snapshot visible as read-only data with a retry message.

Now shows working and queued agent wakeups and recent outcomes for the selected organisation.
The native view is read-only. The other web Now panels remain open.

Memory lists and searches notes in the selected organisation on both backends. Full note
bodies are available on the TypeScript backend. Native note editing remains open.

Policy Proposals lists open, approved, rejected and withdrawn proposals for the selected
organisation on Zig and TypeScript. The view is available to organisation owners and admins.
Effective policy details and editing, and approving or rejecting proposals, remain open.

The native package workflow builds a universal DMG with the Zig backend in `Contents/Resources`.
For Developer ID signing and notarization, see [native release setup](../../docs/native-release.md).

The bundled Zig server shuts down and releases the profile lock if macOS force-quits the app.
Run `scripts/check-macos-package.sh /path/to/Harness.app` on macOS to verify this on the bundle.

Native startup now checks the existing profile for unresolved update receipts and swapping state
before starting the serving backend. Inspection is read-only and does not clear or resume an
interrupted update. Bun and generic launch overrides retain their existing behavior.
The fixed-role control transport, retained-resource bootstrap, durable reservation and Swift owner
dispatcher are implemented. Native peer fixtures cover the owner protocol and its failure paths;
actual native lock handoff, writer drain and coordinator/standby execution still need integration.
The normal app launch continues to use startup-only control until those gates pass.
Installation remains blocked by the [write-safety gate](../../zig/SELFUPDATE.md).

Hiring shows the selected organisation's requests and review status on Zig and TypeScript.
Open a request to read its role requirements, candidate answers and scorecards.
Filing, scoring and deciding requests remain open.

Settings shows members, teams, positions and projects for the selected organisation on Zig and
TypeScript. Organisation owners and admins can create teams and add existing organisation
members to them. Use the sidebar's Project button to create a project.
