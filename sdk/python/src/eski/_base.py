from __future__ import annotations

import copy
from typing import Any, Final, NoReturn, Self

import redis.exceptions as base
from redis.backoff import NoBackoff

from ._connection import Identity, Outgoing, connection_class
from ._contract import RETRYABLE, UNSCOPED
from ._guard import check, words
from .errors import ConnectionLost, EskiError, OperationTimeout, ScopeConflict, ScopeMissing, TransactionAborted, Unsupported
from .scope import Scope, current_scope

NOT_ACCEPTED: Final = frozenset((
    "auto_close_connection_pool", "cache", "cache_config", "client_side_cache", "connection_pool", "event_dispatcher",
    "maint_notifications_config", "retry", "retry_on_error", "retry_on_timeout", "single_connection_client"))
NOTHING: Final[frozenset[str]] = frozenset()
CONTEXTS: Final = frozenset(("context|create", "context|drop"))
WATCHING: Final = frozenset(("watch", "unwatch", "discard"))
SUBSCRIBING: Final = frozenset(("subscribe", "unsubscribe", "psubscribe", "punsubscribe", "ssubscribe", "sunsubscribe"))


def identity(fixed_owner: str | None, ordinary: bool) -> Identity:
    if ordinary and fixed_owner is not None:
        raise ScopeConflict("an ordinary client has no fixed owner")
    if fixed_owner is not None:
        return Identity("fixed", Scope(owner=fixed_owner).owner)
    return Identity("ordinary" if ordinary else "scoped")


def settings(options: dict[str, Any], retry: type) -> dict[str, Any]:
    refused = sorted(NOT_ACCEPTED & options.keys())
    if refused:
        raise Unsupported(f"the client does not accept {', '.join(refused)}")
    return {**options, "retry": retry(NoBackoff(), 0)}


def adopt(pool: Any, who: Identity) -> None:
    pool.connection_class = connection_class(pool.connection_class, who)


def url_settings(parsed: dict[str, Any], secure: type, unix: type) -> dict[str, Any]:
    if parsed.keys() & {"fixed_owner", "ordinary"}:
        raise Unsupported("the kind of login is set in code and not in the address")
    kind = parsed.pop("connection_class", None)
    if kind is not None and issubclass(kind, secure):
        parsed["ssl"] = True
    elif kind is not None and issubclass(kind, unix):
        parsed["unix_socket_path"] = parsed.pop("path")
    return parsed


def failure(error: Exception, state: Outgoing) -> EskiError:
    if isinstance(error, EskiError):
        return error
    unknown = state.sent and not state.retryable
    if isinstance(error, base.WatchError):
        if isinstance(error.__context__, (base.ConnectionError, base.TimeoutError)):
            return ConnectionLost("the connection failed while keys were watched", outcome_unknown=unknown)
        return TransactionAborted(*error.args)
    if isinstance(error, base.TimeoutError):
        return OperationTimeout(*error.args, outcome_unknown=unknown)
    return ConnectionLost(*error.args, outcome_unknown=unknown)


FAILURES: Final = (base.ConnectionError, base.TimeoutError, base.WatchError)


class Scoping:
    _identity: Identity
    _bound: Scope | None = None
    _origin: Any = None

    @property
    def scope(self) -> Scope | None:
        return self._effective()

    def _effective(self) -> Scope | None:
        ambient = current_scope()
        bound = self._bound
        if self._identity.mode == "admin":
            return None
        if bound is not None and ambient is not None and bound != ambient:
            raise ScopeConflict("the bound scope differs from the scope around the call")
        chosen = bound if bound is not None else ambient
        if self._identity.mode == "ordinary":
            if chosen is not None:
                raise ScopeConflict("an ordinary client does not take a scope")
        elif self._identity.mode == "fixed":
            if chosen is not None and chosen.owner != self._identity.owner:
                raise ScopeConflict("the scope belongs to another subject than the fixed owner")
        elif chosen is None:
            raise ScopeMissing("no scope is bound")
        return chosen

    def _prefix(self) -> tuple[str, ...]:
        chosen = self._effective()
        return () if chosen is None else chosen.wire()

    def _outgoing(self, arguments: tuple[Any, ...], allowed: frozenset[str] = NOTHING) -> Outgoing:
        if self._identity.mode in ("ordinary", "admin"):
            name, sub = words(arguments)
            retryable = name in RETRYABLE or f"{name}|{sub}" in RETRYABLE
        else:
            retryable = check(arguments, allowed)
        if self._identity.mode != "ordinary" and words(arguments)[0] in UNSCOPED:
            return Outgoing((), retryable)
        return Outgoing(self._prefix(), retryable)

    def _subscribing(self) -> Outgoing:
        chosen = self._effective()
        if chosen is None:
            return Outgoing()
        if chosen.owner is None or chosen.label is not None:
            raise Unsupported("a subscription takes a fixed login or a scope that names only an owner")
        return Outgoing(chosen.wire())

    def bind(self, value: Scope | None = None, /, **fields: Any) -> Self:
        if value is None:
            value = Scope(**fields)
        elif fields:
            raise ScopeConflict("give either a scope or its fields")
        value.within(self._bound)
        if self._identity.mode == "ordinary":
            raise ScopeConflict("an ordinary client does not take a scope")
        if self._identity.mode == "admin":
            raise Unsupported("an administrative client does not take a scope")
        if self._identity.mode == "fixed" and value.owner != self._identity.owner:
            raise ScopeConflict("the scope belongs to another subject than the fixed owner")
        clone = copy.copy(self)
        clone._bound = value
        clone._origin = self
        clone.auto_close_connection_pool = False  # type: ignore[attr-defined]
        return clone


def unsupported(name: str) -> NoReturn:
    raise Unsupported(f"{name} is not offered by the client")
