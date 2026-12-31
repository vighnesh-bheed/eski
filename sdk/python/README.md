# Eski for Python

A Python client for [Eski](https://github.com/vighnesh-bheed/eski), a Redis-compatible in-memory store that keeps the data of many users apart inside one database. The client is a thin layer over [redis-py](https://github.com/redis/redis-py): every redis-py method works, and the owner, label and trust level of each request travel with it from a scope that your code sets.

The package needs Python 3.11 or newer and redis-py 8.

## One pool, many users

```python
from eski import Eski, scope

db = Eski("127.0.0.1", 6399, username="app", password=password, decode_responses=True)

with scope(label="INTERNAL", owner="alice"):
    db.set("note", "refund the lamp")

with scope(label="INTERNAL", owner="bob"):
    assert db.get("note") is None
```

The scope belongs to the current thread or asyncio task. A command without a scope raises `ScopeMissing` before anything is sent, and the server refuses it as well. A nested scope may change the label or the trust level but not the owner.

Set the scope from your authenticated session, never from user input or model output. Commands that would change the identity of a connection, such as `AUTH`, `RESET` or `LABEL AS`, are refused.

To pass a scope around explicitly, bind it:

```python
alice = db.bind(label="INTERNAL", owner="alice")
alice.get("note")
```

A new thread starts without a scope. Use a bound client there, or open the scope inside the thread. Do not keep a scope open across a `yield`: a generator runs in the thread or task that consumes it, so the scope would stay open there between two steps, and for good when the generator is closed elsewhere. Scopes close in the reverse order of opening; any other order clears them all and raises `ScopeConflict`.

## One login per user

When a login on the server is tied to one owner, name the owner you expect. Each new connection is checked before its first command. Without that name the client expects a login that serves many owners and refuses this one, and the operator's, with `IdentityMismatch`.

```python
alice = Eski("127.0.0.1", 6399, username="alice", password=password, fixed_owner="alice")
```

A plain Redis-compatible server, or an Eski server without owners, needs `ordinary=True`. The client never falls back to this on its own.

## Memories, documents and search

```python
from eski import Field

with scope(label="PUBLIC", trust="VETTED"):
    curator.index("memories").create("mem:", [
        Field(name="text", type="text"),
        Field(name="kind", type="tag"),
        Field(name="embedding", type="vector", dimensions=2),
    ])

with scope(label="INTERNAL", owner="alice"):
    db.documents.put("mem:1", {"text": "refund ticket for a lamp", "kind": "note", "embedding": [1.0, 0.0]})
    found = db.index("memories").hybrid("refund lamp", "embedding", [1.0, 0.0], count=5, filter="@kind:{note}")
    for hit in found.hits:
        print(hit.key, hit.score, hit.fields["text"], db.provenance(hit.key))
```

An index definition has a scope of its own. Create one that everybody should use without an owner, at the lowest level and the highest trust, as above. `text`, `nearest` and `hybrid` treat the search words as plain words; `filter` is query syntax and belongs to your code.

`db.vectors` works with vector sets, `db.contexts` creates and drops contexts, and `db.json()`, `db.ft()` and the other redis-py modules are available for everything else.

## asyncio

`eski.asyncio.Eski` has the same methods as coroutines. Scopes follow tasks, so concurrent requests on one pool stay apart.

```python
from eski.asyncio import Eski

async with scope(label="INTERNAL", owner="alice"):
    await db.set("note", "refund the lamp")
```

## Pipelines, transactions and subscriptions

`pipeline()` takes the scope in which it is created and keeps it. `watch`, `multi` and `execute` work as in redis-py.

`pubsub()` works with a login that has a fixed owner, or in a scope that names only an owner. Eski binds a subscription to the label of the connection, so a scope with a label, context or token is refused.

## Errors

Errors carry a `code` that is the same in every Eski client and also inherit from the matching redis-py exception. An error the client has no name for stays the redis-py exception it was, and `error_code(error)` returns `server_error` for it.

A read is repeated once when the connection was lost. A write is never repeated; `ConnectionLost` and `OperationTimeout` have `outcome_unknown` set when the write may have run.

## Operators

`EskiAdmin` is a separate client with separate credentials, for forgetting an owner, reading counts and setting quotas. Do not give it to request handlers or agents.

```python
from eski import EskiAdmin

with EskiAdmin("127.0.0.1", 6399, username="operator", password=password) as admin:
    print(admin.forget_owner("alice"))
```

## Not offered

Client-side caching, `monitor`, single-connection clients, foreign connection pools, cluster and Sentinel clients are not offered. Caches in particular are keyed by command and would mix users.

## RedisVL and LangChain

Pass the client where the library takes a Redis client, with `decode_responses` left off, and call the library inside a scope. This is tested with RedisVL 0.35 and langchain-redis 0.3.

Eski is not affiliated with Redis Ltd. Redis is a trademark of Redis Ltd.
