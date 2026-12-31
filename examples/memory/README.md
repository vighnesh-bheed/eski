# Private memory next to shared knowledge

A small, repeatable story about a support assistant with two users. It uses made-up data and fixed vectors, needs no model and no network, and always gives the same replies.

1. Alice stores a private refund ticket.
2. The curator publishes a vetted refund policy for everybody.
3. Alice finds both with one search.
4. A search limited to vetted entries returns only the policy.
5. Bob stores 1,000 private documents that match the same search better.
6. Alice sees the same counts, the same order and the same scores as before.
7. Six users work at the same time through one connection pool, and nobody sees anything of the others.
8. A request without a scope, or with a second conflicting one, is refused.
9. The operator forgets Alice.
10. After a restart the data of Alice is gone, while the data of Bob and the policy remain.

## Run it

With an Eski binary in `bin/eski` and the Python client's one dependency installed:

```sh
pip install "redis>=8.1,<9"
python3 examples/memory/run.py
```

It starts a private server on a loopback port, runs the story and compares every reply with [verified.json](verified.json). It fails when anything differs.

The other clients run the same steps against the same replies. Give their contract tests after `--`, from the folder of the client:

```sh
python3 ../../examples/memory/run.py -- node --test test/contract.test.ts
python3 ../../examples/memory/run.py -- go test -run TestContract .
python3 ../../examples/memory/run.py -- cargo test --test contract
```

[The MCP server](../../integrations/mcp/README.md) tells the story through the tools of an agent in its own tests.

## The recorded replies

`verified.json` holds the title, the text, the calls and the replies of every scene, for pages that want to show them. `identical` lists the pairs of replies that have to be equal to the last digit: those of Alice before and after Bob's documents arrive, and those of Bob before and after the restart. `run.py --write` records the file anew after a change to the story.

## What the story does not promise

- Forgetting removes the owner's data from the live server at once, and Eski rewrites its own snapshot and log shortly afterwards. Backups, copied files and data your application kept elsewhere are yours to delete.
- What a user published for everybody would stay, because it is shared data.
- Memory, processor time and disk belong to the server as a whole. A very busy user can slow down others; quotas limit storage only.
- An operator login can read everything.

[Owners](../../docs/owners.md) and [Labels](../../docs/labels.md) describe the rules and their limits in full.
