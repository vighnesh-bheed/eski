# Eski for Node.js

A TypeScript client for [Eski](https://github.com/vighnesh-bheed/eski), a Redis-compatible in-memory store that keeps the data of many users apart inside one database. The client is a thin layer over the connection pool of [node-redis](https://github.com/redis/node-redis): its typed commands work as they are, and the owner, label and trust level of each request travel with it from a scope that your code sets.

The package needs Node.js 20.19 or newer, is an ES module and depends on node-redis 6.4.

## One pool, many users

```ts
import { createEski, runInScope } from "eski";

const db = createEski({ socket: { host: "127.0.0.1", port: 6399 }, username: "app", password });
await db.connect();

await runInScope({ label: "INTERNAL", owner: "alice" }, () => db.set("note", "refund the lamp"));
const seen = await runInScope({ label: "INTERNAL", owner: "bob" }, () => db.get("note"));
console.assert(seen === null);
```

The scope follows the asynchronous call chain through AsyncLocalStorage. A command without a scope rejects with `scope_missing` before anything is sent, and the server refuses it as well. A nested scope may change the label or the trust level but not the owner.

Set the scope from your authenticated session, never from user input or model output. Commands that would change the identity of a connection, such as `AUTH`, `RESET` or `LABEL AS`, are refused.

To pass a scope around explicitly, bind it:

```ts
const alice = db.bind({ label: "INTERNAL", owner: "alice" });
await alice.get("note");
```

## One login per user

When a login on the server is tied to one owner, name the owner you expect. Each new connection is checked before its first command. Without that name the client expects a login that serves many owners and refuses this one, and the operator's, with `identity_mismatch`.

```ts
const alice = createEski({ url: "redis://127.0.0.1:6399", username: "alice", password, fixedOwner: "alice" });
```

A plain Redis-compatible server, or an Eski server without owners, needs `ordinary: true`. The client never falls back to this on its own.

## Memories, documents and search

```ts
await runInScope({ label: "PUBLIC", trust: "VETTED" }, () =>
  curator.index("memories").create("mem:", [
    { name: "text", type: "text" },
    { name: "kind", type: "tag" },
    { name: "embedding", type: "vector", dimensions: 2 },
  ]));

await runInScope({ label: "INTERNAL", owner: "alice" }, async () => {
  await db.documents.put("mem:1", { text: "refund ticket for a lamp", kind: "note", embedding: [1, 0] });
  const found = await db.index("memories").hybrid("refund lamp", "embedding", [1, 0], { count: 5, filter: "@kind:{note}" });
  for (const hit of found.hits) console.log(hit.key, hit.score, hit.fields["text"], await db.provenance(hit.key));
});
```

An index definition has a scope of its own. Create one that everybody should use without an owner, at the lowest level and the highest trust, as above. `text`, `nearest` and `hybrid` treat the search words as plain words; `filter` is query syntax and belongs to your code.

`db.vectors` works with vector sets and keeps ranked results in order, `db.contexts` creates and drops contexts, and `db.json`, `db.ft` and the other node-redis modules are available for everything else.

## Pipelines and transactions

`db.multi()` builds a transaction or, with `execAsPipeline()`, a pipeline in the scope of the call that runs it. For `WATCH`, lease a connection:

```ts
await alice.execute(async (connection) => {
  await connection.watch("stock");
  const stock = Number(await connection.get("stock"));
  return connection.multi().set("stock", String(stock - 1)).exec();
});
```

A changed key rejects with `transaction_aborted`.

## Subscriptions

`createSubscriber()` opens a separate connection for a login with a fixed owner. A shared login cannot subscribe through this client, because Eski binds a subscription to the connection and not to a single command. It reconnects and subscribes again on its own. When the login no longer belongs to the expected owner by then, it closes, and later calls reject with `identity_mismatch`.

## Errors

`EskiError` has a `code` that is the same in every Eski client. An error the client has no name for stays the node-redis `ErrorReply` it was; `errorCode(error)` returns the code for both, also for the single replies of a pipeline. Cancelling with an `AbortSignal` rejects with the node-redis error.

A read is repeated once when the connection was lost. A write is never repeated, and nothing is queued while the connection is down; `outcomeUnknown` is true when a write may have run.

## Operators

`createEskiAdmin` is a separate client with separate credentials, for forgetting an owner, reading counts and setting quotas. Do not give it to request handlers or agents.

```ts
const admin = createEskiAdmin({ url: "redis://127.0.0.1:6399", username: "operator", password });
await admin.connect();
await admin.forgetOwner("alice");
```

## Not offered

Client-side caching, `MONITOR`, credential providers, key prefixes, custom scripts and modules, RESP2, cluster and Sentinel clients are not offered. Caches in particular are keyed by command and would mix users.

Eski is not affiliated with Redis Ltd. Redis is a trademark of Redis Ltd.
