import { afterEach, beforeEach, expect, test } from "bun:test";
import { runCtl } from "./ctl";
import { migrate, openDb } from "./db/db";
import { migrations } from "./db/migrations";
import { mcpHandler, mintRunToken } from "./features/mcp/api";
import { trackingPort } from "./features/mcp/test-kit";

let server: ReturnType<typeof Bun.serve>;
let token: string;

beforeEach(() => {
  const db = openDb(":memory:");
  migrate(db, migrations);
  token = mintRunToken(db, "run-ctl", ["report"]);
  server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch: (req) =>
      mcpHandler(
        db,
        { onReport: () => {}, harnessHome: "/h", tracking: trackingPort },
        server.port as number,
      )(req),
  });
});

afterEach(() => server.stop(true));

test("harness ctl --list, tool calls and error status work over MCP HTTP", async () => {
  const lines: string[] = [];
  const errs: string[] = [];
  const env = {
    HARNESS_MCP_URL: `http://127.0.0.1:${server.port}/`,
    HARNESS_MCP_TOKEN: token,
  };
  expect(
    await runCtl(["--list"], { env, stdout: (l) => lines.push(l), stderr: (l) => errs.push(l) }),
  ).toBe(0);
  expect(lines.some((l) => l.startsWith("whoami\t"))).toBe(true);
  expect(lines.some((l) => l.startsWith("report\t"))).toBe(true);

  lines.length = 0;
  expect(
    await runCtl(["report", "--text", "progress"], {
      env,
      stdout: (l) => lines.push(l),
      stderr: (l) => errs.push(l),
    }),
  ).toBe(0);
  expect(lines).toEqual(["ok"]);

  expect(
    await runCtl(["board_list"], {
      env,
      stdout: (l) => lines.push(l),
      stderr: (l) => errs.push(l),
    }),
  ).toBe(1);
  expect(errs[0]).toBe("token lacks board scope");
});
