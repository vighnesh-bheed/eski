from __future__ import annotations

import json
import re
import sys
from array import array
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from typing import Any, Generic, Literal, TypeVar

from ._connection import pairs, text
from .models import ContextInfo, Field, Forgotten, Hit, OwnerInfo, Provenance, SearchResult, VectorMatch, WhoAmI

T = TypeVar("T")
Vector = Sequence[float] | bytes
Match = Literal["any", "all"]
_SEPARATORS = re.compile(r"[\x00-/:-@\[-^`{-\x7f]+")
_SYNTAX = re.compile(r"_+|ismissing", re.IGNORECASE)
_PROVENANCE = re.compile(r"(?P<label>[^;]*?)(?:;(?P<trust>.*?))?(?: OWNER (?P<owner>\S+)|(?P<shared> SHARED))?")


@dataclass(frozen=True, slots=True)
class Request(Generic[T]):
    arguments: tuple[Any, ...]
    parse: Callable[[Any], T]


def blob(vector: Vector) -> bytes:
    if isinstance(vector, bytes):
        return vector
    values = array("f", vector)
    if sys.byteorder == "big":
        values.byteswap()
    return values.tobytes()


def value(raw: Any) -> Any:
    if isinstance(raw, bytes):
        try:
            return raw.decode()
        except UnicodeDecodeError:
            return raw
    return raw


def flag(raw: Any) -> bool:
    return bool(raw)


def accepted(raw: Any) -> bool:
    return bool(text(raw) == "OK")


def document_put(key: str, document: Any, path: str) -> Request[bool]:
    return Request(("JSON.SET", key, path, json.dumps(document, ensure_ascii=False, separators=(",", ":"))), accepted)


def document_get(key: str) -> Request[Any]:
    return Request(("JSON.GET", key), lambda raw: None if raw is None else json.loads(raw))


def document_delete(key: str) -> Request[bool]:
    return Request(("JSON.DEL", key), flag)


def vector_add(name: str, element: str, vector: Vector, attributes: Any) -> Request[bool]:
    arguments: tuple[Any, ...] = ("VADD", name, "FP32", blob(vector), element)
    if attributes is not None:
        arguments += ("SETATTR", json.dumps(attributes, ensure_ascii=False, separators=(",", ":")))
    return Request(arguments, flag)


def vector_similar(name: str, vector: Vector, count: int, where: str | None) -> Request[list[VectorMatch]]:
    arguments: tuple[Any, ...] = ("VSIM", name, "FP32", blob(vector), "WITHSCORES", "WITHATTRIBS", "COUNT", count)
    if where is not None:
        arguments += ("FILTER", where)

    def parse(raw: Any) -> list[VectorMatch]:
        if isinstance(raw, dict):
            rows = [(name, *found) for name, found in raw.items()]
        else:
            rows = list(zip(raw[::3], raw[1::3], raw[2::3], strict=True)) if raw else []
        return [VectorMatch(text(name), float(score), None if extra is None else json.loads(extra)) for name, score, extra in rows]

    return Request(arguments, parse)


def vector_remove(name: str, element: str) -> Request[bool]:
    return Request(("VREM", name, element), flag)


def vector_count(name: str) -> Request[int]:
    return Request(("VCARD", name), int)


def index_create(name: str, prefix: str, fields: Sequence[Field], on: Literal["json", "hash"]) -> Request[bool]:
    arguments: list[Any] = ["FT.CREATE", name, "ON", on.upper(), "PREFIX", 1, prefix, "SCHEMA"]
    for item in fields:
        source = item.path or (f"$.{item.name}" if on == "json" else item.name)
        arguments += [source, "AS", item.name] if source != item.name else [item.name]
        arguments.append(item.type.upper())
        if item.type == "vector":
            if item.dimensions is None:
                raise ValueError("a vector field needs its dimensions")
            settings = ("TYPE", "FLOAT32", "DIM", item.dimensions, "DISTANCE_METRIC", item.metric)
            arguments += [item.algorithm, len(settings), *settings]
        arguments += item.options
    return Request(tuple(arguments), accepted)


def index_drop(name: str) -> Request[bool]:
    return Request(("FT.DROPINDEX", name), accepted)


def plain_query(words: str, match: Match) -> str | None:
    found = [f'"{word}"' if _SYNTAX.fullmatch(word) else word for word in _SEPARATORS.sub(" ", words).split()]
    return (" " if match == "all" else "|").join(found) if found else None


def _fields(raw: Any) -> dict[str, Any]:
    items = raw.items() if isinstance(raw, dict) else zip(raw[::2], raw[1::2], strict=True)
    found = {text(name): value(content) for name, content in items}
    document = found.pop("$", None)
    if document is not None:
        parsed = json.loads(document)
        found = {**parsed, **found} if isinstance(parsed, dict) else {"$": parsed, **found}
    return found


def _hit(key: Any, raw: Any, score: Any, distance: bool) -> Hit:
    fields = _fields(raw or [])
    away = fields.pop("__distance", None) if distance else None
    return Hit(text(key), fields, None if score is None else float(score), None if away is None else float(away))


def _search(raw: Any, scores: bool, distance: bool) -> SearchResult:
    if isinstance(raw, dict):
        reply = {text(name): content for name, content in raw.items()}
        rows = [{text(name): content for name, content in row.items()} for row in reply["results"]]
        return SearchResult(int(reply["total_results"]), tuple(
            _hit(row["id"], row.get("extra_attributes"), row.get("score") if scores else None, distance) for row in rows))
    width = 3 if scores else 2
    rows = [raw[start:start + width] for start in range(1, len(raw), width)]
    return SearchResult(int(raw[0]), tuple(_hit(row[0], row[-1], row[1] if scores else None, distance) for row in rows))


def _returned(fields: Sequence[str] | None, extra: tuple[str, ...]) -> tuple[Any, ...]:
    return () if fields is None else ("RETURN", len(fields) + len(extra), *fields, *extra)


def index_text(name: str, words: str, match: Match, where: str | None, limit: int,
               fields: Sequence[str] | None) -> Request[SearchResult] | None:
    query = plain_query(words, match)
    if query is None:
        return None
    query = f"({query})" if where is None else f"({where}) ({query})"
    return Request(("FT.SEARCH", name, query, "WITHSCORES", *_returned(fields, ()), "LIMIT", 0, limit, "DIALECT", 2),
                   lambda raw: _search(raw, True, False))


def index_nearest(name: str, field: str, vector: Vector, count: int, where: str | None,
                  fields: Sequence[str] | None) -> Request[SearchResult]:
    query = f"({where or '*'})=>[KNN {int(count)} @{field} $vector AS __distance]"
    return Request(("FT.SEARCH", name, query, "SORTBY", "__distance", *_returned(fields, ("__distance",)), "LIMIT", 0, count,
                    "PARAMS", 2, "vector", blob(vector), "DIALECT", 2), lambda raw: _search(raw, False, True))


def index_hybrid(name: str, words: str, field: str, vector: Vector, count: int, match: Match, where: str | None,
                 fields: Sequence[str] | None) -> Request[SearchResult]:
    query = plain_query(words, match)
    if query is None:
        return index_nearest(name, field, vector, count, where, fields)
    query = f"({query})" if where is None else f"({where}) ({query})"
    loaded = ("@__key", "@__score", *(("@$",) if fields is None else tuple("@" + item for item in fields)))
    narrowed = () if where is None else ("FILTER", where)

    def parse(raw: Any) -> SearchResult:
        reply = {text(key): content for key, content in (raw.items() if isinstance(raw, dict) else zip(raw[::2], raw[1::2], strict=True))}
        hits = []
        for row in reply["results"]:
            found = _fields(row)
            key, score = found.pop("__key"), found.pop("__score")
            hits.append(Hit(key, found, float(score)))
        return SearchResult(int(reply["total_results"]), tuple(hits))

    return Request(("FT.HYBRID", name, "SEARCH", query, "VSIM", "@" + field, "$vector", "KNN", 2, "K", count, *narrowed,
                    "COMBINE", "RRF", 2, "CONSTANT", 60, "LOAD", len(loaded), *loaded, "LIMIT", 0, count,
                    "PARAMS", 2, "vector", blob(vector)), parse)


def provenance(key: str) -> Request[Provenance | None]:
    def parse(raw: Any) -> Provenance | None:
        found = None if raw is None else _PROVENANCE.fullmatch(text(raw))
        if found is None:
            return None
        return Provenance(found["label"], found["trust"], found["owner"], found["shared"] is not None)

    return Request(("LABEL", "OF", key), parse)


def whoami() -> Request[WhoAmI]:
    def parse(raw: Any) -> WhoAmI:
        facts = pairs(raw)
        return WhoAmI(facts["login"], facts["marking"], facts["trust"], facts.get("owner"))

    return Request(("LABEL", "WHOAMI"), parse)


def context_create() -> Request[str]:
    return Request(("CONTEXT", "CREATE"), text)


def context_info(handle: str) -> Request[ContextInfo]:
    def parse(raw: Any) -> ContextInfo:
        facts = pairs(raw)
        return ContextInfo(facts["marking"], facts["trust"], facts.get("owner"))

    return Request(("CONTEXT", "INFO", handle), parse)


def context_drop(handle: str) -> Request[bool]:
    return Request(("CONTEXT", "DROP", handle), accepted)


def owner_forget(owner: str) -> Request[Forgotten]:
    def parse(raw: Any) -> Forgotten:
        facts = pairs(raw)
        return Forgotten(int(facts["keys"]), int(facts["elements"]), int(facts["bytes"]), int(facts["sequence"]))

    return Request(("OWNERS", "FORGET", owner), parse)


def owner_info(owner: str) -> Request[OwnerInfo]:
    def parse(raw: Any) -> OwnerInfo:
        facts = pairs(raw)
        return OwnerInfo(int(facts["keys"]), int(facts["elements"]), int(facts["bytes"]), int(facts["quota"]))

    return Request(("OWNERS", "INFO", owner), parse)


def owner_list(cursor: str) -> Request[tuple[str, list[str]]]:
    return Request(("OWNERS", "LIST", cursor), lambda raw: (text(raw[0]), [text(item) for item in raw[1]]))


def owner_quota(owner: str, size: int) -> Request[bool]:
    return Request(("OWNERS", "QUOTA", owner, "LIMIT", size), accepted)
