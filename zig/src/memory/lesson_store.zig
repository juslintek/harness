const std = @import("std");
const app_mod = @import("../app.zig");
const codes = @import("../auth/codes.zig");
const ids = @import("../ids.zig");
const sqlite = @import("../db/sqlite.zig");
const decision = @import("lesson_decide.zig");
const format = @import("create_format.zig");
const intent = @import("create_intent.zig");
const lessons = @import("lessons.zig");
const repo = @import("repo.zig");
const store = @import("create_store.zig");
const vault = @import("vault_write.zig");

const Io = std.Io;
const eq = std.mem.eql;

const Rejection = struct {
    request: decision.Request,
    now: i64,

    fn run(db: sqlite.Db, args: Rejection) anyerror!lessons.View {
        return decision.reject(db, args.request, args.now);
    }
};

const Accepted = struct {
    request: decision.Request,
    io: Io,
    attempt: usize,

    fn prepare(db: sqlite.Db, args: Accepted) anyerror!intent.Intent {
        const snapshot = try decision.load(db, args.request);
        const plan = snapshot.promotion orelse return error.InvalidDecision;
        const arena = args.request.arena;
        const disk = try plan.file(arena, args.attempt);
        const now = ids.nowMs(args.io);
        const id = try arena.dupe(u8, &ids.uuidV7(args.io));
        const audit_id = try arena.dupe(u8, &ids.uuidV7(args.io));
        const document = try format.format(arena, .{
            .disk = disk,
            .id = id,
            .source_agent = plan.source_agent,
            .now = try repo.isoDate(arena, now),
            .body = snapshot.body,
            .tags = plan.tags,
            .note_type = .lesson,
            .confidence = plan.confidence,
        });
        const hash = try arena.dupe(u8, &document.hash);
        return intent.preparePromotion(db, arena, .{
            .id = id,
            .disk = disk,
            .scope = plan.scope,
            .org_id = plan.org_id,
            .project_id = plan.project_id,
            .member_id = plan.member_id,
            .note_type = .lesson,
            .title = document.title,
            .tags = document.tags,
            .source_agent = document.source_agent,
            .confidence = plan.confidence,
            .created = now,
            .updated = now,
            .hash = hash,
            .slug = document.slug,
            .title_key = document.title_key,
            .body = document.indexed_body,
            .links = document.link_keys,
            .audit = .{
                .id = audit_id,
                .org_id = snapshot.lesson.orgId,
                .actor = document.source_agent,
                .member_id = plan.author_id,
                .run_id = if (args.request.source == .agent) args.request.source.agent.run_id else null,
                .after_text = document.bytes,
                .at = now,
            },
        }, try vault.newStagedId(args.io), .{
            .lesson_id = snapshot.lesson.id,
            .org_id = snapshot.lesson.orgId,
            .reviewer_id = snapshot.reviewer_id,
            .original_body = snapshot.lesson.body,
            .body = document.body,
            .reason = snapshot.reason,
            .decided_at = now,
        });
    }
};

const Publication = struct {
    request: decision.Request,
    pending: intent.Intent,
    attempt: usize,

    pub fn verify(publication: Publication, db: sqlite.Db) !void {
        const authorized = try decision.authorize(db, publication.request);
        const promotion = publication.pending.promotion orelse return error.InvalidDecision;
        const lesson = authorized.lesson;
        if (!eq(u8, authorized.reviewer_id, promotion.reviewer_id) or !eq(u8, lesson.status, "accepted") or
            lesson.noteId != null or !eq(u8, lesson.body, promotion.body) or lesson.decidedAt != promotion.decided_at)
            return error.AlreadyDecided;
        const planned = try decision.plan(db, publication.request.arena, lesson, authorized.confidence, promotion.body);
        const disk = try planned.file(publication.request.arena, publication.attempt);
        if (!eq(u8, disk, publication.pending.note.disk)) return error.InvalidNotePath;
    }
};

const Lookup = struct {
    request: decision.Request,
    org_id: []const u8,

    fn run(db: sqlite.Db, args: Lookup) anyerror!lessons.View {
        return (try decision.get(db, args.request.arena, args.org_id, args.request.lesson_id)) orelse error.CorruptRow;
    }
};

pub fn decide(app: *app_mod.App, home: []const u8, request: decision.Request) !lessons.View {
    if (request.input.decision == .reject)
        return codes.run(app, Rejection{ .request = request, .now = ids.nowMs(app.io) }, Rejection.run);

    const fd = try Io.Dir.cwd().openDir(app.io, home, .{ .iterate = true });
    defer fd.close(app.io);
    for (1..decision.max_attempts + 1) |attempt| {
        const pending = codes.run(app, Accepted{
            .request = request,
            .io = app.io,
            .attempt = attempt,
        }, Accepted.prepare) catch |err| switch (err) {
            error.IntentConflict => continue,
            else => return err,
        };
        _ = store.publishPrepared(app, request.arena, fd, pending, Publication{
            .request = request,
            .pending = pending,
            .attempt = attempt,
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return codes.run(app, Lookup{
            .request = request,
            .org_id = pending.promotion.?.org_id,
        }, Lookup.run);
    }
    return error.LessonNameConflict;
}
