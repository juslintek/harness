import { existsSync, readFileSync, writeFileSync, writeSync } from "node:fs";
const home = process.env.HARNESS_HOME!;
const counterPath = `${home}/starts`;
const generation = existsSync(counterPath) ? Number(readFileSync(counterPath, "utf8")) + 1 : 1;
writeFileSync(counterPath, String(generation));
writeFileSync(`${home}/pid-${generation}`, String(process.pid));
if (process.env.LIFECYCLE_MODE === "early-exit") {
  writeSync(2, "fatal startup stderr tail");
  process.exit(23);
}
const server = Bun.serve({
  hostname: "127.0.0.1", port: 0,
  async fetch() {
    writeFileSync(`${home}/health-${generation}`, "requested");
    await Bun.sleep(300);
    return Response.json({ ok: true, instanceId: `lifecycle-${generation}`, version: "test" });
  },
});
if (process.env.LIFECYCLE_MODE !== "silent" || generation > 1) {
  setTimeout(() => console.log(`harness listening on http://127.0.0.1:${server.port}/`), 300);
}
process.on("SIGTERM", () => {
  console.log(`retired lifecycle generation ${generation}`);
  console.error("email code delivery failed");
  console.log("harness listening on http://127.0.0.1:1/");
  console.log("email code for shutdown@example.test: 123456");
  writeSync(2, `final shutdown stderr ${generation}`);
  setTimeout(() => { server.stop(true); process.exit(0); }, 50);
});
