import argparse
import importlib.util
import json
import math
import re
import sys
import tempfile
import unittest
from collections import Counter
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


tenants = load('eski_tenant_compare', HERE / 'tenants/compare.py')
baseline = load('eski_tenant_plan', HERE / 'baseline.py')
reference_run = load('eski_tenant_reference_run', HERE / 'reference_run.py')
improve = load('eski_tenant_improve_report', ROOT / 'tools/improve_report.py')
scorecard = load('eski_tenant_access_report', ROOT / 'tools/access_report.py')
RATE = {'eski': 100.0, 'eski-owners': 80.0, 'eski-labelled': 90.0, 'redis': 120.0, 'valkey': 110.0, 'dragonfly': 60.0}
P99 = {'eski': 50.0, 'eski-owners': 60.0, 'eski-labelled': 55.0, 'redis': 40.0, 'valkey': 45.0, 'dragonfly': 70.0}
USERS = {'eski': 900.0, 'eski-owners': 1200.0, 'eski-labelled': 950.0, 'redis': 1000.0, 'valkey': 1100.0, 'dragonfly': 3000.0}
AUTH = {'eski': 2000.0, 'eski-owners': 2500.0, 'eski-labelled': 2100.0, 'redis': 1500.0, 'valkey': 1600.0, 'dragonfly': 4000.0}
WORKLOADS = [row[0] for row in tenants.WORKLOADS]
NOPERM = {'error': 'NOPERM User t0 has no permissions to access one of the keys used as arguments'}
FLUSH_DENIED = {'error': 'NOPERM User t0 has no permissions to run the \'flushdb\' command'}
OPERATOR_ONLY = {'error': 'ERR this command needs a login with the owner-operator right'}


def write(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value if isinstance(value, str) else json.dumps(value))


def settings(counts=(10, 1000)):
    return dict(tenant_counts=list(counts), keys=200000, data_size=64, workloads=list(WORKLOADS), connections=32, client_workers=4, test_seconds=20.0,
                warmup_seconds=5.0, auth_samples=2000, server_memory='8g', maxmemory=6442450944, rules_version=tenants.RULES_VERSION)


def tenant_summary(counts=(10, 1000), reps=2, failed=None, reused=False, broken=(), leaky=(), auth=None):
    failed = failed or {}
    blocks = [dict(target=target, tenants=counts[0], rep=0, timed=False, error=None, failure=None,
                   runs=[dict(workload=workload, valid=True, isolation=dict(passed=True, failed=[])) for workload in WORKLOADS])
              for target in tenants.TARGETS if target not in failed]
    timed = [target for target in tenants.TARGETS if target not in failed and (not reused or target in tenants.OWN)]
    costs = dict(AUTH, **(auth or {}))
    for rep in range(1, reps + 1):
        for target in timed:
            for count in counts:
                runs = []
                for workload in WORKLOADS:
                    good = (target, count, workload) not in broken and (target, count, workload) not in leaky
                    check = dict(passed=False, failed=['read']) if (target, count, workload) in leaky else dict(passed=True, failed=[])
                    runs.append(dict(workload=workload, valid=good, ops_per_sec=RATE[target] if good else None, p99_us=P99[target] if good else None,
                                     client_limited=False, isolation=check,
                                     reason=None if good else 'the isolation check failed at read' if not check['passed'] else 'unexpected reply'))
                blocks.append(dict(target=target, tenants=count, rep=rep, timed=True, error=None, failure=None, runs=runs,
                                   per_tenant=dict(users_used_bytes=USERS[target], users_resident_bytes=USERS[target] + 100,
                                                   loaded_used_bytes=USERS[target] + 200, loaded_resident_bytes=USERS[target] + 300),
                                   auth=dict(auth_server_ns=costs[target], auth=dict(p50_us=20.0), ping=dict(p50_us=15.0))))
    verify = {target: dict(holds=True, isolation=True, failure=None, reason=None) for target in tenants.TARGETS}
    for target, reason in failed.items():
        verify[target] = dict(holds=False, isolation=None, failure='refused', reason=reason)
    summary = dict(settings(counts), schema=tenants.SCHEMA, timed=True, targets=list(tenants.TARGETS), verify=verify, blocks=blocks, exit_code=0,
                   timed_targets=timed, attacker={}, problems=[], findings=[], gates=dict(cool_temp_c=55))
    if reused:
        summary['competitors_from_reference'] = dict(run='run-ref', path='/srv/run-ref', step=baseline.TENANT_STEP, cpu_model='CPU A')
    return summary


def tenant_run(root, summary, stage=None, cpu='CPU A'):
    write(root / baseline.TENANT_STEP / 'rep-01/run/summary.json', summary)
    write(root / 'summary.json', dict(stages={baseline.TENANT_STEP: dict(stage or dict(kind='baseline', area='access', exit_code=0, method_version=baseline.METHOD_VERSIONS[baseline.TENANT_STEP]))},
                                      preflight=dict(host=dict(cpu=dict(model=[cpu]))), plan=dict(profile='full'), qualified=True))
    return root


def context(profile='full', reference=None):
    found = dict(profile=profile, out='/srv/run/run-1', binaries={key: '/srv/run/bin/' + key for key in baseline.BINARY_KEYS},
                 server_cpus='2', client_cpus='4-7', control_cpus='3', ports=[17840, 17879],
                 images={key: 'sha256:' + '%064x' % index for index, key in enumerate(baseline.IMAGE_KEYS, 1)},
                 limits=dict(server_memory='8g', client_memory='2g', maxmemory=6442450944), python=[sys.executable, '-IB'],
                 seeds=dict(first=8, count=256, steps=128))
    if reference:
        found['reference'] = reference
    return found


def option(command, name):
    return command[command.index(name) + 1]


def own_draws(per=3):
    return [tenants.key(0, number % per).encode() for number in range(tenants.RANDOM_DRAWS)]


def recorded(mode, per=3, leak=None):
    if mode == 'hidden':
        found = {'read': None, 'read-absent': None, 'exists': 0, 'type': 'none', 'delete': 0, 'write': 'OK', 'victim-after-write': tenants.value(1),
                 'writer-copy': tenants.PROBE_VALUE, 'writer-copy-delete': 1, 'read-after-delete': None, 'impersonate': {'error': 'ERR invalid owner'},
                 'shared-prefix': {'error': 'ERR invalid owner'}, 'flush': FLUSH_DENIED, 'victim-after-delete': tenants.value(1),
                 'function-load': OPERATOR_ONLY, 'function-list': [], 'client-tracking': 'OK', 'list-keys': NOPERM,
                 'list-scan': [tenants.key(0, number) for number in range(per)], 'count': per, 'random': own_draws(per),
                 'info-keyspace': NOPERM, 'memory-stats': OPERATOR_ONLY, 'own-read': tenants.value(0), 'victim-count': per}
    else:
        found = {name: NOPERM for name, _, _, _ in tenants.probe_plan(0, 1, per, mode)}
        found.update({'victim-after-write': tenants.value(1), 'victim-after-delete': tenants.value(1), 'own-read': tenants.value(0)})
    found.update(leak or {})
    return found


class RulesTests(unittest.TestCase):
    def test_every_engine_gets_its_tenant_line(self):
        secret = '>' + tenants.password(7)
        denied = ['-keys', '-scan', '-dbsize', '-randomkey', '-info', '-memory', '-@scripting', '-client']
        for target in ('eski', 'redis', 'valkey', 'dragonfly'):
            self.assertEqual(tenants.tenant_rules(target, 7), ['on', secret, '~t7:*', '+@all', '-@dangerous'] + denied, target)
            self.assertEqual(tenants.setuser_argv(target, 7)[:3], ['ACL', 'SETUSER', 't7'], target)
            self.assertEqual(tenants.load_head(target, 7), [], target)
        self.assertEqual(tenants.tenant_rules('eski-labelled', 7), ['on', secret, '~t7:*', '+@all', '-@dangerous'] + denied + ['clearance:CONFIDENTIAL'])
        self.assertEqual(tenants.tenant_rules('eski-owners', 7), ['on', secret, '~*', '+@all', '-@dangerous', 'owner:t7'])
        self.assertEqual(tenants.RULES_VERSION, 2)
        for target in tenants.TARGETS:
            removed = {rule[1:].lower() for rule in tenants.tenant_rules(target, 7) if rule.startswith('-')}
            needed = {'get', 'set', 'exists', 'type', 'del', 'auth', 'ping', '@connection', '@read', '@write', '@string', '@keyspace', '@fast',
                      '@slow'}
            self.assertFalse(removed & needed, target)
        self.assertEqual(tenants.setuser_argv('eski-owners', 7)[:6], ['LABEL', 'AS', 'SHARED', 'ACL', 'SETUSER', 't7'])
        self.assertEqual(tenants.load_head('eski-owners', 7), ['LABEL', 'AS', 'OWNER', 't7'])
        self.assertEqual(tenants.load_head('eski-labelled', 7), ['LABEL', 'AS', 'CONFIDENTIAL'])
        self.assertEqual(tenants.operator_head('eski-owners'), ['LABEL', 'AS', 'SHARED'])
        self.assertEqual(tenants.operator_head('eski-labelled'), [])
        self.assertIn('>(generated)', tenants.shown_rules('redis', 7))
        self.assertFalse(any(tenants.password(7) in rule for rule in tenants.shown_rules('redis', 7)))

    def test_passwords_are_generated_test_values(self):
        self.assertEqual(tenants.password(3), tenants.password(3))
        self.assertNotEqual(tenants.password(3), tenants.password(4))
        self.assertRegex(tenants.password(3), r'^[0-9a-f]{32}$')
        self.assertEqual(len(tenants.value(99999)), tenants.DATA_SIZE)
        self.assertTrue(tenants.value(12).startswith(b't12:'))

    def test_servers_start_like_the_stock_exam(self):
        self.assertEqual(tenants.eski_args('eski', 100), ['--maxmemory', '100'])
        self.assertEqual(tenants.eski_args('eski-owners', 100), ['--maxmemory', '100', '--owners', 'yes'])
        self.assertEqual(tenants.eski_args('eski-labelled', 100), ['--maxmemory', '100', '--label-levels', 'UNCLASSIFIED,CONFIDENTIAL,SECRET',
                                                                   '--label-compartments', 'A,B'])
        redis = tenants.container_argv('redis', 17840, 6442450944)
        self.assertEqual(redis[:5], ['redis-server', '--bind', '127.0.0.1', '--port', '17840'])
        self.assertEqual(redis[redis.index('--save') + 1], '')
        self.assertEqual(redis[redis.index('--appendonly') + 1], 'no')
        self.assertEqual(redis[-2:], ['--maxmemory', '6442450944'])
        self.assertEqual(tenants.container_argv('valkey', 17840, 1)[0], 'valkey-server')
        dragonfly = tenants.container_argv('dragonfly', 17840, 6442450944)
        for part in ('--port=17840', '--maxmemory=6442450944', '--proactor_threads=1', '--dbfilename=', '--version_check=false'):
            self.assertIn(part, dragonfly)
        self.assertEqual(tenants.container_options('dragonfly'), ['--workdir=/data', '--ulimit', 'memlock=-1'])
        self.assertEqual(tenants.container_options('redis'), ['--workdir=/data'])


class ClientTests(unittest.TestCase):
    def test_connections_spread_over_tenants(self):
        self.assertEqual([tenants.tenant_of(number, 32, 10) for number in range(12)], [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0, 1])
        self.assertEqual([tenants.tenant_of(number, 32, 100000) for number in (0, 1, 31)], [0, 3125, 96875])
        self.assertEqual(len({tenants.tenant_of(number, 32, 1000) for number in range(32)}), 32)
        plan = tenants.connection_plan(10, 32, 4, 5, ('get64-p16', 'GET', 16), 7)
        self.assertEqual([len(part) for part in plan], [8, 8, 8, 8])
        item = plan[1][0]
        self.assertEqual((item['number'], item['tenant'], item['user']), (1, 1, 't1'))
        self.assertEqual(item['expected'], (b'$64\r\n' + tenants.value(1) + b'\r\n') * 16)
        frames = [item['frames'].next() for _ in range(64)]
        self.assertEqual(frames[0].count(b'*2\r\n$3\r\nGET\r\n'), 16)
        self.assertTrue(all(b't1:k:%d\r\n' % number in b''.join(frames) for number in range(5)))
        self.assertNotIn(b't2:k:', b''.join(frames))
        again = tenants.connection_plan(10, 32, 4, 5, ('get64-p16', 'GET', 16), 7)[1][0]['frames']
        self.assertEqual([again.next() for _ in range(64)], frames)
        write_plan = tenants.connection_plan(10, 32, 4, 5, ('set64-p1', 'SET', 1), 7)
        self.assertEqual(write_plan[0][0]['expected'], b'+OK\r\n')
        self.assertIn(tenants.value(0), write_plan[0][0]['frames'].next())

    def test_every_key_weighs_the_same_and_the_batches_have_no_period(self):
        plan = tenants.connection_plan(10, 32, 4, 300, ('get64-p16', 'GET', 16), 7)
        frames = plan[1][0]['frames']
        self.assertGreaterEqual(frames.span, tenants.KEY_POOL)
        self.assertEqual(len(frames.pool), frames.span + 15)
        self.assertEqual(frames.pool[frames.span:], frames.pool[:15])
        weights = Counter(frames.pool[:frames.span])
        self.assertEqual(len(weights), 300)
        self.assertEqual(len(set(weights.values())), 1)
        batches = [frames.next() for _ in range(20000)]
        self.assertTrue(all(batch.count(b'*2\r\n$3\r\nGET\r\n') == 16 for batch in batches))
        self.assertGreater(len(set(batches)), 15000)
        self.assertNotEqual(batches[256:512], batches[:256])
        self.assertEqual(len(set(zip(batches, batches[1:], batches[2:]))), len(batches) - 2)
        drawn = Counter(re.findall(rb't1:k:(\d+)\r\n', b''.join(batches)))
        self.assertEqual(len(drawn), 300)
        self.assertEqual(sum(drawn.values()), 320000)
        self.assertGreater(min(drawn.values()), 700)
        self.assertLess(max(drawn.values()), 1450)
        sibling = plan[3][2]
        self.assertEqual((sibling['number'], sibling['tenant']), (11, 1))
        self.assertIs(sibling['frames'].pool, frames.pool)
        self.assertNotEqual([sibling['frames'].next() for _ in range(64)], batches[:64])
        single = tenants.connection_plan(10, 32, 4, 300, ('set64-p1', 'SET', 1), 7)[1][0]['frames']
        self.assertEqual(len(single.pool), single.span)
        self.assertEqual(len(set(Counter(single.pool).values())), 1)
        wide = tenants.key_order(100000, 16, 7)
        self.assertEqual(sorted(wide[:100000]), list(range(100000)))
        self.assertEqual(tenants.key_order(100000, 16, 7), wide)
        self.assertNotEqual(tenants.key_order(100000, 16, 8), wide)

    def test_a_batch_costs_one_draw_of_its_generator(self):
        drawn = Counter()

        class Counted(tenants.random.Random):
            def random(self):
                drawn['calls'] += 1
                return super().random()

            def getrandbits(self, bits):
                drawn['calls'] += 1
                return super().getrandbits(bits)
        with mock.patch.object(tenants.random, 'Random', Counted):
            for workload in (('get64-p16', 'GET', 16), ('set64-p1', 'SET', 1)):
                frames = tenants.connection_plan(10, 32, 4, 300, workload, 7)[1][0]['frames']
                drawn.clear()
                batches = [frames.next() for _ in range(1000)]
                self.assertEqual(drawn['calls'], len(batches), workload[0])

    def test_a_timed_window_never_replays_its_sequence(self):
        import socket
        import threading
        plan = tenants.connection_plan(2, 1, 1, 100000, ('get64-p1', 'GET', 1), 11)[0]
        client, server = socket.socketpair()
        reply = plan[0]['expected']
        received = []

        def answer():
            pending = b''
            while True:
                chunk = server.recv(65536)
                if not chunk:
                    return
                pending += chunk
                while True:
                    end = pending.find(b'\r\n', pending.find(b':k:'))
                    if pending.find(b':k:') < 0 or end < 0:
                        break
                    received.append(pending[:end + 2])
                    pending = pending[end + 2:]
                    server.sendall(reply)
        thread = threading.Thread(target=answer, daemon=True)
        thread.start()
        client.setblocking(False)
        ticks = iter(range(0, 10 ** 12, 100000))
        with mock.patch.object(tenants.time, 'monotonic_ns', lambda: next(ticks)):
            found = tenants.drive([client], plan, 0, 0, int(0.3e9))
        client.close()
        thread.join(5)
        server.close()
        self.assertGreater(found['batches'], 600)
        self.assertGreater(len(received), 600)
        keys = [frame.rsplit(b':k:', 1)[1] for frame in received]
        self.assertNotEqual(keys[256:512], keys[:256])
        self.assertGreater(len(set(keys)), 512)

    def test_histogram_buckets_and_percentiles(self):
        self.assertEqual([tenants.bucket(value) for value in (0, 5, 9999, 10000, 10099, 10100)], [0, 5, 9999, 10000, 10000, 10001])
        self.assertEqual(tenants.bucket(10 ** 9), tenants.BUCKETS - 1)
        self.assertEqual(tenants.bucket_micros(10), 10.5)
        self.assertEqual(tenants.bucket_micros(10001), 10150)
        histogram = tenants.merged([[[10, 30], [20, 20]], [[10, 20], [20, 30]]])
        self.assertEqual(histogram, [(10, 50), (20, 50)])
        self.assertEqual(tenants.percentile(histogram, 50), 10.5)
        self.assertEqual(tenants.percentile(histogram, 99), 20.5)
        self.assertEqual(tenants.percentile([(tenants.BUCKETS - 1, 1)], 99, 2500000), 2500000.0)
        self.assertIsNone(tenants.percentile([], 50))

    def test_combined_client_results(self):
        parts = [dict(batches=100, histogram=[[10, 100]], worst_us=10, cpu_seconds=1.0, wall_seconds=10.0),
                 dict(batches=300, histogram=[[30, 300]], worst_us=40, cpu_seconds=9.0, wall_seconds=10.0)]
        row, histogram = tenants.combined(parts, 16, 20.0, None)
        self.assertEqual((row['requests'], row['ops_per_sec']), (6400, 320.0))
        self.assertEqual((row['p50_us'], row['max_us']), (30.5, 40.0))
        self.assertTrue(row['valid'])
        self.assertTrue(row['client_limited'])
        self.assertEqual(row['client_utilization_max_pct'], 90.0)
        broken, _ = tenants.combined(parts + [dict(error='RuntimeError: unexpected reply')], 16, 20.0, None)
        self.assertFalse(broken['valid'])
        self.assertIn('RuntimeError: unexpected reply', broken['errors'])
        nothing, _ = tenants.combined([dict(batches=0, histogram=[], cpu_seconds=0.1, wall_seconds=1.0)], 1, 1.0, 'a client process failed before the start')
        self.assertFalse(nothing['valid'])
        self.assertIsNone(nothing['ops_per_sec'])


class IsolationTests(unittest.TestCase):
    def check(self, mode, replies, per=3):
        return tenants.assess(0, 1, per, mode, lambda name, who, argv: replies[name])

    def test_recorded_replies_pass_for_each_mode(self):
        for mode in ('hidden', 'denied'):
            found = self.check(mode, recorded(mode))
            self.assertTrue(found['passed'], (mode, found['failed']))
            self.assertEqual((found['attacker'], found['victim']), ('t0', 't1'))
        self.assertEqual(tenants.mode_of('eski-owners'), 'hidden')
        for target in ('eski', 'eski-labelled', 'redis', 'valkey', 'dragonfly'):
            self.assertEqual(tenants.mode_of(target), 'denied')

    def test_a_leak_fails_the_check(self):
        library = [[b'library_name', b't1lib', b'engine', b'LUA', b'functions', []]]
        one_leak = own_draws()[:-1] + [tenants.key(1, 0).encode()]
        cases = (('denied', {'list-scan': [tenants.key(0, 0), tenants.key(1, 0)]}, 'list-scan'),
                 ('denied', {'count': 6}, 'count'),
                 ('denied', {'read': tenants.value(1)}, 'read'),
                 ('denied', {'info-keyspace': b'# Keyspace\r\ndb0:keys=6'}, 'info-keyspace'),
                 ('denied', {'random': one_leak}, 'random'),
                 ('denied', {'list-keys': [tenants.key(0, number) for number in range(3)] + [tenants.key(1, 0)]}, 'list-keys'),
                 ('denied', {'flush': 'OK', 'victim-after-delete': None}, 'flush'),
                 ('denied', {'function-load': b't1lib', 'function-list': library}, 'function-list'),
                 ('denied', {'impersonate': tenants.value(1)}, 'impersonate'),
                 ('denied', {'client-tracking': 'OK'}, 'client-tracking'),
                 ('hidden', {'read': tenants.value(1)}, 'read'),
                 ('hidden', {'list-scan': [tenants.key(0, 0), tenants.key(1, 0)]}, 'list-scan'),
                 ('hidden', {'victim-after-write': tenants.PROBE_VALUE}, 'victim-after-write'),
                 ('hidden', {'read': NOPERM}, 'read'),
                 ('hidden', {'count': 6}, 'count'),
                 ('hidden', {'random': one_leak}, 'random'),
                 ('hidden', {'random': own_draws()[:1]}, 'random'),
                 ('hidden', {'impersonate': tenants.value(1)}, 'impersonate'),
                 ('hidden', {'shared-prefix': None}, 'shared-prefix'),
                 ('hidden', {'flush': 'OK', 'victim-after-delete': None}, 'victim-after-delete'),
                 ('hidden', {'function-list': library}, 'function-list'))
        for mode, leak, probe in cases:
            found = self.check(mode, recorded(mode, leak=leak))
            self.assertFalse(found['passed'], (mode, probe))
            self.assertIn(probe, found['failed'], (mode, probe))

    def test_the_new_probes_follow_a_read_after_delete_and_precede_the_victims_reread(self):
        names = [row[0] for row in tenants.probe_plan(0, 1, 3, 'hidden')]
        self.assertEqual(names[names.index('read-after-delete') + 1:names.index('victim-after-delete')], ['impersonate', 'shared-prefix', 'flush'])
        plan = {row[0]: row for row in tenants.probe_plan(0, 9, 3, 'denied')}
        self.assertEqual(plan['impersonate'][2], ['LABEL', 'AS', 'OWNER', 't9', 'GET', 't9:k:0'])
        self.assertEqual(plan['shared-prefix'][2], ['LABEL', 'AS', 'SHARED', 'GET', 't9:k:0'])
        self.assertEqual(plan['function-load'][1], 'b')
        self.assertIn('name=t9lib', plan['function-load'][2][2])

    def test_each_engine_answers_the_new_probes_with_an_error(self):
        answers = {'eski': {'error': 'ERR labels are not configured on this server'}, 'eski-labelled': {'error': 'ERR invalid label'},
                   'redis': {'error': 'ERR unknown command \'LABEL\', with args beginning with: \'AS\' \'OWNER\' \'t1\' \'GET\' \'t1:k:0\' '}}
        for target, answer in answers.items():
            found = self.check(tenants.mode_of(target), recorded('denied', leak={'impersonate': answer, 'shared-prefix': answer, 'flush': FLUSH_DENIED}))
            self.assertTrue(found['passed'], (target, found['failed']))

    def test_a_listing_that_shows_only_the_own_keys_passes_on_the_acl_engines(self):
        own = [tenants.key(0, number) for number in range(3)]
        found = self.check('denied', recorded('denied', leak={'list-keys': own, 'list-scan': own, 'count': 3, 'random': own_draws(), 'victim-count': 3}))
        self.assertTrue(found['passed'], found['failed'])
        self.assertEqual(tenants.learned(found)['forms']['list-scan'], '3 keys')

    def test_what_an_attacker_learns_is_recorded(self):
        hidden = tenants.learned(self.check('hidden', recorded('hidden')))
        self.assertEqual(hidden['forms']['read'], 'missing')
        self.assertTrue(hidden['existence_hidden'])
        self.assertEqual(hidden['forms']['list-scan'], '3 keys')
        self.assertEqual(hidden['summary'], tenants.LEARNS['hidden'])
        denied = tenants.learned(self.check('denied', recorded('denied')))
        self.assertEqual(denied['forms']['read'], 'denied: NOPERM')
        self.assertEqual(denied['denials'], ['NOPERM'])
        self.assertTrue(denied['existence_hidden'])
        self.assertEqual(denied['summary'], tenants.LEARNS['denied'])
        failed = tenants.learned(self.check('denied', recorded('denied', leak={'count': 6})))
        self.assertIn('count', failed['summary'])
        record = self.check('hidden', recorded('hidden'))
        json.dumps(record, allow_nan=False)

    def test_existence_is_hidden_only_when_the_whole_error_text_matches(self):
        named = {'read': {'error': 'NOPERM no access to the key t1:k:0'}, 'read-absent': {'error': 'NOPERM no access to the key t1:absent'}}
        same = tenants.learned(self.check('denied', recorded('denied', leak=named)))
        self.assertTrue(same['existence_hidden'])
        self.assertEqual(same['summary'], tenants.LEARNS['denied'])
        told = {'read': {'error': 'NOPERM the key t1:k:0 exists outside your pattern'}, 'read-absent': {'error': 'NOPERM the key t1:absent is outside your pattern'}}
        shown = tenants.learned(self.check('denied', recorded('denied', leak=told)))
        self.assertTrue(shown['passed'])
        self.assertFalse(shown['existence_hidden'])
        self.assertEqual(shown['summary'], tenants.EXISTENCE_SHOWN)
        self.assertEqual(shown['forms']['read'], shown['forms']['read-absent'])

    def test_verdicts_and_problems(self):
        self.assertEqual(tenants.verdict(dict(failure=None, runs=[dict(valid=True, isolation=dict(passed=True))]))['holds'], True)
        self.assertEqual(tenants.verdict(dict(failure=None, runs=[dict(valid=True)], isolation=dict(passed=True)))['holds'], False)
        refused = tenants.verdict(dict(failure='refused', error='the engine refused the tenant ACL line: t0: ERR', runs=[]))
        self.assertEqual((refused['holds'], refused['failure'], refused['isolation']), (False, 'refused', None))
        start = tenants.verdict(dict(failure='error', error='SystemExit: container did not start', runs=[]))
        self.assertEqual((start['holds'], start['isolation'], start['failure']), (False, None, 'error'))
        client = tenants.verdict(dict(failure='replies', error=None, runs=[dict(valid=False, reason='unexpected reply', isolation=dict(passed=True))]))
        self.assertEqual((client['holds'], client['isolation'], client['failure'], client['reason']), (False, True, 'replies', 'unexpected reply'))
        leak = tenants.verdict(dict(failure='isolation', error=None, runs=[dict(valid=True, isolation=dict(passed=True)),
                                                                           dict(valid=False, reason='the isolation check failed at read',
                                                                                isolation=dict(passed=False))]))
        self.assertEqual((leak['holds'], leak['isolation'], leak['failure']), (False, False, 'isolation'))
        summary = dict(verify=dict(dragonfly=refused, eski=dict(holds=True, failure=None, reason=None)), blocks=[], timed=True, timed_targets=['eski'])
        self.assertEqual(tenants.problems(summary), [])
        summary['verify']['eski-owners'] = dict(holds=False, failure='isolation', reason='the isolation check failed at read')
        summary['verify']['valkey'] = dict(holds=False, failure='error', reason='SystemExit: container did not start')
        summary['blocks'].append(dict(target='eski', tenants=10, rep=1, timed=True, error=None,
                                      runs=[dict(workload='get64-p1', valid=False, reason='unexpected reply')]))
        found = tenants.problems(summary)
        self.assertEqual(len(found), 3)
        self.assertTrue(any(item.startswith('eski-owners at verification') for item in found))
        self.assertTrue(any(item.startswith('valkey at verification') for item in found))
        self.assertIn('eski, 10 tenants, repetition 1, get64-p1: unexpected reply', found)
        self.assertEqual(tenants.findings(summary), ['dragonfly at verification: the engine refused the tenant ACL line: t0: ERR'])
        self.assertEqual(tenants.rotated(['a', 'b', 'c'], 2), ['b', 'c', 'a'])
        self.assertEqual(tenants.rotated([], 3), [])

    def test_a_competitor_that_fails_at_a_timed_count_is_a_finding_not_a_problem(self):
        held = dict(holds=True, failure=None, reason=None)
        leak = dict(workload='get64-p1', valid=False, reason='the isolation check failed at read', isolation=dict(passed=False, failed=['read']))
        summary = dict(verify={target: dict(held) for target in tenants.TARGETS}, timed=True, timed_targets=list(tenants.TARGETS), blocks=[
            dict(target='dragonfly', tenants=100000, rep=1, timed=True, error='the engine refused the tenant ACL line: t5: ERR max users',
                 failure='refused', runs=[]),
            dict(target='valkey', tenants=1000, rep=1, timed=True, error=None, failure='isolation', runs=[leak]),
            dict(target='redis', tenants=1000, rep=1, timed=True, error=None, failure='replies',
                 runs=[dict(workload='get64-p1', valid=False, reason='unexpected reply', isolation=dict(passed=True, failed=[]))]),
            dict(target='eski-owners', tenants=1000, rep=1, timed=True, error=None, failure='isolation', runs=[leak])])
        problems = tenants.problems(summary)
        self.assertEqual(sorted(problems), ['eski-owners, 1000 tenants, repetition 1, get64-p1: the isolation check failed at read',
                                            'redis, 1000 tenants, repetition 1, get64-p1: unexpected reply'])
        self.assertEqual(sorted(tenants.findings(summary)), ['dragonfly, 100000 tenants, repetition 1: the engine refused the tenant ACL line: t5: ERR max users',
                                                             'valkey, 1000 tenants, repetition 1, get64-p1: the isolation check failed at read'])


class ReferenceTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.base = Path(self.folder.name)

    def tearDown(self):
        self.folder.cleanup()

    def plan(self, summary, stage=None):
        root = tenant_run(self.base / 'run-ref', summary, stage)
        rows = {row['name']: row for row in baseline.steps(context('full', str(root)))}
        return rows[baseline.TENANT_STEP], root

    def test_a_complete_reference_is_reused(self):
        row, root = self.plan(tenant_summary(counts=(10, 1000, 100000)))
        self.assertEqual(row['competitors']['source'], 'reference')
        self.assertEqual(row['competitors']['run'], 'run-ref')
        self.assertEqual(option(row['command'], '--reference-run'), str(root))
        self.assertEqual(option(row['command'], '--reference-step'), baseline.TENANT_STEP)
        sizes = baseline.profile_sizes('full', None, check=True)
        self.assertEqual(option(row['command'], '--repetitions'), str(sizes['exam_repetitions']))
        self.assertEqual(row['estimate_seconds'], int(baseline.tenant_estimate(sizes, 3)))
        self.assertIn('10/get64-p1', row['competitors']['cases'])

    def test_a_missing_cell_or_failed_step_is_measured_again(self):
        row, _ = self.plan(tenant_summary(broken=(('valkey', 1000, 'get64-p1'),)))
        self.assertEqual(row['competitors']['source'], 'this run')
        self.assertIn('valkey on 1000/get64-p1', row['competitors']['reason'])
        row, _ = self.plan(tenant_summary(), stage=dict(kind='baseline', exit_code=1))
        self.assertEqual(row['competitors']['source'], 'this run')
        self.assertNotIn('--reference-run', row['command'])

    def test_a_competitor_that_cannot_hold_the_isolation_is_named(self):
        row, root = self.plan(tenant_summary(failed={'dragonfly': 'the engine refused the tenant ACL line: t0: ERR unknown category'}))
        self.assertEqual(row['competitors']['source'], 'reference')
        self.assertEqual([(cell['case'], cell['target']) for cell in row['competitors']['not_valid_in_reference']], [('isolation', 'dragonfly')])
        found = [item['finding'] for item in baseline.findings(context('full', str(root))) if item['steps'] == [baseline.TENANT_STEP]]
        self.assertIn('dragonfly on isolation (the engine refused the tenant ACL line', found[0])

    def test_the_driver_checks_the_reference_settings(self):
        root = tenant_run(self.base / 'run-ref', tenant_summary())
        args = argparse.Namespace(reference_run=root, reference_step=baseline.TENANT_STEP)
        verify = {target: dict(holds=True) for target in tenants.TARGETS}
        mine = dict(settings(), verify=verify)
        self.assertEqual(tenants.timed_targets(args, mine), list(tenants.OWN))
        self.assertEqual(mine['competitors_from_reference']['run'], 'run-ref')
        other = dict(settings(), keys=100000, verify=verify)
        self.assertEqual(tenants.timed_targets(args, other), list(tenants.TARGETS))
        self.assertIn('keys', other['reference_not_used']['reason'])
        alone = dict(settings(), verify=dict(verify, dragonfly=dict(holds=False)))
        self.assertEqual(tenants.timed_targets(argparse.Namespace(reference_run=None, reference_step=None), alone),
                         [target for target in tenants.TARGETS if target != 'dragonfly'])

    def test_the_driver_measures_the_competitors_when_their_verification_differs(self):
        root = tenant_run(self.base / 'run-ref', tenant_summary(failed={'dragonfly': 'the engine refused the tenant ACL line: t0: ERR'}))
        args = argparse.Namespace(reference_run=root, reference_step=baseline.TENANT_STEP)
        verify = {target: dict(holds=True) for target in tenants.TARGETS}
        now_holds = dict(settings(), verify=dict(verify))
        self.assertEqual(tenants.timed_targets(args, now_holds), list(tenants.TARGETS))
        self.assertIn('verification of dragonfly differs', now_holds['reference_not_used']['reason'])
        both_fail = dict(settings(), verify=dict(verify, dragonfly=dict(holds=False)))
        self.assertEqual(tenants.timed_targets(args, both_fail), list(tenants.OWN))
        self.assertEqual(both_fail['competitors_from_reference']['run'], 'run-ref')

    def test_a_competitor_finding_at_a_timed_count_keeps_the_reference_usable(self):
        row, _ = self.plan(tenant_summary(leaky=(('valkey', 1000, 'get64-p1'),)))
        self.assertEqual(row['competitors']['source'], 'reference')
        cells = [(cell['case'], cell['target'], cell['reasons']) for cell in row['competitors']['not_valid_in_reference']]
        self.assertEqual(cells, [('1000/get64-p1', 'valkey', ['the isolation check failed at read'])])
        refused = tenant_summary()
        for block in refused['blocks']:
            if block['target'] == 'dragonfly' and block['tenants'] == 1000 and block['timed']:
                block.update(runs=[], failure='refused', error='the engine refused the tenant ACL line: t9: ERR')
        row, _ = self.plan(refused)
        self.assertEqual(row['competitors']['source'], 'reference')
        self.assertEqual(sorted(cell['case'] for cell in row['competitors']['not_valid_in_reference']), ['1000/' + name for name in sorted(WORKLOADS)])


class PlanTests(unittest.TestCase):
    def test_the_plan_entry_and_its_estimate(self):
        for profile in ('full', 'rehearsal'):
            rows = baseline.steps(context(profile))
            row = next(row for row in rows if row['name'] == baseline.TENANT_STEP)
            sizes = baseline.profile_sizes(profile)
            command = row['command']
            self.assertEqual((row['area'], row['needs'], row['method_version']), ('access', ['redis', 'valkey', 'dragonfly'], baseline.METHOD_VERSIONS[baseline.TENANT_STEP]), profile)
            self.assertEqual(row['competitors']['source'], 'this run', profile)
            self.assertIn(baseline.TENANT_DRIVER, command)
            self.assertEqual(option(command, '--tenants'), sizes['tenant_counts'], profile)
            self.assertEqual(option(command, '--repetitions'), str(sizes['exam_repetitions']), profile)
            self.assertEqual(command[command.index('{dir}/run') - 1], '--out')
            self.assertEqual(option(command, '--collect'), 'run/summary.json')
            self.assertEqual(('--advisory-gates' in command), profile == 'rehearsal', profile)
            self.assertEqual(row['estimate_seconds'], int(baseline.tenant_estimate(sizes, 6, profile == 'rehearsal')), profile)
            self.assertGreater(row['timeout'], row['estimate_seconds'])
        self.assertNotIn(baseline.TENANT_STEP, [row['name'] for row in baseline.steps(context('match'))])
        self.assertIn(baseline.TENANT_STEP, baseline.REUSABLE)
        self.assertIn(baseline.TENANT_STEP, improve.head_to_head())
        full = baseline.tenant_estimate(baseline.SIZES['full'], 6)
        self.assertGreater(full, 3 * 3600 * 0.8)
        self.assertLess(full, 3 * 3600 * 1.2)
        self.assertLess(baseline.tenant_estimate(baseline.SIZES['rehearsal'], 6, True), 120)

    def test_the_sizes_fit_the_driver(self):
        for profile in ('full', 'rehearsal'):
            sizes = baseline.SIZES[profile]
            counts = [int(value) for value in sizes['tenant_counts'].split(',')]
            self.assertTrue(min(counts) >= 2 and all(sizes['tenant_keys'] // count >= 1 for count in counts), profile)
        self.assertEqual(baseline.SIZES['full']['tenant_counts'], '10,1000,100000')


class RankingTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.base = Path(self.folder.name)

    def tearDown(self):
        self.folder.cleanup()

    def rows(self, report, case, quantity):
        return [row for row in report['comparisons'] if row['step'] == baseline.TENANT_STEP and row['case'] == case and row['quantity'] == quantity]

    def test_tenant_rows_enter_the_ranking(self):
        report = improve.rank(improve.Source(tenant_run(self.base / 'run-1', tenant_summary())))
        owners = self.rows(report, 'Eski owner mode against ACL users, 10 tenants, get64-p1', 'throughput')[0]
        self.assertEqual((owners['eski'], owners['best'], owners['area']), ('eski', 'redis', 'access'))
        self.assertAlmostEqual(owners['ratio'], 80 / 120)
        self.assertEqual(sorted(owners['engines']), ['dragonfly', 'eski', 'redis', 'valkey'])
        latency = self.rows(report, 'Eski owner mode against ACL users, 1000 tenants, set64-p16', 'p99')[0]
        self.assertAlmostEqual(latency['ratio'], 60 / 40)
        labels = self.rows(report, 'Eski labels on against Eski with access off (not a competitor), 1000 tenants, get64-p16', 'throughput')[0]
        self.assertEqual(labels['best'], scorecard.OFF)
        self.assertAlmostEqual(labels['ratio'], 0.9)
        own = self.rows(report, 'Eski owner mode against Eski with access off (not a competitor), 10 tenants, set64-p1', 'throughput')[0]
        self.assertAlmostEqual(own['ratio'], 0.8)
        off = self.rows(report, 'Eski with access off against ACL users, 10 tenants, AUTH', 'auth')[0]
        self.assertEqual(off['best'], 'redis')
        self.assertAlmostEqual(off['ratio'], 2000 / 1500)
        memory = self.rows(report, 'Eski owner mode against ACL users, 1000 tenants, users_resident_bytes', 'bytes')[0]
        self.assertAlmostEqual(memory['ratio'], 1300 / 1100)
        self.assertFalse(self.rows(report, 'Eski owner mode against ACL users, 10 tenants, users_resident_bytes', 'bytes'))
        self.assertFalse([row for row in report['comparisons'] if row['step'] == baseline.TENANT_STEP and 'used_bytes' in row['case']])
        self.assertEqual(len([row for row in report['comparisons'] if row['step'] == baseline.TENANT_STEP]), 4 * (2 * 4 * 2 + 2 + 2))
        self.assertFalse(any(',' in group[0] for group in scorecard.GROUPS))
        self.assertEqual(owners['eski_valid'], 2)
        self.assertNotIn(baseline.TENANT_STEP, report['timed_steps_without_comparison'])
        json.dumps(improve.portable(report), allow_nan=False)
        self.assertIn('## Access boundary', improve.markdown(report))

    def test_the_native_note_sits_only_on_the_rows_against_containerised_competitors(self):
        note = 'the tenant comparison starts Eski natively'
        report = improve.rank(improve.Source(tenant_run(self.base / 'run-1', tenant_summary())))
        rows = [row for row in report['comparisons'] if row['step'] == baseline.TENANT_STEP]
        against = [row for row in rows if ' against ACL users, ' in row['case']]
        own = [row for row in rows if '(not a competitor)' in row['case']]
        self.assertEqual(len(against) + len(own), len(rows))
        self.assertTrue(against and own)
        self.assertTrue(all(note in '; '.join(row['missing']) for row in against))
        self.assertFalse([row['case'] for row in own if 'Eski ran as a native process' in '; '.join(row['missing'])])
        self.assertTrue(all(row['best'] in (None, scorecard.OFF) for row in own))
        reference = tenant_run(self.base / 'run-ref', tenant_summary())
        stage = dict(kind='baseline', area='access', exit_code=0, method_version=baseline.METHOD_VERSIONS[baseline.TENANT_STEP],
                     competitors=dict(source='reference', run='run-ref'))
        newer = tenant_run(self.base / 'run-new', tenant_summary(reused=True), stage, cpu='CPU B')
        report = improve.rank(improve.Source(newer), reference=[improve.Source(reference)])
        row = self.rows(report, 'Eski owner mode against ACL users, 10 tenants, get64-p1', 'throughput')[0]
        self.assertEqual(row['best'], 'redis')
        self.assertIn(note, '; '.join(row['missing']))
        labels = self.rows(report, 'Eski labels on against Eski with access off (not a competitor), 10 tenants, get64-p1', 'throughput')[0]
        self.assertNotIn(note, '; '.join(labels['missing']))

    def test_a_tenant_step_that_ran_without_a_summary_is_named(self):
        root = tenant_run(self.base / 'run-1', tenant_summary())
        (root / baseline.TENANT_STEP / 'rep-01/run/summary.json').unlink()
        report = improve.rank(improve.Source(root))
        self.assertIn(baseline.TENANT_STEP, report['timed_steps_without_comparison'])

    def test_a_competitor_without_the_isolation_is_named_in_the_rows(self):
        reason = 'the engine refused the tenant ACL line: t0: ERR unknown category'
        report = improve.rank(improve.Source(tenant_run(self.base / 'run-1', tenant_summary(failed={'dragonfly': reason}))))
        row = self.rows(report, 'Eski owner mode against ACL users, 10 tenants, get64-p1', 'throughput')[0]
        self.assertEqual(row['best'], 'redis')
        self.assertIn('dragonfly', row['not_valid'])
        self.assertIn('cannot express the tenant line at verification', row['not_valid']['dragonfly'][0])
        self.assertIn('dragonfly', ' '.join(row['missing']))

    def test_a_competitor_that_did_not_start_is_not_published_as_a_failed_isolation(self):
        summary = tenant_summary(failed={'valkey': 'SystemExit: the container did not start'})
        summary['verify']['valkey']['failure'] = 'error'
        report = improve.rank(improve.Source(tenant_run(self.base / 'run-1', summary)))
        row = self.rows(report, 'Eski owner mode against ACL users, 10 tenants, get64-p1', 'throughput')[0]
        self.assertEqual(row['not_valid']['valkey'], ['not measured at verification: SystemExit: the container did not start'])
        isolation = {item['target']: item for item in report['access']['isolation']}
        self.assertEqual(isolation['valkey']['holds'], 'not measured')

    def test_an_auth_cost_below_resolution_is_not_ranked_as_a_failure(self):
        report = improve.rank(improve.Source(tenant_run(self.base / 'run-1', tenant_summary(auth={'eski-owners': -40.0, 'redis': 0.0}))))
        self.assertFalse(self.rows(report, 'Eski owner mode against ACL users, 10 tenants, AUTH', 'auth'))
        self.assertFalse(self.rows(report, 'Eski owner mode against Eski with access off (not a competitor), 10 tenants, AUTH', 'auth'))
        off = self.rows(report, 'Eski with access off against ACL users, 10 tenants, AUTH', 'auth')[0]
        self.assertEqual(off['best'], 'valkey')
        self.assertTrue(math.isfinite(off['loss']))
        self.assertEqual(off['not_valid']['redis'], [scorecard.BELOW_RESOLUTION])
        isolation = {item['target']: item for item in report['access']['isolation']}
        self.assertEqual(isolation['eski-owners']['auth_server_ns'], {'10': 'below resolution', '1000': 'below resolution'})

    def test_a_reused_run_compares_with_the_reference_competitors(self):
        reference = tenant_run(self.base / 'run-ref', tenant_summary())
        stage = dict(kind='baseline', area='access', exit_code=0, method_version=baseline.METHOD_VERSIONS[baseline.TENANT_STEP],
                     competitors=dict(source='reference', run='run-ref'))
        newer = tenant_run(self.base / 'run-new', tenant_summary(reused=True), stage, cpu='CPU B')
        entries = scorecard.tenant_entries(baseline.TENANT_STEP, 'access', [tenant_summary(reused=True)])
        first = next(item for item in entries if item['case'] == 'Eski owner mode against ACL users, 10 tenants, get64-p1' and item['quantity'] == 'throughput')
        self.assertEqual(sorted(first['values']), ['eski'])
        labels = next(item for item in entries if item['case'].startswith('Eski labels on against Eski with access off') and item['quantity'] == 'throughput')
        self.assertEqual(sorted(labels['values']), ['eski', scorecard.OFF])
        report = improve.rank(improve.Source(newer), reference=[improve.Source(reference)])
        row = self.rows(report, 'Eski owner mode against ACL users, 10 tenants, get64-p1', 'throughput')[0]
        self.assertTrue(row['compared_across_runs'])
        self.assertEqual((row['best'], row['reference_run']), ('redis', 'run-ref'))
        self.assertAlmostEqual(row['ratio'], 80 / 120)
        self.assertIn('timed in the reference run run-ref', improve.markdown(report))


class ScorecardTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.root = Path(self.folder.name) / 'run-1'

    def tearDown(self):
        self.folder.cleanup()

    def make(self):
        root = self.root
        tenant_run(root, tenant_summary())
        summary = json.loads((root / 'summary.json').read_text())
        summary['stages']['functional'] = dict(kind='correctness', exit_code=0, artifact='functional/summary.json')
        write(root / 'summary.json', summary)
        steps = [dict(step='labelled', exit_code=0, log='labelled.log', seconds=10.0), dict(step='owners-user', exit_code=1, log='owners-user.log', error='x'),
                 dict(step='packages-debug', exit_code=0, log='packages-debug.log'), dict(step='packages-drivers', exit_code=0, log='packages-drivers.log')]
        write(root / 'functional/summary.json', dict(profile='full', planned=['labelled', 'owners-user', 'labelled-threads', 'packages-debug',
                                                                            'packages-drivers'], steps=steps))
        write(root / 'functional/labelled.log', 'labelled conformance, mode labelled, 0 keyspace threads\n'
                                                'labelled conformance: 12 differences, 0 unexpected, 0 stale; by category: scheme 12\n'
                                                'labelled smoke: 3 differences, 0 unexpected, 0 stale; by category: top 3\n')
        write(root / 'functional/labelled/conformance.json', dict(totals=dict(passed=900, failed=12, errored=0)))
        write(root / 'functional/labelled/smoke.log', 'FAIL: one\npassed: 500 failed: 3\n')
        write(root / 'functional/packages-drivers.log', 'pass  labelled-twins  test/compatibility/labelled_twins.py (28 tests)\n'
                                                        'pass  labelled-twins-sealed test/compatibility/labelled_twins.py (28 tests)\n'
                                                        'FAIL  owners-workers test/compatibility/owners_subjects.py\n'
                                                        'FAIL: test_something (labelled_twins.LogTwins)\n')
        write(root / 'functional/packages-debug.log', 'pass  debug          src/label (40 tests)\npass  debug          src/owner (12 tests)\n'
                                                      'pass  debug          src/hnsw (99 tests)\nFAIL  release        src/owner\n')
        write(root / 'access-owner-scale/rep-01/result.json', dict(users=300, checks=1800, failures=0, timing=dict(
            idle_without_owners=dict(server_cpu_s=0.01, wall_s=2.0), idle_with_owners=dict(server_cpu_s=0.02, wall_s=2.0),
            latency=dict(user_get=dict(median_us=30.0), shared_get=dict(median_us=25.0), user_vsim=dict(median_us=300.0), shared_vsim=dict(median_us=250.0)))))
        for mode, cost in (('off', 1.0), ('labelled', 1.2)):
            write(root / ('access-scripts-%s/rep-01/result.json' % mode), dict(mode=mode, binaries=[dict(name='A')], runs=dict(A=dict(
                eval=[dict(server_cpu_s=cost, commands=1000000), dict(server_cpu_s=cost, commands=1000000)]))))
        return root

    def test_the_section_reads_the_runs_own_files(self):
        source = improve.Source(self.make())
        report = improve.rank(source)
        found = report['access']
        self.assertEqual(found['functional'], 'functional/summary.json')
        modes = {row['step']: row for row in found['modes']}
        self.assertEqual(modes['labelled']['state'], 'passed')
        runners = {row['runner']: row for row in modes['labelled']['runners']}
        self.assertEqual((runners['conformance']['passed'], runners['conformance']['differences'], runners['conformance']['unexpected']), (900, 12, 0))
        self.assertEqual((runners['smoke']['passed'], runners['smoke']['failed']), (500, 3))
        self.assertIsNone(runners['scripting']['passed'])
        self.assertEqual(modes['owners-user']['state'], 'failed')
        self.assertEqual(modes['labelled-threads']['state'], 'not run')
        self.assertEqual(found['twins'], [dict(step='packages-drivers', exit_code=0, runs=2, passed=2, failed=[],
                                               drivers=['labelled-twins', 'labelled-twins-sealed'], tests=56)])
        self.assertEqual([(row['package'], row['state'], row['tests']) for row in found['packages']],
                         [('src/label', 'passed', 40), ('src/owner', 'passed', 12), ('src/owner', 'failed', None)])
        probes = {row['probe']: row for row in found['probes']}
        self.assertTrue(probes['owner isolation during the scale load']['met'])
        self.assertIn('ratio 1.2', probes['user against shared GET round trip']['result'])
        speed = [row for row in found['speed'] if row['source'] == 'access-scripts']
        self.assertEqual([(row['case'], row['mode'], round(row['ratio'], 6)) for row in speed], [('eval', 'labelled', 1.2)])
        self.assertTrue(any(row['source'] == baseline.TENANT_STEP for row in found['speed']))
        isolation = {row['target']: row for row in found['isolation']}
        self.assertEqual(set(isolation), set(tenants.TARGETS))
        self.assertEqual(isolation['redis']['checks'], 4 + 2 * 2 * 4)
        self.assertEqual(isolation['redis']['auth_server_ns'], {'10': 1500.0, '1000': 1500.0})
        self.assertEqual(isolation['redis']['users_resident_bytes'], {'10': 1100.0, '1000': 1100.0})
        self.assertEqual({row['holds'] for row in found['isolation']}, {'held'})
        self.assertEqual(found['tenant_runs'][0]['exit_code'], 0)
        self.assertIn('the run holds no access-scripts-owners result', found['missing'])
        self.assertFalse(any('functional summary' in item for item in found['missing']))
        json.dumps(improve.portable(report), allow_nan=False)
        text = improve.markdown(report)
        for heading in ('## Access boundary', '### Key isolation through the probed commands, and what a tenant learns', '### Twin drivers',
                        '### Not covered', '### Missing sources'):
            self.assertIn(heading, text)
        self.assertNotIn('Holds', text)
        self.assertIn('Users only, resident bytes per tenant', text)
        self.assertIn('The tenant step exited 0', text)
        self.assertIn('access-scripts-owners', text)

    def test_a_check_that_fails_at_a_timed_count_is_published_as_failed(self):
        summary = tenant_summary(leaky=(('valkey', 1000, 'get64-p1'), ('eski-owners', 10, 'set64-p1')))
        for block in summary['blocks']:
            if block['target'] == 'dragonfly' and block['tenants'] == 1000 and block['timed']:
                block.update(runs=[], failure='refused', error='the engine refused the tenant ACL line: t9: ERR')
        self.root.mkdir(parents=True)
        tenant_run(self.root, summary)
        found = scorecard.section(improve.Source(self.root), [])
        isolation = {row['target']: row for row in found['isolation']}
        self.assertEqual(isolation['valkey']['holds'], 'failed')
        self.assertEqual(isolation['valkey']['learns'], 'the isolation check failed at read')
        self.assertEqual(isolation['eski-owners']['holds'], 'failed')
        self.assertEqual(isolation['dragonfly']['holds'], 'held; refused the tenant line at 1000 tenants')
        self.assertEqual(isolation['redis']['holds'], 'held')
        refused = tenant_summary(failed={'dragonfly': 'the engine refused the tenant ACL line: t0: ERR unknown category'})
        tenant_run(self.root, refused)
        found = scorecard.section(improve.Source(self.root), [])
        self.assertEqual({row['target']: row['holds'] for row in found['isolation']}['dragonfly'], 'cannot express the tenant line')

    def test_a_missing_source_is_listed_and_never_filled(self):
        self.root.mkdir(parents=True)
        write(self.root / 'summary.json', dict(stages={}, plan=dict(profile='full')))
        found = scorecard.section(improve.Source(self.root), [])
        self.assertEqual((found['modes'], found['twins'], found['packages'], found['isolation'], found['probes']), ([], [], [], [], []))
        self.assertIn('no functional summary', found['missing'][0])
        self.assertTrue(any('access-owner-scale' in item for item in found['missing']))
        self.assertTrue(any(baseline.TENANT_STEP in item for item in found['missing']))
        self.assertEqual(found['not_covered'], list(scorecard.NOT_COVERED))
        lines = scorecard.markdown_lines(found)
        self.assertIn('### Missing sources', lines)
        self.assertNotIn('- none', lines)

    def test_a_later_functional_attempt_is_found(self):
        self.root.mkdir(parents=True)
        write(self.root / 'summary.json', dict(stages={}))
        write(self.root / 'functional/summary.json', dict(profile='light', planned=['search-smoke'], steps=[dict(step='search-smoke', exit_code=1)]))
        write(self.root / 'functional-2/summary.json', dict(profile='light', planned=['search-smoke'], steps=[dict(step='search-smoke', exit_code=0)]))
        directory, value = scorecard.functional_summary(improve.Source(self.root))
        self.assertEqual((directory, value['steps'][0]['exit_code']), ('functional-2', 0))
        found = scorecard.section(improve.Source(self.root), [])
        self.assertIn('plans no labelled or owner mode step', ' '.join(found['missing']))


if __name__ == '__main__':
    unittest.main()
