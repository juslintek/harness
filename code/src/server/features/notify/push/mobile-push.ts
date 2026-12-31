import type { Database } from "bun:sqlite";
import { createHmac } from "node:crypto";
import type { DeliverResult, Notification, Target } from "../../../../shared/notify";
import { getSecret } from "../../agents/api";
import { EndpointAuthorizationError, requestEndpoint, safeEndpoint } from "../endpoint/api";
import { mobileTargetCurrent } from "../targets-repo";

const TIMEOUT_MS = 10_000;

export function deepLinkFor(n: Notification): string {
  let path = n.path.replace(/^\//, "");
  if (path.startsWith("#/")) path = path.slice(1);
  const approvals = path.match(/^\/approvals\/(.+)$/);
  if (approvals?.[1]) return `harness://approvals/${approvals[1]}`;
  const chat = path.match(/^\/o\/([^/]+)\/chat\/(.+)$/);
  if (chat?.[1] && chat?.[2]) return `harness://chat/${chat[1]}/${chat[2]}`;
  const runs = path.match(/^\/runs\/(.+)$/);
  if (runs?.[1]) return `harness://runs/${runs[1]}`;
  return `harness://open?path=${encodeURIComponent(n.path)}`;
}

function fromRelayStatus(status: number): DeliverResult {
  if (status >= 200 && status < 300) return { ok: true };
  const reason = `push relay answered ${status}`;
  if (status === 404 || status === 410) {
    return { ok: false, retry: false, gone: true, reason };
  }
  return { ok: false, retry: status === 429 || status >= 500, reason };
}

interface PushEnv {
  db?: Database;
  home: string;
}

const signingUnavailable = {
  ok: false,
  retry: true,
  reason: "push relay signing key unavailable",
} as const;
const targetUnavailable = { ok: false, retry: false, reason: "target unavailable" } as const;

function relaySecret(value: Target["value"], home: string): string | null | undefined {
  const { secretName } = value;
  if (secretName === undefined) return value.relaySecret;
  if (typeof secretName !== "string" || !secretName.startsWith("push.")) return null;
  try {
    return getSecret(secretName, home) ?? null;
  } catch {
    return null;
  }
}

export async function deliverMobilePush(
  env: PushEnv,
  target: Target,
  n: Notification,
  base: string,
  checkEndpoint: typeof safeEndpoint = safeEndpoint,
): Promise<DeliverResult> {
  const { db } = env;
  if (!db || !mobileTargetCurrent(db, target)) return targetUnavailable;
  const { relayUrl = "", platform = "ios", appId = "", pushToken = "" } = target.value;
  const check = await checkEndpoint(relayUrl);
  if (!mobileTargetCurrent(db, target)) return targetUnavailable;
  if (!check.ok) {
    return {
      ok: false,
      retry: check.retry,
      ...(!check.retry ? { gone: true } : {}),
      reason: "invalid relay url",
    };
  }

  const urgency =
    n.kind === "approval_requested" || n.kind === "run_blocked" ? "time-sensitive" : "active";
  const envelope = {
    version: 1,
    platform,
    appId,
    pushToken,
    kind: n.kind,
    urgency,
    tag: n.tag,
    deepLink: deepLinkFor(n),
    instanceOrigin: base,
    ts: Date.now(),
  };
  const body = JSON.stringify(envelope);
  const headers: Record<string, string> = {
    "content-type": "application/json",
    "user-agent": "harness-push-relay",
  };

  const secret = relaySecret(target.value, env.home);
  if (secret === null) return signingUnavailable;
  if (secret) {
    headers["x-harness-push-signature"] =
      `sha256=${createHmac("sha256", secret).update(body).digest("hex")}`;
  }

  try {
    const status = await requestEndpoint(check.endpoint, {
      method: "POST",
      timeoutMs: TIMEOUT_MS,
      headers,
      body,
      authorize: () => mobileTargetCurrent(db, target),
    });
    return fromRelayStatus(status);
  } catch (error) {
    if (error instanceof EndpointAuthorizationError) return targetUnavailable;
    return { ok: false, retry: true, reason: "push relay unreachable" };
  }
}
