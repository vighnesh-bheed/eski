from pathlib import Path
import sys
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from workflow_policy import errors

PINS = {"actions/checkout": {"commit": "a" * 40}}
GOOD = f"""name: Example
on:
  pull_request:
permissions:
  contents: read
jobs:
  one:
    runs-on: ubuntu-24.04
    timeout-minutes: 5
    steps:
      - uses: actions/checkout@{'a' * 40}
        with:
          persist-credentials: false
      - env:
          TITLE: ${{{{ github.event.pull_request.title }}}}
        run: |
          echo "$TITLE"
"""


class WorkflowPolicyTests(unittest.TestCase):
    def check(self, before, after, message, name="checks.yml"):
        self.assertIn(before, GOOD)
        found = errors(name, GOOD.replace(before, after), PINS)
        self.assertTrue(any(message in line for line in found), found)

    def test_a_good_workflow_passes(self):
        self.assertEqual(errors("checks.yml", GOOD, PINS), [])

    def test_unpinned_actions(self):
        self.check("a" * 40, "v7", "not pinned")
        self.check("a" * 40, "b" * 40, "not pinned")
        self.check("actions/checkout", "someone/checkout", "not pinned")

    def test_untrusted_values_in_a_shell(self):
        self.check('echo "$TITLE"', 'echo "${{ github.event.pull_request.title }}"', "through env")
        self.check('run: |\n          echo "$TITLE"', 'run: echo ${{ github.head_ref }}', "through env")

    def test_dangerous_triggers_rights_and_secrets(self):
        self.check("pull_request:", "pull_request_target:", "untrusted changes")
        self.check("contents: read", "contents: write", "write access")
        self.check('echo "$TITLE"', 'echo "$TITLE" secrets', "stored secret")
        self.assertEqual(errors("publish.yml", GOOD.replace("contents: read", "contents: write"), PINS), [])

    def test_missing_limits(self):
        self.check("    timeout-minutes: 5\n", "", "time limit")
        self.check("permissions:\n  contents: read\n", "", "state the permissions")
        self.check("persist-credentials: false", "persist-credentials: true", "drops its credentials")
        self.check("ubuntu-24.04", "self-hosted", "jobs run on")


if __name__ == "__main__":
    unittest.main()
