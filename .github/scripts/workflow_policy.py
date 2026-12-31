import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[2]
PINS = json.loads((ROOT / ".github/action-pins.json").read_text())
PUBLISHING = "publish.yml"
RUNNER = "ubuntu-24.04"
USES = re.compile(r"^\s*(?:- )?uses:\s*(\S+)\s*$")
RUN = re.compile(r"^(\s*)(?:- )?run:\s*(.*)$")
TRIGGERS = re.compile(r"\b(?:pull_request_target|workflow_run)\b")


def shell_lines(lines):
    depth = None
    for number, line in enumerate(lines, 1):
        indent = len(line) - len(line.lstrip())
        if depth is not None and line.strip() and indent <= depth:
            depth = None
        if depth is not None:
            yield number, line
        found = RUN.match(line)
        if found:
            depth = len(found[1])
            yield number, found[2]


def errors(name, text, pins=PINS):
    lines = text.splitlines()
    found = []

    def report(number, message):
        found.append(f"{name}:{number}: {message}")

    for number, line in enumerate(lines, 1):
        if line.lstrip().startswith("#") or re.search(r"\s#\s", line):
            report(number, "remove the comment")
        if TRIGGERS.search(line):
            report(number, "this trigger runs with the rights of the repository on untrusted changes")
        if name != PUBLISHING and re.search(r":\s*write\b|write-all", line):
            report(number, "only the publishing workflow may ask for write access")
        if re.search(r"\bsecrets\b", line):
            report(number, "no workflow needs a stored secret")
        used = USES.match(line)
        if used and not used[1].startswith("./"):
            action, _, commit = used[1].partition("@")
            if pins.get(action, {}).get("commit") != commit:
                report(number, f"{action} is not pinned to the commit in action-pins.json")
        if re.match(r"^\s*runs-on:", line) and line.split(":", 1)[1].strip() != RUNNER:
            report(number, f"jobs run on {RUNNER}")
    for number, line in shell_lines(lines):
        if "${{" in line:
            report(number, "pass values to a shell step through env")
    if name != "action.yml":
        if "\npermissions:" not in text:
            report(1, "state the permissions of the workflow")
        jobs = sum(bool(re.match(r"^\s*runs-on:", line)) for line in lines)
        limits = sum(bool(re.match(r"^    timeout-minutes:", line)) for line in lines)
        if jobs != limits:
            report(1, "every job needs a time limit")
        checkouts = sum("uses: actions/checkout@" in line for line in lines)
        if checkouts != sum(line.strip() == "persist-credentials: false" for line in lines):
            report(1, "every checkout drops its credentials")
    return found


def main():
    paths = sorted([*(ROOT / ".github/workflows").glob("*.yml"), *(ROOT / ".github/actions").glob("*/action.yml")])
    found = [message for path in paths for message in errors(path.name, path.read_text())]
    print("\n".join(found) or f"{len(paths)} workflow files follow the policy.")
    return int(bool(found))


if __name__ == "__main__":
    sys.exit(main())
