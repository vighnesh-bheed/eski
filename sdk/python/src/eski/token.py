from __future__ import annotations

from .errors import ScopeInvalid
from .scope import Scope


def token_statement(scope: Scope, *, audience: str, expires: int) -> bytes:
    if scope.token is not None or scope.context is not None or scope.label is None:
        raise ScopeInvalid("a token statement needs a label and at most an owner or shared")
    if not audience or any(ord(letter) < 33 or ord(letter) > 126 for letter in audience):
        raise ScopeInvalid("the audience of a token is malformed")
    lines = ["eski-label-token 1", "marking " + scope.label]
    if scope.trust is not None:
        lines.append("trust " + scope.trust)
    lines += [f"expires {int(expires)}", "audience " + audience]
    if scope.owner is not None:
        lines.append("owner " + scope.owner)
    elif scope.shared:
        lines.append("shared")
    return "\n".join(lines).encode()


def encode_token(statement: bytes, signature: bytes) -> str:
    if len(signature) != 64:
        raise ScopeInvalid("an Ed25519 signature has 64 bytes")
    return f"{statement.hex()}.{signature.hex()}"
