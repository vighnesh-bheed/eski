import { EskiError } from "./errors.ts";

export type Vector = readonly number[] | Float32Array | Buffer;
export type Match = "any" | "all";

export interface Hit {
  readonly key: string;
  readonly fields: Readonly<Record<string, unknown>>;
  readonly score?: number;
  readonly distance?: number;
}

export interface SearchResult {
  readonly total: number;
  readonly hits: readonly Hit[];
}

export interface VectorMatch {
  readonly id: string;
  readonly score: number;
  readonly attributes?: unknown;
}

export interface Provenance {
  readonly label: string;
  readonly trust: string | null;
  readonly owner: string | null;
  readonly shared: boolean;
}

export interface Identified {
  readonly label: string;
  readonly trust: string;
  readonly owner: string | null;
}

export interface WhoAmI extends Identified {
  readonly login: string;
}

export interface Forgotten {
  readonly keys: number;
  readonly elements: number;
  readonly bytes: number;
  readonly sequence: number;
}

export interface OwnerInfo {
  readonly keys: number;
  readonly elements: number;
  readonly bytes: number;
  readonly quota: number;
}

export interface Field {
  readonly name: string;
  readonly type: "text" | "tag" | "numeric" | "vector";
  readonly path?: string;
  readonly dimensions?: number;
  readonly metric?: "COSINE" | "L2" | "IP";
  readonly algorithm?: "FLAT" | "HNSW";
  readonly options?: readonly string[];
}

export interface SearchOptions {
  readonly filter?: string;
  readonly fields?: readonly string[];
}

export interface Request<T> {
  readonly args: (string | Buffer)[];
  readonly parse: (reply: unknown) => T;
}

export function blob(vector: Vector): Buffer {
  if (Buffer.isBuffer(vector)) return vector;
  const out = Buffer.allocUnsafe(vector.length * 4);
  vector.forEach((value, at) => out.writeFloatLE(value, at * 4));
  return out;
}

const facts = (reply: unknown) => reply as Map<string, unknown>;
const flag = (reply: unknown) => Number(reply) > 0;
const accepted = (reply: unknown) => String(reply) === "OK";
const optional = (value: unknown) => (value === null || value === undefined ? null : String(value));

export const documentPut = (key: string, value: unknown, path: string): Request<boolean> => {
  const text = JSON.stringify(value);
  if (text === undefined) throw new TypeError("the document has no JSON form");
  return { args: ["JSON.SET", key, path, text], parse: accepted };
};
export const documentGet = <T>(key: string): Request<T | null> => ({
  args: ["JSON.GET", key], parse: (reply) => (reply === null ? null : (JSON.parse(String(reply)) as T)),
});
export const documentDelete = (key: string): Request<boolean> => ({ args: ["JSON.DEL", key], parse: flag });

export const vectorAdd = (name: string, id: string, vector: Vector, attributes: unknown): Request<boolean> => ({
  args: ["VADD", name, "FP32", blob(vector), id, ...(attributes === undefined ? [] : ["SETATTR", JSON.stringify(attributes)])], parse: flag,
});
export const vectorRemove = (name: string, id: string): Request<boolean> => ({ args: ["VREM", name, id], parse: flag });
export const vectorCount = (name: string): Request<number> => ({ args: ["VCARD", name], parse: Number });
export const vectorSimilar = (name: string, vector: Vector, count: number, filter: string | undefined): Request<VectorMatch[]> => ({
  args: ["VSIM", name, "FP32", blob(vector), "WITHSCORES", "WITHATTRIBS", "COUNT", String(count), ...(filter === undefined ? [] : ["FILTER", filter])],
  parse: (reply) => (reply instanceof Map ? [...(reply as Map<string, [unknown, unknown]>)] : []).map(([id, [score, attributes]]) => ({
    id: String(id), score: Number(score), ...(attributes === null ? {} : { attributes: JSON.parse(String(attributes)) as unknown }),
  })),
});

export const indexCreate = (name: string, prefix: string, fields: readonly Field[], on: "json" | "hash"): Request<boolean> => {
  const args = ["FT.CREATE", name, "ON", on.toUpperCase(), "PREFIX", "1", prefix, "SCHEMA"];
  for (const field of fields) {
    const source = field.path ?? (on === "json" ? `$.${field.name}` : field.name);
    args.push(...(source === field.name ? [source] : [source, "AS", field.name]), field.type.toUpperCase());
    if (field.type === "vector") {
      if (field.dimensions === undefined) throw new TypeError("a vector field needs its dimensions");
      args.push(field.algorithm ?? "FLAT", "6", "TYPE", "FLOAT32", "DIM", String(field.dimensions), "DISTANCE_METRIC", field.metric ?? "COSINE");
    }
    args.push(...(field.options ?? []));
  }
  return { args, parse: accepted };
};
export const indexDrop = (name: string): Request<boolean> => ({ args: ["FT.DROPINDEX", name], parse: accepted });

export function plainQuery(words: string, match: Match): string | undefined {
  const found = words.split(/[\x00-\x2f\x3a-\x40\x5b-\x5e\x60\x7b-\x7f]+/).filter((word) => word !== "")
    .map((word) => (/^(?:_+|ismissing)$/i.test(word) ? `"${word}"` : word));
  return found.length === 0 ? undefined : found.join(match === "all" ? " " : "|");
}

function fieldsOf(reply: unknown): Record<string, unknown> {
  const { $: document, ...rest } = Object.fromEntries(facts(reply)) as Record<string, unknown>;
  if (document === undefined) return rest;
  const parsed: unknown = JSON.parse(String(document));
  return parsed !== null && typeof parsed === "object" && !Array.isArray(parsed) ? { ...parsed, ...rest } : { $: parsed, ...rest };
}

function searched(reply: unknown, scored: boolean): SearchResult {
  const hit = (key: unknown, raw: unknown, score: unknown): Hit => {
    const { __distance: distance, ...fields } = fieldsOf(raw);
    return { key: String(key), fields, ...(scored ? { score: Number(score) } : { distance: Number(distance) }) };
  };
  const found = facts(reply);
  const rows = (found.get("results") as unknown[]).map(facts);
  return { total: Number(found.get("total_results")), hits: rows.map((row) => hit(row.get("id"), row.get("extra_attributes"), row.get("score"))) };
}

const joined = (query: string, filter: string | undefined) => (filter === undefined ? `(${query})` : `(${filter}) (${query})`);
const returned = (fields: readonly string[] | undefined, ...extra: string[]) =>
  fields === undefined ? [] : ["RETURN", String(fields.length + extra.length), ...fields, ...extra];

export function indexText(name: string, words: string, match: Match, limit: number, options: SearchOptions): Request<SearchResult> | undefined {
  const query = plainQuery(words, match);
  if (query === undefined) return undefined;
  return {
    args: ["FT.SEARCH", name, joined(query, options.filter), "WITHSCORES", ...returned(options.fields), "LIMIT", "0", String(limit), "DIALECT", "2"],
    parse: (reply) => searched(reply, true),
  };
}

export const indexNearest = (name: string, field: string, vector: Vector, count: number, options: SearchOptions): Request<SearchResult> => ({
  args: ["FT.SEARCH", name, `(${options.filter ?? "*"})=>[KNN ${String(count)} @${field} $vector AS __distance]`, "SORTBY", "__distance",
    ...returned(options.fields, "__distance"), "LIMIT", "0", String(count), "PARAMS", "2", "vector", blob(vector), "DIALECT", "2"],
  parse: (reply) => searched(reply, false),
});

export function indexHybrid(name: string, words: string, field: string, vector: Vector, count: number, match: Match, options: SearchOptions): Request<SearchResult> {
  const query = plainQuery(words, match);
  if (query === undefined) return indexNearest(name, field, vector, count, options);
  const loaded = ["@__key", "@__score", ...(options.fields?.map((item) => `@${item}`) ?? ["@$"])];
  return {
    args: ["FT.HYBRID", name, "SEARCH", joined(query, options.filter), "VSIM", `@${field}`, "$vector", "KNN", "2", "K", String(count),
      ...(options.filter === undefined ? [] : ["FILTER", options.filter]), "COMBINE", "RRF", "2", "CONSTANT", "60",
      "LOAD", String(loaded.length), ...loaded, "LIMIT", "0", String(count), "PARAMS", "2", "vector", blob(vector)],
    parse: (reply) => {
      const found = facts(reply);
      const hits = (found.get("results") as unknown[]).map((row) => {
        const { __key: key, __score: score, ...fields } = fieldsOf(row);
        return { key: String(key), fields, score: Number(score) };
      });
      return { total: Number(found.get("total_results")), hits };
    },
  };
}

const PROVENANCE = /^([^;]*?)(?:;(.*?))?(?: OWNER (\S+)|( SHARED))?$/;
export const provenance = (key: string): Request<Provenance | null> => ({
  args: ["LABEL", "OF", key],
  parse: (reply) => {
    const found = reply === null ? null : PROVENANCE.exec(String(reply));
    return found === null ? null : { label: found[1] ?? "", trust: found[2] ?? null, owner: found[3] ?? null, shared: found[4] !== undefined };
  },
});

const identified = (found: Map<string, unknown>): Identified => ({
  label: String(found.get("marking")), trust: String(found.get("trust")), owner: optional(found.get("owner")),
});
export const whoami = (): Request<WhoAmI> => ({
  args: ["LABEL", "WHOAMI"], parse: (reply) => ({ login: String(facts(reply).get("login")), ...identified(facts(reply)) }),
});
export const contextCreate = (): Request<string> => ({ args: ["CONTEXT", "CREATE"], parse: String });
export const contextInfo = (handle: string): Request<Identified> => ({ args: ["CONTEXT", "INFO", handle], parse: (reply) => identified(facts(reply)) });
export const contextDrop = (handle: string): Request<boolean> => ({ args: ["CONTEXT", "DROP", handle], parse: accepted });

const count = (found: Map<string, unknown>, name: string) => {
  const value = Number(found.get(name));
  if (!Number.isFinite(value)) throw new EskiError("server_error", `the reply has no ${name}`);
  return value;
};
export const ownerForget = (owner: string): Request<Forgotten> => ({
  args: ["OWNERS", "FORGET", owner],
  parse: (reply) => {
    const found = facts(reply);
    return { keys: count(found, "keys"), elements: count(found, "elements"), bytes: count(found, "bytes"), sequence: count(found, "sequence") };
  },
});
export const ownerInfo = (owner: string): Request<OwnerInfo> => ({
  args: ["OWNERS", "INFO", owner],
  parse: (reply) => {
    const found = facts(reply);
    return { keys: count(found, "keys"), elements: count(found, "elements"), bytes: count(found, "bytes"), quota: count(found, "quota") };
  },
});
export const ownerList = (cursor: string): Request<[string, string[]]> => ({
  args: ["OWNERS", "LIST", cursor], parse: (reply) => { const [next, owners] = reply as [unknown, unknown[]]; return [String(next), owners.map(String)]; },
});
export const ownerQuota = (owner: string, bytes: number): Request<boolean> => ({ args: ["OWNERS", "QUOTA", owner, "LIMIT", String(bytes)], parse: accepted });
