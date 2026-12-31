//! The flat route table: one row per endpoint, so a later slice replaces `notImplemented` in its
//! rows and adds nothing else. The first rows are `contract/routes.json` as dumped from the TS app;
//! the last three are the paths `contract/routes-extra.json` lists beside Hono. The policy flags
//! here, not the dump's, are the authorization source: the dump only sees named middleware, and
//! handlers such as `POST /api/orgs/:org/members/agents` check admin and step-up inline, so those
//! rows must be corrected by the slice that ports them.
const desktop_auth = @import("../auth/desktop_routes.zig");
const std = @import("std");
const httpz = @import("httpz");
const App = @import("../app.zig").App;
const ids = @import("../ids.zig");
const health_body = @import("../health.zig");
const headers = @import("headers.zig");
const policy = @import("policy.zig");
const session_endpoints = @import("../auth/middleware.zig");
const auth_routes = @import("../auth/routes.zig");
const mobile_enroll = @import("../auth/mobile_enroll.zig");
const mobile_pair = @import("../auth/mobile_pair.zig");
const mobile_account = @import("../auth/mobile_account.zig");
const mobile_notify = @import("../notify/mobile_routes.zig");
const notify_targets = @import("../notify/targets.zig");
const agents = @import("../agents/routes.zig");
const agent_accounts = @import("../agents/account_routes.zig");
const orgs = @import("../orgs/routes.zig");
const guard_routes = @import("../guard/routes.zig");
const mcp = @import("../mcp/server.zig");
const local_desktop = @import("../integrations/local_desktop.zig");
const logs_api = @import("../logs/api.zig");
const org_logs = @import("../logs/org_search.zig");
const usage_routes = @import("../usage/routes.zig");
const budget_routes = @import("../usage/budget_routes.zig");
const runtime_routes = @import("../runtimes/routes.zig");
const board = @import("../board/routes.zig");
const chat = @import("../chat/routes.zig");
const heartbeat = @import("../heartbeat/routes.zig");
const policy_proposals = @import("../policies/proposal_routes.zig");
const runtimes = @import("../runtimes/manager.zig");
const ws = @import("ws.zig");
const Hub = @import("../realtime/hub.zig").Hub;
const task_triage = @import("../router/service.zig").Service;

pub const Method = policy.Method;
pub const Policy = policy.Policy;
pub const Actor = policy.Actor;

/// Instance facts `GET /api/health` reports (`healthSchema` in code/src/shared/health.ts); the
/// version is `health.version`.
pub const Health = struct {
    instance_id: [ids.uuid_len]u8,
};

/// What every handler can reach. Built once at startup and read-only afterwards; anything mutable
/// belongs in `app` and is touched only through `App.withLock`.
pub const Services = struct {
    app: *App,
    health: Health,
    /// The agents slice's state; null in tests that never reach its routes.
    agents: ?*agents.Ctx = null,
    email_delivery: ?*auth_routes.EmailQueue = null,
    smtp_owner: ?*@import("../notify/smtp_worker.zig").Owner = null,
    chat_email: ?*@import("../notify/chat_email.zig").Dispatcher = null,
    mcp: mcp.Deps = .{},
    /// The realtime hub; null where no WebSocket is served (the `/ws` row then answers 501).
    hub: ?*Hub = null,
    /// The run manager; null in tests and server modes that do not start runtimes.
    manager: ?*runtimes.Manager = null,
    /// The per-home asynchronous task triage worker.
    triage: ?*task_triage = null,
    deploy_runner: ?*@import("../deploy/request_run.zig").Runner = null,
    selfupdate_runner: ?*@import("../selfupdate/request_run.zig").Runner = null,
    tunnel: ?*@import("../tunnel/service.zig").Service = null,
    /// HARNESS_HOME as expanded by the configuration; the approval routes refuse what touches it.
    home: []const u8 = "",
};

/// One request as a handler sees it. `actor` is set for every row that went through the session
/// gate and null for public and loopback rows.
pub const Call = struct {
    services: *const Services,
    req: *httpz.Request,
    res: *httpz.Response,
    actor: ?Actor,
    /// `deps.rp.origin`: HARNESS_ORIGIN, or `http://localhost:<port>`. Valid while the handler runs.
    origin: []const u8 = "",
    /// The port the listener is bound to; `/mcp` accepts only Hosts that name it.
    port: u16 = 0,
};

pub const HandlerFn = *const fn (call: *Call) anyerror!void;

pub const Route = struct {
    method: Method,
    path: []const u8,
    handler: HandlerFn,
    policy: Policy,
};

/// Every route not ported yet. 501, not 404, so a client can tell "not here yet" from "no such path".
pub fn notImplemented(call: *Call) anyerror!void {
    try headers.sendError(call.res, 501, "not_implemented");
}

/// `GET /api/health`, http.ts:177-183; the body comes from health.zig.
pub fn health(call: *Call) anyerror!void {
    const body = try health_body.body(call.res.arena, &call.services.health.instance_id);
    call.res.body = body;
    call.res.header("content-type", "application/json");
}

const cf_config = @import("../auth/cloudflare_config.zig");
const cf_routes = @import("../auth/cloudflare_routes.zig");
const onboarding = @import("onboarding.zig");

pub fn getHalt(call: *Call) anyerror!void {
    const manager = call.services.manager orelse return notImplemented(call);
    try headers.sendJson(call.res, .{ .halted = try manager.isHalted() });
}

pub fn postHalt(call: *Call) anyerror!void {
    const manager = call.services.manager orelse return notImplemented(call);
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    if (!try session_endpoints.requireStepUp(call.res, actor, ids.nowMs(call.services.app.io))) return;
    const bytes = call.req.body() orelse return headers.sendError(call.res, 400, "invalid body");
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, call.res.arena, bytes, .{
        .duplicate_field_behavior = .use_last,
        .ignore_unknown_fields = true,
    }) catch return headers.sendError(call.res, 400, "invalid body");
    const halted = switch (parsed) {
        .object => |obj| switch (obj.get("halted") orelse return headers.sendError(call.res, 400, "invalid body")) {
            .bool => |value| value,
            else => return headers.sendError(call.res, 400, "invalid body"),
        },
        else => return headers.sendError(call.res, 400, "invalid body"),
    };
    try manager.setHalted(halted);
    try headers.sendJson(call.res, .{ .halted = halted });
}

const tunnel_routes = @import("../tunnel/routes.zig");

pub const table = [_]Route{
    .{ .method = .GET, .path = "/.well-known/oauth-authorization-server", .handler = @import("../auth/oauth_public.zig").metadata, .policy = .{ .public = true } },
    .{ .method = .GET, .path = "/.well-known/oauth-protected-resource/mcp/remote", .handler = @import("../auth/oauth_public.zig").resource, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/oauth/register", .handler = @import("../auth/oauth_public.zig").register, .policy = .{ .public = true } },
    .{ .method = .GET, .path = "/oauth/authorize", .handler = @import("../auth/oauth_public.zig").authorize, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/oauth/token", .handler = @import("../auth/oauth_token.zig").token, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/oauth/consent/options", .handler = @import("../auth/oauth_consent.zig").options, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/oauth/consent/verify", .handler = @import("../auth/oauth_consent.zig").verify, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/oauth/consent", .handler = @import("../auth/oauth_consent.zig").consent, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/oauth/deny", .handler = @import("../auth/oauth_consent.zig").deny, .policy = .{ .session = true, .origin = true } },
    .{ .method = .any, .path = "/mcp/remote", .handler = @import("../mcp/local_routes.zig").remote, .policy = .{ .public = true } },
    .{ .method = .GET, .path = "/api/tunnel", .handler = tunnel_routes.get, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/tunnel/setup", .handler = tunnel_routes.setup, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .POST, .path = "/api/tunnel/start", .handler = tunnel_routes.start, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .DELETE, .path = "/api/tunnel", .handler = tunnel_routes.stop, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .GET, .path = "/api/onboarding/guides", .handler = onboarding.guides, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/onboarding/complete", .handler = onboarding.complete, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .GET, .path = "/api/onboarding/status", .handler = onboarding.status, .policy = .{ .public = true, .loopback = true } },
    .{ .method = .GET, .path = "/api/health", .handler = health, .policy = .{ .public = true, .loopback = true } },
    .{ .method = .GET, .path = "/api/agents", .handler = agents.list, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/agents/:id/accounts", .handler = agent_accounts.list, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/agents/:id/accounts", .handler = agent_accounts.add, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .PATCH, .path = "/api/agents/:id/accounts/:acct", .handler = agent_accounts.patch, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/agents/:id/accounts/:acct", .handler = agent_accounts.remove, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/agents/:id/accounts/:acct/test", .handler = agent_accounts.probe, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/agents/:id/accounts/:acct/login", .handler = agent_accounts.login, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/agents/:id/accounts/:acct/usage", .handler = @import("../agents/account_usage.zig").get, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/agents/:id/link", .handler = agents.link, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/agents/:id/login", .handler = agents.login, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/agents/:id/models", .handler = agents.refreshModels, .policy = .{ .session = true, .admin = true, .origin = true } },
    .{ .method = .GET, .path = "/api/agents/keys", .handler = agents.keyStatus, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/agents/keys/:provider", .handler = agents.keySave, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/agents/ollaya", .handler = agents.ollayaStatus, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/approvals", .handler = guard_routes.list, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/approvals/:id", .handler = guard_routes.detail, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/approvals/:id", .handler = guard_routes.decide, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/desktop/requests", .handler = desktop_auth.create, .policy = .{ .public = true, .origin = true } },
    .{ .method = .GET, .path = "/api/auth/desktop/requests/:id", .handler = desktop_auth.describe, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/api/auth/desktop/requests/:id/passkey-options", .handler = desktop_auth.options, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/desktop/requests/:id/approve", .handler = desktop_auth.approve, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/desktop/requests/:id/deny", .handler = desktop_auth.deny, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/desktop/redeem", .handler = desktop_auth.redeem, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/email/request", .handler = auth_routes.emailRequest, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/email/verify", .handler = auth_routes.emailVerify, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/enroll/:code/options", .handler = auth_routes.enrollOptions, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/enroll/:code/verify", .handler = auth_routes.enrollVerify, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/login/options", .handler = auth_routes.loginOptions, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/login/verify", .handler = auth_routes.loginVerify, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/mobile/enroll/:code/options", .handler = mobile_enroll.enrollOptions, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/mobile/enroll/:code/verify", .handler = mobile_enroll.enrollVerify, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/mobile/pair/start", .handler = mobile_pair.start, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/mobile/pair/options", .handler = mobile_pair.options, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/mobile/pair/verify", .handler = mobile_pair.verify, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/mobile/step-up/options", .handler = mobile_account.stepUpOptions, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/mobile/step-up/verify", .handler = mobile_account.stepUpVerify, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/auth/mobile/devices", .handler = mobile_account.deviceList, .policy = .{ .session = true } },
    .{ .method = .DELETE, .path = "/api/auth/mobile/devices/:id", .handler = mobile_account.deviceDelete, .policy = .{ .session = true, .origin = true } },
    .{ .method = .PUT, .path = "/api/notify/email/config", .handler = @import("../notify/email_config.zig").put, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .POST, .path = "/api/notify/email/test", .handler = @import("../notify/email_config.zig").sendTest, .policy = .{ .session = true, .admin = true, .origin = true } },
    .{ .method = .GET, .path = "/api/notify/prefs", .handler = @import("../notify/preferences.zig").getPrefs, .policy = .{ .session = true } },
    .{ .method = .PUT, .path = "/api/notify/prefs", .handler = @import("../notify/preferences.zig").putPrefs, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/notify/push/key", .handler = notify_targets.pushKey, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/notify/push/subscribe", .handler = notify_targets.subscribeBrowserPush, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/notify/push/mobile", .handler = mobile_notify.registerMobile, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/notify/targets", .handler = mobile_notify.targets, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/notify/targets", .handler = notify_targets.addTarget, .policy = .{ .session = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/notify/targets/:id", .handler = notify_targets.deleteTarget, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/bridge/links", .handler = @import("../bridge/read_routes.zig").links, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/bridge/links", .handler = @import("../bridge/write_routes.zig").createLink, .policy = .{ .session = true, .origin = true, .step_up = true } },
    .{ .method = .DELETE, .path = "/api/bridge/links/:id", .handler = @import("../bridge/write_routes.zig").deleteLink, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/bridge/users", .handler = @import("../bridge/write_routes.zig").linkUser, .policy = .{ .session = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/auth/cloudflare/config", .handler = cf_config.admin, .policy = .{ .admin = true, .origin = true, .session = true, .step_up = true } },
    .{ .method = .GET, .path = "/api/auth/cloudflare/config", .handler = cf_config.admin, .policy = .{ .admin = true, .session = true, .step_up = true } },
    .{ .method = .PUT, .path = "/api/auth/cloudflare/config", .handler = cf_config.admin, .policy = .{ .admin = true, .origin = true, .session = true, .step_up = true } },
    .{ .method = .POST, .path = "/api/auth/cloudflare/login", .handler = cf_routes.login, .policy = .{ .origin = true, .public = true } },
    .{ .method = .GET, .path = "/api/auth/cloudflare/start", .handler = cf_routes.login, .policy = .{ .public = true } },
    .{ .method = .GET, .path = "/api/auth/cloudflare/status", .handler = cf_config.status, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/api/auth/mobile/cloudflare/options", .handler = cf_routes.options, .policy = .{ .origin = true, .public = true } },
    .{ .method = .POST, .path = "/api/auth/mobile/cloudflare/verify", .handler = mobile_pair.verifyCloudflare, .policy = .{ .origin = true, .public = true } },
    .{ .method = .GET, .path = "/api/auth/oidc/providers", .handler = @import("../auth/oidc_read_routes.zig").listProviders, .policy = .{ .session = true, .admin = true, .step_up = true } },
    .{ .method = .POST, .path = "/api/auth/oidc/providers", .handler = @import("../auth/oidc_admin_routes.zig").createProvider, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .DELETE, .path = "/api/auth/oidc/providers/:id", .handler = @import("../auth/oidc_admin_routes.zig").deleteProvider, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .GET, .path = "/api/auth/oidc/providers/public", .handler = @import("../auth/oidc_read_routes.zig").listPublicProviders, .policy = .{ .public = true } },
    .{ .method = .GET, .path = "/api/auth/oidc/users/:userId/identity", .handler = @import("../auth/oidc_read_routes.zig").listIdentities, .policy = .{ .session = true, .admin = true, .step_up = true } },
    .{ .method = .DELETE, .path = "/api/auth/oidc/users/:userId/identity", .handler = @import("../auth/oidc_admin_routes.zig").deleteIdentity, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .GET, .path = "/api/auth/oidc/callback", .handler = @import("../auth/oidc_routes.zig").callback, .policy = .{ .public = true } },
    .{ .method = .GET, .path = "/api/auth/oidc/:id/start", .handler = @import("../auth/oidc_routes.zig").start, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/api/auth/logout", .handler = session_endpoints.logout, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/auth/me", .handler = session_endpoints.me, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/oauth/clients/:id", .handler = @import("../auth/oauth_grant_routes.zig").client, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/oauth/grants", .handler = @import("../auth/oauth_grant_routes.zig").list, .policy = .{ .session = true } },
    .{ .method = .DELETE, .path = "/api/oauth/grants/:id", .handler = @import("../auth/oauth_grant_routes.zig").revoke, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/auth/passkeys", .handler = auth_routes.passkeyList, .policy = .{ .session = true } },
    .{ .method = .DELETE, .path = "/api/auth/passkeys/:id", .handler = auth_routes.passkeyDelete, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/passkeys/options", .handler = auth_routes.passkeyOptions, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/passkeys/verify", .handler = auth_routes.passkeyVerify, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/recovery", .handler = auth_routes.recovery, .policy = .{ .public = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/recovery/regenerate", .handler = auth_routes.recoveryRegenerate, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/auth/sessions", .handler = auth_routes.sessionList, .policy = .{ .session = true } },
    .{ .method = .DELETE, .path = "/api/auth/sessions/:id", .handler = auth_routes.sessionDelete, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/step-up/options", .handler = auth_routes.stepUpOptions, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/auth/step-up/verify", .handler = auth_routes.stepUpVerify, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/channels/:id/members", .handler = chat.members, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/channels/:id/messages", .handler = chat.messages, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/channels/:id/messages", .handler = chat.postMessage, .policy = .{ .session = true, .origin = true } },
    .{ .method = .PATCH, .path = "/api/channels/:id/messages/:messageId", .handler = chat.editMessage, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/channels/:id/read", .handler = chat.markRead, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/halt", .handler = getHalt, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/halt", .handler = postHalt, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/members/:id/wake", .handler = heartbeat.manualWake, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs", .handler = orgs.list, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/orgs", .handler = orgs.create, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org", .handler = orgs.detail, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/budgets", .handler = budget_routes.list, .policy = .{ .session = true } },
    .{ .method = .PUT, .path = "/api/orgs/:org/budgets", .handler = budget_routes.upsert, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/orgs/:org/budgets/:id", .handler = budget_routes.delete, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/channels", .handler = chat.list, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/dashboard", .handler = @import("../tracking/dashboard.zig").get, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/dms", .handler = chat.openDm, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/groups", .handler = chat.createGroup, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/hires", .handler = @import("../hiring/routes.zig").read, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/hires", .handler = @import("../hiring/write.zig").open, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/hires/:id", .handler = @import("../hiring/routes.zig").read, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/hires/:id/decide", .handler = @import("../hiring/write.zig").decide, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/hires/:id/score/:candidate", .handler = @import("../hiring/write.zig").score, .policy = .{ .session = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/orgs/:org/members/:id", .handler = orgs.removeMember, .policy = .{ .session = true, .origin = true } },
    .{ .method = .PATCH, .path = "/api/orgs/:org/members/:id", .handler = orgs.patchMember, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/members/:id/profile", .handler = @import("../profiles/routes.zig").get, .policy = .{ .session = true } },
    .{ .method = .PUT, .path = "/api/orgs/:org/members/:id/profile", .handler = @import("../profiles/routes.zig").put, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .PUT, .path = "/api/orgs/:org/members/:id/profile/card", .handler = @import("../profiles/routes.zig").putCard, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/members/agents", .handler = orgs.addAgent, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/members/humans", .handler = orgs.addHuman, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/memory/notes", .handler = @import("../memory/routes.zig").list, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/memory/notes", .handler = @import("../memory/routes.zig").create, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/memory/notes/:id", .handler = @import("../memory/routes.zig").detail, .policy = .{ .session = true } },
    .{ .method = .PUT, .path = "/api/orgs/:org/memory/notes/:id", .handler = @import("../memory/routes.zig").update, .policy = .{ .session = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/orgs/:org/memory/notes/:id", .handler = @import("../memory/routes.zig").delete, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/memory/notes/:id/backlinks", .handler = @import("../memory/routes.zig").backlinks, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/memory/notes/:id/link", .handler = @import("../memory/routes.zig").link, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/memory/facets", .handler = @import("../memory/routes.zig").facets, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/memory/lessons", .handler = @import("../memory/routes.zig").lessons, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/memory/lessons/:id", .handler = @import("../memory/routes.zig").decideLesson, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/memory/writes", .handler = @import("../memory/write_audit.zig").list, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/memory/writes/:id/revert", .handler = @import("../memory/revert_routes.zig").revert, .policy = .{ .session = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/orgs/:org/policies", .handler = @import("../policies/routes.zig").delete, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/policies", .handler = @import("../policies/routes.zig").list, .policy = .{ .session = true } },
    .{ .method = .PUT, .path = "/api/orgs/:org/policies", .handler = @import("../policies/routes.zig").upsert, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/policy-proposals", .handler = policy_proposals.list, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/logs/search", .handler = org_logs.handle, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/policy-proposals/:id/decide", .handler = policy_proposals.decide, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/positions", .handler = orgs.createPosition, .policy = .{ .session = true, .origin = true } },
    .{ .method = .PATCH, .path = "/api/orgs/:org/positions/:id", .handler = orgs.patchPosition, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/projects", .handler = orgs.createProject, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/teams", .handler = orgs.createTeam, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/orgs/:org/teams/:id/members", .handler = orgs.addTeamMember, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/orgs/:org/wakeups", .handler = heartbeat.list, .policy = .{ .session = true } },
    .{ .method = .PUT, .path = "/api/policies/harness", .handler = @import("../policies/routes.zig").upsertHarness, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/projects/:id/deps", .handler = board.listDeps, .policy = .{ .session = true } },
    .{ .method = .DELETE, .path = "/api/projects/:id/grants", .handler = orgs.revoke, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/projects/:id/grants", .handler = orgs.grant, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/projects/:id/members", .handler = board.listMembers, .policy = .{ .session = true } },
    .{ .method = .GET, .path = "/api/projects/:id/tasks", .handler = board.listTasks, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/projects/:id/tasks", .handler = board.createTask, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/quota", .handler = usage_routes.getQuota, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/quota", .handler = usage_routes.postQuota, .policy = .{ .session = true, .admin = true, .origin = true } },
    .{ .method = .GET, .path = "/api/router/registry", .handler = @import("../router/registry.zig").list, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/router/registry/refresh", .handler = @import("../router/registry.zig").refresh, .policy = .{ .session = true, .admin = true, .origin = true } },
    .{ .method = .GET, .path = "/api/router/route", .handler = @import("../router/preview.zig").get, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/router/decisions", .handler = @import("../router/decisions.zig").list, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/runs", .handler = runtime_routes.list, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/runs", .handler = runtime_routes.start, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/runs/:id", .handler = runtime_routes.detail, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/runs/:id/jobs", .handler = @import("../runtimes/job_reads.zig").list, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/runs/:id/jobs", .handler = @import("../runtimes/job_reads.zig").create, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/runs/:id/jobs/:jobId", .handler = @import("../runtimes/job_reads.zig").detail, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/runs/:id/jobs/:jobId/events", .handler = @import("../runtimes/job_reads.zig").events, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/runs/:id/jobs/:jobId/cancel", .handler = @import("../runtimes/job_reads.zig").cancel, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/runs/:id/kill", .handler = runtime_routes.kill, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/deploy/requests", .handler = @import("../deploy/request_reads.zig").list, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/deploy/requests", .handler = @import("../deploy/request_writes.zig").create, .policy = .{ .session = true, .admin = true, .origin = true } },
    .{ .method = .GET, .path = "/api/deploy/requests/:id", .handler = @import("../deploy/request_reads.zig").get, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/deploy/requests/:id/decide", .handler = @import("../deploy/request_writes.zig").decide, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/deploy/requests/:id/run", .handler = @import("../deploy/request_run.zig").run, .policy = .{ .session = true, .admin = true, .origin = true } },
    .{ .method = .GET, .path = "/api/deploy/targets", .handler = @import("../deploy/targets.zig").list, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/selfupdate/requests", .handler = @import("../selfupdate/request_run.zig").create, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/selfupdate/requests/:id", .handler = @import("../selfupdate/read_routes.zig").get, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/selfupdate/requests/:id/review", .handler = @import("../selfupdate/review_routes.zig").get, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/selfupdate/requests/:id/deny", .handler = @import("../selfupdate/read_routes.zig").deny, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .POST, .path = "/api/selfupdate/requests/:id/approve", .handler = @import("../selfupdate/request_run.zig").approve, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/federation/identity", .handler = @import("../federation/identity.zig").get, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/integrations/claude-desktop", .handler = local_desktop.status, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/integrations/claude-desktop/link", .handler = local_desktop.link, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .DELETE, .path = "/api/integrations/claude-desktop/link", .handler = local_desktop.unlink, .policy = .{ .session = true, .admin = true, .origin = true, .step_up = true } },
    .{ .method = .POST, .path = "/api/federation/invites", .handler = @import("../federation/pair_routes.zig").invite, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/federation/peers", .handler = @import("../federation/read_routes.zig").peers, .policy = .{ .session = true, .admin = true } },
    .{ .method = .POST, .path = "/api/federation/peers/pair", .handler = @import("../federation/pair_routes.zig").dial, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/federation/peers/:id", .handler = @import("../federation/admin_routes.zig").revoke, .policy = .{ .session = true, .admin = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/federation/shares", .handler = @import("../federation/read_routes.zig").shares, .policy = .{ .session = true } },
    .{ .method = .POST, .path = "/api/federation/shares", .handler = @import("../federation/share_routes.zig").share, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/federation/shares/:projectId/:peerId", .handler = @import("../federation/share_routes.zig").unshare, .policy = .{ .session = true, .step_up = true, .origin = true } },
    .{ .method = .GET, .path = "/api/search", .handler = logs_api.search, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/tasks/:id", .handler = board.taskDetail, .policy = .{ .session = true } },
    .{ .method = .PATCH, .path = "/api/tasks/:id", .handler = board.patchTask, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/tasks/:id/checkout", .handler = board.handleCheckout, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/tasks/:id/comments", .handler = board.createComment, .policy = .{ .session = true, .origin = true } },
    .{ .method = .DELETE, .path = "/api/tasks/:id/deps", .handler = board.changeDependency, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/tasks/:id/deps", .handler = board.changeDependency, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/tasks/:id/move", .handler = board.handleMove, .policy = .{ .session = true, .origin = true } },
    .{ .method = .POST, .path = "/api/tasks/:id/release", .handler = board.handleRelease, .policy = .{ .session = true, .origin = true } },
    .{ .method = .GET, .path = "/api/usage", .handler = usage_routes.getUsage, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/api/usage/efficiency", .handler = usage_routes.getEfficiency, .policy = .{ .session = true, .admin = true } },
    .{ .method = .GET, .path = "/federation/changes", .handler = @import("../federation/feed_routes.zig").changes, .policy = .{ .public = true } },
    .{ .method = .GET, .path = "/federation/ping", .handler = @import("../federation/peer_auth.zig").ping, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/federation/pair", .handler = @import("../federation/pair_routes.zig").accept, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/federation/lease", .handler = @import("../federation/lease_routes.zig").grant, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/federation/lease/release", .handler = @import("../federation/lease_routes.zig").release, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/federation/note", .handler = @import("../federation/note_routes.zig").handleNote, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/tool-jobs/:id/callback", .handler = @import("../runtimes/job_callbacks.zig").post, .policy = .{ .public = true } },
    .{ .method = .POST, .path = "/api/guard/hook", .handler = guard_routes.hook, .policy = .{ .public = true, .loopback = true } },
    .{ .method = .any, .path = "/mcp", .handler = mcp.handle, .policy = .{ .public = true, .loopback = true } },
    .{ .method = .any, .path = "/mcp/local", .handler = @import("../mcp/local_routes.zig").handle, .policy = .{ .public = true, .loopback = true } },
    .{ .method = .GET, .path = "/ws", .handler = ws.upgrade, .policy = .{ .session = true, .origin = true } },
};
