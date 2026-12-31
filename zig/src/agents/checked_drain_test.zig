const std = @import("std");
const agents = @import("routes.zig");
const specs = @import("specs.zig");
const runner = @import("runner.zig");
const httpz = @import("httpz");
const Fixture = @import("../auth/fixture.zig").Fixture;
const routes = @import("../http/routes.zig");
const deploy = @import("../deploy/request_run.zig");
const Transport = @import("../deploy/ssh_transport.zig").Transport;

const Rig = struct {
    env: std.process.Environ.Map,
    ctx: *agents.Ctx,

    fn create() !*Rig {
        const self = try std.testing.allocator.create(Rig);
        errdefer std.testing.allocator.destroy(self);
        self.env = .init(std.testing.allocator);
        errdefer self.env.deinit();
        self.ctx = try agents.Ctx.create(std.testing.allocator, std.testing.io, "/unused", &self.env);
        return self;
    }

    fn destroy(self: *Rig) void {
        self.ctx.destroy();
        self.env.deinit();
        std.testing.allocator.destroy(self);
    }
};

test "agents checked drain: closed admission rejects work and login" {
    const rig = try Rig.create();
    defer rig.destroy();
    try rig.ctx.shutdownChecked();
    try rig.ctx.shutdownChecked();
    try std.testing.expectError(error.AgentAdmissionClosed, rig.ctx.beginWork());
    var spec = specs.find(rig.ctx.specs, "codex").?.*;
    spec.login_args = &.{ "/bin/sh", "-c", "exit 97" };
    try std.testing.expectError(error.AgentAdmissionClosed, agents.startLogin(rig.ctx, std.testing.allocator, &spec, null));
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.logins.count());
}

test "agents checked drain: admitted producer completes outside context mutex" {
    const rig = try Rig.create();
    defer rig.destroy();
    const Producer = struct {
        ctx: *agents.Ctx,
        rejected: std.atomic.Value(bool) = .init(false),
        finished: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.ctx.endWork();
            while (true) {
                self.ctx.beginWork() catch {
                    self.rejected.store(true, .release);
                    self.finished.store(true, .release);
                    return;
                };
                self.ctx.endWork();
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch return;
            }
        }
    };
    try rig.ctx.beginWork();
    var producer: Producer = .{ .ctx = rig.ctx };
    var group: std.Io.Group = .init;
    defer group.cancel(std.testing.io);
    try group.concurrent(std.testing.io, Producer.run, .{&producer});
    try rig.ctx.shutdownChecked();
    try group.await(std.testing.io);
    try std.testing.expect(producer.rejected.load(.acquire));
    try std.testing.expect(producer.finished.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.active_work);
}

test "agents checked drain: active producer timeout retains context without retry" {
    const rig = try Rig.create();
    defer rig.destroy();
    rig.ctx.drain_timeout_ms = 0;
    try rig.ctx.beginWork();
    try std.testing.expectError(error.AgentWorkUnconfirmed, rig.ctx.shutdownChecked());
    rig.ctx.destroy();
    try std.testing.expectEqual(@as(usize, 1), rig.ctx.active_work);
    rig.ctx.endWork();
    try std.testing.expectError(error.AgentDrainUnconfirmed, rig.ctx.shutdownChecked());
    try std.testing.expectError(error.AgentAdmissionClosed, rig.ctx.beginWork());
    rig.ctx.drain_state = .open;
}

test "agents checked drain: checks account and every deploy cleanup and retains failures" {
    const rig = try Rig.create();
    defer rig.destroy();
    const account = try std.testing.allocator.dupe(u8, "retained-account");
    const cleanup: runner.LogoutCleanup = .{ .failure = .{ .cause = error.Timeout, .cleanup_error = error.AccountExitUnknown } };
    try rig.ctx.account_operations.put(std.testing.allocator, account, .{ .cleanup = cleanup });
    rig.ctx.deploy_probes[0].pending = .{ .cause = error.Timeout, .cleanup_error = error.ProbeExitUnknown };
    rig.ctx.deploy_probes[1].pending = .{ .cause = error.Timeout };
    rig.ctx.deploy_transport.pending = .{ .cause = error.Timeout, .cleanup_error = error.TransportExitUnknown };
    try std.testing.expectError(error.AgentCleanupUnconfirmed, rig.ctx.shutdownChecked());
    try std.testing.expect(rig.ctx.deploy_probes[1].pending == null);
    try std.testing.expectEqual(error.AccountExitUnknown, rig.ctx.account_operations.get(account).?.cleanup.failure.?.cleanup_error.?);
    try std.testing.expectEqual(error.ProbeExitUnknown, rig.ctx.deploy_probes[0].pending.?.cleanup_error.?);
    try std.testing.expectEqual(error.TransportExitUnknown, rig.ctx.deploy_transport.pending.?.cleanup_error.?);
    rig.ctx.destroy();
    try std.testing.expectEqual(@as(usize, 1), rig.ctx.account_operations.count());
    try std.testing.expectError(error.AgentDrainUnconfirmed, rig.ctx.shutdownChecked());
    rig.ctx.account_operations.getPtr(account).?.cleanup = .{};
    rig.ctx.deploy_probes[0].pending = null;
    rig.ctx.deploy_transport.pending = null;
    rig.ctx.drain_state = .open;
}

test "agents checked drain: real login group is reaped before success" {
    const rig = try Rig.create();
    defer rig.destroy();
    var spec = specs.find(rig.ctx.specs, "codex").?.*;
    spec.login_args = &.{ "/bin/sh", "-c", "sleep 30" };
    const started = try agents.startLogin(rig.ctx, std.testing.allocator, &spec, null);
    try std.testing.expect(started == .started);
    try rig.ctx.shutdownChecked();
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.logins.count());
}

const DrainTask = struct {
    ctx: *agents.Ctx,
    failure: ?anyerror = null,

    fn run(self: *@This()) void {
        self.ctx.shutdownChecked() catch |err| {
            self.failure = err;
        };
    }
};

fn awaitClosed(ctx: *agents.Ctx) !void {
    for (0..1000) |_| {
        ctx.beginWork() catch |err| {
            try std.testing.expectEqual(error.AgentAdmissionClosed, err);
            return;
        };
        ctx.endWork();
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.AdmissionDidNotClose;
}

fn seedDeploy(fx: *Fixture) !void {
    try fx.addUser("deploy-admin", true);
    try fx.run(
        \\INSERT INTO sessions (id, user_id, token_hash, method, created_at, last_seen_at, expires_at)
        \\VALUES ('deploy-session', 'deploy-admin', 'deploy-hash', 'passkey', 0, 0, 9223372036854775807);
        \\INSERT INTO deploy_requests (id, target, binary_path, binary_sha256, port, status, requested_by, created_at)
        \\VALUES ('queued-deploy', '{"id":"ssh:remote","kind":"ssh","name":"remote","address":"remote"}',
        \\'/missing/pinned-artifact', '0000000000000000000000000000000000000000000000000000000000000000', 9090, 'approved', 'deploy-admin', 0);
    );
}

const deploy_actor: routes.Actor = .{
    .instance_admin = true,
    .user_id = "deploy-admin",
    .session_id = "deploy-session",
    .method = "passkey",
};

test "agents checked drain: rejected deploy never claims its approved row" {
    const rig = try Rig.create();
    defer rig.destroy();
    const fx = try Fixture.create(std.testing.allocator, std.testing.io);
    defer fx.destroy();
    try seedDeploy(fx);
    var jobs: deploy.Runner = .{ .home = "/unused" };
    const services: routes.Services = .{ .app = &fx.app, .health = .{ .instance_id = @splat('a') }, .agents = rig.ctx, .deploy_runner = &jobs };
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.param("id", "queued-deploy");
    var call: routes.Call = .{ .services = &services, .req = web.req, .res = web.res, .actor = deploy_actor };
    try rig.ctx.shutdownChecked();
    try std.testing.expectError(error.AgentAdmissionClosed, deploy.run(&call));
    const row = try fx.db.prepare("SELECT status FROM deploy_requests WHERE id = 'queued-deploy'");
    defer row.finalize();
    try std.testing.expect(try row.step());
    try std.testing.expectEqualStrings("approved", (try row.text(0)).?);
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.active_work);
}

test "agents checked drain: failed deploy claim releases admission" {
    const rig = try Rig.create();
    defer rig.destroy();
    const fx = try Fixture.create(std.testing.allocator, std.testing.io);
    defer fx.destroy();
    try seedDeploy(fx);
    var jobs: deploy.Runner = .{ .home = "/unused" };
    const services: routes.Services = .{ .app = &fx.app, .health = .{ .instance_id = @splat('a') }, .agents = rig.ctx, .deploy_runner = &jobs };
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.param("id", "missing-deploy");
    var call: routes.Call = .{ .services = &services, .req = web.req, .res = web.res, .actor = deploy_actor };
    try std.testing.expectError(error.NotFound, deploy.run(&call));
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.active_work);
    try rig.ctx.shutdownChecked();
}

test "agents checked drain: queued deploy retains admission through cancellation SQL finish" {
    const rig = try Rig.create();
    defer rig.destroy();
    const fx = try Fixture.create(std.testing.allocator, std.testing.io);
    defer fx.destroy();
    try seedDeploy(fx);
    var jobs: deploy.Runner = .{ .home = "/unused" };
    defer jobs.jobs.cancel(std.testing.io);
    jobs.install_lock.lockUncancelable(std.testing.io);
    defer jobs.install_lock.unlock(std.testing.io);
    const services: routes.Services = .{ .app = &fx.app, .health = .{ .instance_id = @splat('a') }, .agents = rig.ctx, .deploy_runner = &jobs };
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.param("id", "queued-deploy");
    var call: routes.Call = .{ .services = &services, .req = web.req, .res = web.res, .actor = deploy_actor };
    try deploy.run(&call);
    try web.expectStatus(202);
    try std.testing.expectEqual(@as(usize, 1), rig.ctx.active_work);
    var draining: DrainTask = .{ .ctx = rig.ctx };
    var drain_tasks: std.Io.Group = .init;
    defer drain_tasks.cancel(std.testing.io);
    try drain_tasks.concurrent(std.testing.io, DrainTask.run, .{&draining});
    try awaitClosed(rig.ctx);
    jobs.jobs.cancel(std.testing.io);
    try drain_tasks.await(std.testing.io);
    try std.testing.expect(draining.failure == null);
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.active_work);
    const row = try fx.db.prepare("SELECT status, result FROM deploy_requests WHERE id = 'queued-deploy'");
    defer row.finalize();
    try std.testing.expect(try row.step());
    try std.testing.expectEqualStrings("failed", (try row.text(0)).?);
    try std.testing.expectEqualStrings("{\"error\":\"server stopped during the deploy\"}", (try row.text(1)).?);
}

test "agents checked drain: admitted transport completes after new admission closes" {
    const rig = try Rig.create();
    defer rig.destroy();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try temporary.dir.realPath(std.testing.io, &root_buffer)];
    try temporary.dir.writeFile(std.testing.io, .{
        .sub_path = "ssh",
        .data = "#!/bin/sh\nfor last; do :; done\nexec /bin/sh -c \"$last\"\n",
        .flags = .{ .permissions = .fromMode(0o700) },
    });
    try rig.env.put("PATH", root);
    const admission = try rig.ctx.admitWork();
    var owned: ?*agents.Work = admission;
    defer if (owned) |pending| rig.ctx.releaseWork(pending) catch unreachable;
    const transport = try Transport.initAdmitted(std.testing.allocator, rig.ctx, admission, .{ .kind = .ssh, .id = "ssh:fixture", .name = "fixture", .address = "fixture" });
    var draining: DrainTask = .{ .ctx = rig.ctx };
    var drain_tasks: std.Io.Group = .init;
    defer drain_tasks.cancel(std.testing.io);
    try drain_tasks.concurrent(std.testing.io, DrainTask.run, .{&draining});
    try awaitClosed(rig.ctx);
    const output = try transport.run(&.{ "printf", "%s", "admitted" });
    defer std.testing.allocator.free(output.stdout);
    try std.testing.expectEqualStrings("admitted", output.stdout);
    try std.testing.expectEqual(@as(usize, 1), rig.ctx.active_work);
    try rig.ctx.releaseWork(admission);
    owned = null;
    try drain_tasks.await(std.testing.io);
    try std.testing.expect(draining.failure == null);
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.active_work);
}

test "agents checked drain: opaque admission rejects forged and foreign handles" {
    const rig = try Rig.create();
    defer rig.destroy();
    const foreign = try Rig.create();
    defer foreign.destroy();
    try std.testing.expect(@typeInfo(agents.Work) == .@"opaque");
    var forged_storage: u64 = 0;
    const forged: *const agents.Work = @ptrCast(&forged_storage);
    const target = @import("../deploy/targets.zig").Target{ .kind = .ssh, .id = "ssh:fixture", .name = "fixture", .address = "fixture" };
    try rig.ctx.shutdownChecked();
    try std.testing.expectError(error.AgentAdmissionUnknown, Transport.initAdmitted(std.testing.allocator, rig.ctx, forged, target));
    const admission = try foreign.ctx.admitWork();
    defer foreign.ctx.releaseWork(admission) catch unreachable;
    try std.testing.expectError(error.AgentAdmissionUnknown, Transport.initAdmitted(std.testing.allocator, rig.ctx, admission, target));
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.active_work);
    try std.testing.expectEqual(@as(usize, 1), foreign.ctx.active_work);
}

test "agents checked drain: released handles stay expired and active borrows prevent release" {
    const rig = try Rig.create();
    defer rig.destroy();
    const admission = try rig.ctx.admitWork();
    const transport = try Transport.initAdmitted(std.testing.allocator, rig.ctx, admission, .{ .kind = .ssh, .id = "ssh:fixture", .name = "fixture", .address = "fixture" });
    try rig.ctx.borrowWork(admission);
    try std.testing.expectError(error.AgentAdmissionBorrowed, rig.ctx.releaseWork(admission));
    try std.testing.expectEqual(@as(usize, 1), rig.ctx.active_work);
    try rig.ctx.returnWork(admission);
    try std.testing.expectError(error.AgentAdmissionNotBorrowed, rig.ctx.returnWork(admission));
    try rig.ctx.releaseWork(admission);
    try std.testing.expectError(error.AgentAdmissionExpired, rig.ctx.releaseWork(admission));
    const replacement = try rig.ctx.admitWork();
    try std.testing.expect(admission != replacement);
    try rig.ctx.releaseWork(replacement);
    try rig.ctx.shutdownChecked();
    try std.testing.expectError(error.AgentAdmissionExpired, transport.run(&.{ "printf", "%s", "forbidden" }));
    try std.testing.expectError(error.AgentAdmissionExpired, rig.ctx.borrowWork(admission));
    try std.testing.expectEqual(@as(usize, 0), rig.ctx.active_work);
}

test "agents checked drain: failed deploy final SQL retains exact owner and prevents success" {
    var memory = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer memory.deinit();
    const gpa = memory.allocator();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const ctx = try agents.Ctx.create(gpa, std.testing.io, "/unused", &env);
    defer ctx.destroy();
    const fx = try Fixture.create(gpa, std.testing.io);
    defer fx.destroy();
    try seedDeploy(fx);
    try fx.run(
        \\CREATE TRIGGER reject_deploy_finish BEFORE UPDATE ON deploy_requests
        \\WHEN OLD.status = 'running' AND NEW.status IN ('done', 'failed')
        \\BEGIN SELECT RAISE(FAIL, 'final deploy SQL rejected'); END;
    );
    var jobs: deploy.Runner = .{ .home = "/unused" };
    defer jobs.jobs.cancel(std.testing.io);
    jobs.install_lock.lockUncancelable(std.testing.io);
    defer jobs.install_lock.unlock(std.testing.io);
    const services: routes.Services = .{ .app = &fx.app, .health = .{ .instance_id = @splat('a') }, .agents = ctx, .deploy_runner = &jobs };
    var web = httpz.testing.init(.{});
    defer web.deinit();
    web.param("id", "queued-deploy");
    var call: routes.Call = .{ .services = &services, .req = web.req, .res = web.res, .actor = deploy_actor };
    try deploy.run(&call);
    try web.expectStatus(202);
    try std.testing.expectError(error.Constraint, jobs.shutdownChecked(std.testing.io));
    const retained = jobs.retainedFailure(std.testing.io).?;
    try std.testing.expectEqualStrings("queued-deploy", retained.id);
    try std.testing.expectEqual(error.Constraint, retained.failure);
    try std.testing.expectEqual(@as(usize, 1), ctx.active_work);
    try std.testing.expectError(error.Constraint, ctx.shutdownChecked());
    try std.testing.expectError(error.AgentAdmissionExpired, ctx.releaseWork(retained.admission));
    ctx.destroy();
    try std.testing.expectError(error.AgentAdmissionClosed, ctx.beginWork());
    try fx.run("DROP TRIGGER reject_deploy_finish");
    try std.testing.expectError(error.Constraint, jobs.shutdownChecked(std.testing.io));
    try std.testing.expectError(error.Constraint, ctx.shutdownChecked());
    const unchanged = jobs.retainedFailure(std.testing.io).?;
    try std.testing.expect(retained.admission == unchanged.admission);
    try std.testing.expectEqualStrings(retained.id, unchanged.id);
    const row = try fx.db.prepare("SELECT status, result FROM deploy_requests WHERE id = 'queued-deploy'");
    defer row.finalize();
    try std.testing.expect(try row.step());
    try std.testing.expectEqualStrings("running", (try row.text(0)).?);
    try std.testing.expect(row.isNull(1));
}
