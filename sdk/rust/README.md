# Eski for Rust

An async Rust client for [Eski](https://github.com/vighnesh-bheed/eski), a Redis-compatible in-memory store that keeps the data of many users apart inside one database. The client is a thin layer over the [redis](https://crates.io/crates/redis) crate: its typed commands work as they are, and the owner, label and trust level belong to the connection value you hold.

It needs Rust 1.88 or newer and Tokio. TLS is available through the features `tls-rustls` and `tls-native-tls`.

## One connection, many users

```rust,no_run
use eski::redis::AsyncCommands;
use eski::{Client, Config, Scope};

# async fn run(password: &str) -> Result<(), Box<dyn std::error::Error>> {
let client = Client::new(Config::new("redis://127.0.0.1:6399")?.credentials("app", password))?;

let mut alice = client.scope(Scope::owner("alice").label("INTERNAL"))?;
let () = alice.set("note", "refund the lamp").await?;

let mut bob = client.scope(Scope::owner("bob").label("INTERNAL"))?;
assert_eq!(bob.get::<_, Option<String>>("note").await?, None);
# Ok(())
# }
```

`Client` cannot send data commands itself, so a command without a scope does not compile. `client.connection()` returns `ScopeMissing` unless the login is tied to one owner. All scoped connections share one multiplexed connection to the server and are cheap to create per request. `connection.scope` narrows a scope and refuses another owner.

Set the scope from your authenticated session, never from user input or model output. Commands that would change the identity of a connection, such as `AUTH`, `RESET` or `LABEL AS`, are refused.

## One login per user

When a login on the server is tied to one owner, name the owner you expect. Each new connection is checked before its first command. Without that name the client expects a login that serves many owners and refuses this one, and the operator's, with `Code::IdentityMismatch`.

```rust,no_run
# use eski::{Client, Config};
# async fn run(password: &str) -> eski::Result<()> {
let config = Config::new("redis://127.0.0.1:6399")?.credentials("alice", password).fixed_owner("alice");
let alice = Client::new(config)?.connection()?;
# Ok(())
# }
```

A plain Redis-compatible server, or an Eski server without owners, needs `.ordinary()`. The client never falls back to this on its own.

## Memories, documents and search

```rust,no_run
# use eski::{Client, Field, FieldKind, Scope, SearchOptions};
# use serde_json::json;
# async fn run(curator: Client, client: Client) -> eski::Result<()> {
let definition = curator.scope(Scope::at_label("PUBLIC").trust("VETTED"))?;
let fields = [
    Field::new("text", FieldKind::Text),
    Field::new("kind", FieldKind::Tag),
    Field::vector("embedding", 2),
];
definition.index("memories").create("mem:", &fields).await?;

let alice = client.scope(Scope::owner("alice").label("INTERNAL"))?;
let memory = json!({"text": "refund ticket", "kind": "note", "embedding": [1.0, 0.0]});
alice.documents().put("mem:1", &memory).await?;

let options = SearchOptions { count: 5, filter: Some("@kind:{note}".into()), ..Default::default() };
let found = alice.index("memories").hybrid("refund lamp", "embedding", &[1.0, 0.0], &options).await?;
for hit in found.hits {
    println!("{} {:?}", hit.key, alice.provenance(&hit.key).await?);
}
# Ok(())
# }
```

An index definition has a scope of its own. Create one that everybody should use without an owner, at the lowest level and the highest trust, as above. `text`, `nearest` and `hybrid` treat the search words as plain words; `filter` is query syntax and belongs to your code. `Index::create` covers JSON documents.

`vectors()` works with vector sets and `contexts()` creates and drops contexts. Any other command goes through `redis::cmd` and the typed command traits.

## Pipelines, transactions, blocking commands and subscriptions

Pipelines and `atomic` pipelines of the redis crate work on a scoped connection. `connection.transaction(&pipeline)` returns `TransactionAborted` when a watched key changed.

`WATCH` and blocking commands such as `BLPOP` need `connection.dedicated().await?`, which opens a connection of its own with the same scope. It has no response timeout and does not reconnect. Use one per task; `redis::aio::transaction_async` works with it.

`subscribe` and `psubscribe` need a login with a fixed owner, because Eski binds a subscription to the connection and not to a single command.

## Errors, cancellation and retries

`eski::Error` has a `code()` that is the same in every Eski client, and keeps the error of the redis crate as its source. The typed command traits return `RedisError`; turn it into `eski::Error` with `Error::from` to read the code.

A read is repeated once when the connection was lost. A write is never repeated, and `outcome_unknown()` is true when it may have run. After a conversion from `RedisError` it is true for every lost command, because that type does not say what the command was. Dropping a future does not stop a command that was already sent. After a timeout the next request opens a new shared connection.

## Operators

`Admin` is a separate client with separate credentials, for forgetting an owner, reading counts and setting quotas. Do not give it to request handlers or agents.

```rust,no_run
# use eski::{Admin, Config};
# async fn run(password: &str) -> eski::Result<()> {
let operator = Admin::new(Config::new("redis://127.0.0.1:6399")?.credentials("operator", password))?;
operator.forget_owner("alice").await?;
# Ok(())
# }
```

## Not offered

Client-side caching, automatic retries of writes, a blocking API, `MONITOR`, cluster and Sentinel clients are not offered. Caches in particular are keyed by command and would mix users.

Eski is not affiliated with Redis Ltd. Redis is a trademark of Redis Ltd.
