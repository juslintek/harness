const std = @import("std");
const sqlite = @import("../db/sqlite.zig");
const migrate = @import("../db/migrate.zig");
const parity = @import("../parity.zig");

pub const StorageMode = enum { legacy, @"linux-srt-v1" };
pub const ObjectFormat = enum { sha1, sha256 };
pub const State = enum { preparing, ready, publishing, conflict };
pub const Owner = struct {
    ownerId: []const u8,
    canonicalSourceRepo: []const u8,
    sourceGitDir: []const u8,
    checkoutPath: []const u8,
    privateGitDir: []const u8,
    objectFormat: ObjectFormat,
    baseOid: []const u8,
    publishedOid: []const u8,
    storageMode: StorageMode,
    state: State,
    pendingExpectedOid: ?[]const u8,
    pendingNewOid: ?[]const u8,
    conflictReason: ?[]const u8,
    revision: i64,
    publicationGeneration: ?i64,
    createdAt: i64,
    updatedAt: i64,
    publicRef: []const u8,
    branch: []const u8,
};
pub const NewOwner = struct {
    ownerId: []const u8,
    canonicalSourceRepo: []const u8,
    sourceGitDir: []const u8,
    checkoutPath: []const u8,
    privateGitDir: []const u8,
    objectFormat: ObjectFormat,
    baseOid: []const u8,
    storageMode: StorageMode = .legacy,
};
pub const Error = sqlite.Error || std.mem.Allocator.Error || error{ InvalidInput, NotFound, Conflict, CorruptRow };

const uuid_len = 36;

fn validUuid(value: []const u8) bool {
    if (value.len != uuid_len) return false;
    for (value, 0..) |ch, i| {
        if (i == 8 or i == 13 or i == 18 or i == 23) {
            if (ch != '-') return false;
        } else if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return false;
    }
    return true;
}

fn validateId(value: []const u8) Error!void {
    if (!validUuid(value)) return error.InvalidInput;
}

fn absolutePath(value: []const u8) bool {
    return value.len > 0 and value[0] == '/' and std.mem.indexOfScalar(u8, value, 0) == null;
}

fn validateOid(value: []const u8, format: ObjectFormat) Error!void {
    const length: usize = if (format == .sha1) 40 else 64;
    if (value.len != length) return error.InvalidInput;
    for (value) |ch| if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) return error.InvalidInput;
}

fn column(stmt: sqlite.Stmt, arena: std.mem.Allocator, index: c_int) Error![]const u8 {
    return try stmt.textAlloc(arena, index) orelse error.CorruptRow;
}

fn readOwner(stmt: sqlite.Stmt, arena: std.mem.Allocator) Error!Owner {
    const object_format = std.meta.stringToEnum(ObjectFormat, (try column(stmt, arena, 5))) orelse return error.CorruptRow;
    const state = std.meta.stringToEnum(State, (try column(stmt, arena, 8))) orelse return error.CorruptRow;
    const storage_mode = std.meta.stringToEnum(StorageMode, (try stmt.text(16)) orelse return error.CorruptRow) orelse return error.CorruptRow;
    const owner_id = try column(stmt, arena, 0);
    const branch = try std.fmt.allocPrint(arena, "harness/{s}", .{owner_id});
    const public_ref = try std.fmt.allocPrint(arena, "refs/heads/{s}", .{branch});
    return .{
        .ownerId = owner_id,
        .canonicalSourceRepo = try column(stmt, arena, 1),
        .sourceGitDir = try column(stmt, arena, 2),
        .checkoutPath = try column(stmt, arena, 3),
        .privateGitDir = try column(stmt, arena, 4),
        .objectFormat = object_format,
        .baseOid = try column(stmt, arena, 6),
        .publishedOid = try column(stmt, arena, 7),
        .storageMode = storage_mode,
        .state = state,
        .pendingExpectedOid = try stmt.textAlloc(arena, 9),
        .pendingNewOid = try stmt.textAlloc(arena, 10),
        .conflictReason = try stmt.textAlloc(arena, 11),
        .revision = stmt.int(12),
        .publicationGeneration = if (stmt.isNull(13)) null else stmt.int(13),
        .createdAt = stmt.int(14),
        .updatedAt = stmt.int(15),
        .publicRef = public_ref,
        .branch = branch,
    };
}

const owner_columns = "owner_id, canonical_source_repo, source_git_dir, checkout_path, private_git_dir, object_format, base_oid, published_oid, state, pending_expected_oid, pending_new_oid, conflict_reason, revision, publication_generation, created_at, updated_at, storage_mode";
const joined_owner_columns = "o.owner_id, o.canonical_source_repo, o.source_git_dir, o.checkout_path, o.private_git_dir, o.object_format, o.base_oid, o.published_oid, o.state, o.pending_expected_oid, o.pending_new_oid, o.conflict_reason, o.revision, o.publication_generation, o.created_at, o.updated_at, o.storage_mode";

fn getValid(db: sqlite.Db, arena: std.mem.Allocator, owner_id: []const u8) Error!?Owner {
    const sql = "SELECT " ++ owner_columns ++ " FROM private_git_owners WHERE owner_id = ?";
    const stmt = try db.prepare(sql);
    defer stmt.finalize();
    try stmt.bindText(1, owner_id);
    if (!try stmt.step()) return null;
    return try readOwner(stmt, arena);
}

pub fn get(db: sqlite.Db, arena: std.mem.Allocator, owner_id: []const u8) Error!?Owner {
    try validateId(owner_id);
    return getValid(db, arena, owner_id);
}

pub fn require(db: sqlite.Db, arena: std.mem.Allocator, owner_id: []const u8) Error!Owner {
    return (try get(db, arena, owner_id)) orelse error.NotFound;
}

pub fn find(db: sqlite.Db, arena: std.mem.Allocator, checkout_path: []const u8) Error!?Owner {
    if (!absolutePath(checkout_path)) return error.InvalidInput;
    const sql = "SELECT " ++ owner_columns ++ " FROM private_git_owners WHERE checkout_path = ?";
    const stmt = try db.prepare(sql);
    defer stmt.finalize();
    try stmt.bindText(1, checkout_path);
    if (!try stmt.step()) return null;
    return try readOwner(stmt, arena);
}

pub fn listPublishing(db: sqlite.Db, arena: std.mem.Allocator) Error![]Owner {
    const stmt = try db.prepare("SELECT " ++ owner_columns ++ " FROM private_git_owners WHERE state = 'publishing' ORDER BY owner_id");
    defer stmt.finalize();
    var owners: std.ArrayList(Owner) = .empty;
    while (try stmt.step()) try owners.append(arena, try readOwner(stmt, arena));
    return owners.items;
}

fn collides(db: sqlite.Db, input: NewOwner) Error!bool {
    const sources = [_][]const u8{ input.canonicalSourceRepo, input.sourceGitDir };
    const checkouts = [_][]const u8{ input.checkoutPath, input.privateGitDir };
    if (std.mem.eql(u8, checkouts[0], checkouts[1])) return true;
    for (checkouts) |checkout| for (sources) |source| {
        if (std.mem.eql(u8, checkout, source)) return true;
    };
    const stmt = try db.prepare("SELECT canonical_source_repo, source_git_dir, checkout_path, private_git_dir FROM private_git_owners");
    defer stmt.finalize();
    while (try stmt.step()) {
        const existing_sources = [_][]const u8{ (try stmt.text(0)).?, (try stmt.text(1)).? };
        const existing_checkouts = [_][]const u8{ (try stmt.text(2)).?, (try stmt.text(3)).? };
        for (checkouts) |checkout| {
            for (existing_sources ++ existing_checkouts) |existing| if (std.mem.eql(u8, checkout, existing)) return true;
        }
        for (sources) |source| for (existing_checkouts) |existing| {
            if (std.mem.eql(u8, source, existing)) return true;
        };
    }
    return false;
}

const CreateContext = struct { arena: std.mem.Allocator, input: NewOwner, now: i64 };
fn createTransaction(ctx: CreateContext, db: sqlite.Db) Error!Owner {
    const original_stmt = try db.prepare("SELECT owner_id FROM private_git_attempts WHERE run_id = ?");
    defer original_stmt.finalize();
    try original_stmt.bindText(1, ctx.input.ownerId);
    if (try original_stmt.step()) {
        const attached = (try original_stmt.text(0)).?;
        if (!std.mem.eql(u8, attached, ctx.input.ownerId)) return error.Conflict;
    }
    if (try collides(db, ctx.input)) return error.Conflict;
    const insert = try db.prepare("INSERT INTO private_git_owners (owner_id, canonical_source_repo, source_git_dir, checkout_path, private_git_dir, object_format, base_oid, published_oid, state, created_at, updated_at, storage_mode) VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'preparing', ?, ?, ?)");
    defer insert.finalize();
    inline for (.{ "ownerId", "canonicalSourceRepo", "sourceGitDir", "checkoutPath", "privateGitDir" }, 0..) |field, i| try insert.bindText(@intCast(i + 1), @field(ctx.input, field));
    try insert.bindText(6, @tagName(ctx.input.objectFormat));
    try insert.bindText(7, ctx.input.baseOid);
    try insert.bindText(8, ctx.input.baseOid);
    try insert.bindInt(9, ctx.now);
    try insert.bindInt(10, ctx.now);
    try insert.bindText(11, @tagName(ctx.input.storageMode));
    _ = try insert.step();
    return try require(db, ctx.arena, ctx.input.ownerId);
}

fn validateNewOwner(input: NewOwner) Error!void {
    try validateId(input.ownerId);
    if (!absolutePath(input.canonicalSourceRepo) or !absolutePath(input.sourceGitDir) or !absolutePath(input.checkoutPath) or !absolutePath(input.privateGitDir)) return error.InvalidInput;
    try validateOid(input.baseOid, input.objectFormat);
}

pub fn createOwner(db: sqlite.Db, arena: std.mem.Allocator, input: NewOwner, now: i64) Error!Owner {
    try validateNewOwner(input);
    const ctx: CreateContext = .{ .arena = arena, .input = input, .now = now };
    return db.transaction(ctx, createTransaction);
}

const AttachContext = struct { owner_id: []const u8, run_id: []const u8, now: i64 };
fn attachTransaction(ctx: AttachContext, db: sqlite.Db) Error!void {
    const original = try db.prepare("SELECT owner_id FROM private_git_owners WHERE owner_id = ?");
    defer original.finalize();
    try original.bindText(1, ctx.run_id);
    if (try original.step() and !std.mem.eql(u8, (try original.text(0)).?, ctx.owner_id)) return error.Conflict;
    const insert = try db.prepare("INSERT INTO private_git_attempts (run_id, owner_id, created_at) VALUES (?, ?, ?) ON CONFLICT(run_id) DO NOTHING");
    defer insert.finalize();
    try insert.bindText(1, ctx.run_id);
    try insert.bindText(2, ctx.owner_id);
    try insert.bindInt(3, ctx.now);
    _ = try insert.step();
    const query = try db.prepare("SELECT owner_id FROM private_git_attempts WHERE run_id = ?");
    defer query.finalize();
    try query.bindText(1, ctx.run_id);
    if (!try query.step() or !std.mem.eql(u8, (try query.text(0)).?, ctx.owner_id)) return error.Conflict;
}

pub fn attachAttempt(db: sqlite.Db, owner_id: []const u8, run_id: []const u8, now: i64) Error!void {
    try validateId(owner_id);
    try validateId(run_id);
    const ctx: AttachContext = .{ .owner_id = owner_id, .run_id = run_id, .now = now };
    return db.transaction(ctx, attachTransaction);
}

pub fn reserveFreshLinuxRunInTx(db: sqlite.Db, arena: std.mem.Allocator, run_id: []const u8, input: NewOwner, now: i64) (Error || error{NotInTransaction})!Owner {
    if (!db.inTransaction()) return error.NotInTransaction;
    if (!std.mem.eql(u8, run_id, input.ownerId) or input.storageMode != .@"linux-srt-v1") return error.InvalidInput;
    try validateNewOwner(input);

    try db.exec("SAVEPOINT fresh_linux_checkout");
    errdefer db.exec("ROLLBACK TO fresh_linux_checkout; RELEASE fresh_linux_checkout") catch |rollback_err|
        std.log.warn("checkout reservation rollback failed: {t}", .{rollback_err});
    const owner = try createTransaction(.{ .arena = arena, .input = input, .now = now }, db);
    try attachTransaction(.{ .owner_id = input.ownerId, .run_id = run_id, .now = now }, db);
    try db.exec("RELEASE fresh_linux_checkout");
    return owner;
}

pub fn forRun(db: sqlite.Db, arena: std.mem.Allocator, run_id: []const u8) Error!?Owner {
    try validateId(run_id);
    const sql = "SELECT " ++ joined_owner_columns ++ " FROM private_git_owners o JOIN private_git_attempts a ON a.owner_id = o.owner_id WHERE a.run_id = ?";
    const stmt = try db.prepare(sql);
    defer stmt.finalize();
    try stmt.bindText(1, run_id);
    if (!try stmt.step()) return null;
    return try readOwner(stmt, arena);
}

pub fn requireObserved(db: sqlite.Db, arena: std.mem.Allocator, observed: Owner) Error!Owner {
    const owner = try require(db, arena, observed.ownerId);
    if (owner.revision != observed.revision or owner.storageMode != observed.storageMode) return error.Conflict;
    return owner;
}

const ReadyContext = struct { arena: std.mem.Allocator, observed: Owner, now: i64 };
fn readyTransaction(ctx: ReadyContext, db: sqlite.Db) Error!Owner {
    const update = try db.prepare("UPDATE private_git_owners SET state = 'ready', revision = revision + 1, updated_at = ? WHERE owner_id = ? AND state = 'preparing' AND revision = ? AND storage_mode = ? RETURNING " ++ owner_columns);
    defer update.finalize();
    try update.bindInt(1, ctx.now);
    try update.bindText(2, ctx.observed.ownerId);
    try update.bindInt(3, ctx.observed.revision);
    try update.bindText(4, @tagName(ctx.observed.storageMode));
    if (try update.step()) return try readOwner(update, ctx.arena);
    const owner = try requireObserved(db, ctx.arena, ctx.observed);
    if (owner.state == .ready) return owner;
    return error.Conflict;
}

pub fn markReady(db: sqlite.Db, arena: std.mem.Allocator, observed: Owner, now: i64) Error!Owner {
    try validateId(observed.ownerId);
    const ctx: ReadyContext = .{ .arena = arena, .observed = observed, .now = now };
    return db.transaction(ctx, readyTransaction);
}

const StagePublicationContext = struct { arena: std.mem.Allocator, observed: Owner, expected_oid: []const u8, new_oid: []const u8, now: i64 };
fn stagePublicationTransaction(ctx: StagePublicationContext, db: sqlite.Db) Error!Owner {
    const owner = try requireObserved(db, ctx.arena, ctx.observed);
    try validateOid(ctx.expected_oid, owner.objectFormat);
    try validateOid(ctx.new_oid, owner.objectFormat);
    if (owner.state == .ready and std.mem.eql(u8, owner.publishedOid, ctx.new_oid)) return owner;
    if (owner.state == .publishing and std.mem.eql(u8, owner.pendingExpectedOid orelse "", ctx.expected_oid) and std.mem.eql(u8, owner.pendingNewOid orelse "", ctx.new_oid)) return owner;
    if (owner.state != .ready or !std.mem.eql(u8, owner.publishedOid, ctx.expected_oid)) return error.Conflict;

    const update = try db.prepare("UPDATE private_git_owners SET state = 'publishing', pending_expected_oid = ?, pending_new_oid = ?, revision = revision + 1, publication_generation = revision + 1, updated_at = ? WHERE owner_id = ?");
    defer update.finalize();
    try update.bindText(1, ctx.expected_oid);
    try update.bindText(2, ctx.new_oid);
    try update.bindInt(3, ctx.now);
    try update.bindText(4, owner.ownerId);
    _ = try update.step();
    return try require(db, ctx.arena, owner.ownerId);
}

pub fn stagePublication(db: sqlite.Db, arena: std.mem.Allocator, observed: Owner, expected_oid: []const u8, new_oid: []const u8, now: i64) Error!Owner {
    try validateId(observed.ownerId);
    const ctx: StagePublicationContext = .{ .arena = arena, .observed = observed, .expected_oid = expected_oid, .new_oid = new_oid, .now = now };
    return db.transaction(ctx, stagePublicationTransaction);
}

const FinishPublicationContext = struct { arena: std.mem.Allocator, observed: Owner, generation: ?i64, now: i64 };
fn finishPublicationTransaction(ctx: FinishPublicationContext, db: sqlite.Db) Error!Owner {
    const generation = ctx.generation orelse return error.InvalidInput;
    if (generation < 1 or generation > 9007199254740991) return error.InvalidInput;
    const update = try db.prepare("UPDATE private_git_owners SET published_oid = pending_new_oid, state = 'ready', pending_expected_oid = NULL, pending_new_oid = NULL, revision = revision + 1, updated_at = ? WHERE owner_id = ? AND state = 'publishing' AND publication_generation = ? AND revision = ? AND storage_mode = ? RETURNING " ++ owner_columns);
    defer update.finalize();
    try update.bindInt(1, ctx.now);
    try update.bindText(2, ctx.observed.ownerId);
    try update.bindInt(3, generation);
    try update.bindInt(4, ctx.observed.revision);
    try update.bindText(5, @tagName(ctx.observed.storageMode));
    if (try update.step()) return try readOwner(update, ctx.arena);
    const owner = try requireObserved(db, ctx.arena, ctx.observed);
    if (owner.state == .ready and owner.publicationGeneration == generation) return owner;
    return error.Conflict;
}

pub fn finishPublication(db: sqlite.Db, arena: std.mem.Allocator, observed: Owner, generation: ?i64, now: i64) Error!Owner {
    try validateId(observed.ownerId);
    if (generation == null or generation.? < 1 or generation.? > 9007199254740991) return error.InvalidInput;
    const ctx: FinishPublicationContext = .{ .arena = arena, .observed = observed, .generation = generation, .now = now };
    return db.transaction(ctx, finishPublicationTransaction);
}

const MarkConflictContext = struct { arena: std.mem.Allocator, observed: Owner, reason: []const u8, now: i64 };
fn markConflictTransaction(ctx: MarkConflictContext, db: sqlite.Db) Error!Owner {
    const update = try db.prepare("UPDATE private_git_owners SET state = 'conflict', conflict_reason = ?, revision = revision + 1, updated_at = ? WHERE owner_id = ? AND revision = ? AND (state != 'conflict' OR conflict_reason != ?) AND storage_mode = ? RETURNING " ++ owner_columns);
    defer update.finalize();
    try update.bindText(1, ctx.reason);
    try update.bindInt(2, ctx.now);
    try update.bindText(3, ctx.observed.ownerId);
    try update.bindInt(4, ctx.observed.revision);
    try update.bindText(5, ctx.reason);
    try update.bindText(6, @tagName(ctx.observed.storageMode));
    if (try update.step()) return try readOwner(update, ctx.arena);
    return try requireObserved(db, ctx.arena, ctx.observed);
}

pub fn markConflict(db: sqlite.Db, arena: std.mem.Allocator, observed: Owner, reason: []const u8, now: i64) Error!Owner {
    try validateId(observed.ownerId);
    if (parity.jsTrim(reason).len == 0) return error.InvalidInput;
    const ctx: MarkConflictContext = .{ .arena = arena, .observed = observed, .reason = reason, .now = now };
    return db.transaction(ctx, markConflictTransaction);
}

const owner_a = "018e1234-5678-7abc-8def-0123456789ab";
const owner_b = "018e1234-5678-7abc-8def-0123456789ac";
const run_a = "018e1234-5678-7abc-8def-0123456789ad";
const run_b = "018e1234-5678-7abc-8def-0123456789ae";
const run_missing = "018e1234-5678-7abc-8def-0123456789af";
const base_oid = "1111111111111111111111111111111111111111";

const TestDb = struct {
    db: sqlite.Db,
    pub fn init() !TestDb {
        const db = try sqlite.Db.open(std.testing.allocator, ":memory:");
        errdefer db.close();
        _ = try migrate.run(db, &migrate.embedded);
        try db.exec("INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES ('018e1234-5678-7abc-8def-0123456789ab', 'test', '/source', 'p', 'queued', 1), ('018e1234-5678-7abc-8def-0123456789ac', 'test', '/source', 'p', 'queued', 1), ('018e1234-5678-7abc-8def-0123456789ad', 'test', '/source', 'p', 'queued', 1), ('018e1234-5678-7abc-8def-0123456789ae', 'test', '/source', 'p', 'queued', 1)");
        return .{ .db = db };
    }
    pub fn owner(self: TestDb, arena: std.mem.Allocator, id: []const u8) !Owner {
        return createOwner(self.db, arena, .{ .ownerId = id, .canonicalSourceRepo = "/repos/source", .sourceGitDir = "/repos/source/.git", .checkoutPath = if (std.mem.eql(u8, id, owner_a)) "/work/owner-a" else "/work/owner-b", .privateGitDir = if (std.mem.eql(u8, id, owner_a)) "/private/owner-a" else "/private/owner-b", .objectFormat = .sha1, .baseOid = base_oid }, 10);
    }
};

test "checkout owners: migrated schema and owner reads preserve run rows" {
    var fixture = try TestDb.init();
    defer fixture.db.close();
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    const owner = try fixture.owner(arena, owner_a);
    try std.testing.expectEqualStrings("refs/heads/harness/" ++ owner_a, owner.publicRef);
    try std.testing.expectEqualStrings("/repos/source", (try find(fixture.db, arena, "/work/owner-a")).?.canonicalSourceRepo);
    try std.testing.expect((try fixture.db.userVersion()) >= 45);
    try std.testing.expectEqual(StorageMode.legacy, owner.storageMode);
    const linux = try createOwner(fixture.db, arena, .{ .ownerId = owner_b, .canonicalSourceRepo = "/repos/source", .sourceGitDir = "/repos/source/.git", .checkoutPath = "/work/owner-b", .privateGitDir = "/private/owner-b", .objectFormat = .sha1, .baseOid = base_oid, .storageMode = .@"linux-srt-v1" }, 10);
    try std.testing.expectEqual(StorageMode.@"linux-srt-v1", linux.storageMode);
    var wrong_mode = linux;
    wrong_mode.storageMode = .legacy;
    try std.testing.expectError(error.Conflict, markReady(fixture.db, arena, wrong_mode, 11));
    try attachAttempt(fixture.db, owner_b, run_b, 11);
    try std.testing.expectEqual(linux.storageMode, (try forRun(fixture.db, arena, run_b)).?.storageMode);
    try std.testing.expectEqual(linux.storageMode, (try markReady(fixture.db, arena, linux, 11)).storageMode);
    const fk = try fixture.db.prepare("PRAGMA foreign_keys");
    defer fk.finalize();
    try std.testing.expect(try fk.step());
    try std.testing.expectEqual(@as(i64, 1), fk.int(0));
    try attachAttempt(fixture.db, owner_a, run_a, 11);
    try fixture.db.exec("DELETE FROM runs WHERE id = '" ++ run_a ++ "'");
    try std.testing.expect((try get(fixture.db, arena, owner_a)) != null);
    try std.testing.expect((try forRun(fixture.db, arena, run_a)) == null);
    try std.testing.expectError(error.Constraint, fixture.db.exec("UPDATE private_git_owners SET revision = 9007199254740992 WHERE owner_id = '" ++ owner_a ++ "'"));
    try std.testing.expectEqual(@as(i64, 0), (try require(fixture.db, arena, owner_a)).revision);
    try std.testing.expectError(error.Constraint, attachAttempt(fixture.db, owner_a, run_missing, 12));
    const missing_attempt = try fixture.db.prepare("SELECT owner_id FROM private_git_attempts WHERE run_id = ?");
    defer missing_attempt.finalize();
    try missing_attempt.bindText(1, run_missing);
    try std.testing.expect(!(try missing_attempt.step()));
}

test "checkout owners: validation and exact protected path collisions" {
    var fixture = try TestDb.init();
    defer fixture.db.close();
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    try std.testing.expectError(error.InvalidInput, get(fixture.db, arena, "BAD"));
    try std.testing.expectError(error.InvalidInput, get(fixture.db, arena, "018E1234-5678-7abc-8def-0123456789ab"));
    try std.testing.expectError(error.InvalidInput, createOwner(fixture.db, arena, .{ .ownerId = owner_a, .canonicalSourceRepo = "relative", .sourceGitDir = "/s/.git", .checkoutPath = "/w", .privateGitDir = "/p", .objectFormat = .sha1, .baseOid = base_oid }, 1));
    try std.testing.expectError(error.InvalidInput, createOwner(fixture.db, arena, .{ .ownerId = owner_a, .canonicalSourceRepo = "/s", .sourceGitDir = "/s/.git", .checkoutPath = "/w", .privateGitDir = "/bad\x00path", .objectFormat = .sha1, .baseOid = base_oid }, 1));
    try std.testing.expectError(error.InvalidInput, createOwner(fixture.db, arena, .{ .ownerId = owner_a, .canonicalSourceRepo = "/s", .sourceGitDir = "/s/.git", .checkoutPath = "/w", .privateGitDir = "/p", .objectFormat = .sha1, .baseOid = "111111111111111111111111111111111111111" }, 1));
    try std.testing.expectError(error.InvalidInput, createOwner(fixture.db, arena, .{ .ownerId = owner_a, .canonicalSourceRepo = "/s", .sourceGitDir = "/s/.git", .checkoutPath = "/w", .privateGitDir = "/p", .objectFormat = .sha1, .baseOid = "111111111111111111111111111111111111111A" }, 1));
    _ = try fixture.owner(arena, owner_a);
    _ = try fixture.owner(arena, owner_b);
    try std.testing.expectError(error.Constraint, createOwner(fixture.db, arena, .{ .ownerId = owner_a, .canonicalSourceRepo = "/new-source", .sourceGitDir = "/new-source/.git", .checkoutPath = "/work/duplicate-id", .privateGitDir = "/private/duplicate-id", .objectFormat = .sha1, .baseOid = base_oid }, 2));
    try std.testing.expectEqualStrings("/work/owner-a", (try require(fixture.db, arena, owner_a)).checkoutPath);
    try std.testing.expectError(error.Conflict, createOwner(fixture.db, arena, .{ .ownerId = run_b, .canonicalSourceRepo = "/other", .sourceGitDir = "/other/.git", .checkoutPath = "/work/owner-b", .privateGitDir = "/repos/source/.git", .objectFormat = .sha1, .baseOid = base_oid }, 1));
    try std.testing.expect((try get(fixture.db, arena, run_b)) == null);
    var sha256_oid: [64]u8 = undefined;
    @memset(&sha256_oid, '2');
    _ = try createOwner(fixture.db, arena, .{ .ownerId = run_b, .canonicalSourceRepo = "/repos/source", .sourceGitDir = "/repos/source/.git", .checkoutPath = "/work/sha256", .privateGitDir = "/private/sha256", .objectFormat = .sha256, .baseOid = &sha256_oid }, 2);
}

test "checkout owners: duplicate ownership and original run reservation conflict both ways" {
    var first = try TestDb.init();
    defer first.db.close();
    var first_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer first_arena.deinit();
    _ = try first.owner(first_arena.allocator(), owner_b);
    try attachAttempt(first.db, owner_b, owner_a, 11);
    try std.testing.expectError(error.Conflict, first.owner(first_arena.allocator(), owner_a));
    try std.testing.expect((try get(first.db, first_arena.allocator(), owner_a)) == null);
    try std.testing.expectEqualStrings(owner_b, (try forRun(first.db, first_arena.allocator(), owner_a)).?.ownerId);

    var second = try TestDb.init();
    defer second.db.close();
    var second_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer second_arena.deinit();
    _ = try second.owner(second_arena.allocator(), owner_a);
    _ = try second.owner(second_arena.allocator(), owner_b);
    try std.testing.expectError(error.Conflict, attachAttempt(second.db, owner_b, owner_a, 11));
    const original_attempt = try second.db.prepare("SELECT owner_id FROM private_git_attempts WHERE run_id = ?");
    defer original_attempt.finalize();
    try original_attempt.bindText(1, owner_a);
    try std.testing.expect(!(try original_attempt.step()));
    try attachAttempt(second.db, owner_a, owner_a, 12);
    try attachAttempt(second.db, owner_a, run_a, 13);
    try std.testing.expectError(error.Conflict, attachAttempt(second.db, owner_b, run_a, 14));
    try std.testing.expectEqualStrings(owner_a, (try forRun(second.db, second_arena.allocator(), run_a)).?.ownerId);
    try attachAttempt(second.db, owner_a, run_b, 15);
    try attachAttempt(second.db, owner_a, run_b, 16);
}

test "checkout owners: fresh Linux reservation commits with its run and rolls back a failed association" {
    const fixture = try TestDb.init();
    const db = fixture.db;
    defer db.close();
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    var input: NewOwner = .{
        .ownerId = run_missing,
        .canonicalSourceRepo = "/repos/source",
        .sourceGitDir = "/repos/source/.git",
        .checkoutPath = "/work/fresh-run",
        .privateGitDir = "/private/fresh-run",
        .objectFormat = .sha1,
        .baseOid = base_oid,
        .storageMode = .@"linux-srt-v1",
    };

    try std.testing.expectError(error.NotInTransaction, reserveFreshLinuxRunInTx(db, arena, run_missing, input, 11));
    try db.begin();
    try std.testing.expectError(error.InvalidInput, reserveFreshLinuxRunInTx(db, arena, run_b, input, 11));
    input.storageMode = .legacy;
    try std.testing.expectError(error.InvalidInput, reserveFreshLinuxRunInTx(db, arena, run_missing, input, 11));
    input.storageMode = .@"linux-srt-v1";
    try std.testing.expectError(error.Constraint, reserveFreshLinuxRunInTx(db, arena, run_missing, input, 11));
    try std.testing.expect((try get(db, arena, run_missing)) == null);
    try std.testing.expect((try forRun(db, arena, run_missing)) == null);
    try db.commit();

    try db.begin();
    try db.exec("INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES ('" ++ run_missing ++ "', 'test', '/source', 'p', 'queued', 12)");
    const reserved = try reserveFreshLinuxRunInTx(db, arena, run_missing, input, 12);
    try db.commit();
    const attached = (try forRun(db, arena, run_missing)).?;
    try std.testing.expectEqualStrings(run_missing, attached.ownerId);
    try std.testing.expectEqualStrings(reserved.checkoutPath, attached.checkoutPath);
    try std.testing.expectEqual(StorageMode.@"linux-srt-v1", attached.storageMode);
    try std.testing.expectEqual(State.preparing, attached.state);
}

test "checkout owners: ready transition increments revision and accepts only current idempotency" {
    var fixture = try TestDb.init();
    defer fixture.db.close();
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    const initial = try fixture.owner(arena, owner_a);
    const ready = try markReady(fixture.db, arena, initial, 20);
    try std.testing.expectEqual(@as(i64, 1), ready.revision);
    const again = try markReady(fixture.db, arena, ready, 21);
    try std.testing.expectEqual(ready.revision, again.revision);
    try std.testing.expectError(error.Conflict, markReady(fixture.db, arena, initial, 22));
    try std.testing.expectError(error.Conflict, requireObserved(fixture.db, arena, initial));
    const current = try require(fixture.db, arena, owner_a);
    try std.testing.expectEqual(State.ready, current.state);
    try std.testing.expectEqual(@as(i64, 1), current.revision);
}

test "checkout owners: publication journal validates OIDs, generations and current retries" {
    var fixture = try TestDb.init();
    defer fixture.db.close();
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    const initial = try fixture.owner(arena, owner_a);
    const ready = try markReady(fixture.db, arena, initial, 20);
    const next = "2222222222222222222222222222222222222222";
    const alternate = "3333333333333333333333333333333333333333";
    try std.testing.expectError(error.InvalidInput, stagePublication(fixture.db, arena, ready, "BAD", next, 21));
    const pending = try stagePublication(fixture.db, arena, ready, base_oid, next, 21);
    try std.testing.expectEqual(pending.revision, pending.publicationGeneration.?);
    try std.testing.expectEqual(pending.revision, (try stagePublication(fixture.db, arena, pending, base_oid, next, 22)).revision);
    try std.testing.expectError(error.Conflict, stagePublication(fixture.db, arena, pending, base_oid, alternate, 22));
    try std.testing.expectError(error.InvalidInput, finishPublication(fixture.db, arena, pending, null, 23));
    try std.testing.expectError(error.InvalidInput, finishPublication(fixture.db, arena, pending, 0, 23));
    try std.testing.expectError(error.InvalidInput, finishPublication(fixture.db, arena, pending, 9007199254740992, 23));
    try std.testing.expectError(error.Conflict, finishPublication(fixture.db, arena, pending, pending.revision + 1, 23));
    const finished = try finishPublication(fixture.db, arena, pending, pending.publicationGeneration, 24);
    try std.testing.expectEqualStrings(next, finished.publishedOid);
    try std.testing.expectEqual(State.ready, finished.state);
    try std.testing.expectEqual(pending.revision + 1, finished.revision);
    try std.testing.expectEqual(pending.publicationGeneration, finished.publicationGeneration);
    try std.testing.expectEqual(finished.revision, (try finishPublication(fixture.db, arena, finished, pending.publicationGeneration, 25)).revision);
    try std.testing.expectEqual(finished.revision, (try stagePublication(fixture.db, arena, finished, base_oid, next, 26)).revision);
    try std.testing.expectError(error.Conflict, finishPublication(fixture.db, arena, pending, pending.publicationGeneration, 27));

    const sha256_id = run_a;
    var sha256_oid: [64]u8 = undefined;
    @memset(&sha256_oid, 'a');
    const sha256 = try createOwner(fixture.db, arena, .{ .ownerId = sha256_id, .canonicalSourceRepo = "/repos/sha256", .sourceGitDir = "/repos/sha256/.git", .checkoutPath = "/work/sha256", .privateGitDir = "/private/sha256", .objectFormat = .sha256, .baseOid = &sha256_oid }, 30);
    const sha256_ready = try markReady(fixture.db, arena, sha256, 31);
    var sha256_next: [64]u8 = undefined;
    @memset(&sha256_next, 'b');
    try std.testing.expectError(error.InvalidInput, stagePublication(fixture.db, arena, sha256_ready, base_oid, &sha256_next, 32));
    const sha256_pending = try stagePublication(fixture.db, arena, sha256_ready, &sha256_oid, &sha256_next, 33);
    try std.testing.expectEqualStrings(&sha256_next, (try finishPublication(fixture.db, arena, sha256_pending, sha256_pending.publicationGeneration, 34)).publishedOid);
}

test "checkout owners: publishing rows are enumerated by owner id with journal fields" {
    var fixture = try TestDb.init();
    defer fixture.db.close();
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    const ready_a = try markReady(fixture.db, arena, try fixture.owner(arena, owner_a), 20);
    const ready_b = try markReady(fixture.db, arena, try fixture.owner(arena, owner_b), 21);
    const next_a = "2222222222222222222222222222222222222222";
    const next_b = "3333333333333333333333333333333333333333";
    _ = try stagePublication(fixture.db, arena, ready_b, base_oid, next_b, 22);
    const pending_a = try stagePublication(fixture.db, arena, ready_a, base_oid, next_a, 23);

    const owners = try listPublishing(fixture.db, arena);
    try std.testing.expectEqual(@as(usize, 2), owners.len);
    try std.testing.expectEqualStrings(owner_a, owners[0].ownerId);
    try std.testing.expectEqualStrings(owner_b, owners[1].ownerId);
    try std.testing.expectEqual(State.publishing, owners[0].state);
    try std.testing.expectEqualStrings(base_oid, owners[0].pendingExpectedOid.?);
    try std.testing.expectEqualStrings(next_a, owners[0].pendingNewOid.?);
    try std.testing.expectEqual(pending_a.publicationGeneration, owners[0].publicationGeneration);
    try std.testing.expectEqualStrings(next_b, owners[1].pendingNewOid.?);
}

test "checkout owners: publication generations reject stale observations across SQLite connections" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/harness.db", .{path_buf[0..path_len]});
    defer std.testing.allocator.free(path);
    var first_db = try sqlite.Db.open(std.testing.allocator, path);
    defer first_db.close();
    _ = try migrate.run(first_db, &migrate.embedded);
    try first_db.exec("INSERT INTO runs (id, agent_id, repo, prompt, state, created_at) VALUES ('" ++ owner_a ++ "', 'test', '/source', 'p', 'queued', 1)");
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    const created = try createOwner(first_db, arena, .{ .ownerId = owner_a, .canonicalSourceRepo = "/repos/source", .sourceGitDir = "/repos/source/.git", .checkoutPath = "/work/owner-a", .privateGitDir = "/private/owner-a", .objectFormat = .sha1, .baseOid = base_oid }, 10);
    const ready = try markReady(first_db, arena, created, 11);
    var second_db = try sqlite.Db.open(std.testing.allocator, path);
    defer second_db.close();
    const next = "2222222222222222222222222222222222222222";
    const first = try stagePublication(second_db, arena, ready, base_oid, next, 12);
    try std.testing.expectError(error.Conflict, markConflict(first_db, arena, ready, "stale source error", 13));
    try std.testing.expectError(error.Conflict, stagePublication(first_db, arena, ready, base_oid, next, 13));
    const published = try finishPublication(second_db, arena, first, first.publicationGeneration, 14);
    const reverted = try stagePublication(second_db, arena, published, next, base_oid, 15);
    const current = try finishPublication(second_db, arena, reverted, reverted.publicationGeneration, 16);
    try std.testing.expectEqualStrings(ready.publishedOid, current.publishedOid);
    try std.testing.expectEqual(ready.revision + 4, current.revision);
    try std.testing.expectError(error.Conflict, stagePublication(first_db, arena, ready, base_oid, next, 17));
    const repeated = try stagePublication(first_db, arena, current, base_oid, next, 18);
    try std.testing.expect(repeated.publicationGeneration.? != first.publicationGeneration.?);
    try std.testing.expectError(error.Conflict, finishPublication(first_db, arena, repeated, first.publicationGeneration, 19));
    const repeated_finished = try finishPublication(first_db, arena, repeated, repeated.publicationGeneration, 20);
    try std.testing.expectError(error.Conflict, finishPublication(first_db, arena, repeated_finished, first.publicationGeneration, 21));
    try std.testing.expectError(error.Conflict, finishPublication(first_db, arena, first, first.publicationGeneration, 19));
}

test "checkout owners: conflicts preserve journal data and finish returns its own snapshot" {
    var fixture = try TestDb.init();
    defer fixture.db.close();
    var test_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer test_arena.deinit();
    const arena = test_arena.allocator();
    const ready = try markReady(fixture.db, arena, try fixture.owner(arena, owner_a), 20);
    const next = "2222222222222222222222222222222222222222";
    const alternate = "3333333333333333333333333333333333333333";
    const pending = try stagePublication(fixture.db, arena, ready, base_oid, next, 21);
    try std.testing.expectError(error.InvalidInput, markConflict(fixture.db, arena, pending, "\u{00a0}\u{feff}", 22));
    const conflict = try markConflict(fixture.db, arena, pending, "  source ref moved  ", 22);
    try std.testing.expectEqualStrings("  source ref moved  ", conflict.conflictReason.?);
    try std.testing.expectEqualStrings(pending.pendingExpectedOid.?, conflict.pendingExpectedOid.?);
    try std.testing.expectEqualStrings(pending.pendingNewOid.?, conflict.pendingNewOid.?);
    try std.testing.expectEqualStrings(pending.checkoutPath, conflict.checkoutPath);
    try std.testing.expectEqualStrings(pending.privateGitDir, conflict.privateGitDir);
    try std.testing.expectEqual(conflict.revision, (try markConflict(fixture.db, arena, conflict, "  source ref moved  ", 23)).revision);
    try std.testing.expectError(error.Conflict, finishPublication(fixture.db, arena, conflict, pending.publicationGeneration, 24));

    const trigger_owner = try markReady(fixture.db, arena, try fixture.owner(arena, owner_b), 24);
    const trigger_pending = try stagePublication(fixture.db, arena, trigger_owner, base_oid, next, 25);
    try fixture.db.exec("CREATE TEMP TRIGGER advance_after_publication AFTER UPDATE ON private_git_owners WHEN OLD.state = 'publishing' AND NEW.state = 'ready' AND NEW.published_oid = '" ++ next ++ "' BEGIN UPDATE private_git_owners SET state = 'publishing', pending_expected_oid = '" ++ next ++ "', pending_new_oid = '" ++ alternate ++ "', publication_generation = revision + 1, revision = revision + 1 WHERE owner_id = NEW.owner_id; UPDATE private_git_owners SET state = 'ready', published_oid = pending_new_oid, pending_expected_oid = NULL, pending_new_oid = NULL, revision = revision + 1 WHERE owner_id = NEW.owner_id; END");
    const snapshot = try finishPublication(fixture.db, arena, trigger_pending, trigger_pending.publicationGeneration, 26);
    try std.testing.expectEqualStrings(next, snapshot.publishedOid);
    try std.testing.expectEqual(trigger_pending.revision + 1, snapshot.revision);
    try std.testing.expectEqualStrings(alternate, (try require(fixture.db, arena, owner_b)).publishedOid);

    try fixture.db.exec("DROP TRIGGER advance_after_publication");
    try fixture.db.exec("UPDATE private_git_owners SET revision = 9007199254740991 WHERE owner_id = '" ++ owner_b ++ "'");
    const before = try require(fixture.db, arena, owner_b);
    try std.testing.expectError(error.Constraint, stagePublication(fixture.db, arena, before, alternate, next, 27));
    const after = try require(fixture.db, arena, owner_b);
    try std.testing.expectEqual(before.revision, after.revision);
    try std.testing.expectEqual(before.state, after.state);
    try std.testing.expectEqualStrings(before.publishedOid, after.publishedOid);
}
