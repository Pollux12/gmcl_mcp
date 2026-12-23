// injector.ts — thin wrapper around injector.exe, which prints one JSON object.

import { execFile } from "node:child_process";
import { promisify } from "node:util";
import path from "node:path";
import { fileURLToPath } from "node:url";
import fs from "node:fs";

const execFileAsync = promisify(execFile);
const __dirname = path.dirname(fileURLToPath(import.meta.url));

export interface RunningGame {
  pid: number;
  injected: boolean;
}

// Search order for injector.exe: env override, then a few common build output
// locations relative to the server package.
function resolveInjectorPath(): string {
  const candidates = [
    process.env.GMOD_MCP_INJECTOR,
    path.resolve(__dirname, "..", "..", "build", "bin", "Release", "injector.exe"),
    path.resolve(__dirname, "..", "..", "build", "bin", "Debug", "injector.exe"),
    path.resolve(__dirname, "..", "bin", "injector.exe"),
  ];
  const found = candidates.find((c) => c && fs.existsSync(c));
  if (!found) {
    throw new Error("injector.exe not found. Build the native project (scripts/build.ps1) or set GMOD_MCP_INJECTOR to its path.");
  }
  return found;
}

async function run(...args: string[]): Promise<any> {
  // A logical failure still prints JSON, alongside a non-zero exit code.
  const stdout = await execFileAsync(resolveInjectorPath(), args, { windowsHide: true }).then(
    (r) => r.stdout,
    (e) => {
      if (e?.stdout) return String(e.stdout);
      throw e;
    }
  );
  const result = JSON.parse(stdout.trim());
  if (!result.ok) throw new Error(result.error);
  return result;
}

export const injector = {
  list: async (): Promise<RunningGame[]> => (await run("list")).games,
  launch: async (hidden: boolean, args: string): Promise<number> =>
    (await run("launch", hidden ? "hidden" : "visible", args)).pid,
  inject: (pid: number): Promise<void> => run("inject", String(pid)),
  close: (pid: number): Promise<void> => run("close", String(pid)),
};
