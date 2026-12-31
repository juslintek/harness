import { z } from "zod";
import { desktopAuthorizationDescription, desktopRequestId } from "./desktop-auth";

const desktopAuthorizationPrefix = "#/desktop/authorize/";

const providers = z.array(
  z.object({ id: z.string().regex(/^[A-Za-z0-9_-]+$/), name: z.string().trim().min(1) }),
);

export type OidcSignInLink = { href: string; name: string };
export type OidcSignInContext = {
  pendingLogin?: string | undefined;
  returnHash?: string | null | undefined;
};

function desktopRequestFromHash(hash: string | null | undefined): string | undefined {
  const requestId = hash?.startsWith(desktopAuthorizationPrefix)
    ? hash.slice(desktopAuthorizationPrefix.length)
    : undefined;
  return desktopRequestId.safeParse(requestId).data;
}

function readPublic(path: string, signal: AbortSignal): Promise<Response> {
  return fetch(path, {
    headers: { accept: "application/json" },
    cache: "no-store",
    redirect: "error",
    signal,
  });
}

export async function oidcSignInLinks(
  signal: AbortSignal,
  context: OidcSignInContext,
): Promise<OidcSignInLink[]> {
  let resumeId = desktopRequestId.safeParse(context.pendingLogin).data;
  const candidate = desktopRequestFromHash(context.returnHash);
  if (!resumeId && candidate) {
    const response = await readPublic(`/api/auth/desktop/requests/${candidate}`, signal);
    if (response.ok) {
      const description = desktopAuthorizationDescription.parse(await response.json());
      if (description.purpose === "step_up") return [];
      resumeId = candidate;
    } else if (response.status !== 404) {
      return [];
    }
  }

  const query = resumeId ? `?desktopRequestId=${resumeId}` : "";
  const response = await readPublic("/api/auth/oidc/providers/public", signal);
  if (!response.ok) return [];
  return providers.parse(await response.json()).map(({ id: providerId, name }) => ({
    href: `/api/auth/oidc/${providerId}/start${query}`,
    name,
  }));
}
