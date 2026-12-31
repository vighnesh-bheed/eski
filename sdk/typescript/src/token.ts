import { EskiError } from "./errors.ts";
import { type Scope, type ScopeFields, toScope } from "./scope.ts";

export function tokenStatement(value: Scope | ScopeFields, options: { readonly audience: string; readonly expires: number }): Buffer {
  const scope = toScope(value);
  const wire = scope.wire();
  if (scope.label === undefined || wire[2] === "CONTEXT" || wire[2] === "TOKEN") {
    throw new EskiError("scope_invalid", "a token statement needs a label and at most an owner or shared");
  }
  if (!/^[\x21-\x7e]+$/.test(options.audience)) throw new EskiError("scope_invalid", "the audience of a token is malformed");
  if (!Number.isSafeInteger(options.expires)) throw new EskiError("scope_invalid", "a token expires at a whole number of milliseconds");
  const lines = ["eski-label-token 1", `marking ${scope.label}`];
  if (scope.trust !== undefined) lines.push(`trust ${scope.trust}`);
  lines.push(`expires ${String(options.expires)}`, `audience ${options.audience}`);
  if (scope.owner !== undefined) lines.push(`owner ${scope.owner}`);
  else if (scope.shared) lines.push("shared");
  return Buffer.from(lines.join("\n"));
}

export function encodeToken(statement: Uint8Array, signature: Uint8Array): string {
  if (signature.length !== 64) throw new EskiError("scope_invalid", "an Ed25519 signature has 64 bytes");
  return `${Buffer.from(statement).toString("hex")}.${Buffer.from(signature).toString("hex")}`;
}
