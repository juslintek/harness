const std = @import("std");
const httpz = @import("httpz");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const board = @import("../board/repo.zig");
const board_routes = @import("../board/routes.zig");
const sqlite = @import("../db/sqlite.zig");
const TaskChange = @import("../heartbeat/triggers.zig").TaskChange;
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const access = @import("../orgs/access.zig");
const parity = @import("../parity.zig");
const Hub = @import("../realtime/hub.zig").Hub;
const peer_auth = @import("peer_auth.zig");

const Allocator = std.mem.Allocator;
const LeaseAction = enum { grant, release };
const max_ttl_ms = 600_000;
const max_safe_integer = 9_007_199_254_740_991;
const sweep_ms = 5_000;

const Request = struct {
    task_id: []const u8,
    member_id: []const u8,
    ttl_ms: i64,
    renew: bool,
};

fn identifier(value: std.json.Value) ?[]const u8 {
    if (value != .string) return null;
    const length = parity.codePoints(value.string) catch return null;
    return if (length >= 1 and length <= 100) value.string else null;
}

fn boundedTtl(raw: std.json.Value) ?i64 {
    const number: f64 = switch (raw) {
        .integer => @floatFromInt(raw.integer),
        .float => raw.float,
        else => return null,
    };
    if (!std.math.isFinite(number) or number < 1 or number > max_safe_integer or number != @trunc(number)) return null;
    return @intFromFloat(@min(number, max_ttl_ms));
}

fn parseBody(arena: Allocator, raw: []const u8, action: LeaseAction) !Request {
    const normalized = try parity.normalizeJsonSurrogates(arena, raw);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidBody,
    };
    if (value != .object) return error.InvalidBody;
    const object = value.object;
    const task_id = identifier(object.get("taskId") orelse return error.InvalidBody) orelse return error.InvalidBody;
    const member_id = identifier(object.get("memberId") orelse return error.InvalidBody) orelse return error.InvalidBody;
    const renew = if (object.get("renew")) |field| switch (field) {
        .bool => field.bool,
        else => return error.InvalidBody,
    } else false;
    const ttl_ms = if (action == .grant)
        boundedTtl(object.get("ttlMs") orelse return error.InvalidBody) orelse return error.InvalidBody
    else
        0;
    return .{ .task_id = task_id, .member_id = member_id, .renew = renew, .ttl_ms = ttl_ms };
}

const TxRequest = struct {
    arena: Allocator,
    now: i64,
    peer_id: []const u8,
    body: Request,
    action: LeaseAction,
};

const Response = union(enum) {
    unauthorized,
    forbidden,
    refusal: board.TransitionResult,
    granted: i64,
    released,
};

const Outcome = struct {
    response: Response,
    expired: []const TaskChange = &.{},
    changed: ?TaskChange = null,
};

fn allowedTask(db: sqlite.Db, args: TxRequest) !?board.TaskView {
    const allowed = try codes.exists(db,
        \\SELECT 1 FROM tasks t JOIN projects p ON p.id = t.project_id
        \\JOIN grants g ON g.project_id = p.id JOIN orgs o ON o.id = g.org_id
        \\JOIN members m ON m.org_id = o.id
        \\WHERE t.id = ? AND m.id = ? AND o.home_instance = ?
        \\  AND p.home_instance IS NULL AND g.permission = 'write'
    , &.{ .{ .text = args.body.task_id }, .{ .text = args.body.member_id }, .{ .text = args.peer_id } });
    if (!allowed) return null;
    const task = try board.task(db, args.arena, args.body.task_id) orelse return error.CorruptRow;
    return switch (try access.projectAccess(db, args.arena, .{ .member = args.body.member_id }, task.projectId)) {
        .write, .admin => task,
        else => null,
    };
}

fn isHolder(task: board.TaskView, member_id: []const u8) bool {
    return std.mem.eql(u8, task.holderId orelse return false, member_id);
}

fn change(current: board.TaskView, updated: board.TaskView, member: []const u8, action: board.Transition) TaskChange {
    return .{ .kind = board_routes.transitionKind(action), .task = updated, .by = member, .from = current.status };
}

const SweepRequest = struct { arena: Allocator, now: i64, task_id: ?[]const u8 = null };
const ExpiredLease = struct { task_id: []const u8, member_id: []const u8 };

fn takeExpired(db: sqlite.Db, args: SweepRequest) ![]const ExpiredLease {
    const stmt = try codes.prepared(db,
        \\DELETE FROM fed_leases WHERE expires_at <= ? AND (?2 IS NULL OR task_id = ?2)
        \\  AND EXISTS (SELECT 1 FROM tasks t JOIN projects p ON p.id = t.project_id
        \\              WHERE t.id = fed_leases.task_id AND p.home_instance IS NULL)
        \\RETURNING task_id, holder_member
    , &.{ .{ .int = args.now }, codes.Param.opt(args.task_id) });
    defer stmt.finalize();
    var leases: std.ArrayList(ExpiredLease) = .empty;
    while (try stmt.step()) try leases.append(args.arena, .{
        .task_id = (try stmt.textAlloc(args.arena, 0)) orelse return error.CorruptRow,
        .member_id = (try stmt.textAlloc(args.arena, 1)) orelse return error.CorruptRow,
    });
    return leases.items;
}

fn expireLocked(db: sqlite.Db, args: SweepRequest) ![]const TaskChange {
    var changes: std.ArrayList(TaskChange) = .empty;
    for (try takeExpired(db, args)) |lease| {
        const current = try board.task(db, args.arena, lease.task_id) orelse return error.CorruptRow;
        if (!isHolder(current, lease.member_id)) continue;
        const result = try board.transitionLocked(db, args.arena, current, lease.member_id, .release, args.now);
        if (result != .task) return error.CorruptRow;
        try changes.append(args.arena, change(current, result.task, lease.member_id, .release));
    }
    return changes.items;
}

fn grantLocked(db: sqlite.Db, args: TxRequest, before: board.TaskView) !Outcome {
    const body = args.body;
    const expired = try expireLocked(db, .{ .arena = args.arena, .now = args.now, .task_id = body.task_id });
    const current = if (expired.len == 0) before else expired[0].task;
    const renewing = isHolder(current, body.member_id) and try codes.exists(db,
        \\SELECT 1 FROM fed_leases WHERE task_id = ? AND holder_instance = ? AND holder_member = ?
    , &.{ .{ .text = body.task_id }, .{ .text = args.peer_id }, .{ .text = body.member_id } });

    var claimed: ?TaskChange = null;
    if (!renewing) {
        if (body.renew) return .{ .response = .{ .refusal = .not_found }, .expired = expired };
        const result = try board.transitionLocked(db, args.arena, current, body.member_id, .checkout, args.now);
        if (result != .task) return .{ .response = .{ .refusal = result }, .expired = expired };
        claimed = change(current, result.task, body.member_id, .checkout);
    }
    const expires_at = args.now + body.ttl_ms;
    try codes.execute(db,
        \\INSERT INTO fed_leases (task_id, holder_instance, holder_member, expires_at) VALUES (?, ?, ?, ?)
        \\ON CONFLICT(task_id) DO UPDATE SET holder_instance = excluded.holder_instance,
        \\  holder_member = excluded.holder_member, expires_at = excluded.expires_at
    , &.{ .{ .text = body.task_id }, .{ .text = args.peer_id }, .{ .text = body.member_id }, .{ .int = expires_at } });
    return .{ .response = .{ .granted = expires_at }, .expired = expired, .changed = claimed };
}

fn releaseLocked(db: sqlite.Db, args: TxRequest, current: board.TaskView) !Outcome {
    const member = args.body.member_id;
    const result = try board.transitionLocked(db, args.arena, current, member, .release, args.now);
    if (result != .task) return .{ .response = .{ .refusal = result } };
    try codes.execute(db, "DELETE FROM fed_leases WHERE task_id = ?", &.{.{ .text = current.id }});
    return .{ .response = .released, .changed = change(current, result.task, member, .release) };
}

fn mutateLocked(db: sqlite.Db, args: TxRequest) !Outcome {
    if (!try codes.exists(db, "SELECT 1 FROM peers WHERE id = ? AND revoked_at IS NULL", &.{.{ .text = args.peer_id }})) {
        return .{ .response = .unauthorized };
    }
    const task = try allowedTask(db, args) orelse return .{ .response = .forbidden };
    return switch (args.action) {
        .grant => grantLocked(db, args, task),
        .release => releaseLocked(db, args, task),
    };
}

fn publish(app: *App, arena: Allocator, hub: ?*Hub, effect: TaskChange) void {
    board_routes.publishTask(app, arena, hub, effect.task.projectId, effect.task.id, @tagName(effect.kind));
}

fn sendReply(res: *httpz.Response, response: Response) !void {
    switch (response) {
        .unauthorized => try headers.sendError(res, 401, "unauthorized"),
        .forbidden => {
            res.status = 403;
            try headers.sendJson(res, .{ .ok = false, .reason = "forbidden" });
        },
        .refusal => |refusal| {
            res.status = if (refusal == .not_found) 404 else 409;
            switch (refusal) {
                .task => unreachable,
                .not_found => try headers.sendJson(res, .{ .ok = false, .reason = "not_found" }),
                .held => |holder| try headers.sendJson(res, .{ .ok = false, .reason = "held", .holderId = holder }),
                .deps_open, .children_open => |open| try headers.sendJson(res, .{ .ok = false, .reason = @tagName(refusal), .open = open }),
            }
        },
        .granted => |expiry| try headers.sendJson(res, .{ .expiresAt = expiry }),
        .released => try headers.sendJson(res, .{ .ok = true }),
    }
}

fn handle(call: *Call, action: LeaseAction, path: []const u8) !void {
    const peer_id = try peer_auth.authenticate(call) orelse return headers.sendError(call.res, 401, "unauthorized");
    if (!std.mem.eql(u8, call.req.url.path, path)) return headers.sendHonoNotFound(call.res);
    const arena = call.res.arena;
    const body = parseBody(arena, call.req.body() orelse "", action) catch |err| switch (err) {
        error.InvalidBody => return headers.sendError(call.res, 400, "invalid body"),
        else => return err,
    };
    const app = call.services.app;
    const outcome = try codes.runTx(app, TxRequest{
        .arena = arena,
        .now = ids.nowMs(app.io),
        .peer_id = peer_id,
        .body = body,
        .action = action,
    }, mutateLocked);
    for (outcome.expired) |effect| publish(app, arena, call.services.hub, effect);
    if (outcome.changed) |effect| publish(app, arena, call.services.hub, effect);
    try sendReply(call.res, outcome.response);
}

pub fn grant(call: *Call) !void {
    return handle(call, .grant, "/federation/lease");
}

pub fn release(call: *Call) !void {
    return handle(call, .release, "/federation/lease/release");
}

fn sweep(app: *App, hub: *Hub) !void {
    var arena: std.heap.ArenaAllocator = .init(app.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const expired = try codes.runTx(app, SweepRequest{ .arena = alloc, .now = ids.nowMs(app.io) }, expireLocked);
    for (expired) |effect| publish(app, alloc, hub, effect);
}

pub fn sweepLoop(app: *App, hub: *Hub) void {
    while (true) {
        sweep(app, hub) catch |err| std.log.err("federation lease expiry sweep failed: {t}", .{err});
        app.io.sleep(.fromMilliseconds(sweep_ms), .awake) catch return;
    }
}

const testing = std.testing;
const Fixture = @import("../auth/fixture.zig").Fixture;
const Ed25519 = std.crypto.sign.Ed25519;
const test_peer = "test-peer";
const test_home = "01234567-89ab-cdef-0123-456789abcdef";

fn leaseFixture(key: Ed25519.PublicKey) !*Fixture {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    errdefer fixture.destroy();
    const der = peer_auth.spki_prefix.* ++ key.toBytes();
    const encoder = std.base64.standard.Encoder;
    var public_key: [encoder.calcSize(der.len)]u8 = undefined;
    try codes.execute(fixture.db, "INSERT INTO peers(id, name, url, public_key, paired_at) VALUES (?, 'Peer', 'https://peer.test', ?, 1)", &.{
        .{ .text = test_peer }, .{ .text = encoder.encode(&public_key, &der) },
    });
    try fixture.run(
        \\INSERT INTO orgs (id, slug, name, created_at, home_instance)
        \\VALUES ('home', 'home', 'Home', 1, NULL), ('stub', 'stub', 'Stub', 1, 'test-peer');
        \\INSERT INTO members (id, org_id, kind, agent_id, handle, display_name, role, created_at)
        \\VALUES ('local', 'home', 'agent', 'local-agent', 'local', 'Local', 'member', 1),
        \\       ('member', 'stub', 'agent', 'peer-agent', 'member', 'Member', 'member', 1),
        \\       ('viewer', 'stub', 'agent', 'peer-viewer', 'viewer', 'Viewer', 'viewer', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at, home_instance)
        \\VALUES ('shared', 'home', 'shared', 'Shared', 1, NULL), ('copy', 'stub', 'copy', 'Copy', 1, 'test-peer');
        \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
        \\VALUES ('grant', 'shared', 'stub', 'write', 'local', 1), ('copy-grant', 'copy', 'stub', 'write', 'local', 1);
        \\INSERT INTO tasks (id, org_id, project_id, number, title, status, rank, holder_id, created_by, created_at, updated_at)
        \\VALUES ('task', 'home', 'shared', 1, 'Task', 'todo', 1, NULL, 'local', 1, 1),
        \\       ('local-task', 'home', 'shared', 2, 'Local task', 'in_progress', 1, 'local', 'local', 1, 1),
        \\       ('copy-task', 'stub', 'copy', 1, 'Copy task', 'in_progress', 1, 'member', 'member', 1, 1);
    );
    return fixture;
}

const LeaseProbe = struct {
    action: LeaseAction = .grant,
    nonce: ?[]const u8,
    body: []const u8,
    status: u16,
    expected_body: ?[]const u8 = null,
};

fn probe(fixture: *Fixture, key: Ed25519.KeyPair, request: LeaseProbe) !?i64 {
    var web = httpz.testing.init(.{});
    defer web.deinit();
    const path = if (request.action == .grant) "/federation/lease" else "/federation/lease/release";
    web.url(path);
    web.req.method = .POST;
    web.header("host", "localhost:4100");
    web.body(request.body);
    var timestamp_buffer: [20]u8 = undefined;
    var signature_buffer: [std.base64.standard.Encoder.calcSize(Ed25519.Signature.encoded_length)]u8 = undefined;
    if (request.nonce) |nonce| {
        const timestamp = try std.fmt.bufPrint(&timestamp_buffer, "{d}", .{ids.nowMs(testing.io)});
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(request.body, &digest, .{});
        const body_hash = std.fmt.bytesToHex(digest, .lower);
        const message = try std.fmt.allocPrint(web.res.arena, "POST\n{s}\n{s}\n{s}\n{s}\n" ++ test_peer ++ "\n" ++ test_home, .{
            path, timestamp, nonce, &body_hash,
        });
        const signature = (try key.sign(message, null)).toBytes();
        web.header("x-harness-instance", test_peer);
        web.header("x-harness-timestamp", timestamp);
        web.header("x-harness-nonce", nonce);
        web.header("x-harness-signature", std.base64.standard.Encoder.encode(&signature_buffer, &signature));
    }
    const routes = @import("../http/routes.zig");
    const route = for (&routes.table) |*candidate| {
        if (candidate.method == .POST and std.mem.eql(u8, candidate.path, path)) break candidate;
    } else return error.LeaseRouteMissing;
    const Server = @import("../http/server.zig").Server;
    var server = Server.init(.{ .app = &fixture.app, .health = .{ .instance_id = test_home.* } }, testing.io, .{
        .host = "127.0.0.1",
        .port = 4100,
        .origin = "http://localhost:4100",
    });
    web.req.address = .{ .ip4 = .loopback(0) };
    try server.chain(web.req, web.res, route);
    try web.expectStatus(request.status);
    if (request.expected_body) |body| try web.expectBody(body);
    if (request.status != 200 or request.action != .grant) return null;
    const parsed = try std.json.parseFromSliceLeaky(struct { expiresAt: i64 }, web.arena, try web.getBody(), .{});
    return parsed.expiresAt;
}

test "federation leases: validate Zod field types and limits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const prefix = "{\"taskId\":\"task\",\"memberId\":\"member\",\"ttlMs\":";
    for ([_][]const u8{ "0", "1.5", "\"1\"", "true", "9007199254740992", "1e500" }) |ttl| {
        const body = try std.fmt.allocPrint(alloc, "{s}{s}}}", .{ prefix, ttl });
        try testing.expectError(error.InvalidBody, parseBody(alloc, body, .grant));
    }
    const emoji = "\u{1f600}";
    var astral: [101 * emoji.len]u8 = undefined;
    for (0..101) |i| @memcpy(astral[i * emoji.len ..][0..emoji.len], emoji);
    const id_format = "{{\"taskId\":\"{s}\",\"memberId\":\"member\",\"extra\":\"\\ud800\"}}";
    _ = try parseBody(alloc, try std.fmt.allocPrint(alloc, id_format, .{astral[emoji.len..]}), .release);
    try testing.expectError(error.InvalidBody, parseBody(alloc, try std.fmt.allocPrint(alloc, id_format, .{&astral}), .release));
    try testing.expectError(error.InvalidBody, parseBody(alloc, "{\"taskId\":\"task\",\"memberId\":\"member\",\"renew\":null}", .release));
}

test "federation leases: signed grant, renew, release and refusal responses" {
    const key = try Ed25519.KeyPair.generateDeterministic(@splat(1));
    const fixture = try leaseFixture(key.public_key);
    defer fixture.destroy();
    const valid = "{\"taskId\":\"task\",\"memberId\":\"member\",\"ttlMs\":6e5}";
    _ = try probe(fixture, key, .{ .nonce = null, .body = "{", .status = 401, .expected_body = "{\"error\":\"unauthorized\"}" });
    _ = try probe(fixture, key, .{ .nonce = "bad", .body = "{", .status = 400, .expected_body = "{\"error\":\"invalid body\"}" });
    _ = try probe(fixture, key, .{ .nonce = "bad", .body = valid, .status = 401, .expected_body = "{\"error\":\"unauthorized\"}" });
    _ = try probe(fixture, key, .{ .nonce = "renew-missing", .body = "{\"taskId\":\"task\",\"memberId\":\"member\",\"ttlMs\":1,\"renew\":true}", .status = 404, .expected_body = "{\"ok\":false,\"reason\":\"not_found\"}" });

    const forbidden_json = "{\"ok\":false,\"reason\":\"forbidden\"}";
    _ = try probe(fixture, key, .{ .nonce = "viewer", .body = "{\"taskId\":\"task\",\"memberId\":\"viewer\",\"ttlMs\":1}", .status = 403, .expected_body = forbidden_json });
    _ = try probe(fixture, key, .{ .nonce = "local", .body = "{\"taskId\":\"task\",\"memberId\":\"local\",\"ttlMs\":1}", .status = 403, .expected_body = forbidden_json });
    _ = try probe(fixture, key, .{ .nonce = "copy", .body = "{\"taskId\":\"copy-task\",\"memberId\":\"member\",\"ttlMs\":1}", .status = 403, .expected_body = forbidden_json });
    _ = try probe(fixture, key, .{ .nonce = "held", .body = "{\"taskId\":\"local-task\",\"memberId\":\"member\",\"ttlMs\":1}", .status = 409, .expected_body = "{\"ok\":false,\"reason\":\"held\",\"holderId\":\"local\"}" });

    try fixture.run("INSERT INTO task_deps (task_id, depends_on) VALUES ('task','local-task')");
    _ = try probe(fixture, key, .{ .nonce = "dep", .body = valid, .status = 409, .expected_body = "{\"ok\":false,\"reason\":\"deps_open\",\"open\":[2]}" });
    try fixture.run("DELETE FROM task_deps");
    const now = ids.nowMs(testing.io);
    const expiry = (try probe(fixture, key, .{ .nonce = "grant", .body = valid, .status = 200 })).?;
    try testing.expect(expiry >= now + max_ttl_ms and expiry <= ids.nowMs(testing.io) + max_ttl_ms);
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM tasks WHERE id='task' AND holder_id='member' AND status='in_progress'", &.{}));
    const renewed = (try probe(fixture, key, .{ .nonce = "renew", .body = "{\"taskId\":\"task\",\"memberId\":\"member\",\"ttlMs\":9007199254740991,\"renew\":true}", .status = 200 })).?;
    try testing.expect(renewed >= expiry and renewed <= ids.nowMs(testing.io) + max_ttl_ms);
    const release_body = "{\"taskId\":\"task\",\"memberId\":\"member\"}";
    try fixture.run("UPDATE grants SET permission='read' WHERE id='grant'");
    _ = try probe(fixture, key, .{ .action = .release, .nonce = "grant-lost", .body = release_body, .status = 403, .expected_body = forbidden_json });
    try fixture.run("UPDATE grants SET permission='write' WHERE id='grant'");
    _ = try probe(fixture, key, .{ .action = .release, .nonce = "released", .body = release_body, .status = 200, .expected_body = "{\"ok\":true}" });
    try testing.expect(!try codes.exists(fixture.db, "SELECT 1 FROM fed_leases", &.{}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM tasks WHERE id='task' AND holder_id IS NULL", &.{}));
    try fixture.run("UPDATE peers SET revoked_at=1");
    _ = try probe(fixture, key, .{ .nonce = "revoked", .body = valid, .status = 401, .expected_body = "{\"error\":\"unauthorized\"}" });
}

test "federation leases: expiry preserves copies and reassigned tasks, and renew never reclaims" {
    const key = try Ed25519.KeyPair.generateDeterministic(@splat(2));
    const fixture = try leaseFixture(key.public_key);
    defer fixture.destroy();
    try fixture.run(
        \\UPDATE tasks SET holder_id='member', checked_out_at=5 WHERE id='task';
        \\INSERT INTO fed_leases (task_id, holder_instance, holder_member, expires_at)
        \\VALUES ('task', 'test-peer', 'member', 10), ('local-task', 'test-peer', 'member', 10),
        \\       ('copy-task', 'test-peer', 'member', 10);
    );
    _ = try probe(fixture, key, .{ .nonce = "expired", .body = "{\"taskId\":\"task\",\"memberId\":\"member\",\"ttlMs\":10,\"renew\":true}", .status = 404, .expected_body = "{\"ok\":false,\"reason\":\"not_found\"}" });
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM tasks WHERE id='task' AND holder_id IS NULL", &.{}));
    try fixture.run("UPDATE tasks SET holder_id='member', checked_out_at=5 WHERE id='task'; INSERT INTO fed_leases VALUES ('task','test-peer','member',10);");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const expired = try codes.runTx(&fixture.app, SweepRequest{ .arena = arena.allocator(), .now = 10 }, expireLocked);
    try testing.expectEqual(@as(usize, 1), expired.len);
    try testing.expectEqualStrings("task", expired[0].task.id);
    try testing.expectEqual(@as(?[]const u8, null), expired[0].task.holderId);
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM tasks WHERE id='local-task' AND holder_id='local'", &.{}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM tasks WHERE id='copy-task' AND holder_id='member'", &.{}));
    try testing.expect(!try codes.exists(fixture.db, "SELECT 1 FROM fed_leases WHERE task_id <> 'copy-task'", &.{}));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM fed_leases WHERE task_id='copy-task'", &.{}));
}

test "federation leases: transaction rolls checkout back if lease persistence fails" {
    const key = try Ed25519.KeyPair.generateDeterministic(@splat(3));
    const fixture = try leaseFixture(key.public_key);
    defer fixture.destroy();
    try fixture.run("CREATE TRIGGER reject_lease BEFORE INSERT ON fed_leases BEGIN SELECT RAISE(ABORT, 'fixture'); END;");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const args: TxRequest = .{
        .arena = arena.allocator(),
        .now = 100,
        .peer_id = test_peer,
        .body = .{ .task_id = "task", .member_id = "member", .ttl_ms = 200, .renew = false },
        .action = .grant,
    };
    try testing.expectError(error.Constraint, codes.runTx(&fixture.app, args, mutateLocked));
    try testing.expect(try codes.exists(fixture.db, "SELECT 1 FROM tasks WHERE id='task' AND holder_id IS NULL AND status='todo'", &.{}));
    try fixture.run("UPDATE peers SET revoked_at=1");
    const outcome = try codes.runTx(&fixture.app, args, mutateLocked);
    try testing.expect(outcome.response == .unauthorized);
}
