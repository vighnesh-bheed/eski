import json
import os
import shutil
import socketserver
import sys
import tempfile
import threading
import types
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / 'tools')]
sys.dont_write_bytecode = True
import open_loop
import paired_steps
import search_mixed
from harness import Conn, encode


class Stub(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, answer):
        self.answer = answer
        super().__init__(('127.0.0.1', 0), Handler)
        self.port = self.server_address[1]
        threading.Thread(target=self.serve_forever, daemon=True).start()


class Handler(socketserver.BaseRequestHandler):
    def handle(self):
        buffer = bytearray()
        while True:
            data = self.request.recv(1 << 16)
            if not data:
                return
            buffer += data
            out = b''
            while (end := open_loop.reply_end(buffer, 0)) > 0:
                out += self.server.answer([bytes(part) for part in open_loop.parsed(buffer[:end])])
                del buffer[:end]
            if out:
                self.request.sendall(out)


def answer(words):
    name = words[0].upper()
    if name == b'GET':
        return b'$2\r\nxx\r\n'
    if name in (b'SET', b'PING'):
        return b'+OK\r\n'
    if name == b'VCARD':
        return b':64\r\n'
    if name == b'FT.HYBRID':
        return encode(['total_results', '0', 'results', '', 'warnings', '', 'execution_time', '0.1']).replace(b'$1\r\n0\r\n', b':0\r\n').replace(b'$0\r\n\r\n', b'*0\r\n')
    return b'*2\r\n:1\r\n$%d\r\n%s\r\n' % (len(words[2]), words[2])


class Engine:
    stub = None

    def __init__(self, name, mode, args, folder):
        self.name, self.mode, self.head, self.pid = name, mode, [], os.getpid()
        self.spec = search_mixed.ENGINES[name]
        self.handle = types.SimpleNamespace(stop=lambda: 0)

    def prepare(self, corpus):
        return Conn(self.stub.port)

    def jobs(self, conn):
        return dict(compute_jobs_submitted=0)

    def memory(self):
        return {}


class OpenLoopTests(unittest.TestCase):
    def test_a_reply_ends_only_when_all_of_it_has_arrived(self):
        reply = b'*3\r\n:1\r\n$5\r\nab\r\nc\r\n*2\r\n$-1\r\n%1\r\n+a\r\n,1.5\r\n'
        for cut in range(len(reply)):
            self.assertEqual(open_loop.reply_end(bytearray(reply[:cut]), 0), -1, cut)
        self.assertEqual(open_loop.reply_end(bytearray(reply + b'+next'), 0), len(reply))
        self.assertEqual(open_loop.parsed(reply), [1, b'ab\r\nc', [None, ['a', 1.5]]])

    def test_the_schedule_is_even_and_the_same_for_the_same_seed(self):
        plan = open_loop.even_schedule(200, 2, 7, 3)
        self.assertEqual(len(plan), 400)
        self.assertEqual({b[0] - a[0] for a, b in zip(plan, plan[1:])}, {5000000})
        self.assertEqual({index for _, index in plan}, set(range(7)))
        self.assertEqual(plan, open_loop.even_schedule(200, 2, 7, 3))
        self.assertNotEqual(plan, open_loop.even_schedule(200, 2, 7, 4))

    def test_percentiles_take_the_nearest_rank(self):
        self.assertEqual(open_loop.percentiles(range(1, 1001)), {'p50': 500, 'p90': 900, 'p99': 990, 'p99.9': 999, 'max': 1000})
        self.assertEqual(open_loop.percentiles([]), {})

    def test_latency_counts_from_the_time_a_request_was_due(self):
        found = dict(done=[(0, 100, 150, 400), (1, 200, 200, 300), (0, 900, 900, 950)], utilization_pct=10)
        row = open_loop.window_summary(found, 100, 900, ['a', 'b'])
        self.assertEqual(row['by_kind']['a']['requests'], 1)
        self.assertEqual(row['by_kind']['a']['latency_ms']['max'], 300 / 1e6)
        self.assertEqual(row['scheduled'], 2)

    def test_every_scheduled_request_is_sent_and_a_wrong_reply_is_counted(self):
        with Stub(answer) as stub:
            frames = [encode(['GET', 'a']), encode(['ECHO', 'x', 'b'])]
            found = open_loop.drive(stub.port, frames, 3, 0.2, schedule=open_loop.even_schedule(200, 0.2, 2, 1))
            self.assertEqual(len(found['done']), 40)
            wrong, examples = open_loop.wrong_replies(found, lambda index, raw: index == 0)
            self.assertEqual(wrong, sum(1 for row in found['done'] if row[0] == 1))
            self.assertIn('b', examples[0]['reply'])
            closed = open_loop.Background(port=stub.port, frames=frames, connections=2, seconds=0.2).result(20)
            self.assertGreater(len(closed['done']), 2)
            stub.shutdown()

    def test_a_client_that_cannot_connect_reports_it(self):
        with Stub(answer) as stub:
            port = stub.port
            stub.shutdown()
        self.assertIn('refused', open_loop.Background(port=port, frames=[b''], connections=1, seconds=0.1).result(20)['error'])


class MixedTests(unittest.TestCase):
    def test_the_requests_are_mixed_in_equal_parts_and_repeatable(self):
        corpus = search_mixed.Corpus(200, 1)
        slow = search_mixed.slow_requests(corpus, 5, 30)
        self.assertEqual([kind for kind, _ in slow[:3]], ['search', 'aggregate', 'hybrid'])
        self.assertEqual(slow, search_mixed.slow_requests(corpus, 5, 30))
        self.assertEqual(set(search_mixed.page_requests(corpus, 5, 3)), set(search_mixed.PAGES))

    def test_every_mode_loads_the_same_visible_documents_and_hides_others(self):
        corpus = search_mixed.Corpus(40, 1)
        for mode, spec in search_mixed.MODES.items():
            frames = search_mixed.documents(corpus, mode)
            hidden = [frame for frame in frames if b'hidden-' in frame]
            self.assertEqual((len(frames) - len(hidden), len(hidden)), (40, 20 if spec['hidden'] else 0), mode)

    def test_a_different_reply_fails_the_comparison(self):
        key = ('search', ('FT.SEARCH',))
        self.assertEqual(search_mixed.compare_replies('eski-inline', 'off', {key: [1]}, {key: [1]})['different'], 0)
        self.assertEqual(search_mixed.compare_replies('eski-inline', 'off', {key: [2]}, {key: [1]})['different'], 1)

    @unittest.skipUnless(shutil.which('clang'), 'clang builds the open-loop client')
    def test_the_whole_measurement_runs_against_a_stub_server(self):
        with tempfile.TemporaryDirectory() as folder, Stub(answer) as stub, mock.patch.object(Engine, 'stub', stub), \
                mock.patch.object(search_mixed, 'Engine', Engine), mock.patch.object(search_mixed, 'FRACTIONS', (0, 0.5)):
            cpu = min(os.sched_getaffinity(0))
            out = Path(folder)
            args = types.SimpleNamespace(port=stub.port, out=out, engines=['eski-inline', 'redis'], repetitions=2, seconds=1, warmup=0,
                                         page_seconds=0.05, slow_connections=2, quick_connections=1, slow_cpu=cpu, quick_cpus=[cpu], seed=1, get_rate=40, set_rate=20,
                                         vcard_rate=20, paced=open_loop.build_paced(out))
            corpus = search_mixed.Corpus(50, 1)
            slow, pages = search_mixed.slow_requests(corpus, 1, 6), search_mixed.page_requests(corpus, 1, 2)
            engine = Engine('redis', 'off', args, out)
            expected, _ = search_mixed.verify_engine(types.SimpleNamespace(head=[], mode='owners'), engine.prepare(corpus), slow, pages)
            summary = dict(capacity=[], offered={}, rows=[], pages=[])
            with mock.patch.object(search_mixed, 'capacity', lambda args, engine, requests, expected, seconds: 80.0 if engine.name == 'redis' else 100.0):
                search_mixed.measure(args, corpus, 'off', slow, pages, dict.fromkeys(args.engines, expected), summary, lambda: None)
            self.assertEqual(summary['offered']['off']['slow_per_s'], [0, 40])
            self.assertEqual(len(summary['rows']), 2 * 2 * 3)
            self.assertEqual(sum(row.get('wrong_replies', 0) for row in summary['rows']), 0)
            self.assertEqual(len(summary['pages']), 4)
            orders = [[row['engine'] for row in summary['pages'] if row['repetition'] == number] for number in (1, 2)]
            self.assertEqual(orders, [['eski-inline', 'redis'], ['redis', 'eski-inline']])
            for row in summary['rows']:
                self.assertEqual(set(row['quick']), {'get', 'set', 'vcard'})
                self.assertTrue(all('from_schedule_ms' in part for part in row['quick'].values()), row['quick'])
                row['valid'] = True
            table = search_mixed.medians(summary)
            self.assertEqual({row['fraction'] for row in table}, {0, 0.5, 'saturated'})
            self.assertTrue(all(row['get_p99.9_ms'] > 0 for row in table))
            report = {(row['case'], row['quantity']): row['values'] for row in paired_steps.mixed('search-mixed', 'mixed', [summary])}
            self.assertEqual({case.split(', ')[0] for case, _ in report}, {'Eski without compute threads'})
            for case in ('get beside labels and owners off, no searches', 'searches, labels and owners off, half of the slowest search rate',
                         'deep-page alone, labels and owners off'):
                values = report[('Eski without compute threads, ' + case, 'p99')]
                self.assertEqual([(name, value['valid']) for name, value in sorted(values.items())], [('eski', 2), ('redis', 2)], case)
            self.assertIn(('Eski without compute threads, labels and owners off, searches as fast as they go', 'throughput'), report)
            json.dumps(summary)
            stub.shutdown()


if __name__ == '__main__':
    unittest.main()
