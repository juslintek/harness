const std = @import("std");
const codes = @import("../auth/codes.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const headers = @import("../http/headers.zig");
const Call = @import("../http/routes.zig").Call;
const ids = @import("../ids.zig");
const json = @import("../json.zig");
const fail = @import("../orgs/fail.zig");
const guard = @import("../orgs/guard.zig");
const parity = @import("../parity.zig");
const JsNum = @import("routes.zig").JsNum;

const Error = guard.Error || error{ ScopeOutsideOrg, Unexpected };
const Scope = enum { org, team, member };
const Body = struct { kind: Scope, id: []const u8, monthly_usd: f64 };
pub const BudgetState = enum { ok, warn, paused };
pub const BudgetStateCache = std.StringHashMapUnmanaged(BudgetState);
pub const BudgetView = struct {
    id: []const u8,
    scopeKind: Scope,
    scopeId: []const u8,
    monthlyUsd: JsNum,
    spentUsd: JsNum,
    ratio: JsNum,
    state: BudgetState,
    unpriced: i64,
};

fn parseBody(ctx: guard.Ctx, raw: []const u8) Error!Body {
    const normalized = try parity.normalizeJsonSurrogates(ctx.arena, raw);
    const value = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, normalized, json.parse_options) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidBody,
    };
    const obj = switch (value) {
        .object => |obj| obj,
        else => return error.InvalidBody,
    };
    if (obj.count() != 3) return error.InvalidBody;
    const kind = switch (obj.get("scopeKind") orelse return error.InvalidBody) {
        .string => |s| std.meta.stringToEnum(Scope, s) orelse return error.InvalidBody,
        else => return error.InvalidBody,
    };
    const id = switch (obj.get("scopeId") orelse return error.InvalidBody) {
        .string => |s| s,
        else => return error.InvalidBody,
    };
    const len = parity.codePoints(id) catch return error.InvalidBody;
    if (len < 1 or len > 100) return error.InvalidBody;
    const usd: f64 = switch (obj.get("monthlyUsd") orelse return error.InvalidBody) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch return error.InvalidBody,
        else => return error.InvalidBody,
    };
    if (!std.math.isFinite(usd) or usd <= 0) return error.InvalidBody;
    return .{ .kind = kind, .id = id, .monthly_usd = usd };
}

fn scopeInOrg(db: sqlite.Db, body: Body, org_id: []const u8) Error!bool {
    if (body.kind == .org) return std.mem.eql(u8, body.id, org_id);
    const sql = switch (body.kind) {
        .org => unreachable,
        .team => "SELECT 1 FROM teams WHERE id = ? AND org_id = ?",
        .member => "SELECT 1 FROM members WHERE id = ? AND org_id = ?",
    };
    const stmt = try db.prepare(sql);
    defer stmt.finalize();
    try stmt.bindText(1, body.id);
    try stmt.bindText(2, org_id);
    return stmt.step();
}

pub fn estimateCost(db: sqlite.Db, runtime: ?[]const u8, model_id: ?[]const u8, input: f64, output: f64, cache_read: f64) Error!?f64 {
    const price = try @import("../router/registry.zig").priceOf(db, runtime, model_id) orelse return null;
    return (input * price.input + output * price.output + cache_read * price.cache_read) / 1_000_000;
}

fn view(db: sqlite.Db, arena: std.mem.Allocator, now: i64, budget: sqlite.Stmt) Error!BudgetView {
    const id = try budget.textAlloc(arena, 0) orelse return error.Unexpected;
    const kind_name = try budget.text(1) orelse return error.Unexpected;
    const kind = std.meta.stringToEnum(Scope, kind_name) orelse return error.Unexpected;
    const scope_id = try budget.textAlloc(arena, 2) orelse return error.Unexpected;
    const monthly_usd = budget.real(3);
    const group_sql =
        \\SELECT r.agent_id, e.gen_ai_request_model, count(*),
        \\ COALESCE(sum(e.gen_ai_usage_input_tokens), 0), COALESCE(sum(e.gen_ai_usage_output_tokens), 0),
        \\ COALESCE(sum(e.cache_read_tokens), 0), sum(e.reported_cost_usd),
        \\ e.reported_cost_usd IS NOT NULL AS reported
        \\FROM events e JOIN runs r ON r.id = e.run_id
        \\WHERE e.kind = 'usage' AND e.ts >= unixepoch(?1 / 1000, 'unixepoch', 'start of month') * 1000
        \\ AND COALESCE(r.member_id, r.charged_to) IN (
    ;
    const tail = ") GROUP BY r.agent_id, e.gen_ai_request_model, reported";
    const groups = try db.prepare(switch (kind) {
        .org => group_sql ++ "SELECT id FROM members WHERE org_id = ?2" ++ tail,
        .team => group_sql ++ "SELECT member_id FROM team_members WHERE team_id = ?2" ++ tail,
        .member => group_sql ++ "SELECT id FROM members WHERE id = ?2" ++ tail,
    });
    defer groups.finalize();
    try groups.bindInt(1, now);
    try groups.bindText(2, scope_id);
    var spent: f64 = 0;
    var unpriced: i64 = 0;
    while (try groups.step()) {
        if (groups.int(7) == 1) {
            spent += groups.real(6);
        } else if (try estimateCost(db, try groups.text(0), try groups.text(1), groups.real(3), groups.real(4), groups.real(5))) |cost| {
            spent += cost;
        } else {
            unpriced += groups.int(2);
        }
    }
    const ratio = spent / monthly_usd;
    return .{
        .id = id,
        .scopeKind = kind,
        .scopeId = scope_id,
        .monthlyUsd = .{ .value = monthly_usd },
        .spentUsd = .{ .value = spent },
        .ratio = .{ .value = ratio },
        .state = if (ratio >= 1) .paused else if (ratio >= 0.8) .warn else .ok,
        .unpriced = unpriced,
    };
}

const ResultColumns = "id, scope_kind, scope_id, monthly_usd";

pub fn memberBudgetState(db: sqlite.Db, arena: std.mem.Allocator, now: i64, org_id: []const u8, member_id: []const u8, cache: *BudgetStateCache) Error!BudgetState {
    const budgets = try db.prepare("SELECT " ++ ResultColumns ++
        \\
        \\FROM budgets WHERE org_id = ?1 AND (
        \\  (scope_kind = 'org' AND scope_id = ?1)
        \\  OR (scope_kind = 'member' AND scope_id = ?2)
        \\  OR (scope_kind = 'team' AND scope_id IN (
        \\    SELECT t.id FROM teams t JOIN team_members tm ON tm.team_id = t.id
        \\    WHERE t.org_id = ?1 AND tm.member_id = ?2
        \\  ))
        \\)
    );
    defer budgets.finalize();
    try budgets.bindText(1, org_id);
    try budgets.bindText(2, member_id);
    var result: BudgetState = .ok;
    while (try budgets.step()) {
        const id = try budgets.text(0) orelse return error.Unexpected;
        const state = cache.get(id) orelse computed: {
            const budget = try view(db, arena, now, budgets);
            try cache.put(arena, budget.id, budget.state);
            break :computed budget.state;
        };
        switch (state) {
            .paused => return .paused,
            .warn => result = .warn,
            .ok => {},
        }
    }
    return result;
}

fn listLocked(db: sqlite.Db, args: guard.Args(guard.Empty)) Error![]BudgetView {
    const access = try guard.resolveOrg(db, args.ctx, args.slug, .admin);
    return budgetViews(db, args.ctx.arena, access.org.id, args.ctx.now);
}

pub fn budgetViews(db: sqlite.Db, arena: std.mem.Allocator, org_id: []const u8, now: i64) Error![]BudgetView {
    const budgets = try db.prepare("SELECT " ++ ResultColumns ++ " FROM budgets WHERE org_id = ? ORDER BY scope_kind, scope_id");
    defer budgets.finalize();
    try budgets.bindText(1, org_id);
    var result: std.ArrayList(BudgetView) = .empty;
    while (try budgets.step()) try result.append(arena, try view(db, arena, now, budgets));
    return result.items;
}

fn upsertLocked(db: sqlite.Db, args: guard.Args([]const u8)) Error!BudgetView {
    try guard.needStepUp(args.ctx);
    const access = try guard.resolveOrg(db, args.ctx, args.slug, .admin);
    const body = try parseBody(args.ctx, try guard.bodyOf([]const u8, args));
    if (!try scopeInOrg(db, body, access.org.id)) return error.ScopeOutsideOrg;

    const stmt = try db.prepare(
        \\INSERT INTO budgets (id, org_id, scope_kind, scope_id, monthly_usd, created_by, updated_at)
        \\VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT (scope_kind, scope_id) DO UPDATE SET
        \\ monthly_usd = excluded.monthly_usd, updated_at = excluded.updated_at
        \\ RETURNING
        ++ " " ++ ResultColumns,
    );
    defer stmt.finalize();
    const id = ids.uuidV7(args.ctx.io);
    try stmt.bindText(1, &id);
    try stmt.bindText(2, access.org.id);
    try stmt.bindText(3, @tagName(body.kind));
    try stmt.bindText(4, body.id);
    try stmt.bindReal(5, body.monthly_usd);
    try stmt.bindText(6, access.member.id);
    try stmt.bindInt(7, args.ctx.now);
    if (!try stmt.step()) return error.Unexpected;
    const result = try view(db, args.ctx.arena, args.ctx.now, stmt);
    if (try stmt.step()) return error.Unexpected;
    return result;
}

fn deleteLocked(db: sqlite.Db, args: guard.Args(guard.Empty)) Error!guard.Ok {
    try guard.needStepUp(args.ctx);
    const access = try guard.resolveOrg(db, args.ctx, args.slug, .admin);
    const stmt = try db.prepare("DELETE FROM budgets WHERE id = ? AND org_id = ? RETURNING id");
    defer stmt.finalize();
    try stmt.bindText(1, args.id);
    try stmt.bindText(2, access.org.id);
    if (!try stmt.step()) return error.NotFound;
    if (try stmt.step()) return error.Unexpected;
    return .{};
}

fn requestArgs(comptime T: type, call: *Call) !guard.Args(T) {
    const io = call.services.app.io;
    const arena = call.req.arena;
    return .{
        .ctx = .{
            .arena = arena,
            .io = io,
            .actor = call.actor orelse return error.Unauthorized,
            .now = ids.nowMs(io),
        },
        .slug = try middleware.percentDecode(arena, call.req.param("org") orelse ""),
        .id = try middleware.percentDecode(arena, call.req.param("id") orelse ""),
    };
}

pub fn list(call: *Call) anyerror!void {
    const args = try requestArgs(guard.Empty, call);
    const result = codes.run(call.services.app, args, listLocked) catch |err| return fail.send(call.res, err);
    try headers.sendJson(call.res, result);
}

pub fn upsert(call: *Call) anyerror!void {
    var args = try requestArgs([]const u8, call);
    args.body = call.req.body();
    const result = fail.inTx(call.services.app, args, upsertLocked) catch |err| switch (err) {
        error.ScopeOutsideOrg => return headers.sendError(call.res, 400, "scope not in this org"),
        else => return fail.send(call.res, err),
    };
    try headers.sendJson(call.res, result);
}

pub fn delete(call: *Call) anyerror!void {
    const args = try requestArgs(guard.Empty, call);
    const result = fail.inTx(call.services.app, args, deleteLocked) catch |err| return fail.send(call.res, err);
    try headers.sendJson(call.res, result);
}
