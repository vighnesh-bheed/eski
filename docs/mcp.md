# MCP server

[integrations/mcp](../integrations/mcp/README.md) is a separate program that gives an agent private memory, private JSON documents and approved shared knowledge through the Model Context Protocol. It speaks over standard input and output, uses the [Python client](clients.md) and needs no paid service. The engine does not contain it and does not need it.

The package is not in a public registry yet. Install it from a checkout with `pip install ./sdk/python ./integrations/mcp`. Its [guide](../integrations/mcp/README.md) has the logins, the settings and a configuration for an agent host.

## Who decides what

| Decision | Made by | Where |
| --- | --- | --- |
| which user the agent works for | the operator or the application | the environment of the process, and the login on the server |
| label and trust level | the operator or the application | the environment of the process |
| what is approved knowledge | a curator | `eski-mcp-operator publish`, with separate credentials |
| forgetting a user | the operator | `eski-mcp-operator forget`, with separate credentials |
| what to remember, search or delete for this user | the model | the tools |

No tool has an argument for an owner, a label, a trust level, a context or a token, and unknown arguments are refused. The process does not start when its identity is missing or contradictory, or when the login belongs to somebody else. It also does not start with a context or token above the lowest trust level, because everything the agent stores would then count as approved.

## What it does not protect against

- A text the agent reads may still try to instruct it. Hits carry their trust level, and `ESKI_MCP_VETTED_ONLY=yes` leaves out everything that was not approved, but a model can misread approved text as well.
- Whoever controls the environment of the process controls its identity. With a login tied to one owner that is still only one user; with `ESKI_MCP_LOGIN=shared` it is every owner the login may use.
- The agent host and the model see everything the tools return.
- Forgetting a user reaches the live database, its snapshot and its log. Backups, change log copies outside the server and the conversation history of the agent host are yours to delete.
- One process serves one user over standard input and output. There is no network listener and no sign-in for remote users.

The tests cover several users at once, arguments that try to choose another owner, texts that pose as policy, an expired context, a reused connection and a restarted server.
