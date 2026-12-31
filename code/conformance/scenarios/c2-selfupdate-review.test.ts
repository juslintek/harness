import { expect, test } from "bun:test";
import { mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const root = "/api/selfupdate/requests";
const fixtureBase = "02596fea4b645f5b17138a6d9aecff85ea7b8b01";
const id = "review:fixture";
const status = "awaiting_approval";
const guardedPath = "guard-fixture.txt";
const flagged = [guardedPath];

const reviewPath = (requestId: string) => `${root}/${encodeURIComponent(requestId)}/review`;
const review = (requestId: string, commitSha: string, stat = "") => ({
  id: requestId,
  status,
  commitSha,
  flagged,
  stat,
});

async function fixture(repo: string, rows: Record<string, string>, env?: Record<string, string>) {
  let admin!: SeededSession;
  let member!: SeededSession;
  const server = await boot({
    ...(env ? { env } : {}),
    seed(db) {
      admin = seedSession(db, { admin: true });
      member = seedSession(db, { stepUp: true });
      for (const [requestId, sha] of Object.entries(rows)) {
        db.run(
          `INSERT INTO update_requests (id, repo, branch, commit_sha, status, reason, flagged_paths, created_by, created_at, log)
           VALUES (?, ?, 'reviewed', ?, ?, 'private reason', ?, ?, 1, 'private log')`,
          [requestId, repo, sha, status, JSON.stringify(flagged), admin.userId],
        );
      }
    },
  });
  return { server, admin, member };
}

function git(cwd: string, ...args: string[]): string {
  const result = Bun.spawnSync(["/usr/bin/git", ...args], {
    cwd,
    env: {
      PATH: "/usr/bin:/bin",
      LC_ALL: "C",
      GIT_CONFIG_NOSYSTEM: "1",
      GIT_CONFIG_GLOBAL: "/dev/null",
      GIT_AUTHOR_NAME: "Fixture",
      GIT_AUTHOR_EMAIL: "fixture@example.test",
      GIT_AUTHOR_DATE: "2000-01-01T00:00:00Z",
      GIT_COMMITTER_NAME: "Fixture",
      GIT_COMMITTER_EMAIL: "fixture@example.test",
      GIT_COMMITTER_DATE: "2000-01-01T00:00:00Z",
    },
  });
  if (result.exitCode !== 0) throw new Error(result.stderr.toString());
  return result.stdout.toString();
}

test("C2-selfupdate-review [phase:2] [slice:selfupdate] requires an admin and redacts request metadata on Git failure", async () => {
  const sha = "a".repeat(40);
  const { server, admin, member } = await fixture("https://example.test/unavailable.git", {
    [id]: sha,
  });
  try {
    expect((await api(server).call("GET", reviewPath(id))).status).toBe(401);
    expect((await api(server, member).call("GET", reviewPath(id))).status).toBe(403);
    const plain = api(server, admin);
    const missing = await plain.call("GET", reviewPath("missing"));
    expect(missing.status).toBe(404);
    expect(await missing.json()).toEqual({ error: "not_found" });
    expect(await plain.json("GET", reviewPath(id))).toEqual(review(id, sha));
  } finally {
    await server.stop();
  }
});

test("C2-selfupdate-review [phase:2] [slice:selfupdate] reviews a pinned commit with or without the running build's base", async () => {
  const repo = realpathSync(mkdtempSync(join(tmpdir(), "harness-review-git-")));
  try {
    git(repo, "init", "-q", "--object-format=sha1", "-b", "reviewed");
    git(repo, "commit", "-q", "--allow-empty", "-m", "base");
    expect(git(repo, "rev-parse", "HEAD").trim()).toBe(fixtureBase);
    writeFileSync(join(repo, guardedPath), "reviewed content\n");
    git(repo, "add", ".");
    git(repo, "commit", "-qm", "pinned");
    const pinned = git(repo, "rev-parse", "HEAD").trim();
    const diff = (sha: string) =>
      git(repo, "diff", "--stat", "--no-color", "--no-ext-diff", fixtureBase, sha);

    writeFileSync(join(repo, "moved-only.txt"), "moved content\n");
    for (let i = 0; i < 3050; i++) {
      writeFileSync(join(repo, `fixture-${String(i).padStart(4, "0")}-stat-cap.txt`), "line\n");
    }
    writeFileSync(join(repo, "z".repeat(240)), "wide graph\n".repeat(200));
    git(repo, "add", ".");
    git(repo, "commit", "-qm", "moved");
    const moved = git(repo, "rev-parse", "HEAD").trim();
    const oversized = diff(moved);
    expect(oversized.length).toBeGreaterThan(20_000);
    const unknown = "b".repeat(40);
    const { server, admin } = await fixture(
      repo,
      { [id]: pinned, large: moved, unknown },
      {
        GIT_DIR: join(repo, "absent-git-dir"),
        BUN_OPTIONS: `--define HARNESS_COMMIT='"${fixtureBase}"'`,
        LC_ALL: "C",
      },
    );
    try {
      const client = api(server, admin);
      const pinnedStat = diff(pinned);
      expect(pinnedStat).toContain(guardedPath);
      expect(pinnedStat).not.toContain("moved-only.txt");
      const hasBase =
        process.env.HARNESS_TARGET !== "zig" ||
        process.env.HARNESS_SELFUPDATE_REVIEW_KNOWN_BASE === "1";
      expect(await client.json("GET", reviewPath(id))).toEqual(
        review(id, pinned, hasBase ? pinnedStat : ""),
      );
      expect(await client.json("GET", reviewPath("large"))).toEqual(
        review("large", moved, hasBase ? oversized.slice(0, 20_000) : ""),
      );
      expect(await client.json("GET", reviewPath("unknown"))).toEqual(review("unknown", unknown));
    } finally {
      await server.stop();
    }
  } finally {
    rmSync(repo, { recursive: true, force: true });
  }
});
