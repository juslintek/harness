const std = @import("std");
const db_command = @import("db/command.zig");
const http_boot = @import("http/boot.zig");
const guard_eval = @import("guard/eval.zig");
const enroll = @import("auth/enroll.zig");
const mcp_server = @import("mcp/server.zig");

pub const Command = enum {
    version,
    licenses,
    @"selfupdate-verify",
    @"embedded-update",
    swap,
    serve,
    migrate,
    enroll,
    @"mcp-stdio",
    @"guard-eval",
    @"__registry-fetch",
    @"__oidc-fetch",
    @"__smtp-send",
    @"__web-push-send",
    @"__federation-pair-post",
    @"__federation-feed-get",
    @"__federation-lease-post",
};

const usage = "usage: harness <serve|migrate|enroll|mcp-stdio|guard-eval [--json]|licenses|version --json>\n";

/// Agents get HARNESS_RUN_TOKEN and run under srt (SANDBOX_RUNTIME=1). The only binary meant to run
/// there is harness-hook; a copy of this one must not serve, migrate or enroll from inside.
fn inAgentSandbox(env: *const std.process.Environ.Map) bool {
    return env.get("HARNESS_RUN_TOKEN") != null or env.get("SANDBOX_RUNTIME") != null;
}

pub fn main(init: std.process.Init) u8 {
    if (inAgentSandbox(init.environ_map)) {
        std.debug.print("harness: refusing to run inside an agent sandbox\n", .{});
        return 2;
    }
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 1;
    if (args.len < 2) {
        std.debug.print(usage, .{});
        return 2;
    }
    const command = std.meta.stringToEnum(Command, args[1]) orelse {
        std.debug.print("unknown command: {s}\n{s}", .{ args[1], usage });
        return 2;
    };
    return switch (command) {
        .licenses => {
            var buffer: [4096]u8 = undefined;
            var out = std.Io.File.stdout().writer(init.io, &buffer);
            out.interface.writeAll(@embedFile("native-notices.txt")) catch return 1;
            out.interface.flush() catch return 1;
            return 0;
        },
        .version => @import("selfupdate/version.zig").run(init),
        .@"selfupdate-verify" => @import("selfupdate/verify.zig").run(init),
        .@"embedded-update" => @import("selfupdate/embedded_supervisor.zig").command(init, args[2..]),
        .swap => @import("selfupdate/swap.zig").run(init),
        .migrate => db_command.run(init),
        .serve => http_boot.serve(init),
        .@"guard-eval" => guard_eval.run(init),
        .enroll => enroll.run(init),
        .@"mcp-stdio" => mcp_server.runStdio(init),
        .@"__registry-fetch" => if (args.len == 2) @import("router/registry.zig").fetchCommand(init) else 2,
        .@"__oidc-fetch" => if (args.len == 2) @import("auth/oidc_transport.zig").fetchCommand(init) else 2,
        .@"__smtp-send" => if (args.len == 2) @import("notify/smtp_worker.zig").sendCommand(init) else 2,
        .@"__web-push-send" => if (args.len == 2) @import("notify/web_push_transport.zig").sendCommand(init) else 2,
        .@"__federation-pair-post" => if (args.len == 2) @import("federation/pair_transport.zig").postCommand(init) else 2,
        .@"__federation-feed-get" => if (args.len == 2) @import("federation/pair_transport.zig").getCommand(init) else 2,
        .@"__federation-lease-post" => if (args.len == 2) @import("federation/pair_transport.zig").leaseCommand(init) else 2,
    };
}

fn notImplemented(command: Command) u8 {
    std.debug.print("not implemented: {s}\n", .{@tagName(command)});
    return 2;
}

test "main: agent sandbox markers are detected" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect(!inAgentSandbox(&env));
    try env.put("SANDBOX_RUNTIME", "1");
    try std.testing.expect(inAgentSandbox(&env));
    _ = env.swapRemove("SANDBOX_RUNTIME");
    try env.put("HARNESS_RUN_TOKEN", "t");
    try std.testing.expect(inAgentSandbox(&env));
}

test "main: subcommand names resolve" {
    try std.testing.expectEqual(Command.@"mcp-stdio", std.meta.stringToEnum(Command, "mcp-stdio").?);
    try std.testing.expectEqual(Command.serve, std.meta.stringToEnum(Command, "serve").?);
    try std.testing.expectEqual(Command.@"embedded-update", std.meta.stringToEnum(Command, "embedded-update").?);
    try std.testing.expect(std.meta.stringToEnum(Command, "bogus") == null);
}

test {
    _ = @import("app.zig");
    _ = @import("config.zig");
    _ = @import("ids.zig");
    _ = @import("json.zig");
    _ = @import("parity.zig");
    _ = @import("errors.zig");
    _ = @import("events.zig");
    _ = @import("git.zig");
    _ = @import("db/c.zig");
    _ = @import("db/sqlite.zig");
    _ = @import("db/migrate.zig");
    _ = @import("db/lock.zig");
    _ = @import("db/command.zig");
    _ = @import("health.zig");
    _ = @import("logs/api.zig");
    _ = @import("http/server.zig");
    _ = @import("http/boot.zig");
    _ = @import("http/borrowed_serving_test.zig");
    _ = @import("realtime/hub.zig");
    _ = @import("auth/cbor.zig");
    _ = @import("auth/sessions.zig");
    _ = @import("auth/oauth_request.zig");
    _ = @import("auth/oauth_url.zig");
    _ = @import("auth/oauth_token.zig");
    _ = @import("auth/oauth_consent.zig");
    _ = @import("selfupdate/requests.zig");
    _ = @import("selfupdate/proc.zig");
    _ = @import("selfupdate/version.zig");
    _ = @import("selfupdate/verify.zig");
    _ = @import("selfupdate/snapshot_test.zig");
    _ = @import("selfupdate/build_test.zig");
    _ = @import("selfupdate/recovery_test.zig");
    _ = @import("selfupdate/swap_test.zig");
    _ = @import("selfupdate/pipeline_test.zig");
    _ = @import("selfupdate/request_run.zig");
    _ = @import("selfupdate/control_startup_test.zig");
    _ = @import("selfupdate/update_transport_test.zig");
    _ = @import("selfupdate/embedded_roles_test.zig");
    _ = @import("selfupdate/embedded_roles.zig");
    _ = @import("selfupdate/embedded_supervisor_test.zig");
    _ = @import("selfupdate/embedded_supervisor.zig");
    _ = @import("selfupdate/embedded_source_test.zig");
    _ = @import("selfupdate/embedded_source.zig");
    _ = @import("notify/smtp_worker.zig");
    _ = @import("guard/approval_events.zig");
    _ = @import("tunnel/service.zig");
    _ = @import("auth/home_transfer_controller_test.zig");
    _ = @import("selfupdate/update_wire_test.zig");
    _ = @import("selfupdate/control_db_test.zig");
    _ = @import("selfupdate/git.zig");
    _ = @import("selfupdate/classify_test.zig");
    _ = @import("auth/desktop_requests.zig");
    _ = @import("auth/middleware.zig");
    _ = @import("auth/codes.zig");
    _ = @import("auth/passkeys.zig");
    _ = @import("auth/body.zig");
    _ = @import("auth/enroll.zig");
    _ = @import("auth/mobile_enroll.zig");
    _ = @import("auth/mobile_account.zig");
    _ = @import("notify/email_config.zig");
    _ = @import("notify/chat_email.zig");
    _ = @import("notify/smtp.zig");
    _ = @import("notify/vapid.zig");
    _ = @import("notify/web_push_crypto.zig");
    _ = @import("notify/web_push_transport.zig");
    _ = @import("notify/mobile_routes.zig");
    _ = @import("notify/preferences.zig");
    _ = @import("auth/routes.zig");
    _ = @import("orgs/repo.zig");
    _ = @import("orgs/routes.zig");
    _ = @import("board/repo.zig");
    _ = @import("chat/repo.zig");
    _ = @import("heartbeat/repo.zig");
    _ = @import("heartbeat/admission.zig");
    _ = @import("hiring/rounds.zig");
    _ = @import("runtimes/reviewer_admission.zig");
    _ = @import("runtimes/policy_wake_admission.zig");
    _ = @import("runtimes/wake_linux_test.zig");
    _ = @import("runtimes/process_identity.zig");
    _ = @import("runtimes/run_recovery.zig");
    _ = @import("runtimes/launch_artifacts.zig");
    _ = @import("guard/lexer.zig");
    _ = @import("guard/l1.zig");
    _ = @import("guard/eval.zig");
    _ = @import("guard/approvals.zig");
    _ = @import("guard/l2.zig");
    _ = @import("guard/limits.zig");
    _ = @import("guard/sandbox.zig");
    _ = @import("guard/routes.zig");
    _ = @import("guard/check.zig");
    _ = @import("heartbeat/triggers.zig");
    _ = @import("laya/client.zig");
    _ = @import("laya/task.zig");
    _ = @import("laya/wake.zig");
    _ = @import("memory/lesson_propose.zig");
    _ = @import("memory/lesson_decide.zig");
    _ = @import("memory/lesson_legacy_recovery.zig");
    _ = @import("memory/create_access.zig");
    _ = @import("memory/create_agent_access.zig");
    _ = @import("memory/create_format.zig");
    _ = @import("memory/create_intent.zig");
    _ = @import("memory/index_write.zig");
    _ = @import("memory/link_resolve.zig");
    _ = @import("memory/write_audit.zig");
    _ = @import("memory/vault_write.zig");
    _ = @import("memory/vault_replace.zig");
    _ = @import("memory/update_index.zig");
    _ = @import("memory/update_intent.zig");
    _ = @import("memory/update_format.zig");
    _ = @import("federation/feed_capture.zig");
    _ = @import("deploy/targets.zig");
    _ = @import("deploy/artifact.zig");
    _ = @import("deploy/executor.zig");
    _ = @import("deploy/ssh_transport.zig");
    _ = @import("federation/client.zig");
    _ = @import("federation/copy_lease.zig");
    _ = @import("notify/targets.zig");
    _ = @import("federation/apply_board.zig");
    _ = @import("federation/identity.zig");
    _ = @import("federation/note_routes.zig");
    _ = @import("federation/pair_transport.zig");
    _ = @import("federation/share_runtime_test.zig");
    _ = @import("router/service_test.zig");
    _ = @import("router/registry.zig");
    _ = @import("tracking/estimates.zig");
    _ = @import("mcp/server.zig");
    _ = @import("mcp/discovery_text_test.zig");
    _ = @import("mcp/discovery_tools_test.zig");
    _ = @import("mcp/skill_catalog_test.zig");
    _ = @import("agents/specs.zig");
    _ = @import("runtimes/process.zig");
    _ = @import("runtimes/worktree.zig");
    _ = @import("runtimes/checkout_owners.zig");
    _ = @import("runtimes/private_checkout.zig");
    _ = @import("usage/tail.zig");
    _ = @import("usage/boot.zig");
}
