import type { RedisArgument } from "redis";
import { REFUSED, RETRYABLE, UNSCOPED } from "./contract.ts";
import { EskiError } from "./errors.ts";

function word(value: RedisArgument | undefined): string {
  return value === undefined ? "" : (typeof value === "string" ? value : value.toString("latin1")).toLowerCase();
}

export interface Command {
  readonly retryable: boolean;
  readonly unscoped: boolean;
}

export function inspect(args: readonly RedisArgument[]): Command & { readonly names: readonly [string, string] } {
  const [first = "", second] = word(args[0]).trim().split(/\s+/);
  const joined = `${first}|${second ?? word(args[1])}`;
  return { names: [first, joined], retryable: RETRYABLE.has(first) || RETRYABLE.has(joined), unscoped: UNSCOPED.has(first) };
}

export function check(args: readonly RedisArgument[], allowed: ReadonlySet<string>): Command {
  if (!Array.isArray(args) || args.some((value) => typeof value !== "string" && !Buffer.isBuffer(value))) {
    throw new EskiError("command_refused", "a command is an array of strings and buffers");
  }
  const found = inspect(args);
  if (found.names[0] === "") throw new EskiError("command_refused", "a command needs a name");
  for (const name of found.names) {
    const group = REFUSED.get(name);
    if (group !== undefined && !allowed.has(name)) {
      throw new EskiError("command_refused", `${name.replace("|", " ").toUpperCase()} is not sent through a scoped client (${group} command)`);
    }
  }
  return found;
}
