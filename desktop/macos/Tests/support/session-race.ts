const mode = process.env.SESSION_RACE_MODE ?? ""
const sessions = new Set(["old"])
let logoutEntered = false
let revokeEntered = false
let orgEntered = false
let orgCreated = false
let orgCreateCount = 0
let releaseLogout: (() => void) | undefined
let releaseRevoke: (() => void) | undefined
let releaseOrg: (() => void) | undefined
const logoutGate = new Promise<void>(resolve => { releaseLogout = resolve })
const revokeGate = new Promise<void>(resolve => { releaseRevoke = resolve })
const orgGate = new Promise<void>(resolve => { releaseOrg = resolve })

const json = (body: unknown, status = 200, headers: HeadersInit = {}) =>
  Response.json(body, { status, headers })

const user = {
  id: "user-race",
  email: "session-race@example.com",
  name: "Session Race",
  instanceAdmin: true,
  createdAt: 1,
}

const server = Bun.serve({
  hostname: "127.0.0.1",
  port: 0,
  async fetch(request) {
    const url = new URL(request.url)
    if (url.pathname === "/api/health") {
      return json({ ok: true, instanceId: "session-race", version: "test" })
    }
    if (url.pathname === "/control/state") {
      return json({ logoutEntered, revokeEntered, orgEntered, orgCreateCount })
    }
    if (url.pathname === "/control/release-logout") {
      releaseLogout?.()
      return json({ ok: true })
    }
    if (url.pathname === "/control/release-revoke") {
      releaseRevoke?.()
      return json({ ok: true })
    }
    if (url.pathname === "/control/release-org") {
      releaseOrg?.()
      return json({ ok: true })
    }
    const token = request.headers.get("cookie")?.match(/harness_session=([^;]+)/)?.[1]
    if (url.pathname === "/api/auth/email/request" && request.method === "POST") {
      return json({ ok: true })
    }
    if (url.pathname === "/api/auth/email/verify" && request.method === "POST") {
      sessions.add("fresh")
      return json({ user }, 200, { "set-cookie": "harness_session=fresh; Path=/; HttpOnly; SameSite=Lax" })
    }
    if (url.pathname === "/api/auth/me" && request.method === "GET") {
      if (!token || !sessions.has(token)) return json({ error: "unauthorized" }, 401)
      if (mode === "org-refresh-failure" && orgCreated) return json({ error: "offline" }, 503)
      const orgs = orgCreated ? [{ id: "org-created", slug: "created", name: "Created", createdAt: 1, role: "owner" }] : []
      return json({ user, session: { id: token, method: "email", stepUpAt: null, stepUpFresh: false }, orgs })
    }
    if (url.pathname === "/api/auth/sessions" && request.method === "GET") {
      if (!token || !sessions.has(token)) return json({ error: "unauthorized" }, 401)
      return json([{ id: token, method: "email", userAgent: null, createdAt: 1, lastSeenAt: 1, expiresAt: 4_000_000_000_000, current: true }])
    }
    if (url.pathname === "/api/auth/logout" && request.method === "POST") {
      logoutEntered = true
      if (mode === "failed-logout") return json({ error: "offline" }, 503)
      if (mode === "held-logout") await logoutGate
      if (token) sessions.delete(token)
      return new Response(null, { status: 204, headers: { "set-cookie": "harness_session=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax" } })
    }
    if (url.pathname === "/api/orgs" && request.method === "POST") {
      orgCreateCount += 1
      if (mode === "org-refresh-failure") {
        orgCreated = true
        return json({ id: "org-created", slug: "created", name: "Created", createdAt: 1, role: "owner" }, 201)
      }
      if (mode === "held-org-conflict") {
        orgEntered = true
        await orgGate
      }
      return json({ error: "conflict" }, 409)
    }
    if (url.pathname.startsWith("/api/auth/sessions/") && request.method === "DELETE") {
      if (!token || !sessions.has(token)) return json({ error: "unauthorized" }, 401)
      revokeEntered = true
      await revokeGate
      return new Response(null, { status: 204 })
    }
    return json({ error: "not found" }, 404)
  },
})

console.log(`listening on http://127.0.0.1:${server.port}`)
