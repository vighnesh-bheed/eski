import json
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
CANDIDATE = ".github/workflows/candidate.yml"


def problems(facts):
    found = []

    def need(condition, message):
        if not condition:
            found.append(message)

    run, environment, revision = facts["run"], facts["environment"], facts["revision"]
    reviewers = [rule for rule in environment.get("protection_rules", ()) if rule.get("type") == "required_reviewers" and rule.get("reviewers")]
    need(facts["ref"] == "refs/heads/main", "Publish from main only.")
    need(re.fullmatch(r"[0-9a-f]{40}", revision) and revision == facts["head"], "The revision is not the commit this workflow runs on.")
    need(facts["confirm"] == f"publish v{facts['version']}", f"Confirm with the words: publish v{facts['version']}")
    need(run.get("path", "").split("@")[0] == CANDIDATE, "The run is not a release candidate run.")
    need(run.get("conclusion") == "success", "The release candidate run did not succeed.")
    need(run.get("head_sha") == revision and run.get("head_branch") == "main", "The candidate was built from another commit or branch.")
    need((run.get("repository") or {}).get("full_name") == facts["repository"], "The candidate belongs to another repository.")
    need((run.get("head_repository") or {}).get("full_name") == facts["repository"], "The candidate was built from a fork.")
    need(reviewers, "The release environment has no required reviewer.")
    need(not facts["published"], f"The tag v{facts['version']} exists already.")
    return found


def ask(path):
    done = subprocess.run(["gh", "api", path], capture_output=True, text=True)
    if done.returncode == 0:
        return json.loads(done.stdout)
    if "HTTP 404" in done.stderr:
        return {}
    raise SystemExit(done.stderr.strip())


def main():
    given, repository = os.environ, os.environ["GITHUB_REPOSITORY"]
    if not re.fullmatch(r"[0-9]{1,20}", given["CANDIDATE_RUN"]):
        raise SystemExit("The candidate run is a number.")
    version = re.search(r'^VERSION :: "([^"]+)"', (ROOT / "src/main.odin").read_text(), re.M)[1]
    found = problems({
        "ref": given["GITHUB_REF"], "head": given["GITHUB_SHA"], "revision": given["REVISION"], "confirm": given["CONFIRM"],
        "repository": repository, "version": version, "run": ask(f"repos/{repository}/actions/runs/{given['CANDIDATE_RUN']}"),
        "environment": ask(f"repos/{repository}/environments/release"),
        "published": bool(ask(f"repos/{repository}/git/ref/tags/v{version}"))})
    print("\n".join(found) or f"Publication of v{version} is authorized.")
    return int(bool(found))


if __name__ == "__main__":
    sys.exit(main())
