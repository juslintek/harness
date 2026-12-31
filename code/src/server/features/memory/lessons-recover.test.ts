import "../../test-support/no-git-env";
import { afterEach, expect, test } from "bun:test";
import { createNote, readNote, renameNote, startMemory } from "./api";
import { hashText } from "./frontmatter";
import { getIndexedByDisk } from "./index-repo";
import { loc, noteText, viewer } from "./index-test-kit";
import { proposeLessons } from "./lessons";
import { decideLesson } from "./lessons-decide";
import { finishAcceptedLessons } from "./lessons-recover";
import { close, GOOD, type World, world } from "./lessons-test-kit";
import { syncOutside } from "./outside";
import { reconcile } from "./reconcile";
import { writeReplicatedNote } from "./replicate";
import { readNoteFile, vaultDir, writeNoteFileAtomic } from "./vault";

let w: World;
afterEach(async () => {
  await close(w);
});

async function accepted() {
  w = world();
  const dev = w.agent("dev");
  const lead = w.agent("lead");
  const task = w.doneTask(dev);
  const [lesson] = await proposeLessons(w.db, { memberId: dev.id, runId: null, taskId: task.id }, [
    GOOD,
  ]);
  return { lead, id: lesson?.id as string };
}

const noteCount = () =>
  (w.db.query("SELECT count(*) AS n FROM notes WHERE type = 'lesson'").get() as { n: number }).n;
const noteIdOf = (id: string) =>
  (w.db.query("SELECT note_id FROM lessons WHERE id = ?").get(id) as { note_id: string | null })
    .note_id;

function reserveNote(
  disk: string,
  noteId: string,
  stagedChar: string,
  text: string,
  payload: string,
) {
  w.db
    .query("INSERT INTO pending_note_creates VALUES (?, ?, ?, ?, ?, ?, ?, ?)")
    .run(
      disk,
      noteId,
      `audit-${noteId}`,
      stagedChar.repeat(32),
      hashText(text),
      Buffer.byteLength(text),
      payload,
      hashText(payload),
    );
}

test("a lesson claimed as accepted without a note gets its note on the next start", async () => {
  const { lead, id } = await accepted();
  w.db
    .query("UPDATE lessons SET status = 'accepted', reviewer_id = ?, decided_at = 1 WHERE id = ?")
    .run(lead.id, id);
  reserveNote(`orgs/${w.orgId}/org/corrupt.md`, "unknown-note", "b", "", "invalid json");
  expect(noteCount()).toBe(0);
  await startMemory(w.db, { home: w.home })();
  expect(noteCount()).toBe(1);
  expect(noteIdOf(id)).not.toBeNull();
});

test("a note written before the crash is linked, not written twice", async () => {
  const { lead, id } = await accepted();
  await decideLesson(w.db, w.home, id, { memberId: lead.id, userId: null }, "accept", "ok");
  w.db.query("UPDATE lessons SET note_id = NULL WHERE id = ?").run(id);
  await startMemory(w.db, { home: w.home })();
  expect(noteCount()).toBe(1);
  expect(noteIdOf(id)).not.toBeNull();
});

test("another lesson note of the same task is not taken for the unfinished one", async () => {
  w = world();
  const dev = w.agent("dev");
  const lead = w.agent("lead");
  const task = w.doneTask(dev);
  const [a, b] = await proposeLessons(w.db, { memberId: dev.id, runId: null, taskId: task.id }, [
    GOOD,
    "Pin the bun version in CI because a minor bump changed the test runner output.",
  ]);
  const by = { memberId: lead.id, userId: null };
  await decideLesson(w.db, w.home, a?.id as string, by, "accept", "ok");
  // Same task and same body, so only the lesson id tag can tell the two notes apart.
  w.db.query("UPDATE lessons SET body = ? WHERE id = ?").run(GOOD, b?.id as string);
  w.db
    .query("UPDATE lessons SET status = 'accepted', reviewer_id = ?, decided_at = 1 WHERE id = ?")
    .run(lead.id, b?.id as string);
  await startMemory(w.db, { home: w.home })();
  expect(noteCount()).toBe(2);
  expect(noteIdOf(b?.id as string)).not.toBe(noteIdOf(a?.id as string));
});

test("a failed note_id link keeps the lesson accepted and the next start links the same note", async () => {
  const { lead, id } = await accepted();
  w.db.run(
    "CREATE TRIGGER no_link BEFORE UPDATE OF note_id ON lessons BEGIN SELECT RAISE(ABORT, 'link failed'); END",
  );
  await expect(
    decideLesson(w.db, w.home, id, { memberId: lead.id, userId: null }, "accept", "ok"),
  ).rejects.toThrow("link failed");
  expect(w.db.query("SELECT status FROM lessons WHERE id = ?").get(id)).toEqual({
    status: "accepted",
  });
  expect(noteIdOf(id)).toBeNull();
  expect(noteCount()).toBe(1);
  w.db.run("DROP TRIGGER no_link");
  await finishAcceptedLessons(w.db, w.home);
  expect(noteIdOf(id)).not.toBeNull();
  expect(noteCount()).toBe(1);
});

test("Bun leaves a pending Zig lesson and its reserved path for Zig to finish", async () => {
  const { lead, id } = await accepted();
  const reserved = loc(`orgs/${w.orgId}/projects/${w.projectId}/lessons/zig-promotion.md`);
  const ordinary = loc(`orgs/${w.orgId}/org/bun-note.md`);
  const text = noteText(GOOD, { type: "lesson", id: "zig-note", tags: [`lesson-${id}`] });
  const payload = JSON.stringify({ promotion: { lesson_id: id } });
  w.db
    .query("UPDATE lessons SET status = 'accepted', reviewer_id = ?, decided_at = 1 WHERE id = ?")
    .run(lead.id, id);
  reserveNote(reserved.disk, "zig-note", "a", text, payload);

  const author = viewer(w.orgId, w.human.id, [w.projectId]);
  const ctx = { viewer: author, runId: null };
  const made = await createNote(w.db, w.home, ctx, ordinary, "Bun can still write");
  for (const published of [false, true]) {
    if (published) writeNoteFileAtomic(w.home, reserved.disk, text, null);
    await startMemory(w.db, { home: w.home })();

    expect(syncOutside(w.db, w.home, reserved.disk)).toBeNull();
    expect(reconcile(w.db, w.home)).toEqual({ indexed: 0, removed: 0 });
    await expect(createNote(w.db, w.home, ctx, reserved, "Bun replacement")).rejects.toThrow(
      "note creation is pending",
    );
    expect(() => renameNote(w.db, w.home, ctx, made.note.id, made.note.hash, reserved)).toThrow(
      published ? "target already exists" : "note creation is pending",
    );
    expect(
      writeReplicatedNote(
        w.db,
        w.home,
        { disk: reserved.disk, org_id: w.orgId, project_id: w.projectId },
        "Peer replacement",
      ),
    ).toBe(false);

    expect(getIndexedByDisk(w.db, reserved.disk)).toBeNull();
    expect(noteCount()).toBe(0);
    expect(noteIdOf(id)).toBeNull();
    expect(
      w.db.query("SELECT payload FROM pending_note_creates WHERE disk = ?").get(reserved.disk),
    ).toEqual({ payload });
    expect(w.db.query("SELECT 1 FROM note_writes WHERE disk = ?").get(reserved.disk)).toBeNull();
    expect(readNoteFile(w.home, reserved.disk)).toBe(published ? text : null);
    expect(readNote(w.db, w.home, author, made.note.id).body).toBe("Bun can still write\n");
    const tracked = Bun.spawnSync(["git", "ls-files"], { cwd: vaultDir(w.home) });
    expect(tracked.exitCode).toBe(0);
    expect(tracked.stdout.toString().trim()).toBe(ordinary.disk);
  }
});
