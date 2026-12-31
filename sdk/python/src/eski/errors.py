from __future__ import annotations

import re
from typing import Any, ClassVar

import redis.exceptions as base

from ._contract import ERRORS


class EskiError(base.RedisError):
    code: ClassVar[str] = "server_error"

    def __init__(self, *args: Any, outcome_unknown: bool = False) -> None:
        super().__init__(*args)
        self.outcome_unknown = outcome_unknown


class ScopeError(EskiError):
    pass


class ScopeMissing(ScopeError, base.ResponseError):
    code = "scope_missing"


class ScopeConflict(ScopeError, base.ResponseError):
    code = "scope_conflict"


class ScopeInvalid(ScopeError, ValueError):
    code = "scope_invalid"


class ScopeRejected(ScopeError, base.ResponseError):
    code = "scope_rejected"


class CommandRefused(EskiError):
    code = "command_refused"


class PermissionDenied(EskiError, base.NoPermissionError):
    code = "permission_denied"


class AuthenticationFailed(EskiError, base.AuthenticationError):
    code = "authentication_failed"


class IdentityMismatch(EskiError):
    code = "identity_mismatch"


class AccessControlUnavailable(EskiError, base.ResponseError):
    code = "access_control_unavailable"


class OperatorRequired(EskiError, base.ResponseError):
    code = "operator_required"


class NameInUse(EskiError, base.ResponseError):
    code = "name_in_use"


class QuotaExceeded(EskiError, base.OutOfMemoryError):
    code = "quota_exceeded"


class OutOfMemory(EskiError, base.OutOfMemoryError):
    code = "out_of_memory"


class TransactionAborted(EskiError, base.WatchError):
    code = "transaction_aborted"


class ConnectionLost(EskiError, base.ConnectionError):
    code = "connection_lost"


class OperationTimeout(EskiError, base.TimeoutError):
    code = "timeout"


class Unsupported(EskiError):
    code = "unsupported"


CLASSES: dict[str, type[EskiError]] = {
    kind.code: kind
    for kind in (
        ScopeMissing, ScopeConflict, ScopeInvalid, ScopeRejected, CommandRefused, PermissionDenied,
        AuthenticationFailed, IdentityMismatch, AccessControlUnavailable, OperatorRequired, NameInUse,
        QuotaExceeded, OutOfMemory, TransactionAborted, ConnectionLost, OperationTimeout, Unsupported,
    )
}

_UNGROUPED = re.compile(r"(?:ERR )?EXEC without MULTI|NOPERM .*'multi' command")
_combined: dict[tuple[type[EskiError], type[BaseException]], type[EskiError]] = {}


def _join(kind: type[EskiError], original: type[BaseException]) -> type[EskiError]:
    if issubclass(kind, original):
        return kind
    key = (kind, original)
    if key not in _combined:
        _combined[key] = type(kind.__name__, (kind, original), {"__module__": kind.__module__})
    return _combined[key]


def _full_text(error: BaseException) -> str:
    text = str(error)
    if isinstance(error, base.NoPermissionError):
        return "NOPERM " + text.removeprefix("NOPERM ")
    if isinstance(error, base.OutOfMemoryError):
        return "OOM " + text.removeprefix("OOM ")
    if isinstance(error, base.ExecAbortError):
        return "EXECABORT " + text.removeprefix("EXECABORT ")
    return text


def translate(error: base.RedisError) -> base.RedisError:
    if isinstance(error, EskiError):
        return error
    kind: type[EskiError] | None = None
    text = _full_text(error)
    if isinstance(error, base.AuthenticationError):
        kind = AuthenticationFailed
    else:
        for prefix, code in ERRORS:
            if text.startswith((prefix, prefix.removeprefix("ERR "))):
                kind = CLASSES[code]
                break
    if kind is None:
        return error
    result = _join(kind, type(error))(*error.args, outcome_unknown=_UNGROUPED.fullmatch(text) is not None)
    result.__cause__ = error
    return result


def error_code(error: base.RedisError) -> str:
    return error.code if isinstance(error, EskiError) else "server_error"


def translate_reply(reply: Any) -> Any:
    if isinstance(reply, base.RedisError):
        return translate(reply)
    if isinstance(reply, list) and any(isinstance(item, (list, base.RedisError)) for item in reply):
        return [translate_reply(item) for item in reply]
    return reply
