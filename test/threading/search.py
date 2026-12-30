import argparse
import fnmatch
import os
from pathlib import Path
import signal
import sys
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import search_support as ss
import vsim_support as vs
from support import ROOT

BINARY = ROOT / 'bin/eski'
THREADS = 2
SEED = 0
COUNTED = ('compute_jobs_submitted', 'compute_jobs_completed', 'compute_jobs_cancelled', 'compute_jobs_redone',
           'compute_sync_fallbacks', 'compute_jobs_pending', 'compute_memory_reserved')
NO_JOB = ('timeout-bad', 'hidden-index', 'missing-index', 'aggregate-timeout-bad', 'hybrid-wrong-field')
RESP3_ONLY = ('json-expand',)


def refused(name, resp):
    return name in NO_JOB or resp == 2 and name in RESP3_ONLY


class Base(unittest.TestCase):
    def server(self, mode, workers=None):
        s = vs.Server(BINARY, THREADS if workers is None else workers, mode)
        self.addCleanup(s.close)
        s.start()
        return s

    def loaded(self, mode, workers=None):
        s = self.server(mode, workers)
        c = s.client()
        return s, c, ss.load(c, mode, SEED)

    def run(self, result=None):
        mark = None if result is None else len(result.failures) + len(result.errors)
        outcome = super().run(result)
        if result is not None and len(result.failures) + len(result.errors) > mark:
            sys.stderr.write('seed %d: rerun with --seed %d --compute-threads %d --case %s\n' % (SEED, SEED, THREADS, self._testMethodName))
        return outcome


class Placement(Base):
    def check(self, mode, jobs=0):
        s, c, readers = self.loaded(mode)
        before = vs.compute(c, mode)
        found = {}
        for resp in ss.RESPS:
            for reader, commands in ss.answered(ss.battery_replies(s, readers, resp)).items():
                found.setdefault(reader, set()).update(commands)
        after = vs.compute(c, mode)
        moved = {'compute_jobs_submitted': jobs, 'compute_jobs_completed': jobs}
        for name in COUNTED:
            self.assertEqual(after[name] - before[name], moved.get(name, 0), '%s mode: the search requests moved %s' % (mode, name))
        self.assertEqual(after['compute_threads_configured'], THREADS)
        for reader, unused in readers:
            self.assertEqual(found.get(reader, set()), set(ss.COMMANDS), '%s mode: reader %s got no successful reply to one of the search commands' % (mode, reader))

    def test_every_valid_search_form_is_one_job_with_labels_off(self):
        requests = sum(not refused(name, resp) for resp in ss.RESPS for name, unused, unused_args in ss.battery())
        self.check('plain', requests if THREADS else 0)

    def test_every_search_form_runs_inline_with_a_label_scheme(self):
        self.check('labels')

    def test_every_search_form_runs_inline_in_owner_mode(self):
        self.check('owners')


class Order(Base):
    def test_commands_behind_a_search_wait_for_it_and_monitor_shows_each_once(self):
        s, c, unused = self.loaded('plain')
        searches = [('FT.SEARCH', 'cap', '@title:memory', 'LIMIT', 0, 0),
                    ('FT.AGGREGATE', 'cap', '@title:memory', 'GROUPBY', 0, 'REDUCE', 'COUNT', 0, 'AS', 'n'),
                    ('FT.HYBRID', 'cap', 'SEARCH', '@title:memory', 'VSIM', '@flat', '$q', 'COMBINE', 'LINEAR', 6,
                     'ALPHA', 0.7, 'BETA', 0.3, 'WINDOW', 300, 'PARAMS', 2, 'q', ss.PROBE)]

        def counts(replies):
            return [replies[0][0], int(replies[1][1][1]), replies[2][1]]
        totals = counts(c.pipeline(searches))
        before = vs.compute(c)
        monitor = s.client()
        self.assertEqual(monitor.call('MONITOR'), 'OK')
        commands = list(searches)
        for n in range(8):
            commands += [('HSET', 'cap:new%d' % n, 'title', 'memory'), *searches]
        replies = c.pipeline(commands)
        self.assertEqual(replies[3::4], [1] * 8)
        self.assertEqual([counts(replies[at:at + 3]) for at in range(0, len(replies), 4)], [[total + n for total in totals] for n in range(9)])
        shown = [argv for unused_peer, argv in vs.monitor_collect(monitor, c)]
        self.assertEqual(shown, [[value if isinstance(value, bytes) else str(value).encode() for value in command] for command in commands])
        after = vs.compute(c)
        jobs = 27 if THREADS else 0
        self.assertEqual([after[name] - before[name] for name in COUNTED], [jobs, jobs, 0, 0, 0, 0, 0])


class Twins(Base):
    def check(self, resp):
        for mode in ss.MODES:
            threaded, inline = self.loaded(mode), self.loaded(mode, workers=0)
            left = ss.battery_replies(threaded[0], threaded[2], resp)
            right = ss.battery_replies(inline[0], inline[2], resp)
            self.assertEqual(ss.differences(left, right), [], '%s mode, RESP%d: a server with %d compute threads answers differently from one without' % (mode, resp, THREADS))

    def test_threaded_and_unthreaded_servers_answer_alike_resp2(self):
        self.check(2)

    def test_threaded_and_unthreaded_servers_answer_alike_resp3(self):
        self.check(3)


class Pairs(Base):
    def test_a_transaction_answers_like_a_plain_request(self):
        for mode in ss.MODES:
            s, unused, readers = self.loaded(mode)
            for resp in ss.RESPS:
                plain = ss.battery_replies(s, readers, resp)
                wrapped = ss.battery_replies(s, readers, resp, wrapped=True)
                self.assertEqual(ss.differences(plain, wrapped), [], '%s mode, RESP%d: a request inside MULTI and EXEC answers differently' % (mode, resp))


def main(argv=None):
    global BINARY, THREADS, SEED
    parser = argparse.ArgumentParser(description='Search requests on servers with compute workers against their inline replies; no performance collection.')
    parser.add_argument('--server', type=Path, default=Path(os.environ.get('ESKI_THREADING_BIN', ROOT / 'bin/eski')))
    parser.add_argument('--compute-threads', type=int, default=2)
    parser.add_argument('--seed', type=int, default=0, help='seed of the corpus; printed again when a case fails')
    parser.add_argument('--ports', default=os.environ.get('ESKI_SEARCH_PORTS', ''), help='inclusive port range such as 7100-7199; default: ESKI_SEARCH_PORTS, otherwise any free port')
    parser.add_argument('--case', default='*', help='unittest method glob')
    parser.add_argument('--timeout', type=int, default=900, help='whole-run wall-clock limit in seconds')
    args = parser.parse_args(argv)
    BINARY = args.server.resolve()
    THREADS = args.compute_threads
    SEED = args.seed
    if args.timeout <= 0 or not BINARY.is_file() or not 0 <= THREADS <= 64:
        parser.error('a positive timeout, a thread count from 0 through 64 and an existing --server binary are required')
    vs.use_ports(args.ports)
    loader = unittest.defaultTestLoader
    suite = unittest.TestSuite()
    for case in (Placement, Order, Twins, Pairs):
        for name in loader.getTestCaseNames(case):
            if fnmatch.fnmatchcase(name, args.case):
                suite.addTest(case(name))
    if suite.countTestCases() == 0:
        parser.error('--case selected no tests')

    def expired(unused_signal, unused_frame):
        print('search threading checks exceeded their wall-clock limit', file=sys.stderr)
        raise SystemExit(124)
    old = signal.signal(signal.SIGALRM, expired)
    signal.alarm(args.timeout)
    try:
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, old)


if __name__ == '__main__':
    raise SystemExit(main())
