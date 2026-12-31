from __future__ import annotations

from contextvars import ContextVar
from dataclasses import dataclass
from typing import Any, Literal

import redis.asyncio.connection as asynchronous
import redis.connection as synchronous
import redis.exceptions as base

from .errors import AccessControlUnavailable, IdentityMismatch, OperatorRequired, ScopeMissing, translate, translate_reply

Mode = Literal["scoped", "fixed", "ordinary", "admin"]
WHOAMI = ("LABEL", "WHOAMI")


@dataclass(slots=True)
class Outgoing:
    prefix: tuple[str, ...] = ()
    retryable: bool = False
    sent: bool = False


outgoing: ContextVar[Outgoing | None] = ContextVar("eski_outgoing", default=None)


@dataclass(frozen=True, slots=True)
class Identity:
    mode: Mode
    owner: str | None = None

    def verify(self, reply: Any) -> None:
        facts = pairs(reply)
        if "owners" not in facts:
            raise AccessControlUnavailable("the server runs without owners")
        if self.mode == "fixed":
            if facts["owners"] != "fixed" or facts.get("owner") != self.owner:
                raise IdentityMismatch("the login is not bound to the expected owner")
        elif self.mode == "admin":
            if not (facts.get("top") and facts.get("owner-operator")):
                raise OperatorRequired("the login is not an operator of owners")
        elif facts.get("owner-operator"):
            raise IdentityMismatch("the login belongs to the operator; use the administrative client")
        elif facts["owners"] == "fixed":
            raise IdentityMismatch("the login belongs to one owner; name that owner as the fixed owner")

    @property
    def verified(self) -> bool:
        return self.mode != "ordinary"


def text(value: Any) -> Any:
    return value.decode("utf-8", "replace") if isinstance(value, bytes) else value


def pairs(reply: Any) -> dict[str, Any]:
    if isinstance(reply, dict):
        return {text(key): text(value) for key, value in reply.items()}
    if not isinstance(reply, (list, tuple)):
        return {}
    items = [text(item) for item in reply]
    return dict(zip(items[::2], items[1::2], strict=True))


class _Prefixing:
    identity: Identity
    handshake: bool = False

    def _wrap(self, arguments: tuple[Any, ...]) -> tuple[Any, ...]:
        if self.handshake:
            return arguments
        current = outgoing.get()
        if current is None:
            raise ScopeMissing("the command did not pass through an Eski client")
        if not current.prefix:
            return arguments
        name = arguments[0]
        head = name.encode().split() if isinstance(name, str) else name.split()
        return (*current.prefix, *head, *arguments[1:])

    def _mark_sent(self) -> None:
        current = outgoing.get()
        if current is not None and not self.handshake:
            current.sent = True


class _Synchronous(_Prefixing):
    def send_command(self, *args: Any, **kwargs: Any) -> None:
        super().send_command(*self._wrap(args), **kwargs)  # type: ignore[misc]

    def pack_command(self, *args: Any) -> Any:
        return super().pack_command(*self._wrap(args))  # type: ignore[misc]

    def pack_commands(self, commands: Any) -> Any:
        return super().pack_commands([self._wrap(tuple(command)) for command in commands])  # type: ignore[misc]

    def send_packed_command(self, command: Any, check_health: bool = True) -> None:
        if not self.handshake:
            self.connect()  # type: ignore[attr-defined]
            if check_health:
                self.check_health()  # type: ignore[attr-defined]
                check_health = False
        self._mark_sent()
        super().send_packed_command(command, check_health=check_health)  # type: ignore[misc]

    def read_response(self, *args: Any, **kwargs: Any) -> Any:
        try:
            return translate_reply(super().read_response(*args, **kwargs))  # type: ignore[misc]
        except (base.ResponseError, base.AuthenticationError, base.AuthorizationError) as error:
            found = translate(error)
            if found is error:
                raise
            raise found from error

    def on_connect_check_health(self, check_health: bool = True) -> None:
        self.handshake = True
        try:
            super().on_connect_check_health(check_health=check_health)  # type: ignore[misc]
            if self.identity.verified:
                self.send_command(*WHOAMI, check_health=False)
                self.identity.verify(self.read_response())
        finally:
            self.handshake = False

    def _send_ping(self) -> None:
        self.handshake = True
        try:
            super()._send_ping()  # type: ignore[misc]
        finally:
            self.handshake = False


class _Asynchronous(_Prefixing):
    def pack_command(self, *args: Any) -> Any:
        return super().pack_command(*self._wrap(args))  # type: ignore[misc]

    async def send_packed_command(self, command: Any, check_health: bool = True) -> None:
        if not self.handshake:
            await self.connect()  # type: ignore[attr-defined]
            if check_health:
                await self.check_health()  # type: ignore[attr-defined]
                check_health = False
        self._mark_sent()
        await super().send_packed_command(command, check_health=check_health)  # type: ignore[misc]

    async def read_response(self, *args: Any, **kwargs: Any) -> Any:
        try:
            return translate_reply(await super().read_response(*args, **kwargs))  # type: ignore[misc]
        except (base.ResponseError, base.AuthenticationError, base.AuthorizationError) as error:
            found = translate(error)
            if found is error:
                raise
            raise found from error

    async def on_connect_check_health(self, check_health: bool = True) -> None:
        self.handshake = True
        try:
            await super().on_connect_check_health(check_health=check_health)  # type: ignore[misc]
            if self.identity.verified:
                await self.send_command(*WHOAMI, check_health=False)  # type: ignore[attr-defined]
                self.identity.verify(await self.read_response())
        finally:
            self.handshake = False

    async def _send_ping(self) -> None:
        self.handshake = True
        try:
            await super()._send_ping()  # type: ignore[misc]
        finally:
            self.handshake = False


def connection_class(kind: type, identity: Identity) -> type:
    if issubclass(kind, synchronous.AbstractConnection):
        layer: type = _Synchronous
    elif issubclass(kind, asynchronous.AbstractConnection):
        layer = _Asynchronous
    else:
        raise TypeError("unknown connection class")
    return type("Eski" + kind.__name__, (layer, kind), {"identity": identity})
