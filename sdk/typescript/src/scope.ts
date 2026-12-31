import { AsyncLocalStorage } from "node:async_hooks";
import { RESERVED_NAMES } from "./contract.ts";
import { EskiError } from "./errors.ts";

export interface ScopeFields {
  readonly owner?: string;
  readonly shared?: boolean;
  readonly label?: string;
  readonly trust?: string;
  readonly context?: string;
  readonly token?: string;
}

const NAME = "[A-Za-z0-9][A-Za-z0-9_-]*(?: [A-Za-z0-9][A-Za-z0-9_-]*)*";
const PATTERNS = {
  owner: /^[\x21-\x7e]{1,128}$/,
  label: new RegExp(`^${NAME}(?://${NAME}(?:/${NAME})*)?$`),
  trust: new RegExp(`^${NAME}$`),
  context: /^[0-9a-f]{32}$/,
  token: /^(?:[0-9a-f]{2})+\.[0-9a-f]{128}$/,
} as const;

function invalid(message: string): EskiError {
  return new EskiError("scope_invalid", message);
}

export class Scope {
  readonly owner: string | undefined;
  readonly shared: boolean;
  readonly label: string | undefined;
  readonly trust: string | undefined;
  readonly #context: string | undefined;
  readonly #token: string | undefined;

  constructor(fields: ScopeFields) {
    for (const [name, pattern] of Object.entries(PATTERNS)) {
      const value = fields[name as keyof typeof PATTERNS];
      if (value !== undefined && (typeof value !== "string" || !pattern.test(value) || value.endsWith("\n"))) {
        throw invalid(`the ${name} of the scope is malformed`);
      }
    }
    if (fields.shared !== undefined && typeof fields.shared !== "boolean") throw invalid("shared is either true or false");
    if (fields.owner === "*") throw invalid("the owner of the scope is malformed");
    for (const name of ["label", "trust"] as const) {
      if (RESERVED_NAMES.has(fields[name]?.toUpperCase() ?? "")) throw invalid(`the ${name} of the scope is a reserved word`);
    }
    const subjects = [fields.owner, fields.shared || undefined, fields.context, fields.token].filter((value) => value !== undefined);
    if (subjects.length > 1) throw invalid("a scope names one of owner, shared, context or token");
    if (subjects.length === 0 && fields.label === undefined) throw invalid("a scope needs an owner, shared, a label, a context or a token");
    if (fields.trust !== undefined && fields.label === undefined) throw invalid("a trust level needs a label");
    if (fields.label !== undefined && (fields.context !== undefined || fields.token !== undefined)) {
      throw invalid("a context or token already carries its label");
    }
    this.owner = fields.owner;
    this.shared = fields.shared ?? false;
    this.label = fields.label;
    this.trust = fields.trust;
    this.#context = fields.context;
    this.#token = fields.token;
    Object.freeze(this);
  }

  get #subject(): string {
    if (this.owner !== undefined) return `owner ${this.owner}`;
    if (this.shared) return "shared";
    if (this.#context !== undefined) return `context ${this.#context}`;
    if (this.#token !== undefined) return `token ${this.#token}`;
    return "login";
  }

  get carriesLabel(): boolean {
    return this.label !== undefined || this.#context !== undefined || this.#token !== undefined;
  }

  wire(): string[] {
    if (this.#context !== undefined) return ["LABEL", "AS", "CONTEXT", this.#context];
    if (this.#token !== undefined) return ["LABEL", "AS", "TOKEN", this.#token];
    const words = ["LABEL", "AS"];
    if (this.label !== undefined) words.push(this.label);
    if (this.trust !== undefined) words.push("TRUST", this.trust);
    if (this.owner !== undefined) words.push("OWNER", this.owner);
    else if (this.shared) words.push("SHARED");
    return words;
  }

  within(outer: Scope | undefined): this {
    if (outer !== undefined && outer.#subject !== this.#subject) {
      throw new EskiError("scope_conflict", "a nested scope must keep the subject of the scope around it");
    }
    return this;
  }

  equals(other: Scope): boolean {
    return this.wire().join("\n") === other.wire().join("\n");
  }
}

const ambient = new AsyncLocalStorage<Scope>();

export function toScope(value: Scope | ScopeFields): Scope {
  return value instanceof Scope ? value : new Scope(value);
}

export function currentScope(): Scope | undefined {
  return ambient.getStore();
}

export function runInScope<T>(value: Scope | ScopeFields, action: () => T): T {
  return ambient.run(toScope(value).within(ambient.getStore()), action);
}
