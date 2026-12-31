# Eski for Go

A Go client for [Eski](https://github.com/vighnesh-bheed/eski), a Redis-compatible in-memory store that keeps the data of many users apart inside one database. The client is a thin layer over [go-redis](https://github.com/redis/go-redis): its typed commands work as they are, and the owner, label and trust level of each request travel with it in the context.

The module path is `github.com/vighnesh-bheed/eski/sdk/go`. It needs Go 1.26 or newer and go-redis 9.24.

## One pool, many users

```go
db, err := eski.NewClient(eski.Options{Addr: "127.0.0.1:6399", Username: "app", Password: password})

alice, err := eski.WithScope(ctx, eski.Scope{Label: "INTERNAL", Owner: "alice"})
db.Set(alice, "note", "refund the lamp", 0)

bob, err := eski.WithScope(ctx, eski.Scope{Label: "INTERNAL", Owner: "bob"})
db.Get(bob, "note").Err() // redis.Nil
```

A command whose context has no scope fails with `ScopeMissing` before anything is sent, and the server refuses it as well. A nested scope may change the label or the trust level but not the owner; `WithScope` returns an error otherwise.

Set the scope from your authenticated session, never from user input or model output. Commands that would change the identity of a connection, such as `AUTH`, `RESET` or `LABEL AS`, are refused.

## One login per user

When a login on the server is tied to one owner, name the owner you expect. Each new connection is checked before its first command. Without that name the client expects a login that serves many owners and refuses this one, and the operator's, with `IdentityMismatch`.

```go
alice, err := eski.NewClient(eski.Options{Addr: "127.0.0.1:6399", Username: "alice", Password: password, FixedOwner: "alice"})
```

A plain Redis-compatible server, or an Eski server without owners, needs `Ordinary: true`. The client never falls back to this on its own.

## Memories, documents and search

```go
definition, err := eski.WithScope(ctx, eski.Scope{Label: "PUBLIC", Trust: "VETTED"})
err = curator.Index("memories").Create(definition, "mem:",
	eski.Field{Name: "text", Type: "text"},
	eski.Field{Name: "kind", Type: "tag"},
	eski.Field{Name: "embedding", Type: "vector", Dimensions: 2})

err = db.Documents().Put(alice, "mem:1", map[string]any{"text": "refund ticket", "kind": "note", "embedding": []float32{1, 0}})
found, err := db.Index("memories").Hybrid(alice, "refund lamp", "embedding", []float32{1, 0}, eski.SearchOptions{Count: 5, Filter: "@kind:{note}"})
for _, hit := range found.Hits {
	source, _, err := db.Provenance(alice, hit.Key)
}
```

An index definition has a scope of its own. Create one that everybody should use without an owner, at the lowest level and the highest trust, as above. `Text`, `Nearest` and `Hybrid` treat the search words as plain words; `Filter` is query syntax and belongs to your code. `Index.Create` covers JSON documents; use `FTCreate` for hashes.

`db.Vectors()` works with vector sets, `db.Contexts()` creates and drops contexts, and all other go-redis commands are available on the client.

## Pipelines, transactions and subscriptions

`Pipelined`, `TxPipelined` and `Watch` work as in go-redis and take the scope from the context they are called with. A changed key gives `TransactionAborted`, which also matches `redis.TxFailedErr`.

`Subscribe` and `PSubscribe` need a login with a fixed owner, because Eski binds a subscription to the connection and not to a single command. They return an error where go-redis would not.

## Errors, deadlines and retries

`eski.CodeOf(err)` returns a code that is the same in every Eski client. `*eski.Error` wraps the go-redis error, and an error the client has no name for stays the go-redis error it was. `redis.Nil` is never changed.

A read is repeated once when the connection was lost. A write is never repeated; `OutcomeUnknown` is true when it may have run. A deadline on the context interrupts a command that waits for its reply. Cancelling a context stops commands that were not sent yet, but go-redis does not interrupt one that already waits.

## Operators

`eski.NewAdmin` returns a separate client with separate credentials, for forgetting an owner, reading counts and setting quotas. Do not give it to request handlers or agents.

```go
operator, err := eski.NewAdmin(eski.Options{Addr: "127.0.0.1:6399", Username: "operator", Password: password})
_, err = operator.ForgetOwner(ctx, "alice")
```

## Not offered

Client-side caching, automatic retries of writes, RESP3, `MONITOR`, cluster and Sentinel clients are not offered. Caches in particular are keyed by command and would mix users.

Eski is not affiliated with Redis Ltd. Redis is a trademark of Redis Ltd.
