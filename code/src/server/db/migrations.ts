import type { Migration } from "./db";
import instance from "./migrations/001_instance.sql" with { type: "text" };
import logs from "./migrations/002_logs.sql" with { type: "text" };
import agents from "./migrations/003_agents.sql" with { type: "text" };
import mcp from "./migrations/004_mcp.sql" with { type: "text" };
import usage from "./migrations/005_usage.sql" with { type: "text" };
import runs from "./migrations/006_runs.sql" with { type: "text" };
import runPid from "./migrations/007_run_pid.sql" with { type: "text" };
import runPidIdentity from "./migrations/008_run_pid_identity.sql" with { type: "text" };
import auth from "./migrations/009_auth.sql" with { type: "text" };
import orgs from "./migrations/010_orgs.sql" with { type: "text" };
import board from "./migrations/011_board.sql" with { type: "text" };
import chat from "./migrations/012_chat.sql" with { type: "text" };
import wake from "./migrations/013_wake.sql" with { type: "text" };
import identity from "./migrations/014_identity.sql" with { type: "text" };
import wakeSubtask from "./migrations/015_wake_subtask.sql" with { type: "text" };
import profiles from "./migrations/016_profiles.sql" with { type: "text" };
import policies from "./migrations/017_policies.sql" with { type: "text" };
import triageRegistry from "./migrations/018_triage_registry.sql" with { type: "text" };
import hiring from "./migrations/019_hiring.sql" with { type: "text" };
import router from "./migrations/020_router.sql" with { type: "text" };
import budgets from "./migrations/021_budgets.sql" with { type: "text" };
import tracking from "./migrations/022_tracking.sql" with { type: "text" };
import wakeReasons from "./migrations/023_wake_reasons.sql" with { type: "text" };
import runCharge from "./migrations/024_run_charge.sql" with { type: "text" };
import memory from "./migrations/025_memory.sql" with { type: "text" };
import lessons from "./migrations/026_lessons.sql" with { type: "text" };
import wakeRetro from "./migrations/027_wake_retro.sql" with { type: "text" };
import runOrg from "./migrations/028_run_org.sql" with { type: "text" };
import notify from "./migrations/029_notify.sql" with { type: "text" };
import oauth from "./migrations/030_oauth.sql" with { type: "text" };
import oauthConsent from "./migrations/031_oauth_consent.sql" with { type: "text" };
import federation from "./migrations/032_federation.sql" with { type: "text" };
import deploy from "./migrations/033_deploy.sql" with { type: "text" };
import selfupdate from "./migrations/034_selfupdate.sql" with { type: "text" };
import oidc from "./migrations/035_oidc.sql" with { type: "text" };
import oidcIdentities from "./migrations/036_oidc_identities.sql" with { type: "text" };
import peersUniqueKey from "./migrations/037_peers_unique_key.sql" with { type: "text" };
import oidcIdentitiesIssuer from "./migrations/038_oidc_identities_issuer.sql" with {
  type: "text",
};
import agentAccounts from "./migrations/039_agent_accounts.sql" with { type: "text" };
import mobileDevices from "./migrations/040_mobile_devices.sql" with { type: "text" };
import wakeNotBefore from "./migrations/041_wake_not_before.sql" with { type: "text" };
import routeDecisions from "./migrations/042_route_decisions.sql" with { type: "text" };
import privateGitStorage from "./migrations/043_private_git_storage.sql" with { type: "text" };
import desktopAuthorizations from "./migrations/044_desktop_authorizations.sql" with {
  type: "text",
};
import privateGitStorageMode from "./migrations/045_private_git_storage_mode.sql" with {
  type: "text",
};
import toolJobs from "./migrations/046_tool_jobs.sql" with { type: "text" };
import currentAssignmentWake from "./migrations/047_current_assignment_wake.sql" with {
  type: "text",
};
import hireInterviewRounds from "./migrations/048_hire_interview_rounds.sql" with { type: "text" };
import privateRunArtifacts from "./migrations/049_private_run_artifacts.sql" with { type: "text" };
import pendingNoteCreates from "./migrations/050_pending_note_creates.sql" with { type: "text" };
import pendingNoteUpdates from "./migrations/051_pending_note_updates.sql" with { type: "text" };
import federationCopyInbox from "./migrations/052_federation_copy_inbox.sql" with { type: "text" };
import federationFeedRevisionIndex from "./migrations/053_federation_feed_revision_index.sql" with {
  type: "text",
};
import federationNoteDirtyUpsert from "./migrations/054_federation_note_dirty_upsert.sql" with {
  type: "text",
};
import federationProjectChat from "./migrations/055_federation_project_chat.sql" with {
  type: "text",
};
import federationCopyTaskState from "./migrations/056_federation_copy_task_state.sql" with {
  type: "text",
};
import replayProjectNotes from "./migrations/057_replay_project_notes.sql" with { type: "text" };
import cloudflareAccess from "./migrations/058_cloudflare_access.sql" with { type: "text" };

export const migrations: readonly Migration[] = [
  { version: 1, sql: instance },
  { version: 2, sql: logs },
  { version: 3, sql: agents },
  { version: 4, sql: mcp },
  { version: 5, sql: usage },
  { version: 6, sql: runs },
  { version: 7, sql: runPid },
  { version: 8, sql: runPidIdentity },
  { version: 9, sql: auth },
  { version: 10, sql: orgs },
  { version: 11, sql: board },
  { version: 12, sql: chat },
  { version: 13, sql: wake },
  { version: 14, sql: identity },
  { version: 15, sql: wakeSubtask },
  { version: 16, sql: profiles },
  { version: 17, sql: policies },
  { version: 18, sql: triageRegistry },
  { version: 19, sql: hiring },
  { version: 20, sql: router },
  { version: 21, sql: budgets },
  { version: 22, sql: tracking },
  { version: 23, sql: wakeReasons },
  { version: 24, sql: runCharge },
  { version: 25, sql: memory },
  { version: 26, sql: lessons },
  { version: 27, sql: wakeRetro },
  { version: 28, sql: runOrg },
  { version: 29, sql: notify },
  { version: 30, sql: oauth },
  { version: 31, sql: oauthConsent },
  { version: 32, sql: federation },
  { version: 33, sql: deploy },
  { version: 34, sql: selfupdate },
  { version: 35, sql: oidc },
  { version: 36, sql: oidcIdentities },
  { version: 37, sql: peersUniqueKey },
  { version: 38, sql: oidcIdentitiesIssuer },
  { version: 39, sql: agentAccounts },
  { version: 40, sql: mobileDevices },
  { version: 41, sql: wakeNotBefore },
  { version: 42, sql: routeDecisions },
  { version: 43, sql: privateGitStorage },
  { version: 44, sql: desktopAuthorizations },
  { version: 45, sql: privateGitStorageMode },
  { version: 46, sql: toolJobs },
  { version: 47, sql: currentAssignmentWake },
  { version: 48, sql: hireInterviewRounds },
  { version: 49, sql: privateRunArtifacts },
  { version: 50, sql: pendingNoteCreates },
  { version: 51, sql: pendingNoteUpdates },
  { version: 52, sql: federationCopyInbox },
  { version: 53, sql: federationFeedRevisionIndex },
  { version: 54, sql: federationNoteDirtyUpsert },
  { version: 55, sql: federationProjectChat },
  { version: 56, sql: federationCopyTaskState },
  { version: 57, sql: replayProjectNotes },
  { version: 58, sql: cloudflareAccess },
];
