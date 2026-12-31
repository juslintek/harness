import {
  type BigIntStats,
  closeSync,
  constants,
  fstatSync,
  openSync,
  readSync,
  realpathSync,
  statSync,
} from "node:fs";
import { homedir } from "node:os";
import { dirname, isAbsolute, join, relative, resolve } from "node:path";

export interface SshHost {
  name: string;
  hostName: string;
  user?: string;
  port?: number;
  identityFile?: string;
}

const MAX_BYTES = 256 * 1024;

interface IdentityFiles {
  home: string;
  paths: Set<string>;
  files: Set<string>;
  sources: Map<SshHost, ConfigSource>;
}

interface ConfigSource {
  path: string;
  id: string;
}

function insideDir(dir: string, file: string): boolean {
  const rel = relative(dir, file);
  return rel !== "" && !rel.startsWith("..") && !isAbsolute(rel);
}

function fileId(stat: BigIntStats): string {
  return `${stat.dev}:${stat.ino}`;
}

function remember(identities: IdentityFiles, path: string): void {
  identities.paths.add(resolve(path));
  try {
    const file = realpathSync(path);
    identities.paths.add(file);
    const stat = statSync(file, { bigint: true });
    if (stat.isFile()) identities.files.add(fileId(stat));
  } catch {
    return;
  }
}

function collectIdentities(
  lines: [string, string][],
  dir: string,
  identities: IdentityFiles,
): void {
  for (const [key, file] of lines) {
    if (key !== "identityfile" || file === "none") continue;
    if (isAbsolute(file)) remember(identities, file);
    else if (file.startsWith("~/")) remember(identities, join(identities.home, file.slice(2)));
    else {
      remember(identities, file);
      remember(identities, join(identities.home, file));
      remember(identities, join(dir, file));
    }
  }
}

function readText(
  dir: string,
  candidate: string,
  identities?: IdentityFiles,
): { text: string; source: ConfigSource } | null {
  let fd: number | undefined;
  try {
    if (identities?.paths.has(resolve(candidate))) return null;
    const file = realpathSync(candidate);
    if (!insideDir(dir, file) || identities?.paths.has(file)) return null;
    const stat = statSync(file, { bigint: true });
    if (!stat.isFile() || stat.size > 3 * MAX_BYTES || identities?.files.has(fileId(stat)))
      return null;
    fd = openSync(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
    const opened = fstatSync(fd, { bigint: true });
    if (fileId(opened) !== fileId(stat) || realpathSync(file) !== file) return null;
    const buffer = Buffer.allocUnsafe(3 * MAX_BYTES + 1);
    let offset = 0;
    while (offset < buffer.length) {
      const n = readSync(fd, buffer, offset, buffer.length - offset, null);
      if (n === 0) break;
      offset += n;
    }
    if (offset === buffer.length) return null;
    const text = buffer.toString("utf8", 0, offset);
    return text.length > MAX_BYTES ? null : { text, source: { path: file, id: fileId(opened) } };
  } catch {
    return null;
  } finally {
    if (fd !== undefined) closeSync(fd);
  }
}

function includePaths(arg: string, dir: string): string[] {
  const pattern = arg.startsWith("~/") ? arg.slice(2) : arg;
  const base = isAbsolute(pattern) ? pattern : join(dir, pattern);
  const found = [...new Bun.Glob(base).scanSync({ absolute: true, onlyFiles: true })];
  return found.sort();
}

function beforeComment(line: string): string {
  let quoted = false;
  for (let i = 0; i < line.length; i++) {
    const character = line[i];
    if (character === "\\") {
      i++;
    } else if (character === '"') {
      quoted = !quoted;
    } else if (character === "#" && !quoted && (i === 0 || /\s/.test(line[i - 1] ?? ""))) {
      return line.slice(0, i);
    }
  }
  return line;
}

function splitLine(line: string): [string, string] | null {
  const m = /^\s*([A-Za-z]+)\s*(?:=|\s)\s*(.*?)\s*$/.exec(beforeComment(line));
  const value = m?.[2]?.replace(/^"(.*)"$/, "$1");
  return m?.[1] && value ? [m[1].toLowerCase(), value] : null;
}

function hostsFor(value: string): SshHost[] {
  // A pattern or negation could match many machines; only literal names are listed.
  return value
    .split(/\s+/)
    .filter((n) => !/[*?!]/.test(n))
    .map((name) => ({ name, hostName: name }));
}

function entries(text: string): [string, string][] {
  return text
    .split("\n")
    .filter((line) => !line.trimStart().startsWith("#"))
    .map(splitLine)
    .filter((kv): kv is [string, string] => kv !== null);
}

function parse(lines: [string, string][], dir: string, identities?: IdentityFiles): SshHost[] {
  const hosts: SshHost[] = [];
  let current: SshHost[] = [];
  for (const [key, value] of lines) {
    if (key === "host") {
      current = hostsFor(value);
      hosts.push(...current);
    } else if (key === "match") {
      current = [];
    } else if (key === "include") {
      if (identities) hosts.push(...included(value, dir, identities));
    } else {
      for (const host of current) apply(host, key, value);
    }
  }
  return hosts;
}

function included(value: string, dir: string, identities: IdentityFiles): SshHost[] {
  return value
    .split(/\s+/)
    .flatMap((p) => includePaths(p, dir))
    .flatMap((path) => {
      const config = readText(dir, path, identities);
      if (!config) return [];
      const lines = entries(config.text);
      collectIdentities(lines, dir, identities);
      const hosts = parse(lines, dir);
      for (const host of hosts) identities.sources.set(host, config.source);
      return hosts;
    });
}

function apply(host: SshHost, key: string, value: string): void {
  // ssh keeps the first value it sees for each option.
  if (key === "hostname" && host.hostName === host.name) host.hostName = value;
  else if (key === "user") host.user ??= value;
  else if (key === "identityfile") host.identityFile ??= value;
  else if (key === "port") {
    const port = Number(value);
    if (Number.isInteger(port) && port > 0 && port < 65536) host.port ??= port;
  }
}

export function discoverSsh(configPath: string): SshHost[] {
  let dir: string;
  try {
    dir = realpathSync(dirname(configPath));
  } catch {
    return [];
  }
  const config = readText(dir, configPath);
  if (!config) return [];
  const lines = entries(config.text);
  const identities: IdentityFiles = {
    home: homedir(),
    paths: new Set(),
    files: new Set(),
    sources: new Map(),
  };
  collectIdentities(lines, dir, identities);
  return parse(lines, dir, identities).filter((host) => {
    const source = identities.sources.get(host);
    return !source || (!identities.paths.has(source.path) && !identities.files.has(source.id));
  });
}
