const std = @import("std");
const httpz = @import("httpz");
const App = @import("../app.zig").App;
const codes = @import("../auth/codes.zig");
const Fixture = @import("../auth/fixture.zig").Fixture;
const middleware = @import("../auth/middleware.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");
const routes = @import("../http/routes.zig");
const Server = @import("../http/server.zig").Server;
const ids = @import("../ids.zig");
const tokens = @import("../mcp/tokens.zig");
const runtime = @import("../runtimes/manager.zig");
const process = @import("../runtimes/process.zig");
const testing = std.testing;

const origin = "http://localhost:4100";

fn seed(fixture: *Fixture) !void {
    try fixture.addUser("admin", false);
    try fixture.db.exec(
        \\INSERT INTO peers (id, name, url, public_key, paired_at)
        \\VALUES ('remote', 'Remote', 'https://remote.test', 'fixture-key', 1);
        \\INSERT INTO orgs (id, slug, name, created_at, home_instance)
        \\VALUES ('home', 'home', 'Home', 1, NULL), ('remote-org', 'peer-remote', 'Remote', 1, 'remote');
        \\INSERT INTO members (id, org_id, kind, user_id, agent_id, handle, display_name, role, created_at)
        \\VALUES ('owner', 'home', 'human', 'admin', NULL, 'owner', 'Owner', 'owner', 1),
        \\       ('local-agent', 'home', 'agent', NULL, 'sleep', 'local-agent', 'Local agent', 'member', 1),
        \\       ('remote-agent', 'remote-org', 'agent', NULL, 'sleep', 'remote-agent', 'Remote agent', 'member', 1);
        \\INSERT INTO projects (id, org_id, key, name, created_at)
        \\VALUES ('shared', 'home', 'shared', 'Shared', 1), ('neighbor', 'home', 'neighbor', 'Neighbor', 1);
        \\INSERT INTO grants (id, project_id, org_id, permission, granted_by, created_at)
        \\VALUES ('shared-grant', 'shared', 'remote-org', 'write', 'owner', 1),
        \\       ('neighbor-grant', 'neighbor', 'remote-org', 'write', 'owner', 1);
    );
}

const GrantChange = struct {
    method: httpz.Method,
    route_pattern: []const u8,
    path: []const u8,
    project_id_param: ?[]const u8 = null,
    body: []const u8,
    expected_status: u16,
    remaining_permission: ?[]const u8,
};

fn sendGrantChange(app: *App, manager: *runtime.Manager, session: sessions.Created, change: GrantChange) !void {
    var auth = middleware.SessionAuth.init(app, origin);
    var server = Server.init(.{ .app = app, .health = .{ .instance_id = @splat('a') }, .manager = manager }, testing.io, .{
        .host = "127.0.0.1",
        .port = 4100,
        .origin = origin,
        .authenticator = auth.authenticator(),
    });
    const route = for (&routes.table) |*candidate| {
        if (std.mem.eql(u8, @tagName(candidate.method), @tagName(change.method)) and
            std.mem.eql(u8, candidate.path, change.route_pattern)) break candidate;
    } else return error.GrantRouteMissing;
    var request = httpz.testing.init(.{});
    defer request.deinit();
    request.req.method = change.method;
    request.url(change.path);
    if (change.project_id_param) |id| request.param("id", id);
    request.header("host", "localhost:4100");
    request.header("origin", origin);
    request.header("content-type", "application/json");
    var cookie_buffer: [128]u8 = undefined;
    request.header("cookie", try std.fmt.bufPrint(&cookie_buffer, middleware.cookie_name ++ "={s}", .{&session.token}));
    request.body(change.body);
    request.req.address = .{ .ip4 = .loopback(0) };
    try server.chain(request.req, request.res, route);
    try request.expectStatus(change.expected_status);
    try request.expectBody("{\"ok\":true}");
}

const RunStatus = struct {
    pid: ?std.posix.pid_t,
    ended: bool,
    killed_for_grant: bool,
};

fn runStatus(db: sqlite.Db, run_id: []const u8) !RunStatus {
    const row = try codes.prepared(db,
        \\SELECT pid, ended_at IS NOT NULL, state = 'killed' AND reason = 'grant_changed'
        \\FROM runs WHERE id = ?
    , &.{.{ .text = run_id }});
    defer row.finalize();
    if (!try row.step()) return error.RunMissing;
    return .{
        .pid = if (row.isNull(0)) null else @intCast(row.int(0)),
        .ended = row.int(1) != 0,
        .killed_for_grant = row.int(2) != 0,
    };
}

fn waitFor(app: *App, run_id: []const u8, phase: enum { spawned, ended }) !RunStatus {
    const started = std.Io.Clock.awake.now(testing.io);
    while (true) {
        const status = try codes.run(app, run_id, runStatus);
        if (phase == .ended and status.ended) return status;
        if (phase == .spawned) {
            if (status.ended) return error.RunEndedBeforeSpawn;
            if (status.pid != null) return status;
        }
        if (started.durationTo(std.Io.Clock.awake.now(testing.io)).toMilliseconds() >= 10_000) return error.FixtureRunTimedOut;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn seedStartedWake(db: sqlite.Db, run_id: []const u8) !void {
    try codes.execute(db,
        \\INSERT INTO wakeups (id, member_id, reason, status, run_id, created_at, started_at)
        \\VALUES ('wake', 'remote-agent', 'assignment', 'started', ?, 1, 1)
    , &.{.{ .text = run_id }});
}

fn expectGrantChangeReapsOnlyGrantee(change: GrantChange) !void {
    const gpa = testing.allocator;
    const fixture = try Fixture.create(gpa, testing.io);
    defer fixture.destroy();
    try seed(fixture);
    const now = ids.nowMs(testing.io);
    const session = try sessions.create(&fixture.app, .{ .user_id = "admin", .method = .recovery, .user_agent = null }, now);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var manager = runtime.Manager.init(&fixture.app, .{}, &env);
    defer manager.deinit();
    errdefer manager.shutdown(100) catch {};

    const cases = [_]struct { project_id: []const u8, org_id: []const u8, member_id: []const u8 }{
        .{ .project_id = "shared", .org_id = "remote-org", .member_id = "remote-agent" },
        .{ .project_id = "shared", .org_id = "home", .member_id = "local-agent" },
        .{ .project_id = "neighbor", .org_id = "remote-org", .member_id = "remote-agent" },
    };
    var runs: [cases.len]struct { id: [ids.uuid_len]u8, pid: std.posix.pid_t, token: [tokens.token_len]u8 } = undefined;
    for (cases, &runs) |row, *run| {
        run.id = try manager.startRun(.{
            .spec = .{ .id = "sleep", .argv = &.{ "/bin/sleep", "120" } },
            .repo = "/",
            .prompt = "fixture",
            .project_id = row.project_id,
            .org_id = row.org_id,
            .member_id = row.member_id,
        });
        run.pid = (try waitFor(&fixture.app, &run.id, .spawned)).pid.?;
        try testing.expect(process.groupExists(run.pid));
        run.token = try tokens.mint(&fixture.app, &run.id, &.{.report}, .{ .member = .{
            .org_id = row.org_id,
            .member_id = row.member_id,
        } }, now);
        try testing.expect((try tokens.verify(&fixture.app, arena.allocator(), &run.token)) != null);
    }
    const revoked = &runs[0];
    try codes.run(&fixture.app, &revoked.id, seedStartedWake);

    try sendGrantChange(&fixture.app, &manager, session, change);
    try testing.expect((try tokens.verify(&fixture.app, arena.allocator(), &revoked.token)) == null);
    try testing.expect((try waitFor(&fixture.app, &revoked.id, .ended)).killed_for_grant);
    try testing.expect(!process.pidExists(revoked.pid));
    try testing.expect(!process.groupExists(revoked.pid));

    for (runs[1..]) |*control| {
        try testing.expect(!(try codes.run(&fixture.app, &control.id, runStatus)).ended);
        try testing.expect(process.pidExists(control.pid));
        try testing.expect(process.groupExists(control.pid));
        try testing.expect((try tokens.verify(&fixture.app, arena.allocator(), &control.token)) != null);
    }
    try manager.shutdown(100);
    try manager.waitIdle();
    for (runs[1..]) |control| try testing.expect(!process.groupExists(control.pid));

    const grant = try fixture.db.prepare("SELECT permission FROM grants WHERE id = 'shared-grant'");
    defer grant.finalize();
    if (change.remaining_permission) |permission| {
        try testing.expect(try grant.step());
        try testing.expectEqualStrings(permission, (try grant.text(0)).?);
    } else {
        try testing.expect(!try grant.step());
    }

    try testing.expect(try codes.exists(fixture.db,
        \\SELECT 1 FROM wakeups WHERE id = 'wake' AND status = 'failed' AND ended_at IS NOT NULL
        \\AND json_extract(detail, '$.state') = 'killed' AND json_extract(detail, '$.reason') = 'grant_changed'
    , &.{}));
}

test "federation share downgrade reaps only the grantee's managed run and settles its wake" {
    try expectGrantChangeReapsOnlyGrantee(.{
        .method = .POST,
        .route_pattern = "/api/federation/shares",
        .path = "/api/federation/shares",
        .body = "{\"projectId\":\"shared\",\"peerId\":\"remote\",\"permission\":\"read\"}",
        .expected_status = 201,
        .remaining_permission = "read",
    });
}

test "ordinary project grant deletion reaps only the grantee's managed run and settles its wake" {
    try expectGrantChangeReapsOnlyGrantee(.{
        .method = .DELETE,
        .route_pattern = "/api/projects/:id/grants",
        .path = "/api/projects/shared/grants",
        .project_id_param = "shared",
        .body = "{\"orgId\":\"remote-org\"}",
        .expected_status = 200,
        .remaining_permission = null,
    });
}
