import contextlib
import io
from pathlib import Path
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import compare


def node(raw):
    connection = object.__new__(compare.wire.Conn)
    connection.buf = bytearray(raw)
    connection.pos = 0
    result = connection.node()
    if connection.pos != len(raw):
        raise ValueError("test reply has trailing bytes")
    return result


def normalized(argv, raw):
    return compare.normalize(argv, node(raw))[0]


class Normalizations(unittest.TestCase):
    def test_index_order_only(self):
        argv = [b"FT._LIST"]
        left = b"*2\r\n$1\r\nb\r\n$1\r\na\r\n"
        right = b"*2\r\n$1\r\na\r\n$1\r\nb\r\n"
        self.assertEqual(normalized(argv, left), normalized(argv, right))
        self.assertNotEqual(normalized(argv, left), normalized(argv, right.replace(b"$1\r\nb", b"+b")))

    def test_search_preserves_hit_order_and_field_values(self):
        argv = [b"FT.SEARCH", b"idx", b"*", b"RETURN", b"2", b"n", b"t"]
        left = b"*3\r\n:1\r\n$3\r\nkey\r\n*4\r\n+n\r\n:1\r\n+t\r\n$1\r\na\r\n"
        right = b"*3\r\n:1\r\n$3\r\nkey\r\n*4\r\n+t\r\n$1\r\na\r\n+n\r\n:1\r\n"
        self.assertEqual(normalized(argv, left), normalized(argv, right))
        for changed in (right.replace(b":1", b":2"), right.replace(b"key", b"new"), right.replace(b"$1\r\na", b"+a")):
            self.assertNotEqual(normalized(argv, left), normalized(argv, changed))

    def test_json_path_order_preserves_exact_value_bytes(self):
        argv = [b"JSON.GET", b"key", b"$.a", b"$.b"]

        def bulk(value):
            return b"$%d\r\n%s\r\n" % (len(value), value)

        left = bulk(b'{"$.a":[1.0],"$.b":[{"x":"y"}]}')
        right = bulk(b'{"$.b":[{"x":"y"}],"$.a":[1.0]}')
        self.assertEqual(normalized(argv, left), normalized(argv, right))
        self.assertNotEqual(normalized(argv, left), normalized(argv, bulk(b'{"$.b":[{"x":"y"}],"$.a":[1]}')))

    def test_cursor_timing_and_numeric_state(self):
        argv = [b"FT.CURSOR", b"READ", b"i", b"42"]
        left = b"*2\r\n*1\r\n:0\r\n:42\r\n"
        self.assertEqual(normalized(argv, left), normalized(argv, left.replace(b":42", b":213")))
        self.assertNotEqual(normalized(argv, left), normalized(argv, left.replace(b":42", b":0")))
        hybrid = [b"FT.HYBRID"]
        left = b"%2\r\n+execution_time\r\n,0.2\r\n+total_results\r\n:1\r\n"
        self.assertEqual(normalized(hybrid, left), normalized(hybrid, left.replace(b",0.2", b",0.3")))
        self.assertNotEqual(normalized(hybrid, left), normalized(hybrid, left.replace(b":1", b":2")))

    def test_limits_are_enforced_before_sending(self):
        accepted = [b"FT.SEARCH", b"idx", b"*=>[KNN $k @v $q]", b"PARAMS", b"2", b"k", b"1000"]
        compare.guard(accepted)
        with self.assertRaisesRegex(ValueError, "exceeds 1,000"):
            compare.guard([*accepted[:-1], b"1001"])
        with self.assertRaisesRegex(ValueError, "exceeds 1,000"):
            compare.guard([b"FT.AGGREGATE", b"idx", b"*", b"LIMIT", b"0", b"1024"])
        with self.assertRaisesRegex(ValueError, "subcommand"):
            compare.guard([b"CONFIG", b"SET", b"dir", b"/"])
        with self.assertRaisesRegex(ValueError, "script"):
            compare.guard([b"EVAL", b"return 1", b"0"])

    def test_expected_differences_check_both_replies_and_staleness(self):
        a, b, c = b"+OK\r\n", b"-Not supported\r\n", b"-Another error\r\n"
        entry = ("unsupported", "The module is unavailable.", {"eski": compare.digest(b), "redis": compare.digest(a)})
        case_id = "test/resp2/one"
        for left, right, expected_status in ((b, a, "listed"), (c, a, "unexpected"),
                                              (b, c, "unexpected"), (b, b, "stale")):
            report = {"exact": 0, "cases": []}
            checked = compare.Comparison(report, {case_id: entry}, True)
            checked.result("test", case_id, [b"FT.SUGLEN"], node(left), node(right))
            self.assertEqual(report["cases"][0]["status"], expected_status)
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(checked.finish(), expected_status != "listed")
        report = {"exact": 0, "cases": []}
        checked = compare.Comparison(report, {case_id: entry}, True)
        self.assertTrue(checked.finish())
        self.assertEqual(report["missing_expected"], [case_id])

    def test_a_listed_reference_reply_may_differ_from_its_recording_only_in_distance_bits(self):
        argv = [b"FT.SEARCH", b"dz", b"*=>[KNN 10 @v $q AS d]", b"PARAMS", b"2", b"q", b"\x00" * 8,
                b"SORTBY", b"d", b"ASC", b"RETURN", b"1", b"d", b"DIALECT", b"2"]

        def hits(first, key=b"dz:k1"):
            return b"*5\r\n:2\r\n$5\r\n%s\r\n*2\r\n$1\r\nd\r\n$%d\r\n%s\r\n$5\r\ndz:k2\r\n*2\r\n$1\r\nd\r\n$4\r\n41.5\r\n" % (key, len(first), first)
        refused = b"-SEARCH_INDEX_NOT_FOUND Index not found: dz\r\n"
        recorded = hits(b"36.2594413757")
        entry = ("unsupported", "Eski refuses the index.",
                 {"eski": compare.digest(normalized(argv, refused)), "redis": compare.digest(normalized(argv, recorded))})
        other = ("unsupported", "Eski refuses the index.", {"eski": entry[2]["eski"], "redis": compare.digest(b"another reply")})
        case_id = "capture/resp2/9"
        for eski, live, observed, pinned, status in (
                (refused, recorded, compare.wire.esc(recorded), entry, "listed"),
                (refused, hits(b"36.2594451904"), compare.wire.esc(recorded), entry, "listed"),
                (refused, hits(b"36.2594451904"), None, entry, "unexpected"),
                (refused, hits(b"36.2594451904"), compare.wire.esc(recorded), other, "unexpected"),
                (refused, hits(b"36.3"), compare.wire.esc(recorded), entry, "unexpected"),
                (refused, hits(b"36.2594451904", b"dz:k3"), compare.wire.esc(recorded), entry, "unexpected"),
                (b"-SEARCH_INDEX_NOT_FOUND Index not found: dy\r\n", hits(b"36.2594451904"), compare.wire.esc(recorded), entry, "unexpected")):
            report = {"exact": 0, "cases": [], "observed_exact": 0, "observed_changed": 0}
            checked = compare.Comparison(report, {case_id: pinned}, True)
            checked.result("distance", case_id, argv, node(eski), node(live), observed)
            row = report["cases"][0]
            self.assertEqual(row["status"], status, (live, observed is None))
            relaxed = "recorded-reference-distance" in row.get("normalizations", [])
            self.assertEqual(relaxed, status == "listed" and live != recorded)

    def test_outputs_reject_existing_evidence(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory)
            receipt = path / "receipt"
            receipt.write_text("original")
            with self.assertRaisesRegex(ValueError, "empty"):
                compare.output_directory(path, "unused")
            self.assertEqual(receipt.read_text(), "original")


def bulk(value):
    return b"$%d\r\n%s\r\n" % (len(value), value)


def flat(*items):
    return b"*%d\r\n" % len(items) + b"".join(items)


class ReferenceRepeatability(unittest.TestCase):
    def same(self, argv, left, right):
        self.assertEqual(normalized(argv, left), normalized(argv, right))

    def differ(self, argv, left, right):
        self.assertNotEqual(normalized(argv, left), normalized(argv, right))

    def test_command_inventories_ignore_order_only(self):
        argv = [b"COMMAND", b"LIST", b"FILTERBY", b"PATTERN", b"FT.*"]
        left, right = flat(bulk(b"FT.A"), bulk(b"FT.B")), flat(bulk(b"FT.B"), bulk(b"FT.A"))
        self.same(argv, left, right)
        self.differ(argv, left, flat(bulk(b"FT.B"), bulk(b"FT.C")))
        self.same([b"ACL", b"CAT", b"search"], left, right)

    def test_subcommand_entries_ignore_order_only(self):
        def info(*subcommands):
            entry = flat(bulk(b"ft.cursor"), b":-2\r\n", flat(), b":0\r\n", b":0\r\n", b":0\r\n", flat(), flat(), flat(),
                         flat(*subcommands))
            return flat(entry)
        one, two = flat(bulk(b"ft.cursor|read")), flat(bulk(b"ft.cursor|del"))
        self.same([b"COMMAND", b"INFO", b"FT.CURSOR"], info(one, two), info(two, one))
        self.differ([b"COMMAND", b"INFO", b"FT.CURSOR"], info(one, two), info(one, one))

    def test_index_figures_keep_names_types_and_non_numbers(self):
        argv = [b"FT.INFO", b"idx"]
        left = flat(bulk(b"num_docs"), b":3\r\n", bulk(b"inverted_sz_mb"), bulk(b"0.25"), bulk(b"gc_stats"),
                    flat(bulk(b"bytes_collected"), b":10\r\n"))
        right = left.replace(b"$4\r\n0.25", b"$4\r\n0.75").replace(b":10\r\n", b":99\r\n")
        self.same(argv, left, right)
        self.differ(argv, left, left.replace(b":3\r\n", b":4\r\n"))
        self.differ(argv, left, left.replace(b"$4\r\n0.25", b"$3\r\nnan"))

    def test_info_server_masks_only_what_each_run_changes(self):
        argv = [b"INFO", b"server"]
        fields = [(b"redis_version", b"8.10.3"), (b"redis_mode", b"standalone"), (b"os", b"Linux 7.2.10 x86_64"),
                  (b"monotonic_clock", b"POSIX clock_gettime"), (b"process_id", b"1"), (b"run_id", b"4872ad"), (b"tcp_port", b"7841"),
                  (b"server_time_usec", b"1795026720038645"), (b"uptime_in_seconds", b"1"), (b"hz", b"10"), (b"lru_clock", b"16641823"),
                  (b"executable", b"/data/redis-server"), (b"listener0", b"name=tcp,bind=127.0.0.1,port=7841")]

        def info(kind=b"$", **changes):
            rename = changes.pop("rename", b"redis_mode")
            rows = [(name.replace(b"redis_mode", rename), changes.get(name.decode(), value)) for name, value in fields]
            payload = (b"txt:" if kind == b"=" else b"") + b"# Server\r\n" + b"".join(name + b":" + value + b"\r\n" for name, value in rows)
            return kind + b"%d\r\n" % len(payload) + payload + b"\r\n"
        for kind in (b"$", b"="):
            left = info(kind)
            self.same(argv, left, info(kind, process_id=b"1482940", run_id=b"f73f17", tcp_port=b"17841", os=b"Linux 6.12.48+deb13 x86_64",
                                       server_time_usec=b"1795026799999999", uptime_in_seconds=b"2496", lru_clock=b"1",
                                       executable=b"/srv/run/bin/eski", listener0=b"name=tcp,bind=127.0.0.1,port=17841"))
            self.same(argv, info(kind, monotonic_clock=b"X86 TSC @ 3686 ticks/us"), info(kind, monotonic_clock=b"X86 TSC @ 2900 ticks/us"))
            for change in (dict(redis_version=b"7.4.11"), dict(hz=b"100"), dict(monotonic_clock=b"X86 TSC @ 3686 ticks/us"),
                           dict(redis_mode=b"cluster"), dict(listener0=b"name=tcp,bind=*,port=7841"), dict(rename=b"server_mode")):
                self.differ(argv, left, info(kind, **change))
        normalized_reply, rule = compare.normalize(argv, compare.parse_reply(info()))
        self.assertEqual(rule, "info-server-run-fields")
        self.assertIn(b"process_id:0\r\nrun_id:masked\r\ntcp_port:0\r\n", normalized_reply)
        self.assertIn(b"redis_version:8.10.3\r\n", normalized_reply)
        self.assertEqual(compare.normalize([b"INFO", b"memory"], compare.parse_reply(info()))[1], None)

    def test_info_server_worker_fields_read_as_without_workers_only_at_the_requested_counts(self):
        argv = [b"INFO", b"server"]
        workers = {"keyspace": 2, "compute": 2}

        def info(keyspace=b"0", keyspace_active=b"0", compute=b"0", compute_active=b"0", submitted=b"0", hz=b"10", extra=b""):
            payload = (b"# Server\r\nredis_version:7.4.11\r\nhz:" + hz + b"\r\ncompute_threads_configured:" + compute +
                       b"\r\ncompute_threads_active:" + compute_active + b"\r\ncompute_jobs_submitted:" + submitted +
                       b"\r\nkeyspace_threads_configured:" + keyspace + b"\r\nkeyspace_threads_active:" + keyspace_active +
                       b"\r\nkeyspace_jobs_submitted:" + submitted + b"\r\nkeyspace_worker_nanoseconds:" + submitted + extra + b"\r\n")
            return compare.parse_reply(b"$%d\r\n%s\r\n" % (len(payload), payload))

        plain, rule = compare.normalize(argv, info())
        self.assertEqual(rule, "info-server-run-fields")
        for active in (b"0", b"1", b"2"):
            threaded, rule = compare.normalize(argv, info(b"2", active, b"2", b"2", b"917"), workers)
            self.assertEqual((threaded, rule), (plain, "info-server-worker-fields"))
        for change in (dict(keyspace=b"1"), dict(compute=b"0"), dict(keyspace_active=b"3"), dict(compute_active=b"x")):
            values = dict(keyspace=b"2", compute=b"2", compute_active=b"2", submitted=b"917") | change
            reply, rule = compare.normalize(argv, info(**values), workers)
            self.assertEqual(rule, "info-server-run-fields")
            self.assertNotEqual(reply, plain)
        self.assertNotEqual(compare.normalize(argv, info(b"2", b"2", b"2", b"2", hz=b"100"), workers)[0], plain)
        self.assertNotEqual(compare.normalize(argv, info(b"2", b"2", b"2", b"2", extra=b"\r\nio_threads_active:1"), workers)[0],
                            compare.normalize(argv, info(extra=b"\r\nio_threads_active:0"))[0])
        self.assertNotEqual(compare.normalize(argv, info(b"2", b"2", b"2", b"2"))[0], plain)
        self.assertEqual(compare.normalize(argv, info(b"2", b"2", b"2", b"2"), {"keyspace": 0, "compute": 0})[1], "info-server-run-fields")
        self.assertEqual(compare.thread_options(workers), ["--keyspace-threads", "2", "--compute-threads", "2"])
        self.assertEqual(compare.thread_options({"keyspace": 0, "compute": 0}), [])
        self.assertIn("info-server-worker-fields", compare.NORMALIZATIONS)

    def test_profile_masks_times_and_keeps_counters(self):
        argv = [b"FT.PROFILE", b"idx", b"SEARCH", b"QUERY", b"x"]
        left = flat(flat(b":1\r\n"), flat(bulk(b"Total profile time"), bulk(b"0.5"), bulk(b"Results processed"), b":1\r\n"))
        self.same(argv, left, left.replace(b"0.5", b"0.9"))
        self.differ(argv, left, left.replace(b"processed\r\n:1", b"processed\r\n:2"))

    def test_tolist_and_unsorted_groups_ignore_member_order(self):
        argv = [b"FT.AGGREGATE", b"idx", b"*", b"GROUPBY", b"1", b"@c", b"REDUCE", b"TOLIST", b"1", b"@y", b"AS", b"ys"]
        row = lambda *years: flat(bulk(b"c"), bulk(b"a"), bulk(b"ys"), flat(*map(bulk, years)))
        self.same(argv, flat(b":1\r\n", row(b"1", b"2")), flat(b":1\r\n", row(b"2", b"1")))
        self.differ(argv, flat(b":1\r\n", row(b"1", b"2")), flat(b":1\r\n", row(b"1", b"3")))
        groups = [b"FT.AGGREGATE", b"idx", b"*", b"GROUPBY", b"1", b"@c"]
        one, two = flat(bulk(b"c"), bulk(b"a")), flat(bulk(b"c"), bulk(b"b"))
        self.same(groups, flat(b":2\r\n", one, two), flat(b":2\r\n", two, one))
        self.differ(groups + [b"SORTBY", b"2", b"@c", b"ASC"], flat(b":2\r\n", one, two), flat(b":2\r\n", two, one))

    def test_distance_ties_reorder_only_equal_distances(self):
        argv = [b"FT.SEARCH", b"idx", b"*=>[KNN 3 @v $q AS d]", b"SORTBY", b"d", b"RETURN", b"1", b"d"]
        hit = lambda key, d: bulk(key) + flat(bulk(b"d"), bulk(d))
        reply = lambda *hits: b"*%d\r\n:%d\r\n" % (len(hits) * 2 + 1, len(hits)) + b"".join(hits)
        self.same(argv, reply(hit(b"a", b"1"), hit(b"b", b"1"), hit(b"c", b"2")),
                  reply(hit(b"b", b"1"), hit(b"a", b"1"), hit(b"c", b"2")))
        self.differ(argv, reply(hit(b"a", b"1"), hit(b"b", b"2")), reply(hit(b"b", b"2"), hit(b"a", b"1")))

    def test_distance_tolerance_accepts_last_bits_only(self):
        argv = [b"FT.SEARCH", b"idx", b"*=>[KNN 3 @v $q AS d]", b"SORTBY", b"d", b"RETURN", b"2", b"d", b"t"]
        hit = lambda key, d, t=b"x": bulk(key) + flat(bulk(b"d"), bulk(d), bulk(b"t"), bulk(t))
        reply = lambda *hits: b"*%d\r\n:%d\r\n" % (len(hits) * 2 + 1, len(hits)) + b"".join(hits)
        within = lambda a, b: compare.distance_equivalent(argv, normalized(argv, a), normalized(argv, b))
        base = reply(hit(b"a", b"5.96569442749"), hit(b"b", b"10.3939962387"), hit(b"c", b"11.2590351105"))
        self.assertTrue(within(base, reply(hit(b"a", b"5.96569490433"), hit(b"b", b"10.3939971924"),
                                           hit(b"c", b"11.2590360641"))))
        self.assertTrue(within(reply(hit(b"a", b"0.5"), hit(b"b", b"0.500001")),
                               reply(hit(b"b", b"0.500001"), hit(b"a", b"0.5000001"))))
        for changed in (reply(hit(b"a", b"5.9658"), hit(b"b", b"10.3939962387"), hit(b"c", b"11.2590351105")),
                        reply(hit(b"b", b"10.3939962387"), hit(b"a", b"5.96569442749"), hit(b"c", b"11.2590351105")),
                        reply(hit(b"a", b"5.96569442749"), hit(b"b", b"10.3939962387"), hit(b"c", b"11.2590351105", b"y")),
                        reply(hit(b"a", b"5.96569442749"), hit(b"e", b"10.3939962387"), hit(b"c", b"11.2590351105")),
                        reply(hit(b"a", b"5.96569442749"), hit(b"b", b"10.3939962387")),
                        reply(hit(b"a", b"nan"), hit(b"b", b"10.3939962387"), hit(b"c", b"11.2590351105"))):
            self.assertFalse(within(base, changed))
        self.assertFalse(compare.distance_equivalent([b"FT.SEARCH", b"idx", b"*", b"RETURN", b"1", b"d"], base,
                                                     reply(hit(b"a", b"5.96569490433"), hit(b"b", b"10.3939962387"),
                                                           hit(b"c", b"11.2590351105"))))

    def test_distance_tolerance_follows_the_element_type(self):
        argv = [b"FT.SEARCH", b"typed", b"*=>[KNN 3 @v $q AS d]", b"SORTBY", b"d", b"RETURN", b"1", b"d"]
        hit = lambda key, d: bulk(key) + flat(bulk(b"d"), bulk(d))
        reply = lambda *hits: b"*%d\r\n:%d\r\n" % (len(hits) * 2 + 1, len(hits)) + b"".join(hits)
        within = lambda a, b: compare.distance_equivalent(argv, normalized(argv, a), normalized(argv, b))
        base, float32 = reply(hit(b"a", b"5.96569442749")), reply(hit(b"a", b"5.96569490433"))
        exact, near = reply(hit(b"a", b"5.965694427490234")), reply(hit(b"a", b"5.965694427490238"))
        saved = dict(compare.VECTOR_TYPES)
        try:
            self.assertTrue(within(base, float32))
            for kind in (b"FLOAT64", b"INT8", b"UINT8"):
                compare.note_schema([b"FT.CREATE", b"typed", b"ON", b"HASH", b"SCHEMA", b"v", b"VECTOR", b"FLAT", b"6", b"TYPE", kind,
                                     b"DIM", b"4", b"DISTANCE_METRIC", b"L2"])
                self.assertFalse(within(base, float32), kind)
                self.assertTrue(within(exact, near), kind)
                self.assertTrue(within(reply(hit(b"a", b"-3.50000745737")), reply(hit(b"a", b"-3.50000745736"))), kind)
                self.assertFalse(within(reply(hit(b"a", b"-3.50000745737")), reply(hit(b"a", b"-3.50000745735"))), kind)
            for kind in (b"FLOAT16", b"BFLOAT16", b"FLOAT32"):
                compare.note_schema([b"FT.CREATE", b"typed", b"ON", b"JSON", b"SCHEMA", b"$.v", b"AS", b"v", b"VECTOR", b"HNSW", b"6",
                                     b"TYPE", kind, b"DIM", b"4", b"DISTANCE_METRIC", b"COSINE"])
                self.assertTrue(within(base, float32), kind)
            compare.note_schema([b"FT.CREATE", b"typed", b"SCHEMA", b"v", b"VECTOR", b"FLAT", b"6", b"TYPE", b"FLOAT64", b"DIM", b"4",
                                 b"DISTANCE_METRIC", b"L2"])
            ranged = [b"FT.SEARCH", b"typed", b"@v:[VECTOR_RANGE 3 $q]=>{$YIELD_DISTANCE_AS: d}", b"SORTBY", b"d", b"RETURN", b"1", b"d"]
            self.assertFalse(compare.distance_equivalent(ranged, normalized(ranged, base), normalized(ranged, float32)))
        finally:
            compare.VECTOR_TYPES.clear()
            compare.VECTOR_TYPES.update(saved)

    def test_distance_tolerance_checks_the_remainder_against_its_own_distance(self):
        argv = [b"FT.AGGREGATE", b"idx", b"*=>[KNN 10 @v $q AS d]", b"LOAD", b"2", b"@__key", b"@d", b"APPLY",
                b"(@d - floor(@d * 1000000) / 1000000) * 1000000", b"AS", b"r", b"SORTBY", b"2", b"@d", b"ASC"]
        row = lambda d, key, r: flat(bulk(b"d"), bulk(d), bulk(b"__key"), bulk(key), bulk(b"r"), bulk(r))
        reply = lambda *rows: b"*%d\r\n:%d\r\n" % (len(rows) + 1, len(rows)) + b"".join(rows)
        within = lambda a, b: compare.distance_equivalent(argv, a, b)
        mine = reply(row(b"5.96569442749", b"k1", b"0.427490234323"))
        self.assertTrue(within(mine, reply(row(b"5.96569490433", b"k1", b"0.904327392578"))))
        self.assertFalse(within(mine, reply(row(b"5.96569490433", b"k1", b"0.427490234323"))))
        self.assertFalse(within(mine, reply(row(b"5.96569490433", b"k2", b"0.904327392578"))))

    def test_hybrid_cursor_ids_are_masked(self):
        argv = [b"FT.HYBRID", b"idx", b"SEARCH", b"x", b"VSIM", b"@v", b"$q", b"WITHCURSOR"]
        left = flat(bulk(b"SEARCH"), b":12\r\n", bulk(b"VSIM"), b":34\r\n")
        self.same(argv, left, left.replace(b":12", b":56"))
        self.differ(argv, left, left.replace(b":34", b":0"))

    def test_unrepeatable_cases_never_pass_and_lost_replies_never_excuse(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "expected.json"
            path.write_text('{"categories": [{"id": "race", "reason": "a race on the reference", "unrepeatable": true,'
                            ' "cases": ["capture/resp2/7"]}]}')
            expected = compare.load_expected(path)
            path.write_text('{"categories": [{"id": "race", "reason": "r", "unrepeatable": false, "cases": ["capture/resp2/7"]}]}')
            with self.assertRaises(ValueError):
                compare.load_expected(path)
        for left, right, status in ((b"+A\r\n", b"+B\r\n", "unrepeatable"), (b"+A\r\n", b"+A\r\n", "passed")):
            report = {"exact": 0, "cases": []}
            checked = compare.Comparison(report, expected, True)
            checked.result("race", "capture/resp2/7", [b"FT.SEARCH"], node(left), node(right))
            self.assertEqual(report["cases"][0]["status"], status)
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertFalse(checked.finish())
        a, b = b"+OK\r\n", b"-ERR x\r\n"
        entry = ("listed", "reviewed", {"eski": compare.digest(b""), "redis": compare.digest(a)})
        report = {"exact": 0, "cases": []}
        checked = compare.Comparison(report, {"capture/resp2/8": entry}, True)
        checked.lost = "no reply within the timeout"
        checked.result("s", "capture/resp2/8", [b"FT.PROFILE"], compare.wire.Node(b"-", b"", None, b""), node(a))
        self.assertEqual(report["cases"][0]["status"], "unexpected")
        self.assertEqual(report["lost_replies"], 1)


if __name__ == "__main__":
    unittest.main()
