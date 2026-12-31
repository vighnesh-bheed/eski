import copy
from pathlib import Path
import sys
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from authorize_release import problems

REVISION = "a" * 40
GOOD = {
    "ref": "refs/heads/main", "head": REVISION, "revision": REVISION, "confirm": "publish v1.2.3", "version": "1.2.3",
    "repository": "owner/project", "published": False,
    "environment": {"protection_rules": [{"type": "required_reviewers", "reviewers": [{"type": "User"}]}]},
    "run": {"path": ".github/workflows/candidate.yml", "conclusion": "success", "head_sha": REVISION, "head_branch": "main",
            "repository": {"full_name": "owner/project"}, "head_repository": {"full_name": "owner/project"}},
}


class AuthorizationTests(unittest.TestCase):
    def refused(self, message, **changes):
        facts = copy.deepcopy(GOOD)
        for name, value in changes.items():
            if isinstance(value, dict) and value:
                facts[name].update(value)
            else:
                facts[name] = value
        self.assertTrue(any(message in line for line in problems(facts)), problems(facts))

    def test_a_reviewed_candidate_from_main_is_authorized(self):
        self.assertEqual(problems(GOOD), [])

    def test_development_builds_are_refused(self):
        self.refused("main only", ref="refs/heads/dev")
        self.refused("another commit or branch", run={"head_branch": "dev"})
        self.refused("another commit or branch", run={"head_sha": "b" * 40})
        self.refused("not the commit", revision="b" * 40)

    def test_unapproved_candidates_are_refused(self):
        self.refused("did not succeed", run={"conclusion": "failure"})
        self.refused("not a release candidate", run={"path": ".github/workflows/checks.yml"})
        self.refused("from a fork", run={"head_repository": {"full_name": "other/project"}})
        self.refused("not a release candidate", run={})

    def test_missing_approval_is_refused(self):
        self.refused("Confirm with", confirm="yes")
        self.refused("no required reviewer", environment={})
        self.refused("no required reviewer", environment={"protection_rules": [{"type": "wait_timer"}]})
        self.refused("exists already", published=True)


if __name__ == "__main__":
    unittest.main()
