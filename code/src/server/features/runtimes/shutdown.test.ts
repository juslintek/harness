import { afterAll, expect, test } from "bun:test";
import { listRunEvents, readBody } from "../logs/api";
import { mintRunToken, verifyRunToken } from "../mcp/api";
import { getRun, HaltedError, recoverRuns, shutdownRuns, startRun, waitForRun } from "./api";
import { agentPid, cleanup, fakeDeps, fixture, gone, transcript } from "./manager-kit";
import { pidIdentity } from "./orphans";
import { insertRun, markRunning, setPid } from "./runs-repo";

afterAll(cleanup);

async function until(check: () => boolean, ms = 8000): Promise<void> {
  const end = Date.now() + ms;
  while (!check()) {
    if (Date.now() > end) throw new Error("condition not met in time");
    await Bun.sleep(25);
  }
}

function pidOf(f: ReturnType<typeof fixture>, runId: string): number | null {
  return (
    f.db.query<{ pid: number | null }, [string]>("SELECT pid FROM runs WHERE id = ?").get(runId)
      ?.pid ?? null
  );
}

async function liveRun(f: ReturnType<typeof fixture>, prompt: string): Promise<string> {
  const id = await startRun(f.db, fakeDeps(f, [{ say: "ready" }, { hang: true }]), {
    agentId: "fake",
    repo: f.repo,
    prompt,
  });
  await until(() => transcript(f, id).includes("ready"));
  return id;
}

test("shutdownRuns kills the agent group, ends the run killed and revokes its token", async () => {
  const x = fixture();
  const deps = fakeDeps(x, [{ say: "up" }, { hang: true }]);
  const id = await startRun(x.db, deps, { agentId: "fake", repo: x.repo, prompt: "go" });
  await until(() => transcript(x, id).includes("up"));
  const pid = pidOf(x, id);
  expect(pid).not.toBeNull();
  await shutdownRuns(x.db, 5000);
  const row = await waitForRun(id);
  expect([row.state, row.reason]).toEqual(["killed", "harness_shutdown"]);
  const ends = listRunEvents(x.db, id).filter(
    (e) => e.kind === "run" && readBody(x.db, e.rowid)?.startsWith("killed"),
  );
  expect(ends).toHaveLength(1);
  expect(gone(agentPid(x, id))).toBe(true);
  const tokens = x.db
    .query<{ n: number }, [string]>("SELECT count(*) AS n FROM run_tokens WHERE run_id = ?")
    .get(id);
  expect(tokens?.n).toBe(0);
});

function orphan(x: ReturnType<typeof fixture>, label: string): { id: string; pid: number } {
  // The trailing `true` keeps sh from exec-ing sleep, so the label stays in the command line.
  const proc = Bun.spawn(["sh", "-c", "sleep 60; true", label], { detached: true });
  const id = Bun.randomUUIDv7();
  insertRun(x.db, { id, taskId: null, agentId: "fake", model: null, repo: x.repo, prompt: "p" });
  markRunning(x.db, id);
  setPid(x.db, id, proc.pid, pidIdentity(proc.pid));
  return { id, pid: proc.pid };
}

test("recoverRuns kills a surviving srt agent group, revokes its token and fails the run", async () => {
  const x = fixture();
  const { id, pid } = orphan(x, "srt-agent");
  const token = mintRunToken(x.db, id, ["report"]);
  expect(verifyRunToken(x.db, token)).not.toBeNull();
  await recoverRuns(x.db, x.home);
  await until(() => gone(pid));
  expect(verifyRunToken(x.db, token)).toBeNull();
  expect(getRun(x.db, id)).toMatchObject({ state: "failed", reason: "harness_restart" });
});

test("recoverRuns leaves a pid alone when it no longer belongs to an srt process", async () => {
  const x = fixture();
  const { id, pid } = orphan(x, "unrelated");
  const token = mintRunToken(x.db, id, ["report"]);
  await recoverRuns(x.db, x.home);
  await Bun.sleep(200);
  expect(gone(pid)).toBe(false);
  expect(verifyRunToken(x.db, token)).toBeNull();
  process.kill(-pid, "SIGKILL");
});

test("once shutdownRuns has begun, startRun is refused, and only for that harness", async () => {
  const x = fixture();
  await shutdownRuns(x.db, 100);
  const refused = startRun(x.db, fakeDeps(x, []), { agentId: "fake", repo: x.repo, prompt: "go" });
  await expect(refused).rejects.toThrow("harness is shutting down");
  await expect(refused).rejects.toBeInstanceOf(HaltedError);

  const other = fixture();
  const id = await startRun(other.db, fakeDeps(other, [{ say: "ok" }]), {
    agentId: "fake",
    repo: other.repo,
    prompt: "go",
  });
  expect((await waitForRun(id)).state).toBe("completed");
});

test("shutdown only stops runs owned by its harness", async () => {
  const first = fixture();
  const second = fixture();
  const third = fixture();
  try {
    const [firstId, secondId] = await Promise.all([
      liveRun(first, "first"),
      liveRun(second, "second"),
    ]);

    const firstPid = agentPid(first, firstId);
    const secondPid = agentPid(second, secondId);
    const firstToken = mintRunToken(first.db, firstId, ["report"]);
    const secondToken = mintRunToken(second.db, secondId, ["report"]);
    expect(verifyRunToken(first.db, firstToken)).not.toBeNull();
    expect(verifyRunToken(second.db, secondToken)).not.toBeNull();

    const stoppingFirst = shutdownRuns(first.db, 5000);
    const thirdId = await liveRun(third, "third");
    const thirdPid = agentPid(third, thirdId);
    const thirdToken = mintRunToken(third.db, thirdId, ["report"]);
    expect(verifyRunToken(third.db, thirdToken)).not.toBeNull();

    await stoppingFirst;

    const firstRow = await waitForRun(firstId);
    expect([firstRow.state, firstRow.reason]).toEqual(["killed", "harness_shutdown"]);
    expect(gone(firstPid)).toBe(true);
    expect(verifyRunToken(first.db, firstToken)).toBeNull();
    expect(
      listRunEvents(first.db, firstId).filter(
        (e) => e.kind === "run" && readBody(first.db, e.rowid)?.startsWith("killed"),
      ),
    ).toHaveLength(1);

    expect(gone(secondPid)).toBe(false);
    expect(verifyRunToken(second.db, secondToken)).not.toBeNull();
    expect((await getRun(second.db, secondId))?.endedAt).toBeNull();
    expect(gone(thirdPid)).toBe(false);
    expect(verifyRunToken(third.db, thirdToken)).not.toBeNull();
    expect((await getRun(third.db, thirdId))?.endedAt).toBeNull();
  } finally {
    await Promise.all([
      shutdownRuns(first.db, 100),
      shutdownRuns(second.db, 100),
      shutdownRuns(third.db, 100),
    ]);
  }
});
