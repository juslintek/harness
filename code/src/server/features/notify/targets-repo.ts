import type { Database } from "bun:sqlite";
import type { Channel, Target, TargetView } from "../../../shared/notify";
import { deleteSecret, secretNames } from "../agents/api";

interface Raw {
  id: string;
  member_id: string;
  channel: Channel;
  value: string;
}

const toTarget = (r: Raw): Target => ({
  id: r.id,
  channel: r.channel,
  memberId: r.member_id,
  value: JSON.parse(r.value) as Record<string, string>,
});

function sameTarget(row: Raw, target: Target): boolean {
  return (
    row.channel === target.channel &&
    JSON.stringify(toTarget(row).value) === JSON.stringify(target.value)
  );
}

const relaySeat = `FROM members m JOIN users u ON u.id = m.user_id
  JOIN sessions s ON s.user_id = u.id`;
const activeRelaySeat = `m.kind = 'human' AND m.id = ? AND s.id = ?
  AND s.revoked_at IS NULL AND s.expires_at > ?
  AND (s.method != 'mobile' OR EXISTS (
    SELECT 1 FROM mobile_devices d WHERE d.session_id = s.id AND d.user_id = s.user_id
  ))`;

export function relaySessionActive(db: Database, memberId: string, sessionId: string): boolean {
  return (
    db
      .query<{ active: number }, [string, string, number]>(
        `SELECT 1 AS active ${relaySeat} WHERE ${activeRelaySeat}`,
      )
      .get(memberId, sessionId, Date.now()) !== null
  );
}

export function mobileTargetCurrent(db: Database, target: Target): boolean {
  const sessionId = target.value.sessionId;
  if (typeof sessionId !== "string" || !sessionId) return false;
  const row = db
    .query<Raw, [string, string, number, string]>(
      `SELECT t.* ${relaySeat} JOIN notify_targets t ON t.member_id = m.id
        WHERE ${activeRelaySeat} AND t.id = ? AND t.channel = 'push'`,
    )
    .get(target.memberId, sessionId, Date.now(), target.id);
  return row !== null && sameTarget(row, target);
}

export function deleteUnusedPushSecret(db: Database, name: string, home?: string): void {
  if (!name.startsWith("push.")) return;
  const used = db
    .query<{ found: number }, [string]>(
      `SELECT 1 AS found FROM notify_targets WHERE channel = 'push'
        AND json_extract(value, '$.secretName') = ? LIMIT 1`,
    )
    .get(name);
  if (!used) deleteSecret(name, home);
}

// Re-adding the same value (a push resubscribe, a retried form) returns the existing row.
export function insertTarget(
  db: Database,
  memberId: string,
  channel: Channel,
  value: Record<string, string>,
  id: string = Bun.randomUUIDv7(),
): string {
  const json = JSON.stringify(value);
  const same = db
    .query<{ id: string }, [string, string, string]>(
      "SELECT id FROM notify_targets WHERE member_id = ? AND channel = ? AND value = ?",
    )
    .get(memberId, channel, json);
  if (same) return same.id;
  db.query(
    "INSERT INTO notify_targets (id, member_id, channel, value, created_at) VALUES (?, ?, ?, ?, ?)",
  ).run(id, memberId, channel, json, Date.now());
  return id;
}

export function upsertMobileTarget(
  db: Database,
  memberId: string,
  value: Record<string, string>,
  id: string = Bun.randomUUIDv7(),
): string {
  const existing = targetsOf(db, memberId, "push").find(
    (t) => t.value.kind === "mobile_relay" && t.value.pushToken === value.pushToken,
  );
  const json = JSON.stringify(value);
  if (existing) {
    db.query("UPDATE notify_targets SET value = ?, created_at = ? WHERE id = ?").run(
      json,
      Date.now(),
      existing.id,
    );
    return existing.id;
  }
  db.query(
    "INSERT INTO notify_targets (id, member_id, channel, value, created_at) VALUES (?, ?, 'push', ?, ?)",
  ).run(id, memberId, json, Date.now());
  return id;
}

export function targetsOf(db: Database, memberId: string, channel?: Channel): Target[] {
  const rows = channel
    ? db
        .query<Raw, [string, string]>(
          "SELECT * FROM notify_targets WHERE member_id = ? AND channel = ? ORDER BY created_at, id",
        )
        .all(memberId, channel)
    : db
        .query<Raw, [string]>(
          "SELECT * FROM notify_targets WHERE member_id = ? ORDER BY created_at, id",
        )
        .all(memberId);
  return rows.map(toTarget);
}

// A webhook's signing secret lives in secrets.json, so it goes with the row.
export function deleteTarget(
  db: Database,
  memberId: string,
  targetId: string,
  home?: string,
  expected?: Target,
): boolean {
  const row = db
    .query<Raw, [string, string]>("SELECT * FROM notify_targets WHERE id = ? AND member_id = ?")
    .get(targetId, memberId);
  if (!row || (expected && !sameTarget(row, expected))) return false;
  const removed = db
    .query(
      "DELETE FROM notify_targets WHERE id = ? AND member_id = ? AND channel = ? AND value = ?",
    )
    .run(targetId, memberId, row.channel, row.value);
  if (!removed.changes) return false;
  const target = toTarget(row);
  if (row.channel === "webhook") {
    deleteSecret(target.value.secretName ?? `webhook.${targetId}`, home);
  } else if (row.channel === "push" && target.value.secretName) {
    deleteUnusedPushSecret(db, target.value.secretName, home);
  }
  return true;
}

// A member's delete cascades their targets away in SQL, so their webhook secrets are found by what no row names anymore.
export function sweepWebhookSecrets(db: Database, home?: string): void {
  const kept = new Set(
    db
      .query<Raw, []>("SELECT * FROM notify_targets WHERE channel = 'webhook'")
      .all()
      .map((r) => toTarget(r).value.secretName ?? `webhook.${r.id}`),
  );
  for (const name of secretNames(home)) {
    if (name.startsWith("webhook.") && !kept.has(name)) deleteSecret(name, home);
  }
}

function pushHost(endpoint: string | undefined): string {
  try {
    return new URL(endpoint ?? "").host;
  } catch {
    return "browser";
  }
}

function pushLabel(v: Record<string, string>): string {
  if (v.kind === "mobile_relay" && v.platform && v.appId) {
    return `${v.platform}:${v.appId}`;
  }
  return pushHost(v.endpoint ?? v.relayUrl);
}

// The label never carries a secret: a webhook shows its url, a push subscription only its host.
export function viewOf(t: Target): TargetView {
  const v = t.value;
  const label: Record<Channel, string> = {
    push: pushLabel(v),
    email: v.address ?? "",
    slack: v.userId ?? "",
    telegram: v.chatId ?? "",
    webhook: v.url ?? "",
  };
  return { id: t.id, channel: t.channel, label: label[t.channel] };
}
