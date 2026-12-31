from __future__ import annotations

from collections.abc import Callable, Sequence
from typing import Any, Literal, NoReturn, Self, TypeVar

import redis
from redis.client import Pipeline as BasePipeline
from redis.client import PubSub as BasePubSub
from redis.connection import SSLConnection, UnixDomainSocketConnection, parse_url
from redis.retry import Retry

from . import _operations as operations
from ._base import (
    CONTEXTS,
    FAILURES,
    NOTHING,
    SUBSCRIBING,
    WATCHING,
    Scoping,
    adopt,
    failure,
    identity,
    settings,
    unsupported,
    url_settings,
)
from ._connection import Identity, Outgoing, outgoing
from ._guard import check, words
from .errors import CommandRefused, ConnectionLost
from .models import ContextInfo, Field, Provenance, SearchResult, VectorMatch, WhoAmI

T = TypeVar("T")


class Pipeline(Scoping, BasePipeline):
    def __init__(self, client: Scoping, state: Outgoing, transaction: bool) -> None:
        self._identity = client._identity
        self._state = state
        BasePipeline.__init__(self, client.connection_pool, client.response_callbacks, transaction, None)  # type: ignore[attr-defined]

    def _run(self, action: Callable[[], T]) -> T:
        self._state.sent = False
        token = outgoing.set(self._state)
        try:
            return action()
        except FAILURES as error:
            raise failure(error, self._state) from error
        finally:
            outgoing.reset(token)

    def execute_command(self, *args: Any, **options: Any) -> Any:
        self._allow(args)
        return super().execute_command(*args, **options)

    def _allow(self, arguments: tuple[Any, ...]) -> None:
        if self._identity.mode != "ordinary":
            check(arguments, WATCHING)

    def immediate_execute_command(self, *args: Any, **options: Any) -> Any:
        self._allow(args)
        return self._run(lambda: super(Pipeline, self).immediate_execute_command(*args, **options))

    def pipeline_execute_command(self, *args: Any, **options: Any) -> Any:
        self._allow(args)
        return super().pipeline_execute_command(*args, **options)

    def execute(self, raise_on_error: bool = True) -> list[Any]:
        return self._run(lambda: super(Pipeline, self).execute(raise_on_error))

    def reset(self) -> None:  # type: ignore[override]
        sent = self._state.sent
        try:
            self._run(super().reset)
        finally:
            self._state.sent = sent

    def bind(self, value: Any = None, /, **fields: Any) -> NoReturn:
        unsupported("bind on a pipeline")

    def pipeline(self, transaction: bool = True, shard_hint: Any = None) -> NoReturn:
        unsupported("a pipeline inside a pipeline")


class PubSub(BasePubSub):
    def __init__(self, state: Outgoing, guarded: bool, *args: Any, **options: Any) -> None:
        self._state = state
        self._guarded = guarded
        super().__init__(*args, **options)

    def _run(self, action: Callable[[], T]) -> T:
        self._state.sent = False
        token = outgoing.set(self._state)
        try:
            return action()
        except FAILURES as error:
            raise failure(error, self._state) from error
        finally:
            outgoing.reset(token)

    def execute_command(self, *args: Any) -> Any:
        if self._guarded and words(args)[0] not in SUBSCRIBING:
            raise CommandRefused("a subscription connection takes subscription commands only")
        return self._run(lambda: super(PubSub, self).execute_command(*args))

    def parse_response(self, block: bool = True, timeout: float = 0) -> Any:
        return self._run(lambda: super(PubSub, self).parse_response(block=block, timeout=timeout))

    def check_health(self) -> None:
        self._run(super().check_health)

    def ping(self, message: str | None = None) -> bool:
        if self._guarded:
            unsupported("ping on a subscription")
        return bool(self._run(lambda: super(PubSub, self).ping(message)))


class Connected(Scoping, redis.Redis):
    def _open(self, who: Identity, options: dict[str, Any]) -> None:
        self._identity = who
        redis.Redis.__init__(self, **settings(options, Retry))
        adopt(self.connection_pool, who)

    @classmethod
    def from_url(cls, url: str, **options: Any) -> Self:
        return cls(**{**url_settings(parse_url(url), SSLConnection, UnixDomainSocketConnection), **options})

    @classmethod
    def from_pool(cls, connection_pool: Any) -> NoReturn:
        unsupported("a foreign connection pool")

    def client(self) -> NoReturn:
        unsupported("a single connection client")

    def monitor(self) -> NoReturn:
        unsupported("monitor")

    def keyspace_notifications(self, *args: Any, **options: Any) -> NoReturn:
        unsupported("the keyspace notification helper")

    def execute_command(self, *args: Any, **options: Any) -> Any:
        return self._execute(args, options, NOTHING)

    def _execute(self, args: tuple[Any, ...], options: dict[str, Any], allowed: frozenset[str]) -> Any:
        state = self._outgoing(args, allowed)
        token = outgoing.set(state)
        try:
            try:
                return super().execute_command(*args, **options)
            except FAILURES as error:
                problem = failure(error, state)
                if not (state.retryable and state.sent and type(problem) is ConnectionLost):
                    raise problem from error
            try:
                return super().execute_command(*args, **options)
            except FAILURES as error:
                raise failure(error, state) from error
        finally:
            outgoing.reset(token)

    def pipeline(self, transaction: bool = True, shard_hint: Any = None) -> Pipeline:
        return Pipeline(self, Outgoing(self._prefix()), transaction)

    def pubsub(self, **options: Any) -> PubSub:
        return PubSub(self._subscribing(), self._identity.mode != "ordinary", self.connection_pool, **options)

    def _request(self, request: operations.Request[T], allowed: frozenset[str] = NOTHING) -> T:
        arguments = (request.arguments[0].encode(), *request.arguments[1:])
        return request.parse(self._execute(arguments, {"NEVER_DECODE": True}, allowed))

    def whoami(self) -> WhoAmI:
        return self._request(operations.whoami())


class Eski(Connected):
    def __init__(self, host: str = "localhost", port: int = 6379, *, fixed_owner: str | None = None, ordinary: bool = False,
                 **options: Any) -> None:
        self._open(identity(fixed_owner, ordinary), {"host": host, "port": port, **options})

    @property
    def documents(self) -> Documents:
        return Documents(self)

    @property
    def vectors(self) -> Vectors:
        return Vectors(self)

    @property
    def contexts(self) -> Contexts:
        return Contexts(self)

    def index(self, name: str) -> Index:
        return Index(self, name)

    def provenance(self, key: str) -> Provenance | None:
        return self._request(operations.provenance(key))


class _Part:
    __slots__ = ("_client",)

    def __init__(self, client: Eski) -> None:
        self._client = client


class Documents(_Part):
    __slots__ = ()

    def put(self, key: str, document: Any, *, path: str = "$") -> bool:
        return self._client._request(operations.document_put(key, document, path))

    def get(self, key: str) -> Any:
        return self._client._request(operations.document_get(key))

    def delete(self, key: str) -> bool:
        return self._client._request(operations.document_delete(key))


class Vectors(_Part):
    __slots__ = ()

    def add(self, name: str, element: str, vector: operations.Vector, *, attributes: Any = None) -> bool:
        return self._client._request(operations.vector_add(name, element, vector, attributes))

    def similar(self, name: str, vector: operations.Vector, *, count: int = 10, filter: str | None = None) -> list[VectorMatch]:
        return self._client._request(operations.vector_similar(name, vector, count, filter))

    def remove(self, name: str, element: str) -> bool:
        return self._client._request(operations.vector_remove(name, element))

    def count(self, name: str) -> int:
        return self._client._request(operations.vector_count(name))


class Contexts(_Part):
    __slots__ = ()

    def create(self) -> str:
        return self._client._request(operations.context_create(), CONTEXTS)

    def info(self, handle: str) -> ContextInfo:
        return self._client._request(operations.context_info(handle))

    def drop(self, handle: str) -> bool:
        return self._client._request(operations.context_drop(handle), CONTEXTS)


class Index(_Part):
    __slots__ = ("name",)

    def __init__(self, client: Eski, name: str) -> None:
        super().__init__(client)
        self.name = name

    def create(self, prefix: str, fields: Sequence[Field], *, on: Literal["json", "hash"] = "json") -> bool:
        return self._client._request(operations.index_create(self.name, prefix, fields, on))

    def drop(self) -> bool:
        return self._client._request(operations.index_drop(self.name))

    def text(self, words: str, *, match: operations.Match = "any", filter: str | None = None, count: int = 10,
             fields: Sequence[str] | None = None) -> SearchResult:
        request = operations.index_text(self.name, words, match, filter, count, fields)
        return SearchResult(0, ()) if request is None else self._client._request(request)

    def nearest(self, field: str, vector: operations.Vector, *, count: int = 10, filter: str | None = None,
                fields: Sequence[str] | None = None) -> SearchResult:
        return self._client._request(operations.index_nearest(self.name, field, vector, count, filter, fields))

    def hybrid(self, words: str, field: str, vector: operations.Vector, *, count: int = 10, match: operations.Match = "any",
               filter: str | None = None, fields: Sequence[str] | None = None) -> SearchResult:
        return self._client._request(operations.index_hybrid(self.name, words, field, vector, count, match, filter, fields))
