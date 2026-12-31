from __future__ import annotations

from collections.abc import Iterator
from typing import Any

from . import _operations as operations
from ._connection import Identity
from .client import Connected
from .models import Forgotten, OwnerInfo


class EskiAdmin(Connected):
    def __init__(self, host: str = "localhost", port: int = 6379, *, username: str, password: str, **options: Any) -> None:
        self._open(Identity("admin"), {"host": host, "port": port, "username": username, "password": password, **options})

    def forget_owner(self, owner: str) -> Forgotten:
        return self._request(operations.owner_forget(owner))

    def owner_info(self, owner: str) -> OwnerInfo:
        return self._request(operations.owner_info(owner))

    def list_owners(self) -> Iterator[str]:
        cursor = "0"
        while True:
            cursor, owners = self._request(operations.owner_list(cursor))
            yield from owners
            if cursor == "0":
                return

    def set_owner_quota(self, owner: str, size: int) -> bool:
        return self._request(operations.owner_quota(owner, size))
