const server = Bun.serve({
  hostname: "127.0.0.1",
  port: 0,
  fetch: () => Response.json({ ok: true, instanceId: "graceful-test", version: "test" }),
});

console.log(`harness listening on http://127.0.0.1:${server.port}/`);

process.on("SIGTERM", () => {
  setTimeout(() => {
    server.stop(true);
    process.exit(0);
  }, 5_500);
});
