const std = @import("std");
const app_mod = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const policy = @import("../http/policy.zig");
const ids = @import("../ids.zig");
const laya = @import("../laya/client.zig");
const classifier = @import("../laya/note.zig");
const redact = @import("../logs/redact.zig").redactSecrets;
const sqlite = @import("../db/sqlite.zig");
const access = @import("create_access.zig");
const agent_access = @import("create_agent_access.zig");
const tokens = @import("../mcp/tokens.zig");
const format = @import("create_format.zig");
const index = @import("index_write.zig");
const intent = @import("create_intent.zig");
const lesson_decide = @import("lesson_decide.zig");
const repo = @import("repo.zig");
const vault = @import("vault_write.zig");
const replacement = @import("vault_replace.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const eq = std.mem.eql;

pub const Request = struct {
    arena: Allocator,
    source: union(enum) {
        human: struct { org_slug: []const u8, actor: policy.Actor, input: access.Input },
        agent: struct {
            identity: tokens.Identity,
            path: []const u8,
            body: []const u8,
            note_type: ?repo.NoteType = null,
            expected_project_id: ?[]const u8 = null,
        },
    },

    const Content = struct {
        body: []const u8,
        note_type: ?repo.NoteType,
        tags: []const []const u8 = &.{},
    };

    fn content(request: Request) Content {
        return switch (request.source) {
            .human => |s| .{ .body = s.input.body, .note_type = s.input.note_type, .tags = s.input.tags },
            .agent => |s| .{ .body = s.body, .note_type = s.note_type },
        };
    }

    fn resolve(db: sqlite.Db, request: Request) !access.Target {
        return switch (request.source) {
            .human => |s| access.resolve(db, request.arena, s.org_slug, s.actor, s.input),
            .agent => |s| blk: {
                const target = try agent_access.resolve(db, request.arena, s.identity, s.path);
                if (s.expected_project_id) |expected| {
                    if (!eq(u8, target.project_id orelse return error.RevokedNoteWrite, expected))
                        return error.RevokedNoteWrite;
                }
                break :blk target;
            },
        };
    }
};

pub const Write = struct {
    summary: repo.Summary,
    body: []const u8,
    redacted: bool,
};

const Prepare = struct {
    request: Request,
    note: index.NewNote,
    target: access.Target,
    staged_id: vault.StagedId,

    fn run(db: sqlite.Db, pending: Prepare) !intent.Intent {
        try reauthorize(db, pending.request, pending.target);
        return intent.prepare(db, pending.request.arena, pending.note, pending.staged_id);
    }
};

fn reauthorize(db: sqlite.Db, request: Request, target: access.Target) !void {
    const live = Request.resolve(db, request) catch |err| switch (err) {
        error.NotFound, error.ForbiddenRole, error.Forbidden => return error.RevokedNoteWrite,
        else => return err,
    };
    if (!eq(u8, live.disk, target.disk) or
        !eq(u8, live.writer_org_id, target.writer_org_id) or
        !eq(u8, live.writer_member_id, target.writer_member_id) or
        !eq(u8, live.writer_handle, target.writer_handle)) return error.RevokedNoteWrite;
}

const NoteAuthorization = struct {
    request: Request,
    target: access.Target,

    fn verify(authorization: NoteAuthorization, db: sqlite.Db) !void {
        try reauthorize(db, authorization.request, authorization.target);
    }
};

const Claim = struct {
    arena: Allocator,
    pending: intent.Intent,

    fn finalize(db: sqlite.Db, claim: Claim) !repo.Summary {
        _ = try intent.finalize(db, claim.arena, claim.pending);
        return (try repo.get(db, claim.arena, claim.pending.note.id)) orelse error.CorruptRow;
    }

    fn discard(db: sqlite.Db, claim: Claim) !void {
        try intent.discard(db, claim.arena, claim.pending);
    }
};

const Published = struct {
    io: Io,
    home: Io.Dir,
    claim: Claim,
    recovering: bool = false,

    fn finalize(db: sqlite.Db, published: Published) !repo.Summary {
        const pending = published.claim.pending;
        const note = pending.note;
        if (published.recovering and pending.replica != null) {
            const parent = try vault.openParent(published.io, published.home, note.disk, false);
            defer parent.dir.close(published.io);
            try vault.syncDirectory(published.io, parent.dir);
        }
        const expected = replacement.Version.fromBytes(pending.bytes());
        replacement.checkCurrent(published.io, published.home, note.disk, expected) catch |err| switch (err) {
            error.ReplacementConflict, error.UnsafePath, error.FileNotFound => return error.PublishedNoteChanged,
            else => return err,
        };
        return Claim.finalize(db, published.claim);
    }
};

fn abandon(app: *app_mod.App, home: Io.Dir, claim: Claim) void {
    const pending = claim.pending;
    const cleared = vault.discardStaged(app.io, claim.arena, home, pending.note.disk, pending.staged_id, pending.expected_size, pending.note.hash) catch |err| blk: {
        std.log.warn("memory staging cleanup deferred: {t}", .{err});
        break :blk false;
    };
    if (!cleared) std.log.warn("memory create preserved an unverified staging file", .{});
    codes.run(app, claim, Claim.discard) catch |err| {
        std.log.warn("memory create reservation cleanup deferred: {t}", .{err});
    };
}

pub fn create(app: *app_mod.App, home: []const u8, request: Request, client: ?*laya.Client) !Write {
    const first = try codes.run(app, request, Request.resolve);
    const content = request.content();
    const note_type: repo.NoteType = content.note_type orelse blk: {
        const clean = try redact(request.arena, content.body);
        const classified = try classifier.classifyType(client, clean);
        break :blk std.meta.stringToEnum(repo.NoteType, @tagName(classified)).?;
    };
    const target = codes.run(app, request, Request.resolve) catch |err| switch (err) {
        error.NotFound, error.ForbiddenRole, error.Forbidden => return error.RevokedNoteWrite,
        else => return err,
    };
    if (!eq(u8, first.disk, target.disk) or !eq(u8, first.writer_member_id, target.writer_member_id))
        return error.RevokedNoteWrite;

    const arena = request.arena;
    const io = app.io;
    const now = ids.nowMs(io);
    const id = ids.uuidV7(io);
    const audit_id = ids.uuidV7(io);
    const note = try format.format(arena, .{
        .id = &id,
        .disk = target.disk,
        .source_agent = target.writer_handle,
        .now = try repo.isoDate(arena, now),
        .body = content.body,
        .tags = content.tags,
        .note_type = std.meta.stringToEnum(format.NoteType, @tagName(note_type)).?,
    });
    const home_dir = try Io.Dir.cwd().openDir(io, home, .{ .iterate = true });
    defer home_dir.close(io);
    const staged_id = try vault.newStagedId(io);
    const pending = try codes.run(app, Prepare{
        .request = request,
        .target = target,
        .staged_id = staged_id,
        .note = .{
            .id = &id,
            .disk = target.disk,
            .scope = target.scope,
            .org_id = target.org_id,
            .project_id = target.project_id,
            .member_id = target.member_id,
            .note_type = note_type,
            .title = note.title,
            .tags = note.tags,
            .source_agent = note.source_agent,
            .confidence = 0.5,
            .created = now,
            .updated = now,
            .hash = &note.hash,
            .slug = note.slug,
            .title_key = note.title_key,
            .body = note.indexed_body,
            .links = note.link_keys,
            .audit = .{
                .id = &audit_id,
                .org_id = target.writer_org_id,
                .actor = note.source_agent,
                .member_id = if (request.source == .agent) target.writer_member_id else null,
                .run_id = if (request.source == .agent) request.source.agent.identity.run_id else null,
                .after_text = note.bytes,
                .at = now,
            },
        },
    }, Prepare.run);

    return .{
        .summary = try publishPrepared(app, arena, home_dir, pending, NoteAuthorization{
            .request = request,
            .target = target,
        }),
        .body = note.body,
        .redacted = note.redacted,
    };
}

pub fn publishReplica(app: *app_mod.App, arena: Allocator, home_dir: Io.Dir, note: index.NewNote, replica: intent.Replica) !repo.Summary {
    const PrepareReplica = struct {
        arena: Allocator,
        note: index.NewNote,
        replica: intent.Replica,
        staged_id: intent.StagedId,

        fn run(db: sqlite.Db, args: @This()) !intent.Intent {
            return intent.prepareReplica(db, args.arena, args.note, args.staged_id, args.replica);
        }
    };
    const Authorization = struct {
        arena: Allocator,
        pending: intent.Intent,

        fn verify(self: @This(), db: sqlite.Db) !void {
            try intent.verifyReplica(db, self.arena, self.pending);
        }
    };
    const pending = try codes.run(app, PrepareReplica{
        .arena = arena,
        .note = note,
        .replica = replica,
        .staged_id = try vault.newStagedId(app.io),
    }, PrepareReplica.run);
    return publishPrepared(app, arena, home_dir, pending, Authorization{ .arena = arena, .pending = pending });
}

pub fn publishPrepared(
    app: *app_mod.App,
    arena: Allocator,
    home_dir: Io.Dir,
    pending: intent.Intent,
    authorization: anytype,
) !repo.Summary {
    const io = app.io;
    const claim: Claim = .{ .arena = arena, .pending = pending };
    var staged = vault.stageFor(io, home_dir, pending.note.disk, pending.bytes(), pending.staged_id) catch |err| {
        abandon(app, home_dir, claim);
        return err;
    };
    defer staged.deinit(io) catch |err| {
        std.log.warn("memory staging cleanup failed: {t}", .{err});
    };
    const Publication = struct {
        io: Io,
        verify: @TypeOf(authorization),
        staged: *vault.Staged,
        attempted: *bool,

        fn run(db: sqlite.Db, publication: @This()) anyerror!void {
            try publication.verify.verify(db);
            publication.attempted.* = true;
            try publication.staged.publishName(publication.io);
        }
    };
    var attempted = false;
    codes.run(app, Publication{
        .io = io,
        .verify = authorization,
        .staged = &staged,
        .attempted = &attempted,
    }, Publication.run) catch |err| {
        if (!attempted or err == error.PathAlreadyExists or err == error.StagingFileChanged)
            abandon(app, home_dir, claim);
        return err;
    };
    try staged.syncPublication(io);
    return codes.run(app, Published{ .io = io, .home = home_dir, .claim = claim }, Published.finalize);
}

const RecoveryAuthorization = struct {
    arena: Allocator,
    pending: intent.Intent,

    fn verify(authorization: RecoveryAuthorization, db: sqlite.Db) !void {
        const pending = authorization.pending;
        const stored = try intent.read(db, authorization.arena, pending.note.disk) orelse return error.IntentConflict;
        if (!eq(u8, &stored.staged_id, &pending.staged_id) or
            !eq(u8, &stored.payload_hash, &pending.payload_hash)) return error.IntentConflict;
        const promotion = stored.promotion orelse return error.InvalidIntent;
        const lesson = (try lesson_decide.get(db, authorization.arena, promotion.org_id, promotion.lesson_id)) orelse
            return error.NotFound;
        const plan = try lesson_decide.plan(db, authorization.arena, lesson, pending.note.confidence orelse 0.5, promotion.body);
        if (plan.scope != pending.note.scope or !same(plan.org_id, pending.note.org_id) or
            !same(plan.project_id, pending.note.project_id) or !same(plan.member_id, pending.note.member_id))
            return error.InvalidNotePath;
    }
};

fn same(left: ?[]const u8, right: ?[]const u8) bool {
    return if (left) |a| if (right) |b| eq(u8, a, b) else false else right == null;
}

fn recoverAbsent(app: *app_mod.App, home: Io.Dir, claim: Claim) !void {
    const pending = claim.pending;
    if (pending.promotion == null) {
        abandon(app, home, claim);
        return;
    }
    const cleared = try vault.discardStaged(app.io, claim.arena, home, pending.note.disk, pending.staged_id, pending.expected_size, pending.note.hash);
    if (!cleared) {
        abandon(app, home, claim);
        return;
    }
    _ = try publishPrepared(app, claim.arena, home, pending, RecoveryAuthorization{
        .arena = claim.arena,
        .pending = pending,
    });
}

pub fn resumeReplica(db: sqlite.Db, arena: Allocator, io: Io, home: []const u8, id: []const u8, project_id: []const u8, origin: []const u8) !bool {
    const pending = try intent.readByNoteId(db, arena, id) orelse return false;
    const replica = pending.replica orelse return false;
    if (!same(pending.note.project_id, project_id) or !eq(u8, replica.origin, origin)) return false;
    const home_dir = try Io.Dir.cwd().openDir(io, home, .{ .iterate = true });
    defer home_dir.close(io);
    switch (try vault.inspectPublished(io, arena, home_dir, pending.note.disk, pending.expected_size, pending.note.hash)) {
        .absent => {
            try intent.verifyReplica(db, arena, pending);
            if (!try vault.discardStaged(io, arena, home_dir, pending.note.disk, pending.staged_id, pending.expected_size, pending.note.hash))
                return error.PublishedNoteChanged;
            try intent.discard(db, arena, pending);
            return false;
        },
        .conflict => return error.PublishedNoteChanged,
        .matches => {},
    }
    _ = try Published.finalize(db, .{
        .io = io,
        .home = home_dir,
        .claim = .{ .arena = arena, .pending = pending },
        .recovering = true,
    });
    return true;
}

pub fn recover(app: *app_mod.App, home: []const u8, arena: Allocator) !void {
    const pendings = try codes.run(app, arena, intent.list);
    if (pendings.len == 0) return;
    const home_dir = try Io.Dir.cwd().openDir(app.io, home, .{ .iterate = true });
    defer home_dir.close(app.io);
    for (pendings) |pending| {
        const claim: Claim = .{ .arena = arena, .pending = pending };
        const state = vault.inspectPublished(app.io, arena, home_dir, pending.note.disk, pending.expected_size, pending.note.hash) catch |err| {
            std.log.warn("memory create recovery deferred: {t}", .{err});
            continue;
        };
        switch (state) {
            .absent => recoverAbsent(app, home_dir, claim) catch |err| {
                std.log.warn("memory create stage recovery deferred: {t}", .{err});
            },
            .matches => _ = codes.run(app, Published{ .io = app.io, .home = home_dir, .claim = claim, .recovering = true }, Published.finalize) catch |err| {
                std.log.warn("memory create index recovery deferred: {t}", .{err});
                continue;
            },
            .conflict => std.log.warn("memory create recovery preserved a conflicting file", .{}),
        }
    }
}
