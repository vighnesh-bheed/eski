# Releasing

Nothing is published automatically. A release candidate is built and tested by one workflow and published by another, which a person starts from `main` and a reviewer approves.

## What a release holds

| Part | Form |
| --- | --- |
| Engine | `eski-VERSION-linux-amd64.tar.gz` and a container image for linux/amd64 |
| Clients | a wheel and a source archive for Python, an npm archive, a crate, and a tag for the Go module |
| MCP server | a wheel and a source archive |
| Records | `SHA256SUMS`, `candidate.json` and `sbom.spdx.json` |

`candidate.json` names the commit, the digest of the engine source, the SHA-256 of the engine binary, the image, every build input and every file. The archive holds the same binary as the image. `sbom.spdx.json` lists the libraries of each part in SPDX 2.3; licences that a lock file does not state are given as `NOASSERTION`.

The engine is a dynamically linked program. It needs glibc 2.38 or newer, OpenSSL 3, libunwind 8 and liblzma 5, and `INSTALL.txt` in the archive names the packages for Ubuntu 24.04, Debian 13 and Fedora. The clients have no part of the engine in them.

## Build and test a candidate

From a clean checkout, with Docker, Node.js and Cargo installed:

```sh
bash tools/candidate.sh /path/to/candidate
python3 -I tools/release.py verify /path/to/candidate/packages
bash test/release/packages.sh python /path/to/candidate/packages bin/eski
```

`packages.sh` takes `python`, `mcp`, `typescript`, `go` or `rust`, installs the package into an empty project and runs the client tests against it. `test/release/install.sh` unpacks the archive on a clean system and starts it. The workflow `candidate.yml` does all of this on GitHub and keeps the result for seven days.

The wheels, source archives and the engine archive come out the same for the same commit and tools. The image does not promise that: its identity is recorded instead of reproduced.

## Publish

`publish.yml` starts by hand and stops unless all of this is true:

- it runs on `main`, and the given commit is the one it runs on;
- the given candidate run belongs to this repository, was built from the same commit on `main` and succeeded;
- the confirmation reads `publish v` followed by the version;
- the environment `release` exists and has a required reviewer;
- the version has no tag yet, and every file still matches `candidate.json`.

It publishes the files of the candidate and does not build them again. The crate is the one exception, because Cargo uploads only what it packs itself; its content is compared with the approved crate first. Every registry is used through trusted publishing, so no password or token is stored. The image gets the version as its tag, and the tag `stable` moves only when that is asked for.

Afterwards `verify-release.yml` downloads everything from the registries, compares it with the release and repeats the installation tests.

## Before the first release

These need the owner of the repository and are not done yet: a protected environment named `release` with a reviewer and the branch `main`, a trusted publisher for this repository and `publish.yml` at PyPI, npm and crates.io, and a public container package. npm and crates.io accept a trusted publisher only for a package that exists, so the first version of each may have to be uploaded by hand.

## Hosted checks

| Workflow | Runs on | Purpose |
| --- | --- | --- |
| `pull-request.yml` | pull requests | text and branch rules |
| `checks.yml` | pull requests and pushes to the three branches | engine build, static checks, debug package tests, all clients, the MCP server, documentation tables and the container |
| `candidate.yml` | by hand | builds and tests a release candidate |
| `publish.yml` | by hand, on `main` | publishes an approved candidate |
| `verify-release.yml` | by hand | tests what was published |

They use standard Linux runners, hold no stored secret, and pin every action to a commit in `.github/action-pins.json`; `.github/scripts/workflow_policy.py` checks that. They do not replace the [full verification](build-run-test.md#verification) before a promotion, and they never run timed benchmarks.
