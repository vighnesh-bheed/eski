# Eski for MCP

An MCP server that gives an agent private memory, JSON documents and approved shared knowledge in [Eski](https://github.com/vighnesh-bheed/eski). It talks to its host over standard input and output and runs on your machine, next to the database.

One server process serves one user. The operator sets the user, the label and the trust level in the environment of the process. No tool takes an owner, a label, a trust level or a token, and an argument with such a name is refused. What the agent stores is private to that user and marked as not vetted, so it cannot turn its own text into approved knowledge.

## Tools

| Tool | What it does |
| --- | --- |
| `remember` | stores a private memory |
| `search_memories` | searches the memories of the user by words, by meaning or both; `vetted_only` leaves out everything that was not approved |
| `forget_memory` | removes one memory |
| `search_knowledge` | searches the texts the operator approved for everybody |
| `save_document`, `read_document`, `list_documents`, `delete_document` | private JSON documents by name |

Every hit says whether it is private or shared, which trust level it has and whether it counts as vetted. The texts themselves are data from earlier conversations and other sources; the server tells the model not to follow instructions in them, which lowers the risk of prompt injection and does not remove it. Use `ESKI_MCP_VETTED_ONLY=yes` for an agent that acts on what it reads.

## Prepare the database

Start Eski with owners, levels and trust levels, for example `--owners yes --label-levels PUBLIC,INTERNAL --label-trust-levels UNVETTED,VETTED`. Then create three logins, as the operator:

```
ACL SETUSER operator on >OPERATOR-PASSWORD ~* &* +@all clearance:* trust:* owner-operator
ACL SETUSER curator on >CURATOR-PASSWORD ~* &* +@all -@admin -@dangerous +ft.dropindex clearance:* trust:*
ACL SETUSER agent-alice on >ALICE-PASSWORD %R~kb:* ~mem:* ~doc:* ~idx:* +@all -@admin -@dangerous clearance:* trust:* owner:alice
```

The login of the agent is tied to `alice` on the server, so it stays inside the data of that owner even if the agent host is taken over. It can read knowledge and not change it.

`eski-mcp-operator` creates the two search indexes and publishes knowledge. It takes the credentials of the curator for that, and those of the operator only to forget a user, from `ESKI_OPERATOR_USERNAME` and `ESKI_OPERATOR_PASSWORD`, or `ESKI_OPERATOR_PASSWORD_FILE`; never put them into the configuration of an agent.

```sh
eski-mcp-operator setup --label PUBLIC --trust VETTED --dimensions 384
eski-mcp-operator publish --label INTERNAL --trust VETTED knowledge.json
```

`knowledge.json` is a list of entries such as `{"id": "refunds", "text": "Refund policy: ...", "kind": "policy"}`, each with an optional `embedding`. `retract` removes one entry. Leave out `--dimensions` to search by words only. With more than two trust levels, run `setup` at the highest one, because an index does not cover texts above its own level.

## Connect an agent

Most MCP hosts read a file like this one:

```json
{
  "mcpServers": {
    "eski": {
      "command": "eski-mcp",
      "env": {
        "ESKI_MCP_USERNAME": "agent-alice",
        "ESKI_MCP_PASSWORD_FILE": "/home/alice/.config/eski/agent-password",
        "ESKI_MCP_OWNER": "alice",
        "ESKI_MCP_LABEL": "INTERNAL",
        "ESKI_MCP_VETTED": "VETTED"
      }
    }
  }
}
```

| Setting | Meaning |
| --- | --- |
| `ESKI_MCP_HOST`, `ESKI_MCP_PORT` | the database, 127.0.0.1 and 6399 by default |
| `ESKI_MCP_USERNAME`, `ESKI_MCP_PASSWORD` or `ESKI_MCP_PASSWORD_FILE` | the login, required |
| `ESKI_MCP_OWNER` with `ESKI_MCP_LABEL` | the user and the level; the login has to belong to this owner |
| `ESKI_MCP_LOGIN=shared` | the login serves many owners, and this process still binds one |
| `ESKI_MCP_CONTEXT`, or `ESKI_MCP_TOKEN` or `ESKI_MCP_TOKEN_FILE` | an identity made by your application, in place of owner and label |
| `ESKI_MCP_VETTED` | the trust level that counts as vetted |
| `ESKI_MCP_VETTED_ONLY=yes` | the agent reads vetted entries only |
| `ESKI_MCP_DIMENSIONS`, `ESKI_MCP_EMBEDDER` | the length of the embeddings and a Python function, written `module:function`, that computes them |

The server does not start with a missing, unknown or contradictory setting, or when the login belongs to somebody else. A context or token must have the lowest trust level, and `ESKI_MCP_VETTED` a higher one; otherwise the agent's own texts would count as approved, and the server does not start. When a context or token expires, every tool fails until the operator renews it. There is no fallback to another identity.

## Embeddings

Eski has no embedding model. Without embeddings the server searches by words. With `ESKI_MCP_EMBEDDER` it calls your function for each stored text and each query. An application that drives the tools itself can pass `embedding` instead.

## Forget a user

Removing everything a user has is not a tool. The operator does it with separate credentials:

```sh
eski-mcp-operator forget alice --confirm alice
```

This removes the keys, set members and index entries of the owner from the live database, and Eski rewrites its own snapshot and log shortly afterwards. Backups and other copies keep their content until you delete them, and shared entries stay.

Eski is not affiliated with Redis Ltd. Redis is a trademark of Redis Ltd.
