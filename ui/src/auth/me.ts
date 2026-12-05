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

export interface RefreshMeOptions {
  isCurrent?: () => boolean;
  publishIsCurrent?: (current: Me) => boolean;
  requestIsCurrent?: () => boolean;
  redirectUnauthorized?: boolean;
}

export async function refreshMe(options?: RefreshMeOptions): Promise<Me | null> {
  const requestIsCurrent =
    options?.redirectUnauthorized === false
      ? () => false
      : (options?.requestIsCurrent ?? options?.isCurrent);
  const current = await api("/api/auth/me", meSchema, {
    ...(requestIsCurrent === undefined ? {} : { isCurrent: requestIsCurrent }),
  });
  if (options?.isCurrent?.() === false || options?.publishIsCurrent?.(current) === false)
    return null;
  setMe(current);
  return current;
}

// Only navigates: the app loads the account for any route but login and enroll, so a failed load
// shows its own retry instead of leaving a used code on the form.
export async function leaveLogin(): Promise<void> {
  setMe(null);
  location.hash = takeReturn();
}

// Mirrors the server's approval scope: the instance admin, or an owner or admin of any org.
export const canDecideApprovals = (m: Me): boolean =>
  m.user.instanceAdmin || m.orgs.some((o) => o.role === "owner" || o.role === "admin");

// Viewers get 403 from the org logs endpoint, so the UI hides what they cannot use.
export const isViewerIn = (m: Me, slug: string): boolean =>
  m.orgs.find((o) => o.slug === slug)?.role === "viewer";
