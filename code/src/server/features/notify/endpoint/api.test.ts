import { expect, test } from "bun:test";
import { createServer } from "node:https";
import { createConnection, createServer as createProxy, type Server } from "node:net";
import { getCACertificates, setDefaultCACertificates } from "node:tls";
import { EndpointAuthorizationError, pinnedLookup, requestEndpoint, safeEndpoint } from "./api";

test("pinned DNS lookup returns the validated address without resolving the hostname again", async () => {
  const lookup = pinnedLookup("93.184.216.34");
  const actual = await new Promise<{ address: string; family: number }>((resolve, reject) => {
    lookup("public.example.test", { family: 4, all: false }, (error, address, family) => {
      if (error) reject(error);
      else if (typeof address === "string" && family !== undefined) resolve({ address, family });
      else reject(new Error("lookup returned an address list"));
    });
  });
  expect(actual).toEqual({ address: "93.184.216.34", family: 4 });
});

test("temporary DNS lookup failures are retryable endpoint results", async () => {
  const resolve = (() =>
    Promise.reject(new Error("EAI_AGAIN"))) as typeof import("node:dns/promises").lookup;
  expect(await safeEndpoint("https://push.example.test", resolve)).toEqual({
    ok: false,
    retry: true,
  });
});

async function listen(server: Server): Promise<number> {
  await new Promise<void>((ready, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", ready);
  });
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("TLS fixture did not bind");
  return address.port;
}

test("pinned HTTPS rechecks authorization after the handshake before sending a request", async () => {
  const cert = await Bun.file(
    new URL("../../../test-support/certs/cert.pem", import.meta.url),
  ).text();
  const key = await Bun.file(
    new URL("../../../test-support/certs/key.pem", import.meta.url),
  ).text();
  const roots = getCACertificates("default");
  let allowed = true;
  let revokeOnHandshake = true;
  let requests = 0;
  const server = createServer({ cert, key }, (incoming, response) => {
    requests++;
    incoming.resume();
    response.writeHead(204).end();
  });
  const relayPort = await listen(server);
  const proxy = createProxy((incoming) => {
    if (revokeOnHandshake) allowed = false;
    const relay = createConnection(relayPort, "127.0.0.1");
    incoming.on("error", () => relay.destroy());
    relay.on("error", () => incoming.destroy());
    incoming.pipe(relay).pipe(incoming);
  });
  try {
    const port = await listen(proxy);
    setDefaultCACertificates([...roots, cert]);
    const endpoint = {
      url: new URL(`https://localhost:${port}/relay`),
      address: "127.0.0.1",
    };
    const request = {
      method: "POST",
      timeoutMs: 2000,
      headers: { "content-type": "application/json" },
      body: "{}",
      authorize: () => allowed,
    };
    await expect(requestEndpoint(endpoint, request)).rejects.toBeInstanceOf(
      EndpointAuthorizationError,
    );
    expect(requests).toBe(0);
    revokeOnHandshake = false;
    allowed = true;
    expect(await requestEndpoint(endpoint, request)).toBe(204);
    expect(requests).toBe(1);
  } finally {
    setDefaultCACertificates(roots);
    proxy.close();
    server.close();
  }
});
