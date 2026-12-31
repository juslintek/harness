import { join } from "node:path";

const home = process.env.HARNESS_DESKTOP_FIXTURE_HOME;
if (!home) throw new Error("fixture home was not provided");

export const runAgent = "desktop-fixture";
export const missingRunAgent = "desktop-fixture-missing";

const fixture = {
  id: runAgent,
  name: "Desktop fixture agent",
  lane: "api",
  bin: process.execPath,
  args: [],
  versionArgs: [process.execPath, "--version"],
  loginProbe: null,
  loginArgs: null,
  modeOption: null,
  egress: [],
  stateWrite: [],
  weakerNetworkIsolation: false,
  claudeMeta: false,
};

process.env.HARNESS_TEST = "1";
process.env.HARNESS_TEST_AGENTS = JSON.stringify([
  fixture,
  { ...fixture, id: "desktop-fixture-unlinked", name: "Unlinked fixture agent" },
  { ...fixture, id: missingRunAgent, name: "Uninstalled fixture agent", versionArgs: [join(home, "missing-agent")] },
]);
