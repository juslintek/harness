import { createEffect, createSignal, For, type JSX, Show } from "solid-js";
import { createStore } from "solid-js/store";
import { z } from "zod";
import { api } from "../../api";
import { ErrorLine } from "../../auth/error-line";
import { ignored } from "../../auth/me";
import { createLoad } from "../../load";
import { createAction } from "../../ui/action";
import { Button, Help, StatusBadge } from "../../ui/atoms";
import { ConfirmButton, Field, Notice, Panel } from "../../ui/molecules";

const cfStatusSchema = z.object({
  enabled: z.boolean(),
  name: z.string(),
  teamDomain: z.string().nullable(),
});

const cfConfigSchema = z
  .object({
    enabled: z.boolean(),
    name: z.string(),
    teamDomain: z.string(),
    aud: z.string(),
    updatedAt: z.number(),
  })
  .nullable();

const publicProvidersSchema = z.array(z.object({ id: z.string(), name: z.string() }));

const fullProviderSchema = z.object({
  id: z.string(),
  name: z.string(),
  issuer: z.string(),
  clientId: z.string(),
  enabled: z.boolean(),
  hasSecret: z.boolean(),
});

export function SsoCard(): JSX.Element {
  const status = createLoad("/api/auth/cloudflare/status", cfStatusSchema);
  const publicProviders = createLoad("/api/auth/oidc/providers/public", publicProvidersSchema);
  const action = createAction();
  const [notice, setNotice] = createSignal<{ title: string; body: string } | null>(null);
  const [fullProviders, setFullProviders] = createSignal<
    z.infer<typeof fullProviderSchema>[] | null
  >(null);

  const [cfForm, setCfForm] = createStore({
    enabled: true,
    name: "Cloudflare Access",
    teamDomain: "",
    aud: "",
  });

  const [oidcForm, setOidcForm] = createStore({
    name: "",
    issuer: "",
    clientId: "",
    clientSecret: "",
  });

  createEffect(() => {
    const s = status.data();
    if (!s) return;
    setCfForm("name", s.name);
    if (s.teamDomain && !cfForm.teamDomain) setCfForm("teamDomain", s.teamDomain);
  });

  const reloadPublic = async (): Promise<void> => {
    await Promise.all([status.reload(), publicProviders.reload()]);
  };

  const loadFullConfig = (): void => {
    void action.run(async () => {
      setNotice(null);
      // Sequential so two concurrent calls never open competing step-up prompts.
      const cfg = await api("/api/auth/cloudflare/config", cfConfigSchema);
      const providers = await api("/api/auth/oidc/providers", z.array(fullProviderSchema));
      if (cfg) {
        setCfForm({
          enabled: cfg.enabled,
          name: cfg.name,
          teamDomain: cfg.teamDomain,
          aud: cfg.aud,
        });
      }
      setFullProviders(providers);
    });
  };

  const saveCloudflare = (e: SubmitEvent): void => {
    e.preventDefault();
    void action.run(async () => {
      setNotice(null);
      await api("/api/auth/cloudflare/config", ignored, {
        method: "PUT",
        body: {
          enabled: cfForm.enabled,
          name: cfForm.name.trim() || "Cloudflare Access",
          teamDomain: cfForm.teamDomain.trim(),
          aud: cfForm.aud.trim(),
        },
      });
      await reloadPublic();
      setNotice({
        title: "Cloudflare Access saved",
        body: "Users with matching emails can now sign in with Cloudflare Zero Trust assertions.",
      });
    });
  };

  const deleteCloudflare = async (): Promise<void> => {
    await action.run(async () => {
      setNotice(null);
      await api("/api/auth/cloudflare/config", ignored, { method: "DELETE" });
      setCfForm({ enabled: false, name: "Cloudflare Access", teamDomain: "", aud: "" });
      await reloadPublic();
      setNotice({ title: "Cloudflare Access removed", body: "Zero Trust JWT login is disabled." });
    });
  };

  const applyCloudflareOidcPreset = (): void => {
    const domain = cfForm.teamDomain
      .trim()
      .replace(/^https?:\/\//, "")
      .replace(/\/.*$/, "");
    const cid = oidcForm.clientId.trim();
    if (!oidcForm.name.trim()) setOidcForm("name", "Cloudflare Access OIDC");
    if (domain) {
      setOidcForm("issuer", `https://${domain}/cdn-cgi/access/sso/oidc/${cid || "<client-id>"}`);
    }
  };

  const addOidcProvider = (e: SubmitEvent): void => {
    e.preventDefault();
    void action.run(async () => {
      setNotice(null);
      await api("/api/auth/oidc/providers", ignored, {
        method: "POST",
        body: {
          name: oidcForm.name.trim(),
          issuer: oidcForm.issuer.trim(),
          clientId: oidcForm.clientId.trim(),
          ...(oidcForm.clientSecret.trim() ? { clientSecret: oidcForm.clientSecret.trim() } : {}),
          enabled: true,
        },
      });
      setOidcForm({ name: "", issuer: "", clientId: "", clientSecret: "" });
      const providers = await api("/api/auth/oidc/providers", z.array(fullProviderSchema));
      setFullProviders(providers);
      await reloadPublic();
      setNotice({ title: "OIDC provider added", body: "It now appears on the sign-in screen." });
    });
  };

  const removeOidcProvider = async (id: string): Promise<void> => {
    await action.run(async () => {
      setNotice(null);
      await api(`/api/auth/oidc/providers/${encodeURIComponent(id)}`, ignored, {
        method: "DELETE",
      });
      const current = fullProviders();
      if (current) setFullProviders(current.filter((p) => p.id !== id));
      await reloadPublic();
    });
  };

  const enabled = (): boolean => status.data()?.enabled === true;
  const shownProviders = (): { id: string; name: string; subtitle?: string }[] => {
    const full = fullProviders();
    if (full) {
      return full.map((p) => ({
        id: p.id,
        name: p.name,
        subtitle: `${p.issuer} · client ${p.clientId}`,
      }));
    }
    return publicProviders.data() ?? [];
  };

  return (
    <Panel
      title="Cloudflare Access & SSO"
      actions={
        <StatusBadge
          tone={enabled() ? "success" : "neutral"}
          value={enabled() ? "enabled" : "off"}
        />
      }
    >
      <div class="int-stack">
        <Help small>
          Accept Cloudflare Access Zero Trust JWT headers (<code>Cf-Access-Jwt-Assertion</code>) or
          standard OIDC providers (including Cloudflare Access for SaaS OIDC). Only existing
          enrolled users can sign in; new accounts are never auto-created. Changing settings asks
          for your passkey.
        </Help>
        <ErrorLine message={action.error() ?? status.error() ?? publicProviders.error()} />
        <Show when={notice()}>
          {(n) => (
            <Notice tone="success" title={n().title}>
              {n().body}
            </Notice>
          )}
        </Show>

        <form class="int-stack" onSubmit={saveCloudflare}>
          <label class="int-check">
            <input
              type="checkbox"
              checked={cfForm.enabled}
              onChange={(e) => setCfForm("enabled", e.currentTarget.checked)}
            />
            <span>Enable Cloudflare Access Zero Trust login</span>
          </label>
          <div class="int-grid">
            <Field label="Display name">
              {(control) => (
                <input
                  {...control()}
                  value={cfForm.name}
                  placeholder="Cloudflare Access"
                  onInput={(e) => setCfForm("name", e.currentTarget.value)}
                />
              )}
            </Field>
            <Field label="Team domain">
              {(control) => (
                <input
                  {...control()}
                  required
                  value={cfForm.teamDomain}
                  placeholder="your-team.cloudflareaccess.com"
                  onInput={(e) => setCfForm("teamDomain", e.currentTarget.value)}
                />
              )}
            </Field>
            <Field label="Application Audience (AUD)">
              {(control) => (
                <input
                  {...control()}
                  required
                  class="mono"
                  value={cfForm.aud}
                  placeholder="cf-access-aud-tag"
                  onInput={(e) => setCfForm("aud", e.currentTarget.value)}
                />
              )}
            </Field>
          </div>
          <div class="int-row">
            <Button type="submit" tone="primary" disabled={action.busy()}>
              Save Cloudflare Access
            </Button>
            <Button
              type="button"
              tone="secondary"
              disabled={action.busy()}
              onClick={loadFullConfig}
            >
              Load saved config
            </Button>
            <Show when={enabled()}>
              <ConfirmButton
                tone="secondary"
                text="Disable Cloudflare Access"
                disabled={action.busy()}
                title="Remove Cloudflare Access configuration?"
                confirm="Remove config"
                message="Users will no longer be able to sign in with Cloudflare Zero Trust JWTs until reconfigured."
                onConfirm={deleteCloudflare}
              />
            </Show>
          </div>
        </form>

        <hr class="int-sep" />

        <form class="int-stack" onSubmit={addOidcProvider}>
          <div class="int-row">
            <strong>OIDC providers</strong>
            <Button
              type="button"
              size="sm"
              tone="secondary"
              disabled={action.busy()}
              onClick={applyCloudflareOidcPreset}
            >
              Cloudflare Access (OIDC) preset
            </Button>
          </div>
          <div class="int-grid">
            <Field label="Provider name">
              {(control) => (
                <input
                  {...control()}
                  required
                  value={oidcForm.name}
                  placeholder="Cloudflare Access OIDC"
                  onInput={(e) => setOidcForm("name", e.currentTarget.value)}
                />
              )}
            </Field>
            <Field label="Issuer URL">
              {(control) => (
                <input
                  {...control()}
                  required
                  value={oidcForm.issuer}
                  placeholder="https://team.cloudflareaccess.com/cdn-cgi/access/sso/oidc/..."
                  onInput={(e) => setOidcForm("issuer", e.currentTarget.value)}
                />
              )}
            </Field>
            <Field label="Client ID">
              {(control) => (
                <input
                  {...control()}
                  required
                  value={oidcForm.clientId}
                  onInput={(e) => setOidcForm("clientId", e.currentTarget.value)}
                />
              )}
            </Field>
            <Field label="Client secret (optional)">
              {(control) => (
                <input
                  {...control()}
                  type="password"
                  value={oidcForm.clientSecret}
                  onInput={(e) => setOidcForm("clientSecret", e.currentTarget.value)}
                />
              )}
            </Field>
          </div>
          <div class="int-row">
            <Button type="submit" tone="secondary" disabled={action.busy()}>
              Add OIDC provider
            </Button>
          </div>
        </form>

        <Show when={shownProviders().length > 0}>
          <ul class="int-plain int-other">
            <For each={shownProviders()}>
              {(p) => (
                <li>
                  <span>
                    <b>{p.name}</b>
                    <Show when={p.subtitle}>
                      <Help small>{p.subtitle}</Help>
                    </Show>
                  </span>
                  <ConfirmButton
                    size="sm"
                    tone="secondary"
                    text="Remove"
                    disabled={action.busy()}
                    title={`Remove ${p.name}?`}
                    confirm="Remove provider"
                    message="Removes this OIDC login button from the sign-in screen."
                    onConfirm={() => removeOidcProvider(p.id)}
                  />
                </li>
              )}
            </For>
          </ul>
        </Show>
      </div>
    </Panel>
  );
}
