import importlib
from collections.abc import Awaitable, Callable, Mapping, Sequence
from dataclasses import dataclass, field
from pathlib import Path

from eski import EskiError, Scope

Embedder = Callable[[str], Sequence[float] | Awaitable[Sequence[float]]]

PREFIX = "ESKI_MCP_"
KNOWN = frozenset((
    "HOST", "PORT", "USERNAME", "PASSWORD", "PASSWORD_FILE", "LOGIN", "OWNER", "LABEL", "CONTEXT", "TOKEN", "TOKEN_FILE",
    "VETTED", "VETTED_ONLY", "DIMENSIONS", "EMBEDDER"))


class SettingsError(ValueError):
    pass


def collect(environment: Mapping[str, str], prefix: str, known: frozenset[str]) -> dict[str, str]:
    given = {name.removeprefix(prefix): value for name, value in environment.items() if name.startswith(prefix) and value != ""}
    unknown = sorted(given.keys() - known)
    if unknown:
        raise SettingsError(f"unknown setting {prefix}{unknown[0]}")
    return given


def secret(given: Mapping[str, str], name: str, prefix: str) -> str | None:
    direct, path = given.get(name), given.get(f"{name}_FILE")
    if direct is not None and path is not None:
        raise SettingsError(f"set only one of {prefix}{name} and {prefix}{name}_FILE")
    if path is None:
        return direct
    try:
        return Path(path).read_text(encoding="utf-8").rstrip("\r\n")
    except (OSError, UnicodeError) as error:
        raise SettingsError(f"{prefix}{name}_FILE cannot be read") from error


def whole(given: Mapping[str, str], name: str, prefix: str, default: int, most: int) -> int:
    text = given.get(name, str(default))
    if not text.isascii() or not text.isdigit() or not 1 <= int(text) <= most:
        raise SettingsError(f"{prefix}{name} is a number between 1 and {most}")
    return int(text)


def flag(given: Mapping[str, str], name: str) -> bool:
    value = given.get(name, "no")
    if value not in ("yes", "no"):
        raise SettingsError(f"{PREFIX}{name} is yes or no")
    return value == "yes"


def load_embedder(name: str) -> Embedder:
    module, _, attribute = name.partition(":")
    try:
        found = getattr(importlib.import_module(module), attribute)
    except (ImportError, AttributeError, ValueError) as error:
        raise SettingsError(f"{PREFIX}EMBEDDER names no function; write it as module:function") from error
    if not callable(found):
        raise SettingsError(f"{PREFIX}EMBEDDER names no function; write it as module:function")
    return found  # type: ignore[no-any-return]


@dataclass(frozen=True)
class Settings:
    scope: Scope
    username: str
    password: str = field(repr=False)
    host: str = "127.0.0.1"
    port: int = 6399
    fixed_owner: str | None = None
    vetted: str | None = None
    vetted_only: bool = False
    dimensions: int | None = None
    embedder: Embedder | None = field(default=None, repr=False)

    def __post_init__(self) -> None:
        if self.scope.trust is not None:
            raise SettingsError("the scope takes no trust level, because everything an agent writes stays at the lowest one")
        if self.scope.shared or (self.scope.owner is None and self.scope.context is None and self.scope.token is None):
            raise SettingsError("the server needs one owner, context or token")
        if self.scope.owner is not None and self.scope.label is None:
            raise SettingsError(f"{PREFIX}OWNER needs {PREFIX}LABEL")
        if self.vetted_only and self.vetted is None:
            raise SettingsError(f"{PREFIX}VETTED_ONLY needs {PREFIX}VETTED")
        if self.vetted is not None and self.scope.label is None:
            raise SettingsError(f"{PREFIX}VETTED needs an owner and a label; a context or token carries its own trust level")
        if self.embedder is not None and self.dimensions is None:
            raise SettingsError(f"{PREFIX}EMBEDDER needs {PREFIX}DIMENSIONS")

    @classmethod
    def from_environment(cls, environment: Mapping[str, str]) -> "Settings":
        given = collect(environment, PREFIX, KNOWN)
        username, password, token = given.get("USERNAME"), secret(given, "PASSWORD", PREFIX), secret(given, "TOKEN", PREFIX)
        if username is None or password is None:
            raise SettingsError(f"{PREFIX}USERNAME and {PREFIX}PASSWORD or {PREFIX}PASSWORD_FILE are required")
        owner, label, context = given.get("OWNER"), given.get("LABEL"), given.get("CONTEXT")
        if sum(value is not None for value in (owner, context, token)) != 1:
            raise SettingsError(f"set exactly one of {PREFIX}OWNER, {PREFIX}CONTEXT and {PREFIX}TOKEN; there is no default identity")
        login = given.get("LOGIN", "fixed" if owner is not None else "shared")
        if login not in ("fixed", "shared"):
            raise SettingsError(f"{PREFIX}LOGIN is fixed or shared")
        if login == "fixed" and owner is None:
            raise SettingsError(f"{PREFIX}LOGIN=fixed needs {PREFIX}OWNER")
        try:
            scope = Scope(owner=owner, label=label, context=context, token=token)
        except EskiError as error:
            raise SettingsError(str(error)) from error
        return cls(
            scope=scope, username=username, password=password, host=given.get("HOST", "127.0.0.1"),
            port=whole(given, "PORT", PREFIX, 6399, 65535), fixed_owner=owner if login == "fixed" else None,
            vetted=given.get("VETTED"), vetted_only=flag(given, "VETTED_ONLY"),
            dimensions=whole(given, "DIMENSIONS", PREFIX, 1, 65536) if "DIMENSIONS" in given else None,
            embedder=load_embedder(given["EMBEDDER"]) if "EMBEDDER" in given else None)
