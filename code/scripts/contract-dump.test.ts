import { expect, test } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { HARNESS_TOOL_NAMES } from "../src/shared/harness-tools";
import { buildContract, CONTRACT_DIR } from "./contract-dump";

test("contract/ is up to date; run `bun run contract:dump` after changing routes, schemas or tools", async () => {
  const built = await buildContract();
  for (const [path, content] of Object.entries(built)) {
    expect(readFileSync(join(CONTRACT_DIR, path), "utf8")).toBe(content);
  }
  const committed = readdirSync(join(CONTRACT_DIR, "schemas")).map((name) => `schemas/${name}`);
  expect(committed.sort()).toEqual(
    Object.keys(built)
      .filter((p) => p.startsWith("schemas/"))
      .sort(),
  );
});

test("the standard MCP contract includes all scopes and excludes the code mode wrapper", async () => {
  const built = await buildContract();
  const tools = JSON.parse(built["mcp-tools.json"] as string) as { name: string }[];
  expect(tools.map(({ name }) => name).sort()).toEqual(
    HARNESS_TOOL_NAMES.filter((name) => name !== "harness_exec").sort(),
  );
});

test("two builds produce identical bytes", async () => {
  expect(await buildContract()).toEqual(await buildContract());
});

test("a path described in routes-extra.json is not also in routes.json", async () => {
  const built = await buildContract();
  const main = JSON.parse(built["routes.json"] as string) as { method: string; path: string }[];
  const extra = JSON.parse(built["routes-extra.json"] as string) as { path: string }[];
  const described = new Set(extra.map((entry) => entry.path));
  expect(main.filter((entry) => described.has(entry.path))).toEqual([]);
  expect(main.some((entry) => entry.path === "/api/orgs")).toBe(true);
});

test("desktop POST policies include the actual Origin guard while public descriptions stay optional", async () => {
  const built = await buildContract();
  const routes = JSON.parse(built["routes.json"] as string) as {
    method: string;
    path: string;
    policy: { origin: boolean };
  }[];
  const desktop = routes.filter((route) => route.path.startsWith("/api/auth/desktop/"));
  expect(desktop.map(({ method, path }) => `${method} ${path}`).sort()).toEqual(
    [
      "GET /api/auth/desktop/requests/:id",
      "POST /api/auth/desktop/redeem",
      "POST /api/auth/desktop/requests",
      "POST /api/auth/desktop/requests/:id/approve",
      "POST /api/auth/desktop/requests/:id/deny",
      "POST /api/auth/desktop/requests/:id/passkey-options",
    ].sort(),
  );
  expect(
    desktop.filter((route) => route.method === "POST").every((route) => route.policy.origin),
  ).toBe(true);
  expect(
    desktop.find((route) => route.method === "GET" && route.path.endsWith("/:id"))?.policy.origin,
  ).toBe(false);
});
