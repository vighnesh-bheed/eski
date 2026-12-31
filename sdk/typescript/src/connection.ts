import { AsyncLocalStorage } from "node:async_hooks";
import { ErrorReply, RESP_TYPES, type RedisArgument, type RedisClientPoolType, type RedisClientType } from "redis";
import { EskiError, certain, isLost, translate } from "./errors.ts";
import { check, inspect } from "./guard.ts";
import { type Scope, currentScope } from "./scope.ts";

export type Mode = "scoped" | "fixed" | "ordinary" | "admin";
export interface Identity {
  readonly mode: Mode;
  readonly owner?: string;
}

export interface Outgoing {
  readonly prefix: readonly string[];
  readonly allowed: ReadonlySet<string>;
  readonly scope: Scope | undefined;
}

type Args = RedisArgument[];
type Queued = { args: Args };
type Client = RedisClientType;
type Internals = {
  sendCommand(args: Args, options?: object): Promise<unknown>;
  _executeMulti(commands: Queued[], database?: number): Promise<unknown[]>;
  _executePipeline(commands: Queued[], database?: number): Promise<unknown[]>;
};

export const outgoing = new AsyncLocalStorage<Outgoing>();
export const ORDERED = { typeMapping: { [RESP_TYPES.MAP]: Map } };
export const NOTHING: ReadonlySet<string> = new Set();
const WATCHING: ReadonlySet<string> = new Set(["watch", "unwatch"]);
const STATEFUL = [
  "subscribe", "SUBSCRIBE", "unsubscribe", "UNSUBSCRIBE", "pSubscribe", "PSUBSCRIBE", "pUnsubscribe", "PUNSUBSCRIBE",
  "sSubscribe", "SSUBSCRIBE", "sUnsubscribe", "SUNSUBSCRIBE", "monitor", "MONITOR", "select", "SELECT", "quit", "QUIT", "disconnect", "duplicate",
  "legacy", "createPool", "close", "destroy",
] as const;

function state(): Outgoing {
  const found = outgoing.getStore();
  if (found === undefined) throw new EskiError("scope_missing", "the command did not pass through an Eski client");
  return found;
}

export async function verify(client: Pick<Internals, "sendCommand">, identity: Identity): Promise<void> {
  if (identity.mode === "ordinary") return;
  const facts = (await client.sendCommand(["LABEL", "WHOAMI"], ORDERED)) as Map<string, unknown>;
  if (!facts.has("owners")) throw new EskiError("access_control_unavailable", "the server runs without owners");
  if (identity.mode === "fixed") {
    if (String(facts.get("owners")) !== "fixed" || String(facts.get("owner")) !== identity.owner) {
      throw new EskiError("identity_mismatch", "the login is not bound to the expected owner");
    }
  } else if (identity.mode === "admin") {
    if (!facts.get("top") || !facts.get("owner-operator")) throw new EskiError("operator_required", "the login is not an operator of owners");
  } else if (facts.get("owner-operator")) {
    throw new EskiError("identity_mismatch", "the login belongs to the operator; use the administrative client");
  } else if (String(facts.get("owners")) === "fixed") {
    throw new EskiError("identity_mismatch", "the login belongs to one owner; name that owner as the fixed owner");
  }
}

type Waiter = (error?: EskiError) => void;

function baseOf(client: Client): Client {
  return (client as unknown as { _self: Client })._self;
}

export class Lease {
  readonly #identity: Identity;
  readonly #wait: number;
  readonly #waiting = new WeakMap<Client, Set<Waiter>>();
  readonly #verified = new WeakMap<Client, number>();
  readonly #direct = new WeakMap<Client, Internals["sendCommand"]>();

  constructor(identity: Identity, wait: number) {
    this.#identity = identity;
    this.#wait = wait;
  }

  async run<T>(pool: Pick<RedisClientPoolType, "execute">, current: Outgoing, task: (client: Client) => T | Promise<T>): Promise<T> {
    const caller = AsyncLocalStorage.snapshot();
    const work = async (client: Client) => {
      const base = baseOf(client);
      if (!this.#waiting.has(base)) {
        this.#watch(client);
        this.#hook(base);
      }
      await this.#prepare(base);
      try {
        return await outgoing.run(current, async () => task(client));
      } finally {
        await this.#release(base, current);
      }
    };
    let started = false;
    try {
      return await pool.execute((leased) => {
        started = true;
        return caller(work, leased as unknown as Client);
      }) as T;
    } catch (error) {
      throw started ? error : translate(error, false);
    }
  }

  async #prepare(base: Client): Promise<void> {
    if (!base.isReady) await this.#ready(base);
    if (this.#verified.get(base) === base.socketEpoch) return;
    const epoch = base.socketEpoch;
    try {
      await verify({ sendCommand: this.#direct.get(base) as Internals["sendCommand"] }, this.#identity);
    } catch (error) {
      throw translate(error, false);
    }
    this.#verified.set(base, epoch);
  }

  async #release(base: Client, current: Outgoing): Promise<void> {
    if (!base.isWatching) return;
    if (base.isReady) await outgoing.run(current, async () => base.unwatch()).catch(() => undefined);
    if (base.isWatching) base.emit("terminated", new EskiError("connection_lost", "the connection still watches keys"));
  }

  #ready(client: Client): Promise<void> {
    return new Promise((resolve, reject) => {
      const waiting = this.#waiting.get(baseOf(client)) ?? new Set();
      const settle: Waiter = (error) => {
        clearTimeout(timer);
        waiting.delete(settle);
        if (error === undefined) resolve();
        else reject(error);
      };
      const timer = setTimeout(() => settle(new EskiError("connection_lost", "the server cannot be reached")), this.#wait);
      waiting.add(settle);
    });
  }

  #watch(client: Client): void {
    const waiting = new Set<Waiter>();
    this.#waiting.set(baseOf(client), waiting);
    client.on("ready", () => { for (const settle of [...waiting]) settle(); });
    client.on("error", (error: unknown) => {
      const found = translate(error, false);
      if (found instanceof EskiError && found.code === "authentication_failed") for (const settle of [...waiting]) settle(found);
    });
  }

  #guard(args: Args): { args: Args; retryable: boolean } {
    const { prefix, allowed, scope } = state();
    if (this.#identity.mode === "ordinary" || this.#identity.mode === "admin") return { args, retryable: inspect(args).retryable };
    const command = check(args, allowed);
    const around = currentScope();
    if (around !== undefined && around !== scope && !(scope !== undefined && around.equals(scope))) {
      throw new EskiError("scope_conflict", "the scope around the call differs from the scope of the connection");
    }
    if (scope === undefined && !command.unscoped && this.#identity.mode === "scoped") throw new EskiError("scope_missing", "no scope is bound");
    const words = typeof args[0] === "string" ? args[0].trim().split(/\s+/) : [args[0] as Buffer];
    return { args: command.unscoped ? args : [...prefix, ...words, ...args.slice(1)], retryable: command.retryable };
  }

  #hook(client: Client): void {
    const inner = client as unknown as Internals;
    const send = inner.sendCommand.bind(client);
    this.#direct.set(client, send);
    const pipeline = inner._executePipeline;
    const guard = (args: Args) => this.#guard(args).args;
    const deliver = async (args: Args, options: object | undefined) => {
      const command = this.#guard(args);
      await this.#prepare(client);
      try {
        return await send(command.args, options);
      } catch (error) {
        if (!command.retryable || !isLost(error)) throw translate(error, !command.retryable);
      }
      await this.#prepare(client);
      try {
        return await send(command.args, options);
      } catch (error) {
        throw translate(error, false);
      }
    };
    const outer = this;
    const own: Internals & ThisType<{ _commandOptions?: object }> = {
      sendCommand: (args, options) => {
        if (outgoing.getStore() === undefined && inspect(args).names[0] === "ping") return send(args, options);
        return deliver(args, options);
      },
      async _executePipeline(commands, database) {
        if (database !== undefined) throw new EskiError("command_refused", "SELECT is not sent through a pipeline");
        const ready = commands.map(({ args }) => guard(args));
        await outer.#prepare(client);
        const settled = await Promise.allSettled(ready.map((args) => send(args, this._commandOptions)));
        const unsent = settled.every((result) => result.status === "rejected" && certain(result.reason));
        return settled.map((result) => {
          if (result.status === "fulfilled") return result.value;
          if (result.reason instanceof ErrorReply) return result.reason;
          throw translate(result.reason, true, !unsent);
        });
      },
      async _executeMulti(commands, database) {
        if (database !== undefined) throw new EskiError("command_refused", "SELECT is not sent in a transaction");
        const ready = commands.map(({ args }) => ({ args: guard(args) }));
        const bound = client.isWatching;
        try {
          await outer.#prepare(client);
          if (client.isDirtyWatch) throw new EskiError("transaction_aborted", "the connection was replaced after WATCH");
          const { prefix } = state();
          const replies = await pipeline.call(this as unknown as Internals, [{ args: [...prefix, "MULTI"] }, ...ready, { args: [...prefix, "EXEC"] }]);
          const result = replies.at(-1);
          if (result instanceof ErrorReply) throw result;
          if (result === null || result === undefined) throw new EskiError("transaction_aborted", "a watched key changed");
          return result as unknown[];
        } catch (error) {
          throw translate(error, true);
        } finally {
          if (bound && client.isReady) await client.unwatch().catch(() => undefined);
        }
      },
    };
    const shadows: Record<string, unknown> = { ...own };
    for (const name of STATEFUL) {
      const original = (client as unknown as Record<string, unknown>)[name];
      if (typeof original !== "function") continue;
      shadows[name] = (...args: unknown[]) => {
        if (outgoing.getStore() !== undefined) throw new EskiError("command_refused", `${name} is not offered on a pooled connection`);
        return original.apply(client, args);
      };
    }
    for (const name of ["watch", "WATCH", "unwatch", "UNWATCH"] as const) {
      const original = client[name] as (...args: unknown[]) => Promise<unknown>;
      shadows[name] = async (...args: unknown[]) => outgoing.run({ ...state(), allowed: WATCHING }, () => original.apply(client, args));
    }
    for (const [name, value] of Object.entries(shadows)) {
      Object.defineProperty(client, name, { value, writable: true, configurable: true, enumerable: false });
    }
  }
}
