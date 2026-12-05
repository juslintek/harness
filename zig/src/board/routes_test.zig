const std = @import("std");
const httpz = @import("httpz");
const app_mod = @import("../app.zig");
const Fixture = @import("../auth/fixture.zig").Fixture;
const c = @import("../db/c.zig");
const migrate = @import("../db/migrate.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const routes = @import("../http/routes.zig");
const board = @import("routes.zig");
const task_effects = @import("../heartbeat/triggers.zig");

const testing = std.testing;

extern "c" fn sqlite3_busy_handler(
    db: *c.Db,
    callback: ?*const fn (?*anyopaque, c_int) callconv(.c) c_int,
    context: ?*anyopaque,
) c_int;

const Rig = struct {
    fx: *Fixture,
    services: routes.Services,

    fn create() !*Rig {
        const self = try testing.allocator.create(Rig);
        errdefer testing.allocator.destroy(self);
        self.fx = try Fixture.create(testing.allocator, testing.io);
        errdefer self.fx.destroy();
        try self.fx.db.exec(
            \\INSERT INTO users (id, email, name, instance_admin, created_at) VALUES ('owner', 'owner@example.test', 'Owner', 0, 1), ('stranger', 'stranger@example.test', 'Stranger', 1, 1);
            \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org1', 'one', 'One', 1);
            \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('member1', 'org1', 'human', 'owner', 'owner', 'Owner', 'owner', 1);
            \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project1', 'org1', 'P', 'Project', 1);
            \\INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at) VALUES ('task1', 'org1', 'project1', 4611686018427387904, 'Wide', 'café', 'todo', 3.5, 'member1', 11, 12);
        );
        self.services = .{ .app = &self.fx.app, .health = .{ .instance_id = @splat('a') } };
        return self;
    }

    fn destroy(self: *Rig) void {
        self.fx.destroy();
        testing.allocator.destroy(self);
    }

    fn call(self: *Rig, handler: routes.HandlerFn, who: []const u8, id: []const u8, query: ?[]const u8, body: ?[]const u8) !httpz.testing.Testing {
        var web = httpz.testing.init(.{});
        errdefer web.deinit();
        web.param("id", id);
        if (query) |raw| web.url(raw);
        if (body) |raw| web.body(raw);
        var routed: routes.Call = .{
            .services = &self.services,
            .req = web.req,
            .res = web.res,
            .actor = .{ .user_id = who, .instance_admin = std.mem.eql(u8, who, "stranger") },
        };
        handler(&routed) catch |err| {
            const mapped = headers.mapError(err);
            web.res.clearWriter();
            try headers.sendError(web.res, mapped.status, mapped.message);
        };
        return web;
    }
};

test "board reads check project scope before query parsing and preserve wide numbers" {
    const rig = try Rig.create();
    defer rig.destroy();

    var listed = try rig.call(board.listTasks, "owner", "project1", "/api/projects/project1/tasks?status=todo", null);
    defer listed.deinit();
    try listed.expectStatus(200);
    try testing.expect(std.mem.indexOf(u8, listed.res.buffer.written(), "4611686018427387904") != null);
    try testing.expect(std.mem.indexOf(u8, listed.res.buffer.written(), "\"assignee\":null") != null);

    var denied = try rig.call(board.listTasks, "stranger", "project1", "/api/projects/project1/tasks?status=invalid", null);
    defer denied.deinit();
    try denied.expectStatus(404);
    try denied.expectBody("{\"error\":\"not_found\"}");

    var invalid = try rig.call(board.listTasks, "owner", "project1", "/api/projects/project1/tasks?status=invalid", null);
    defer invalid.deinit();
    try invalid.expectStatus(400);
    try invalid.expectBody("{\"error\":\"invalid query\"}");
}

test "board writes commit through the handlers and detail hashes persisted fields" {
    const rig = try Rig.create();
    defer rig.destroy();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var created = try rig.call(board.createTask, "owner", "project1", null, "{\"title\":\"  New 🧪  \",\"description\":\"café\",\"estimateMinutes\":25}");
    defer created.deinit();
    try created.expectStatus(201);
    const response = try std.json.parseFromSliceLeaky(std.json.Value, allocator, created.res.buffer.written(), .{});
    const id = response.object.get("id").?.string;
    const persisted = (try @import("repo.zig").task(rig.fx.db, allocator, id)).?;
    try testing.expectEqualStrings("New 🧪", persisted.title);
    try testing.expectEqualStrings("café", persisted.description);
    try testing.expectEqual(@as(?i64, 25), persisted.estimateMinutes);
    try testing.expectEqual(@as(i64, 4611686018427387905), persisted.number);

    var detail = try rig.call(board.taskDetail, "owner", id, null, null);
    defer detail.deinit();
    try detail.expectStatus(200);
    const detail_body = try std.json.parseFromSliceLeaky(std.json.Value, allocator, detail.res.buffer.written(), .{});
    const hash = detail_body.object.get("editHash").?.string;
    try testing.expectEqual(@as(usize, 64), hash.len);

    var patched = try rig.call(board.patchTask, "owner", id, null, "{\"baseHash\":\"0000000000000000000000000000000000000000000000000000000000000000\",\"estimateMinutes\":null}");
    defer patched.deinit();
    try patched.expectStatus(409);
    const unchanged = (try @import("repo.zig").task(rig.fx.db, allocator, id)).?;
    try testing.expectEqual(@as(?i64, 25), unchanged.estimateMinutes);

    const update_body = try std.fmt.allocPrint(allocator, "{{\"baseHash\":\"{s}\",\"estimateMinutes\":null}}", .{hash});
    var updated = try rig.call(board.patchTask, "owner", id, null, update_body);
    defer updated.deinit();
    try updated.expectStatus(200);
    const cleared = (try @import("repo.zig").task(rig.fx.db, allocator, id)).?;
    try testing.expectEqual(@as(?i64, null), cleared.estimateMinutes);

    var comment = try rig.call(board.createComment, "owner", id, null, "{\"body\":\"  note 🧪  \"}");
    defer comment.deinit();
    try comment.expectStatus(201);
    try testing.expect(std.mem.indexOf(u8, comment.res.buffer.written(), "  note 🧪  ") != null);
    const final_detail = (try @import("repo.zig").detail(rig.fx.db, allocator, id)).?;
    try testing.expectEqual(@as(usize, 1), final_detail.comments.len);
    try testing.expectEqualStrings("  note 🧪  ", final_detail.comments[0].body);
}

test "board patch timestamps are sampled after waiting for SQLite writer lock" {
    const DiskRig = struct {
        const Self = @This();
        app: app_mod.App,
        db: sqlite.Db,
        services: routes.Services,

        fn create(path: []const u8) !*Self {
            const db = try sqlite.Db.open(testing.allocator, path);
            errdefer db.close();
            _ = try migrate.run(db, &migrate.embedded);
            try db.exec(
                \\INSERT INTO users (id, email, name, instance_admin, created_at) VALUES ('owner', 'owner@example.test', 'Owner', 0, 1);
                \\INSERT INTO orgs (id, slug, name, created_at) VALUES ('org1', 'one', 'One', 1);
                \\INSERT INTO members (id, org_id, kind, user_id, handle, display_name, role, created_at) VALUES ('member1', 'org1', 'human', 'owner', 'owner', 'Owner', 'owner', 1);
                \\INSERT INTO projects (id, org_id, key, name, created_at) VALUES ('project1', 'org1', 'P', 'Project', 1);
                \\INSERT INTO tasks (id, org_id, project_id, number, title, description, status, rank, created_by, created_at, updated_at) VALUES ('task1', 'org1', 'project1', 1, 'Task', '', 'todo', 1, 'member1', 1, 1);
            );
            const self = try testing.allocator.create(Self);
            self.db = db;
            self.app = app_mod.App.init(testing.allocator, testing.io);
            self.app.withLock(db.handle, install);
            self.services = .{ .app = &self.app, .health = .{ .instance_id = @splat('a') } };
            return self;
        }

        fn destroy(self: *Self) void {
            self.app.withLock({}, uninstall);
            self.app.deinit();
            self.db.close();
            testing.allocator.destroy(self);
        }

        fn install(handle: *@import("../db/c.zig").Db, state: *app_mod.State) void {
            state.db = handle;
        }

        fn uninstall(_: void, state: *app_mod.State) void {
            state.db = null;
        }

        fn patch(self: *Self) !httpz.testing.Testing {
            var web = httpz.testing.init(.{});
            errdefer web.deinit();
            web.param("id", "task1");
            web.body("{\"title\":\"Updated\"}");
            var routed: routes.Call = .{
                .services = &self.services,
                .req = web.req,
                .res = web.res,
                .actor = .{ .user_id = "owner", .instance_admin = false },
            };
            board.patchTask(&routed) catch |err| {
                const mapped = headers.mapError(err);
                web.res.clearWriter();
                try headers.sendError(web.res, mapped.status, mapped.message);
            };
            return web;
        }
    };
    const Job = struct {
        const Self = @This();
        rig: *DiskRig,
        reply: ?httpz.testing.Testing = null,
        failed: bool = false,

        fn run(job: *Self) void {
            job.reply = job.rig.patch() catch {
                job.failed = true;
                return;
            };
        }
    };
    const BusySignal = struct {
        const Self = @This();
        entered: std.atomic.Value(bool) = .init(false),

        fn callback(context: ?*anyopaque, _: c_int) callconv(.c) c_int {
            const signal: *Self = @ptrCast(@alignCast(context.?));
            signal.entered.store(true, .release);
            return 1;
        }
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "task-time.db" });
    defer testing.allocator.free(path);
    const rig = try DiskRig.create(path);
    defer rig.destroy();
    const writer = try sqlite.Db.open(testing.allocator, path);
    defer writer.close();
    try writer.begin();
    var signal: BusySignal = .{};
    try testing.expectEqual(@as(c_int, 0), sqlite3_busy_handler(rig.db.handle, BusySignal.callback, &signal));
    var job: Job = .{ .rig = rig };
    const thread = try std.Thread.spawn(.{}, Job.run, .{&job});
    var joined = false;
    defer if (!joined) thread.join();
    var writer_open = true;
    defer if (writer_open) writer.rollback() catch @panic("writer rollback failed");

    const deadline = @import("../ids.zig").nowMs(testing.io) + 5_000;
    while (!signal.entered.load(.acquire)) {
        if (@import("../ids.zig").nowMs(testing.io) >= deadline) return error.PatchDidNotReachBusyHandler;
        std.atomic.spinLoopHint();
    }
    const observed_busy_at = @import("../ids.zig").nowMs(testing.io);
    while (@import("../ids.zig").nowMs(testing.io) <= observed_busy_at) std.atomic.spinLoopHint();
    const baseline = @import("../ids.zig").nowMs(testing.io);
    const update = try writer.prepare("UPDATE tasks SET updated_at = ? WHERE id = 'task1'");
    defer update.finalize();
    try update.bindInt(1, baseline);
    _ = try update.step();
    try writer.commit();
    writer_open = false;
    thread.join();
    joined = true;
    try testing.expect(!job.failed);
    var reply = job.reply orelse return error.MissingPatchResponse;
    defer reply.deinit();
    try reply.expectStatus(200);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const response = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), reply.res.buffer.written(), .{});
    try testing.expect(response.object.get("updatedAt").?.integer >= baseline);
}

test "capped event stays committed when wake detail allocation fails" {
    const fixture = try Fixture.create(testing.allocator, testing.io);
    defer fixture.destroy();
    try fixture.addUser("u", false);
    try fixture.run(
        \\INSERT INTO orgs (id,slug,name,created_at) VALUES ('org','org','Org',1);
        \\INSERT INTO members (id,org_id,kind,agent_id,handle,display_name,role,created_at) VALUES ('agent','org','agent','fixture','agent','Agent','member',1);
        \\INSERT INTO members (id,org_id,kind,user_id,handle,display_name,role,created_at) VALUES ('human','org','human','u','owner','Owner','owner',1);
        \\INSERT INTO projects (id,org_id,key,name,created_at) VALUES ('project','org','WE','Web',1);
        \\INSERT INTO tasks (id,org_id,project_id,number,title,description,status,rank,assignee_id,created_by,created_at,updated_at) VALUES ('task','org','project',1,'task','','todo',1,'agent','human',1,1);
        \\INSERT INTO policies (id,layer,target_id,key,value,set_by,updated_at) VALUES ('cap','agent','agent','heartbeat.maxRunsPerHour','1','human',1);
        \\INSERT INTO wakeups (id,member_id,reason,status,run_id,created_at,started_at) VALUES ('prior','agent','assignment','done','prior',1,unixepoch()*1000);
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const task = (try @import("repo.zig").task(fixture.db, arena.allocator(), "task")).?;
    const text: [7500]u8 = @splat('a');
    const comment = try @import("repo.zig").addComment(fixture.db, arena.allocator(), testing.io, "task", "human", &text, 1);
    var scratch: [8192]u8 = undefined;
    var bounded = std.heap.FixedBufferAllocator.init(&scratch);
    try testing.expectError(error.OutOfMemory, task_effects.recordTaskChangeLocked(fixture.db, bounded.allocator(), &fixture.app.guarded, .{
        .kind = .commented,
        .task = task,
        .by = "human",
        .comment = comment,
    }));
    try testing.expectEqual(@as(usize, 1), fixture.app.guarded.cap_logged.count());
    try testing.expectEqual(@as(i64, 1), try count(fixture.db, "SELECT count(*) FROM events WHERE source='heartbeat' AND kind='error'"));
    try testing.expectEqual(@as(i64, 0), try count(fixture.db, "SELECT count(*) FROM wakeups WHERE task_id='task'"));
    try testing.expectEqual(@as(i64, 1), try count(fixture.db, "SELECT count(*) FROM comments WHERE task_id='task'"));

    try task_effects.recordTaskChangeLocked(fixture.db, arena.allocator(), &fixture.app.guarded, .{
        .kind = .commented,
        .task = task,
        .by = "human",
        .comment = comment,
    });
    try testing.expectEqual(@as(i64, 1), try count(fixture.db, "SELECT count(*) FROM events WHERE source='heartbeat' AND kind='error'"));
    try testing.expectEqual(@as(i64, 1), try count(fixture.db, "SELECT count(*) FROM wakeups WHERE task_id='task' AND status='skipped'"));
}

fn count(db: @import("../db/sqlite.zig").Db, query: [:0]const u8) !i64 {
    const stmt = try db.prepare(query);
    defer stmt.finalize();
    if (!try stmt.step()) return error.TestUnexpectedResult;
    return stmt.int(0);
}
