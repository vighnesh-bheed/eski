from __future__ import annotations

from collections.abc import AsyncIterator, Awaitable, Callable, Sequence
from typing import Any, Literal, NoReturn, Self, TypeVar

import redis.asyncio as redis
from redis.asyncio.client import Pipeline as BasePipeline
from redis.asyncio.client import PubSub as BasePubSub
from redis.asyncio.connection import SSLConnection, UnixDomainSocketConnection, parse_url
from redis.asyncio.retry import Retry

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
from .models import ContextInfo, Field, Forgotten, OwnerInfo, Provenance, SearchResult, VectorMatch, WhoAmI

T = TypeVar("T")


class Pipeline(Scoping, BasePipeline):  # type: ignore[misc]
    def __init__(self, client: Scoping, state: Outgoing, transaction: bool) -> None:
        self._identity = client._identity
        self._state = state
        BasePipeline.__init__(self, client.connection_pool, client.response_callbacks, transaction, None)  # type: ignore[attr-defined]

    async def _run(self, action: Callable[[], Awaitable[T]]) -> T:
        self._state.sent = False
        token = outgoing.set(self._state)
        try:
            return await action()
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

    async def immediate_execute_command(self, *args: Any, **options: Any) -> Any:
        self._allow(args)
        return await self._run(lambda: super(Pipeline, self).immediate_execute_command(*args, **options))

    def pipeline_execute_command(self, *args: Any, **options: Any) -> Any:
        self._allow(args)
        return super().pipeline_execute_command(*args, **options)

    async def execute(self, raise_on_error: bool = True) -> list[Any]:
        return await self._run(lambda: super(Pipeline, self).execute(raise_on_error))

    async def reset(self) -> None:  # type: ignore[override]
        sent = self._state.sent
        try:
            await self._run(super().reset)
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

    async def _run(self, action: Callable[[], Awaitable[T]]) -> T:
        self._state.sent = False
        token = outgoing.set(self._state)
        try:
            return await action()
        except FAILURES as error:
            raise failure(error, self._state) from error
        finally:
            outgoing.reset(token)

    async def execute_command(self, *args: Any) -> Any:
        if self._guarded and words(args)[0] not in SUBSCRIBING:
            raise CommandRefused("a subscription connection takes subscription commands only")
        return await self._run(lambda: super(PubSub, self).execute_command(*args))

    async def parse_response(self, block: bool = True, timeout: float = 0) -> Any:
        return await self._run(lambda: super(PubSub, self).parse_response(block=block, timeout=timeout))

    async def check_health(self) -> None:
        await self._run(super().check_health)

    async def ping(self, message: str | None = None) -> bool:
        if self._guarded:
            unsupported("ping on a subscription")
        return bool(await self._run(lambda: super(PubSub, self).ping(message)))


class Connected(Scoping, redis.Redis):  # type: ignore[misc]
    def _open(self, who: Identity, options: dict[str, Any]) -> None:
        self._identity = who
        redis.Redis.__init__(self, **settings(options, Retry))
        adopt(self.connection_pool, who)

    @classmethod
    def from_url(cls, url: str, **options: Any) -> Self:  # type: ignore[override]
        return cls(**{**url_settings(dict(parse_url(url)), SSLConnection, UnixDomainSocketConnection), **options})

    @classmethod
    def from_pool(cls, connection_pool: Any) -> NoReturn:
        unsupported("a foreign connection pool")

    def client(self) -> NoReturn:
        unsupported("a single connection client")

    def monitor(self) -> NoReturn:
        unsupported("monitor")

    def keyspace_notifications(self, *args: Any, **options: Any) -> NoReturn:
        unsupported("the keyspace notification helper")

    async def execute_command(self, *args: Any, **options: Any) -> Any:
        return await self._execute(args, options, NOTHING)

    async def _execute(self, args: tuple[Any, ...], options: dict[str, Any], allowed: frozenset[str]) -> Any:
        state = self._outgoing(args, allowed)
        token = outgoing.set(state)
        try:
            try:
                return await super().execute_command(*args, **options)
            except FAILURES as error:
                problem = failure(error, state)
                if not (state.retryable and state.sent and type(problem) is ConnectionLost):
                    raise problem from error
            try:
                return await super().execute_command(*args, **options)
            except FAILURES as error:
                raise failure(error, state) from error
        finally:
            outgoing.reset(token)

    def pipeline(self, transaction: bool = True, shard_hint: Any = None) -> Pipeline:
        return Pipeline(self, Outgoing(self._prefix()), transaction)

    def pubsub(self, **options: Any) -> PubSub:
        return PubSub(self._subscribing(), self._identity.mode != "ordinary", self.connection_pool, **options)

    async def _request(self, request: operations.Request[T], allowed: frozenset[str] = NOTHING) -> T:
        arguments = (request.arguments[0].encode(), *request.arguments[1:])
        return request.parse(await self._execute(arguments, {"NEVER_DECODE": True}, allowed))

    async def whoami(self) -> WhoAmI:
        return await self._request(operations.whoami())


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

    async def provenance(self, key: str) -> Provenance | None:
        return await self._request(operations.provenance(key))


class _Part:
    __slots__ = ("_client",)

    def __init__(self, client: Eski) -> None:
        self._client = client


class Documents(_Part):
    __slots__ = ()

    async def put(self, key: str, document: Any, *, path: str = "$") -> bool:
        return await self._client._request(operations.document_put(key, document, path))

    async def get(self, key: str) -> Any:
        return await self._client._request(operations.document_get(key))

    async def delete(self, key: str) -> bool:
        return await self._client._request(operations.document_delete(key))


class Vectors(_Part):
    __slots__ = ()

    async def add(self, name: str, element: str, vector: operations.Vector, *, attributes: Any = None) -> bool:
        return await self._client._request(operations.vector_add(name, element, vector, attributes))

    async def similar(self, name: str, vector: operations.Vector, *, count: int = 10, filter: str | None = None) -> list[VectorMatch]:
        return await self._client._request(operations.vector_similar(name, vector, count, filter))

    async def remove(self, name: str, element: str) -> bool:
        return await self._client._request(operations.vector_remove(name, element))

    async def count(self, name: str) -> int:
        return await self._client._request(operations.vector_count(name))


class Contexts(_Part):
    __slots__ = ()

    async def create(self) -> str:
        return await self._client._request(operations.context_create(), CONTEXTS)

    async def info(self, handle: str) -> ContextInfo:
        return await self._client._request(operations.context_info(handle))

    async def drop(self, handle: str) -> bool:
        return await self._client._request(operations.context_drop(handle), CONTEXTS)


class Index(_Part):
    __slots__ = ("name",)

    def __init__(self, client: Eski, name: str) -> None:
        super().__init__(client)
        self.name = name

    async def create(self, prefix: str, fields: Sequence[Field], *, on: Literal["json", "hash"] = "json") -> bool:
        return await self._client._request(operations.index_create(self.name, prefix, fields, on))

    async def drop(self) -> bool:
        return await self._client._request(operations.index_drop(self.name))

    async def text(self, words: str, *, match: operations.Match = "any", filter: str | None = None, count: int = 10,
             fields: Sequence[str] | None = None) -> SearchResult:
        request = operations.index_text(self.name, words, match, filter, count, fields)
        return SearchResult(0, ()) if request is None else await self._client._request(request)

    async def nearest(self, field: str, vector: operations.Vector, *, count: int = 10, filter: str | None = None,
                fields: Sequence[str] | None = None) -> SearchResult:
        return await self._client._request(operations.index_nearest(self.name, field, vector, count, filter, fields))

    async def hybrid(self, words: str, field: str, vector: operations.Vector, *, count: int = 10, match: operations.Match = "any",
               filter: str | None = None, fields: Sequence[str] | None = None) -> SearchResult:
        return await self._client._request(operations.index_hybrid(self.name, words, field, vector, count, match, filter, fields))


class EskiAdmin(Connected):
    def __init__(self, host: str = "localhost", port: int = 6379, *, username: str, password: str, **options: Any) -> None:
        self._open(Identity("admin"), {"host": host, "port": port, "username": username, "password": password, **options})

    async def forget_owner(self, owner: str) -> Forgotten:
        return await self._request(operations.owner_forget(owner))

    async def owner_info(self, owner: str) -> OwnerInfo:
        return await self._request(operations.owner_info(owner))

    async def list_owners(self) -> AsyncIterator[str]:
        cursor = "0"
        while True:
            cursor, owners = await self._request(operations.owner_list(cursor))
            for owner in owners:
                yield owner
            if cursor == "0":
                return

    async def set_owner_quota(self, owner: str, size: int) -> bool:
        return await self._request(operations.owner_quota(owner, size))


__all__ = ["Eski", "EskiAdmin"]
