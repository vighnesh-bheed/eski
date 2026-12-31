import assert from "node:assert/strict";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { connect } from "node:net";
import { createInterface } from "node:readline";
import * as eski from "eski";
import { ErrorReply } from "redis";

const path = process.env["ESKI_CONTRACT"];
if (path === undefined) throw new Error("run the tests through sdk/contract/harness.py");

export interface Settings {
  host: string;
  port: number;
  plain_port: number;
  labelled_port: number;
  control_port: number;
  contract: string;
  logins: Record<string, string>;
  tokens: Record<string, { statement: string; signature: string; token: string }> & { audience: string };
}
export type Json = null | boolean | number | string | Json[] | { [name: string]: Json };
export type Step = Record<string, any>;

export const settings = JSON.parse(readFileSync(path, "utf8")) as Settings;
export const cases = (JSON.parse(readFileSync(`${settings.contract}/cases.json`, "utf8")) as { cases: { name: string; steps: Step[] }[] }).cases;

export async function control(request: string): Promise<void> {
  const socket = connect(settings.control_port, "127.0.0.1");
  await once(socket, "connect");
  socket.write(`${request}\n`);
  for await (const line of createInterface({ input: socket })) {
    socket.destroy();
    assert.equal(line, "ok");
    return;
  }
  throw new Error("the control channel closed");
}

const ports: Record<string, number> = { plain: settings.plain_port, labelled: settings.labelled_port };

export function options(step: Step): eski.EskiOptions {
  const login = step["login"] as string | null | undefined;
  return {
    socket: { host: settings.host, port: ports[String(step["server"])] ?? settings.port, reconnectStrategy: 20 },
    ...(login ? { username: login, password: (step["password"] as string | undefined) ?? settings.logins[login] ?? "" } : {}),
    ...(step["mode"] === "fixed" ? { fixedOwner: step["owner"] as string } : {}),
    ...(step["mode"] === "ordinary" ? { ordinary: true } : {}),
  };
}

export function plain(value: unknown): Json {
  if (value instanceof ErrorReply || value instanceof eski.EskiError) return { $error: eski.errorCode(value) ?? "" };
  if (Buffer.isBuffer(value)) return value.toString();
  if (Array.isArray(value)) return value.map(plain);
  if (value !== null && typeof value === "object") return Object.fromEntries(Object.entries(value).map(([name, item]) => [name, plain(item)]));
  return value as Json;
}

export function matches(expected: Json, actual: Json | undefined): boolean {
  if (Array.isArray(expected)) {
    return Array.isArray(actual) && expected.length === actual.length && expected.every((item, at) => matches(item, actual[at]));
  }
  if (expected !== null && typeof expected === "object") {
    if (actual === null || typeof actual !== "object" || Array.isArray(actual)) return false;
    return Object.entries(expected).every(([name, item]) => name in actual && matches(item, actual[name]));
  }
  if (typeof expected === "number" && typeof actual === "number") return Math.abs(expected - actual) <= 1e-5 * Math.max(1, Math.abs(expected));
  return expected === actual;
}
