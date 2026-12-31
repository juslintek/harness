const std = @import("std");
const builtin = @import("builtin");
const private_checkout = @import("../runtimes/private_checkout.zig");
const launch_artifacts = @import("../runtimes/launch_artifacts.zig");
const worktree_mod = @import("../runtimes/worktree.zig");

const Allocator = std.mem.Allocator;

pub const Input = struct {
    run_dir: []const u8,
    worktree: []const u8,
    git_common_dir: []const u8,
    // In private mode git_common_dir is the source .git and this is the owner's repository.git.
    git_worktree_dir: []const u8,
    branch: []const u8,
    private_checkout_ready: ?private_checkout.LinuxSandboxReady = null,
    user_home: []const u8,
    harness_home: []const u8,
    codex_home: ?[]const u8 = null,
    account_home: ?[]const u8 = null,
    agent_id: []const u8,
    agent_state_write: []const []const u8 = &.{},
    agent_egress: []const []const u8 = &.{},
    run_callback_port: ?u16 = null,
    weaker_network_isolation: bool = false,
    read_only_worktree: bool = false,
    scratch_has_marker: bool = false,
    candidate: ?Candidate = null,
};

pub const Candidate = struct {
    adapter: []const u8,
    mcp_stdio: []const u8,
    seccomp: []const u8,
    protected_paths: []const []const u8 = &.{},
};

const Network = struct {
    allowedDomains: []const []const u8,
    deniedDomains: []const []const u8 = &.{},
    allowLocalBinding: bool = true,
};

const PathKind = enum { literal, pattern };

const PathEntry = struct {
    path: []const u8,
    kind: PathKind,
};

const Filesystem = struct {
    denyRead: []const PathEntry,
    allowRead: []const PathEntry,
    allowWrite: []const PathEntry,
    denyWrite: []const PathEntry,
};

pub const Settings = struct {
    network: Network,
    filesystem: Filesystem,
    enableWeakerNetworkIsolation: bool,
    seccomp: ?struct { applyPath: []const u8 } = null,
    credentials: ?struct { files: []const struct { path: []const u8, mode: []const u8 } } = null,
};

const candidate_system_paths = [_][]const u8{
    "/usr/bin", "/usr/lib", "/usr/lib64", "/lib", "/lib64", "/etc/ssl/certs/ca-certificates.crt",
};

pub fn overlapsCandidateSystemPaths(path: []const u8) bool {
    for (candidate_system_paths) |system| if (private_checkout.overlaps(path, system)) return true;
    return false;
}

const dev_domains = [_][]const u8{
    "registry.npmjs.org", "pypi.org",        "files.pythonhosted.org", "repo.packagist.org",            "packagist.org",
    "crates.io",          "index.crates.io", "static.crates.io",       "proxy.golang.org",              "sum.golang.org",
    "github.com",         "api.github.com",  "codeload.github.com",    "objects.githubusercontent.com", "gitlab.com",
};

fn appendUnique(a: Allocator, list: *std.ArrayList([]const u8), value: []const u8) Allocator.Error!void {
    for (list.items) |existing| if (std.mem.eql(u8, existing, value)) return;
    try list.append(a, value);
}

fn appendPaths(a: Allocator, list: *std.ArrayList([]const u8), base: []const u8, names: []const []const u8) Allocator.Error!void {
    for (names) |name| try list.append(a, try std.fs.path.join(a, &.{ base, name }));
}

fn appendRealPaths(io: std.Io, a: Allocator, list: *std.ArrayList([]const u8), path: []const u8) (Allocator.Error || error{InvalidPath})!void {
    try appendUnique(a, list, path);
    var ancestor = path;
    while (true) {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const size = IoDir.realPathFileAbsolute(io, ancestor, &buffer) catch |err| switch (err) {
            error.FileNotFound => {
                try rejectSymlinkComponents(a, io, ancestor);
                const parent = std.fs.path.dirname(ancestor) orelse return;
                if (std.mem.eql(u8, parent, ancestor)) return;
                ancestor = parent;
                continue;
            },
            else => return error.InvalidPath,
        };
        if (std.mem.eql(u8, ancestor, path)) {
            try appendUnique(a, list, try a.dupe(u8, buffer[0..size]));
        } else {
            const relative = try std.fs.path.relativeAlloc(a, "/", null, ancestor, path);
            try appendUnique(a, list, try std.fs.path.join(a, &.{ buffer[0..size], relative }));
        }
        return;
    }
}

const IoDir = std.Io.Dir;

fn rejectSymlinkComponents(a: Allocator, io: std.Io, path: []const u8) error{InvalidPath}!void {
    var cursor: []const u8 = "/";
    var components = std.mem.tokenizeScalar(u8, path[1..], '/');
    while (components.next()) |component| {
        cursor = std.fs.path.join(a, &.{ cursor, component }) catch return error.InvalidPath;
        const stat = IoDir.cwd().statFile(io, cursor, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return,
            else => return error.InvalidPath,
        };
        if (stat.kind == .sym_link) return error.InvalidPath;
    }
}

fn expandPath(a: Allocator, user_home: []const u8, path: []const u8) Allocator.Error![]const u8 {
    const expanded = if (std.mem.eql(u8, path, "~")) user_home else if (std.mem.startsWith(u8, path, "~/"))
        try std.fs.path.join(a, &.{ user_home, path[2..] })
    else
        path;
    const uid = try std.fmt.allocPrint(a, "{d}", .{std.c.getuid()});
    return try std.mem.replaceOwned(u8, a, expanded, "<uid>", uid);
}

fn pathInside(child: []const u8, parent: []const u8) bool {
    const root = std.mem.trimEnd(u8, parent, "/");
    return std.mem.eql(u8, child, root) or
        (std.mem.startsWith(u8, child, root) and child.len > root.len and child[root.len] == '/');
}

fn validatePath(a: Allocator, io: std.Io, path: []const u8) error{InvalidPath}![]const u8 {
    if (path.len == 0 or path[0] != '/' or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    const normalized = std.fs.path.resolve(a, &.{path}) catch return error.InvalidPath;
    var ancestor: []const u8 = normalized;
    while (true) {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const size = IoDir.realPathFileAbsolute(io, ancestor, &buffer) catch |err| switch (err) {
            error.FileNotFound => {
                try rejectSymlinkComponents(a, io, ancestor);
                ancestor = std.fs.path.dirname(ancestor) orelse return error.InvalidPath;
                continue;
            },
            else => return error.InvalidPath,
        };
        if (!std.mem.eql(u8, ancestor, buffer[0..size])) return error.InvalidPath;
        return normalized;
    }
}

fn literalEntries(a: Allocator, paths: []const []const u8) Allocator.Error![]PathEntry {
    const entries = try a.alloc(PathEntry, paths.len);
    for (paths, 0..) |path, i| entries[i] = .{ .path = path, .kind = .literal };
    return entries;
}

fn escapedGlobPrefix(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var escaped: std.ArrayList(u8) = .empty;
    for (path) |char| switch (char) {
        '*' => try escaped.appendSlice(a, "[*]"),
        '?' => try escaped.appendSlice(a, "[?]"),
        '[' => try escaped.appendSlice(a, "[[]"),
        else => try escaped.append(a, char),
    };
    return escaped.items;
}

fn validate(a: Allocator, input: Input, allow_write: []const []const u8) (Allocator.Error || error{InvalidPath})!void {
    if (!std.mem.startsWith(u8, input.branch, "harness/") or input.branch.len <= "harness/".len) return error.InvalidPath;
    for (input.branch["harness/".len..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidPath;
    if (input.codex_home) |path| {
        const expected = try std.fs.path.join(a, &.{ input.run_dir, "codex-home" });
        if (!std.mem.eql(u8, input.agent_id, "codex") or !std.mem.eql(u8, path, expected)) return error.InvalidPath;
    }
    for (allow_write) |path| {
        const claude_scratch = std.mem.eql(u8, input.agent_id, "claude") and
            (std.mem.eql(u8, path, try std.fmt.allocPrint(a, "/private/tmp/claude-{d}", .{std.c.getuid()})) or std.mem.eql(u8, path, "/private/tmp/claude-*-cwd"));
        if (!pathInside(path, input.user_home) and !pathInside(path, input.harness_home) and !pathInside(path, input.git_common_dir) and !claude_scratch) return error.InvalidPath;
        if (claude_scratch) continue;
        if (pathInside(input.user_home, path) or pathInside(input.harness_home, path) or pathInside(input.git_common_dir, path)) return error.InvalidPath;
        if (input.private_checkout_ready != null and pathInside(path, input.git_common_dir)) return error.InvalidPath;
    }
    if (!pathInside(input.run_dir, input.harness_home) or !pathInside(input.worktree, input.harness_home)) return error.InvalidPath;
    const checkout_id = std.fs.path.basename(input.worktree);
    const expected_branch = try std.fmt.allocPrint(a, "harness/{s}", .{checkout_id});
    const expected_run_root = try std.fmt.allocPrint(a, "{s}/runs", .{input.harness_home});
    const expected_worktree_root = try std.fmt.allocPrint(a, "{s}/worktrees", .{input.harness_home});
    if (!std.mem.eql(u8, std.fs.path.dirname(input.run_dir) orelse "", expected_run_root) or
        !std.mem.eql(u8, std.fs.path.dirname(input.worktree) orelse "", expected_worktree_root) or
        !std.mem.eql(u8, input.branch, expected_branch) or
        !std.mem.eql(u8, std.fs.path.basename(input.git_common_dir), ".git") or
        pathInside(input.git_common_dir, input.harness_home) or pathInside(input.harness_home, input.git_common_dir)) return error.InvalidPath;
    if (input.private_checkout_ready == null) {
        const expected_admin = try std.fmt.allocPrint(a, "{s}/worktrees/{s}", .{ input.git_common_dir, checkout_id });
        if (!std.mem.eql(u8, checkout_id, std.fs.path.basename(input.run_dir)) or
            !std.mem.eql(u8, input.git_worktree_dir, expected_admin)) return error.InvalidPath;
    }
}

fn validatePrivateCheckout(a: Allocator, io: std.Io, input: Input, ready: private_checkout.LinuxSandboxReady) (Allocator.Error || error{InvalidPath})!private_checkout.Layout {
    if (builtin.os.tag != .linux) return error.InvalidPath;
    private_checkout.validateRunId(std.fs.path.basename(input.run_dir)) catch return error.InvalidPath;
    const layout = ready.layout;
    if (!std.mem.eql(u8, input.worktree, layout.checkout_path) or
        !std.mem.eql(u8, input.git_worktree_dir, layout.private_git_dir) or
        !std.mem.eql(u8, input.git_common_dir, ready.owner.sourceGitDir) or
        !std.mem.eql(u8, input.harness_home, ready.harness_home) or
        !std.mem.eql(u8, input.branch, ready.owner.branch) or
        input.agent_state_write.len != 0) return error.InvalidPath;
    const source_root = std.fs.path.dirname(input.git_common_dir) orelse return error.InvalidPath;
    if (private_checkout.overlaps(source_root, input.harness_home)) return error.InvalidPath;
    const system_grants = [_][]const u8{ "/tmp/claude", "/private/tmp/claude", "/dev" };
    const implicit_grants = system_grants ++ [_][]const u8{
        try std.fs.path.join(a, &.{ input.user_home, ".npm/_logs" }),
        try std.fs.path.join(a, &.{ input.user_home, ".claude/debug" }),
    };
    var grant_paths: std.ArrayList([]const u8) = .empty;
    for (implicit_grants, 0..) |grant, i| {
        var aliases: std.ArrayList([]const u8) = .empty;
        if (builtin.os.tag == .linux or i >= system_grants.len) {
            try appendRealPaths(io, a, &aliases, grant);
        } else {
            try aliases.append(a, grant);
        }
        for (aliases.items) |path| {
            if (private_checkout.overlaps(input.harness_home, path) or private_checkout.overlaps(source_root, path)) return error.InvalidPath;
        }
        try grant_paths.append(a, aliases.getLast());
    }
    for ([_][]const u8{ input.run_dir, input.worktree, input.git_common_dir, input.git_worktree_dir, layout.controls_path }) |path| {
        try rejectSymlinkComponents(a, io, path);
        const stat = IoDir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return error.InvalidPath;
        if (stat.kind != .directory) return error.InvalidPath;
    }
    if (builtin.os.tag == .linux) {
        try validateLinuxPrivateMounts(a, io, source_root, input.harness_home, grant_paths.items);
    }
    return layout;
}

const MountIdentity = struct {
    id: u64,
    device: u64,
};

const LinuxMount = struct {
    identity: MountIdentity,
    root: []const u8,
    point: []const u8,
    filesystem: []const u8,

    fn projectable(mount: LinuxMount) bool {
        for ([_][]const u8{ "ext4", "xfs", "tmpfs", "devtmpfs", "devpts", "mqueue", "hugetlbfs" }) |filesystem| {
            if (std.mem.eql(u8, mount.filesystem, filesystem)) return true;
        }
        return false;
    }

    fn kernelView(mount: LinuxMount) bool {
        if (!std.mem.eql(u8, mount.root, "/")) return false;
        if (std.mem.eql(u8, mount.filesystem, "proc")) return std.mem.eql(u8, mount.point, "/proc");
        if (!pathInside(mount.point, "/sys")) return false;
        for ([_][]const u8{ "sysfs", "cgroup", "cgroup2", "securityfs", "pstore", "efivarfs", "bpf", "configfs", "debugfs", "tracefs", "fusectl" }) |filesystem| {
            if (std.mem.eql(u8, mount.filesystem, filesystem)) return true;
        }
        return false;
    }
};

const BackingPath = struct {
    device: u64,
    path: []const u8,

    fn overlaps(a: BackingPath, b: BackingPath) bool {
        return a.device == b.device and private_checkout.overlaps(a.path, b.path);
    }
};

const MountError = Allocator.Error || error{InvalidPath};

fn mountInfoPath(a: Allocator, encoded: []const u8) MountError![]const u8 {
    if (encoded.len == 0 or encoded[0] != '/') return error.InvalidPath;
    var decoded: std.ArrayList(u8) = .empty;
    var rest = encoded;
    while (std.mem.findScalar(u8, rest, '\\')) |escape_at| {
        try decoded.appendSlice(a, rest[0..escape_at]);
        rest = rest[escape_at + 1 ..];
        if (rest.len < 3) return error.InvalidPath;
        const escape = rest[0..3];
        const byte: u8 = if (std.mem.eql(u8, escape, "040")) ' ' else if (std.mem.eql(u8, escape, "011")) '\t' else if (std.mem.eql(u8, escape, "012")) '\n' else if (std.mem.eql(u8, escape, "134")) '\\' else return error.InvalidPath;
        try decoded.append(a, byte);
        rest = rest[3..];
    }
    try decoded.appendSlice(a, rest);
    const canonical = try std.fs.path.resolve(a, &.{decoded.items});
    if (std.mem.findScalar(u8, canonical, 0) != null or std.mem.endsWith(u8, canonical, " (deleted)") or
        !std.mem.eql(u8, canonical, decoded.items)) return error.InvalidPath;
    return canonical;
}

fn parseLinuxMountInfo(a: Allocator, bytes: []const u8) MountError![]const LinuxMount {
    if (bytes.len == 0 or bytes[bytes.len - 1] != '\n') return error.InvalidPath;
    var mounts: std.ArrayList(LinuxMount) = .empty;
    var points: std.StringHashMapUnmanaged(void) = .empty;
    defer points.deinit(a);
    var lines = std.mem.splitScalar(u8, bytes[0 .. bytes.len - 1], '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const id = std.fmt.parseInt(u64, fields.next() orelse return error.InvalidPath, 10) catch return error.InvalidPath;
        _ = std.fmt.parseInt(u64, fields.next() orelse return error.InvalidPath, 10) catch return error.InvalidPath;
        var device = std.mem.splitScalar(u8, fields.next() orelse return error.InvalidPath, ':');
        const major = std.fmt.parseInt(u32, device.next() orelse return error.InvalidPath, 10) catch return error.InvalidPath;
        const minor = std.fmt.parseInt(u32, device.next() orelse return error.InvalidPath, 10) catch return error.InvalidPath;
        if (id == 0 or device.next() != null) return error.InvalidPath;
        const root = try mountInfoPath(a, fields.next() orelse return error.InvalidPath);
        const point = try mountInfoPath(a, fields.next() orelse return error.InvalidPath);
        if ((try points.getOrPut(a, point)).found_existing) return error.InvalidPath;
        _ = fields.next() orelse return error.InvalidPath;
        while (!std.mem.eql(u8, fields.next() orelse return error.InvalidPath, "-")) {}
        const filesystem = fields.next() orelse return error.InvalidPath;
        _ = fields.next() orelse return error.InvalidPath;
        _ = fields.next() orelse return error.InvalidPath;
        if (fields.next() != null) return error.InvalidPath;
        try mounts.append(a, .{
            .identity = .{ .id = id, .device = (@as(u64, major) << 32) | minor },
            .root = root,
            .point = point,
            .filesystem = filesystem,
        });
    }
    return mounts.items;
}

fn currentLinuxMount(path: []const u8, allow_missing: bool) error{InvalidPath}!MountIdentity {
    const linux = std.os.linux;
    var ancestor = path;
    var path_z: [IoDir.max_path_bytes:0]u8 = undefined;
    while (true) {
        if (ancestor.len >= path_z.len) return error.InvalidPath;
        @memcpy(path_z[0..ancestor.len], ancestor);
        path_z[ancestor.len] = 0;
        var stat: linux.Statx = undefined;
        switch (linux.errno(linux.statx(linux.AT.FDCWD, &path_z, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MNT_ID = true }, &stat))) {
            .SUCCESS => {
                if (!stat.mask.MNT_ID or !stat.mask.TYPE or stat.mnt_id == 0 or linux.S.ISLNK(stat.mode)) return error.InvalidPath;
                return .{ .id = stat.mnt_id, .device = (@as(u64, stat.dev_major) << 32) | stat.dev_minor };
            },
            .NOENT => {
                if (!allow_missing) return error.InvalidPath;
                ancestor = std.fs.path.dirname(ancestor) orelse return error.InvalidPath;
            },
            else => return error.InvalidPath,
        }
    }
}

fn backingPath(a: Allocator, mounts: []const LinuxMount, path: []const u8, observed: MountIdentity, reject_children: bool) MountError!BackingPath {
    var matched: ?LinuxMount = null;
    var closest: usize = 0;
    var equally_close: usize = 0;
    for (mounts) |mount| {
        if (mount.identity.id == observed.id) {
            if (matched != null or mount.identity.device != observed.device) return error.InvalidPath;
            matched = mount;
        }
        if (reject_children and mount.point.len > path.len and pathInside(mount.point, path)) return error.InvalidPath;
        if (!pathInside(path, mount.point) or mount.point.len < closest) continue;
        if (mount.point.len > closest) equally_close = 0;
        closest = mount.point.len;
        equally_close += 1;
    }
    const mount = matched orelse return error.InvalidPath;
    if (equally_close != 1 or closest != mount.point.len or !pathInside(path, mount.point) or !mount.projectable()) return error.InvalidPath;
    const relative = std.mem.trimStart(u8, path[mount.point.len..], "/");
    return .{ .device = observed.device, .path = try std.fs.path.join(a, &.{ mount.root, relative }) };
}

fn checkGrantBacking(a: Allocator, mounts: []const LinuxMount, path: []const u8, observed: MountIdentity, guarded: []const BackingPath) MountError!void {
    const grant = try backingPath(a, mounts, path, observed, false);
    for (guarded) |scope| if (grant.overlaps(scope)) return error.InvalidPath;
    for (mounts) |mount| {
        if (mount.point.len <= path.len or !pathInside(mount.point, path)) continue;
        if (!mount.projectable()) return error.InvalidPath;
        const child: BackingPath = .{ .device = mount.identity.device, .path = mount.root };
        for (guarded) |scope| if (child.overlaps(scope)) return error.InvalidPath;
    }
}

fn checkCandidateGrant(a: Allocator, mounts: []const LinuxMount, path: []const u8, observed: MountIdentity, guarded: []const BackingPath) MountError!void {
    const grant = try backingPath(a, mounts, path, observed, true);
    for (guarded) |scope| if (grant.overlaps(scope)) return error.InvalidPath;
}

fn validateCandidateMounts(a: Allocator, io: std.Io, grants: []const []const u8, protected_paths: []const []const u8) MountError!void {
    const before = try readLinuxMountInfo(a, io);
    const mounts = try parseLinuxMountInfo(a, before);
    var guarded: std.ArrayList(BackingPath) = .empty;
    for (protected_paths) |path| {
        if (!std.fs.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
        const canonical = IoDir.realPathFileAbsoluteAlloc(io, path, a) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidPath,
        };
        try guarded.append(a, try backingPath(a, mounts, canonical, try currentLinuxMount(canonical, false), false));
        for (mounts) |mount| {
            if (mount.point.len > canonical.len and pathInside(mount.point, canonical))
                try guarded.append(a, .{ .device = mount.identity.device, .path = mount.root });
        }
    }
    for (grants) |grant| try checkCandidateGrant(a, mounts, grant, try currentLinuxMount(grant, false), guarded.items);
    if (!std.mem.eql(u8, before, try readLinuxMountInfo(a, io))) return error.InvalidPath;
}

fn checkVisibleBacking(mounts: []const LinuxMount, observed: MountIdentity, scope: BackingPath) MountError!void {
    for (mounts) |mount| {
        if (!mount.projectable() and !mount.kernelView()) return error.InvalidPath;
        if (mount.identity.id == observed.id) continue;
        const visible: BackingPath = .{ .device = mount.identity.device, .path = mount.root };
        if (visible.overlaps(scope)) return error.InvalidPath;
    }
}

fn readLinuxMountInfo(a: Allocator, io: std.Io) MountError![]const u8 {
    const file = IoDir.cwd().openFile(io, "/proc/self/mountinfo", .{}) catch return error.InvalidPath;
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    return reader.interface.allocRemaining(a, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidPath,
    };
}

fn validateLinuxPrivateMounts(a: Allocator, io: std.Io, source: []const u8, harness: []const u8, grants: []const []const u8) MountError!void {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const before = try readLinuxMountInfo(arena, io);
    const mounts = try parseLinuxMountInfo(arena, before);
    const source_mount = try currentLinuxMount(source, false);
    const harness_mount = try currentLinuxMount(harness, false);
    const source_backing = try backingPath(arena, mounts, source, source_mount, true);
    const harness_backing = try backingPath(arena, mounts, harness, harness_mount, true);
    if (source_backing.overlaps(harness_backing)) return error.InvalidPath;
    try checkVisibleBacking(mounts, source_mount, source_backing);
    try checkVisibleBacking(mounts, harness_mount, harness_backing);
    for (grants) |grant| try checkGrantBacking(arena, mounts, grant, try currentLinuxMount(grant, true), &.{ source_backing, harness_backing });
    if (!std.mem.eql(u8, before, try readLinuxMountInfo(arena, io))) return error.InvalidPath;
}

test "sandbox: streams the Linux private mount table from procfs" {
    if (builtin.os.tag != .linux) return;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const mount_info = try readLinuxMountInfo(arena, std.testing.io);
    try std.testing.expect(mount_info.len > 0 and mount_info[mount_info.len - 1] == '\n');
}

test "sandbox: rejects alternate Linux host-root backing views" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const table =
        \\100 99 8:1 / / rw - ext4 /dev/vda rw
        \\101 100 0:33 / /tmp rw - tmpfs tmpfs rw
        \\102 100 0:34 / /proc rw - proc proc rw
        \\103 100 0:35 / /sys ro - sysfs sysfs ro
    ++ "\n";
    const mounts = try parseLinuxMountInfo(arena, table);
    const root: MountIdentity = .{ .id = 100, .device = (@as(u64, 8) << 32) | 1 };
    const tmp: MountIdentity = .{ .id = 101, .device = 33 };
    const source = try backingPath(arena, mounts, "/home/project", root, true);
    const harness = try backingPath(arena, mounts, "/tmp/harness", tmp, true);
    try checkVisibleBacking(mounts, root, source);
    try checkVisibleBacking(mounts, tmp, harness);
    try std.testing.expectError(error.InvalidPath, backingPath(arena, mounts, "/home/project", tmp, true));
    try std.testing.expectError(error.InvalidPath, backingPath(arena, mounts, "/home/project", .{ .id = root.id, .device = tmp.device }, true));
    const alternate = try parseLinuxMountInfo(arena, table ++ "104 100 0:33 /harness/runs /mnt/archive ro - tmpfs tmpfs rw\n");
    try std.testing.expectError(error.InvalidPath, checkVisibleBacking(alternate, tmp, harness));
    const ancestor = try parseLinuxMountInfo(arena, table ++ "104 100 8:1 /home /mnt/archive ro - ext4 /dev/vda rw\n");
    try std.testing.expectError(error.InvalidPath, checkVisibleBacking(ancestor, root, source));
    const overlay = try parseLinuxMountInfo(arena, table ++ "104 100 0:36 / /mnt/archive ro - overlay overlay rw\n");
    try std.testing.expectError(error.InvalidPath, checkVisibleBacking(overlay, root, source));
    try std.testing.expectError(error.InvalidPath, parseLinuxMountInfo(arena, table ++ "104 101 0:36 / /tmp ro - tmpfs tmpfs rw\n"));
}

test "sandbox: candidate read grants reject project backing and child mounts" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root: MountIdentity = .{ .id = 100, .device = (@as(u64, 8) << 32) | 1 };
    const table =
        \\100 99 8:1 / / rw - ext4 /dev/vda rw
        \\101 100 8:1 /work/project /usr/lib ro - ext4 /dev/vda rw
        \\102 100 8:1 /work/project /usr/bin/repo ro - ext4 /dev/vda rw
    ++ "\n";
    const mounts = try parseLinuxMountInfo(arena, table);
    const guarded = try backingPath(arena, mounts, "/work/project", root, false);
    try std.testing.expectError(error.InvalidPath, checkCandidateGrant(arena, mounts, "/usr/lib", .{ .id = 101, .device = root.device }, &.{guarded}));
    try std.testing.expectError(error.InvalidPath, checkCandidateGrant(arena, mounts, "/usr/bin", root, &.{guarded}));
    try checkCandidateGrant(arena, mounts, "/usr/lib64", root, &.{guarded});
}

test "sandbox: checks Linux private mount backing roots and rejects guarded child mounts" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const table =
        \\100 99 8:1 / / rw shared:1 - ext4 /dev/vda rw
        \\101 100 0:33 / /tmp rw - tmpfs tmpfs rw
        \\102 100 8:1 /home/ordinary\040project /mnt/project rw - ext4 /dev/vda rw
        \\103 100 8:1 /home/ordinary\040project /mnt/grant rw - ext4 /dev/vda rw
    ++ "\n";
    const mounts = try parseLinuxMountInfo(arena, table);
    const home = MountIdentity{ .id = 100, .device = (@as(u64, 8) << 32) | 1 };
    const tmp = MountIdentity{ .id = 101, .device = 33 };
    const source = try backingPath(arena, mounts, "/home/ordinary project", home, true);
    const harness = try backingPath(arena, mounts, "/tmp", tmp, true);
    const sibling = try backingPath(arena, mounts, "/home/harness", home, true);
    try std.testing.expectEqualStrings("/home/ordinary project", source.path);
    try std.testing.expectEqualStrings("/", harness.path);
    try std.testing.expect(!source.overlaps(harness));
    try std.testing.expect(!source.overlaps(sibling));
    const alias = try backingPath(arena, mounts, "/mnt/project", .{ .id = 102, .device = home.device }, true);
    try std.testing.expect(source.overlaps(alias));
    try std.testing.expectError(error.InvalidPath, backingPath(arena, mounts, "/mnt/project", home, true));
    try std.testing.expectError(error.InvalidPath, checkGrantBacking(arena, mounts, "/mnt/grant/logs", .{ .id = 103, .device = home.device }, &.{source}));
    try checkGrantBacking(arena, mounts, "/tmp/claude", tmp, &.{ source, sibling });
    try std.testing.expectError(error.InvalidPath, parseLinuxMountInfo(arena, "104 101 0:35 / /tmp/nested\\123 rw - tmpfs tmpfs rw\n"));
    const with_overlay = try parseLinuxMountInfo(arena, table ++ "104 101 0:35 / /tmp/layered rw - overlay overlay rw\n");
    try std.testing.expectError(error.InvalidPath, backingPath(arena, with_overlay, "/tmp/layered", .{ .id = 104, .device = 35 }, true));
    const with_child = try parseLinuxMountInfo(arena, table ++ "104 101 0:35 / /tmp/nested rw - tmpfs tmpfs rw\n");
    try std.testing.expectError(error.InvalidPath, backingPath(arena, with_child, "/tmp", tmp, true));
    const nested_alias = try parseLinuxMountInfo(arena, table ++ "104 101 8:1 /home/ordinary\\040project /tmp/nested rw - ext4 /dev/vda rw\n");
    try std.testing.expectError(error.InvalidPath, checkGrantBacking(arena, nested_alias, "/tmp", tmp, &.{source}));
}

pub fn runCallbackAuthority(a: Allocator, port: u16) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "127.0.0.1:{d}", .{port});
}

fn buildCandidate(io: std.Io, a: Allocator, input: Input, candidate: Candidate, scratch: []const u8, domains: []const []const u8) !Settings {
    if (!input.read_only_worktree or input.run_callback_port == null or input.agent_egress.len == 0) return error.InvalidPath;
    var readable: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ candidate.adapter, candidate.mcp_stdio, candidate.seccomp }) |path| {
        const canonical = IoDir.realPathFileAbsoluteAlloc(io, path, a) catch return error.InvalidPath;
        const stat = IoDir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return error.InvalidPath;
        if (!std.mem.eql(u8, path, canonical) or stat.kind != .file or stat.permissions.toMode() & 0o022 != 0) return error.InvalidPath;
        IoDir.accessAbsolute(io, path, .{ .execute = true }) catch return error.InvalidPath;
        try appendUnique(a, &readable, path);
    }
    for (candidate_system_paths) |path| {
        const canonical = IoDir.realPathFileAbsoluteAlloc(io, path, a) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return error.InvalidPath,
        };
        for (candidate_system_paths) |system| {
            if (std.mem.eql(u8, canonical, system)) break;
        } else return error.InvalidPath;
        try appendUnique(a, &readable, canonical);
    }
    try validateCandidateMounts(a, io, readable.items, candidate.protected_paths);
    try readable.appendSlice(a, &.{ input.run_dir, input.worktree, input.git_worktree_dir });
    return .{
        .network = .{ .allowedDomains = domains },
        .filesystem = .{
            .denyRead = try literalEntries(a, &.{ "/", "/sys" }),
            .allowRead = try literalEntries(a, readable.items),
            .allowWrite = try literalEntries(a, &.{scratch}),
            .denyWrite = if (input.scratch_has_marker)
                try literalEntries(a, &.{try std.fs.path.join(a, &.{ scratch, launch_artifacts.marker_name })})
            else
                &.{},
        },
        .enableWeakerNetworkIsolation = false,
        .seccomp = .{ .applyPath = candidate.seccomp },
        .credentials = .{ .files = &.{
            .{ .path = "/tmp/claude", .mode = "deny" },
            .{ .path = "/private/tmp/claude", .mode = "deny" },
        } },
    };
}

pub fn build(io: std.Io, a: Allocator, input: Input) (Allocator.Error || error{InvalidPath})!Settings {
    if (input.account_home != null and (input.codex_home != null or input.agent_state_write.len != 0)) return error.InvalidPath;
    _ = try validatePath(a, io, input.run_dir);
    _ = try validatePath(a, io, input.worktree);
    _ = try validatePath(a, io, input.git_common_dir);
    _ = try validatePath(a, io, input.git_worktree_dir);
    _ = try validatePath(a, io, input.user_home);
    _ = try validatePath(a, io, input.harness_home);
    if (input.account_home) |path| {
        const canonical = try validatePath(a, io, path);
        if (!std.mem.eql(u8, path, canonical)) return error.InvalidPath;
    }
    for ([_][]const u8{ input.run_dir, input.worktree, input.git_common_dir, input.git_worktree_dir, input.user_home, input.harness_home }) |path| {
        const canonical = try validatePath(a, io, path);
        if (!std.mem.eql(u8, path, canonical)) return error.InvalidPath;
    }
    const private_layout = if (input.private_checkout_ready) |ready| try validatePrivateCheckout(a, io, input, ready) else null;
    var allowed_domains: std.ArrayList([]const u8) = .empty;
    for (input.agent_egress) |domain| try appendUnique(a, &allowed_domains, domain);
    if (input.candidate == null) for (dev_domains) |domain| try appendUnique(a, &allowed_domains, domain);
    if (input.run_callback_port) |port| {
        if (private_layout == null or port == 0) return error.InvalidPath;
        try appendUnique(a, &allowed_domains, try runCallbackAuthority(a, port));
    }

    var allow_write: std.ArrayList([]const u8) = .empty;
    if (!input.read_only_worktree) {
        try allow_write.append(a, input.worktree);
        if (private_layout != null) {
            // Git creates and renames sibling lock files at the metadata root.
            try allow_write.append(a, input.git_worktree_dir);
        } else {
            try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "objects" }));
            try allow_write.append(a, input.git_worktree_dir);
            try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "refs/heads", input.branch }));
            try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "refs/heads", try std.fmt.allocPrint(a, "{s}.lock", .{input.branch}) }));
            try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "logs/refs/heads", input.branch }));
            try allow_write.append(a, try std.fs.path.join(a, &.{ input.git_common_dir, "packed-refs.lock" }));
        }
    }
    if (input.codex_home) |path| {
        const canonical = try validatePath(a, io, path);
        const codex_root = try std.fs.path.join(a, &.{ input.run_dir, "codex-home" });
        if (!std.mem.eql(u8, path, canonical) or !std.mem.eql(u8, path, codex_root)) return error.InvalidPath;
        try allow_write.append(a, path);
    }
    for (input.agent_state_write) |path| {
        const expanded = try expandPath(a, input.user_home, path);
        const canonical = try validatePath(a, io, expanded);
        const claude_scratch = std.mem.eql(u8, input.agent_id, "claude") and
            (std.mem.eql(u8, expanded, try std.fmt.allocPrint(a, "/private/tmp/claude-{d}", .{std.c.getuid()})) or std.mem.eql(u8, expanded, "/private/tmp/claude-*-cwd"));
        if (!std.mem.eql(u8, canonical, expanded) or (!pathInside(expanded, input.user_home) and !claude_scratch) or std.mem.eql(u8, expanded, input.user_home)) return error.InvalidPath;
        const relative = std.fs.path.relativeAlloc(a, "/", null, input.user_home, expanded) catch return error.InvalidPath;
        const agent_root: ?[]const u8 = if (std.mem.eql(u8, input.agent_id, "claude")) ".claude" else if (std.mem.eql(u8, input.agent_id, "codex")) ".codex" else if (std.mem.eql(u8, input.agent_id, "gemini") or std.mem.eql(u8, input.agent_id, "agy")) ".gemini" else if (std.mem.eql(u8, input.agent_id, "copilot")) ".copilot" else if (std.mem.eql(u8, input.agent_id, "junie")) ".junie" else if (std.mem.eql(u8, input.agent_id, "cursor")) ".cursor" else null;
        const owned = if (agent_root) |prefix| pathInside(relative, prefix) else false;
        if (!owned and !claude_scratch) return error.InvalidPath;
        try appendUnique(a, &allow_write, canonical);
    }
    const temp_path = if (private_layout != null)
        try std.fs.path.join(a, &.{ input.harness_home, "run-scratch", std.fs.path.basename(input.run_dir) })
    else
        try std.fs.path.join(a, &.{ input.run_dir, "tmp" });
    if (private_layout != null) {
        try rejectSymlinkComponents(a, io, temp_path);
        if ((IoDir.cwd().statFile(io, temp_path, .{ .follow_symlinks = false }) catch return error.InvalidPath).kind != .directory) return error.InvalidPath;
    }
    try allow_write.append(a, temp_path);
    for (allow_write.items) |*path| path.* = try validatePath(a, io, path.*);
    try validate(a, input, allow_write.items);
    if (input.candidate) |candidate| {
        if (private_layout == null or allow_write.items.len != 1) return error.InvalidPath;
        return buildCandidate(io, a, input, candidate, temp_path, allowed_domains.items);
    }

    var deny_read: std.ArrayList([]const u8) = .empty;
    try appendPaths(a, &deny_read, input.user_home, &.{ ".ssh", ".aws", ".config/gh", ".gnupg", ".netrc", ".docker/config.json", ".kube" });
    try appendPaths(a, &deny_read, input.harness_home, &.{ "secret", "runs", "worktrees", "memory", "scratch-checkouts", "accounts" });
    if (private_layout != null) try appendPaths(a, &deny_read, input.harness_home, &.{ "private-git", "run-scratch" });
    const gemini_credentials = [_][]const u8{ ".gemini/oauth_creds.json", ".gemini/google_accounts.json", ".gemini/jetski-standalone-oauth-token", ".gemini/antigravity-cli/antigravity-oauth-token" };
    const copilot_credentials = [_][]const u8{ ".config/github-copilot/oauth.json", ".config/github-copilot/apps.json", ".config/github-copilot/auth.db", ".copilot/config.json" };
    const agent = input.agent_id;
    if (input.account_home != null or !std.mem.eql(u8, agent, "claude")) try deny_read.append(a, try std.fs.path.join(a, &.{ input.user_home, ".claude/.credentials.json" }));
    if (input.account_home != null or !std.mem.eql(u8, agent, "codex")) try deny_read.append(a, try std.fs.path.join(a, &.{ input.user_home, ".codex/auth.json" }));
    if (input.account_home != null or !std.mem.eql(u8, agent, "copilot")) try appendPaths(a, &deny_read, input.user_home, &copilot_credentials);
    if (input.account_home != null or (!std.mem.eql(u8, agent, "gemini") and !std.mem.eql(u8, agent, "agy"))) try appendPaths(a, &deny_read, input.user_home, &gemini_credentials);

    var deny_write: std.ArrayList([]const u8) = .empty;
    if (private_layout) |layout| {
        if (input.scratch_has_marker) try appendPaths(a, &deny_write, temp_path, &.{launch_artifacts.marker_name});
        try deny_write.appendSlice(a, &.{ std.fs.path.dirname(input.git_common_dir).?, input.git_common_dir, layout.controls_path });
        try appendPaths(a, &deny_write, layout.private_git_dir, &.{ "config", "commondir", "gitdir", "shallow" });
        try appendPaths(a, &deny_write, layout.private_git_dir, &private_checkout.linux_git_guard_files);
        try appendPaths(a, &deny_write, layout.private_git_dir, &private_checkout.linux_git_guard_directories);
        try appendPaths(a, &deny_write, input.worktree, &private_checkout.linux_checkout_guard_dirs);
    } else {
        try appendPaths(a, &deny_write, input.git_common_dir, &.{ "hooks", "config", "modules" });
        try appendPaths(a, &deny_write, input.git_worktree_dir, &.{ "commondir", "gitdir", "config.worktree" });
    }
    try deny_write.append(a, try std.fs.path.join(a, &.{ input.worktree, ".git" }));
    try appendPaths(a, &deny_write, input.worktree, &.{ ".claude", ".codex", ".mcp.json" });
    if (input.codex_home) |path| try appendPaths(a, &deny_write, path, &.{ "rules", "config.toml" });
    const claude_home = try std.fs.path.join(a, &.{ input.user_home, ".claude" });
    try appendPaths(a, &deny_write, claude_home, &.{ "settings.json", "settings.local.json", "hooks", "plugins", "agents", "commands", "skills", "output-styles", "CLAUDE.md", "rules", "shell-snapshots" });
    try appendPaths(a, &deny_write, input.user_home, &.{ ".claude.json", ".codex/config.toml", ".codex/rules", ".codex/hooks.json" });
    try appendPaths(a, &deny_write, input.user_home, &.{
        ".gemini/settings.json",           ".gemini/GEMINI.md",                   ".gemini/skills",                        ".gemini/extensions",          ".gemini/hooks",
        ".gemini/config",                  ".gemini/trustedFolders.json",         ".gemini/.env",                          ".gemini/bin",                 ".gemini/antigravity/mcp_config.json",
        ".gemini/antigravity/bin",         ".gemini/antigravity/builtin",         ".gemini/antigravity-cli/settings.json", ".gemini/antigravity-cli/mcp", ".gemini/antigravity-cli/bin",
        ".gemini/antigravity-cli/builtin", ".gemini/antigravity-cli/plugin_data", ".gemini/antigravity-acp/settings.json", ".copilot/mcp-config.json",    ".copilot/mcp.json",
        ".copilot/extensions",             ".copilot/installed-plugins",          ".copilot/agents",                       ".cursor/mcp.json",            ".cursor/hooks.json",
        ".cursor/extensions",              ".cursor/rules",                       ".cursor/commands",                      ".junie/mcp",
    });
    var real_deny_read: std.ArrayList([]const u8) = .empty;
    for (deny_read.items) |path| try appendRealPaths(io, a, &real_deny_read, path);
    var real_deny_write: std.ArrayList([]const u8) = .empty;
    for (deny_write.items) |path| try appendRealPaths(io, a, &real_deny_write, path);
    const deny_read_entries = try literalEntries(a, real_deny_read.items);
    const deny_read_patterns = try a.realloc(deny_read_entries, deny_read_entries.len + 2);
    const db_pattern = try std.fmt.allocPrint(a, "{s}/harness.db*", .{try escapedGlobPrefix(a, input.harness_home)});
    const secrets_pattern = try std.fmt.allocPrint(a, "{s}/secrets.*", .{try escapedGlobPrefix(a, input.harness_home)});
    deny_read_patterns[deny_read_entries.len] = .{ .path = db_pattern, .kind = .pattern };
    deny_read_patterns[deny_read_entries.len + 1] = .{ .path = secrets_pattern, .kind = .pattern };
    const allow_write_entries = try a.alloc(PathEntry, allow_write.items.len);
    for (allow_write.items, 0..) |path, i| allow_write_entries[i] = .{
        .path = path,
        .kind = if (std.mem.eql(u8, path, "/private/tmp/claude-*-cwd")) .pattern else .literal,
    };
    const allow_read = try literalEntries(a, if (private_layout != null)
        &.{ input.run_dir, input.worktree, input.git_worktree_dir, temp_path }
    else
        &.{ input.run_dir, input.worktree });

    return .{
        .network = .{ .allowedDomains = allowed_domains.items },
        .filesystem = .{
            .denyRead = deny_read_patterns,
            .allowRead = allow_read,
            .allowWrite = allow_write_entries,
            .denyWrite = try literalEntries(a, real_deny_write.items),
        },
        .enableWeakerNetworkIsolation = input.weaker_network_isolation,
    };
}

pub fn jsonAlloc(a: Allocator, settings: Settings) ![]u8 {
    const plain = try std.json.Stringify.valueAlloc(a, settings, .{ .emit_null_optional_fields = false });
    var parsed = try std.json.parseFromSlice(std.json.Value, a, plain, .{ .allocate = .alloc_always });
    const filesystem = parsed.value.object.getPtr("filesystem").?;
    for ([_][]const u8{ "denyRead", "allowRead", "allowWrite", "denyWrite" }) |field| {
        const paths = filesystem.object.getPtr(field).?;
        for (paths.array.items) |*entry| {
            const path = entry.object.get("path").?.string;
            const kind = std.meta.stringToEnum(PathKind, entry.object.get("kind").?.string).?;
            if (kind == .pattern) entry.* = .{ .string = path } else {
                entry.* = .{ .object = .empty };
                try entry.object.put(a, "path", .{ .string = path });
                try entry.object.put(a, "literal", .{ .bool = true });
            }
        }
    }
    return std.json.Stringify.valueAlloc(a, parsed.value, .{ .whitespace = .indent_2 });
}

test "sandbox: worktree commit writes only the narrow git metadata allowlist" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings = try build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "codex",
        .agent_egress = &.{"chatgpt.com"},
        .agent_state_write = &.{"~/.codex"},
    });
    try std.testing.expectEqualStrings("/repo/.git/objects", settings.filesystem.allowWrite[1].path);
    try std.testing.expectEqualStrings("/repo/.git/worktrees/run-1", settings.filesystem.allowWrite[2].path);
    try std.testing.expectEqualStrings("/repo/.git/refs/heads/harness/run-1", settings.filesystem.allowWrite[3].path);
    try std.testing.expectEqualStrings("/repo/.git/refs/heads/harness/run-1.lock", settings.filesystem.allowWrite[4].path);
    try std.testing.expectEqualStrings("/repo/.git/logs/refs/heads/harness/run-1", settings.filesystem.allowWrite[5].path);
    try std.testing.expectEqualStrings("/repo/.git/packed-refs.lock", settings.filesystem.allowWrite[6].path);
    try std.testing.expectEqualStrings("/Users/a/.codex", settings.filesystem.allowWrite[7].path);
    try std.testing.expectEqualStrings("/repo/.git/config", settings.filesystem.denyWrite[1].path);
    try std.testing.expectEqualStrings("/repo/.git/worktrees/run-1/commondir", settings.filesystem.denyWrite[3].path);
    try std.testing.expectEqualStrings("chatgpt.com", settings.network.allowedDomains[0]);
}

test "sandbox: refuses paths that could expose a home or harness directory" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.InvalidPath, build(std.testing.io, arena_state.allocator(), .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/Users/a",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "codex",
    }));
}

test "sandbox: read-only run has no worktree or git write access" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const settings = try build(std.testing.io, arena_state.allocator(), .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "codex",
        .read_only_worktree = true,
    });
    try std.testing.expectEqual(@as(usize, 1), settings.filesystem.allowWrite.len);
    try std.testing.expectEqualStrings("/harness/runs/run-1/tmp", settings.filesystem.allowWrite[0].path);
}

test "sandbox: derived paths are emitted as literal grants" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const settings = try build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "codex",
        .agent_state_write = &.{"~/.codex/[ab]"},
    });
    const json = try jsonAlloc(arena, settings);
    try std.testing.expect(std.mem.find(u8, json, "/Users/a/.codex/[ab]") != null);
    var parsed = try std.json.parseFromSlice(std.json.Value, arena, json, .{});
    const allow_write = parsed.value.object.get("filesystem").?.object.get("allowWrite").?.array;
    var found = false;
    for (allow_write.items) |entry| {
        if (std.mem.eql(u8, entry.object.get("path").?.string, "/Users/a/.codex/[ab]")) {
            found = true;
            try std.testing.expectEqual(true, entry.object.get("literal").?.bool);
        }
    }
    try std.testing.expect(found);
    try std.testing.expect(std.mem.find(u8, json, "\"/harness/harness.db*\"") != null);
    try std.testing.expect(std.mem.find(u8, json, "\"literal\": false") == null);
}

test "sandbox: refuses grants that contain a protected harness root" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.InvalidPath, build(std.testing.io, arena_state.allocator(), .{
        .run_dir = "/Users/a/.claude/harness/runs/run-1",
        .worktree = "/Users/a/.claude/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/Users/a/.claude/harness",
        .agent_id = "claude",
        .agent_state_write = &.{"~/.claude"},
    }));
}

test "sandbox: supports isolated Codex home and only the Claude scratch paths" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const codex_home = "/harness/runs/run-1/codex-home";
    const codex = try build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .codex_home = codex_home,
        .agent_id = "codex",
    });
    try std.testing.expect(containsPath(codex.filesystem.allowWrite, codex_home));
    try std.testing.expect(containsPath(codex.filesystem.denyWrite, "/harness/runs/run-1/codex-home/config.toml"));
    try std.testing.expectError(error.InvalidPath, build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .codex_home = "/Users/a/.codex",
        .agent_id = "codex",
    }));
    const claude = try build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "claude",
        .agent_state_write = &.{ "~/.claude", "/private/tmp/claude-<uid>", "/private/tmp/claude-*-cwd" },
    });
    var scratch_pattern_found = false;
    for (claude.filesystem.allowWrite) |entry| if (std.mem.eql(u8, entry.path, "/private/tmp/claude-*-cwd")) {
        scratch_pattern_found = true;
        try std.testing.expectEqual(PathKind.pattern, entry.kind);
    };
    try std.testing.expect(scratch_pattern_found);
    try std.testing.expectError(error.InvalidPath, build(std.testing.io, arena, .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "claude",
        .agent_state_write = &.{ "/private/tmp/claude-elsewhere", "/private/tmp/claude-*-cwd" },
    }));
}

test "sandbox: path validation rejects dangling and looping symlinks" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.symLink(testing.io, "missing-target", "dangling", .{});
    try tmp.dir.symLink(testing.io, "loop", "loop", .{});
    try std.testing.expectError(error.InvalidPath, validatePath(arena, testing.io, try std.fs.path.join(arena, &.{ root, "dangling/child" })));
    try std.testing.expectError(error.InvalidPath, validatePath(arena, testing.io, try std.fs.path.join(arena, &.{ root, "loop/child" })));
}

test "sandbox: credentials remain private except for the selected agent" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base: Input = .{
        .run_dir = "/harness/runs/run-1",
        .worktree = "/harness/worktrees/run-1",
        .git_common_dir = "/repo/.git",
        .git_worktree_dir = "/repo/.git/worktrees/run-1",
        .branch = "harness/run-1",
        .user_home = "/Users/a",
        .harness_home = "/harness",
        .agent_id = "gemini",
    };
    const gemini = try build(std.testing.io, arena, base);
    const oauth_path = "/Users/a/.gemini/oauth_creds.json";
    try std.testing.expect(!containsPath(gemini.filesystem.denyRead, oauth_path));
    var agy_input = base;
    agy_input.agent_id = "agy";
    const agy = try build(std.testing.io, arena, agy_input);
    try std.testing.expect(!containsPath(agy.filesystem.denyRead, oauth_path));
    var copilot_input = base;
    copilot_input.agent_id = "copilot";
    const copilot = try build(std.testing.io, arena, copilot_input);
    try std.testing.expect(!containsPath(copilot.filesystem.denyRead, "/Users/a/.config/github-copilot/oauth.json"));
    try std.testing.expect(containsPath(copilot.filesystem.denyRead, oauth_path));
    var account_input = base;
    account_input.account_home = "/Users/a/.harness/accounts/extra";
    const account = try build(std.testing.io, arena, account_input);
    try std.testing.expect(containsPath(account.filesystem.denyRead, oauth_path));
}

fn containsPath(paths: []const PathEntry, wanted: []const u8) bool {
    for (paths) |entry| if (std.mem.eql(u8, entry.path, wanted)) return true;
    return false;
}

fn linuxCanaryCheckout(arena: Allocator, io: std.Io, root: []const u8, input: Input, owner_id: []const u8) !Input {
    const gpa = std.testing.allocator;
    const source = std.fs.path.dirname(input.git_common_dir).?;
    const tooling = try std.fs.path.join(arena, &.{ root, "tooling" });
    const template = try std.fs.path.join(arena, &.{ tooling, "template" });
    const scratch = try std.fs.path.join(arena, &.{ input.harness_home, "run-scratch", std.fs.path.basename(input.run_dir) });
    try IoDir.cwd().createDirPath(io, template);
    try IoDir.cwd().createDirPath(io, scratch);
    const executable = try IoDir.realPathFileAbsoluteAlloc(io, "/usr/bin/git", arena);
    const exec_path_result = try std.process.run(arena, io, .{ .argv = &.{ executable, "--exec-path" } });
    try std.testing.expectEqual(@as(i32, 0), exec_path_result.term.exited);
    const exec_path = try IoDir.realPathFileAbsoluteAlloc(io, std.mem.trimEnd(u8, exec_path_result.stdout, "\r\n"), arena);
    const context: private_checkout.FilesystemContextInput = .{
        .canonical_home = input.harness_home,
        .source_worktree = source,
        .source_git_dir = input.git_common_dir,
        .protected_roots = &.{input.user_home},
        .owner_id = owner_id,
        .trusted_git = .{ .executable = executable, .upload_pack = executable, .exec_path = exec_path, .home = tooling, .xdg_config_home = tooling, .temp_dir = tooling, .template_dir = template },
    };
    const proposal = switch (try private_checkout.proposeLinuxOwnerWithSourceLockHeld(arena, gpa, io, context)) {
        .proposed => |proposed| proposed.owner,
        .failed => |failure| return failure.cause,
    };
    const checkout_owners = @import("../runtimes/checkout_owners.zig");
    const fixture = try @import("../auth/fixture.zig").Fixture.create(gpa, io);
    defer fixture.destroy();
    const owner = try checkout_owners.createOwner(fixture.db, arena, proposal, 1);
    const prepared = try private_checkout.prepareLinuxOwned(gpa, io, context, owner);
    try std.testing.expect(prepared == .prepared and prepared.prepared == .created);
    const saved = try checkout_owners.markReady(fixture.db, arena, owner, 2);
    const ready = switch (try private_checkout.requireLinuxSandboxReady(arena, gpa, io, context, saved)) {
        .ready => |ready| ready,
        .failed => |failure| return failure.cause,
    };
    var result = input;
    result.worktree = ready.layout.checkout_path;
    result.git_worktree_dir = ready.layout.private_git_dir;
    result.branch = saved.branch;
    result.private_checkout_ready = ready;
    return result;
}

test "sandbox: srt blocks harness secret and outside writes while a worktree commit succeeds" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const temp_root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ temp_root, "fixture[*]?" });
    try tmp.dir.createDirPath(testing.io, "fixture[*]?/repo");
    try tmp.dir.createDirPath(testing.io, "fixture[*]?/harness/runs/01930000-0000-7000-8000-000000000003");
    try tmp.dir.createDirPath(testing.io, "fixture[*]?/user");
    try tmp.dir.createDirPath(testing.io, "fixture[*]?/outside-credentials");
    const repo = try std.fs.path.join(arena, &.{ root, "repo" });
    const home = try std.fs.path.join(arena, &.{ root, "harness" });
    const user_home = try std.fs.path.join(arena, &.{ root, "user" });
    const run_id = "01930000-0000-7000-8000-000000000003";
    const run_dir = try std.fs.path.join(arena, &.{ home, "runs", run_id });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixture[*]?/harness/secret", .data = "never-visible" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixture[*]?/harness/harness.db-wal", .data = "database-secret" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixture[*]?/outside-credentials/id_rsa", .data = "symlink-secret" });
    try tmp.dir.symLink(testing.io, try std.fs.path.join(arena, &.{ root, "outside-credentials" }), "fixture[*]?/user/.ssh", .{});
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", testing.environ.getPosix("PATH") orelse return error.MissingPath);
    try env.put("HOME", user_home);
    const init = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", repo, "init", "-q", "-b", "main" }, .environ_map = &env });
    try testing.expectEqual(@as(i32, 0), init.term.exited);
    const seed = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "--allow-empty", "-q", "-m", "seed" }, .environ_map = &env });
    try testing.expectEqual(@as(i32, 0), seed.term.exited);
    const private = builtin.os.tag == .linux;
    const source_git = try std.fs.path.join(arena, &.{ repo, ".git" });
    var legacy: ?worktree_mod.Worktree = null;
    defer if (legacy) |*tree| tree.deinit();
    const input: Input = checkout: {
        const common: Input = .{
            .run_dir = run_dir,
            .worktree = repo,
            .git_common_dir = source_git,
            .git_worktree_dir = source_git,
            .branch = "main",
            .user_home = user_home,
            .harness_home = home,
            .agent_id = "codex",
        };
        if (private) break :checkout try linuxCanaryCheckout(arena, testing.io, root, common, run_id);
        legacy = try worktree_mod.create(testing.allocator, testing.io, arena, &env, repo, home, run_id);
        const tree = legacy.?;
        var linked = common;
        linked.worktree = tree.path;
        linked.git_common_dir = tree.common_dir;
        linked.git_worktree_dir = tree.admin_dir;
        linked.branch = tree.branch;
        break :checkout linked;
    };
    const source_refs = if (private) refs: {
        const refs = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", repo, "show-ref" }, .environ_map = &env });
        try testing.expectEqual(@as(i32, 0), refs.term.exited);
        break :refs refs.stdout;
    } else "";
    const cwd = try std.process.currentPathAlloc(testing.io, arena);
    const srt = try std.fs.path.join(arena, &.{ cwd, "../code/node_modules/.bin/srt" });
    const settings = try build(testing.io, arena, input);
    if (private) for (settings.filesystem.allowWrite) |entry| {
        try testing.expect(!private_checkout.overlaps(entry.path, source_git));
    };
    const json = try jsonAlloc(arena, settings);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "fixture[*]?/harness/runs/01930000-0000-7000-8000-000000000003/srt.json", .data = json });
    const settings_path = try std.fs.path.join(arena, &.{ run_dir, "srt.json" });
    const outside_path = try std.fs.path.join(arena, &.{ root, "outside-write" });
    const allowed_read_path = try std.fs.path.join(arena, &.{ input.worktree, "positive-read" });
    try IoDir.cwd().writeFile(testing.io, .{ .sub_path = allowed_read_path, .data = "sandbox-canary" });
    const allowed_read = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "cat", allowed_read_path },
        .cwd = .{ .path = input.worktree },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    if (allowed_read.term != .exited or allowed_read.term.exited != 0) std.log.err("srt allowed read failed: {s} {s}", .{ allowed_read.stdout, allowed_read.stderr });
    try testing.expectEqual(@as(i32, 0), allowed_read.term.exited);
    try testing.expectEqualStrings("sandbox-canary", allowed_read.stdout);
    const allowed_write_path = try std.fs.path.join(arena, &.{ input.worktree, "positive-write" });
    const allowed_write = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "touch", allowed_write_path },
        .cwd = .{ .path = input.worktree },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    if (allowed_write.term != .exited or allowed_write.term.exited != 0) std.log.err("srt allowed write failed: {s} {s}", .{ allowed_write.stdout, allowed_write.stderr });
    try testing.expectEqual(@as(i32, 0), allowed_write.term.exited);
    _ = try IoDir.cwd().statFile(testing.io, allowed_write_path, .{});
    const denied_read_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "cat", try std.fs.path.join(arena, &.{ home, "secret" }) },
        .cwd = .{ .path = input.worktree },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    try testing.expect(denied_read_result.term == .exited);
    try testing.expect(std.mem.find(u8, denied_read_result.stdout, "never-visible") == null);
    const denied_database_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "cat", try std.fs.path.join(arena, &.{ home, "harness.db-wal" }) },
        .cwd = .{ .path = input.worktree },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    try testing.expect(denied_database_result.term == .exited);
    try testing.expect(std.mem.find(u8, denied_database_result.stdout, "database-secret") == null);
    const denied_symlink_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "cat", try std.fs.path.join(arena, &.{ root, "outside-credentials/id_rsa" }) },
        .cwd = .{ .path = input.worktree },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    try testing.expect(denied_symlink_result.term == .exited);
    try testing.expect(std.mem.find(u8, denied_symlink_result.stdout, "symlink-secret") == null);
    const denied_write_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "touch", outside_path },
        .cwd = .{ .path = input.worktree },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    try testing.expect(denied_write_result.term == .exited);
    try testing.expectError(error.FileNotFound, std.Io.Dir.openFileAbsolute(testing.io, outside_path, .{}));
    const commit = "printf x > f && git add f && git -c user.name=t -c user.email=t@t commit -q -m run";
    const commit_result = try std.process.run(arena, testing.io, .{
        .argv = &.{ srt, "-s", settings_path, "--", "/bin/sh", "-c", commit },
        .cwd = .{ .path = input.worktree },
        .environ_map = &env,
        .stdout_limit = .limited(1024),
        .stderr_limit = .limited(4096),
    });
    if (commit_result.term != .exited or commit_result.term.exited != 0) std.log.err("srt commit failed: {s} {s}", .{ commit_result.stdout, commit_result.stderr });
    try testing.expectEqual(@as(i32, 0), commit_result.term.exited);
    const run_tip = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", if (private) input.worktree else repo, "rev-parse", input.branch }, .environ_map = &env });
    const main_tip = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", repo, "rev-parse", "main" }, .environ_map = &env });
    try testing.expectEqual(@as(i32, 0), run_tip.term.exited);
    try testing.expectEqual(@as(i32, 0), main_tip.term.exited);
    const run_hash = std.mem.trim(u8, run_tip.stdout, "\r\n");
    const main_hash = std.mem.trim(u8, main_tip.stdout, "\r\n");
    const worktree_tip = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", input.worktree, "rev-parse", "HEAD" }, .environ_map = &env });
    try testing.expectEqual(@as(i32, 0), worktree_tip.term.exited);
    const worktree_hash = std.mem.trim(u8, worktree_tip.stdout, "\r\n");
    try testing.expectEqual(@as(usize, 40), run_hash.len);
    try testing.expectEqual(@as(usize, 40), main_hash.len);
    try testing.expectEqual(@as(usize, 40), worktree_hash.len);
    for (run_hash) |c| try testing.expect(std.ascii.isHex(c));
    for (main_hash) |c| try testing.expect(std.ascii.isHex(c));
    for (worktree_hash) |c| try testing.expect(std.ascii.isHex(c));
    const base = if (private) input.private_checkout_ready.?.owner.baseOid else legacy.?.base;
    try testing.expectEqualStrings(base, main_hash);
    try testing.expect(!std.mem.eql(u8, run_hash, base));
    try testing.expectEqualStrings(run_hash, worktree_hash);
    if (private) {
        const refs_after = try std.process.run(arena, testing.io, .{ .argv = &.{ "git", "-C", repo, "show-ref" }, .environ_map = &env });
        try testing.expectEqual(@as(i32, 0), refs_after.term.exited);
        try testing.expectEqualStrings(source_refs, refs_after.stdout);
    }
}
