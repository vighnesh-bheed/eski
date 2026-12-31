import {
  ConnectionTimeoutError, ClientClosedError, ClientOfflineError, DisconnectsClientError, ErrorReply, ReconnectStrategyError,
  SocketClosedUnexpectedlyError, SocketTimeoutError, TimeoutError, TimeoutReadError, WatchError,
} from "redis";
import { ERRORS } from "./contract.ts";

export type ErrorCode =
  | "scope_missing" | "scope_conflict" | "scope_invalid" | "scope_rejected" | "command_refused" | "permission_denied"
  | "authentication_failed" | "identity_mismatch" | "access_control_unavailable" | "operator_required" | "name_in_use"
  | "quota_exceeded" | "out_of_memory" | "transaction_aborted" | "connection_lost" | "timeout" | "unsupported" | "server_error";

export class EskiError extends Error {
  override readonly name = "EskiError";
  readonly code: ErrorCode;
  readonly outcomeUnknown: boolean;

  constructor(code: ErrorCode, message: string, options: { cause?: unknown; outcomeUnknown?: boolean } = {}) {
    super(message, "cause" in options ? { cause: options.cause } : undefined);
    this.code = code;
    this.outcomeUnknown = options.outcomeUnknown ?? false;
  }
}

const NEVER_SENT = [ClientClosedError, ClientOfflineError, ConnectionTimeoutError];
const LOST = [SocketClosedUnexpectedlyError, DisconnectsClientError, SocketTimeoutError];
const UNGROUPED = /^(?:ERR EXEC without MULTI|NOPERM .*'multi' command)$/;
const FULL = "The queue is full";
const NETWORK = new Set(["ECONNREFUSED", "ECONNRESET", "EPIPE", "ENOTFOUND", "EHOSTUNREACH", "ENETUNREACH", "ETIMEDOUT", "EAI_AGAIN"]);

function replyCode(message: string): ErrorCode {
  return (ERRORS.find(([prefix]) => message.startsWith(prefix))?.[1] as ErrorCode | undefined) ?? "server_error";
}

export function errorCode(error: unknown): ErrorCode | undefined {
  if (error instanceof EskiError) return error.code;
  return error instanceof ErrorReply ? replyCode(error.message) : undefined;
}

export function isLost(error: unknown): boolean {
  const network = error instanceof Error && NETWORK.has((error as NodeJS.ErrnoException).code ?? "");
  return network || LOST.some((kind) => error instanceof kind);
}

export function certain(error: unknown): boolean {
  return error instanceof Error && (error.message === FULL || error instanceof TimeoutError || NEVER_SENT.some((kind) => error instanceof kind));
}

export function translate(error: unknown, writes: boolean, others = false): unknown {
  if (error instanceof EskiError || !(error instanceof Error)) return error;
  if (error instanceof ReconnectStrategyError) return translate(error.originalError, false);
  if (error instanceof ErrorReply) {
    const code = replyCode(error.message);
    return code === "server_error" ? error : new EskiError(code, error.message, { cause: error, outcomeUnknown: UNGROUPED.test(error.message) });
  }
  if (error instanceof WatchError) return new EskiError("transaction_aborted", error.message, { cause: error });
  if (error instanceof TimeoutReadError) return new EskiError("timeout", error.message, { cause: error, outcomeUnknown: writes });
  if (error instanceof TimeoutError || error.message === FULL) return new EskiError("timeout", error.message, { cause: error, outcomeUnknown: others });
  if (certain(error)) return new EskiError("connection_lost", error.message, { cause: error, outcomeUnknown: others });
  if (isLost(error)) return new EskiError("connection_lost", error.message, { cause: error, outcomeUnknown: writes });
  return error;
}
