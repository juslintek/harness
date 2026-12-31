import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const adminBases = [
  "/api/runs",
  "/api/halt",
  "/api/agents",
  "/api/search",
  "/api/usage",
  "/api/quota",
  "/api/router",
  "/api/policies",
  "/api/tunnel",
  "/api/integrations",
  "/api/deploy",
  "/api/federation",
  "/api/selfupdate",
  "/api/notify/email",
];

async function routingFixture() {
  let member!: SeededSession;
  let admin!: SeededSession;
  const server = await boot({
    agents: [],
    seed(db) {
      member = seedSession(db);
      admin = seedSession(db, { admin: true, stepUp: true });
    },
  });
  return {
    server,
    anonymous: api(server),
    signedIn: api(server, member),
    administrator: api(server, admin),
  };
}

test("C2-routing: exact read paths preserve host and session precedence [phase:2] [slice:http]", async () => {
  const { server, anonymous, signedIn, administrator } = await routingFixture();
  try {
    expect((await anonymous.call("GET", "/api/health")).status).toBe(200);
    expect((await anonymous.call("GET", "/api/health?next=/")).status).toBe(200);
    for (const method of ["GET", "HEAD"]) {
      const refused = await anonymous.call(method, "/api/health/");
      expect(refused.status).toBe(401);
      expect(await refused.text()).toBe(method === "HEAD" ? "" : '{"error":"unauthorized"}');
      for (const caller of [signedIn, administrator]) {
        const missing = await caller.call(method, "/api/health/");
        expect(missing.status).toBe(404);
        expect(missing.headers.get("content-type")).toContain("text/plain");
        expect(await missing.text()).toBe(method === "HEAD" ? "" : "404 Not Found");
      }
    }
    const forbiddenHost = await anonymous.call("GET", "/api/health/", {
      headers: { host: `127.0.0.1:${server.port}` },
    });
    expect(forbiddenHost.status).toBe(403);
    expect(await forbiddenHost.json()).toEqual({ error: "forbidden host" });
    const emptyParameter = await signedIn.call("GET", "/api/projects//tasks");
    expect(emptyParameter.status).toBe(404);
    expect(await emptyParameter.text()).toBe("404 Not Found");
  } finally {
    await server.stop();
  }
});

test("C2-routing: unmatched mutations retain origin and session checks [phase:2] [slice:http]", async () => {
  const { server, anonymous, signedIn, administrator } = await routingFixture();
  try {
    for (const origin of [null, "https://invalid.example"]) {
      const refused = await signedIn.call("POST", "/api/orgs/", {
        body: { name: "Trailing route", slug: "trailing-route" },
        headers: { origin },
      });
      expect(refused.status).toBe(403);
      expect(await refused.json()).toEqual({ error: "forbidden origin" });
    }
    expect((await anonymous.call("POST", "/api/orgs/", { body: {} })).status).toBe(401);
    const mutation = await signedIn.call("POST", "/api/orgs/", {
      body: { name: "Trailing route", slug: "trailing-route" },
    });
    expect(mutation.status).toBe(404);
    expect(await mutation.text()).toBe("404 Not Found");
    const emptyParameter = await signedIn.call("POST", "/api/projects//tasks", { body: {} });
    expect(emptyParameter.status).toBe(404);
    expect(await emptyParameter.text()).toBe("404 Not Found");
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    expect(db.query("SELECT COUNT(*) AS count FROM orgs").get()).toEqual({ count: 0 });
    for (const path of ["/mcp/", "/mcp/local/"]) {
      const missing = await anonymous.call("POST", path, { body: {} });
      expect(missing.status).toBe(404);
      expect(await missing.text()).toBe("404 Not Found");
    }
    expect((await anonymous.call("POST", "/mcp", { body: {} })).status).toBe(401);
    expect((await anonymous.call("POST", "/api/auth/desktop/requests/", { body: {} })).status).toBe(
      401,
    );
    for (const caller of [signedIn, administrator]) {
      const missing = await caller.call("POST", "/api/auth/desktop/requests/", { body: {} });
      expect(missing.status).toBe(404);
      expect(await missing.text()).toBe("404 Not Found");
    }
  } finally {
    await server.stop();
  }
});

test("C2-routing: unmatched admin paths keep their mounted admin gate [phase:2] [slice:http]", async () => {
  const { server, anonymous, signedIn, administrator } = await routingFixture();
  try {
    for (const base of adminBases) {
      for (const path of [`${base}/unmatched/child`, `${base}/`]) {
        const unauthorized = await anonymous.call("GET", path);
        expect(unauthorized.status).toBe(401);
        const forbidden = await signedIn.call("GET", path);
        expect(forbidden.status).toBe(403);
        expect(await forbidden.json()).toEqual({ error: "forbidden" });
        const missing = await administrator.call("GET", path);
        expect(missing.status).toBe(404);
        expect(await missing.text()).toBe("404 Not Found");
      }
      const adjacent = await signedIn.call("GET", `${base}-other/unmatched`);
      expect(adjacent.status).toBe(404);
      expect(await adjacent.text()).toBe("404 Not Found");
    }
  } finally {
    await server.stop();
  }
});
