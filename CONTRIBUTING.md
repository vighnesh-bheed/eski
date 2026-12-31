# Contributing

Thank you for looking at Eski. Bug reports with a short way to reproduce them are the most useful contribution. For a larger change, open an issue first so that nobody works in vain.

## Where the code may come from

This rule protects the licence and has no exceptions. Do not read or copy the source code of Redis or its modules, not even for a small detail. Behaviour comes from public documentation and from sending commands to a running server and comparing the replies. Code adapted from Valkey or another permissively licensed project is listed with its origin in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) in the same change.

## Build and test

```sh
./build.sh check
./build.sh
bash test/run_packages.sh --group debug
python3 -I test/readme_tables.py --check
```

[Build, run and test](docs/build-run-test.md) lists the tools you need and the longer checks: conformance, smoke, sanitizers, proofs and the tests for labels and owners. Say in the pull request which of them you ran. The [client page](docs/clients.md#run-the-tests) has the commands for the clients.

## What a change has to keep

- Replies stay the same, byte for byte, unless changing them is the point of the change.
- With owners or labels, nothing a reader receives may depend on data that reader cannot see. New shared state needs a test with two servers that differ only in hidden data.
- With owners and labels off, nothing changes.
- Every new write is logged, saved, expired and replayed like the others.
- A bug fix comes with a test that failed before it.
- The page in `docs` changes together with the behaviour.

Source files carry no comments. Put the reasons into the pull request.

## Pull requests

- Branch from `dev` and name the branch `feature/`, `task/`, `chore/` or `bugfix/` followed by a short name in lower case with hyphens. Pull requests go to `dev`.
- Keep it small enough to read: about 1,500 lines, one subject, and a tree that builds.
- Write the description in plain sentences without headings or lists, at most 500 words. Start with "Closes #N by ..." when the change completes its issue, or with "Part of #N: ..." when more has to follow, and say why the change is needed and how you checked it.
- An issue starts with "We need ... so we can ...".

A hosted check reads the text and the branch name and runs the quick tests. By contributing you agree that your work is licensed under [Apache-2.0](LICENSE).
