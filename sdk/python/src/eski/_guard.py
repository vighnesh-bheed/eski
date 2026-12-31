from __future__ import annotations

from typing import Any

from ._contract import REFUSED, RETRYABLE
from .errors import CommandRefused


def words(arguments: tuple[Any, ...]) -> tuple[str, str]:
    found: list[bytes] = []
    for position, argument in enumerate(arguments[:2]):
        if isinstance(argument, str):
            argument = argument.encode("utf-8", "ignore")
        elif isinstance(argument, (bytearray, memoryview)):
            argument = bytes(argument)
        elif not isinstance(argument, bytes):
            if position == 0:
                break
            argument = str(argument).encode()
        found += argument.split() if position == 0 else [argument]
        if position == 0 and not found:
            break
    names = [word.decode("latin-1").lower() for word in found[:2]]
    return names[0] if names else "", names[1] if len(names) > 1 else ""


def check(arguments: tuple[Any, ...], allowed: frozenset[str] = frozenset()) -> bool:
    name, sub = words(arguments)
    if not name:
        raise CommandRefused("a command needs a name")
    joined = f"{name}|{sub}"
    for candidate in (name, joined):
        group = REFUSED.get(candidate)
        if group is not None and candidate not in allowed:
            raise CommandRefused(f"{candidate.replace('|', ' ').upper()} is not sent through a scoped client ({group} command)")
    return name in RETRYABLE or joined in RETRYABLE
