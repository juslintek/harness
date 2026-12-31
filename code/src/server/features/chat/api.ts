import type { Database } from "bun:sqlite";
import { type ChannelView, type MessageView, messageBodySchema } from "../../../shared/chat";
import {
  findMembersByHandle,
  getMember,
  getProject,
  listGrantOrgIds,
  listMembers,
  type MemberRow,
  memberForUser,
  onOrgCreated,
  projectAccess,
  projectMember,
} from "../orgs/api";
import { parseMessage } from "./parse";
import {
  addChannelMembers,
  candidateChannels,
  channelMemberIds,
  ensureScopedChannel,
  findDm,
  getChannel,
  getMessage,
  insertChannel,
  insertMessage,
  isChannelMember,
  type MessageQuery,
  queryMessages,
  resolveTaskIds,
  setLastRead,
  unreadCount,
} from "./repo";

export type { ChannelView, MessageView } from "../../../shared/chat";
export { channelMemberIds, getChannel, parseMessage };

export class ChatError extends Error {
  readonly code: "not_found" | "forbidden" | "invalid";
  constructor(code: "not_found" | "forbidden" | "invalid", message: string) {
    super(message);
    this.code = code;
  }
}

export interface ChatEvent {
  message: MessageView;
  mentions: string[];
  channel: ChannelView;
}

const listeners = new Set<(event: ChatEvent) => void>();

export function onMessage(fn: (event: ChatEvent) => void): () => void {
  listeners.add(fn);
  return () => listeners.delete(fn);
}

function ensureOrgChannel(db: Database, orgId: string): ChannelView {
  return ensureScopedChannel(db, { orgId, kind: "org", name: "general" });
}

export function ensureTeamChannel(db: Database, teamId: string): ChannelView {
  // teams has no lookup in the orgs api and a channel only needs its org and name.
  const team = db
    .query<{ org_id: string; name: string }, [string]>(
      "SELECT org_id, name FROM teams WHERE id = ?",
    )
    .get(teamId);
  if (!team) throw new ChatError("not_found", "team not found");
  return ensureScopedChannel(db, { orgId: team.org_id, kind: "team", name: team.name, teamId });
}

export function ensureProjectChannel(db: Database, projectId: string): ChannelView {
  const project = getProject(db, projectId);
  if (!project) throw new ChatError("not_found", "project not found");
  return ensureScopedChannel(db, {
    orgId: project.orgId,
    kind: "project",
    name: project.name,
    projectId,
  });
}

function ids(db: Database, table: string, orgId?: string): string[] {
  const where = orgId === undefined ? "" : " WHERE org_id = ?";
  return db
    .query<{ id: string }, string[]>(`SELECT id FROM ${table}${where}`)
    .all(...(orgId === undefined ? [] : [orgId]))
    .map((r) => r.id);
}

// Orgs, teams and projects that exist before this slice is wired (or were made while it was
// not) get their channels on boot; ensure* is idempotent so repeated wiring is harmless.
export function wireChat(db: Database): void {
  for (const id of ids(db, "orgs")) ensureOrgChannel(db, id);
  for (const id of ids(db, "teams")) ensureTeamChannel(db, id);
  for (const { id } of db
    .query<{ id: string }, []>("SELECT id FROM projects WHERE home_instance IS NULL")
    .all())
    ensureProjectChannel(db, id);
  onOrgCreated((eventDb, org) => {
    ensureOrgChannel(eventDb, org.id);
    for (const id of ids(eventDb, "teams", org.id)) {
      ensureTeamChannel(eventDb, id);
    }
  });
}

export function channelMember(
  db: Database,
  userId: string,
  channel: ChannelView,
): MemberRow | null {
  if (channel.projectId) return projectMember(db, userId, channel.projectId)?.member ?? null;
  return memberForUser(db, channel.orgId, userId);
}

export function channelAccess(
  db: Database,
  memberId: string,
  channelId: string,
): "none" | "read" | "write" {
  const channel = getChannel(db, channelId);
  const member = getMember(db, memberId);
  if (!channel || !member) return "none";
  if (channel.kind === "org" || channel.kind === "team") {
    if (member.orgId !== channel.orgId) return "none";
    return member.role === "viewer" ? "read" : "write";
  }
  if (channel.kind === "project") {
    const access = projectAccess(db, { memberId }, channel.projectId as string);
    if (access === "none") return "none";
    return access === "read" ? "read" : "write";
  }
  if (!isChannelMember(db, channelId, memberId)) return "none";
  return member.role === "viewer" ? "read" : "write";
}

// Same candidates as mention resolution: every member of the channel's org, and of the grantee
// orgs for a project channel, who can open the channel.
export function channelMembers(db: Database, channel: ChannelView): MemberRow[] {
  const orgIds = channel.projectId
    ? [channel.orgId, ...listGrantOrgIds(db, channel.projectId)]
    : [channel.orgId];
  return orgIds
    .flatMap((orgId) => listMembers(db, orgId))
    .filter((m) => channelAccess(db, m.id, channel.id) !== "none");
}

function requireMember(db: Database, memberId: string, orgId: string): void {
  const member = getMember(db, memberId);
  if (!member || member.orgId !== orgId) throw new ChatError("invalid", "member not in org");
}

export function createGroup(
  db: Database,
  orgId: string,
  name: string,
  memberIds: string[],
  by: string,
): ChannelView {
  const title = name.trim();
  if (title.length < 1 || title.length > 80) throw new ChatError("invalid", "bad group name");
  const everyone = [...new Set([by, ...memberIds])];
  for (const id of everyone) requireMember(db, id, orgId);
  return db.transaction(() => {
    const channel = insertChannel(db, { orgId, kind: "group", name: title });
    addChannelMembers(db, channel.id, everyone);
    return channel;
  })();
}

export function openDm(db: Database, a: string, b: string): ChannelView {
  const first = getMember(db, a);
  const second = getMember(db, b);
  if (!first || !second || a === b) throw new ChatError("invalid", "dm needs two members");
  if (first.orgId !== second.orgId) throw new ChatError("invalid", "members in different orgs");
  const dmKey = [a, b].sort().join(":");
  const existing = findDm(db, dmKey);
  if (existing) return existing;
  return db.transaction(() => {
    const channel = insertChannel(db, {
      orgId: first.orgId,
      kind: "dm",
      name: `${first.handle}, ${second.handle}`,
      dmKey,
    });
    addChannelMembers(db, channel.id, [a, b]);
    return channel;
  })();
}

export function listChannels(db: Database, memberId: string): ChannelView[] {
  const member = getMember(db, memberId);
  if (!member) return [];
  return candidateChannels(db, memberId, member.orgId)
    .filter((c) => channelAccess(db, memberId, c.id) !== "none")
    .map((c) => ({ ...c, unread: unreadCount(db, c.id, memberId) }));
}

export interface PostInput {
  channelId: string;
  authorId: string;
  body: string;
  threadRootId?: string;
}

export function postMessage(db: Database, input: PostInput): MessageView {
  const event = postMessageWithEvent(db, input);
  emitMessagePosted(event);
  return event.message;
}

export function emitMessagePosted(event: ChatEvent): void {
  notifyChatListeners(event, listeners);
}

export function postMessageWithEvent(db: Database, input: PostInput): ChatEvent {
  if (!messageBodySchema.safeParse(input.body).success) {
    throw new ChatError("invalid", "body must be 1 to 8000 characters");
  }
  const channel = getChannel(db, input.channelId);
  if (!channel) throw new ChatError("not_found", "channel not found");
  if (channelAccess(db, input.authorId, channel.id) !== "write") {
    throw new ChatError("forbidden", "no write access");
  }
  if (input.threadRootId !== undefined) {
    const root = getMessage(db, input.threadRootId, input.authorId);
    if (!root || root.channelId !== channel.id) throw new ChatError("invalid", "bad thread root");
    if (root.threadRootId !== null) throw new ChatError("invalid", "cannot reply to a reply");
  }
  const { mentions, taskIds } = messageReferences(db, channel, input.body);
  const message = insertMessage(db, {
    channelId: channel.id,
    authorId: input.authorId,
    body: input.body,
    threadRootId: input.threadRootId ?? null,
    mentions,
    taskIds,
  });
  return { message, mentions, channel };
}

export function messageReferences(
  db: Database,
  channel: ChannelView,
  body: string,
): { mentions: string[]; taskIds: string[] } {
  const parsed = parseMessage(body);
  const mentions = parsed.handles.flatMap((handle) => {
    // A project channel is open to grantee-org members, so the same handle can match two people.
    const open = findMembersByHandle(db, handle).filter(
      (m) => channelAccess(db, m.id, channel.id) !== "none",
    );
    return open.length === 1 && open[0] ? [open[0].id] : [];
  });
  return { mentions, taskIds: resolveTaskIds(db, channel, parsed.taskNumbers) };
}

export function notifyChatListeners<T>(event: T, subscribers: Set<(event: T) => void>): void {
  for (const fn of subscribers) {
    try {
      fn(event);
    } catch (err) {
      console.error("chat listener failed", err);
    }
  }
}

// For the harness itself (budget alerts): no author, shown as "System", no mentions.
export function postSystemMessage(db: Database, orgId: string, body: string): MessageView {
  const channel = ensureOrgChannel(db, orgId);
  const message = insertMessage(db, {
    channelId: channel.id,
    authorId: null,
    body,
    threadRootId: null,
    mentions: [],
    taskIds: [],
  });
  notifyChatListeners({ message, mentions: [], channel }, listeners);
  return message;
}

export function listMessages(
  db: Database,
  channelId: string,
  readerId: string,
  opts: MessageQuery,
): MessageView[] {
  return queryMessages(db, channelId, readerId, opts);
}

export function markRead(db: Database, channelId: string, memberId: string): void {
  if (channelAccess(db, memberId, channelId) === "none") {
    throw new ChatError("forbidden", "no access");
  }
  setLastRead(db, channelId, memberId);
}
