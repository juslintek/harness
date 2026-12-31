import { useEffect, useRef, useState } from "preact/hooks";
import { DesktopAuthorizationController } from "./desktop-authorization-controller";
import { unavailableMessage } from "./desktop-authorization-messages";
import { OidcSignIn } from "./oidc-sign-in";

export function DesktopAuthorization({ requestId }: { requestId: string }): preact.JSX.Element {
  const [, render] = useState(0);
  const controller = useRef<DesktopAuthorizationController | null>(null);
  if (!controller.current)
    controller.current = new DesktopAuthorizationController(requestId, () => render((n) => n + 1));
  const auth = controller.current;
  useEffect(() => {
    auth.start();
    return () => auth.dispose();
  }, [auth]);
  const state = auth.state;
  const showActions =
    !state.loading && state.purpose !== null && (!state.unavailable || state.decisionFeedback);
  return (
    <div class="auth-page">
      <section aria-labelledby="desktop-authorization-title">
        <h2 id="desktop-authorization-title">Authorize desktop app</h2>
        <p>Review this request before continuing.</p>
        {state.loading && <p role="status">Loading…</p>}
        {showActions && (
          <>
            <p>
              Signed in as <strong>{state.displayedMe?.user.name}</strong> (
              {state.displayedMe?.user.email})
            </p>
            <p>
              {state.purpose === "login"
                ? "Approve to sign in to the desktop app."
                : "Approve to verify your identity for the desktop app using your passkey."}
            </p>
            <div>
              <button
                type="button"
                disabled={
                  state.pending || state.checkingAccount || state.navigating || state.unavailable
                }
                onClick={() => void auth.decide("approve")}
              >
                {state.pending
                  ? "Working…"
                  : state.purpose === "login"
                    ? "Approve sign-in"
                    : "Approve with passkey"}
              </button>
              <button
                type="button"
                disabled={
                  state.pending || state.checkingAccount || state.navigating || state.unavailable
                }
                onClick={() => void auth.decide("deny")}
              >
                Deny
              </button>
            </div>
          </>
        )}
        {state.purpose === "login" && !state.unavailable && !state.pending && !state.navigating && (
          <OidcSignIn pendingLogin={requestId} />
        )}
        {state.unavailable && !state.decisionFeedback && (
          <p class="error" role="alert">
            {unavailableMessage}
          </p>
        )}
        {(!state.unavailable || state.decisionFeedback) && state.error && (
          <p class="error" role="alert">
            {state.error}
          </p>
        )}
      </section>
    </div>
  );
}
