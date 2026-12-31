import { afterAll, beforeAll, expect, test } from "bun:test";
import {
  createNote,
  deleteNote,
  getIndexedByDisk,
  projectSlugs,
  readNoteText,
  resolveNotePath,
  searchNotes,
  updateNote,
  type Viewer,
} from "../memory/api";
import {
  bootNode,
  cursorOf,
  type Node,
  pairNodes,
  pull,
  type Seed,
  seedProject,
  shareTo,
} from "./sync-kit";

let a: Node;
let b: Node;
let seed: Seed;
let viewer: Viewer;
let disk = "";

const search = (node: Node, text: string): string[] =>
  searchNotes(node.db, viewer, { text }).map((n) => n.disk);

function reserveUpdate(node: Node, note: { disk: string; id: string }): () => void {
  const before = readNoteText(node.home, note.disk);
  if (before === null) throw new Error("missing note file");
  node.db.run(
    `INSERT INTO pending_note_updates (disk, note_id, staged_id, before_size, payload, payload_hash)
     VALUES (?, ?, ?, ?, ?, ?)`,
    [note.disk, note.id, "a".repeat(32), Buffer.byteLength(before), "{}", "b".repeat(64)],
  );
  return () => {
    node.db.run("DELETE FROM pending_note_updates WHERE note_id = ?", [note.id]);
  };
}

beforeAll(async () => {
  [a, b] = await Promise.all([bootNode(), bootNode()]);
  await pairNodes(a, b);
  seed = seedProject(a);
  viewer = {
    orgId: seed.orgId,
    memberId: null,
    projectIds: [seed.projectId],
    canWriteGlobal: false,
    canWrite: true,
    actor: "ann",
  };
  await shareTo(a, seed, b, "write");
  await pull(b, a);
});

afterAll(() => {
  a.stop();
  b.stop();
});

test("a project note created on the home arrives with its body and can be searched", async () => {
  const loc = resolveNotePath(
    "/memories/project/ENG/plan.md",
    viewer,
    projectSlugs(a.db, seed.orgId),
  );
  if (loc === null || loc === "dir") throw new Error("bad path");
  disk = loc.disk;
  await createNote(a.db, a.home, { viewer, runId: null }, loc, "# Plan\n\nship the zebra release");
  await pull(b, a);
  expect(search(b, "zebra")).toEqual([disk]);
  expect(readNoteText(b.home, disk)).toBe(readNoteText(a.home, disk));
  expect(getIndexedByDisk(b.db, disk)?.hash).toBe(getIndexedByDisk(a.db, disk)?.hash);
});

test("a write-granted peer edit reaches the home after its reservation is released", async () => {
  const note = getIndexedByDisk(b.db, disk);
  if (!note) throw new Error("missing note");
  updateNote(
    b.db,
    b.home,
    { viewer, runId: null },
    note.id,
    note.hash,
    "# Plan\n\nship the giraffe release",
  );
  const cursor = cursorOf(a, b);
  const release = reserveUpdate(a, note);
  try {
    expect(await pull(a, b)).toEqual({ applied: 0, stale: 0, rejected: 0 });
    expect(cursorOf(a, b)).toBe(cursor);
    expect(search(a, "zebra")).toEqual([disk]);
    expect(search(a, "giraffe")).toEqual([]);
  } finally {
    release();
  }

  await pull(a, b);
  expect(Number(cursorOf(a, b))).toBeGreaterThan(Number(cursor ?? 0));
  expect(search(a, "giraffe")).toEqual([disk]);
  expect(search(a, "zebra")).toEqual([]);
  expect(readNoteText(a.home, disk)).toBe(readNoteText(b.home, disk));
});

test("a reserved note defers its peer deletion and all file writes on the page", async () => {
  const note = getIndexedByDisk(a.db, disk);
  if (!note) throw new Error("missing note");
  const second = resolveNotePath(
    "/memories/project/ENG/second.md",
    viewer,
    projectSlugs(a.db, seed.orgId),
  );
  if (second === null || second === "dir") throw new Error("bad path");
  await createNote(a.db, a.home, { viewer, runId: null }, second, "# Second note");
  deleteNote(a.db, a.home, { viewer, runId: null }, note.id, note.hash);

  const cursor = cursorOf(b, a);
  const before = readNoteText(b.home, disk);
  const release = reserveUpdate(b, note);
  try {
    expect(await pull(b, a)).toEqual({ applied: 0, stale: 0, rejected: 0 });
    expect(cursorOf(b, a)).toBe(cursor);
    expect(getIndexedByDisk(b.db, disk)?.id).toBe(note.id);
    expect(readNoteText(b.home, disk)).toBe(before);
    expect(readNoteText(b.home, second.disk)).toBeNull();
    expect(getIndexedByDisk(b.db, second.disk)).toBeNull();
  } finally {
    release();
  }

  await pull(b, a);
  expect(Number(cursorOf(b, a))).toBeGreaterThan(Number(cursor));
  expect(readNoteText(b.home, second.disk)).toBe(readNoteText(a.home, second.disk));
  expect(getIndexedByDisk(b.db, disk)).toBeNull();
  expect(readNoteText(b.home, disk)).toBeNull();
  expect(search(b, "giraffe")).toEqual([]);
});
