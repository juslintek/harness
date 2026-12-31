const std = @import("std");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const board = @import("../board/repo.zig");
const access = @import("../orgs/access.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const keys = @import("../agents/keys.zig");
const Hub = @import("../realtime/hub.zig").Hub;
const tokens = @import("../mcp/tokens.zig");
const Call = @import("../http/routes.zig").Call;
const identity = @import("identity.zig");
const client = @import("client.zig");
const pull = @import("pull_board.zig");

const Allocator = std.mem.Allocator;
const ttl_ms = 5 * 60_000;

pub const Context = struct {
    store: *keys.Store,
    home: []const u8,
    instance_id: [ids.uuid_len]u8,
    hub: ?*Hub = null,

    pub fn fromCall(call: *const Call) ?Context {
        const agents = call.services.agents orelse return null;
        return .{ .store = &agents.keys, .home = call.services.home, .instance_id = call.services.health.instance_id, .hub = call.services.hub };
    }
};

pub const Action = enum { checkout, release };
pub const Result = union(enum) {
    local,
    not_found,
    forbidden,
    unavailable,
    home_refused,
    unreadable,
    result: board.TransitionResult,
};

const Request = struct {
    arena: Allocator,
    instance_id: []const u8,
    task_id: []const u8,
    actor: access.Who,
    run: ?tokens.Identity = null,
    prefer_holder: bool = false,
    required_member: ?[]const u8 = null,
};

const Remote = struct {
    peer_id: []const u8,
    project_id: []const u8,
    member_id: []const u8,
    peer: client.PeerSnapshot,

    fn matches(before: Remote, after: Remote) bool {
        const eq = std.mem.eql;
        return eq(u8, before.project_id, after.project_id) and
            eq(u8, before.member_id, after.member_id) and eq(u8, before.peer_id, after.peer_id) and
            eq(u8, before.peer.url, after.peer.url) and eq(u8, before.peer.public_key, after.peer.public_key);
    }
};

const Scope = union(enum) { local, not_found, forbidden, unavailable, remote: Remote };

fn scope(db: sqlite.Db, args: Request) !Scope {
    const project = try codes.prepared(db,
        \\SELECT p.id, p.home_instance, p.origin_instance, peer.url, peer.public_key
        \\FROM tasks t JOIN projects p ON p.id = t.project_id
        \\LEFT JOIN peers peer ON peer.id = p.home_instance AND peer.revoked_at IS NULL
        \\WHERE t.id = ?
    , &.{.{ .text = args.task_id }});
    defer project.finalize();
    if (!try project.step()) return .local;
    const peer_id = try project.textAlloc(args.arena, 1) orelse return .local;
    if (peer_id.len == 0) return .local;
    const project_id = (try project.text(0)) orelse return error.CorruptRow;
    if (try access.projectAccess(db, args.arena, args.actor, project_id) == .none) return .not_found;
    if (!std.mem.eql(u8, peer_id, (try project.text(2)) orelse "")) return .forbidden;
    if (args.run) |run| {
        const hash = run.verified_hash orelse return .forbidden;
        if (args.actor != .member or !try codes.exists(db,
            \\SELECT 1 FROM run_tokens t JOIN members m ON m.id = t.member_id AND m.org_id = t.org_id
            \\WHERE t.hash = ? AND t.run_id = ? AND t.member_id = ? AND t.org_id = ? AND t.revoked_at IS NULL
            \\  AND EXISTS (SELECT 1 FROM json_each(t.scopes) WHERE value = 'board')
        , &.{
            .{ .text = &hash }, .{ .text = run.run_id }, .{ .text = args.actor.member }, codes.Param.opt(run.org_id),
        })) return .forbidden;
    }
    const seat = try codes.prepared(
        db,
        \\SELECT m.id FROM grants g JOIN orgs o ON o.id = g.org_id
        \\JOIN members m ON m.org_id = o.id
        \\WHERE g.project_id = ?1 AND g.origin_instance = ?2 AND g.permission = 'write'
        \\  AND o.origin_instance = ?2 AND o.home_instance = ?3
        \\  AND (m.origin_instance IS NULL OR m.origin_instance = ?3)
        \\  AND m.role <> 'viewer'
        \\  AND NULLIF(CASE m.kind WHEN 'human' THEN m.user_id ELSE m.agent_id END, '') NOT GLOB 'remote:*'
        \\  AND (m.user_id = ?4 OR m.id = ?5)
        \\  AND (?7 IS NULL OR m.id = ?7)
        \\ORDER BY CASE WHEN m.id = (SELECT holder_member FROM fed_leases WHERE task_id = ?6 AND holder_instance = ?2)
        \\  THEN 0 ELSE 1 END, CASE m.role WHEN 'owner' THEN 0 WHEN 'admin' THEN 1 ELSE 2 END, m.id LIMIT 1
    ,
        &.{
            .{ .text = project_id },                                             .{ .text = peer_id },                                                    .{ .text = args.instance_id },
            codes.Param.opt(if (args.actor == .user) args.actor.user else null), codes.Param.opt(if (args.actor == .member) args.actor.member else null), codes.Param.opt(if (args.prefer_holder) args.task_id else null),
            codes.Param.opt(args.required_member),
        },
    );
    defer seat.finalize();
    if (!try seat.step()) return .forbidden;
    return .{ .remote = .{
        .peer_id = peer_id,
        .project_id = try args.arena.dupe(u8, project_id),
        .member_id = (try seat.textAlloc(args.arena, 0)) orelse return error.CorruptRow,
        .peer = .{
            .url = try project.textAlloc(args.arena, 3) orelse return .unavailable,
            .public_key = try project.textAlloc(args.arena, 4) orelse return .unavailable,
        },
    } };
}

const WireBody = struct {
    expiresAt: ?i64 = null,
    ok: ?bool = null,
    reason: ?[]const u8 = null,
    holderId: ?[]const u8 = null,
    open: ?[]const i64 = null,
};

const Reply = union(enum) { granted: i64, released, refused: board.TransitionResult, denied, retry, unreadable };

fn decode(arena: Allocator, action: client.LeaseAction, response: client.LeaseReply) !Reply {
    switch (response.status) {
        401, 403 => return .denied,
        200, 404, 409 => {},
        else => return .retry,
    }
    const body = std.json.parseFromSliceLeaky(WireBody, arena, response.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .unreadable,
    };
    if (response.status == 200) return switch (action) {
        .grant => if (body.expiresAt) |expiry|
            if (expiry > 0 and expiry <= 9_007_199_254_740_991) .{ .granted = expiry } else .unreadable
        else
            .unreadable,
        .release => if (body.ok == true) .released else .unreadable,
    };
    if (body.ok != false) return .unreadable;
    const reason = std.meta.stringToEnum(std.meta.Tag(board.TransitionResult), body.reason orelse return .unreadable) orelse return .unreadable;
    if (response.status == 404) return if (reason == .not_found) .{ .refused = .not_found } else .unreadable;
    const refusal: board.TransitionResult = switch (reason) {
        .task, .not_found => return .unreadable,
        .held => .{ .held = body.holderId orelse return .unreadable },
        .deps_open => .{ .deps_open = body.open orelse return .unreadable },
        .children_open => .{ .children_open = body.open orelse return .unreadable },
    };
    return .{ .refused = refusal };
}

fn requestLease(app: *App, args: Request, own: identity.Identity, remote: Remote, action: client.LeaseAction) !Reply {
    const response = client.sendLease(args.arena, app, own, remote.peer_id, remote.peer, args.task_id, remote.member_id, action) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        error.PairWorkerTrustStoreFailure, error.PairWorkerResourceFailure => {
            std.log.warn("federation lease transport failed: {t}", .{err});
            return .retry;
        },
        else => return .retry,
    };
    return decode(args.arena, action, response);
}

const Record = struct { args: Request, remote: Remote, reply: Reply };

fn remove(db: sqlite.Db, task_id: []const u8, peer_id: []const u8, member_id: []const u8) !void {
    try codes.execute(db, "DELETE FROM fed_leases WHERE task_id = ? AND holder_instance = ? AND holder_member = ?", &.{
        .{ .text = task_id }, .{ .text = peer_id }, .{ .text = member_id },
    });
}

fn sameScope(db: sqlite.Db, write: Record) !bool {
    var args = write.args;
    args.required_member = write.remote.member_id;
    const current = try scope(db, args);
    return current == .remote and write.remote.matches(current.remote);
}

fn record(db: sqlite.Db, write: Record) !bool {
    if (!try sameScope(db, write)) return false;
    if (write.reply == .granted) {
        try codes.execute(db,
            \\INSERT INTO fed_leases (task_id, holder_instance, holder_member, expires_at) VALUES (?, ?, ?, ?)
            \\ON CONFLICT(task_id) DO UPDATE SET holder_instance=excluded.holder_instance,
            \\holder_member=excluded.holder_member, expires_at=excluded.expires_at
        , &.{
            .{ .text = write.args.task_id },     .{ .text = write.remote.peer_id },
            .{ .text = write.remote.member_id }, .{ .int = write.reply.granted },
        });
    } else {
        try remove(db, write.args.task_id, write.remote.peer_id, write.remote.member_id);
    }
    return true;
}

fn lane(app: *App, task_id: []const u8) *std.Io.Mutex {
    return &app.copy_lease_lanes[std.hash.Wyhash.hash(0, task_id) % app.copy_lease_lanes.len];
}

fn currentTask(db: sqlite.Db, write: Record) !Result {
    if (!try sameScope(db, write)) return .forbidden;
    const task = try board.task(db, write.args.arena, write.args.task_id) orelse return .not_found;
    return .{ .result = .{ .task = task } };
}

pub fn transition(app: *App, context: ?Context, arena: Allocator, actor: access.Who, task_id: []const u8, action: Action, run: ?tokens.Identity) !Result {
    const args: Request = .{
        .arena = arena,
        .instance_id = if (context != null) &context.?.instance_id else "",
        .task_id = task_id,
        .actor = actor,
        .run = run,
        .prefer_holder = action == .release,
    };
    if (!try codes.run(app, args, isReplicatedTask)) return .local;
    const ctx = context orelse return .unavailable;
    const write, const own = recorded: {
        const mutex = lane(app, task_id);
        try mutex.lock(app.io);
        defer mutex.unlock(app.io);
        const remote = switch (try codes.run(app, args, scope)) {
            .remote => |target| target,
            .local, .not_found => return .not_found,
            .forbidden => return .forbidden,
            .unavailable => return .unavailable,
        };
        const own = try identity.loadFromStore(ctx.store, arena, &context.?.instance_id);
        const reply = try requestLease(app, args, own, remote, switch (action) {
            .checkout => .{ .grant = .{ .ttl_ms = ttl_ms, .renew = false } },
            .release => .release,
        });
        const write: Record = .{ .args = args, .remote = remote, .reply = reply };
        switch (reply) {
            .granted, .released => {},
            .refused => |refusal| return if (try codes.run(app, write, sameScope)) .{ .result = refusal } else .forbidden,
            .denied => return .home_refused,
            .retry => return .unavailable,
            .unreadable => return .unreadable,
        }
        if (!try codes.runTx(app, write, record)) return .forbidden;
        break :recorded .{ write, own };
    };
    pull.refresh(app, ctx.home, arena, own, write.remote.peer_id, write.remote.peer, ctx.hub) catch |err| {
        if (err == error.Canceled) return err;
        std.log.warn("federation lease board refresh failed: {t}", .{err});
    };
    return codes.run(app, write, currentTask);
}

fn isReplicatedTask(db: sqlite.Db, args: Request) !bool {
    return codes.exists(db,
        \\SELECT 1 FROM tasks t JOIN projects p ON p.id = t.project_id
        \\WHERE t.id = ? AND p.home_instance <> '' AND p.origin_instance = p.home_instance
    , &.{.{ .text = args.task_id }});
}

const Held = struct { task_id: []const u8, peer_id: []const u8, member_id: []const u8, expires: i64 };
const Due = struct { arena: Allocator, cutoff: i64 };

fn dueLeases(db: sqlite.Db, args: Due) ![]Held {
    const stmt = try codes.prepared(db,
        \\SELECT l.task_id, l.holder_instance, l.holder_member, l.expires_at FROM fed_leases l
        \\JOIN tasks t ON t.id = l.task_id JOIN projects p ON p.id = t.project_id
        \\WHERE p.home_instance <> '' AND l.expires_at <= ? ORDER BY l.expires_at, l.task_id
    , &.{.{ .int = args.cutoff }});
    defer stmt.finalize();
    var rows: std.ArrayList(Held) = .empty;
    while (try stmt.step()) try rows.append(args.arena, .{
        .task_id = try stmt.textAlloc(args.arena, 0) orelse return error.CorruptRow,
        .peer_id = try stmt.textAlloc(args.arena, 1) orelse return error.CorruptRow,
        .member_id = try stmt.textAlloc(args.arena, 2) orelse return error.CorruptRow,
        .expires = stmt.int(3),
    });
    return rows.items;
}

fn stillDue(db: sqlite.Db, held: Held) !bool {
    return codes.exists(db, "SELECT 1 FROM fed_leases WHERE task_id = ? AND holder_instance = ? AND holder_member = ? AND expires_at = ?", &.{
        .{ .text = held.task_id }, .{ .text = held.peer_id }, .{ .text = held.member_id }, .{ .int = held.expires },
    });
}

fn discard(db: sqlite.Db, held: Held) !void {
    try codes.execute(db,
        \\DELETE FROM fed_leases WHERE task_id = ? AND holder_instance = ? AND holder_member = ? AND expires_at = ?
        \\AND EXISTS (SELECT 1 FROM tasks t JOIN projects p ON t.project_id = p.id WHERE t.id = fed_leases.task_id AND p.home_instance <> '')
    , &.{ .{ .text = held.task_id }, .{ .text = held.peer_id }, .{ .text = held.member_id }, .{ .int = held.expires } });
}

fn renew(app: *App, own: identity.Identity, arena: Allocator, held: Held) !bool {
    const mutex = lane(app, held.task_id);
    try mutex.lock(app.io);
    defer mutex.unlock(app.io);
    if (!try codes.run(app, held, stillDue)) return true;
    const args: Request = .{ .arena = arena, .instance_id = own.instance_id, .task_id = held.task_id, .actor = .{ .member = held.member_id } };
    const remote = switch (try codes.run(app, args, scope)) {
        .remote => |remote| remote,
        .local => return true,
        else => {
            try codes.run(app, held, discard);
            return true;
        },
    };
    if (!std.mem.eql(u8, remote.peer_id, held.peer_id)) {
        try codes.run(app, held, discard);
        return true;
    }
    const reply = try requestLease(app, args, own, remote, .{ .grant = .{ .ttl_ms = ttl_ms, .renew = true } });
    switch (reply) {
        .granted, .refused, .denied => {
            _ = try codes.runTx(app, Record{ .args = args, .remote = remote, .reply = reply }, record);
        },
        .retry, .unreadable => return false,
        else => {},
    }
    return true;
}

fn renewDue(app: *App, ctx: Context) !void {
    var storage = std.heap.ArenaAllocator.init(app.gpa);
    defer storage.deinit();
    const arena = storage.allocator();
    const held = try codes.run(app, Due{ .arena = arena, .cutoff = ids.nowMs(app.io) + ttl_ms / 2 }, dueLeases);
    if (held.len == 0) return;
    const own = try identity.loadFromStore(ctx.store, arena, &ctx.instance_id);
    var unreachable_peers: std.StringHashMapUnmanaged(void) = .empty;
    for (held) |row| {
        if (unreachable_peers.contains(row.peer_id)) continue;
        var scratch = std.heap.ArenaAllocator.init(app.gpa);
        defer scratch.deinit();
        if (!try renew(app, own, scratch.allocator(), row)) try unreachable_peers.put(arena, row.peer_id, {});
    }
}

pub fn loop(app: *App, ctx: Context) void {
    while (true) {
        app.io.sleep(.fromMilliseconds(5000), .awake) catch return;
        renewDue(app, ctx) catch |err| {
            if (err == error.Canceled) return;
            std.log.warn("federation copy lease renewal failed: {t}", .{err});
        };
    }
}

test "federation copy lease: release prefers the tracked seat and rechecks the original run token" {
    const t = std.testing;
    const fixture = try @import("../auth/fixture.zig").Fixture.create(t.allocator, t.io);
    defer fixture.destroy();
    var storage = std.heap.ArenaAllocator.init(t.allocator);
    defer storage.deinit();
    try fixture.run(
        \\INSERT INTO peers(id,name,url,public_key,paired_at) VALUES ('peer','Peer','https://peer.test','key',1);
        \\INSERT INTO orgs(id,slug,name,created_at,home_instance,origin_instance) VALUES
        \\  ('source','source','Source',1,'peer','peer'), ('low','low','Low',1,'self','peer'), ('high','high','High',1,'self','peer');
        \\INSERT INTO members(id,org_id,kind,user_id,handle,display_name,role,created_at) VALUES
        \\  ('source-seat','source','human','remote:source-seat','source','Source','owner',1),
        \\  ('first','low','human','user','user','User','member',1), ('second','high','human','user','user','User','admin',1);
        \\INSERT INTO projects(id,org_id,key,name,created_at,home_instance,origin_instance)
        \\  VALUES ('copy','source','COPY','Copy',1,'peer','peer');
        \\INSERT INTO grants(id,project_id,org_id,permission,granted_by,created_at,origin_instance) VALUES
        \\  ('one','copy','low','write','source-seat',1,'peer'), ('two','copy','high','write','source-seat',1,'peer');
        \\INSERT INTO tasks(id,org_id,project_id,number,title,status,rank,created_by,created_at,updated_at)
        \\  VALUES ('task','source','copy',1,'Task','todo',1,'source-seat',1,1);
        \\INSERT INTO fed_leases VALUES ('task','peer','first',100);
    );
    const request: Request = .{ .arena = storage.allocator(), .instance_id = "self", .task_id = "task", .actor = .{ .user = "user" } };
    try t.expectEqualStrings("second", (try scope(fixture.db, request)).remote.member_id);
    var release = request;
    release.prefer_holder = true;
    const previous = (try scope(fixture.db, release)).remote;
    try t.expectEqualStrings("first", previous.member_id);
    const write: Record = .{ .args = release, .remote = previous, .reply = .released };
    try t.expect(try record(fixture.db, write));
    try t.expect(try sameScope(fixture.db, write));

    const hash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
    try codes.execute(fixture.db,
        \\INSERT INTO run_tokens(hash,run_id,scopes,created_at,member_id,org_id) VALUES (?,'run','["board"]',1,'first','low')
    , &.{.{ .text = hash }});
    var run = request;
    run.actor = .{ .member = "first" };
    run.run = .{ .run_id = "run", .scopes = &.{"board"}, .member_id = "first", .org_id = "low", .candidate_id = null, .verified_hash = hash.* };
    try t.expectEqualStrings("first", (try scope(fixture.db, run)).remote.member_id);
    try fixture.run("DELETE FROM run_tokens WHERE run_id='run'");
    try t.expectEqual(.forbidden, std.meta.activeTag(try scope(fixture.db, run)));
    try t.expectEqual(.remote, std.meta.activeTag(try scope(fixture.db, request)));
}
