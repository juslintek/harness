import { expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { bootApi } from "../../test-support/api-kit";
import { createProject } from "../orgs/api";

async function setup() {
  const k = bootApi();
  const owner = await k.user();
  const org = k.org(owner, "acme");
  const project = createProject(k.db, { orgId: org.id, key: "web", name: "Web" });
  const base = `/api/projects/${project.id}/tasks`;
  const task = await (await k.call(owner, "POST", base, { title: "original" })).json();
  return { k, owner, org, task, base };
}

test("conditional task edits reject an older detail and concurrent writes have one winner", async () => {
  const { k, owner, org, task } = await setup();
  const other = await k.user();
  k.join(org.id, other, "member", "other");
  const url = `/api/tasks/${task.id}`;
  const firstRead = await (await k.call(owner, "GET", url)).json();
  const secondRead = await (await k.call(other, "GET", url)).json();
  expect(firstRead.editHash).toMatch(/^[0-9a-f]{64}$/);
  expect(firstRead.editHash).toBe(
    createHash("sha256")
      .update(
        JSON.stringify([
          firstRead.task.id,
          firstRead.task.title,
          firstRead.task.description,
          firstRead.task.estimateMinutes,
          firstRead.task.assigneeId,
        ]),
        "utf8",
      )
      .digest("hex"),
  );
  expect(secondRead.editHash).toBe(firstRead.editHash);

  const winner = await k.call(owner, "PATCH", url, {
    baseHash: firstRead.editHash,
    title: "winner",
  });
  expect(winner.status).toBe(200);
  const stale = await k.call(other, "PATCH", url, {
    baseHash: secondRead.editHash,
    title: "loser",
  });
  expect(stale.status).toBe(409);
  expect(await stale.json()).toEqual({ error: "stale_edit" });
  expect((await (await k.call(owner, "GET", url)).json()).task.title).toBe("winner");

  const concurrentBase = await (await k.call(owner, "GET", url)).json();
  const writes = await Promise.all([
    k.call(owner, "PATCH", url, { baseHash: concurrentBase.editHash, title: "one" }),
    k.call(other, "PATCH", url, { baseHash: concurrentBase.editHash, title: "two" }),
  ]);
  expect(writes.map((response) => response.status).sort()).toEqual([200, 409]);
  const stored = await (await k.call(owner, "GET", url)).json();
  const successfulWrite = writes.find((response) => response.status === 200);
  if (!successfulWrite) throw new Error("concurrent conditional write had no winner");
  const successfulTitle = (await successfulWrite.json()).title;
  expect(stored.task.title).toBe(successfulTitle);
});

test("edit hashes cover editable fields but ignore comments, moves and checkout", async () => {
  const { k, owner, org, task } = await setup();
  const assignee = await k.user();
  const member = k.join(org.id, assignee, "member", "assignee");
  const url = `/api/tasks/${task.id}`;
  const hash = async (): Promise<string> =>
    (await (await k.call(owner, "GET", url)).json()).editHash;
  const initialHash = await hash();
  const comment = await k.call(owner, "POST", `${url}/comments`, { body: "comment" });
  expect(comment.status).toBe(201);
  expect((await (await k.call(owner, "GET", url)).json()).comments[0].body).toBe("comment");
  const move = await k.call(owner, "POST", `${url}/move`, { to: "todo" });
  expect(move.status).toBe(200);
  expect((await (await k.call(owner, "GET", url)).json()).task.status).toBe("todo");
  const checkout = await k.call(owner, "POST", `${url}/checkout`);
  expect(checkout.status).toBe(200);
  expect((await (await k.call(owner, "GET", url)).json()).task.holderId).toBe(org.owner.id);
  const release = await k.call(owner, "POST", `${url}/release`);
  expect(release.status).toBe(200);
  expect((await (await k.call(owner, "GET", url)).json()).task.holderId).toBeNull();
  expect(await hash()).toBe(initialHash);

  const sameTimestamp = 1_800_000_000_000;
  k.db.exec(`CREATE TRIGGER task_edit_test_fixed_timestamp AFTER UPDATE OF title, description,
    estimate_minutes, assignee_id ON tasks BEGIN
      UPDATE tasks SET updated_at = ${sameTimestamp} WHERE id = NEW.id;
    END`);
  k.db.run("UPDATE tasks SET updated_at = ? WHERE id = ?", [sameTimestamp, task.id]);
  for (const patch of [
    { title: "changed" },
    { description: "changed" },
    { estimateMinutes: 5 },
    { assigneeId: member.id },
  ]) {
    const before = await hash();
    const response = await k.call(owner, "PATCH", url, patch);
    expect(response.status).toBe(200);
    expect((await response.json()).updatedAt).toBe(sameTimestamp);
    const after = await (await k.call(owner, "GET", url)).json();
    expect(after.task.updatedAt).toBe(sameTimestamp);
    expect(after.editHash).not.toBe(before);
  }
});

test("conditional edits keep patch omission and null clearing semantics", async () => {
  const { k, owner, org, task } = await setup();
  const assignee = await k.user();
  const member = k.join(org.id, assignee, "member", "assignee");
  const url = `/api/tasks/${task.id}`;
  const first = await (await k.call(owner, "GET", url)).json();
  expect(
    (
      await k.call(owner, "PATCH", url, {
        baseHash: first.editHash,
        description: "kept",
        estimateMinutes: 30,
        assigneeId: member.id,
      })
    ).status,
  ).toBe(200);

  const second = await (await k.call(owner, "GET", url)).json();
  expect(
    (await k.call(owner, "PATCH", url, { baseHash: second.editHash, title: "renamed" })).status,
  ).toBe(200);
  const retained = (await (await k.call(owner, "GET", url)).json()).task;
  expect(retained).toMatchObject({
    title: "renamed",
    description: "kept",
    estimateMinutes: 30,
    assigneeId: member.id,
  });

  const third = await (await k.call(owner, "GET", url)).json();
  expect(
    (
      await k.call(owner, "PATCH", url, {
        baseHash: third.editHash,
        estimateMinutes: null,
        assigneeId: null,
      })
    ).status,
  ).toBe(200);
  expect((await (await k.call(owner, "GET", url)).json()).task).toMatchObject({
    estimateMinutes: null,
    assigneeId: null,
  });
  expect((await k.call(owner, "PATCH", url, { title: "legacy unconditional" })).status).toBe(200);
});

test("edit hash validation and ordinary access failures precede stale conflicts", async () => {
  const { k, owner, org, task } = await setup();
  const url = `/api/tasks/${task.id}`;
  const detail = await (await k.call(owner, "GET", url)).json();
  expect(
    (await k.call(owner, "PATCH", url, { baseHash: "A".repeat(64), title: "bad" })).status,
  ).toBe(400);
  expect((await k.call(owner, "PATCH", url, { baseHash: "bad", title: "bad" })).status).toBe(400);

  const viewer = await k.user();
  k.join(org.id, viewer, "viewer", "viewer");
  expect(
    (await k.call(viewer, "PATCH", url, { baseHash: "0".repeat(64), title: "bad" })).status,
  ).toBe(403);
  const stranger = await k.user();
  k.org(stranger, "beta");
  expect(
    (await k.call(stranger, "PATCH", url, { baseHash: detail.editHash, title: "bad" })).status,
  ).toBe(404);
});

test("conditional edits recheck write access after the request body is read", async () => {
  const { k, owner, org, task } = await setup();
  const editor = await k.user();
  const member = k.join(org.id, editor, "member", "editor");
  const url = `/api/tasks/${task.id}`;
  const detail = await (await k.call(owner, "GET", url)).json();
  let releaseBody: (() => void) | undefined;
  let signalBodyRead: (() => void) | undefined;
  const bodyRead = new Promise<void>((resolve) => {
    signalBodyRead = resolve;
  });
  const body = new ReadableStream<Uint8Array>(
    {
      pull(controller) {
        signalBodyRead?.();
        return new Promise<void>((resolve) => {
          releaseBody = () => {
            controller.enqueue(
              new TextEncoder().encode(
                JSON.stringify({ baseHash: detail.editHash, title: "denied" }),
              ),
            );
            controller.close();
            resolve();
          };
        });
      },
    },
    { highWaterMark: 0 },
  );
  const responsePromise = k.app.request(url, {
    method: "PATCH",
    headers: { ...editor.headers, "content-type": "application/json" },
    body,
  });
  await bodyRead;
  k.db.run("UPDATE members SET role = 'viewer' WHERE id = ?", [member.id]);
  if (!releaseBody) throw new Error("request body was not waiting for release");
  releaseBody();
  const response = await responsePromise;
  expect(response.status).toBe(403);
  expect((await (await k.call(owner, "GET", url)).json()).task.title).toBe("original");
});
