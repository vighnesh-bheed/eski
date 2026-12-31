import argparse
import json
import os
import re
import sys
import time
from collections.abc import Mapping
from pathlib import Path
from typing import Any

from eski import Eski, EskiAdmin, EskiError, Field, error_code
from redis.exceptions import RedisError

from .config import SettingsError, collect, secret, whole
from .server import KNOWLEDGE, MEMORIES

PREFIX = "ESKI_OPERATOR_"
KNOWN = frozenset(("HOST", "PORT", "USERNAME", "PASSWORD", "PASSWORD_FILE"))
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")


def login(environment: Mapping[str, str]) -> dict[str, Any]:
    given = collect(environment, PREFIX, KNOWN)
    username, password = given.get("USERNAME"), secret(given, "PASSWORD", PREFIX)
    if username is None or password is None:
        raise SettingsError(f"{PREFIX}USERNAME and {PREFIX}PASSWORD or {PREFIX}PASSWORD_FILE are required")
    return {"host": given.get("HOST", "127.0.0.1"), "port": whole(given, "PORT", PREFIX, 6399, 65535),
            "username": username, "password": password, "decode_responses": True}


def setup(client: Eski, arguments: argparse.Namespace) -> dict[str, Any]:
    fields = [Field(name="text", type="text"), Field(name="kind", type="tag"), Field(name="created", type="numeric")]
    if arguments.dimensions is not None:
        fields.append(Field(name="embedding", type="vector", dimensions=arguments.dimensions))
    definition = client.bind(label=arguments.label, trust=arguments.trust)
    for name, prefix in (MEMORIES, KNOWLEDGE):
        definition.index(name).create(prefix, fields)
    return {"created": [MEMORIES[0], KNOWLEDGE[0]]}


def publish(client: Eski, arguments: argparse.Namespace) -> dict[str, Any]:
    entries = json.loads(Path(arguments.file).read_text(encoding="utf-8"))
    if not isinstance(entries, list):
        raise SettingsError("the file holds a JSON list of entries")
    for entry in entries:
        if not isinstance(entry, dict) or not entry.keys() <= {"id", "text", "kind", "embedding"}:
            raise SettingsError("an entry has an id and a text, and may have a kind and an embedding")
        if not isinstance(entry.get("id"), str) or NAME.fullmatch(entry["id"]) is None or not isinstance(entry.get("text"), str):
            raise SettingsError("an entry needs an id of letters, digits, dot, dash and underscore, and a text")
    shared = client.bind(label=arguments.label, trust=arguments.trust, shared=True)
    for entry in entries:
        document = {"kind": "reference", **entry, "created": time.time_ns() // 1_000_000}
        shared.documents.put(KNOWLEDGE[1] + document.pop("id"), document)
    return {"published": len(entries)}


def retract(client: Eski, arguments: argparse.Namespace) -> dict[str, Any]:
    shared = client.bind(label=arguments.label, trust=arguments.trust, shared=True)
    return {"removed": shared.documents.delete(KNOWLEDGE[1] + arguments.id)}


def forget(admin: EskiAdmin, arguments: argparse.Namespace) -> dict[str, Any]:
    if arguments.confirm != arguments.owner:
        raise SettingsError("repeat the owner with --confirm to remove everything this owner has")
    found = admin.forget_owner(arguments.owner)
    return {"owner": arguments.owner, "keys": found.keys, "elements": found.elements}


def parser() -> argparse.ArgumentParser:
    out = argparse.ArgumentParser(prog="eski-mcp-operator", description="Prepare and administer the store behind eski-mcp.")
    commands = out.add_subparsers(dest="command", required=True)
    for name, action, text in (("setup", setup, "create the two shared index definitions"),
                               ("publish", publish, "publish approved knowledge from a JSON file"),
                               ("retract", retract, "remove one published entry")):
        command = commands.add_parser(name, help=text)
        command.set_defaults(action=action, admin=False)
        command.add_argument("--label", required=True, help="the lowest level for setup, the level of the readers otherwise")
        command.add_argument("--trust", help="the highest trust level")
        if name == "setup":
            command.add_argument("--dimensions", type=int, help="the length of the embeddings")
        else:
            command.add_argument("file" if name == "publish" else "id")
    command = commands.add_parser("forget", help="remove everything one owner has")
    command.set_defaults(action=forget, admin=True)
    command.add_argument("owner")
    command.add_argument("--confirm", required=True, metavar="OWNER")
    return out


def main() -> int:
    arguments = parser().parse_args()
    try:
        with (EskiAdmin if arguments.admin else Eski)(**login(os.environ)) as client:
            print(json.dumps(arguments.action(client, arguments), sort_keys=True))
    except (SettingsError, OSError, json.JSONDecodeError) as error:
        print(f"eski-mcp-operator: {error}", file=sys.stderr)
        return 2
    except (EskiError, RedisError) as error:
        print(f"eski-mcp-operator: {error_code(error)}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
