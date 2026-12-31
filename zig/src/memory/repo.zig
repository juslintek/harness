const std = @import("std");
const codes = @import("../auth/codes.zig");
const parity = @import("../parity.zig");
const sqlite = @import("../db/sqlite.zig");
const word_boundaries = @import("word-boundaries.zig").word_boundaries;

const Allocator = std.mem.Allocator;
pub const Scope = enum { global, org, project, agent };
pub const NoteType = enum { lesson, fact, decision, howto, reference };

pub const Query = struct {
    text: ?[]const u8 = null,
    scope: ?Scope = null,
    note_type: ?NoteType = null,
    tag: ?[]const u8 = null,
    source: ?[]const u8 = null,
    project: ?[]const u8 = null,
    limit: i64 = 20,
};

pub const AgentReach = struct {
    member_id: []const u8,
    project_ids_json: []const u8,
};

pub const Summary = struct {
    id: []const u8,
    path: []const u8,
    scope: []const u8,
    orgId: ?[]const u8,
    projectId: ?[]const u8,
    memberId: ?[]const u8,
    type: []const u8,
    title: []const u8,
    tags: []const []const u8,
    sourceAgent: []const u8,
    confidence: f64,
    created: []const u8,
    updated: []const u8,
    hash: []const u8,

    pub fn writeFields(summary: Summary, jw: anytype) !void {
        inline for (@typeInfo(Summary).@"struct".field_names) |name| {
            try jw.objectField(name);
            try jw.write(@field(summary, name));
        }
    }
};

pub const Hit = struct {
    summary: Summary,
    snippet: ?[]const u8,
    indexed_body: ?[]const u8 = null,

    pub fn jsonStringify(hit: Hit, jw: anytype) !void {
        try jw.beginObject();
        try hit.summary.writeFields(jw);
        if (hit.snippet) |snippet| {
            try jw.objectField("snippet");
            try jw.write(snippet);
        }
        try jw.endObject();
    }
};

pub fn isoDate(arena: Allocator, ms: i64) ![]const u8 {
    if (ms < -8_640_000_000_000_000 or ms > 8_640_000_000_000_000) return error.CorruptRow;
    const epoch = std.time.epoch;
    const cycle: i64 = 146_097 * @as(i64, epoch.secs_per_day);
    const seconds = @divFloor(ms, 1000);
    const date: epoch.EpochSeconds = .{ .secs = @intCast(@mod(seconds, cycle)) };
    const year_day = date.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = date.getDaySeconds();
    const year = @divFloor(seconds, cycle) * 400 + year_day.year;
    const yy = if (year >= 0 and year <= 9999)
        try std.fmt.allocPrint(arena, "{d:0>4}", .{@as(u16, @intCast(year))})
    else
        try std.fmt.allocPrint(arena, "{c}{d:0>6}", .{ if (year < 0) @as(u8, '-') else @as(u8, '+'), @abs(year) });
    return std.fmt.allocPrint(arena, "{s}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        yy,                                 @backingInt(month_day.month), @as(u6, month_day.day_index) + 1,
        day.getHoursIntoDay(),              day.getMinutesIntoHour(),     day.getSecondsIntoMinute(),
        @as(u10, @intCast(@mod(ms, 1000))),
    });
}

fn str(stmt: sqlite.Stmt, arena: Allocator, col: c_int) ![]const u8 {
    return try stmt.textAlloc(arena, col) orelse error.CorruptRow;
}

fn readSummary(stmt: sqlite.Stmt, arena: Allocator) !Summary {
    const tags = try str(stmt, arena, 8);
    return .{
        .id = try str(stmt, arena, 0),
        .path = try str(stmt, arena, 1),
        .scope = try str(stmt, arena, 2),
        .orgId = try stmt.textAlloc(arena, 3),
        .projectId = try stmt.textAlloc(arena, 4),
        .memberId = try stmt.textAlloc(arena, 5),
        .type = try str(stmt, arena, 6),
        .title = try str(stmt, arena, 7),
        .tags = try std.json.parseFromSliceLeaky([]const []const u8, arena, tags, .{}),
        .sourceAgent = try stmt.textAlloc(arena, 9) orelse "outside",
        .confidence = if (stmt.isNull(10)) 1 else stmt.real(10),
        .created = try isoDate(arena, stmt.int(11)),
        .updated = try isoDate(arena, stmt.int(12)),
        .hash = try str(stmt, arena, 13),
    };
}

fn isWord(codepoint: u21) bool {
    var low: usize = 0;
    var high: usize = word_boundaries.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (codepoint < word_boundaries[mid]) high = mid else low = mid + 1;
    }
    return low % 2 == 1;
}

fn appendWord(arena: Allocator, match: *std.ArrayList(u8), word: []const u8) !void {
    if (match.items.len > 0) try match.append(arena, ' ');
    try match.append(arena, '"');
    try match.appendSlice(arena, word);
    try match.append(arena, '"');
}

fn ftsQuery(arena: Allocator, text: []const u8) ![]const u8 {
    var chars = (std.unicode.Utf8View.init(text) catch return error.InvalidQuery).iterator();
    var match: std.ArrayList(u8) = .empty;
    var start: ?usize = null;
    while (true) {
        const index = chars.i;
        const cp = chars.nextCodepoint() orelse break;
        if (isWord(cp)) {
            start = start orelse index;
        } else if (start) |word| {
            try appendWord(arena, &match, text[word..index]);
            start = null;
        }
    }
    if (start) |word| try appendWord(arena, &match, text[word..]);
    return match.items;
}

const columns = "n.id, n.disk, n.scope, n.org_id, n.project_id, n.member_id, n.type, n.title, n.tags, n.source_agent, n.confidence, n.created, n.updated, n.hash";

pub const visible =
    \\ WHERE (n.scope = 'global' OR (n.org_id = ?1 AND (n.scope IN ('org', 'agent')
    \\    OR (n.scope = 'project' AND EXISTS (SELECT 1 FROM projects p WHERE p.org_id = ?1 AND p.id = n.project_id))))
    \\ OR (n.scope = 'project' AND n.member_id IS NULL AND EXISTS (
    \\   SELECT 1 FROM projects p
    \\   JOIN peers peer ON peer.id = p.home_instance AND peer.revoked_at IS NULL
    \\   JOIN grants g ON g.project_id = p.id AND g.origin_instance = peer.id
    \\   JOIN orgs recipient ON recipient.id = g.org_id AND recipient.origin_instance = peer.id
    \\   JOIN instance i ON i.id = recipient.home_instance
    \\   WHERE p.id = n.project_id AND p.org_id = n.org_id AND p.origin_instance = peer.id
    \\     AND n.origin_instance = peer.id AND recipient.id = ?1
    \\     AND g.permission IN ('read','write')
    \\     AND instr(n.disk, 'orgs/' || p.org_id || '/projects/' || p.id || '/') = 1
    \\     AND NOT EXISTS (SELECT 1 FROM fed_copy_tombstones t WHERE t.peer_id = peer.id
    \\       AND t.project_id = p.id AND t.table_name = 'notes' AND t.row_id = n.id
    \\       AND t.hlc >= COALESCE(n.hlc, '')))))
;

fn agentVisible(comptime member: []const u8, comptime projects: []const u8) []const u8 {
    return
    \\ WHERE ((n.scope = 'global' AND substr(n.disk, 1, 7) = 'global/')
    \\ OR (n.org_id = ?1 AND (
    \\     (n.scope = 'org' AND instr(n.disk, 'orgs/' || ?1 || '/org/') = 1)
    \\  OR (n.scope = 'agent' AND n.member_id =
    ++ member ++ " AND instr(n.disk, 'orgs/' || ?1 || '/agents/' || " ++ member ++ " || '/') = 1)" ++
        " OR (n.scope = 'project' AND n.project_id IN (SELECT value FROM json_each(" ++ projects ++
        ")) AND instr(n.disk, 'orgs/' || ?1 || '/projects/' || n.project_id || '/') = 1))))";
}

const filters =
    \\ AND (?2 IS NULL OR n.scope = ?2)
    \\ AND (?3 IS NULL OR n.type = ?3)
    \\ AND (?4 IS NULL OR EXISTS (SELECT 1 FROM json_each(n.tags) WHERE value = ?4))
    \\ AND (?5 IS NULL OR COALESCE(n.source_agent, 'outside') = ?5)
    \\ AND (?6 IS NULL OR n.project_id = ?6)
;

pub fn list(db: sqlite.Db, arena: Allocator, org_id: []const u8, query: Query) ![]Hit {
    return listVisible(db, arena, org_id, query, {}, null);
}

pub fn listForAgent(db: sqlite.Db, arena: Allocator, org_id: []const u8, query: Query, reach: AgentReach, path_prefix: ?[]const u8) ![]Hit {
    return listVisible(db, arena, org_id, query, reach, path_prefix);
}

fn listVisible(db: sqlite.Db, arena: Allocator, org_id: []const u8, query: Query, reach: anytype, path_prefix: ?[]const u8) ![]Hit {
    const for_agent = @TypeOf(reach) == AgentReach;
    const where = comptime if (for_agent)
        agentVisible("?8", "?9") ++ " AND (?10 IS NULL OR instr(n.disk, ?10) = 1)"
    else
        visible;
    const recent = "SELECT " ++ columns ++ ", NULL, NULL FROM notes n" ++ where ++ filters ++ " ORDER BY n.updated DESC LIMIT ?7";
    const body_column = if (for_agent) "notes_fts.body" else "NULL";
    const by_search = "SELECT " ++ columns ++ ", snippet(notes_fts, 1, '[', ']', '…', 12), " ++ body_column ++
        " FROM notes_fts JOIN notes n ON n.seq = notes_fts.rowid" ++ where ++ filters ++
        (if (for_agent) " AND notes_fts MATCH ?11" else " AND notes_fts MATCH ?8") ++ " ORDER BY bm25(notes_fts), n.updated DESC LIMIT ?7";
    const text = parity.jsTrim(query.text orelse "");
    const params = [_]codes.Param{
        .{ .text = org_id },
        .opt(if (query.scope) |value| @tagName(value) else null),
        .opt(if (query.note_type) |value| @tagName(value) else null),
        .opt(query.tag),
        .opt(query.source),
        .opt(query.project),
        .{ .int = query.limit },
    } ++ (if (for_agent) [_]codes.Param{
        .{ .text = reach.member_id },
        .{ .text = reach.project_ids_json },
        .opt(path_prefix),
    } else [_]codes.Param{});
    const stmt = if (text.len == 0) try codes.prepared(db, recent, &params) else search: {
        const match = try ftsQuery(arena, text);
        if (match.len == 0) return &.{};
        break :search try codes.prepared(db, by_search, &(params ++ [_]codes.Param{.{ .text = match }}));
    };
    defer stmt.finalize();
    var notes: std.ArrayList(Hit) = .empty;
    while (try stmt.step()) {
        try notes.append(arena, .{
            .summary = try readSummary(stmt, arena),
            .snippet = try stmt.textAlloc(arena, 14),
            .indexed_body = if (for_agent) try stmt.textAlloc(arena, 15) else null,
        });
    }
    return notes.items;
}

const facet_counts = "WITH visible_notes AS (SELECT n.scope, n.type, n.tags, COALESCE(n.source_agent, 'outside') AS source FROM notes n" ++ visible ++
    \\) SELECT json_object(
    \\ 'scopes', json((SELECT json_group_object(scope, total) FROM (SELECT scope, count(*) AS total FROM visible_notes GROUP BY scope))),
    \\ 'types', json((SELECT json_group_object(type, total) FROM (SELECT type, count(*) AS total FROM visible_notes GROUP BY type))),
    \\ 'tags', json((SELECT json_group_object(tag, total) FROM (SELECT j.value AS tag, count(*) AS total FROM visible_notes n, json_each(n.tags) j WHERE j.value IS NOT NULL GROUP BY tag))),
    \\ 'sources', json((SELECT json_group_object(source, total) FROM (SELECT source, count(*) AS total FROM visible_notes GROUP BY source)))
    \\)
;

pub fn facets(db: sqlite.Db, arena: Allocator, org_id: []const u8) ![]const u8 {
    const stmt = try codes.prepared(db, facet_counts, &.{.{ .text = org_id }});
    defer stmt.finalize();
    if (!try stmt.step()) return error.CorruptRow;
    return str(stmt, arena, 0);
}

pub fn get(db: sqlite.Db, arena: Allocator, id: []const u8) !?Summary {
    const stmt = try codes.prepared(db, "SELECT " ++ columns ++ " FROM notes n WHERE n.id = ?1", &.{.{ .text = id }});
    defer stmt.finalize();
    return if (try stmt.step()) try readSummary(stmt, arena) else null;
}

pub fn getByDiskForAgent(db: sqlite.Db, arena: Allocator, org_id: []const u8, disk: []const u8, reach: AgentReach) !?Summary {
    const stmt = try codes.prepared(db, comptime "SELECT " ++ columns ++ " FROM notes n" ++ agentVisible("?3", "?4") ++ " AND n.disk = ?2", &.{
        .{ .text = org_id }, .{ .text = disk }, .{ .text = reach.member_id }, .{ .text = reach.project_ids_json },
    });
    defer stmt.finalize();
    return if (try stmt.step()) try readSummary(stmt, arena) else null;
}

pub const ReadVia = enum { view, search };

pub fn logRead(db: sqlite.Db, note_id: []const u8, run_id: []const u8, member_id: []const u8, via: ReadVia, now: i64) !void {
    try codes.execute(db, "INSERT INTO note_reads (note_id, run_id, member_id, via, at) VALUES (?, ?, ?, ?, ?)", &.{
        .{ .text = note_id }, .{ .text = run_id }, .{ .text = member_id }, .{ .text = @tagName(via) }, .{ .int = now },
    });
}

pub fn ownsProject(db: sqlite.Db, org: []const u8, project: []const u8) !bool {
    return codes.exists(db, "SELECT 1 FROM projects WHERE org_id = ?1 AND id = ?2", &.{ .{ .text = org }, .{ .text = project } });
}

fn rank(disk: []const u8, scope: []const u8, source_dir: []const u8) u8 {
    const scope_rank: u8 = switch (std.meta.stringToEnum(Scope, scope).?) {
        .agent => 0,
        .project => 1,
        .org => 2,
        .global => 3,
    };
    return scope_rank + if (std.mem.eql(u8, source_dir, directory(disk))) @as(u8, 0) else @as(u8, 10);
}

fn directory(path: []const u8) []const u8 {
    return std.fs.path.dirnamePosix(path) orelse ".";
}

fn pathWeight(byte: u8) u16 {
    const alphabet = "_-./0123456789abcdefghijklmnopqrstuvwxyz";
    return @intCast(std.mem.findScalar(u8, alphabet, std.ascii.toLower(byte)) orelse @as(usize, alphabet.len) + byte);
}

fn pathBefore(left: []const u8, right: []const u8) bool {
    var case_difference: ?bool = null;
    for (left[0..@min(left.len, right.len)], right[0..@min(left.len, right.len)]) |a, b| {
        if (a == b) continue;
        const left_weight = pathWeight(a);
        const right_weight = pathWeight(b);
        if (left_weight != right_weight) return left_weight < right_weight;
        case_difference = case_difference orelse std.ascii.isLower(a);
    }
    if (left.len != right.len) return left.len < right.len;
    return case_difference orelse false;
}

fn visibleForReach(comptime for_agent: bool) []const u8 {
    return if (for_agent) agentVisible("?3", "?4") else visible;
}

fn noteParams(org: []const u8, target: []const u8, reach: anytype) [if (@TypeOf(reach) == AgentReach) 4 else 2]codes.Param {
    return [_]codes.Param{ .{ .text = org }, .{ .text = target } } ++
        (if (@TypeOf(reach) == AgentReach) [_]codes.Param{ .{ .text = reach.member_id }, .{ .text = reach.project_ids_json } } else [_]codes.Param{});
}

fn resolvesTo(db: sqlite.Db, arena: Allocator, org: []const u8, target: []const u8, source: []const u8, id: []const u8, reach: anytype) !bool {
    const resolution = comptime "SELECT n.id, n.disk, n.scope FROM notes n" ++ visibleForReach(@TypeOf(reach) == AgentReach) ++
        " AND (n.slug = ?2 OR n.title_key = ?2)";
    const stmt = try codes.prepared(db, resolution, &noteParams(org, target, reach));
    defer stmt.finalize();
    const source_dir = directory(source);
    var chosen: ?[]const u8 = null;
    var chosen_disk: []const u8 = "";
    var chosen_rank: u8 = std.math.maxInt(u8);
    while (try stmt.step()) {
        const disk = try str(stmt, arena, 1);
        const candidate_rank = rank(disk, try str(stmt, arena, 2), source_dir);
        if (candidate_rank < chosen_rank or (candidate_rank == chosen_rank and pathBefore(disk, chosen_disk))) {
            chosen = try str(stmt, arena, 0);
            chosen_disk = disk;
            chosen_rank = candidate_rank;
        }
    }
    return if (chosen) |note| std.mem.eql(u8, note, id) else false;
}

pub fn backlinks(db: sqlite.Db, arena: Allocator, org: []const u8, id: []const u8) ![]Summary {
    return backlinksVisible(db, arena, org, id, {});
}

pub fn backlinksForAgent(db: sqlite.Db, arena: Allocator, org: []const u8, id: []const u8, reach: AgentReach) ![]Summary {
    return backlinksVisible(db, arena, org, id, reach);
}

fn backlinksVisible(db: sqlite.Db, arena: Allocator, org: []const u8, id: []const u8, reach: anytype) ![]Summary {
    const query = comptime "SELECT " ++ columns ++ ", l.target FROM notes n" ++
        " JOIN note_links l ON l.src_id = n.id JOIN notes target ON target.id = ?2" ++ visibleForReach(@TypeOf(reach) == AgentReach) ++
        " AND n.id != ?2 AND l.target IN (target.slug, target.title_key) ORDER BY n.updated DESC";
    const stmt = try codes.prepared(db, query, &noteParams(org, id, reach));
    defer stmt.finalize();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var notes: std.ArrayList(Summary) = .empty;
    while (try stmt.step()) {
        const source = try str(stmt, arena, 0);
        if (seen.contains(source)) continue;
        const link = try str(stmt, arena, 14);
        if (!try resolvesTo(db, arena, org, link, try str(stmt, arena, 1), id, reach)) continue;
        try seen.put(arena, source, {});
        try notes.append(arena, try readSummary(stmt, arena));
    }
    return notes.items;
}
