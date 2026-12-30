import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import search
import search_support as ss
import support
import vsim_support as vs
from support import ROOT, ServerError, info, wait_for

DEBUG_BUILD = re.compile(r'^\tdebug\)\n\t\t"\$ODIN" build src (.*) -out:"\$output"$', re.M)
LATER = 20
SEARCHED = ('FT.SEARCH', 'cap', 'memory', 'NOCONTENT', 'LIMIT', 0, 300)
GROUPED = ('FT.AGGREGATE', 'cap', 'memory', 'GROUPBY', 1, '@kind', 'REDUCE', 'COUNT', 0, 'AS', 'n', 'SORTBY', 2, '@kind', 'ASC')


def mixed(kind):
    return ('FT.HYBRID', 'cap', 'SEARCH', 'nosuchword', 'VSIM', '@flat', '$q', 'FILTER', '@kind:{%s}' % kind, 'PARAMS', 2, 'q', ss.PROBE)


INSIDE = tuple((at, request) for request in (SEARCHED, GROUPED, mixed('alpha')) for at in (1, LATER))


class Gated:
    def server(self, *args, **options):
        s = super().server(*args, **options)
        self.addCleanup(self.leave_open, s)
        return s

    def leave_open(self, s):
        if self.alive(s):
            self.gate(s.client(), 'OPEN', mode=s.mode)

    def gate(self, c, *words, mode='plain'):
        return c.call(*vs.top(mode), 'DEBUG', 'SEARCH-GATE', *words)

    def hold(self, c, asker, request, at=1):
        self.gate(c, 'CLOSE', at)
        asker.send(*request)
        wait_for(lambda: self.gate(c, 'HELD') == 1, 60, 'a worker to stop inside the query')


class Holding(Gated):
    workers = 1

    def during(self, s, requests, events, touches=True, login=()):
        askers, [other] = self.callers(s, len(requests), *login), self.callers(s, 1)

        def held():
            return self.gate(other, 'HELD', mode=s.mode)
        self.gate(other, 'CLOSE', mode=s.mode)
        askers[0].send(*requests[0])
        wait_for(lambda: held() == 1, 60, 'the first search to stop inside its query')
        for asker, request in zip(askers[1:], requests[1:]):
            asker.send(*request)
        wait_for(lambda: vs.compute(other, s.mode)['compute_jobs_pending'] == len(requests), 60, 'the other searches to wait behind it')
        done = other.pipeline(events)
        if touches is None:
            wait_for(lambda: held() == 0, 60, 'the worker to leave the query')
        else:
            self.assertEqual(held(), 0 if touches else 1)
        if not touches:
            self.gate(other, 'OPEN', mode=s.mode)
        return self.answers(askers), done


class Held(Holding, search.Changes):
    pass


class HeldScoped(Holding, search.Scoped):
    turns = 2


class Gate(Gated, search.Jobs):
    audit = None

    def test_the_later_check_of_the_hybrid_query_lies_in_its_second_walk(self):
        c = self.loaded(workers=1)[1]
        want = ss.exchange(c, [mixed('none')], wrapped=True)
        before = vs.compute(c)
        self.gate(c, 'CLOSE', LATER)
        self.assertEqual(ss.exchange(c, [mixed('none')]), want)
        self.assertEqual(self.moved(c, before), self.jobs(1))

    def test_other_connections_are_served_while_the_only_worker_is_inside_a_query(self):
        s, c, unused = self.loaded(workers=1)
        c.call('FT.CREATE', 'small', 'PREFIX', 1, 'small:', 'SCHEMA', 'title', 'TEXT')
        c.call('HSET', 'small:1', 'title', 'memory')
        asker, other = s.client(timeout=120), s.client(timeout=120)
        for at, request in INSIDE:
            with self.subTest(request=request[0], check=at):
                want = ss.exchange(c, [request], wrapped=True)
                self.hold(c, asker, request, at)
                served = other.pipeline([('SET', 'free', 'x'), ('GET', 'free'), ('FT.SEARCH', 'small', 'memory', 'NOCONTENT')])
                self.assertEqual(served, ['OK', b'x', [1, b'small:1']])
                self.assertEqual(self.gate(other, 'HELD'), 1)
                self.assertFalse(asker.available(), 'the search inside the closed gate was answered')
                self.gate(other, 'OPEN')
                self.assertEqual([self.answer(asker)], want)

    def test_a_second_worker_finishes_searches_while_the_first_is_inside_one(self):
        s, c, unused = self.loaded()
        want = ss.exchange(c, [SEARCHED, *ss.asked()], wrapped=True)
        asker = s.client(timeout=120)
        before = vs.compute(c)
        self.hold(c, asker, SEARCHED)
        self.assertEqual(ss.exchange(c, ss.asked()), want[1:])
        self.assertEqual(self.gate(c, 'HELD'), 1)
        self.assertFalse(asker.available(), 'the search inside the closed gate was answered')
        self.gate(c, 'OPEN')
        self.assertEqual(self.answer(asker), want[0])
        self.assertEqual(self.moved(c, before), self.jobs(4))

    def test_a_write_frees_the_worker_at_every_stage_of_a_query(self):
        s, c, unused = self.loaded(workers=1)
        asker = s.client(timeout=120)
        for n, (at, request) in enumerate(INSIDE):
            with self.subTest(request=request[0], check=at):
                old = ss.exchange(c, [request], wrapped=True)
                self.hold(c, asker, request, at)
                self.assertEqual(c.call('HSET', 'cap:new%d' % n, *ss.MARK), len(ss.MARK) // 2)
                self.assertEqual(self.gate(c, 'HELD'), 0)
                new = [self.answer(asker)]
                self.assertNotEqual(new, old)
                self.assertEqual(new, ss.exchange(c, [request], wrapped=True))

    def test_the_sweep_of_an_expired_document_frees_the_worker(self):
        s, c, unused = self.loaded(workers=1)
        c.call('HSET', 'cap:mark', *ss.MARK)
        asker = s.client(timeout=120)
        self.hold(c, asker, SEARCHED)
        c.call('PEXPIRE', 'cap:mark', 1)
        wait_for(lambda: self.gate(c, 'HELD') == 0, 60, 'the sweep to free the worker')
        new = self.answer(asker)
        self.assertNotIn(b'cap:mark', new)
        self.assertEqual([new], ss.exchange(c, [SEARCHED], wrapped=True))

    def test_a_time_limit_that_passes_inside_a_query_ends_the_search(self):
        s, c, unused = self.loaded(workers=1)
        asker = s.client(timeout=120)
        for at in (1, LATER):
            with self.subTest(check=at):
                self.hold(c, asker, (*SEARCHED, 'TIMEOUT', 500), at)
                end = ss.now(c) + 500
                wait_for(lambda: ss.now(c) > end, 30, 'the time limit to pass')
                self.gate(c, 'OPEN')
                self.assertEqual(self.answer(asker), b'-Timeout limit was reached\r\n')

    def test_a_client_that_goes_away_frees_the_worker_and_leaves_no_trace(self):
        s, c, unused = self.loaded(workers=1, arguments=('--slowlog-log-slower-than', '0'))
        c.call('ACL', 'SETUSER', 'reader', 'on', 'nopass', '~*', '+@all')
        monitor = self.watched(s, c)
        for end in ('reset', 'kill', 'deleted login'):
            with self.subTest(end=end):
                leaver = s.client(timeout=120)
                leaver.call('AUTH', 'reader', 'x')
                kill = ('CLIENT', 'KILL', 'ID', leaver.call('CLIENT', 'ID')) if end == 'kill' else ('ACL', 'DELUSER', 'reader')
                before = vs.compute(c)
                self.hold(c, leaver, SEARCHED)
                if end == 'reset':
                    vs.reset(leaver)
                else:
                    self.assertEqual(c.call(*kill), 1)
                    with self.assertRaises((EOFError, ConnectionError)):
                        leaver.read()
                wait_for(lambda: self.gate(c, 'HELD') == 0, 60, 'the worker to leave the query')
                self.assertEqual(self.moved(c, before), [1, 0, 1, 0, 0, 0, 0])
        self.untold(c, monitor)

    def test_a_login_deleted_just_before_its_jobs_end_gets_no_reply_and_inserts_nothing(self):
        s, c, unused = self.loaded(workers=1, arguments=search.LOGGED)
        rng = vs.seeded(search.SEED)
        c.call('ACL', 'SETUSER', 'reader', *search.ANYONE)
        vs.fill(c, (), 'set', rng, 4, vs.threshold())
        leavers = self.callers(s, 2, *search.LOGIN)
        monitor = self.watched(s, c)
        before = vs.compute(c)
        self.hold(c, leavers[0], SEARCHED)
        leavers[1].send(*vs.vadd((), 'set', rng, 4, 'late', 'CAS'))
        wait_for(lambda: vs.compute(c)['compute_jobs_pending'] == 2, 60, 'the insertion to wait behind the search')
        self.assertEqual(c.pipeline([('ACL', 'DELUSER', 'reader'), ('DEBUG', 'SEARCH-GATE', 'OPEN'), search.LINGER]), [1, 'OK', 'OK'])
        self.assertEqual(self.answers(leavers), [None, None])
        self.assertEqual(self.moved(c, before), [2, 0, 2, 0, 0, 0, 0])
        self.untold(c, monitor)
        self.assertEqual(c.call('VCARD', 'set'), vs.threshold())

    def test_a_closed_connection_keeps_its_search_until_the_worker_is_done(self):
        s, c, unused = self.loaded(workers=1)
        leaver = s.client(timeout=120)
        monitor = self.watched(s, c)
        before = vs.compute(c)
        self.hold(c, leaver, SEARCHED)
        leaver.close()
        vs.warm([c, c])
        self.assertEqual(self.gate(c, 'HELD'), 1)
        self.gate(c, 'OPEN')
        self.assertEqual(self.moved(c, before), self.jobs(1))
        self.assertEqual(self.searches(c, monitor), [[str(value).encode() for value in SEARCHED]])

    def test_a_fork_lets_the_worker_finish_first(self):
        s, c, unused = self.loaded(workers=1)
        want = ss.exchange(c, [SEARCHED], wrapped=True)
        asker = s.client(timeout=120)
        for event, busy in (('BGSAVE', 'rdb_bgsave_in_progress'), ('BGREWRITEAOF', 'aof_rewrite_in_progress'), ('BGSAVE', 'rdb_bgsave_in_progress')):
            with self.subTest(event=event):
                before = vs.compute(c)
                self.hold(c, asker, SEARCHED)
                c.call(event)
                self.assertEqual([self.answer(asker)], want)
                self.assertEqual(self.moved(c, before), self.jobs(1))
                wait_for(lambda: info(c, 'persistence')[busy] == '0', 60, 'the end of the child')

    def test_a_server_that_stops_does_not_wait_for_the_worker(self):
        for stop in (('SHUTDOWN', 'NOSAVE'), None):
            with self.subTest(stop=stop or 'SIGTERM'):
                s, c, unused = self.loaded(workers=1)
                self.hold(c, s.client(timeout=120), SEARCHED)
                self.halt(s, c, stop)

    def test_the_gate_command_exists_only_in_its_build_and_behind_the_debug_setting(self):
        c = self.server(workers=1).client()
        for words, reason in ((('CLOSE', 0), 'not an integer'), (('CLOSE', 'x'), 'not an integer'), (('CLOSE', 1, 1), 'unknown subcommand'),
                              (('OPEN', 1), 'unknown subcommand'), (('HELD', 1), 'unknown subcommand'), (('AJAR',), 'unknown subcommand')):
            with self.assertRaisesRegex(ServerError, reason):
                self.gate(c, *words)
        with vs.Server(self.audit, workers=1) as other:
            self.assertEqual(other.client().call('DEBUG', 'HELP'), c.call('DEBUG', 'HELP'))
            with self.assertRaisesRegex(ServerError, 'unknown subcommand'):
                self.gate(other.client(), 'HELD')
        with support.Server(self.binary, workers=1, arguments=('--enable-debug-command', 'no')) as closed:
            with self.assertRaisesRegex(ServerError, 'not allowed'):
                self.gate(closed.client(), 'HELD')


class AuditedPairs(search.Pairs):
    pass


class AuditedWriters(search.Writers):
    pass


def build(odin, defines, out):
    flags = DEBUG_BUILD.search((ROOT / 'build.sh').read_text())
    if not flags:
        raise SystemExit('build.sh does not show the flags of its debug build where they were')
    subprocess.run([odin, 'build', 'src', *flags.group(1).split(), '-thread-count:2', *['-define:%s=true' % name for name in defines], '-out:' + str(out)],
                   check=True, cwd=ROOT, timeout=1800)
    return out


def main(argv=None):
    parser = argparse.ArgumentParser(description='Search jobs held inside a query, and search replies on a server that repeats every job on the coordinator, compares every kept value with its document and sorts the documents of every page a numeric index ordered; builds both servers.')
    parser.add_argument('--odin', default=os.environ.get('ODIN') or shutil.which('odin') or str(Path.home() / 'odin/current/odin'))
    parser.add_argument('--seed', type=int, default=0, help='seed of the corpus; printed again when a case fails')
    parser.add_argument('--ports', default=os.environ.get('ESKI_SEARCH_PORTS', ''), help='inclusive port range such as 7100-7199; default: ESKI_SEARCH_PORTS, otherwise any free port')
    parser.add_argument('--case', default='*', help='unittest method glob')
    parser.add_argument('--timeout', type=int, default=1800, help='wall-clock limit of the tests in seconds, without the builds')
    args = parser.parse_args(argv)
    suite = search.chosen((Gate, Held, HeldScoped, AuditedPairs, AuditedWriters), args.case)
    if args.timeout <= 0 or suite.countTestCases() == 0:
        parser.error('a positive timeout and a --case that selects a test are required')
    vs.use_ports(args.ports)
    search.SEED = args.seed
    for tool in ('tools/build_lua.sh', 'tools/build_diagnostics.sh'):
        subprocess.run(['bash', tool, 'release'], check=True, cwd=ROOT, stdout=subprocess.DEVNULL, timeout=600)
    with tempfile.TemporaryDirectory(prefix='eski-search-gate-') as scratch:
        Gate.binary = Held.binary = HeldScoped.binary = build(args.odin, ('ESKI_SEARCH_GATE',), Path(scratch) / 'eski-gate')
        Gate.audit = AuditedPairs.binary = AuditedWriters.binary = build(args.odin, ('SEARCH_JOB_AUDIT', 'SEARCH_LIVENESS_AUDIT'), Path(scratch) / 'eski-audit')
        return search.run(suite, args.timeout)


if __name__ == '__main__':
    raise SystemExit(main())
