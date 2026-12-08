import { expect, test } from "bun:test";
import { createPosition } from "../orgs/api";
import { setup } from "./kit";
import type { WakeRow } from "./repo";
import { runMember } from "./run-input";

const wake = (reason: WakeRow["reason"]): WakeRow => ({
  id: `w-${reason}`,
  memberId: "m1",
  reason,
  taskId: null,
  taskNumber: null,
  channelId: null,
  channelName: null,
  messageId: null,
  detail: null,
  causedBy: null,
  status: "started",
  runId: null,
  createdAt: 0,
  startedAt: null,
  endedAt: null,
});

function setupLeadAndDev() {
  const k = setup();
  const lead = k.agent("lead");
  const dev = k.agent("dev");
  const leadPos = createPosition(k.db, {
    orgId: k.orgId,
    title: "Lead",
    memberId: lead.id,
    isManager: true,
  });
  createPosition(k.db, { orgId: k.orgId, title: "Dev", memberId: dev.id, reportsTo: leadPos.id });
  return { k, lead, dev };
}

test("runMember narrows MCP scopes for work and retro wakes", () => {
  const { k, lead, dev } = setupLeadAndDev();
  expect(runMember(k.db, dev, null, undefined, [wake("assignment")]).scopes).toEqual([
    "report",
    "guard_hook",
    "memory",
    "board",
    "chat",
  ]);
  expect(runMember(k.db, lead, null, undefined, [wake("assignment")]).scopes).toEqual([
    "report",
    "guard_hook",
    "memory",
    "board",
    "chat",
    "approvals_decide",
    "hiring",
  ]);
  expect(runMember(k.db, lead, null, undefined, [wake("retro")]).scopes).toEqual([
    "report",
    "guard_hook",
    "memory",
    "board",
  ]);
});

test("runMember narrows MCP scopes for policy and hiring wakes", () => {
  const { k, lead, dev } = setupLeadAndDev();
  expect(runMember(k.db, dev, null, undefined, [wake("policy_review")]).scopes).toEqual([
    "report",
    "guard_hook",
    "memory",
    "board",
    "chat",
    "policy",
  ]);
  expect(runMember(k.db, lead, null, undefined, [wake("hire_review")]).scopes).toEqual([
    "report",
    "guard_hook",
    "memory",
    "board",
    "chat",
    "hiring",
    "profile",
    "approvals_decide",
  ]);
});
