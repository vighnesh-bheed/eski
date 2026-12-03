import random
from pathlib import Path
import sys
import unittest

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import compare
import corpus as c
import generated


class GeneratorGuard(unittest.TestCase):
    def test_the_alphabet_has_no_semicolon(self):
        self.assertNotIn(";", c.QUERY_ALPHABET)
        for fragment in c.WORDS + c.TAGS + c.CATS + c.GROUPS + c.VECTOR_FIELDS + c.TEXT_FIELDS:
            self.assertTrue(set(fragment) <= c.QUERY_ALPHABET, fragment)

    def test_every_generated_query_stays_inside_the_alphabet(self):
        seen = 0
        for seed in range(1, 41):
            docs = c.corpus(seed, 60)
            for storage, index in (("hash", "gh"), ("json", "gj")):
                for case in c.cases(seed, docs, storage, index, 150):
                    argv = generated.as_bytes(case["argv"])
                    query = argv[2].decode()
                    self.assertTrue(set(query) <= c.QUERY_ALPHABET, query)
                    self.assertNotIn(";", query)
                    self.assertIsNone(c.BLOCKED.search(query))
                    generated.check_sent(argv)
                    seen += 1
        self.assertGreater(seen, 10000)

    def test_query_vectors_never_hold_the_blocked_byte_pattern(self):
        for seed in range(2000):
            rng = random.Random(seed)
            vector = c.pick_query_vector(rng, [])
            self.assertIsNone(c.BLOCKED_BYTES.search(c.vector_blob(vector)))

    def test_the_grammar_alone_never_emits_a_semicolon(self):
        for seed in range(200):
            rng = random.Random(seed)
            grammar = c.Grammar(rng, c.corpus(seed, 20), c.TEXT_FIELDS + ("extra",))
            for text_only in (False, True):
                query = c.render(grammar.query(text_only))
                self.assertEqual(c.guard_query(query), query)
                self.assertNotIn(";", query)

    def test_the_guards_refuse_a_semicolon(self):
        with self.assertRaises(ValueError):
            c.guard_query("lamp;rock")
        with self.assertRaises(ValueError):
            c.guard_query("lamp#")
        with self.assertRaises(ValueError):
            generated.check_sent([b"FT.SEARCH", b"gh", b"lamp;rock", b"DIALECT", b"2"])


class Evaluator(unittest.TestCase):
    def test_phrases_use_document_wide_positions(self):
        doc = {"title": ["reef", "coin"], "body": ["salt", "coin"]}
        self.assertTrue(c.match(("phrase", "body", ["coin", "salt"]), doc))
        self.assertFalse(c.match(("phrase", "title", ["coin", "salt"]), doc))
        self.assertFalse(c.match(("phrase", "body", ["salt", "reef"]), doc))

    def test_numeric_bounds_and_negation(self):
        doc = {"n": 5}
        self.assertTrue(c.match(("num", "n", 5, False, None, False), doc))
        self.assertFalse(c.match(("num", "n", 5, True, None, False), doc))
        self.assertFalse(c.match(("num", "n", None, False, 5, True), doc))
        self.assertFalse(c.match(("num", "m", None, False, None, False), doc))
        self.assertTrue(c.match(("not", ("num", "m", None, False, None, False)), doc))

    def test_geo_near_the_radius_is_left_open(self):
        lon, lat = 2.3, 48.8
        doc = {"loc": (lon, lat)}
        self.assertTrue(c.match(("geo", "loc", lon, lat, 1, "km"), doc))
        north = lat + 1000 / c.EARTH * 180 / 3.141592653589793
        self.assertIsNone(c.match(("geo", "loc", lon, north, 1, "km"), doc))

    def test_rendering_orders_members_the_reference_parser_accepts(self):
        node = ("or", [("term", None, "milk"), ("term", None, "wren"), ("tag", "grp", ["south"])])
        self.assertEqual(c.render(node), "(@grp:{south} | milk | wren)")
        node = ("and", [("term", "body", "bird"), ("prefix", None, "sn")])
        self.assertEqual(c.render(node), "(sn* @body:bird)")
        self.assertEqual(c.render(("not", ("term", "title", "lamp"))), "(-(@title:lamp))")

    def test_bm25std_follows_the_documented_formula(self):
        docs = [{"title": ["lamp"], "body": ["rock", "lamp"]}, {"body": ["rock", "rock", "fish"]}]
        stats = c.Stats(docs)
        self.assertEqual(stats.avgdl, 3.0)
        idf = c.math.log(1 + (2 - 1 + 0.5) / (1 + 0.5))
        want = idf * 2 * (c.K1 + 1) / (2 + c.K1 * (1 - c.B + c.B * 3 / 3.0))
        self.assertEqual(stats.term("lamp", 0), want)
        self.assertEqual(stats.score(("or", [("term", None, "lamp"), ("term", None, "fish")]), 0), want)


class Listed(unittest.TestCase):
    def test_every_listed_difference_has_a_rule(self):
        listed = generated.load_listed(HERE / "generated-expected.json")
        self.assertTrue(listed)
        self.assertTrue(set(listed) <= set(generated.RULES))

    def test_hnsw_rule_keeps_what_must_match(self):
        argv = [b"FT.SEARCH", b"gh", b"*=>[KNN 2 @vh_l2 $v EF_RUNTIME 200 AS dist]"]
        row = lambda key, d: b"$%d\r\n%s\r\n*2\r\n$4\r\ndist\r\n$%d\r\n%s\r\n" % (len(key), key, len(d), d)
        a = compare.parse_reply(b"*5\r\n:2\r\n" + row(b"doc:1", b"0.5") + row(b"doc:2", b"0.7"))
        b = compare.parse_reply(b"*5\r\n:2\r\n" + row(b"doc:1", b"0.5") + row(b"doc:3", b"0.6"))
        changed = compare.parse_reply(b"*5\r\n:2\r\n" + row(b"doc:1", b"0.51") + row(b"doc:3", b"0.6"))
        short = compare.parse_reply(b"*3\r\n:1\r\n" + row(b"doc:1", b"0.5"))
        unsorted = compare.parse_reply(b"*5\r\n:2\r\n" + row(b"doc:3", b"0.6") + row(b"doc:1", b"0.5"))
        rule = generated.RULES["hnsw-approximate"]
        self.assertTrue(rule(argv, a, b, None))
        self.assertFalse(rule(argv, a, changed, None))
        self.assertFalse(rule(argv, a, short, None))
        self.assertFalse(rule(argv, a, unsorted, None))
        self.assertFalse(rule([b"FT.SEARCH", b"gh", b"*=>[KNN 2 @vf_l2 $v AS dist]"], a, b, None))

    def test_equal_score_rule_needs_equal_scores(self):
        argv = [b"FT.SEARCH", b"gh", b"lamp", b"NOCONTENT", b"LIMIT", b"0", b"1000", b"DIALECT", b"2"]
        keys = lambda *names: compare.parse_reply(b"*%d\r\n:%d\r\n" % (len(names) + 1, len(names)) + b"".join(
            b"$%d\r\n%s\r\n" % (len(n), n) for n in names))
        scored = lambda *pairs: compare.parse_reply(b"*%d\r\n:%d\r\n" % (2 * len(pairs) + 1, len(pairs)) + b"".join(
            b"$%d\r\n%s\r\n$%d\r\n%s\r\n" % (len(k), k, len(v), v) for k, v in pairs))
        rule = generated.RULES["equal-score-order"]
        mine, theirs = keys(b"doc:1", b"doc:2"), keys(b"doc:2", b"doc:1")
        tied = lambda argv: (scored((b"doc:1", b"1.5"), (b"doc:2", b"1.5")), scored((b"doc:2", b"1.5"), (b"doc:1", b"1.5")))
        apart = lambda argv: (scored((b"doc:1", b"1.6"), (b"doc:2", b"1.5")), scored((b"doc:2", b"1.6"), (b"doc:1", b"1.5")))
        self.assertTrue(rule(argv, mine, theirs, tied))
        self.assertFalse(rule(argv, mine, theirs, apart))
        self.assertFalse(rule(argv, mine, keys(b"doc:2", b"doc:3"), tied))
        self.assertFalse(rule(argv + [b"SORTBY", b"n"], mine, theirs, tied))


if __name__ == "__main__":
    unittest.main()
