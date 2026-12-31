import type { Database } from "bun:sqlite";
import { type Context, Hono } from "hono";
import {
  type ChannelView,
  dmBody,
  editMessageBody,
  groupBody,
  messagesQuery,
  postMessageBody,
} from "../../../shared/chat";
import { defined, forbidden, notFound, parseBody, parseQuery, routeError } from "../../route-kit";
import type { AuthEnv } from "../auth/api";
import { getOrg, getOrgBySlug, type MemberRow, memberForUser, roleAtLeast } from "../orgs/api";
import {
  ChatError,
  channelAccess,
  channelMember,
  channelMembers,
  createGroup,
  getChannel,
  listChannels,
  listMessages,
  markRead,
  openDm,
  postMessage,
} from "./api";
import { editMessage } from "./edit";

const CHAT_STATUS = { not_found: 404, forbidden: 403, invalid: 400 } as const;

function chatError(err: Error, c: Context): Response {
  if (!(err instanceof ChatError)) return routeError(err, c);
  return c.json({ error: err.code, message: err.message }, CHAT_STATUS[err.code]);
}

function orgMember(db: Database, c: Context<AuthEnv>): MemberRow | null {
  const org = getOrgBySlug(db, c.req.param("org") ?? "");
  return org ? memberForUser(db, org.id, c.get("actor").userId) : null;
}

// channelAccess decides everything: none is a 404 so channel ids do not leak, read-only gets 403 on writes.
function channelScope(
  db: Database,
  c: Context<AuthEnv>,
  need: "read" | "write",
): { channel: ChannelView; member: MemberRow } | Response {
  const channel = getChannel(db, c.req.param("id") ?? "");
  const member = channel ? channelMember(db, c.get("actor").userId, channel) : null;
  if (!channel || !member) return notFound(c);
  const access = channelAccess(db, member.id, channel.id);
  if (access === "none") return notFound(c);
  return need === "write" && access === "read" ? forbidden(c) : { channel, member };
}

function orgChatRoutes(db: Database, app: Hono<AuthEnv>): void {
  app.get("/orgs/:org/channels", (c) => {
    const member = orgMember(db, c);
    return member ? c.json(listChannels(db, member.id)) : notFound(c);
  });
  app.post("/orgs/:org/groups", async (c) => {
    const member = orgMember(db, c);
    if (!member) return notFound(c);
    if (!roleAtLeast(member.role, "member")) return forbidden(c);
    const body = await parseBody(c, groupBody);
    if (body instanceof Response) return body;
    return c.json(createGroup(db, member.orgId, body.name, body.memberIds, member.id), 201);
  });
  app.post("/orgs/:org/dms", async (c) => {
    const member = orgMember(db, c);
    if (!member) return notFound(c);
    if (!roleAtLeast(member.role, "member")) return forbidden(c);
    const body = await parseBody(c, dmBody);
    if (body instanceof Response) return body;
    return c.json(openDm(db, member.id, body.memberId));
  });
}

function messageEditRoute(db: Database, app: Hono<AuthEnv>): void {
  app.patch("/channels/:id/messages/:messageId", async (c) => {
    const found = channelScope(db, c, "read");
    if (found instanceof Response) return found;
    const body = await parseBody(c, editMessageBody);
    if (body instanceof Response) return body;
    const message = editMessage(db, {
      channelId: found.channel.id,
      messageId: c.req.param("messageId"),
      userId: c.get("actor").userId,
      body: body.body,
    });
    if (message === "not_found") return notFound(c);
    if (message === "forbidden") return forbidden(c);
    return c.json(message);
  });
}

function messageRoutes(db: Database, app: Hono<AuthEnv>): void {
  app.get("/channels/:id/messages", (c) => {
    const found = channelScope(db, c, "read");
    if (found instanceof Response) return found;
    const query = parseQuery(c, messagesQuery);
    if (query instanceof Response) return query;
    const { thread, before, ...rest } = query;
    const [ts, beforeId] = before?.split(":") ?? [];
    const cursor = ts === undefined ? {} : { before: Number(ts), beforeId };
    return c.json(
      listMessages(
        db,
        found.channel.id,
        found.member.id,
        defined({ ...rest, ...cursor, threadRootId: thread }),
      ),
    );
  });
  app.post("/channels/:id/messages", async (c) => {
    const found = channelScope(db, c, "write");
    if (found instanceof Response) return found;
    const body = await parseBody(c, postMessageBody);
    if (body instanceof Response) return body;
    const input = { ...defined(body), channelId: found.channel.id, authorId: found.member.id };
    return c.json(postMessage(db, input), 201);
  });
  app.get("/channels/:id/members", (c) => {
    const found = channelScope(db, c, "read");
    if (found instanceof Response) return found;
    const all = channelMembers(db, found.channel);
    // Mentions of a handle shared across orgs stay unresolved, so the list names the org instead.
    const shared = new Set(
      all.filter((m, i) => all.findIndex((o) => o.handle === m.handle) !== i).map((m) => m.handle),
    );
    return c.json(
      all.map((m) => ({
        id: m.id,
        kind: m.kind,
        handle: m.handle,
        displayName: m.displayName,
        ...(shared.has(m.handle) ? { orgName: getOrg(db, m.orgId)?.name ?? "" } : {}),
      })),
    );
  });
  app.post("/channels/:id/read", (c) => {
    const found = channelScope(db, c, "read");
    if (found instanceof Response) return found;
    markRead(db, found.channel.id, found.member.id);
    return c.json({ ok: true });
  });
}

export function chatRoutes(db: Database): Hono<AuthEnv> {
  const app = new Hono<AuthEnv>();
  app.onError(chatError);
  orgChatRoutes(db, app);
  messageRoutes(db, app);
  messageEditRoute(db, app);
  return app;
}
