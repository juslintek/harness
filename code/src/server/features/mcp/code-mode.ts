import { McpServer, type ToolCallback } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import type { HarnessToolName } from "../../../shared/harness-tools";

interface Reply {
  isError?: true;
  content: { type: "text"; text: string }[];
  [key: string]: unknown;
}

type ToolHandler = (args: Record<string, unknown>) => Promise<Reply> | Reply;

interface CapturedTool {
  description: string;
  shape: z.ZodRawShape;
  cb: ToolHandler;
}

const MAX_BATCH_STEPS = 20;
const REF_RE = /^\$([A-Za-z0-9_-]+)(?:\.([A-Za-z0-9_.-]+))?$/;

const execShape = {
  action: z.enum(["list", "schema", "call", "batch"]),
  tool: z.string().optional(),
  argsJson: z.string().optional(),
  callsJson: z.string().optional(),
};

const batchStepSchema = z.object({
  tool: z.string().min(1),
  args: z.record(z.string(), z.unknown()).optional(),
  as: z.string().min(1).optional(),
});

const textReply = (text: string, isError?: true): Reply => ({
  ...(isError ? { isError } : {}),
  content: [{ type: "text", text }],
});

function parseArgsJson(raw?: string): Record<string, unknown> | string {
  if (!raw?.trim()) return {};
  try {
    const parsed: unknown = JSON.parse(raw);
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
      return "argsJson must be a JSON object";
    }
    return parsed as Record<string, unknown>;
  } catch {
    return "argsJson is not valid JSON";
  }
}

function lookupPath(root: unknown, path?: string): { found: boolean; value: unknown } {
  if (!path) return { found: true, value: root };
  let cur: unknown = root;
  for (const part of path.split(".")) {
    if (cur === null || typeof cur !== "object") return { found: false, value: undefined };
    if (Array.isArray(cur)) {
      const idx = Number(part);
      if (!Number.isInteger(idx) || idx < 0 || idx >= cur.length) {
        return { found: false, value: undefined };
      }
      cur = cur[idx];
    } else {
      if (!(part in cur)) return { found: false, value: undefined };
      cur = (cur as Record<string, unknown>)[part];
    }
  }
  return { found: true, value: cur };
}

function resolveValue(val: unknown, ctx: Record<string, unknown>): unknown {
  if (typeof val === "string") {
    const match = REF_RE.exec(val);
    if (!match) return val;
    const [, alias = "", path] = match;
    if (!(alias in ctx)) throw new Error(`unresolved batch reference: ${val}`);
    const hit = lookupPath(ctx[alias], path);
    if (!hit.found) throw new Error(`unresolved batch reference: ${val}`);
    return hit.value;
  }
  if (Array.isArray(val)) return val.map((item) => resolveValue(item, ctx));
  if (val !== null && typeof val === "object") {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(val)) out[k] = resolveValue(v, ctx);
    return out;
  }
  return val;
}

async function runToolCall(
  tools: Map<string, CapturedTool>,
  toolName: string | undefined,
  rawArgs: Record<string, unknown>,
): Promise<Reply> {
  if (!toolName) return textReply("tool is required for call", true);
  const entry = tools.get(toolName);
  if (!entry) return textReply(`unknown tool: ${toolName}`, true);
  const parsed = z.object(entry.shape).safeParse(rawArgs);
  if (!parsed.success) {
    return textReply(
      parsed.error.issues.map((i) => `${i.path.join(".")}: ${i.message}`).join("; "),
      true,
    );
  }
  return await entry.cb(parsed.data as Record<string, unknown>);
}

function parseStepResult(reply: Reply): unknown {
  const first = reply.content[0]?.text ?? "";
  try {
    return JSON.parse(first);
  } catch {
    return first;
  }
}

function parseBatchSteps(rawCalls?: string): z.infer<typeof batchStepSchema>[] | string {
  if (!rawCalls?.trim()) return "callsJson is required for batch";
  try {
    const parsed: unknown = JSON.parse(rawCalls);
    const steps = z.array(batchStepSchema).min(1).max(MAX_BATCH_STEPS).safeParse(parsed);
    return steps.success ? steps.data : "callsJson must be an array of 1..20 call specs";
  } catch {
    return "callsJson is not valid JSON";
  }
}

async function runSingleStep(
  tools: Map<string, CapturedTool>,
  step: z.infer<typeof batchStepSchema>,
  ctx: Record<string, unknown>,
): Promise<{ ok: true; value: unknown } | { ok: false; error: unknown }> {
  let resolved: Record<string, unknown>;
  try {
    resolved = resolveValue(step.args ?? {}, ctx) as Record<string, unknown>;
  } catch (err) {
    return { ok: false, error: err instanceof Error ? err.message : String(err) };
  }
  const res = await runToolCall(tools, step.tool, resolved);
  const parsed = parseStepResult(res);
  return res.isError ? { ok: false, error: parsed } : { ok: true, value: parsed };
}

async function runBatch(tools: Map<string, CapturedTool>, rawCalls?: string): Promise<Reply> {
  const steps = parseBatchSteps(rawCalls);
  if (typeof steps === "string") return textReply(steps, true);
  const ctx: Record<string, unknown> = {};
  const completed: { tool: string; as?: string; result: unknown }[] = [];
  for (let i = 0; i < steps.length; i++) {
    const step = steps[i];
    if (!step) continue;
    const outcome = await runSingleStep(tools, step, ctx);
    if (!outcome.ok) {
      return textReply(JSON.stringify({ failedStep: i, error: outcome.error, completed }), true);
    }
    if (step.as) ctx[step.as] = outcome.value;
    completed.push({ tool: step.tool, ...(step.as ? { as: step.as } : {}), result: outcome.value });
  }
  return textReply(JSON.stringify({ steps: completed }));
}

function schemaForTool(
  tools: Map<string, CapturedTool>,
  visible: Set<string>,
  name?: string,
): Reply {
  if (!name) return textReply("tool is required for schema", true);
  const entry = tools.get(name);
  if (!entry) return textReply(`unknown tool: ${name}`, true);
  if (!visible.has(name)) return textReply(`tool not permitted: ${name}`, true);
  const jsonSchema = z.toJSONSchema(z.object(entry.shape));
  return textReply(
    JSON.stringify({ name, description: entry.description, inputSchema: jsonSchema }),
  );
}

export function buildCodeModeServer(
  populate: (registrar: McpServer, allowed: Set<string>) => void,
  allowed: Set<string>,
): { server: McpServer; visible: Set<string> } {
  const tools = new Map<string, CapturedTool>();
  const collector = {
    registerTool(
      name: string,
      config: { description?: string; inputSchema?: z.ZodRawShape },
      cb: ToolHandler,
    ) {
      tools.set(name, {
        description: config.description ?? "",
        shape: config.inputSchema ?? {},
        cb,
      });
    },
  } as unknown as McpServer;
  populate(collector, allowed);

  const server = new McpServer({ name: "harness", version: "1.0.0" });
  const execName: HarnessToolName = "harness_exec";
  server.registerTool(
    execName,
    {
      description:
        "Run Harness tools: list (available names), schema (tool), call (tool + argsJson), or batch (callsJson with $alias refs).",
      inputSchema: execShape,
    },
    (async (args: z.infer<z.ZodObject<typeof execShape>>): Promise<Reply> => {
      if (args.action === "list") {
        const lines = [...tools.entries()]
          .filter(([name]) => allowed.has(name))
          .sort(([a], [b]) => a.localeCompare(b))
          .map(([name, entry]) => `${name}: ${entry.description}`);
        return textReply(lines.join("\n"));
      }
      if (args.action === "schema") return schemaForTool(tools, allowed, args.tool);
      if (args.action === "batch") return runBatch(tools, args.callsJson);
      const parsedArgs = parseArgsJson(args.argsJson);
      if (typeof parsedArgs === "string") return textReply(parsedArgs, true);
      return runToolCall(tools, args.tool, parsedArgs);
    }) as unknown as ToolCallback<typeof execShape>,
  );
  return { server, visible: new Set([execName]) };
}
