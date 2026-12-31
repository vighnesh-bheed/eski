import json
import os
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path[:0] = [str(HERE), str(HERE / 'tenants'), str(HERE.parent / 'tools')]
import baseline
import paired_steps
import retrieval
from harness import Conn
from test_ship import step
from test_search_mixed import Stub


def answer(words):
    if words[0].upper() == b'LABEL':
        words = words[4:]
    if words[0].upper() == b'HMGET':
        return b'*2\r\n$1\r\nb\r\n$1\r\n7\r\n'
    return b'*2\r\n:1\r\n$5\r\ndoc:1\r\n'


class FakeEngine:
    stub = None

    def __init__(self, args, name, index, folder):
        self.args, self.name, self.index, self.owners, self.hidden = args, name, index, retrieval.ENGINES[name]['owners'], 0
        self.handle = types.SimpleNamespace(pid=os.getpid())

    def prepare(self, memory):
        self.memory, self.conn = memory, Conn(self.args.port)

    def grow(self, target):
        self.hidden = target

    def used_memory(self):
        return dict(rss_bytes=1000)

    def stop(self):
        self.conn.close()


class MemoryTests(unittest.TestCase):
    def setUp(self):
        self.memory = retrieval.Memory(3, 2, 7)

    def test_a_document_depends_only_on_its_owner_and_number(self):
        other = retrieval.Memory(9, 5, 7)
        self.assertEqual(self.memory.document('u1', 4), other.document('u1', 4))
        self.assertNotEqual(self.memory.document('u1', 4), self.memory.document('u0', 4))
        self.assertEqual(len(self.memory.document('shared', 0)['vec']), 4 * retrieval.DIM)

    def test_every_engine_holds_the_same_documents_and_only_owner_mode_names_the_scope(self):
        plain, owned = list(self.memory.base(False)), list(self.memory.base(True))
        self.assertEqual((len(plain), len(owned)), (3 + 2 * retrieval.PER_USER,) * 2)
        self.assertFalse(any(b'LABEL' in frame for frame in plain))
        self.assertTrue(all(frame.endswith(bare[bare.index(b'$4\r\nHSET'):]) for frame, bare in zip(owned, plain)))
        self.assertEqual(len(list(self.memory.hidden(20, 60, True))), 40)
        self.assertFalse(set(self.memory.hidden(0, 20, True)) & set(self.memory.hidden(20, 40, True)))

    def test_the_application_filters_only_where_the_server_does_not(self):
        for request in self.memory.requests(8):
            owned, filtered = (retrieval.request_argv(self.memory, owners, request) for owners in (True, False))
            self.assertEqual(owned[:4], ['LABEL', 'AS', 'OWNER', request[1]])
            self.assertNotIn('@owner', repr(owned))
            self.assertEqual('@owner:{shared|%s}' % request[1] in repr(filtered), request[0] != 'read')
        self.assertEqual([request[0] for request in self.memory.requests(8)], list(retrieval.KINDS) * 2)

    def test_recall_counts_the_nearest_neighbour_requests_only(self):
        requests = [('knn',), ('text',), ('text-knn',)]
        self.assertEqual(retrieval.recall(requests, [[2, 'a', 'b'], [1, 'x'], [2, 'c', 'z']], [[2, 'a', 'b'], [1, 'y'], [2, 'c', 'd']]), 0.75)


class LevelTests(unittest.TestCase):
    def test_a_reply_that_changes_with_hidden_documents_is_named(self):
        memory = retrieval.Memory(3, 3, 7)
        engine = types.SimpleNamespace(memory=memory, owners=True, hidden=0, args=types.SimpleNamespace(port=1))
        requests, seen = memory.requests(4), {}

        def replies(port, commands):
            count = b':%d\r\n' % engine.hidden
            return [count if argv[4] == 'DBSIZE' else b'*1\r\n:1\r\n' for argv in commands]
        with mock.patch.object(retrieval, 'raw_replies', replies):
            self.assertEqual(retrieval.verify_level(engine, requests, seen)[2]['changed_by_hidden'], [])
            engine.hidden = 20
            changed = retrieval.verify_level(engine, requests, seen)[2]['changed_by_hidden']
        self.assertEqual(len(changed), 3)
        self.assertTrue(all('DBSIZE' in name for name in changed))

    def test_the_battery_asks_for_a_document_that_is_hidden(self):
        memory = retrieval.Memory(3, 3, 7)
        battery = retrieval.isolation_battery(memory)
        self.assertEqual(len(battery), 51)
        self.assertIn(['LABEL', 'AS', 'OWNER', 'u0', 'EXISTS', memory.key('other0', 0)], battery)
        self.assertIn(memory.key('other0', 0).encode(), next(iter(memory.hidden(0, 20, True))))

    def test_the_whole_measurement_runs_against_a_stub_server(self):
        with tempfile.TemporaryDirectory() as folder, Stub(answer) as stub, mock.patch.object(retrieval, 'Engine', FakeEngine), \
                mock.patch.object(retrieval, 'FRACTIONS', (0.5,)):
            args = types.SimpleNamespace(port=stub.port, levels=[0, 20], seconds=1, warmup=0, connections=2, seed=1, client_cpu=min(os.sched_getaffinity(0)),
                                         verify_only=False)
            memory = retrieval.Memory(3, 3, 7)
            requests, exact = memory.requests(8), {}
            summary = dict(verification=[], capacity=[], rows=[])
            retrieval.one_run(args, memory, requests, 'eski-filter', 'exact', Path(folder), exact, summary)
            self.assertEqual([row['hidden'] for row in summary['capacity']], [0, 20])
            offered = {('exact', 0): 40, ('exact', 20): 80}
            retrieval.one_run(args, memory, requests, 'eski-owners', 'exact', Path(folder), exact, summary, 1, offered)
            self.assertEqual([row['offered_per_s'] for row in summary['rows']], [None, 20, None, 40])
            self.assertEqual(sum(row['wrong_replies'] for row in summary['rows']), 0)
            table = retrieval.medians([dict(row, valid=True) for row in summary['rows']])
            self.assertEqual({(row['hidden'], row['fraction']) for row in table}, {(0, None), (0, 0.5), (20, None), (20, 0.5)})
            self.assertTrue(all(row['knn_p99_ms'] > 0 for row in table))
            offered = {('exact', 0): 40, ('exact', 20): 80}
            retrieval.one_run(args, memory, requests, 'eski-filter', 'exact', Path(folder), exact, summary, 1, offered)
            for row in summary['rows']:
                row['valid'] = True
            report = paired_steps.retrieval('access-retrieval', 'access', [summary])
            self.assertEqual({row['quantity'] for row in report}, {'throughput', 'p99', 'bytes'})
            self.assertEqual(len(report), 2 * (2 + len(retrieval.KINDS)))
            self.assertTrue(all(value['valid'] == 1 for row in report for value in row['values'].values()))
            json.dumps(summary)
            stub.shutdown()


class PlanTests(unittest.TestCase):
    def test_the_step_runs_every_engine_in_a_container(self):
        row = step(baseline.RETRIEVAL_STEP)
        self.assertEqual((row['needs'], row['area']), (['redis-search'], 'access'))
        self.assertEqual(row['environment'][baseline.SERVER_IMAGES], '/srv/run/stock-image/result.json')
        self.assertEqual(len(retrieval.ENGINES), baseline.RETRIEVAL_ENGINES)
        self.assertEqual(len(retrieval.FRACTIONS) + 1, baseline.RETRIEVAL_WINDOWS)
        for profile in ('full', 'rehearsal'):
            levels = [int(level) for level in baseline.SIZES[profile]['retrieval_levels'].split(',')]
            self.assertFalse([level for level in levels if level % retrieval.PER_USER])


if __name__ == '__main__':
    unittest.main()
