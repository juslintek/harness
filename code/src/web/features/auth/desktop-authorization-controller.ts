import {
  desktopAuthorizationDescription,
  desktopDecisionResponse,
  desktopRequestId,
} from "../../../shared/desktop-auth";
import { ApiError, api } from "../../api";
import {
  accountMessage,
  completedMessage,
  decisionErrorMessage,
  unavailableMessage,
} from "./desktop-authorization-messages";
import { type Me, me, refreshMe } from "./me";
import { authenticate, requestChallengeSchema } from "./webauthn";

interface ConsentState {
  purpose: "login" | "step_up" | null;
  unavailable: boolean;
  loading: boolean;
  pending: boolean;
  checkingAccount: boolean;
  navigating: boolean;
  decisionFeedback: boolean;
  error: string | null;
  displayedMe: Me | null;
}

const initialState: ConsentState = {
  purpose: null,
  unavailable: false,
  loading: true,
  pending: false,
  checkingAccount: false,
  navigating: false,
  decisionFeedback: false,
  error: null,
  displayedMe: null,
};

export class DesktopAuthorizationController {
  state: ConsentState = { ...initialState };
  private live = true;
  private expiresAt: number | null = null;
  private displayedSessionId: string | undefined;
  private identityRefresh = 0;
  private expiryTimer: number | undefined;
  private activeCeremony: AbortController | undefined;

  constructor(
    private readonly requestId: string,
    private readonly changed: () => void,
  ) {}

  private update(patch: Partial<ConsentState>): void {
    this.state = { ...this.state, ...patch };
    this.changed();
  }

  private validRun(sessionId?: string): boolean {
    return (
      this.live &&
      location.pathname === "/" &&
      location.hash === `#/desktop/authorize/${this.requestId}` &&
      window.top === window.self &&
      (sessionId === undefined || me.value?.session.id === sessionId)
    );
  }

  private expireIfNeeded(): boolean {
    if (this.state.decisionFeedback) return false;
    if (this.expiresAt !== null && Date.now() >= this.expiresAt) {
      this.update({ unavailable: true, error: unavailableMessage });
      this.activeCeremony?.abort();
      return true;
    }
    return false;
  }

  private async fetchIdentity(refresh: number, observedSessionId?: string): Promise<Me | null> {
    const isCurrent = () => this.validRun() && this.identityRefresh === refresh;
    const publishIsCurrent = (current: Me): boolean => {
      const currentSessionId = me.value?.session.id;
      return (
        isCurrent() &&
        (currentSessionId === observedSessionId || currentSessionId === current.session.id)
      );
    };
    const requestIsCurrent = () => isCurrent() && me.value?.session.id === observedSessionId;
    return refreshMe({ isCurrent, publishIsCurrent, requestIsCurrent });
  }
  private async refreshIdentity(): Promise<boolean> {
    if (!this.validRun()) return false;
    const refresh = ++this.identityRefresh;
    const observedSessionId = me.value?.session.id;
    this.update({ checkingAccount: true });
    try {
      const current = await this.fetchIdentity(refresh, observedSessionId);
      if (!this.validRun() || this.identityRefresh !== refresh) return false;
      return this.acceptIdentity(current);
    } finally {
      if (this.validRun() && this.identityRefresh === refresh)
        this.update({ checkingAccount: false });
    }
  }

  private acceptIdentity(current: Me | null): boolean {
    if (!current) {
      this.update({ error: accountMessage });
      return false;
    }
    const changed =
      this.displayedSessionId !== undefined && current.session.id !== this.displayedSessionId;
    this.displayedSessionId = current.session.id;
    this.update({
      displayedMe: current,
      error: changed
        ? "Your signed-in account changed. Review this request before deciding."
        : null,
    });
    return !changed;
  }

  private refreshOnResume = (): void => {
    if (
      document.visibilityState === "visible" &&
      !this.state.loading &&
      !this.state.pending &&
      !this.state.checkingAccount &&
      !this.state.unavailable
    ) {
      void this.refreshIdentity().catch(() => {
        if (this.validRun()) this.update({ error: accountMessage });
      });
    }
  };

  start(): void {
    if (!desktopRequestId.safeParse(this.requestId).success || !this.validRun()) {
      this.update({ loading: false, unavailable: true, error: unavailableMessage });
      return;
    }
    document.addEventListener("visibilitychange", this.refreshOnResume);
    window.addEventListener("focus", this.refreshOnResume);
    void this.load();
  }

  private async load(): Promise<void> {
    try {
      const refresh = ++this.identityRefresh;
      const current = await this.fetchIdentity(refresh, me.value?.session.id);
      if (!this.validRun()) return;
      if (!this.acceptIdentity(current)) return;
      const sessionId = current?.session.id;
      if (!sessionId) return;
      const description = await api(
        `/api/auth/desktop/requests/${this.requestId}`,
        desktopAuthorizationDescription,
        { desktopSessionId: sessionId, isCurrent: () => this.validRun(sessionId) },
      );
      if (!this.validRun(sessionId)) return;
      this.expiresAt = description.expiresAt;
      this.update({ purpose: description.purpose });
      this.expireIfNeeded();
      this.expiryTimer = window.setInterval(() => this.expireIfNeeded(), 250);
    } catch (error) {
      this.loadError(error);
    } finally {
      if (this.validRun()) this.update({ loading: false });
    }
  }
  private loadError(error: unknown): void {
    if (!this.validRun()) return;
    if (error instanceof ApiError && error.status === 403) {
      this.update({ error: accountMessage });
      return;
    }
    this.update({ unavailable: true, error: unavailableMessage });
  }

  async decide(decision: "approve" | "deny"): Promise<void> {
    if (!this.canDecide()) return;
    this.update({ pending: true, error: null });
    try {
      await this.submitDecision(decision);
    } catch (error) {
      await this.decisionError(error);
    } finally {
      this.activeCeremony = undefined;
      if (this.validRun() && !this.state.navigating) this.update({ pending: false });
    }
  }
  private canDecide(): boolean {
    return (
      this.validRun() &&
      !this.state.pending &&
      !this.state.checkingAccount &&
      !this.state.unavailable &&
      this.state.purpose !== null &&
      !this.expireIfNeeded()
    );
  }

  private async submitDecision(decision: "approve" | "deny"): Promise<void> {
    if (!(await this.refreshIdentity()) || !this.validRun(this.displayedSessionId)) return;
    if (this.expireIfNeeded()) return;
    const sessionId = this.displayedSessionId;
    if (!sessionId) return;
    const body = await this.decisionBody(decision, sessionId);
    if (!this.validRun(sessionId) || this.expireIfNeeded()) return;
    const result = await api(
      `/api/auth/desktop/requests/${this.requestId}/${decision}`,
      desktopDecisionResponse,
      this.post(body, sessionId),
    );
    await this.finishCommittedDecision(result.redirect, sessionId);
  }

  private async decisionBody(decision: "approve" | "deny", sessionId: string): Promise<unknown> {
    if (decision !== "approve" || this.state.purpose !== "step_up") return {};
    if (!this.validRun(sessionId) || this.expireIfNeeded()) return {};
    const options = await api(
      `/api/auth/desktop/requests/${this.requestId}/passkey-options`,
      requestChallengeSchema,
      this.post({}, sessionId),
    );
    if (!this.validRun(sessionId) || this.expireIfNeeded()) return {};
    this.activeCeremony = new AbortController();
    const response = await authenticate(options, this.activeCeremony.signal);
    this.activeCeremony = undefined;
    if (!this.validRun(sessionId) || this.expireIfNeeded()) return {};
    return { challengeId: options.challengeId, response };
  }

  private post(body: unknown, sessionId: string) {
    return {
      method: "POST" as const,
      body,
      desktopSessionId: sessionId,
      isCurrent: () => this.validRun(sessionId),
    };
  }

  private async finishCommittedDecision(redirect: string, sessionId: string): Promise<void> {
    if (this.expiryTimer !== undefined) window.clearInterval(this.expiryTimer);
    this.expiryTimer = undefined;
    this.update({
      navigating: true,
      decisionFeedback: true,
      unavailable: false,
      error: null,
    });
    const committed = await refreshMe({
      isCurrent: () => this.validRun(sessionId),
      publishIsCurrent: (current) => {
        const currentSessionId = me.value?.session.id;
        return (
          this.validRun(sessionId) &&
          (currentSessionId === sessionId || currentSessionId === current.session.id)
        );
      },
      redirectUnauthorized: false,
    });
    if (!this.validRun(sessionId) || committed?.session.id !== sessionId) {
      if (this.validRun()) this.update({ error: completedMessage });
      return;
    }
    window.location.assign(redirect);
  }

  private async decisionError(error: unknown): Promise<void> {
    if (!this.validRun()) return;
    if (this.state.navigating) return this.update({ error: completedMessage });
    if (error instanceof ApiError && (error.status === 404 || error.status === 409)) {
      this.update({ unavailable: true, error: unavailableMessage });
    } else if (error instanceof ApiError && error.status === 403) {
      await this.refreshIdentity().catch(() => false);
      if (this.validRun()) this.update({ error: accountMessage });
    } else {
      this.update({ error: decisionErrorMessage(error, this.state.unavailable) });
    }
  }
  dispose(): void {
    this.live = false;
    this.activeCeremony?.abort();
    if (this.expiryTimer !== undefined) window.clearInterval(this.expiryTimer);
    document.removeEventListener("visibilitychange", this.refreshOnResume);
    window.removeEventListener("focus", this.refreshOnResume);
  }
}
