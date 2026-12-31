import { appendFileSync, readFileSync } from "node:fs";
import { join } from "node:path";

function unquote(command: string): string[] {
  const words: string[] = [];
  while (command.length > 0) {
    if (command[0] !== "'") throw new Error("expected a quoted SSH argument");
    let word = "";
    while (true) {
      const end = command.indexOf("'", 1);
      if (end === -1) throw new Error("unclosed SSH argument");
      word += command.slice(1, end);
      command = command.slice(end + 1);
      if (!command.startsWith("\\''")) break;
      word += "'";
      command = command.slice(2);
    }
    words.push(word);
    if (command.length === 0) break;
    if (command[0] !== " ") throw new Error("expected SSH argument separator");
    command = command.slice(1);
  }
  return words;
}

function log(entry: object): void {
  const root = process.env.HOME;
  if (!root) throw new Error("fixture HOME is missing");
  appendFileSync(join(root, "calls.jsonl"), `${JSON.stringify(entry)}\n`);
}

function ssh(args: string[]): void {
  const [alias, command] = args;
  if (args.length !== 2 || alias !== "fixture" || !command)
    throw new Error("unexpected SSH target");
  const words = unquote(command);
  log({ type: "ssh", words });
  switch (words[0]) {
    case "uname":
      if (words[1] !== "-s") throw new Error("unexpected uname command");
      console.log("Linux");
      break;
    case "printenv":
      if (words[1] !== "HOME") throw new Error("unexpected printenv command");
      console.log("/home/fixture");
      break;
    case "curl":
      if (words.join(" ") !== "curl -fsS --max-time 2 http://localhost:4911/api/health")
        throw new Error("unexpected health probe");
      console.log(JSON.stringify({ ok: true, instanceId: "deployed-fixture" }));
      break;
    case "mkdir":
    case "chmod":
    case "rmdir":
    case "systemctl":
      break;
    case "sh":
      if (!["harness-publish", "harness-remove-stage"].includes(words[3] ?? ""))
        throw new Error("unexpected staged upload operation");
      break;
    default:
      throw new Error("unexpected fixture command");
  }
}

function scp(args: string[]): void {
  const [local, remote] = args;
  if (args.length !== 2 || !local || !remote?.startsWith("fixture:/home/fixture/"))
    throw new Error("unexpected SCP target");
  log({ type: "scp", remote, content: readFileSync(local).toString("base64") });
}

export const helperPath: string = import.meta.path;

if (import.meta.main) {
  const [mode, ...argv] = process.argv.slice(2);
  const separator = argv.indexOf("--");
  const options = argv.slice(0, separator);
  if (
    separator === -1 ||
    !options.includes("HostName=fixture.invalid") ||
    !options.includes("StrictHostKeyChecking=yes")
  ) {
    throw new Error("missing pinned fixture connection options");
  }
  if (mode === "ssh") ssh(argv.slice(separator + 1));
  else if (mode === "scp") scp(argv.slice(separator + 1));
  else throw new Error("unrecognized fixture executable");
}
