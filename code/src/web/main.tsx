import { render } from "preact";
import { useEffect, useState } from "preact/hooks";
import { AgentsPage } from "./features/agents/agents-page";
import { ApprovalPage } from "./features/approvals/approval-page";
import { PendingApprovals } from "./features/approvals/approvals";
import { AccountPage } from "./features/auth/account-page";
import { DesktopAuthorization } from "./features/auth/desktop-authorization";
import { EnrollPage } from "./features/auth/enroll-page";
import { LoginPage } from "./features/auth/login-page";
import { canDecideApprovals, me, refreshMe } from "./features/auth/me";
import { BoardPage } from "./features/board/board-page";
import { ChatPage } from "./features/chat/chat-page";
import { DashboardPage } from "./features/dashboard/dashboard-page";
import { DeployPage } from "./features/deploy/deploy-page";
import { FederationPage } from "./features/federation/federation-page";
import { HiringPage } from "./features/hiring/hiring-page";
import { IntegrationsPage } from "./features/integrations/integrations-page";
import { LogsPage } from "./features/logs/logs-page";
import { MemoryPage } from "./features/memory/memory-page";
import { ConsentPage } from "./features/oauth/consent-page";
import { OrgPage } from "./features/orgs/org-page";
import { selectedSlug } from "./features/orgs/org-switcher";
import { PoliciesPage } from "./features/policies/policies-page";
import { RunPage } from "./features/runs/run-page";
import { RunsPage } from "./features/runs/runs-page";
import { SearchPage } from "./features/search/search-page";
import { UpdatesPage } from "./features/selfupdate/selfupdate-page";
import { Header } from "./header";
import { rawRouteHash, routeParts } from "./route";

function OrgRoute({ parts }: { parts: string[] }): preact.JSX.Element {
  const slug = parts[1] ?? "";
  if (parts[2] === "chat") return <ChatPage slug={slug} />;
  if (parts[2] === "settings") return <OrgPage slug={slug} />;
  if (parts[2] === "dashboard") return <DashboardPage slug={slug} />;
  if (parts[2] === "hiring") return <HiringPage slug={slug} {...(parts[3] && { id: parts[3] })} />;
  if (parts[2] === "policies") return <PoliciesPage slug={slug} />;
  if (parts[2] === "memory") return <MemoryPage key={slug} slug={slug} />;
  // Keyed so switching org remounts the page: its results, filters and in-flight guard belong to one org.
  if (parts[2] === "logs") return <LogsPage key={slug} slug={slug} />;
  const taskNumber = Number(parts[4]);
  return (
    <BoardPage
      slug={slug}
      {...(parts[3] && { projectId: parts[3] })}
      {...(taskNumber > 0 && { taskNumber })}
    />
  );
}

// The single page answers 404 itself to anyone who may not decide it, so no client-side role check.
function ApprovalsRoute({ id }: { id: string | undefined }): preact.JSX.Element {
  if (id) return <ApprovalPage id={id} key={id} />;
  return canDecideApprovals(me.value) ? <PendingApprovals /> : <p class="muted">Not available.</p>;
}

// Pages of the signed-in person, not tied to an org or to instance admin.
function ownRoute(parts: string[]): preact.JSX.Element | null {
  if (parts[0] === "account") return <AccountPage />;
  return parts[0] === "oauth" && parts[1]?.startsWith("consent") ? <ConsentPage /> : null;
}

// Instance admin pages; the API refuses everyone else too, this only keeps the screens out of sight.
function adminRoute(parts: string[]): preact.JSX.Element | null {
  if (parts[0] === "agents") return <AgentsPage />;
  if (parts[0] === "search") return <SearchPage />;
  if (parts[0] === "integrations") return <IntegrationsPage />;
  if (parts[0] === "federation") return <FederationPage />;
  if (parts[0] === "deploy") return <DeployPage />;
  if (parts[0] === "updates") return <UpdatesPage />;
  if (parts[0] === "runs" && parts[1]) return <RunPage id={parts[1]} key={parts[1]} />;
  return parts[0] === "runs" || parts.length === 0 ? <RunsPage /> : null;
}

function Page(): preact.JSX.Element {
  const parts = routeParts();
  const admin = me.value?.user.instanceAdmin === true;
  if (parts[0] === "o" && parts[1]) return <OrgRoute parts={parts} />;
  const own = ownRoute(parts);
  if (own) return own;
  if (parts[0] === "approvals") return <ApprovalsRoute id={parts[1]} />;
  const adminPage = admin ? adminRoute(parts) : null;
  if (adminPage) return adminPage;
  const slug = selectedSlug();
  return slug ? <OrgRoute parts={["o", slug]} /> : <p class="muted">No organisation yet.</p>;
}

function App(): preact.JSX.Element {
  const parts = routeParts();
  const rawHash = rawRouteHash();
  const [loadError, setLoadError] = useState<string | null>(null);
  const [loadAttempt, setLoadAttempt] = useState(0);
  const desktopRoute = /^#\/desktop\/authorize(?:\/|$)/.test(rawHash);
  const loggedIn = me.value !== null;
  useEffect(() => {
    let live = true;
    const shouldLoad = !me.value && parts[0] !== "login" && parts[0] !== "enroll";
    setLoadError(null);
    if (shouldLoad) {
      refreshMe({ isCurrent: () => live && location.hash === rawHash && me.value === null }).catch(
        (err: unknown) => {
          if (live && location.hash === rawHash && me.value === null)
            setLoadError(err instanceof Error ? err.message : String(err));
        },
      );
    }
    return () => {
      live = false;
    };
  }, [rawHash, loadAttempt]);
  let body: preact.JSX.Element;
  if (parts[0] === "login") body = <LoginPage />;
  else if (parts[0] === "enroll" && parts[1]) body = <EnrollPage code={parts[1]} key={parts[1]} />;
  else if (desktopRoute && loggedIn)
    body = <DesktopAuthorization requestId={parts[2] ?? ""} key={rawHash} />;
  else if (loggedIn) body = <Page />;
  else if (loadError)
    body = (
      <div class="auth-page">
        <p class="error" role="alert">
          Cannot load your account: {loadError}
        </p>
        <button type="button" onClick={() => setLoadAttempt((attempt) => attempt + 1)}>
          Retry
        </button>
      </div>
    );
  else body = <p class="muted">Loading…</p>;
  return (
    <>
      {!desktopRoute && <Header />}
      <main>{body}</main>
    </>
  );
}

const root = document.getElementById("app");
if (root) render(<App />, root);

if ("serviceWorker" in navigator) {
  navigator.serviceWorker.register("/sw.js", { scope: "/" }).catch((err: unknown) => {
    console.warn("service worker not registered", err);
  });
}

// Bun's HTML bundler cannot resolve a manifest href served by the server, so the link is added here.
const manifest = document.createElement("link");
manifest.rel = "manifest";
manifest.href = "/manifest.webmanifest";
document.head.append(manifest);
