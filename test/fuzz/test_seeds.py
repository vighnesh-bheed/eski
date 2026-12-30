import sys
from pathlib import Path
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import seeds

TARGETS = {"resp", "query", "json", "jsonpath", "vfilter", "snapshot", "changelog", "ship"}


class SeedTests(unittest.TestCase):
    def test_every_target_has_seeds_and_a_dictionary(self):
        self.assertEqual(set(seeds.SEEDS), TARGETS)
        self.assertEqual(set(seeds.DICTIONARIES), TARGETS)
        for target in TARGETS:
            self.assertTrue(seeds.SEEDS[target])
            self.assertTrue(all(isinstance(s, bytes) for s in seeds.SEEDS[target]))

    def test_no_query_seed_or_token_holds_a_semicolon(self):
        for item in seeds.SEEDS["query"] + seeds.DICTIONARIES["query"]:
            self.assertNotIn(b";", item)

    def test_the_harness_refuses_a_semicolon_before_parsing(self):
        text = (Path(__file__).resolve().parent / "harness/query.odin").read_text()
        guard = text.index("if !query_allowed(text) {")
        self.assertLess(guard, text.index("fq.parse(query"))
        self.assertIn("if c == ';' {", text)


if __name__ == "__main__":
    unittest.main()
