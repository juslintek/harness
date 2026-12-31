import { expect, test } from "bun:test";
import { mkdir, mkdtemp, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { InMemoryTransport } from "@modelcontextprotocol/sdk/inMemory.js";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { registerSkillDiscovery } from "./skill-discovery";

test("searches installed frontmatter and reads only the requested skill body", async () => {
  const home = await mkdtemp(join(tmpdir(), "harness-skill-discovery-"));
  const server = new McpServer({ name: "test", version: "1.0.0" });
  const client = new Client({ name: "test", version: "1.0.0" });
  const [clientTransport, serverTransport] = InMemoryTransport.createLinkedPair();
  try {
    registerSkillDiscovery(server, home);
    await server.connect(serverTransport);
    await client.connect(clientTransport);
    const search = (query: string) =>
      client.callTool({ name: "search_skills", arguments: { query } });
    const read = (name: string) => client.callTool({ name: "read_skill", arguments: { name } });
    expect((await search("deploy")).content).toEqual([{ type: "text", text: "[]" }]);

    await mkdir(join(home, "skills", "release-guide"), { recursive: true });
    await mkdir(join(home, "skills", "symlink-file"), { recursive: true });
    await mkdir(join(home, "outside"));
    const body = "# Release procedure\n\nPrivate-body-token.\n";
    await writeFile(
      join(home, "skills", "release-guide", "SKILL.md"),
      `---\nname: release-guide\ndescription: >\n  Release checklist\nkeywords: [deploy]\n---\n${body}`,
    );
    const outsideSkill = join(home, "outside", "SKILL.md");
    await writeFile(outsideSkill, "---\nname: outside\ndescription: deploy\n---\nOutside body");
    await symlink(join(home, "outside"), join(home, "skills", "outside"));
    const externalFile = join(home, "outside", "symlink-target.md");
    await writeFile(
      externalFile,
      "---\nname: symlink-file\ndescription: deploy\n---\nOutside body",
    );
    await symlink(externalFile, join(home, "skills", "symlink-file", "SKILL.md"));

    expect((await search("deploy")).content).toEqual([
      { type: "text", text: '[{"name":"release-guide","description":"Release checklist"}]' },
    ]);
    expect((await search("Private-body-token")).content).toEqual([{ type: "text", text: "[]" }]);
    expect((await read("release-guide")).content).toEqual([{ type: "text", text: body }]);
    for (const name of ["release", "outside", "symlink-file", "../outside"]) {
      expect((await read(name)).isError).toBe(true);
    }
  } finally {
    await client.close();
    await server.close();
    await rm(home, { recursive: true, force: true });
  }
});
