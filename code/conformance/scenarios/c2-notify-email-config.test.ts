import { Database } from "bun:sqlite";
import { expect, test } from "bun:test";
import { join } from "node:path";
import { type Api, api } from "../kit/client";
import { type SeededSession, seedSession } from "../kit/seed";
import { boot } from "../kit/server";

const path = "/api/notify/email/config";
const config = {
  host: "smtp.example.test",
  port: 2525,
  security: "starttls",
  from: "Harness <harness@example.test>",
};
const password = "synthetic-smtp-password";
const originalSecrets = {
  unrelated: "synthetic-unrelated-secret",
  "smtp.password": "old-password",
};
const body = { ...config, user: "sender", password };

async function expectResponse(response: Response, status: number, body: unknown) {
  expect(response.status).toBe(status);
  expect(await response.json()).toEqual(body);
}

async function rejectInvalidConfigs(fresh: Api) {
  for (const invalid of [
    { ...body, host: "" },
    { ...body, port: 65536 },
    { ...body, port: 2525.5 },
    { ...body, security: "invalid" },
    { ...body, user: null },
    { ...body, from: "ab" },
    { ...body, password: "" },
  ]) {
    await expectResponse(await fresh.call("PUT", path, { body: invalid }), 400, {
      error: "invalid body",
    });
  }
}

test("C2-notify-email-config [phase:2] [slice:notify] protects configuration and separates the password", async () => {
  let stepped!: SeededSession;
  let plain!: SeededSession;
  let member!: SeededSession;
  const server = await boot({
    seed(db) {
      stepped = seedSession(db, { admin: true, stepUp: true });
      plain = seedSession(db, { admin: true });
      member = seedSession(db, { stepUp: true });
      db.run("INSERT INTO notify_settings VALUES ('unrelated.setting', 'retained')");
    },
  });
  try {
    using db = new Database(join(server.home, "harness.db"), { readonly: true });
    const settings = () =>
      Object.fromEntries(
        db.query<[string, string], []>("SELECT key, value FROM notify_settings").values(),
      );
    const secrets = Bun.file(join(server.home, "secrets.json"));
    await Bun.write(secrets, JSON.stringify(originalSecrets));
    const fresh = api(server, stepped);
    await expectResponse(await api(server).call("PUT", path, { body }), 401, {
      error: "unauthorized",
    });
    await expectResponse(await api(server, member).call("PUT", path, { body }), 403, {
      error: "forbidden",
    });
    await expectResponse(await api(server, plain).call("PUT", path, { body }), 403, {
      error: "step_up_required",
    });
    await expectResponse(
      await fresh.call("PUT", path, { body, headers: { origin: "https://outside.test" } }),
      403,
      { error: "forbidden origin" },
    );
    await rejectInvalidConfigs(fresh);
    expect(settings()).toEqual({ "unrelated.setting": "retained" });
    expect(await secrets.json()).toEqual(originalSecrets);

    const expected = {
      "email.host": config.host,
      "email.port": "2525",
      "email.security": "starttls",
      "email.from": config.from,
      "unrelated.setting": "retained",
    };
    const updatedSecrets = { ...originalSecrets, "smtp.password": password };
    await expectResponse(await fresh.call("PUT", path, { body }), 200, { ok: true });
    expect(settings()).toEqual({ ...expected, "email.user": "sender" });
    expect(await secrets.json()).toEqual(updatedSecrets);

    await expectResponse(
      await fresh.call("PUT", path, { body: { ...config, security: "tls", port: 465 } }),
      200,
      { ok: true },
    );
    expect(settings()).toEqual({ ...expected, "email.security": "tls", "email.port": "465" });
    expect(await secrets.json()).toEqual(updatedSecrets);
  } finally {
    await server.stop();
  }
});

test("C2-notify-email-config [phase:2] [slice:notify] keeps SMTP disabled until interrupted configuration is retried", async () => {
  let stepped!: SeededSession;
  const server = await boot({
    seed(db) {
      stepped = seedSession(db, { admin: true, stepUp: true });
      db.exec(`
        INSERT INTO notify_settings VALUES ('email.host', '127.0.0.1'), ('email.port', '1'),
          ('email.security', 'tls'), ('email.from', 'old@example.test');
        CREATE TRIGGER reject_config BEFORE INSERT ON notify_settings
          WHEN NEW.key = 'email.host' BEGIN SELECT RAISE(FAIL, 'fixture interruption'); END;
      `);
    },
  });
  try {
    const fresh = api(server, stepped);
    using db = new Database(join(server.home, "harness.db"));
    const setting = db.query<{ value: string }, [string]>(
      "SELECT value FROM notify_settings WHERE key = ?",
    );
    const secrets = Bun.file(join(server.home, "secrets.json"));
    await Bun.write(secrets, JSON.stringify(originalSecrets));
    const failed = await fresh.call("PUT", path, { body });
    expect(failed.status).toBe(500);
    expect(await failed.text()).not.toContain(password);
    expect(setting.get("email.host")).toEqual({ value: "127.0.0.1" });
    expect(setting.get("email.security")).toEqual({ value: "password_pending" });
    expect(await secrets.json()).toEqual({ ...originalSecrets, "smtp.password": password });

    if (process.env.HARNESS_TARGET !== "zig") {
      await expectResponse(await fresh.call("POST", "/api/notify/email/test"), 400, {
        error: "not configured",
      });
    }
    db.exec("DROP TRIGGER reject_config");
    await expectResponse(await fresh.call("PUT", path, { body: config }), 409, {
      error: "smtp_password_required",
    });
    await expectResponse(await fresh.call("PUT", path, { body }), 200, { ok: true });
    expect(setting.get("email.host")).toEqual({ value: config.host });
    expect(setting.get("email.security")).toEqual({ value: config.security });
  } finally {
    await server.stop();
  }
});

test.skipIf(process.env.HARNESS_TARGET !== "zig")(
  "C2-notify-email-config [phase:2] [slice:notify] leaves existing settings intact when the secret store is unreadable",
  async () => {
    let stepped!: SeededSession;
    const server = await boot({
      seed(db) {
        stepped = seedSession(db, { admin: true, stepUp: true });
        db.run("INSERT INTO notify_settings VALUES ('email.host', 'old.example.test')");
      },
    });
    try {
      const secretsPath = join(server.home, "secrets.json");
      const secrets = Bun.file(secretsPath);
      const malformed = '{"fixture":';
      await Bun.write(secrets, malformed);
      const client = api(server, stepped);
      const response = await client.call("PUT", path, { body });
      expect(response.status).toBe(500);
      expect(await response.text()).not.toContain(password);
      using db = new Database(join(server.home, "harness.db"), { readonly: true });
      const settings = () => db.query("SELECT key, value FROM notify_settings").all();
      const previous = [{ key: "email.host", value: "old.example.test" }];
      expect(settings()).toEqual(previous);
      expect(await secrets.text()).toBe(malformed);

      if (process.platform === "darwin") {
        await Bun.write(secrets, JSON.stringify(originalSecrets));
        expect(Bun.spawnSync(["/usr/bin/chflags", "uchg", secretsPath]).exitCode).toBe(0);
        try {
          expect((await client.call("PUT", path, { body })).status).toBe(500);
          expect(settings()).toEqual(previous);
          expect(await secrets.json()).toEqual(originalSecrets);
        } finally {
          expect(Bun.spawnSync(["/usr/bin/chflags", "nouchg", secretsPath]).exitCode).toBe(0);
        }
      }
    } finally {
      await server.stop();
    }
  },
);
