const std = @import("std");
const httpz = @import("httpz");

pub fn cors(req: *const httpz.Request, res: *httpz.Response) bool {
    const path = req.url.path;
    const remote = std.mem.eql(u8, path, "/mcp/remote");
    const public = std.mem.eql(u8, path, "/oauth/register") or std.mem.eql(u8, path, "/oauth/token") or
        std.mem.eql(u8, path, "/.well-known") or std.mem.startsWith(u8, path, "/.well-known/");
    if (!remote and !public) return false;
    res.header("access-control-allow-origin", "*");
    if (remote) res.header("access-control-expose-headers", "www-authenticate,mcp-protocol-version,mcp-session-id");
    if (req.method != .OPTIONS) return false;
    res.header("access-control-allow-methods", if (remote) "POST,OPTIONS" else "GET,POST,OPTIONS");
    res.header("access-control-allow-headers", if (remote)
        "content-type,authorization,mcp-protocol-version,mcp-session-id,last-event-id"
    else
        "content-type,authorization,mcp-protocol-version");
    res.header("vary", "Access-Control-Request-Headers");
    res.status = 204;
    res.body = "";
    return true;
}
