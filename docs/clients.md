# Client libraries

Four clients live in this repository: [Python](../sdk/python/README.md), [TypeScript](../sdk/typescript/README.md), [Go](../sdk/go/README.md) and [Rust](../sdk/rust/README.md). Each one is a thin layer over an established Redis client, whose commands keep working. The layer adds one thing: the owner, label and trust level of a request come from a scope that the application sets, and never from the arguments of a call. Any other Redis client works with Eski too, and then the application has to send the [`LABEL AS`](labels.md) prefix itself.

| Client | Package | Built on | Needs | Where the scope lives |
| --- | --- | --- | --- | --- |
| Python | `eski` | redis-py 8 | Python 3.11 | the thread or asyncio task |
| TypeScript | `eski` | node-redis 6.4 | Node.js 20.19 | the asynchronous call chain |
| Go | `github.com/vighnesh-bheed/eski/sdk/go` | go-redis 9.24 | Go 1.26 | the context |
| Rust | `eski` | redis 1.8 with Tokio | Rust 1.88 | the connection value |

The packages are not in a public registry yet. Install them from a checkout:

```sh
pip install ./sdk/python
npm install ./sdk/typescript
go mod edit -replace github.com/vighnesh-bheed/eski/sdk/go=/path/to/eski/sdk/go
cargo add eski --path /path/to/eski/sdk/rust
```

The TypeScript folder has to be built once with `npm ci` and `npm run build` before it is installed.

## Three ways to log in

| Login on the server | Client setting | Use |
| --- | --- | --- |
| serves many owners, with `owners:*` | none, this is the default | one pool in a web application; every request opens a scope |
| tied to one owner, with `owner:alice` | fixed owner | one process or one agent for each user; the server enforces the owner even if the process is taken over |
| a server without owners | ordinary | a plain Redis-compatible client |

With the first two, every new connection asks the server who it is before its first command, and a wrong answer closes it. A client never falls back to the third way on its own: when the server has no owners, or the login is not the expected one, the call fails. The default client also refuses a login tied to one owner and the login of the operator, so that a mixed-up credential shows at once. The login therefore needs the right to run `LABEL WHOAMI`.

A scope names an owner, a label and optionally a trust level, or a context, or a signed token. A command without a scope is refused in the client before anything is sent, and by the server as well. A nested scope may change the label or the trust level and never the owner. Commands that would change the identity of a pooled connection, such as `AUTH`, `RESET`, `SELECT` and `LABEL AS`, and commands for administration are refused; the operator has a client of its own with separate credentials.

Set the scope from the session your application has authenticated. A scope built from user input or model output protects nothing.

## What every client does the same way

[One contract](../sdk/contract/contract.json) holds the tables of refused commands, repeatable reads and error codes, and [one set of cases](../sdk/contract/cases.json) runs through all four clients against a real server. It covers scopes on shared pools under concurrency, contexts and tokens, JSON documents, vector sets, text and hybrid search, pipelines, transactions, subscriptions, lost connections, restarts and every refusal.

| Subject | Behaviour |
| --- | --- |
| Repeats | a read is repeated once after a lost connection; a write is never repeated, and the error says when its outcome is unknown |
| Pipelines and transactions | belong to one scope; a changed watched key gives `transaction_aborted` |
| Subscriptions | need a login with a fixed owner, or in Python a scope that names only an owner, because the server binds them to the connection |
| Search words | `text`, `nearest` and `hybrid` treat them as plain words; `filter` is query syntax and belongs to your code |
| Embeddings | come from your application; there is no embedding model in Eski or in the clients |

| Error code | Meaning |
| --- | --- |
| `scope_missing` | no scope is bound, or the server asked for one |
| `scope_conflict` | two scopes that belong to different subjects meet |
| `scope_invalid` | a scope value is malformed; nothing was sent |
| `scope_rejected` | the server refused the label, owner, context or token |
| `command_refused` | the client does not send this command through a scoped connection; nothing was sent |
| `permission_denied` | the login has no right to the command or key |
| `authentication_failed` | the server refused the credentials |
| `identity_mismatch` | the login is not the one the client was told to expect |
| `access_control_unavailable` | the server runs without labels or without owners |
| `operator_required` | the command needs the operator |
| `name_in_use` | the name exists at another label or as shared data |
| `quota_exceeded` | an owner or label quota is used up |
| `out_of_memory` | the server memory limit is reached |
| `transaction_aborted` | the transaction was discarded or a watched key changed |
| `connection_lost` | the connection failed; outcome_unknown says whether a write may have run |
| `timeout` | no reply in time; outcome_unknown says whether a write may have run |
| `unsupported` | this client does not offer the operation |
| `server_error` | any other error reply |

An error without a name in this table stays the error of the underlying client.

## Not offered

Client-side caching, `MONITOR`, sharded subscriptions, and cluster and Sentinel clients are not offered. A cache is keyed by command and would hand the answer of one user to another. go-redis does not interrupt a command that already waits for its reply when its context is cancelled; use a deadline there. The [Python guide](../sdk/python/README.md) names the tested versions of RedisVL and LangChain.

## Try it

[examples/memory](../examples/memory/README.md) is one story in ten scenes, with the replies of a real server recorded next to it: two users with private memories, an approved policy both can read, a text that tries to pass for policy, hybrid search, a context that ends, and a user who is forgotten. All four clients and the [MCP server](mcp.md) replay it in their tests.

## Run the tests

Build the server first, then start any test command through the harness. It starts private servers on 127.0.0.1, prepares the logins and removes everything at the end.

```sh
python3 -I sdk/contract/harness.py --directory sdk/python -- python -m pytest -q
python3 -I sdk/contract/harness.py --directory sdk/typescript -- npm test
python3 -I sdk/contract/harness.py --directory sdk/go -- go test -race .
python3 -I sdk/contract/harness.py --directory sdk/rust -- cargo test -- --test-threads=1
```

`python3 -I sdk/contract/generate.py --check` confirms that the tables inside the clients match the contract.
