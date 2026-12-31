import {
  desktopAuthorizationDescription,
  desktopDecisionResponse,
  desktopRequestId,
} from "@shared/desktop-auth";
import { createSignal, type JSX, onCleanup, onMount, Show } from "solid-js";
import { ApiError, api } from "../../api";
import { type Me, me, refreshMe } from "../../auth/me";
import { OidcSignIn } from "../../auth/oidc-sign-in";
import { authenticate, requestChallengeSchema } from "../../auth/webauthn";
import { Button } from "../../ui/atoms";
import { State } from "../../ui/molecules";
import "../../auth/auth.css";

const post = (body: unknown, sessionId: string, isCurrent: () => boolean) => ({
  method: "POST" as const,
  body,
  desktopSessionId: sessionId,
  isCurrent,
});
const unavailableMessage =
  "This authorization request is unavailable. Return to the desktop app and start again.";
const accountMessage = "Sign in with the account that started this request.";
const stepUpMessage = "Passkey verification did not complete. Try again or deny the request.";

export function DesktopAuthorization(props: { requestId: string }): JSX.Element {
  const [purpose, setPurpose] = createSignal<"login" | "step_up" | null>(null);
  const [expiresAt, setExpiresAt] = createSignal<number | null>(null);
  const [unavailable, setUnavailable] = createSignal(false);
  const [loading, setLoading] = createSignal(true);
  const [pending, setPending] = createSignal(false);
  const [checkingAccount, setCheckingAccount] = createSignal(false);
  const [navigating, setNavigating] = createSignal(false);
  const [decisionFeedback, setDecisionFeedback] = createSignal(false);
  const [error, setError] = createSignal<string | null>(null);
  const [displayedMe, setDisplayedMe] = createSignal<Me | null>(null);
  let displayedSessionId: string | undefined;
  let live = true;
  let expiryTimer: ReturnType<typeof setInterval> | undefined;
  let activeCeremony: AbortController | undefined;
  let identityRefresh = 0;

  const validRun = (sessionId?: string): boolean =>
    live &&
    location.pathname === "/" &&
    location.hash === `#/desktop/authorize/${props.requestId}` &&
    window.top === window.self &&
    (sessionId === undefined || me()?.session.id === sessionId);

  const expireIfNeeded = (): boolean => {
    if (decisionFeedback()) return false;
    const deadline = expiresAt();
    if (deadline !== null && Date.now() >= deadline) {
      setUnavailable(true);
      setError(unavailableMessage);
      activeCeremony?.abort();
      return true;
    }
    return false;
  };

  const sessionInit = (sessionId?: string) => ({
    ...(sessionId === undefined ? {} : { desktopSessionId: sessionId }),
    isCurrent: () => validRun(sessionId),
  });

  const refreshIdentity = async (): Promise<boolean> => {
    if (!validRun()) return false;
    const refresh = ++identityRefresh;
    const isCurrent = () => validRun() && identityRefresh === refresh;
    const observedSessionId = me()?.session.id;
    const identityIsCurrent = (current: Me) => {
      const currentSessionId = me()?.session.id;
      return (
        isCurrent() &&
        (currentSessionId === observedSessionId || currentSessionId === current.session.id)
      );
    };
    const requestIsCurrent = () => isCurrent() && me()?.session.id === observedSessionId;
    setCheckingAccount(true);
    try {
      const current = await refreshMe({
        isCurrent,
        publishIsCurrent: identityIsCurrent,
        requestIsCurrent,
      });
      if (!isCurrent()) return false;
      if (!current) {
        setError(accountMessage);
        return false;
      }
      const changed = displayedSessionId !== undefined && current.session.id !== displayedSessionId;
      setDisplayedMe(current);
      displayedSessionId = current.session.id;
      if (changed) setError("Your signed-in account changed. Review this request before deciding.");
      else setError(null);
      return !changed;
    } finally {
      if (isCurrent()) setCheckingAccount(false);
    }
  };

  const refreshOnResume = (): void => {
    if (
      document.visibilityState === "visible" &&
      !loading() &&
      !pending() &&
      !checkingAccount() &&
      !unavailable()
    ) {
      void refreshIdentity().catch(() => {
        if (validRun()) setError(accountMessage);
      });
    }
  };

  onMount(() => {
    if (
      !desktopRequestId.safeParse(props.requestId).success ||
      !validRun() ||
      location.pathname !== "/" ||
      window.top !== window.self
    ) {
      setLoading(false);
      setUnavailable(true);
      setError(unavailableMessage);
      return;
    }
    document.addEventListener("visibilitychange", refreshOnResume);
    window.addEventListener("focus", refreshOnResume);
    void (async () => {
      try {
        const refresh = ++identityRefresh;
        const observedSessionId = me()?.session.id;
        const isCurrent = () => validRun() && identityRefresh === refresh;
        const identityIsCurrent = (current: Me) => {
          const currentSessionId = me()?.session.id;
          return (
            isCurrent() &&
            (currentSessionId === observedSessionId || currentSessionId === current.session.id)
          );
        };
        const requestIsCurrent = () => isCurrent() && me()?.session.id === observedSessionId;
        const current = await refreshMe({
          isCurrent,
          publishIsCurrent: identityIsCurrent,
          requestIsCurrent,
        });
        if (!validRun()) return;
        if (!current) {
          setError(accountMessage);
          return;
        }
        setDisplayedMe(current);
        displayedSessionId = current.session.id;
        const description = await api(
          `/api/auth/desktop/requests/${props.requestId}`,
          desktopAuthorizationDescription,
          sessionInit(current.session.id),
        );
        if (!validRun(current.session.id)) return;
        setPurpose(description.purpose);
        setExpiresAt(description.expiresAt);
        expireIfNeeded();
        expiryTimer = setInterval(expireIfNeeded, 250);
      } catch (err) {
        if (!validRun()) return;
        if (err instanceof ApiError && (err.status === 404 || err.status === 409)) {
          setUnavailable(true);
          setError(unavailableMessage);
        } else if (err instanceof ApiError && err.status === 403) {
          setError(accountMessage);
        } else {
          setUnavailable(true);
          setError(unavailableMessage);
        }
      } finally {
        if (validRun()) setLoading(false);
      }
    })();
  });

  onCleanup(() => {
    live = false;
    activeCeremony?.abort();
    if (expiryTimer) clearInterval(expiryTimer);
    document.removeEventListener("visibilitychange", refreshOnResume);
    window.removeEventListener("focus", refreshOnResume);
  });

  const decide = async (decision: "approve" | "deny"): Promise<void> => {
    if (
      !validRun() ||
      pending() ||
      checkingAccount() ||
      unavailable() ||
      purpose() === null ||
      expireIfNeeded()
    )
      return;
    setPending(true);
    setError(null);
    try {
      if (!(await refreshIdentity()) || !validRun(displayedSessionId)) return;
      if (expireIfNeeded()) return;
      const sessionId = displayedSessionId;
      if (!sessionId) return;
      let body: unknown = {};
      if (decision === "approve" && purpose() === "step_up") {
        if (!validRun(sessionId) || expireIfNeeded()) return;
        const options = await api(
          `/api/auth/desktop/requests/${props.requestId}/passkey-options`,
          requestChallengeSchema,
          post({}, sessionId, () => validRun(sessionId)),
        );
        if (!validRun(sessionId) || expireIfNeeded()) return;
        activeCeremony = new AbortController();
        const response = await authenticate(options, activeCeremony.signal);
        activeCeremony = undefined;
        if (!validRun(sessionId) || expireIfNeeded()) return;
        body = { challengeId: options.challengeId, response };
      }
      if (!validRun(sessionId) || expireIfNeeded()) return;
      const result = await api(
        `/api/auth/desktop/requests/${props.requestId}/${decision}`,
        desktopDecisionResponse,
        post(body, sessionId, () => validRun(sessionId)),
      );
      if (expiryTimer !== undefined) window.clearInterval(expiryTimer);
      expiryTimer = undefined;
      setNavigating(true);
      setDecisionFeedback(true);
      setUnavailable(false);
      setError(null);
      if (!validRun(sessionId)) {
        if (validRun())
          setError(
            "The decision was completed, but this browser session could not be verified. No callback was opened.",
          );
        return;
      }
      const isCurrent = () => validRun(sessionId);
      const committedIdentity = await refreshMe({
        isCurrent,
        publishIsCurrent: (current) => {
          const currentSessionId = me()?.session.id;
          return (
            isCurrent() &&
            (currentSessionId === sessionId || currentSessionId === current.session.id)
          );
        },
        redirectUnauthorized: false,
      });
      if (!validRun(sessionId) || committedIdentity?.session.id !== sessionId) {
        if (validRun())
          setError(
            "The decision was completed, but this browser session could not be verified. No callback was opened.",
          );
        return;
      }
      window.location.assign(result.redirect);
    } catch (err) {
      if (!validRun()) return;
      if (navigating()) {
        setError(
          "The decision was completed, but this browser session could not be verified. No callback was opened.",
        );
      } else if (unavailable()) {
        setError(unavailableMessage);
      } else if (err instanceof ApiError && (err.status === 404 || err.status === 409)) {
        setUnavailable(true);
        setError(unavailableMessage);
      } else if (err instanceof ApiError && err.status === 403) {
        await refreshIdentity().catch(() => false);
        if (validRun()) setError(accountMessage);
      } else if (err instanceof ApiError && err.status === 401) {
        setError(stepUpMessage);
      } else if (
        err instanceof Error &&
        err.message.startsWith("This browser cannot use passkeys")
      ) {
        setError("This browser cannot use passkeys for desktop approval. Update the browser.");
      } else if (err instanceof DOMException && err.name === "NotAllowedError") {
        setError("Passkey was cancelled. Try again or deny the request.");
      } else {
        setError(err instanceof Error ? err.message : String(err));
      }
    } finally {
      activeCeremony = undefined;
      if (validRun() && !navigating()) setPending(false);
    }
  };

  return (
    <main class="auth-page">
      <section class="auth-card" aria-labelledby="desktop-authorization-title">
        <div class="auth-head">
          <h1 id="desktop-authorization-title">Authorize desktop app</h1>
          <p>Review this request before continuing.</p>
        </div>
        <Show when={loading()} fallback={null}>
          <State kind="loading" />
        </Show>
        <Show when={!loading() && purpose() && (!unavailable() || decisionFeedback())}>
          <div>
            <p>
              Signed in as <strong>{displayedMe()?.user.name}</strong> ({displayedMe()?.user.email})
            </p>
            <p>
              {purpose() === "login"
                ? "Approve to sign in to the desktop app."
                : "Approve to verify your identity for the desktop app using your passkey."}
            </p>
          </div>
          <div class="auth-form">
            <Button
              tone="primary"
              class="wide"
              disabled={pending() || checkingAccount() || navigating() || unavailable()}
              onClick={() => void decide("approve")}
            >
              {pending()
                ? "Working…"
                : purpose() === "login"
                  ? "Approve sign-in"
                  : "Approve with passkey"}
            </Button>
            <Button
              tone="secondary"
              class="wide"
              disabled={pending() || checkingAccount() || navigating() || unavailable()}
              onClick={() => void decide("deny")}
            >
              Deny
            </Button>
          </div>
        </Show>
        <Show when={purpose() === "login" && !unavailable() && !pending() && !navigating()}>
          <OidcSignIn pendingLogin={props.requestId} />
        </Show>
        <Show when={unavailable() && !decisionFeedback()}>
          <p class="error" role="alert">
            {unavailableMessage}
          </p>
        </Show>
        <Show when={(!unavailable() || decisionFeedback()) && error()}>
          {(message) => (
            <p class="error" role="alert">
              {message()}
            </p>
          )}
        </Show>
      </section>
    </main>
  );
}
