import {
  type OnboardingGuides,
  type OnboardingStatus,
  onboardingGuidesSchema,
  onboardingStatusSchema,
} from "@shared/onboarding";
import { createEffect, createSignal, For, type JSX, Match, Show, Switch } from "solid-js";
import { api } from "../../api";
import { ErrorLine } from "../../auth/error-line";
import { me, refreshMe } from "../../auth/me";
import { createAction } from "../../ui/action";
import { Button, ButtonLink, CopyButton, Help, StatusBadge } from "../../ui/atoms";
import { CodeBlock, Field, Notice, Panel, type Step, Steps } from "../../ui/molecules";
import {
  DEFAULT_GUIDES,
  onboardingCompleteResultSchema,
  type PlatformGuideItem,
  type PlatformKey,
} from "./onboarding-data";
import "./onboarding.css";

type Mode = "this_server" | "other_server" | "connect_client";

const STEP_ITEMS = (step: number): Step[] =>
  ["Choose goal", "Server platform", "Admin & access", "Connect clients"].map((label, i) => ({
    label,
    state: i < step ? "done" : i === step ? "current" : "todo",
  }));

export function OnboardingPage(): JSX.Element {
  const [step, setStep] = createSignal(0);
  const [mode, setMode] = createSignal<Mode>("this_server");
  const [platform, setPlatform] = createSignal<PlatformKey>("macos");
  const [status, setStatus] = createSignal<OnboardingStatus | null>(null);
  const [guides, setGuides] = createSignal<PlatformGuideItem[]>(DEFAULT_GUIDES);
  const [enrollCode, setEnrollCode] = createSignal("");
  const [tunnelProvider, setTunnelProvider] = createSignal<
    "" | "tailscale-serve" | "tailscale-funnel" | "cloudflare"
  >("");
  const [tunnelHostname, setTunnelHostname] = createSignal("");
  const [startTunnel, setStartTunnel] = createSignal(false);
  const [confirmPublic, setConfirmPublic] = createSignal(false);
  const [pairUri, setPairUri] = createSignal<string | null>(null);
  const [pairCode, setPairCode] = createSignal<string | null>(null);
  const [pairOrigin, setPairOrigin] = createSignal<string>(location.origin);
  const action = createAction();

  const loadStatus = async (): Promise<void> => {
    const s = await api("/api/onboarding/status", onboardingStatusSchema);
    setStatus(s);
    setPairOrigin(s.tunnel.origin ?? s.origin);
    if (s.platform === "linux" || s.platform === "darwin" || s.platform === "win32") {
      setPlatform(s.platform === "darwin" ? "macos" : s.platform === "win32" ? "windows" : "linux");
    }
  };

  createEffect(() => {
    void loadStatus().catch(() => undefined);
    void refreshMe({ redirectUnauthorized: false }).catch(() => undefined);
  });

  createEffect(() => {
    if (me()?.user.instanceAdmin) {
      void api("/api/onboarding/guides", onboardingGuidesSchema)
        .then((res: OnboardingGuides) => setGuides(res.guides))
        .catch(() => undefined);
    }
  });

  const activeGuide = (): PlatformGuideItem =>
    guides().find((g) => g.platform === platform()) ??
    guides()[0] ??
    (DEFAULT_GUIDES[0] as PlatformGuideItem);

  const openEnroll = (e: SubmitEvent): void => {
    e.preventDefault();
    const trimmed = enrollCode().trim();
    if (!trimmed) return;
    const match = /#\/enroll\/([^/?#]+)/.exec(trimmed);
    const code = match?.[1] ?? trimmed;
    location.hash = `#/enroll/${encodeURIComponent(code)}`;
  };

  const applySetup = (generateMobilePair: boolean): void => {
    void action.run(async () => {
      const provider = tunnelProvider();
      const body = {
        ...(provider ? { tunnelProvider: provider } : {}),
        ...(provider && tunnelHostname().trim() ? { tunnelHostname: tunnelHostname().trim() } : {}),
        ...(provider && startTunnel() ? { startTunnel: true } : {}),
        ...(provider && confirmPublic() ? { confirmPublic: true } : {}),
        generateMobilePair,
      };
      const res = await api("/api/onboarding/complete", onboardingCompleteResultSchema, {
        method: "POST",
        body,
      });
      setPairOrigin(res.origin);
      if (res.mobilePair) {
        setPairUri(res.mobilePair.uri);
        setPairCode(res.mobilePair.code);
      }
      await loadStatus();
    });
  };

  return (
    <div class="onb-wrap">
      <div class="onb-head">
        <div>
          <h1>Harness setup wizard</h1>
          <Help small>
            Install the Harness server as a background service and connect Web, Desktop, Android, or
            iOS clients.
          </Help>
        </div>
        <div class="onb-row">
          <Show when={me()} fallback={<ButtonLink href="#/login">Sign in</ButtonLink>}>
            <ButtonLink href="#/now">Back to workspace</ButtonLink>
          </Show>
        </div>
      </div>

      <Steps label="Onboarding steps" items={STEP_ITEMS(step())} />
      <ErrorLine message={action.error()} />

      <Show when={status()}>
        {(s) => (
          <Notice
            tone={s().hasUsers ? "info" : "warning"}
            title={`Instance ${s().instanceId} (${s().version})`}
          >
            Origin: <code>{s().origin}</code> · Users: {s().hasUsers ? "initialized" : "none yet"} ·
            Cloudflare Access: {s().cloudflareAccessEnabled ? "enabled" : "off"} · OIDC providers:{" "}
            {s().oidcProviderCount}
          </Notice>
        )}
      </Show>

      <Switch>
        <Match when={step() === 0}>
          <Panel title="1. What do you want to set up?">
            <div class="onb-stack">
              <div class="onb-modes">
                <button
                  type="button"
                  class="onb-choice"
                  data-selected={mode() === "this_server"}
                  onClick={() => setMode("this_server")}
                >
                  <strong>Set up this Harness server</strong>
                  <Help small>
                    Configure admin enrollment, service install, tunnel, and pairing.
                  </Help>
                </button>
                <button
                  type="button"
                  class="onb-choice"
                  data-selected={mode() === "other_server"}
                  onClick={() => setMode("other_server")}
                >
                  <strong>Install server on another device</strong>
                  <Help small>
                    Get the service installer for Mac, Linux, Windows, Android, or iOS.
                  </Help>
                </button>
                <button
                  type="button"
                  class="onb-choice"
                  data-selected={mode() === "connect_client"}
                  onClick={() => setMode("connect_client")}
                >
                  <strong>Connect / pair clients</strong>
                  <Help small>
                    Generate a pairing code for Android, iOS, Mac, or Windows/Linux apps.
                  </Help>
                </button>
              </div>
              <div class="onb-row">
                <Button tone="primary" onClick={() => setStep(mode() === "connect_client" ? 3 : 1)}>
                  Continue
                </Button>
              </div>
            </div>
          </Panel>
        </Match>

        <Match when={step() === 1}>
          <Panel title="2. Choose server host platform">
            <div class="onb-stack">
              <div class="onb-platforms">
                <For each={guides()}>
                  {(g) => (
                    <button
                      type="button"
                      class="onb-choice"
                      data-selected={platform() === g.platform}
                      onClick={() => setPlatform(g.platform)}
                    >
                      <strong>{g.label}</strong>
                      <StatusBadge tone="neutral" value={g.role.replace("_", " ")} />
                    </button>
                  )}
                </For>
              </div>
              <div class="onb-stack">
                <p>{activeGuide().summary}</p>
                <h3>Install</h3>
                <CodeBlock label="Install command" text={activeGuide().installCommand} />
                <h3>Run as a service</h3>
                <CodeBlock label="Service command" text={activeGuide().serviceCommand} />
                <ul class="onb-notes">
                  <For each={activeGuide().notes}>{(note) => <li>{note}</li>}</For>
                </ul>
              </div>
              <div class="onb-row">
                <Button tone="secondary" onClick={() => setStep(0)}>
                  Back
                </Button>
                <Button tone="primary" onClick={() => setStep(2)}>
                  Continue to Admin & Access
                </Button>
              </div>
            </div>
          </Panel>
        </Match>

        <Match when={step() === 2}>
          <Panel title="3. Admin enrollment & access">
            <div class="onb-stack">
              <Show
                when={me()?.user.instanceAdmin}
                fallback={
                  <Show
                    when={status()?.hasUsers === false}
                    fallback={
                      <Notice tone="info" title="Sign in as an instance admin">
                        Sign in first to configure tunnels, Cloudflare Access, or pairing codes for
                        this instance.
                        <div class="onb-row">
                          <ButtonLink href="#/login" tone="primary">
                            Sign in
                          </ButtonLink>
                        </div>
                      </Notice>
                    }
                  >
                    <form class="onb-stack" onSubmit={openEnroll}>
                      <Notice tone="info" title="First-run admin enrollment">
                        On first boot, Harness prints a one-time enrollment link and code to the
                        server console. Paste the code or full URL below to create the first admin
                        passkey.
                      </Notice>
                      <Field label="Enrollment code or URL">
                        {(control) => (
                          <input
                            {...control()}
                            required
                            placeholder="Paste code or http://.../enroll/..."
                            value={enrollCode()}
                            onInput={(e) => setEnrollCode(e.currentTarget.value)}
                          />
                        )}
                      </Field>
                      <div class="onb-row">
                        <Button type="submit" tone="primary">
                          Open enrollment
                        </Button>
                      </div>
                    </form>
                  </Show>
                }
              >
                <Field label="Tunnel provider (optional)">
                  {(control) => (
                    <select
                      {...control()}
                      value={tunnelProvider()}
                      onChange={(e) =>
                        setTunnelProvider(
                          e.currentTarget.value as
                            | ""
                            | "tailscale-serve"
                            | "tailscale-funnel"
                            | "cloudflare",
                        )
                      }
                    >
                      <option value="">Keep current origin ({pairOrigin()})</option>
                      <option value="tailscale-serve">
                        Tailscale Serve (private tailnet HTTPS)
                      </option>
                      <option value="tailscale-funnel">Tailscale Funnel (public HTTPS)</option>
                      <option value="cloudflare">Cloudflare Quick Tunnel (public HTTPS)</option>
                    </select>
                  )}
                </Field>
                <Show
                  when={
                    tunnelProvider() === "tailscale-serve" ||
                    tunnelProvider() === "tailscale-funnel"
                  }
                >
                  <Field label="Tailnet hostname">
                    {(control) => (
                      <input
                        {...control()}
                        placeholder="harness.tailnet.ts.net"
                        value={tunnelHostname()}
                        onInput={(e) => setTunnelHostname(e.currentTarget.value)}
                      />
                    )}
                  </Field>
                </Show>
                <Show when={tunnelProvider() !== ""}>
                  <label class="onb-row">
                    <input
                      type="checkbox"
                      checked={startTunnel()}
                      onChange={(e) => setStartTunnel(e.currentTarget.checked)}
                    />
                    <span>Start tunnel immediately</span>
                  </label>
                  <Show when={startTunnel() && tunnelProvider() !== "tailscale-serve"}>
                    <label class="onb-row">
                      <input
                        type="checkbox"
                        checked={confirmPublic()}
                        onChange={(e) => setConfirmPublic(e.currentTarget.checked)}
                      />
                      <span>Confirm exposing this instance to the public internet</span>
                    </label>
                  </Show>
                </Show>
                <div class="onb-row">
                  <Button
                    tone="secondary"
                    disabled={action.busy()}
                    onClick={() => applySetup(false)}
                  >
                    Save access settings
                  </Button>
                  <ButtonLink href="#/integrations" tone="ghost">
                    Open Integrations (Cloudflare / SMTP)
                  </ButtonLink>
                </div>
              </Show>
              <div class="onb-row">
                <Button tone="secondary" onClick={() => setStep(1)}>
                  Back
                </Button>
                <Button tone="primary" onClick={() => setStep(3)}>
                  Continue to Connect Clients
                </Button>
              </div>
            </div>
          </Panel>
        </Match>

        <Match when={step() === 3}>
          <Panel title="4. Connect Web, Desktop & Mobile clients">
            <div class="onb-stack">
              <Field label="Server origin for clients">
                {(control) => (
                  <div class="onb-row">
                    <input {...control()} readOnly class="mono" value={pairOrigin()} />
                    <CopyButton text={pairOrigin()} label="Copy origin" />
                  </div>
                )}
              </Field>
              <Show when={me()?.user.instanceAdmin}>
                <div class="onb-row">
                  <Button tone="primary" disabled={action.busy()} onClick={() => applySetup(true)}>
                    Generate mobile pairing code
                  </Button>
                </div>
              </Show>
              <Show when={pairUri()}>
                {(uri) => (
                  <Notice tone="success" title="Pairing code ready (single-use, 5 minutes)">
                    <p class="onb-pair-uri">{uri()}</p>
                    <div class="onb-row">
                      <CopyButton text={uri()} label="Copy pairing URI" />
                      <Show when={pairCode()}>
                        {(code) => <CopyButton text={code()} label="Copy pairing code" />}
                      </Show>
                    </div>
                  </Notice>
                )}
              </Show>
              <div class="onb-row">
                <Button tone="secondary" onClick={() => setStep(2)}>
                  Back
                </Button>
                <Show when={me()}>
                  <ButtonLink href="#/now" tone="primary">
                    Finish setup
                  </ButtonLink>
                </Show>
              </div>
            </div>
          </Panel>
        </Match>
      </Switch>
    </div>
  );
}
