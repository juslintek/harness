export interface CtlDeps {
  fetch?: typeof fetch;
  stdout?: (line: string) => void;
  stderr?: (line: string) => void;
  env?: NodeJS.ProcessEnv;
}

interface ParsedCtlArgs {
  help?: boolean;
  list: boolean;
  url: string;
  token: string;
  tool?: string;
  toolArgs: Record<string, unknown>;
}

const USAGE =
  "usage: harness ctl [--url URL] [--token TOKEN] (--list | <tool> [--json '{...}'] [--key val ...])";

function parseScalar(raw: string): unknown {
  if (raw === "true") return true;
  if (raw === "false") return false;
  if (/^-?\d+(?:\.\d+)?$/.test(raw)) return Number(raw);
  return raw;
}

function readFlagValue(args: string[], index: number, flag: string): [string, number] {
  const eq = flag.indexOf("=");
  if (eq !== -1) return [flag.slice(eq + 1), index];
  const next = args[index + 1];
  if (next === undefined) throw new Error(`missing value for ${flag}`);
  return [next, index + 1];
}

function applyToolArg(out: Record<string, unknown>, key: string, rawVal: string): void {
  if (key === "json") {
    const parsed: unknown = JSON.parse(rawVal);
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      throw new Error("--json must be a JSON object");
    }
    Object.assign(out, parsed);
    return;
  }
  out[key] = parseScalar(rawVal);
}

function consumeFlag(state: ParsedCtlArgs, argv: string[], idx: number, arg: string): number {
  const key = arg.slice(2).split("=", 1)[0] ?? "";
  if (!key) throw new Error(`invalid flag: ${arg}`);
  if (key === "url" || key === "token") {
    const [val, nextIdx] = readFlagValue(argv, idx, arg);
    if (key === "url") state.url = val;
    else state.token = val;
    return nextIdx;
  }
  const next = argv[idx + 1];
  if (!arg.includes("=") && (next === undefined || next.startsWith("--"))) {
    state.toolArgs[key] = true;
    return idx;
  }
  const [val, nextIdx] = readFlagValue(argv, idx, arg);
  applyToolArg(state.toolArgs, key, val);
  return nextIdx;
}

function consumeArg(state: ParsedCtlArgs, argv: string[], i: number, arg: string): number {
  if (arg === "--list") {
    state.list = true;
    return i;
  }
  if (arg.startsWith("--")) return consumeFlag(state, argv, i, arg);
  if (state.tool !== undefined) throw new Error(`unexpected argument: ${arg}`);
  state.tool = arg;
  return i;
}

function parseCtlArgs(argv: string[], env: NodeJS.ProcessEnv = process.env): ParsedCtlArgs {
  const state: ParsedCtlArgs = {
    list: false,
    url: env.HARNESS_MCP_URL ?? "",
    token: env.HARNESS_MCP_TOKEN ?? "",
    toolArgs: {},
  };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (!arg) continue;
    if (arg === "-h" || arg === "--help") return { ...state, help: true };
    i = consumeArg(state, argv, i, arg);
  }
  if (!state.url) throw new Error("missing MCP URL (--url or HARNESS_MCP_URL)");
  if (!state.token) throw new Error("missing MCP token (--token or HARNESS_MCP_TOKEN)");
  if (!state.list && !state.tool) throw new Error(USAGE);
  return state;
}

async function rpcPost(
  fetchImpl: typeof fetch,
  url: string,
  token: string,
  method: string,
  params: Record<string, unknown>,
): Promise<Record<string, unknown>> {
  const res = await fetchImpl(url, {
    method: "POST",
    headers: {
      accept: "application/json, text/event-stream",
      "content-type": "application/json",
      authorization: `Bearer ${token}`,
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
  });
  const text = await res.text();
  if (!res.ok) throw new Error(text || `HTTP ${res.status}`);
  if (res.headers.get("content-type")?.includes("text/event-stream")) {
    const line = text.split("\n").find((l) => l.startsWith("data: "));
    if (!line) throw new Error("empty SSE response from MCP server");
    return JSON.parse(line.slice(6)) as Record<string, unknown>;
  }
  return JSON.parse(text) as Record<string, unknown>;
}

async function execParsed(
  parsed: ParsedCtlArgs,
  fetchImpl: typeof fetch,
  out: (line: string) => void,
  errOut: (line: string) => void,
): Promise<number> {
  if (parsed.list) {
    const reply = await rpcPost(fetchImpl, parsed.url, parsed.token, "tools/list", {});
    const tools =
      (reply.result as { tools?: { name: string; description?: string }[] })?.tools ?? [];
    for (const t of tools) out(`${t.name}\t${t.description ?? ""}`);
    return 0;
  }
  const reply = await rpcPost(fetchImpl, parsed.url, parsed.token, "tools/call", {
    name: parsed.tool,
    arguments: parsed.toolArgs,
  });
  if (reply.error) {
    errOut(JSON.stringify(reply.error));
    return 1;
  }
  const result = reply.result as { isError?: boolean; content?: { type: string; text?: string }[] };
  const text = (result.content ?? []).map((c) => c.text ?? "").join("\n");
  if (!result.isError) {
    out(text);
    return 0;
  }
  errOut(text || "tool error");
  return 1;
}

export async function runCtl(argv: string[], deps: CtlDeps = {}): Promise<number> {
  const out = deps.stdout ?? ((line: string) => console.log(line));
  const errOut = deps.stderr ?? ((line: string) => console.error(line));
  let parsed: ParsedCtlArgs;
  try {
    parsed = parseCtlArgs(argv, deps.env ?? process.env);
  } catch (err) {
    errOut(err instanceof Error ? err.message : String(err));
    return 2;
  }
  if (parsed.help) {
    out(USAGE);
    return 0;
  }
  try {
    return await execParsed(parsed, deps.fetch ?? fetch, out, errOut);
  } catch (err) {
    errOut(err instanceof Error ? err.message : String(err));
    return 1;
  }
}
