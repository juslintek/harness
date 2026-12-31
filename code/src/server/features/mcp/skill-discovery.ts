import { constants } from "node:fs";
import { lstat, open, opendir, realpath } from "node:fs/promises";
import { join } from "node:path";
import type { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";

const MAX_ENTRIES = 256;
const MAX_RESULTS = 10;
const MAX_HEADER_BYTES = 8 * 1024;
const MAX_BODY_BYTES = 32 * 1024;
const skillName = z
  .string()
  .max(64)
  .regex(/^[a-z0-9]+(?:-[a-z0-9]+)*$/);
const frontmatter = z.object({
  name: skillName,
  description: z.string().trim().min(1).max(1024),
  keywords: z.union([z.string(), z.array(z.string())]).optional(),
});

function missingPath(error: unknown): undefined {
  const code = (error as NodeJS.ErrnoException).code;
  if (code === "ENOENT" || code === "ENOTDIR" || code === "ELOOP") return;
  throw new Error("Unable to read the installed skill catalog");
}

async function skillRoot(harnessHome: string): Promise<string | undefined> {
  const home = await realpath(harnessHome).catch(missingPath);
  if (!home) return;
  const root = join(home, "skills");
  if ((await lstat(root).catch(missingPath))?.isDirectory()) return root;
}

async function readPrefix(
  root: string,
  slug: string,
  maxBytes: number,
): Promise<Buffer | undefined> {
  const directory = join(root, slug);
  if ((await realpath(directory).catch(missingPath)) !== directory) return;
  if (!(await lstat(directory).catch(missingPath))?.isDirectory()) return;

  const path = join(directory, "SKILL.md");
  if (!(await lstat(path).catch(missingPath))?.isFile()) return;

  const file = await open(
    path,
    constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK,
  ).catch(missingPath);
  if (!file) return;
  try {
    if (!(await file.stat()).isFile()) return;
    if ((await realpath(directory).catch(missingPath)) !== directory) return;
    const prefix = Buffer.alloc(maxBytes);
    const { bytesRead } = await file.read(prefix, 0, prefix.length, 0);
    return prefix.subarray(0, bytesRead);
  } finally {
    await file.close();
  }
}

function parseHeader(prefix: Buffer, slug: string) {
  const match = /^(?:\xEF\xBB\xBF)?---[ \t]*\r?\n([\s\S]*?)^---[ \t]*(?:\r?\n|(?![\s\S]))/m.exec(
    prefix.subarray(0, MAX_HEADER_BYTES).toString("latin1"),
  );
  if (match?.index !== 0) return;
  let yaml: unknown;
  try {
    yaml = Bun.YAML.parse(Buffer.from(match[1] ?? "", "latin1").toString("utf8"));
  } catch {
    return;
  }
  const header = frontmatter.safeParse(yaml);
  if (header.success && header.data.name === slug) {
    return { ...header.data, bodyStart: match[0].length };
  }
}

async function searchSkills(harnessHome: string, query: string) {
  const terms = [...new Set(query.toLowerCase().match(/[\p{L}\p{N}]+/gu))];
  const root = await skillRoot(harnessHome);
  if (!root || terms.length === 0) return [];
  const matches: { name: string; description: string; score: number }[] = [];
  const directory = await opendir(root).catch(missingPath);
  let scanned = 0;
  for await (const entry of directory ?? []) {
    if (++scanned > MAX_ENTRIES) break;
    if (!entry.isDirectory() || !skillName.safeParse(entry.name).success) continue;
    const prefix = await readPrefix(root, entry.name, MAX_HEADER_BYTES);
    const header = prefix && parseHeader(prefix, entry.name);
    if (!header) continue;

    const { name, description, keywords } = header;
    const searchable = `${description} ${[keywords ?? ""].flat().join(" ")}`.toLowerCase();
    const score = terms.reduce(
      (total, term) => total + (name.includes(term) ? 2 : Number(searchable.includes(term))),
      0,
    );
    if (score > 0) matches.push({ name, description, score });
  }
  return matches
    .sort((a, b) => b.score - a.score || a.name.localeCompare(b.name))
    .slice(0, MAX_RESULTS)
    .map(({ name, description }) => ({ name, description }));
}

export function registerSkillDiscovery(server: McpServer, harnessHome: string): void {
  server.registerTool(
    "search_skills",
    {
      description: "Search installed skills by keyword and return matching names and descriptions",
      inputSchema: { query: z.string().trim().min(1).max(256) },
      annotations: { readOnlyHint: true },
    },
    async ({ query }) => {
      const skills = await searchSkills(harnessHome, query);
      return { content: [{ type: "text", text: JSON.stringify(skills) }] };
    },
  );

  server.registerTool(
    "read_skill",
    {
      description: "Read the body of one operator-installed skill by its exact name",
      inputSchema: { name: skillName },
      annotations: { readOnlyHint: true },
    },
    async ({ name }) => {
      const root = await skillRoot(harnessHome);
      const prefix = root && (await readPrefix(root, name, MAX_HEADER_BYTES + MAX_BODY_BYTES + 1));
      const header = prefix && parseHeader(prefix, name);
      if (!prefix || !header) {
        return { isError: true, content: [{ type: "text", text: "Skill not found" }] };
      }
      const body = prefix.subarray(header.bodyStart);
      const truncated = body.length > MAX_BODY_BYTES;
      const text = new TextDecoder("utf-8", { ignoreBOM: true }).decode(
        body.subarray(0, MAX_BODY_BYTES),
        {
          stream: truncated,
        },
      );
      return {
        content: [{ type: "text", text: truncated ? `${text}\n[Skill body truncated]` : text }],
      };
    },
  );
}
