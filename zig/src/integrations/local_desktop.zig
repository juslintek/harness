const std = @import("std");
const builtin = @import("builtin");
const codes = @import("../auth/codes.zig");
const sessions = @import("../auth/sessions.zig");
const middleware = @import("../auth/middleware.zig");
const sqlite = @import("../db/sqlite.zig");
const routes = @import("../http/routes.zig");
const headers = @import("../http/headers.zig");
const query = @import("../http/query.zig");
const ids = @import("../ids.zig");
const hook_http = @import("../guard/hook_http.zig");
const keys = @import("../agents/keys.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Value = std.json.Value;
const server_name = "harness";
const client_name = "Claude Desktop (local)";
const local_ttl_ms: i64 = 365 * 24 * 60 * 60 * 1000;
const max_config_size = 4 * 1024 * 1024;
var link_mutex: Io.Mutex = .init;

pub fn status(call: *routes.Call) anyerror!void {
    const agents = call.services.agents orelse return routes.notImplemented(call);
    const app = call.services.app;
    const io = app.io;
    const arena = call.res.arena;
    const path = try desktopConfigPath(arena, agents.env);
    link_mutex.lockUncancelable(io);
    defer link_mutex.unlock(io);
    const dir = std.fs.path.dirname(path) orelse ".";
    const installed = if (Io.Dir.cwd().statFile(io, dir, .{})) |_| true else |_| false;
    const config = readConfig(arena, io, path) catch null;
    const entry = if (config) |found| serverMap(found.root).get(server_name) else null;
    const linked = if (entry) |found| blk: {
        const binding = try desktopBinding(arena, io, agents.keys.home, call.port);
        if (binding.managedPort(found) != call.port) break :blk false;
        const token = (agents.keys.getNamed(arena, keys.desktop_token_name) catch |err| switch (err) {
            error.StoreRefused => null,
            else => return err,
        }) orelse break :blk false;
        const hash = sessions.tokenHash(token);
        break :blk try codes.run(app, DesktopGrant{ .hash = &hash, .now = ids.nowMs(io) }, activeDesktopGrant);
    } else false;
    try headers.sendJson(call.res, .{ .configPath = path, .installed = installed, .linked = linked });
}

pub fn link(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    const now = ids.nowMs(app.io);
    if (!try middleware.requireStepUp(call.res, actor, now)) return;
    const agents = call.services.agents orelse return routes.notImplemented(call);
    const arena = call.res.arena;
    const slug = try query.first(arena, call.req.url.query, "org");
    const path = try desktopConfigPath(arena, agents.env);

    link_mutex.lockUncancelable(app.io);
    defer link_mutex.unlock(app.io);
    const member = try codes.run(app, MemberQuery{ .arena = arena, .user = actor.user_id, .slug = slug }, pickMember) orelse
        return headers.sendError(call.res, 400, "no org membership for this user");
    const config = readConfig(arena, app.io, path) catch |err| return configError(call, err);
    var root = config.root;
    var servers = serverMap(root);
    const binding = try desktopBinding(arena, app.io, agents.keys.home, call.port);
    const existing = servers.get(server_name);
    const previous_port = if (existing) |entry|
        binding.managedPort(entry) orelse return configError(call, error.ForeignDesktopEntry)
    else
        null;
    const replacement = if (previous_port != null and previous_port.? == call.port) null else blk: {
        const entry = if (existing) |value| value.object else std.json.ObjectMap{};
        try servers.put(arena, server_name, try binding.json(arena, entry));
        try root.put(arena, "mcpServers", .{ .object = servers });
        break :blk try configContent(arena, root);
    };
    try Io.Dir.cwd().access(app.io, binding.command, .{});
    if (config.original) |original| {
        const backup = try std.fmt.allocPrint(arena, "{s}.harness-backup", .{path});
        writeAtomic(app.io, backup, original.bytes, .fromMode(0o600), null) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return configError(call, err),
        };
    }

    const token = try sessions.newToken(app.io);
    const hash = sessions.tokenHash(&token);
    const family = ids.uuidV7(app.io);
    const client = ids.uuidV7(app.io);
    const publication: Publication = .{ .path = path, .original = config.original, .replacement = replacement };
    publishLink(call, &agents.keys, publication, &token, .{
        .member = member,
        .user = actor.user_id,
        .hash = &hash,
        .family = &family,
        .client = &client,
        .now = now,
    }) catch |err| return configError(call, err);
    try headers.sendJson(call.res, .{ .configPath = path, .linked = true, .orgId = member.org });
}

const Publication = struct {
    path: []const u8,
    original: ?ConfigFile,
    replacement: ?[]const u8,

    fn restore(publication: Publication, arena: Allocator, io: Io, replacement: []const u8) !void {
        const current = (try readConfigFile(arena, io, publication.path)) orelse return error.DesktopConfigChanged;
        if (!std.mem.eql(u8, current.bytes, replacement)) return error.DesktopConfigChanged;
        if (publication.original) |original| {
            try writeAtomic(io, publication.path, original.bytes, original.stat.permissions, current);
        } else {
            try Io.Dir.cwd().deleteFile(io, publication.path);
        }
    }
};

fn publishLink(call: *routes.Call, store: *keys.Store, publication: Publication, token: []const u8, args: Mint) !void {
    const arena = call.res.arena;
    const app = call.services.app;
    const previous = try store.getNamed(arena, keys.desktop_token_name);

    if (publication.replacement) |replacement| {
        try writeConfig(app.io, publication.path, publication.original, replacement);
    } else if (publication.original) |original| {
        try validateConfigFile(app.io, publication.path, original);
    }
    errdefer if (publication.replacement) |replacement| {
        publication.restore(arena, app.io, replacement) catch |err|
            std.log.err("could not restore the previous Claude Desktop config: {t}", .{err});
    };

    var diag: keys.Diag = .{};
    errdefer {
        if (previous) |old| {
            store.putNamed(arena, &diag, keys.desktop_token_name, old) catch |err|
                std.log.err("could not restore the previous Claude Desktop token: {t}", .{err});
        } else {
            store.removeDesktopToken(arena) catch |err|
                std.log.err("could not remove an unpublished Claude Desktop token: {t}", .{err});
        }
    }
    try store.putNamed(arena, &diag, keys.desktop_token_name, token);
    try codes.runTx(app, args, mintToken);
}

pub fn unlink(call: *routes.Call) anyerror!void {
    const actor = call.actor orelse return headers.sendError(call.res, 401, "unauthorized");
    const app = call.services.app;
    const now = ids.nowMs(app.io);
    if (!try middleware.requireStepUp(call.res, actor, now)) return;
    const agents = call.services.agents orelse return routes.notImplemented(call);
    const arena = call.res.arena;
    const path = try desktopConfigPath(arena, agents.env);
    link_mutex.lockUncancelable(app.io);
    defer link_mutex.unlock(app.io);

    const config = readConfig(arena, app.io, path) catch |err| {
        if (err == error.MalformedDesktopConfig or err == error.UnexpectedDesktopConfig)
            try clearToken(call, &agents.keys, now);
        return configError(call, err);
    };
    var root = config.root;
    var servers = serverMap(root);
    const existing = servers.get(server_name);
    if (existing) |entry| {
        const binding = try desktopBinding(arena, app.io, agents.keys.home, call.port);
        if (!binding.owns(entry)) return configError(call, error.ForeignDesktopEntry);
    }
    try clearToken(call, &agents.keys, now);
    if (servers.orderedRemove(server_name)) {
        try root.put(arena, "mcpServers", .{ .object = servers });
        writeConfig(app.io, path, config.original, try configContent(arena, root)) catch |err| return configError(call, err);
    }
    try headers.sendJson(call.res, .{ .configPath = path, .linked = false });
}

const Config = struct {
    root: std.json.ObjectMap = .{},
    original: ?ConfigFile = null,
};

fn desktopConfigPath(arena: Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("CLAUDE_DESKTOP_CONFIG")) |path| if (path.len != 0) return path;
    const file = "claude_desktop_config.json";
    if (builtin.os.tag == .windows) {
        if (env.get("APPDATA")) |appdata| return std.fs.path.join(arena, &.{ appdata, "Claude", file });
    }
    const home = env.get("HOME") orelse env.get("USERPROFILE") orelse return error.NoHomeDir;
    return switch (builtin.os.tag) {
        .macos => std.fs.path.join(arena, &.{ home, "Library", "Application Support", "Claude", file }),
        .windows => std.fs.path.join(arena, &.{ home, "AppData", "Roaming", "Claude", file }),
        else => std.fs.path.join(arena, &.{ home, ".config", "Claude", file }),
    };
}

const DesktopBinding = struct {
    command: []const u8,
    args: [4][]const u8,

    fn owns(binding: DesktopBinding, entry: Value) bool {
        return binding.managedPort(entry) != null;
    }

    fn managedPort(binding: DesktopBinding, entry: Value) ?u16 {
        if (entry != .object) return null;
        const command = entry.object.get("command") orelse return null;
        if (command != .string or !std.mem.eql(u8, command.string, binding.command)) return null;
        const args = entry.object.get("args") orelse return null;
        if (args != .array or args.array.items.len != binding.args.len) return null;
        for (binding.args[0..3], args.array.items[0..3]) |expected, actual| {
            if (actual != .string or !std.mem.eql(u8, actual.string, expected)) return null;
        }
        const last = args.array.items[3];
        if (last != .string or last.string.len == 0 or last.string[0] == '0') return null;
        return hook_http.decimalPort(last.string);
    }

    fn json(binding: DesktopBinding, arena: Allocator, previous: std.json.ObjectMap) !Value {
        var args: std.array_list.Managed(Value) = .init(arena);
        for (binding.args) |arg| try args.append(.{ .string = arg });
        var entry = previous;
        try entry.put(arena, "command", .{ .string = binding.command });
        try entry.put(arena, "args", .{ .array = args });
        return .{ .object = entry };
    }
};

fn desktopBinding(arena: Allocator, io: Io, home: []const u8, port: u16) !DesktopBinding {
    const executable = try std.process.executablePathAlloc(io, arena);
    const dir = std.fs.path.dirname(executable) orelse return error.MissingExecutableDirectory;
    const helper = if (builtin.os.tag == .windows) "harness-mcp-stdio.exe" else "harness-mcp-stdio";
    const command = try std.fs.path.join(arena, &.{ dir, helper });
    const absolute_home = try Io.Dir.cwd().realPathFileAlloc(io, home, arena);
    const port_text = try std.fmt.allocPrint(arena, "{d}", .{port});
    return .{ .command = command, .args = .{ "--home", absolute_home, "--port", port_text } };
}

const ConfigFile = struct { bytes: []const u8, stat: Io.File.Stat, owner: FileOwner };
const FileOwner = struct { uid: u32, gid: u32 };

const DarwinAcl = struct {
    const extended: c_uint = 0x100;
    const first_entry: c_int = 0;

    extern "c" fn acl_get_fd_np(fd: std.posix.fd_t, acl_type: c_uint) ?*anyopaque;
    extern "c" fn acl_get_entry(acl: *anyopaque, which: c_int, entry: *?*anyopaque) c_int;
    extern "c" fn acl_free(acl: *anyopaque) c_int;
};

fn fileOwnerWithoutAcl(file: Io.File) !FileOwner {
    switch (builtin.os.tag) {
        .macos => {
            var stat: std.c.Stat = undefined;
            if (std.c.fstat(file.handle, &stat) != 0) return error.DesktopConfigMetadata;
            if (DarwinAcl.acl_get_fd_np(file.handle, DarwinAcl.extended)) |acl| {
                defer _ = DarwinAcl.acl_free(acl);
                var entry: ?*anyopaque = null;
                if (std.c.errno(DarwinAcl.acl_get_entry(acl, DarwinAcl.first_entry, &entry)) != .INVAL)
                    return error.DesktopConfigMetadata;
            } else switch (std.c.errno(@as(c_int, -1))) {
                .NOENT, .NOATTR, .OPNOTSUPP => {},
                else => return error.DesktopConfigMetadata,
            }
            if (stat.uid != std.c.geteuid()) return error.DesktopConfigMetadata;
            return .{ .uid = stat.uid, .gid = stat.gid };
        },
        .linux => {
            const linux = std.os.linux;
            var stat: linux.Statx = undefined;
            const rc = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .GID = true }, &stat);
            if (linux.errno(rc) != .SUCCESS or !stat.mask.UID or !stat.mask.GID)
                return error.DesktopConfigMetadata;
            var unused: [1]u8 = undefined;
            switch (linux.errno(linux.fgetxattr(file.handle, "system.posix_acl_access", &unused, 0))) {
                .NODATA, .OPNOTSUPP => {},
                else => return error.DesktopConfigMetadata,
            }
            if (stat.uid != std.c.geteuid()) return error.DesktopConfigMetadata;
            return .{ .uid = stat.uid, .gid = stat.gid };
        },
        else => return error.DesktopConfigMetadata,
    }
}

fn readConfigFile(arena: Allocator, io: Io, path: []const u8) !?ConfigFile {
    const dir = Io.Dir.cwd();
    const before = dir.statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (before.kind == .sym_link) return error.SymlinkDesktopConfig;
    if (before.kind != .file) return error.NonRegularDesktopConfig;
    const file = dir.openFile(io, path, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.SymLinkLoop => return error.SymlinkDesktopConfig,
        error.FileNotFound => return error.DesktopConfigChanged,
        else => return err,
    };
    defer file.close(io);
    const stat = try file.stat(io);
    const owner = try fileOwnerWithoutAcl(file);
    if (stat.inode != before.inode or stat.kind != .file) return error.DesktopConfigChanged;
    var reader = file.reader(io, &.{});
    const bytes = reader.interface.allocRemaining(arena, .limited(max_config_size)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => return err,
    };
    return .{ .bytes = bytes, .stat = stat, .owner = owner };
}

fn validateConfigFile(io: Io, path: []const u8, original: ConfigFile) !void {
    var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch.deinit();
    const latest = (try readConfigFile(scratch.allocator(), io, path)) orelse return error.DesktopConfigChanged;
    if (latest.stat.inode != original.stat.inode or
        !std.meta.eql(latest.stat.permissions, original.stat.permissions) or
        !std.meta.eql(latest.owner, original.owner) or
        !std.mem.eql(u8, latest.bytes, original.bytes))
        return error.DesktopConfigChanged;
}

fn readConfig(arena: Allocator, io: Io, path: []const u8) !Config {
    const original = (try readConfigFile(arena, io, path)) orelse return .{};
    const parsed = std.json.parseFromSliceLeaky(Value, arena, original.bytes, .{
        .duplicate_field_behavior = .use_last,
        .parse_numbers = false,
    }) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.MalformedDesktopConfig,
    };
    if (parsed != .object) return error.UnexpectedDesktopConfig;
    if (parsed.object.get("mcpServers")) |servers| {
        if (servers != .object) return error.UnexpectedDesktopConfig;
    }
    return .{ .root = parsed.object, .original = original };
}

fn serverMap(config: std.json.ObjectMap) std.json.ObjectMap {
    const servers = config.get("mcpServers") orelse return .{};
    return servers.object;
}

fn configContent(arena: Allocator, config: std.json.ObjectMap) ![]const u8 {
    const json = try std.json.Stringify.valueAlloc(arena, Value{ .object = config }, .{ .whitespace = .indent_2 });
    return std.mem.concat(arena, u8, &.{ json, "\n" });
}

fn writeConfig(io: Io, path: []const u8, original: ?ConfigFile, text: []const u8) !void {
    const permissions = if (original) |file| file.stat.permissions else Io.File.Permissions.fromMode(0o600);
    writeAtomic(io, path, text, permissions, original) catch |err| switch (err) {
        error.PathAlreadyExists => return error.DesktopConfigChanged,
        else => return err,
    };
}

fn writeAtomic(io: Io, path: []const u8, bytes: []const u8, permissions: Io.File.Permissions, original: ?ConfigFile) !void {
    var atomic = try Io.Dir.cwd().createFileAtomic(io, path, .{
        .permissions = permissions,
        .make_path = true,
        .replace = original != null,
    });
    defer atomic.deinit(io);
    const owner = try fileOwnerWithoutAcl(atomic.file);
    if (original) |snapshot| {
        if (!std.meta.eql(owner, snapshot.owner)) return error.DesktopConfigMetadata;
    }
    try atomic.file.setPermissions(io, permissions);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.file.sync(io);
    if (original) |snapshot| {
        try validateConfigFile(io, path, snapshot);
        try atomic.replace(io);
    } else {
        try atomic.link(io);
    }
}

fn configError(call: *routes.Call, err: anyerror) !void {
    return switch (err) {
        error.MalformedDesktopConfig => headers.sendError(call.res, 409, "the Claude Desktop config is not valid JSON; fix or remove it first"),
        error.UnexpectedDesktopConfig => headers.sendError(call.res, 409, "the Claude Desktop config has an unexpected shape"),
        error.ForeignDesktopEntry => headers.sendError(call.res, 409, "the Claude Desktop harness entry belongs to a different launcher or instance"),
        error.SymlinkDesktopConfig => headers.sendError(call.res, 409, "the Claude Desktop config path is a symbolic link"),
        error.NonRegularDesktopConfig => headers.sendError(call.res, 409, "the Claude Desktop config path is not a regular file"),
        error.DesktopConfigChanged => headers.sendError(call.res, 409, "the Claude Desktop config changed during this request"),
        error.DesktopConfigMetadata => headers.sendError(call.res, 409, "the Claude Desktop config permissions or ownership cannot be safely preserved"),
        error.NoOrgMembership => headers.sendError(call.res, 400, "no org membership for this user"),
        else => err,
    };
}

const Member = struct { id: []const u8, org: []const u8 };

const MemberQuery = struct { arena: Allocator, user: []const u8, slug: ?[]const u8 };

fn pickMember(db: sqlite.Db, args: MemberQuery) !?Member {
    const slug = if (args.slug) |slug| if (slug.len == 0) null else slug else null;
    const stmt = try codes.prepared(db,
        \\SELECT m.id, o.id FROM members m JOIN orgs o ON o.id = m.org_id
        \\ WHERE m.kind = 'human' AND m.user_id = ?1 AND (?2 IS NULL OR o.slug = ?2)
        \\ ORDER BY o.created_at, o.id LIMIT 1
    , &.{ .{ .text = args.user }, .opt(slug) });
    defer stmt.finalize();
    if (!try stmt.step()) return null;
    return .{
        .id = (try stmt.textAlloc(args.arena, 0)) orelse return error.CorruptRow,
        .org = (try stmt.textAlloc(args.arena, 1)) orelse return error.CorruptRow,
    };
}

const Mint = struct {
    member: Member,
    user: []const u8,
    hash: []const u8,
    family: []const u8,
    client: []const u8,
    now: i64,
};

fn mintToken(db: sqlite.Db, args: Mint) !void {
    const live = try codes.exists(db,
        \\SELECT 1 FROM members m JOIN users u ON u.id = m.user_id
        \\ WHERE m.id = ?1 AND m.org_id = ?2 AND m.user_id = ?3 AND m.kind = 'human'
    , &.{ .{ .text = args.member.id }, .{ .text = args.member.org }, .{ .text = args.user } });
    if (!live) return error.NoOrgMembership;
    try codes.execute(db,
        \\INSERT INTO oauth_clients (id, name, redirect_uris, created_at)
        \\ SELECT ?1, ?2, '[]', ?3 WHERE NOT EXISTS (
        \\   SELECT 1 FROM oauth_clients WHERE name = ?2 AND redirect_uris = '[]')
    , &.{ .{ .text = args.client }, .{ .text = client_name }, .{ .int = args.now } });
    try revokeDesktopGrants(db, args.now);
    try codes.execute(db,
        \\INSERT INTO oauth_tokens (hash, kind, client_id, member_id, org_id, scopes, expires_at, created_at, family)
        \\ SELECT ?1, 'access', id, ?2, ?3, 'board chat', ?4, ?5, ?6
        \\ FROM oauth_clients WHERE name = ?7 AND redirect_uris = '[]' LIMIT 1
    , &.{
        .{ .text = args.hash },
        .{ .text = args.member.id },
        .{ .text = args.member.org },
        .{ .int = args.now + local_ttl_ms },
        .{ .int = args.now },
        .{ .text = args.family },
        .{ .text = client_name },
    });
}

const DesktopGrant = struct { hash: []const u8, now: i64 };

fn activeDesktopGrant(db: sqlite.Db, args: DesktopGrant) !bool {
    return codes.exists(db,
        \\SELECT 1 FROM oauth_tokens t JOIN oauth_clients c ON c.id = t.client_id
        \\ JOIN members m ON m.id = t.member_id AND m.org_id = t.org_id
        \\ JOIN users u ON u.id = m.user_id
        \\ WHERE t.hash = ?1 AND t.expires_at > ?2 AND t.revoked_at IS NULL
        \\ AND t.kind = 'access' AND m.kind = 'human'
        \\ AND c.name = ?3 AND c.redirect_uris = '[]'
    , &.{ .{ .text = args.hash }, .{ .int = args.now }, .{ .text = client_name } });
}

fn revokeDesktopGrants(db: sqlite.Db, now: i64) !void {
    try codes.execute(db,
        \\UPDATE oauth_tokens SET revoked_at = ?1 WHERE revoked_at IS NULL AND client_id IN (
        \\ SELECT id FROM oauth_clients WHERE name = ?2 AND redirect_uris = '[]')
    , &.{ .{ .int = now }, .{ .text = client_name } });
}

fn clearToken(call: *routes.Call, store: *keys.Store, now: i64) !void {
    try codes.run(call.services.app, now, revokeDesktopGrants);
    try store.removeDesktopToken(call.res.arena);
}
