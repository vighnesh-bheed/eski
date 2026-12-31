import { AsyncLocalStorage } from "node:async_hooks";
import { ErrorReply, createClient, createClientPool, type RedisClientOptions, type RedisClientPoolType, type RedisPoolOptions } from "redis";
import { type Identity, Lease, ORDERED, NOTHING, type Outgoing, verify } from "./connection.ts";
import { EskiError, errorCode, translate } from "./errors.ts";
import * as operations from "./operations.ts";
import { Scope, type ScopeFields, currentScope, toScope } from "./scope.ts";

type Pool = RedisClientPoolType;
type Options = Pick<RedisClientOptions, "url" | "username" | "password" | "name" | "database" | "socket" | "pingInterval" | "commandsQueueMaxLength">;
type Listener = (message: string, channel: string) => unknown;

export interface ConnectionOptions extends Options {
  readonly pool?: Partial<Pick<RedisPoolOptions, "minimum" | "maximum" | "acquireTimeout" | "cleanupDelay">>;
  readonly reconnectWait?: number;
}

export interface EskiOptions extends ConnectionOptions {
  readonly fixedOwner?: string;
  readonly ordinary?: boolean;
}

export interface AdminOptions extends ConnectionOptions {
  readonly username: string;
  readonly password: string;
}

const ACCEPTED = new Set([
  "url", "username", "password", "name", "database", "socket", "pingInterval", "commandsQueueMaxLength", "pool", "reconnectWait",
  "fixedOwner", "ordinary",
]);
const POOL = new Set(["minimum", "maximum", "acquireTimeout", "cleanupDelay"]);
const CONTEXTS: ReadonlySet<string> = new Set(["context|create", "context|drop"]);

type SocketOptions = NonNullable<Options["socket"]>;
type Strategy = SocketOptions["reconnectStrategy"];

function patience(given: Strategy): Exclude<Strategy, undefined | false | number> {
  return (retries, cause) => {
    if (errorCode(translate(cause, false)) === "authentication_failed") return cause;
    if (typeof given === "function") return given(retries, cause);
    return given ?? Math.min(2 ** retries * 50, 2000) + Math.floor(Math.random() * 200);
  };
}

class Core {
  readonly identity: Identity;
  readonly lease: Lease;
  readonly pool: Pool;
  readonly settings: Options;

  constructor(options: ConnectionOptions, identity: Identity) {
    const refused = Object.keys(options).filter((name) => !ACCEPTED.has(name));
    if (refused.length > 0) throw new EskiError("unsupported", `the client does not accept ${refused.join(", ")}`);
    const { pool, reconnectWait = 5000, ...rest } = options as EskiOptions;
    const { fixedOwner: _owner, ordinary: _ordinary, ...settings } = rest;
    const extra = Object.keys(pool ?? {}).filter((name) => !POOL.has(name));
    if (extra.length > 0) throw new EskiError("unsupported", `the pool does not accept ${extra.join(", ")}`);
    if (settings.url !== undefined && !URL.canParse(settings.url)) throw new EskiError("unsupported", "the address of the server is malformed");
    this.identity = identity;
    this.settings = { ...settings, socket: { ...settings.socket, reconnectStrategy: patience(settings.socket?.reconnectStrategy) } as SocketOptions };
    this.lease = new Lease(identity, reconnectWait);
    this.pool = createClientPool({ ...this.settings, disableOfflineQueue: true, maintNotifications: "disabled" }, pool);
    this.pool.on("error", () => undefined);
  }

  scope(bound: Scope | undefined): Scope | undefined {
    const ambient = currentScope();
    const { mode, owner } = this.identity;
    if (mode === "admin") return undefined;
    if (bound !== undefined && ambient !== undefined && !bound.equals(ambient)) {
      throw new EskiError("scope_conflict", "the bound scope differs from the scope around the call");
    }
    const chosen = bound ?? ambient;
    if (mode === "ordinary" && chosen !== undefined) throw new EskiError("scope_conflict", "an ordinary client does not take a scope");
    if (mode === "fixed" && chosen !== undefined && chosen.owner !== owner) {
      throw new EskiError("scope_conflict", "the scope belongs to another subject than the fixed owner");
    }
    return chosen;
  }

  outgoing(bound: Scope | undefined, allowed: ReadonlySet<string> = NOTHING): Outgoing {
    const chosen = this.scope(bound);
    return { prefix: chosen?.wire() ?? [], allowed, scope: chosen };
  }
}

export interface Documents {
  put(key: string, value: unknown, options?: { readonly path?: string }): Promise<boolean>;
  get<T = unknown>(key: string): Promise<T | null>;
  delete(key: string): Promise<boolean>;
}

export interface Vectors {
  add(name: string, id: string, vector: operations.Vector, options?: { readonly attributes?: unknown }): Promise<boolean>;
  similar(name: string, vector: operations.Vector, options?: { readonly count?: number; readonly filter?: string }): Promise<operations.VectorMatch[]>;
  remove(name: string, id: string): Promise<boolean>;
  count(name: string): Promise<number>;
}

export interface Contexts {
  create(): Promise<string>;
  info(handle: string): Promise<operations.Identified>;
  drop(handle: string): Promise<boolean>;
}

export interface Index {
  create(prefix: string, fields: readonly operations.Field[], options?: { readonly on?: "json" | "hash" }): Promise<boolean>;
  drop(): Promise<boolean>;
  text(words: string, options?: operations.SearchOptions & { readonly match?: operations.Match; readonly count?: number }): Promise<operations.SearchResult>;
  nearest(field: string, vector: operations.Vector, options?: operations.SearchOptions & { readonly count?: number }): Promise<operations.SearchResult>;
  hybrid(words: string, field: string, vector: operations.Vector,
    options?: operations.SearchOptions & { readonly match?: operations.Match; readonly count?: number }): Promise<operations.SearchResult>;
}

export interface Subscriber {
  subscribe(channels: string | string[], listener: Listener): Promise<void>;
  pSubscribe(patterns: string | string[], listener: Listener): Promise<void>;
  unsubscribe(channels?: string | string[]): Promise<void>;
  pUnsubscribe(patterns?: string | string[]): Promise<void>;
  close(): Promise<void>;
}

export interface EskiMethods {
  readonly documents: Documents;
  readonly vectors: Vectors;
  readonly contexts: Contexts;
  index(name: string): Index;
  provenance(key: string): Promise<operations.Provenance | null>;
  whoami(): Promise<operations.WhoAmI>;
  bind(scope: Scope | ScopeFields): Eski;
  createSubscriber(): Promise<Subscriber>;
}

export interface AdminMethods {
  forgetOwner(owner: string): Promise<operations.Forgotten>;
  ownerInfo(owner: string): Promise<operations.OwnerInfo>;
  listOwners(): AsyncGenerator<string, void, undefined>;
  setOwnerQuota(owner: string, bytes: number): Promise<boolean>;
}

export type Eski = Pool & EskiMethods;
export type EskiAdmin = Pool & AdminMethods;
type Ask = <T>(request: operations.Request<T>, allowed?: ReadonlySet<string>) => Promise<T>;

function view(core: Core, base: Pool, bound: Scope | undefined): { pool: Pool; ask: Ask } {
  const execute = ((task: (client: never) => unknown) => {
    try {
      return core.lease.run(base, core.outgoing(bound), task as never);
    } catch (error) {
      return Promise.reject(error as Error);
    }
  }) as Pool["execute"];
  const ask: Ask = async (request, allowed) => {
    const reply = await core.lease.run(base, core.outgoing(bound, allowed), (client) => client.sendCommand(request.args, ORDERED));
    return request.parse(reply);
  };
  const again = (name: "withCommandOptions" | "withTypeMapping" | "withAbortSignal" | "asap") => (...args: unknown[]) => {
    const derived = (base[name] as (...given: unknown[]) => Pool).apply(base, args);
    return view(core, derived, bound).pool;
  };
  const connect = async () => {
    try {
      await base.connect();
    } catch (error) {
      throw translate(error, false);
    }
    return pool;
  };
  const pool = Object.create(base, Object.fromEntries(Object.entries({
    execute, connect, withCommandOptions: again("withCommandOptions"), withTypeMapping: again("withTypeMapping"),
    withAbortSignal: again("withAbortSignal"), asap: again("asap"),
  }).map(([name, value]) => [name, { value, enumerable: false, configurable: true, writable: true }]))) as Pool;
  return { pool, ask };
}

async function subscriber(core: Core): Promise<Subscriber> {
  if (core.identity.mode !== "fixed" && core.identity.mode !== "ordinary") {
    throw new EskiError("unsupported", "a subscription needs a login with a fixed owner");
  }
  if (core.scope(undefined)?.carriesLabel) throw new EskiError("unsupported", "a subscription runs at the label of its login");
  const client = createClient({ ...core.settings, maintNotifications: "disabled" });
  client.on("error", () => undefined);
  const check = () => verify(client as never, core.identity);
  try {
    await client.connect();
    await check();
  } catch (error) {
    client.destroy();
    throw translate(error, false);
  }
  let held: (() => void)[] | undefined;
  let fail: (error: unknown) => void = () => undefined;
  const failed = new Promise<never>((_, reject) => { fail = reject; });
  failed.catch(() => undefined);
  client.on("reconnecting", () => { held = []; });
  client.on("ready", () => {
    check().then(() => {
      const messages = held ?? [];
      held = undefined;
      for (const deliver of messages) deliver();
    }, (error: unknown) => {
      if (!(error instanceof EskiError || error instanceof ErrorReply)) return;
      fail(translate(error, false));
      client.destroy();
    });
  });
  const known = new WeakMap<Listener, Listener>();
  const receive = (listener: Listener): Listener => {
    let found = known.get(listener);
    if (found === undefined) {
      const bound = AsyncLocalStorage.bind(listener);
      found = (message, channel) => {
        if (held === undefined) bound(message, channel);
        else held.push(() => bound(message, channel));
      };
      known.set(listener, found);
    }
    return found;
  };
  const unlessFailed = async (action: () => Promise<unknown>) => { await Promise.race([failed, Promise.resolve().then(action)]); };
  return {
    subscribe: async (channels, listener) => unlessFailed(() => client.subscribe(channels, receive(listener))),
    pSubscribe: async (patterns, listener) => unlessFailed(() => client.pSubscribe(patterns, receive(listener))),
    unsubscribe: async (channels) => unlessFailed(() => client.unsubscribe(channels)),
    pUnsubscribe: async (patterns) => unlessFailed(() => client.pUnsubscribe(patterns)),
    close: async () => { if (client.isOpen) await client.close(); },
  };
}

function extend(core: Core, bound: Scope | undefined): Eski {
  const { pool, ask } = view(core, core.pool, bound);
  const methods: EskiMethods = {
    documents: {
      put: async (key, value, { path = "$" } = {}) => ask(operations.documentPut(key, value, path)),
      get: async <T>(key: string) => ask(operations.documentGet<T>(key)),
      delete: async (key) => ask(operations.documentDelete(key)),
    },
    vectors: {
      add: async (name, id, vector, { attributes } = {}) => ask(operations.vectorAdd(name, id, vector, attributes)),
      similar: async (name, vector, { count = 10, filter } = {}) => ask(operations.vectorSimilar(name, vector, count, filter)),
      remove: async (name, id) => ask(operations.vectorRemove(name, id)),
      count: async (name) => ask(operations.vectorCount(name)),
    },
    contexts: {
      create: async () => ask(operations.contextCreate(), CONTEXTS),
      info: async (handle) => ask(operations.contextInfo(handle)),
      drop: async (handle) => ask(operations.contextDrop(handle), CONTEXTS),
    },
    index: (name) => ({
      create: async (prefix, fields, { on = "json" } = {}) => ask(operations.indexCreate(name, prefix, fields, on)),
      drop: async () => ask(operations.indexDrop(name)),
      text: async (words, { match = "any", count = 10, ...options } = {}) => {
        const request = operations.indexText(name, words, match, count, options);
        return request === undefined ? { total: 0, hits: [] } : ask(request);
      },
      nearest: async (field, vector, { count = 10, ...options } = {}) => ask(operations.indexNearest(name, field, vector, count, options)),
      hybrid: async (words, field, vector, { match = "any", count = 10, ...options } = {}) =>
        ask(operations.indexHybrid(name, words, field, vector, count, match, options)),
    }),
    provenance: async (key) => ask(operations.provenance(key)),
    whoami: async () => ask(operations.whoami()),
    bind: (value) => {
      const scope = toScope(value).within(bound);
      const { mode, owner } = core.identity;
      if (mode === "ordinary") throw new EskiError("scope_conflict", "an ordinary client does not take a scope");
      if (mode === "fixed" && scope.owner !== owner) {
        throw new EskiError("scope_conflict", "the scope belongs to another subject than the fixed owner");
      }
      return extend(core, scope);
    },
    createSubscriber: async () => subscriber(core),
  };
  return Object.assign(pool, methods);
}

export function createEski(options: EskiOptions = {}): Eski {
  const { fixedOwner, ordinary = false } = options;
  if (ordinary && fixedOwner !== undefined) throw new EskiError("scope_conflict", "an ordinary client has no fixed owner");
  const identity: Identity = fixedOwner !== undefined
    ? { mode: "fixed", owner: new Scope({ owner: fixedOwner }).owner as string }
    : { mode: ordinary ? "ordinary" : "scoped" };
  return extend(new Core(options, identity), undefined);
}

export function createEskiAdmin(options: AdminOptions): EskiAdmin {
  const core = new Core(options, { mode: "admin" });
  const { pool, ask } = view(core, core.pool, undefined);
  const methods: AdminMethods = {
    forgetOwner: async (owner) => ask(operations.ownerForget(owner)),
    ownerInfo: async (owner) => ask(operations.ownerInfo(owner)),
    listOwners: async function* () {
      let cursor = "0";
      do {
        const [next, owners] = await ask(operations.ownerList(cursor));
        yield* owners;
        cursor = next;
      } while (cursor !== "0");
    },
    setOwnerQuota: async (owner, bytes) => ask(operations.ownerQuota(owner, bytes)),
  };
  return Object.assign(pool, methods);
}
