import type { Context } from "hono";
import { desktopDecisionResponse } from "../../../shared/desktop-auth";

export function callbackRedirect(
  c: Context,
  value: { callbackUri: string; state: string; code?: string },
): Response {
  const callback = new URL(value.callbackUri);
  if (value.code) callback.searchParams.set("code", value.code);
  else callback.searchParams.set("error", "access_denied");
  callback.searchParams.set("state", value.state);
  const redirect = callback.toString();
  c.header("Vary", "Accept");
  return c.req.header("accept") === "application/json"
    ? c.json(desktopDecisionResponse.parse({ redirect }), 200)
    : c.redirect(redirect, 302);
}
