import { createSignal } from "solid-js";
import { z } from "zod";
import { api } from "../api";
import { takeReturn } from "../return-hash";

export interface Me {
  session: { id: string };
  user: { id: string; email: string; name: string; instanceAdmin: boolean };
  orgs: { id: string; slug: string; name: string; role: string }[];
}

const meSchema: z.ZodType<Me> = z.object({
  session: z.object({ id: z.string() }),
  user: z.object({
    id: z.string(),
    email: z.string(),
    name: z.string(),
    instanceAdmin: z.boolean(),
  }),
  orgs: z.array(z.object({ id: z.string(), slug: z.string(), name: z.string(), role: z.string() })),
});

export const ignored: z.ZodType<unknown> = z.unknown();

export const [me, setMe] = createSignal<Me | null>(null);
let refreshGeneration = 0;

export interface RefreshMeOptions {
  isCurrent?: () => boolean;
  publishIsCurrent?: (current: Me) => boolean;
  requestIsCurrent?: () => boolean;
  redirectUnauthorized?: boolean;
}

export async function refreshMe(options?: RefreshMeOptions): Promise<Me | null> {
  if (options?.isCurrent?.() === false) return null;
  const generation = ++refreshGeneration;
  const isCurrent = () => generation === refreshGeneration && options?.isCurrent?.() !== false;
  const requestIsCurrent =
    options?.redirectUnauthorized === false
      ? () => false
      : () =>
          generation === refreshGeneration &&
          (options?.requestIsCurrent ?? options?.isCurrent)?.() !== false;
  const current = await api("/api/auth/me", meSchema, {
    ...(requestIsCurrent === undefined ? {} : { isCurrent: requestIsCurrent }),
  });
  if (!isCurrent() || options?.publishIsCurrent?.(current) === false) return null;
  setMe(current);
  return current;
}

export function clearMe(): void {
  refreshGeneration += 1;
  setMe(null);
}

// Only navigates: the app loads the account for any route but login and enroll, so a failed load
// shows its own retry instead of leaving a used code on the form.
export async function leaveLogin(): Promise<void> {
  clearMe();
  location.hash = takeReturn();
}

// Mirrors the server's approval scope: the instance admin, or an owner or admin of any org.
export const canDecideApprovals = (m: Me): boolean =>
  m.user.instanceAdmin || m.orgs.some((o) => o.role === "owner" || o.role === "admin");

// Viewers get 403 from the org logs endpoint, so the UI hides what they cannot use.
export const isViewerIn = (m: Me, slug: string): boolean =>
  m.orgs.find((o) => o.slug === slug)?.role === "viewer";
