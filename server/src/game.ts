// game.ts — the one game this server is connected to, and how it got there.

import fs from "node:fs";
import { GmodIpc } from "./ipc.js";
import { ensureSteam, injector } from "./injector.js";
import { waitFor } from "./waitFor.js";

export interface LaunchOptions {
  map?: string;
  connect?: string;
  visible?: boolean;
  workshop?: boolean;
  allowMultiple?: boolean;
}

interface Game {
  pid: number;
  ipc: GmodIpc;
  /** Started by gmod_launch (by any agent), as opposed to by the user. */
  launched: boolean;
}

const LAUNCH_OPTIONS = new URL("../launch-options.txt", import.meta.url);

let current: Game | null = null;

export function game(): Game {
  if (!current) throw new Error("Not connected to a game. Call gmod_launch first.");
  return current;
}

async function probe(pid: number) {
  const ipc = new GmodIpc(pid);
  const ping = await ipc.request("ping", {}, 2000).catch(() => null);
  return { ipc, ping: ping?.result as { launched: boolean; hidden: boolean; realm: string } | undefined };
}

export async function status() {
  const games = [];
  for (const { pid, injected } of await injector.list()) {
    const { ipc, ping } = await probe(pid);
    ipc.close();
    games.push({
      pid,
      owner: ping?.launched ? "agent" : "user",
      connected: pid === current?.pid,
      ...(injected && ping ? { hidden: ping.hidden, realm: ping.realm } : {}),
    });
  }
  return { games };
}

// Joining a server with an injected client is only appropriate on the user's own
// machines, so connect is limited to loopback, private and Tailscale addresses.
function assertLocalAddress(address: string) {
  const host = address.replace(/^"|"$/g, "").replace(/:\d+$/, "");
  const local = /^(localhost|127\.\d+\.\d+\.\d+|10\.\d+\.\d+\.\d+|192\.168\.\d+\.\d+|172\.(1[6-9]|2\d|3[01])\.\d+\.\d+|100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d+\.\d+)$/i;
  if (!local.test(host)) throw new Error(`${host} is not a local server address. Only local dedicated servers can be joined.`);
}

/** Throws if a console line would leave the bounds agents are held to. */
export function assertAllowedCommand(line: string) {
  for (const command of line.split(/[;\n]/)) {
    const [name, argument] = command.trim().split(/\s+/);
    if (/^connect$/i.test(name)) assertLocalAddress(argument ?? "");
    if (/^(quit|exit|_restart)$/i.test(name)) {
      throw new Error(`"${name}" saves this game's settings over the user's. Use gmod_close.`);
    }
  }
}

const LOAD_FAILED = /^Disconnected: |^map load failed/i;

async function waitUntilReady(ipc: GmodIpc, realm: "menu" | "client", timeoutMs: number) {
  const result = await waitFor(ipc, { ready: realm, timeoutMs, failOn: realm === "client" ? LOAD_FAILED : undefined });
  if (!result.matched) {
    const place = realm === "menu" ? "the main menu" : "a map";
    throw new Error(`The game did not reach ${place} after ${Math.round(result.elapsedMs / 1000)}s: ${result.lastError ?? "still loading"}`);
  }
  return result.detail;
}

export async function launch(options: LaunchOptions) {
  if (options.map && options.connect) throw new Error("Give map or connect, not both.");
  if (options.connect) assertLocalAddress(options.connect);

  const { games } = await status();
  if (games.length > 0 && !options.allowMultiple) {
    const list = games.map((g) => `process ${g.pid} (${g.owner === "agent" ? "launched by an agent" : "the user's own game"})`);
    throw new Error(`Garry's Mod is already open: ${list.join(", ")}. See allowMultiple.`);
  }

  const args = [
    "-multirun -insecure -windowed",
    fs.readFileSync(LAUNCH_OPTIONS, "utf8").replace(/\s+/g, " ").trim(),
    options.workshop ? "" : "-noworkshop",
    // Raw input would mix the watching user's mouse into the agent's aim.
    options.visible ? "+m_rawinput 0" : "+volume 0",
  ].join(" ");
  await ensureSteam();
  const pid = await injector.launch(!options.visible, args);
  const ipc = new GmodIpc(pid);
  try {
    let detail = await waitUntilReady(ipc, "menu", 60000);
    if (options.map || options.connect) {
      // Two slots make this a multiplayer game: singleplayer skips client prediction.
      const command = options.map ? `maxplayers 2; map ${options.map}` : `connect ${options.connect}`;
      [detail] = await Promise.all([
        waitUntilReady(ipc, "client", 300000),
        ipc.request("console_command", { command }),
      ]);
    }
    current?.ipc.close();
    current = { pid, ipc, launched: true };
    return { pid, ...(detail as object) };
  } catch (e) {
    ipc.close();
    await injector.close(pid).catch(() => {});
    throw e;
  }
}

export async function attach(pid: number) {
  await injector.inject(pid);
  const ipc = new GmodIpc(pid);
  const result = await waitFor(ipc, { ready: "any", timeoutMs: 60000 });
  if (!result.matched) throw new Error(`Could not connect to process ${pid}: ${result.lastError ?? "no response"}`);
  const { result: ping } = await ipc.request("ping");
  current?.ipc.close();
  current = { pid, ipc, launched: ping.launched };
  return { pid, ...(result.detail as object) };
}

export async function close() {
  const { pid, ipc, launched } = game();
  if (!launched) throw new Error("This game was opened by the user, so it is not yours to close.");
  ipc.close();
  current = null;
  const stillOpen = (await injector.list()).some((g) => g.pid === pid);
  if (stillOpen) await injector.close(pid);
  return { closed: pid };
}
