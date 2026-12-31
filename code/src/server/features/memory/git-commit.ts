import type { Database } from "bun:sqlite";
import { Buffer } from "node:buffer";
import {
  existsSync,
  lstatSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { redact } from "../logs/api";
import { readCatFileBatch } from "./git-batch";
import { assertSafeVaultRepo, vaultGitArgs, vaultGitEnv } from "./git-safety";
import { hasReservedDisk } from "./note-reservations";
import { diskToLocated } from "./paths";
import { vaultDir } from "./vault";

const GIT_TIMEOUT_MS = 30_000;
// A lock or a full disk is usually gone within seconds, so a failed commit is tried again a few
// times instead of leaving the notes uncommitted until the next write.
const STAGE_CHUNK = 200;
const IDENT = [
  "-c",
  "user.name=harness",
  "-c",
  "user.email=harness@localhost",
  "-c",
  "commit.gpgsign=false",
];

// The vault is writable by anyone who can write a note, so its git metadata is checked again
// before each command, not only at start: a config key or attributes file added later would
// otherwise make the next `git add` run an attacker's filter.
async function git(
  cwd: string,
  args: string[],
  input?: Uint8Array,
): Promise<{ code: number; stdout: Uint8Array; stderr: string }> {
  assertVaultDir(cwd);
  const proc = Bun.spawn(["git", ...vaultGitArgs(cwd), ...IDENT, ...args], {
    cwd,
    // "nothing to commit" is matched below, so the message must not be translated.
    env: { ...vaultGitEnv(), LC_ALL: "C" },
    stdin: input === undefined ? "ignore" : "pipe",
    stdout: "pipe",
    stderr: "pipe",
    timeout: GIT_TIMEOUT_MS,
    killSignal: "SIGKILL",
  });
  if (input !== undefined) {
    const stdin = proc.stdin;
    if (stdin === undefined) throw new Error("git stdin pipe was not created");
    await stdin.write(input);
    stdin.end();
  }
  const [code, stdout, stderr] = await Promise.all([
    proc.exited,
    Bun.readableStreamToArrayBuffer(proc.stdout),
    Bun.readableStreamToText(proc.stderr),
  ]);
  return { code, stdout: new Uint8Array(stdout), stderr };
}

// Staging and cleanup commands go through here: a reset that failed leaves whatever was staged
// by hand in the index, so the attempt is abandoned (and retried) instead of reaching `git commit`.
async function must(dir: string, args: string[]): Promise<string> {
  const res = await git(dir, args);
  if (res.code !== 0)
    throw new Error(
      `git ${args.join(" ")} failed: ${Buffer.from(res.stdout).toString()}${res.stderr}`,
    );
  return Buffer.from(res.stdout).toString();
}

// Everything but folders and notes is ignored, so a stray credentials file in the vault is never
// picked up by a broad `git add`. The rules are always the last lines: gitignore is last match wins,
// so a user's "*.md" after them would otherwise hide every note, and a later "!" rule must follow
// the "*" it carves out of. The user's other lines stay above them.
const IGNORE_RULES = ["*.tmp", "*", "!*/", "!*.md"];

// The file is never written in place: a symlink or a hard link would carry the write to a file
// outside the vault, so the new content goes to a tmp file that a rename then swaps in for the entry
// itself. Only a plain file's own rules are kept; for anything else the tmp is a fresh list.
function writeIgnore(dir: string): void {
  const file = join(dir, ".gitignore");
  const entry = lstatSync(file, { throwIfNoEntry: false });
  const current = entry?.isFile() ? readFileSync(file, "utf8") : "";
  const kept = current.split("\n").filter((l) => !IGNORE_RULES.includes(l));
  while (kept.at(-1) === "") kept.pop();
  const next = `${[...kept, ...IGNORE_RULES].join("\n")}\n`;
  if (entry?.isFile() && next === current) return;
  const tmp = `${file}.${process.pid}.tmp`;
  // "wx" after the rm: a pre-placed symlink at the tmp name is never followed either.
  rmSync(tmp, { force: true });
  writeFileSync(tmp, next, { flag: "wx" });
  if (entry?.isDirectory()) rmSync(file, { recursive: true });
  renameSync(tmp, file);
}

// A .git symlink or "gitdir:" file would point git, and every commit and revert, at a repository
// outside the vault. Nothing is deleted: the operator has to look at it.
export function assertVaultGit(home: string): void {
  assertVaultDir(vaultDir(home));
}

function assertVaultDir(dir: string): void {
  const entry = lstatSync(join(dir, ".git"), { throwIfNoEntry: false });
  if (entry === undefined) return;
  if (entry.isDirectory()) {
    assertSafeVaultRepo(dir);
    return;
  }
  throw new Error(
    `memory vault .git is a ${entry.isSymbolicLink() ? "symlink" : "file"}, not a directory; ` +
      "remove it or replace it with a real repository, then restart",
  );
}

async function initRepo(home: string): Promise<void> {
  const dir = vaultDir(home);
  assertVaultGit(home);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  writeIgnore(dir);
  if (existsSync(join(dir, ".git"))) return;
  const res = await git(dir, ["init", "-q"]);
  if (res.code !== 0)
    throw new Error(`git init failed: ${Buffer.from(res.stdout).toString()}${res.stderr}`);
}

// Memoized so the startup init and the first debounced commit cannot run `git init` twice.
const ready = new Map<string, Promise<void>>();

export function ensureVaultRepo(home: string): Promise<void> {
  let p = ready.get(home);
  if (p === undefined) {
    p = initRepo(home);
    ready.set(home, p);
    p.catch(() => ready.delete(home));
  }
  return p;
}

// Changed or untracked notes, as paths inside the vault. Rename entries carry a second path. A
// failed status throws: an empty list would read as "nothing changed" and skip the commit.
export async function changedNotes(dir: string): Promise<string[]> {
  const status = await must(dir, ["status", "--porcelain", "-z", "--untracked-files=all"]);
  const out: string[] = [];
  const parts = status.split("\0");
  for (let i = 0; i < parts.length; i++) {
    const entry = parts[i] as string;
    if (entry.length < 4) continue;
    if (entry[0] === "R" || entry[0] === "C") i++;
    const path = entry.slice(3);
    const inside = !path.startsWith(".git") && !path.split("/").includes("..");
    if (inside && path.endsWith(".md") && diskToLocated(path) !== null) out.push(path);
  }
  return out;
}

// A file edited by hand since the last commit may hold a secret the watcher has not scrubbed yet;
// syncing it first means only redacted text is ever staged. The syncing function is registered by
// the outside module, which imports this one and so cannot be imported back.
type Syncer = (db: Database, home: string, disk: string) => unknown;
let syncer: Syncer | null = null;

export function setOutsideSyncer(fn: Syncer): void {
  syncer = fn;
}

function scrubOutside(db: Database, home: string, notes: string[]): void {
  if (syncer === null) return;
  for (const disk of notes) syncer(db, home, disk);
}

// Only paths a note can have are staged (never -A), and pathspec magic is switched off so a file
// named like ":(glob)*" cannot widen the match.
async function stageNotes(dir: string, notes: string[]): Promise<void> {
  for (let i = 0; i < notes.length; i += STAGE_CHUNK) {
    await must(dir, ["--literal-pathspecs", "add", "--", ...notes.slice(i, i + STAGE_CHUNK)]);
  }
}

interface StagedNote {
  oid: string;
  path: string;
}

async function stagedNotes(dir: string): Promise<StagedNote[]> {
  const raw = await must(dir, [
    "diff",
    "--cached",
    "--raw",
    "--no-abbrev",
    "--no-renames",
    "-z",
    "--diff-filter=d",
  ]);
  const staged: StagedNote[] = [];
  const parts = raw.split("\0");
  if (parts.at(-1) !== "" || parts.length % 2 !== 1)
    throw new Error("git diff returned malformed staged blob records");
  for (let i = 0; i + 1 < parts.length - 1; i += 2) {
    const header = parts[i] as string;
    const path = parts[i + 1] as string;
    const match =
      /^:\d{6} (100644|100755) (?:[0-9a-f]{40}|[0-9a-f]{64}) ([0-9a-f]{40}|[0-9a-f]{64}) [A-Z]$/.exec(
        header,
      );
    if (match === null) throw new Error("git diff returned malformed staged blob metadata");
    if (path.endsWith(".md") && diskToLocated(path) !== null)
      staged.push({ oid: match[2] as string, path });
  }
  return staged;
}

async function unstageSecretBatch(dir: string, chunk: StagedNote[]): Promise<void> {
  const input = Buffer.from(`${chunk.map(({ oid }) => oid).join("\n")}\n`);
  const res = await git(dir, ["cat-file", "--batch"], input);
  if (res.code !== 0)
    throw new Error(`git cat-file --batch failed: ${res.stderr.trim() || `exit code ${res.code}`}`);
  const contents = readCatFileBatch(
    chunk.map(({ oid }) => oid),
    res.stdout,
  );
  for (let i = 0; i < chunk.length; i++) {
    const { path } = chunk[i] as StagedNote;
    const blob = contents[i] as string;
    if (redact(blob) === blob) continue;
    await must(dir, ["--literal-pathspecs", "reset", "-q", "--", path]);
    console.error(`memory: not committing ${path}: it still holds a secret`);
  }
}

// Last line of defence: whatever got staged is checked as the blob git will store, and a note that
// redaction would still change is unstaged, so a failed rewrite can never reach history.
async function unstageSecrets(dir: string): Promise<void> {
  const notes = await stagedNotes(dir);
  for (let i = 0; i < notes.length; i += STAGE_CHUNK)
    await unstageSecretBatch(dir, notes.slice(i, i + STAGE_CHUNK));
}

// Anything staged by hand before we got here (git add -f ignores the ignore rules) would ride along
// in the commit, so a non-note path is unstaged whatever put it in the index.
async function unstageNonNotes(dir: string): Promise<void> {
  const staged = await must(dir, ["diff", "--cached", "--name-only", "-z"]);
  for (const path of staged.split("\0")) {
    if (path === "" || (path.endsWith(".md") && diskToLocated(path) !== null)) continue;
    await must(dir, ["--literal-pathspecs", "reset", "-q", "--", path]);
    console.error(`memory: not committing ${path}: it is not a note`);
  }
}

// `git add` stages a symlink as mode 120000 and a nested repo as a gitlink (160000), and neither
// is note text, so only regular blobs may reach the commit. Deletions (mode 000000) stay.
async function unstageNonFiles(dir: string): Promise<void> {
  const parts = (await must(dir, ["diff", "--cached", "--raw", "--no-renames", "-z"])).split("\0");
  for (let i = 0; i + 1 < parts.length; i += 2) {
    const newMode = (parts[i] as string).split(" ")[1];
    const path = parts[i + 1] as string;
    if (newMode === "100644" || newMode === "100755" || newMode === "000000") continue;
    await must(dir, ["--literal-pathspecs", "reset", "-q", "--", path]);
    console.error(`memory: not committing ${path}: it is not a regular file`);
  }
}

export async function commitAll(
  home: string,
  message: string,
  db: Database | undefined,
): Promise<boolean> {
  try {
    await ensureVaultRepo(home);
    const dir = vaultDir(home);
    // A rule appended after start (a hand-edited "*.md") would hide every note until restart.
    writeIgnore(dir);
    if (db !== undefined) scrubOutside(db, home, await changedNotes(dir));
    const status = await must(dir, ["status", "--porcelain", "-z", "--untracked-files=all"]);
    if (status.length === 0) return true;
    // Back to HEAD first: tracked notes keep their history, and only what stageNotes adds is staged.
    await must(dir, ["reset", "-q"]);
    const notes = (await changedNotes(dir)).filter((disk) => !hasReservedDisk(db, disk));
    await stageNotes(dir, notes);
    await unstageNonNotes(dir);
    await unstageNonFiles(dir);
    await unstageSecrets(dir);
    const commit = await git(dir, ["commit", "-q", "-m", message]);
    const output = `${Buffer.from(commit.stdout).toString()}${commit.stderr}`;
    if (commit.code !== 0 && !/nothing (added )?to commit/.test(output)) throw new Error(output);
    return true;
  } catch (e) {
    // History is a convenience; a failed commit must not break the write that queued it. A scrub
    // that threw lands here too, so unchecked content is never committed.
    console.error(`memory: git commit failed: ${(e as Error).message}`);
    return false;
  }
}
