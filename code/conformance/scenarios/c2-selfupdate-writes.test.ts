import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { api, until } from "../kit/client";
import { openSeedDb, type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const root = "/api/selfupdate/requests";
const unknownBase = "(running commit unknown: every change needs approval)";
type Update = {
  id: string;
  repo: string;
  branch: string;
  commitSha: string;
  status: string;
  flaggedPaths: string[];
  createdBy: string;
  decidedBy: string | null;
};

async function sessions() {
  let stale!: SeededSession;
  let admin!: SeededSession;
  let member!: SeededSession;
  const server = await boot({
    seed(db) {
      stale = seedSession(db, { admin: true });
      admin = seedSession(db, { admin: true, stepUp: true });
      member = seedSession(db, { stepUp: true });
    },
  });
  return { server, stale, admin, member };
}

function git(repo: string, ...args: string[]): string {
  const command = Bun.spawnSync(["/usr/bin/git", "-c", "commit.gpgsign=false", ...args], {
    cwd: repo,
    env: {
      PATH: "/usr/bin:/bin",
      GIT_CONFIG_NOSYSTEM: "1",
      GIT_CONFIG_GLOBAL: "/dev/null",
      GIT_AUTHOR_NAME: "Fixture",
      GIT_AUTHOR_EMAIL: "fixture@example.test",
      GIT_COMMITTER_NAME: "Fixture",
      GIT_COMMITTER_EMAIL: "fixture@example.test",
    },
  });
  if (command.exitCode !== 0) throw new Error(command.stderr.toString());
  return command.stdout.toString().trim();
}

function repository() {
  const repo = realpathSync(mkdtempSync(join(tmpdir(), "harness-update-wire-")));
  git(repo, "init", "-q", "-b", "reviewed");
  mkdirSync(join(repo, "code"));
  writeFileSync(
    join(repo, "code", "package.json"),
    JSON.stringify({
      name: "inert-selfupdate-fixture",
      scripts: { postinstall: "touch branch-code-executed", check: "exit 97" },
    }),
  );
  git(repo, "add", ".");
  git(repo, "commit", "-qm", "fixture");
  return { repo, pin: git(repo, "rev-parse", "HEAD") };
}

test("C2-selfupdate-writes [phase:2] [slice:selfupdate] checks current authority origin and step-up before mutation", async () => {
  const { server, stale, admin, member } = await sessions();
  try {
    for (const path of [root, `${root}/missing/approve`]) {
      expect((await api(server).call("POST", path, { body: {} })).status).toBe(401);
      expect((await api(server, member).call("POST", path, { body: {} })).status).toBe(403);
      const stepUp = await api(server, stale).call("POST", path, { body: {} });
      expect(stepUp.status).toBe(403);
      expect(await stepUp.json()).toEqual({ error: "step_up_required" });
      for (const origin of [null, "https://foreign.test"]) {
        const denied = await api(server, admin).call("POST", path, {
          body: {},
          headers: { origin },
        });
        expect(denied.status).toBe(403);
        expect(await denied.json()).toEqual({ error: "forbidden origin" });
      }
    }
    const client = api(server, admin);
    for (const body of [{}, { repo: "", branch: "main" }, { repo: "/fixture", branch: "" }]) {
      expect((await client.call("POST", root, { body })).status).toBe(400);
    }
    const missing = await client.call("POST", `${root}/missing/approve`);
    expect(missing.status).toBe(404);
    expect(await missing.json()).toEqual({ error: "not_found" });
  } finally {
    await server.stop();
  }
});

test("C2-selfupdate-writes [phase:2] [slice:selfupdate] pins the branch and waits for approval before executing branch code", async () => {
  const { repo, pin } = repository();
  const { server, admin } = await sessions();
  try {
    const client = api(server, admin);
    const unknown = await client.call("POST", root, { body: { repo, branch: "missing" } });
    expect(unknown.status).toBe(400);
    expect(await unknown.json()).toEqual({ error: "unknown_branch" });
    for (const body of [
      { repo: join(repo, "absent"), branch: "reviewed" },
      { repo: `${repo}\0`, branch: "reviewed" },
      { repo, branch: "reviewed\0" },
    ]) {
      const rejected = await client.call("POST", root, { body });
      expect(rejected.status).toBe(400);
      expect(await rejected.json()).toEqual({ error: "unknown_branch" });
    }
    const created = await client.call("POST", root, { body: { repo, branch: "reviewed" } });
    expect(created.status).toBe(202);
    const row = (await created.json()) as Update;
    expect(row).toMatchObject({
      repo,
      branch: "reviewed",
      commitSha: pin,
      createdBy: admin.userId,
    });
    const path = `${root}/${encodeURIComponent(row.id)}`;
    const waiting = await until(async () => {
      const current = await client.json<Update>("GET", path);
      return current.status === "awaiting_approval" ? current : null;
    }, "pinned update approval");
    expect(waiting.commitSha).toBe(pin);
    expect(waiting.flaggedPaths).toEqual([unknownBase]);
    expect(waiting.decidedBy).toBeNull();
    expect(existsSync(join(repo, "code", "branch-code-executed"))).toBe(false);
    expect(existsSync(join(server.home, "bin", "current"))).toBe(false);
    expect((await client.call("POST", `${path}/deny`)).status).toBe(200);
  } finally {
    await server.stop();
    rmSync(repo, { recursive: true, force: true });
  }
});

test("C2-selfupdate-writes [phase:2] [slice:selfupdate] refuses moved approvals busy updates and changed decisions", async () => {
  const { repo, pin } = repository();
  const { server, admin } = await sessions();
  const db = openSeedDb(join(server.home, "harness.db"));
  const id = "approval-fixture";
  const path = `${root}/${id}`;
  try {
    db.run(
      `INSERT INTO update_requests (id,repo,branch,commit_sha,status,created_by,created_at)
       VALUES (?,?,'reviewed',?,'awaiting_approval',?,?)`,
      [id, repo, pin, admin.userId, Date.now()],
    );
    writeFileSync(join(repo, "moved"), "moved branch\n");
    git(repo, "add", ".");
    git(repo, "commit", "-qm", "moved");
    const client = api(server, admin);
    const moved = await client.call("POST", `${path}/approve`);
    expect(moved.status).toBe(409);
    expect(await moved.json()).toEqual({ error: "branch_moved" });
    expect((await client.json<Update>("GET", path)).status).toBe("awaiting_approval");
    git(repo, "switch", "--detach", "-q");
    git(repo, "branch", "-f", "reviewed", pin);
    db.run(
      `INSERT INTO update_requests (id,repo,branch,commit_sha,status,created_by,created_at)
       VALUES ('busy',?,'reviewed',?,'checking',?,?)`,
      [repo, pin, admin.userId, Date.now()],
    );
    const busy = await client.call("POST", `${path}/approve`);
    expect(busy.status).toBe(409);
    expect(await busy.json()).toEqual({ error: "update_in_progress" });
    const createBusy = await client.call("POST", root, { body: { repo, branch: "reviewed" } });
    expect(createBusy.status).toBe(409);
    expect(await createBusy.json()).toEqual({ error: "update_in_progress" });
    db.run("UPDATE update_requests SET status='failed' WHERE id='busy'");
    expect((await client.call("POST", `${path}/deny`)).status).toBe(200);
    const decided = await client.call("POST", `${path}/approve`);
    expect(decided.status).toBe(409);
    expect(await decided.json()).toEqual({ error: "not_awaiting_approval" });
    expect(existsSync(join(repo, "code", "branch-code-executed"))).toBe(false);
  } finally {
    db.close();
    await server.stop();
    rmSync(repo, { recursive: true, force: true });
  }
});
