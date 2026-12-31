const std = @import("std");
const agents = @import("../agents/routes.zig");
const App = @import("../app.zig").App;
const artifact = @import("artifact.zig");
const codes = @import("../auth/codes.zig");
const executor = @import("executor.zig");
const headers = @import("../http/headers.zig");
const ids = @import("../ids.zig");
const middleware = @import("../auth/middleware.zig");
const requests = @import("request_reads.zig");
const routes = @import("../http/routes.zig");
const sessions = @import("../auth/sessions.zig");
const sqlite = @import("../db/sqlite.zig");

const Allocator = std.mem.Allocator;
const interrupted = "server stopped during the deploy";

pub const Runner = struct {
    home: []const u8,
    jobs: std.Io.Group = .init,
    install_lock: std.Io.Mutex = .init,
    failure_mutex: std.Io.Mutex = .init,
    failed_jobs: ?*Job = null,

    pub const Failure = struct { id: []const u8, failure: anyerror, admission: *const agents.Work };

    pub fn retainedFailure(self: *Runner, io: std.Io) ?Failure {
        self.failure_mutex.lockUncancelable(io);
        defer self.failure_mutex.unlock(io);
        const job = self.failed_jobs orelse return null;
        return .{ .id = job.id, .failure = job.finalization_error.?, .admission = job.admission };
    }

    pub fn checkDrained(self: *Runner, io: std.Io) !void {
        if (self.retainedFailure(io)) |failure| return failure.failure;
    }

    pub fn shutdownChecked(self: *Runner, io: std.Io) !void {
        self.jobs.cancel(io);
        try self.checkDrained(io);
    }
};

const Claim = struct {
    arena: Allocator,
    actor: routes.Actor,
    id: []const u8,
    io: std.Io,

    fn save(db: sqlite.Db, args: Claim) anyerror!requests.Request {
        const now = ids.nowMs(args.io);
        if (!(try sessions.currentInstanceAdmin(db, args.actor, now) orelse return error.Unauthorized))
            return error.Forbidden;
        const touched = try codes.touched(
            db,
            "UPDATE deploy_requests SET status = 'running' WHERE id = ? AND status = 'approved' RETURNING 1",
            &.{.{ .text = args.id }},
        );
        if (touched == 0) {
            if (!try codes.exists(db, "SELECT 1 FROM deploy_requests WHERE id = ?", &.{.{ .text = args.id }}))
                return error.NotFound;
            return error.NotApproved;
        }
        return (try requests.getById(db, args.arena, args.id)) orelse error.CorruptRow;
    }
};

fn releaseUnstarted(db: sqlite.Db, id: []const u8) anyerror!void {
    try codes.execute(db, "UPDATE deploy_requests SET status = 'approved' WHERE id = ? AND status = 'running'", &.{.{ .text = id }});
}

pub fn run(call: *routes.Call) !void {
    const actor = call.actor orelse return error.Unauthorized;
    const ctx = call.services.agents orelse return routes.notImplemented(call);
    const runner = call.services.deploy_runner orelse return routes.notImplemented(call);
    const admission = try ctx.admitWork();
    var admission_transferred = false;
    defer if (!admission_transferred) ctx.releaseWork(admission) catch unreachable;
    const app = call.services.app;
    const arena = call.res.arena;
    const id = try middleware.percentDecode(arena, call.req.param("id") orelse return error.NotFound);
    var started = false;
    const job = try app.gpa.create(Job);
    defer if (!started) app.gpa.destroy(job);
    const owned_id = try app.gpa.dupe(u8, id);
    const own_origin = app.gpa.dupe(u8, call.origin) catch |err| {
        app.gpa.free(owned_id);
        return err;
    };
    defer if (!started) {
        app.gpa.free(own_origin);
        app.gpa.free(owned_id);
    };

    const row = codes.runTx(app, Claim{ .arena = arena, .actor = actor, .id = id, .io = app.io }, Claim.save) catch |err| switch (err) {
        error.NotApproved => return headers.sendError(call.res, 409, "not_approved_or_already_started"),
        else => return err,
    };
    job.* = .{
        .app = app,
        .ctx = ctx,
        .admission = admission,
        .runner = runner,
        .id = owned_id,
        .origin = own_origin,
        .instance_id = call.services.health.instance_id,
    };
    runner.jobs.concurrent(app.io, Job.run, .{job}) catch {
        codes.run(app, id, releaseUnstarted) catch |err| {
            job.retainFailure(err);
            admission_transferred = true;
            started = true;
            return err;
        };
        return headers.sendError(call.res, 503, "temporarily_unavailable");
    };
    admission_transferred = true;
    started = true;
    call.res.status = 202;
    try headers.sendJson(call.res, row);
}

const Read = struct {
    arena: Allocator,
    id: []const u8,

    fn request(db: sqlite.Db, args: Read) anyerror!?requests.Request {
        return requests.getById(db, args.arena, args.id);
    }
};

const Finish = struct {
    id: []const u8,
    status: []const u8,
    result: []const u8,

    fn save(db: sqlite.Db, args: Finish) anyerror!void {
        const touched = try codes.touched(db, "UPDATE deploy_requests SET status = ?, result = ? WHERE id = ? AND status = 'running' RETURNING 1", &.{
            .{ .text = args.status }, .{ .text = args.result }, .{ .text = args.id },
        });
        if (touched != 1) return error.DeployFinalizationChanged;
    }
};

const Job = struct {
    app: *App,
    ctx: *agents.Ctx,
    admission: *agents.Work,
    runner: *Runner,
    id: []const u8,
    origin: []const u8,
    instance_id: [ids.uuid_len]u8,
    finalization_error: ?anyerror = null,
    admission_error: ?anyerror = null,
    next_failed: ?*Job = null,

    fn execute(job: *Job, arena: Allocator) !executor.Result {
        const io = job.app.io;
        try job.runner.install_lock.lock(io);
        defer job.runner.install_lock.unlock(io);
        const row = (try codes.run(job.app, Read{ .arena = arena, .id = job.id }, Read.request)) orelse return error.NotFound;
        if (!std.mem.eql(u8, row.status, "running")) return error.NotApproved;
        const home = job.runner.home;
        const staged = try artifact.stage(arena, io, home, job.id, row.binaryPath, row.binarySha256);
        defer artifact.removeStage(io, home, job.id) catch |err| std.log.warn("could not remove deploy snapshot: {t}", .{err});
        return executor.executeAdmitted(arena, job.ctx, job.admission, job.app, job.origin, &job.instance_id, row, staged);
    }

    fn run(job: *Job) void {
        var finalized = false;
        defer if (finalized) job.destroy();
        var storage = std.heap.ArenaAllocator.init(job.app.gpa);
        defer storage.deinit();
        const arena = storage.allocator();
        if (job.execute(arena)) |result| {
            job.finish(arena, "done", result) catch |err| {
                job.retainFailure(err);
                return;
            };
        } else |err| {
            const message = switch (err) {
                error.Canceled => interrupted,
                error.ArtifactChanged => "the binary changed after it was approved",
                else => executor.failureMessage(err),
            };
            job.finish(arena, "failed", .{ .@"error" = message }) catch |failure| {
                job.retainFailure(failure);
                return;
            };
        }
        finalized = true;
    }

    fn destroy(job: *Job) void {
        const ctx = job.ctx;
        const admission = job.admission;
        const gpa = job.app.gpa;
        gpa.free(job.id);
        gpa.free(job.origin);
        gpa.destroy(job);
        ctx.releaseWork(admission) catch unreachable;
    }

    fn retainFailure(job: *Job, failure: anyerror) void {
        job.finalization_error = failure;
        job.ctx.failWork(job.admission, failure) catch |err| {
            job.admission_error = err;
        };
        const io = job.app.io;
        job.runner.failure_mutex.lockUncancelable(io);
        defer job.runner.failure_mutex.unlock(io);
        job.next_failed = job.runner.failed_jobs;
        job.runner.failed_jobs = job;
    }

    fn finish(job: *Job, arena: Allocator, status: []const u8, result: anytype) !void {
        const io = job.app.io;
        const previous = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(previous);
        const encoded = try std.json.Stringify.valueAlloc(arena, result, .{});
        try codes.run(job.app, Finish{ .id = job.id, .status = status, .result = encoded }, Finish.save);
    }
};

fn ownsStage(db: sqlite.Db, id: []const u8) anyerror!bool {
    return codes.exists(db, "SELECT 1 FROM deploy_requests WHERE id = ? AND status IN ('running', 'done', 'failed')", &.{.{ .text = id }});
}

fn markInterrupted(db: sqlite.Db, _: void) anyerror!void {
    try db.exec("UPDATE deploy_requests SET status = 'failed', result = '{\"error\":\"" ++ interrupted ++ "\"}' WHERE status = 'running'");
}

pub fn recover(app: *App, home: []const u8) !void {
    const dir = try std.Io.Dir.openDirAbsolute(app.io, home, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(app.io);
    var entries = dir.iterate();
    while (try entries.next(app.io)) |entry| {
        if (entry.kind != .directory) continue;
        const id = artifact.stageId(entry.name) orelse continue;
        if (!try codes.run(app, id, ownsStage)) continue;
        artifact.removeStage(app.io, home, id) catch |err| std.log.warn("could not remove interrupted deploy snapshot: {t}", .{err});
    }
    try codes.run(app, {}, markInterrupted);
}
