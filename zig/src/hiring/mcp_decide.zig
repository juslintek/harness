const std = @import("std");
const app_mod = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const sqlite = @import("../db/sqlite.zig");
const ids = @import("../ids.zig");
const guard = @import("../orgs/guard.zig");
const body = @import("body.zig");
const repo = @import("repo.zig");
const scoring = @import("score.zig");
const settle = @import("settle.zig");
const wake_admission = @import("../runtimes/reviewer_admission.zig");

const eql = std.mem.eql;

pub const unavailable = "decision wake is unavailable";
pub const DecisionWake = struct { run_id: []const u8, abort: *const std.Io.Event };

pub const Request = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    org_id: []const u8,
    member_id: []const u8,
    hire_id: []const u8,
    wake: ?DecisionWake = null,
    decision: body.Decision,
};

pub fn run(app: *app_mod.App, request: Request) !settle.Result {
    return codes.runTx(app, request, decide);
}

fn decide(db: sqlite.Db, request: Request) !settle.Result {
    const ctx: guard.Ctx = .{ .arena = request.arena, .io = request.io, .now = ids.nowMs(request.io), .actor = .{} };
    if (request.wake) |wake| {
        if (wake.abort.isSet()) return .{ .failure = unavailable };
        wake_admission.authorizeTool(db, ctx.arena, wake.run_id, request.org_id, request.member_id, request.hire_id, .deciding, ctx.now) catch |err| switch (err) {
            error.ReviewerUnavailable => return .{ .failure = unavailable },
            else => return err,
        };
    }
    const head = try repo.headOf(db, ctx.arena, request.org_id, request.hire_id) orelse return .{ .failure = "unknown hire" };
    const mode = try scoring.value(db, ctx, .{ .org_id = head.org_id, .team_id = head.team_id }, .@"hiring.decision");
    if (mode == .string and eql(u8, mode.string, "human")) return .{ .failure = "this org lets only a person decide hires" };

    const denied: settle.Result = .{ .failure = "not allowed to decide" };
    const member = try guard.memberInOrg(db, ctx, head.org_id, request.member_id) orelse return denied;
    switch (member.kind) {
        .human => if (!member.role.atLeast(.admin)) return denied,
        .agent => {
            const approver = try repo.approver(db, ctx.arena, head) orelse return denied;
            if (!eql(u8, approver, member.id)) return denied;
        },
    }

    if (request.decision.candidate) |candidate| {
        if (candidate.len == 0) return .{ .failure = "unknown candidate" };
    }
    return settle.decide(db, ctx, head, member.id, request.decision);
}
