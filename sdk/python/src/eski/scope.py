from __future__ import annotations

import re
from contextvars import ContextVar, Token
from dataclasses import dataclass, field
from types import TracebackType
from typing import Any, Final

from ._contract import RESERVED_NAMES
from .errors import ScopeConflict, ScopeInvalid

_NAME: Final = r"[A-Za-z0-9][A-Za-z0-9_-]*(?: [A-Za-z0-9][A-Za-z0-9_-]*)*"
_LABEL: Final = re.compile(rf"{_NAME}(?://{_NAME}(?:/{_NAME})*)?")
_TRUST: Final = re.compile(_NAME)
_OWNER: Final = re.compile(r"[\x21-\x7e]{1,128}")
_CONTEXT: Final = re.compile(r"[0-9a-f]{32}")
_TOKEN: Final = re.compile(r"(?:[0-9a-f]{2})+\.[0-9a-f]{128}")


@dataclass(frozen=True, slots=True, kw_only=True)
class Scope:
    owner: str | None = None
    shared: bool = False
    label: str | None = None
    trust: str | None = None
    context: str | None = field(default=None, repr=False)
    token: str | None = field(default=None, repr=False)

    def __post_init__(self) -> None:
        for name, pattern in (("owner", _OWNER), ("label", _LABEL), ("trust", _TRUST), ("context", _CONTEXT), ("token", _TOKEN)):
            value = getattr(self, name)
            if value is not None and (not isinstance(value, str) or pattern.fullmatch(value) is None):
                raise ScopeInvalid(f"the {name} of the scope is malformed")
        if not isinstance(self.shared, bool):
            raise ScopeInvalid("shared is either true or false")
        if self.owner == "*":
            raise ScopeInvalid("the owner of the scope is malformed")
        for name in ("label", "trust"):
            value = getattr(self, name)
            if value is not None and value.upper() in RESERVED_NAMES:
                raise ScopeInvalid(f"the {name} of the scope is a reserved word")
        subjects = (self.owner is not None) + self.shared + (self.context is not None) + (self.token is not None)
        if subjects > 1:
            raise ScopeInvalid("a scope names one of owner, shared, context or token")
        if subjects == 0 and self.label is None:
            raise ScopeInvalid("a scope needs an owner, shared, a label, a context or a token")
        if self.trust is not None and self.label is None:
            raise ScopeInvalid("a trust level needs a label")
        if self.label is not None and (self.context is not None or self.token is not None):
            raise ScopeInvalid("a context or token already carries its label")

    @property
    def subject(self) -> tuple[str, str]:
        if self.owner is not None:
            return ("owner", self.owner)
        if self.shared:
            return ("shared", "")
        if self.context is not None:
            return ("context", self.context)
        if self.token is not None:
            return ("token", self.token)
        return ("login", "")

    def wire(self) -> tuple[str, ...]:
        words = ["LABEL", "AS"]
        if self.context is not None:
            return (*words, "CONTEXT", self.context)
        if self.token is not None:
            return (*words, "TOKEN", self.token)
        if self.label is not None:
            words.append(self.label)
        if self.trust is not None:
            words += ("TRUST", self.trust)
        if self.owner is not None:
            words += ("OWNER", self.owner)
        elif self.shared:
            words.append("SHARED")
        return tuple(words)

    def within(self, outer: Scope | None) -> Scope:
        if outer is not None and outer.subject != self.subject:
            raise ScopeConflict("a nested scope must keep the subject of the scope around it")
        return self


_ambient: ContextVar[Scope | None] = ContextVar("eski_scope", default=None)
_open: ContextVar[tuple[tuple[object, Token[Scope | None]], ...]] = ContextVar("eski_open", default=())


def current_scope() -> Scope | None:
    return _ambient.get()


class scope:
    __slots__ = ("_scope",)

    def __init__(self, value: Scope | None = None, /, **fields: Any) -> None:
        if value is not None and fields:
            raise ScopeInvalid("give either a scope or its fields")
        self._scope = value if value is not None else Scope(**fields)

    def __enter__(self) -> Scope:
        token = _ambient.set(self._scope.within(_ambient.get()))
        _open.set((*_open.get(), (self, token)))
        return self._scope

    def __exit__(self, kind: type[BaseException] | None, error: BaseException | None, trace: TracebackType | None) -> None:
        opened = _open.get()
        if opened and opened[-1][0] is self:
            try:
                _ambient.reset(opened[-1][1])
            except ValueError:
                pass
            else:
                _open.set(opened[:-1])
                return
        _open.set(())
        _ambient.set(None)
        if kind is None or kind is GeneratorExit:
            raise ScopeConflict("a scope was closed out of order or in another context; no scope is bound here now")

    async def __aenter__(self) -> Scope:
        return self.__enter__()

    async def __aexit__(self, kind: type[BaseException] | None, error: BaseException | None, trace: TracebackType | None) -> None:
        self.__exit__(kind, error, trace)
