# Security

## Report a problem

Please report a vulnerability in private through the Security tab of this repository, under "Report a vulnerability". Do not open a public issue for it. Describe what an attacker can do, the version or commit, and the steps or input that show it.

You will get an answer when the report has been read. This is a small project without a guaranteed response time. A fix is published together with a description of the problem, and you are named if you want to be.

## Supported versions

Eski is at 0.1.0. Fixes go into the newest version only.

## What counts

These are vulnerabilities:

- one owner or label learns something about data it may not see, through a reply, a count, an order, a statistic, an error or a log line;
- a login does something its ACL, clearance or owner does not allow;
- input from the network, a restored value, a snapshot or a log crashes the server or damages memory;
- a client library or the MCP server sends a request for another user than the one that was set, or falls back to a login with more rights;
- data of a forgotten owner is still served by the live database;
- an administrative command, or a file the operator loads, damages memory, runs native code or gives a login more rights than intended.

These are documented limits and no vulnerabilities by themselves. A way to turn one of them into something from the list above is one:

- differences in timing, and the effects of sharing the memory and disk of one machine, as listed under [what stays observable](docs/owners.md#what-stays-observable);
- a server that was started without logins and made reachable from a network;
- what an administrative login is meant to do: the operator can read all data, forget users, change logins and settings, and stop the server;
- backups and copies that were made before an owner was forgotten;
- a language model that follows an instruction in a text it was allowed to read.

## Run it safely

Set up logins before the server listens on anything but 127.0.0.1, use TLS on a network, and give applications and agents logins without administrative rights. [ACL](docs/acl.md), [owners](docs/owners.md) and the [compose setup](docs/build-run-test.md#container) show how.
