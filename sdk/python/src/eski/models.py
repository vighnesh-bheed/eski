from __future__ import annotations

from collections.abc import Mapping
from dataclasses import dataclass, field
from typing import Any, Literal


@dataclass(frozen=True, slots=True)
class Hit:
    key: str
    fields: Mapping[str, Any]
    score: float | None = None
    distance: float | None = None


@dataclass(frozen=True, slots=True)
class SearchResult:
    total: int
    hits: tuple[Hit, ...]


@dataclass(frozen=True, slots=True)
class VectorMatch:
    id: str
    score: float
    attributes: Any = None


@dataclass(frozen=True, slots=True)
class Provenance:
    label: str
    trust: str | None
    owner: str | None
    shared: bool


@dataclass(frozen=True, slots=True)
class WhoAmI:
    login: str
    label: str
    trust: str
    owner: str | None


@dataclass(frozen=True, slots=True)
class ContextInfo:
    label: str
    trust: str
    owner: str | None


@dataclass(frozen=True, slots=True)
class Forgotten:
    keys: int
    elements: int
    bytes: int
    sequence: int


@dataclass(frozen=True, slots=True)
class OwnerInfo:
    keys: int
    elements: int
    bytes: int
    quota: int


@dataclass(frozen=True, slots=True, kw_only=True)
class Field:
    name: str
    type: Literal["text", "tag", "numeric", "vector"]
    path: str | None = None
    dimensions: int | None = None
    metric: Literal["COSINE", "L2", "IP"] = "COSINE"
    algorithm: Literal["FLAT", "HNSW"] = "FLAT"
    options: tuple[str, ...] = field(default=())
