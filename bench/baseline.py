import importlib.util
import json
import math
import os
import re
from pathlib import Path

AREAS = ('stock', 'memory', 'search-hash', 'search-json', 'full-text', 'vector-search', 'hybrid', 'aggregate', 'mixed',
         'json', 'vector-sets', 'vector-databases', 'persistence', 'change-log', 'access', 'internal', 'simulation', 'trace')
PROFILES = ('full', 'rehearsal', 'match')
CONTEXT_KEYS = ('profile', 'out', 'binaries', 'server_cpus', 'client_cpus', 'control_cpus', 'ports', 'images', 'limits', 'python', 'seeds')
BINARY_KEYS = ('eski', 'eski-debug', 'eski-simulation', 'eski-change-log')
IMAGE_KEYS = ('redis', 'valkey', 'dragonfly', 'memtier', 'redis-search', 'qdrant', 'pgvector')
NAME = re.compile(r'[a-z0-9]+(?:-[a-z0-9]+)*$')
CPU_LIST = re.compile(r'\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*$')
SPEC_ARCHIVE = '.build/downloads/redis-benchmarks-specification-0.3.46.tar.gz'
IMAGE_STEP = 'stock-image'
EARLIER = {'search-workers': 'mixed', 'scoped-log': 'change-log'}
SERVER_IMAGES = 'ESKI_BENCH_SERVER_IMAGES'
SERVER_MEMORY = 'ESKI_BENCH_SERVER_MEMORY'
VECTORDB_STEP = 'vector-databases'
VECTORDB_DRIVER = 'bench/vectordb/compare.py'
VECTORDB_PINS = 'bench/vectordb/pins.json'
VECTORDB_DATA = '.build/vectordb'
VECTORDB_DIM = 1536
VECTORDB_ENGINES = 6
VECTORDB_ESKI_ENGINES = 2
ANN_STEP = 'ann-benchmarks'
ANN_DRIVER = 'bench/ann/run.py'
ANN_PINS = 'bench/ann/pins.json'
ANN_PYTHON = '.build/ann/venv/bin/python'
ANN_CASES = 6
ANN_EF_TOTAL = 2270
PATHS_STEP = 'vector-paths'


def tool_module(name, path):
    spec = importlib.util.spec_from_file_location(name, Path(__file__).resolve().parent / path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def vectordb_module():
    return tool_module('eski_vectordb_dataset', 'vectordb/dataset.py')


def paths_module():
    return tool_module('eski_vector_paths', 'vectorset/paths.py')


def vectordb_downloads():
    module = vectordb_module()
    try:
        return tuple(module.download_rows(module.read_pins()))
    except (OSError, ValueError, KeyError, TypeError):
        return ()


def ann_pins():
    return json.loads((Path(__file__).resolve().parent / 'ann/pins.json').read_text())


def ann_downloads():
    pins = ann_pins()
    return tuple(dict(name=row['title'], steps=(ANN_STEP,), path='.build/downloads/' + row['local'], url=row['url'], sha256=row['sha256'])
                 for row in [pins['harness'], *pins['datasets'].values()])


DOWNLOADS = (
    dict(name='Redis benchmarks specification v0.3.46', steps=('stock-spec',), path=SPEC_ARCHIVE,
         url='https://github.com/redis/redis-benchmarks-specification/archive/refs/tags/v0.3.46.tar.gz',
         sha256='763f7dd9d453050c0cebe174437e244eeaf9a185e64de18f70bad20ed07e0ca0'),
) + vectordb_downloads() + ann_downloads()
RUNNER = 'bench/baseline_run.py'
RESERVED = ('functional', 'virtual', 'native', 'change-log-probe', 'search-json-probe', 'lua-build', 'diagnostics-build', 'release-build',
            'debug-build', 'simulation-build', 'change-log-build', 'bundle', 'bin', 'inputs', 'summary', 'rented-run', 'SHA256SUMS')
RESERVED_PREFIXES = ('functional', 'bundle', 'rented-run')

UNCOVERED_AREAS = {}
MULTICORE_LEVELS = (2, 4)
MULTICORE_CLIENT_CAP = 4
MATCH_REFERENCE = 'bench/match_reference.json'
MATCH_REPETITIONS = (2, 4)
MATCH_REPEATED = ('exam_repetitions', 'multicore_repetitions', 'spec_repetitions', 'search_repetitions', 'json_rounds', 'vset_repetitions',
                  'engine_repetitions', 'vdb_repetitions')
MATCH_STEPS = ('stock-image', 'stock-exam', 'stock-multicore-2', 'stock-multicore-4', 'stock-spec', 'stock-fill', 'search-hash',
               'search-json-fields', 'full-text', 'vector-search', 'hybrid', 'aggregate', 'json-commands', 'search-json', 'search-by-design',
               'vector-sets', ANN_STEP, VECTORDB_STEP, 'persistence-engines', 'internal-store', 'internal-hash-resize', 'internal-set-resize',
               'internal-zset-resize', 'internal-sort')
CALIBRATION_STEP = 'match-calibration'
CHECK_STOCK_REPETITIONS = 2
METHOD_VERSIONS = {'stock-exam': 2, 'stock-multicore-2': 3, 'stock-multicore-4': 3, 'stock-spec': 2, 'stock-fill': 2, 'search-hash': 3,
                   'search-json-fields': 3, 'full-text': 3, 'vector-search': 3, 'hybrid': 3, 'aggregate': 3, 'json-commands': 4,
                   'search-by-design': 3, 'search-json': 2, 'vector-sets': 3, VECTORDB_STEP: 2, 'persistence-engines': 3}
REUSABLE = tuple(METHOD_VERSIONS)
READER = {}
ALTERNATED = ('search_repetitions', 'vset_repetitions', 'vdb_repetitions')

UNCOVERED = {
    'stock: multicore at one server thread': 'Level one of the multicore comparison is stock-exam itself: one server CPU, Eski without '
                                             'keyspace threads and every competitor with one thread on the same four client CPUs.',
    'stock: compute threads in the stock workloads': 'Eski\'s compute threads serve LCS, vector set searches and FT searches, which no stock '
                                                     'workload sends; vector-sets-threads and search-mixed measure them.',
    'search: FT.SPELLCHECK, FT.SUG*, FT.SYN*, phonetic matching, SVS-VAMANA': 'Eski does not implement them, so there is nothing to compare.',
    'search: FT.PROFILE, highlighting and summaries, DIALECT 4 paging as reply comparisons': 'Their replies differ from the reference by '
                                                                                            'design (docs/search.md); search-by-design times them and checks '
                                                                                            'only what must still match: the same keys and counts.',
    'access: labelled-mode A/B against an older tree': 'bench/ab.py --extra-a/--extra-b compares two binaries; the run has one qualified binary, '
                                                       'so the labelled and owner costs come from access-* steps that run both modes in one binary.',
    'internal: bench/disasm.py': 'It compares the instructions of two binaries and needs no host; it runs on the workstation.',
    'internal: bench/pts.sh, bench/vectorset_load.py': 'pts.sh needs the Phoronix suite and network access; vectorset_load.py is the older form of '
                                                       'graph_load.py, which the graph-load step runs.',
    'internal: bench/scripts/digest.py': 'It is a correctness comparison of two binaries, not a measurement.',
    'trace: simulation': 'The simulation worker is a separate test binary, not the server; its rate is measured by simulation-rate.',
    'vector-databases: filtered nearest-neighbour queries': 'The search index, vector sets, Qdrant and pgvector filter by different algorithms '
                                                            '(a brute-force pass or graph batches, a filter during the walk with an effort cap, a '
                                                            'payload index inside the graph, a filter after the index scan), so one recall target '
                                                            'would compare algorithms rather than engines.',
    'vector-databases: Milvus, Weaviate, Chroma and a second dataset': 'Not asked for now; another engine needs its image pinned in '
                                                                       'bench/vectordb/pins.json, a client for its protocol and an engine class in '
                                                                       'bench/vectordb/compare.py, and a second dataset needs its own pins and '
                                                                       'about an hour more of the step.',
    'vector-databases: more than one server CPU and the full million vectors': 'Every engine has the run\'s server CPUs, one on the planned '
                                                                               'host, so the step measures single-core efficiency; Qdrant and '
                                                                               'PostgreSQL run several threads or processes and are built to use '
                                                                               'more cores, so their multi-core throughput is not shown. 100,000 '
                                                                               'of the 1,000,000 vectors of the set are used, clients are '
                                                                               'closed-loop on a static index, queries are unfiltered, and Qdrant '
                                                                               'is driven over REST, not gRPC.',
}

SIZES = {
    'full': dict(
        exam_repetitions=4, exam_test_seconds=60, exam_warmup_seconds=10, exam_keys=100000, exam_idle_watch=600, exam_case_overhead=45,
        exam_workloads=8, spec_repetitions=2, spec_test_seconds=30, spec_case_limit=1, spec_groups=14, spec_max_groups=0,
        fill_keys=10000000, fill_seconds_per_engine=120,
        search_documents=20000, search_requests=5000, search_warmup=500, search_repetitions=4, search_connections=8,
        json_documents=16000, json_requests=10000, json_warmup=500, json_rounds=4,
        vset_elements=50000, vset_dim=128, vset_queries=4000, vset_repetitions=4, vset_connections=8,
        vdb_vectors=100000, vdb_queries=1000, vdb_passes=2, vdb_warmup=100, vdb_ef='10,16,24,32,48,64,96,128,192,256,384,512,768,1000',
        vdb_repetitions=2, vdb_connections=8, vdb_exact=20, vdb_rest=30, vdb_gate_wait=600, vdb_gate_stable=10, vdb_build_timeout=3600,
        threads_size='full', threads_list='0,1,2,4', threads_repetitions=3,
        graph_elements=100000, graph_rounds=4, graph_repetitions=2,
        paths_elements=8000, paths_dim=768, paths_queries=100, paths_rounds=3, paths_seconds=2,
        append_writes=200000, append_repetitions=4, latency_samples=20000, mirror_rounds=4, mirror_writes=100000,
        save_partitions=2000, save_keys=40, save_elements=20, save_repetitions=3,
        engine_keys=1000000, engine_writes=200000, engine_repetitions=4,
        owners_size='full', forms_users=30000, forms_rounds=4, bytes_users=100000, script_commands=200000, script_rounds=4,
        vset_owners='300000 50000 4000', store_keys=200000, store_reps=5, store_rounds=8,
        resize_sizes='98304,786432', resize_rounds=8, sort_seconds=10, sort_rounds=5,
        floor_rounds=8, floor_seconds=20, floor_warmup=5, floor_workloads=7,
        simulation_repetitions=3, trace_seconds=30, trace_scale=1, multicore_repetitions=4, calibration_repetitions=3,
        fixed_rate_repetitions=2, fixed_rate_seconds=20, fixed_rate_warmup=5, fixed_rate_workloads=8, multicore_fixed_rate_repetitions=2,
        search_sustained_seconds=60, mixed_documents=50000, mixed_requests=300, mixed_seconds=20, mixed_warmup=3, mixed_page_seconds=5, mixed_repetitions=3,
        ann_runs=3, ann_repetitions=2,
        ship_writes=1000000, ship_rates='2000,20000', ship_seconds=30, ship_repetitions=3, ship_loss_rounds=5, ship_loss_seconds=5,
        retrieval_shared=5000, retrieval_users=100, retrieval_levels='0,10000,100000', retrieval_requests=400, retrieval_seconds=20, retrieval_repetitions=3),
    'rehearsal': dict(
        exam_repetitions=1, exam_test_seconds=2, exam_warmup_seconds=1, exam_keys=2000, exam_idle_watch=3, exam_case_overhead=8,
        exam_workloads=2, spec_repetitions=1, spec_test_seconds=2, spec_case_limit=1, spec_groups=2, spec_max_groups=2,
        fill_keys=20000, fill_seconds_per_engine=10,
        search_documents=96, search_requests=60, search_warmup=8, search_repetitions=2, search_connections=2,
        json_documents=64, json_requests=100, json_warmup=10, json_rounds=2,
        vset_elements=300, vset_dim=16, vset_queries=40, vset_repetitions=2, vset_connections=2,
        vdb_vectors=5000, vdb_queries=100, vdb_passes=2, vdb_warmup=10, vdb_ef='10,32,128', vdb_repetitions=1,
        vdb_connections=2, vdb_exact=5, vdb_rest=1, vdb_gate_wait=5, vdb_gate_stable=1, vdb_build_timeout=600,
        threads_size='smoke', threads_list='0,2', threads_repetitions=1,
        graph_elements=500, graph_rounds=2, graph_repetitions=1,
        paths_elements=3000, paths_dim=64, paths_queries=10, paths_rounds=3, paths_seconds=0.25,
        append_writes=200, append_repetitions=2, latency_samples=50, mirror_rounds=2, mirror_writes=200,
        save_partitions=3, save_keys=40, save_elements=12, save_repetitions=1,
        engine_keys=2000, engine_writes=300, engine_repetitions=2,
        owners_size='smoke', forms_users=300, forms_rounds=1, bytes_users=300, script_commands=500, script_rounds=1,
        vset_owners='300 600 50', store_keys=2000, store_reps=2, store_rounds=2,
        resize_sizes='98304', resize_rounds=1, sort_seconds=1, sort_rounds=1,
        floor_rounds=2, floor_seconds=2, floor_warmup=1, floor_workloads=2,
        simulation_repetitions=2, trace_seconds=5, trace_scale=0, multicore_repetitions=1, calibration_repetitions=1,
        fixed_rate_repetitions=1, fixed_rate_seconds=1, fixed_rate_warmup=1, fixed_rate_workloads=1, multicore_fixed_rate_repetitions=0,
        search_sustained_seconds=1, mixed_documents=1500, mixed_requests=30, mixed_seconds=1, mixed_warmup=1, mixed_page_seconds=0.2, mixed_repetitions=1,
        ann_runs=1, ann_repetitions=1,
        ship_writes=2000, ship_rates='500', ship_seconds=1, ship_repetitions=1, ship_loss_rounds=1, ship_loss_seconds=0.5,
        retrieval_shared=300, retrieval_users=10, retrieval_levels='0,200,1000', retrieval_requests=40, retrieval_seconds=1, retrieval_repetitions=1),
}

PLANNING = dict(server_start=2, container_start=3, odin_package_build=60, odin_tree_build=150, search_request=0.002, json_request=0.0005,
                vset_request=0.001, load_per_document=0.0001, vadd_per_element=0.0005, write=0.00002, fsync_write=0.002, case_overhead=13,
                simulation_worker_step=0.00015, perf_report=15, image_build=30, vdb_build_per_vector=0.003, vdb_query_per_ef=0.00001,
                vdb_exact_per_vector=0.0000003, vdb_encode_per_value=0.0000002, vdb_engine_start=8, vdb_dataset_check=30, ann_insertion_factor=2.25, ann_query_per_ef=0.000004, ann_overhead=100, ann_verify=60)
SUSTAINED_AREAS = ('json',)
FIXED_RATES = 2
SUSTAINED_OVERHEAD = 2
SUSTAINED_SUMMARY_SHARE = 0.15
SUSTAINED_PLAN_SHARE = 1.0
FLOOR_WORKLOADS = ('get64-p1-r3k', 'get64-p16-max', 'set64-p1-r3k', 'get64-p16-r20k', 'set64-p16-r20k', 'ping-p16-r20k', 'get64-p1-r1k')
TRACE_TARGETS = ('stock', 'search', 'json', 'vector-sets', 'persistence', 'change-log', 'access')
TENANT_STEP = 'access-tenants'
TENANT_DRIVER = 'bench/tenants/compare.py'
TENANT_ENGINES = (3, 3)
TENANT_WORKLOADS = 4
TENANT_PLANNING = dict(acl_user=0.0001, round_trip=0.0001, isolation_check=0.5, rest=30, check_seconds=0.3)
METHOD_VERSIONS[TENANT_STEP] = 3
REUSABLE += (TENANT_STEP,)
SIZES['full'].update(tenant_counts='10,1000,100000', tenant_keys=200000, tenant_test_seconds=20, tenant_warmup_seconds=5, tenant_auth_samples=2000)
SIZES['rehearsal'].update(tenant_counts='4', tenant_keys=64, tenant_test_seconds=0.5, tenant_warmup_seconds=0, tenant_auth_samples=20)
UNCOVERED['access: every tenant active at once'] = ('access-tenants drives 32 connections, one tenant each at most, so at 1,000 and 100,000 tenants '
                                                    'the others hold users and keys but send nothing; serving every tenant in turn would authenticate '
                                                    'connections again, whose cost the step measures as the AUTH cost instead.')


def tenant_estimate(s, engines, advisory=False):
    counts = [int(value) for value in s['tenant_counts'].split(',')]
    rest = 0 if advisory else TENANT_PLANNING['rest']

    def block(count, seconds):
        return (PLANNING['container_start'] + count * TENANT_PLANNING['acl_user'] + s['tenant_keys'] * PLANNING['write']
                + TENANT_WORKLOADS * (seconds + TENANT_PLANNING['isolation_check']))

    verify = sum(TENANT_ENGINES) * block(min(counts), TENANT_PLANNING['check_seconds'])
    timed = sum(rest + block(count, s['tenant_warmup_seconds'] + s['tenant_test_seconds']) + 2 * s['tenant_auth_samples'] * TENANT_PLANNING['round_trip']
                for count in counts)
    return verify + s['exam_repetitions'] * engines * timed


def validate(context):
    missing = [key for key in CONTEXT_KEYS if key not in context]
    if missing:
        raise ValueError('context lacks ' + ', '.join(missing))
    if context['profile'] not in PROFILES:
        raise ValueError('profile must be full, rehearsal or match')
    reference = context.get('reference')
    if reference not in (None, '') and not (isinstance(reference, str) and reference.startswith('/')) and not (
            isinstance(reference, (list, tuple)) and all(isinstance(path, str) and path.startswith('/') for path in reference)):
        raise ValueError('reference must be an absolute path to a run directory or its main bundle, or a list of such paths in the order '
                         'they are consulted')
    spare = context.get('spare_cpus')
    if spare not in (None, '') and (not isinstance(spare, str) or not CPU_LIST.match(spare)):
        raise ValueError('spare_cpus must be a Linux CPU list')
    if not isinstance(context.get('stock_native', False), bool):
        raise ValueError('stock_native must be true or false')
    if not isinstance(context.get('require_vector_paths', False), bool):
        raise ValueError('require_vector_paths must be true or false')
    candidate = context.get('candidate')
    if candidate not in (None, '') and not (isinstance(candidate, str) and candidate.startswith('/')):
        raise ValueError('candidate must be an absolute path')
    earlier = context.get('earlier') or {}
    if not isinstance(earlier, dict) or set(earlier) - set(EARLIER) or not all(isinstance(path, str) and path.startswith('/') for path in earlier.values()):
        raise ValueError('earlier must give the absolute path of an engine for some of ' + ', '.join(EARLIER))
    if not isinstance(context['out'], str) or not context['out'].startswith('/'):
        raise ValueError('out must be an absolute path')
    for key in BINARY_KEYS:
        if not isinstance(context['binaries'].get(key), str) or not context['binaries'][key].startswith('/'):
            raise ValueError('binaries.%s must be an absolute path' % key)
    for key in IMAGE_KEYS:
        if not isinstance(context['images'].get(key), str):
            raise ValueError('images.%s must be a string, empty when preflight could not resolve it' % key)
    roles = {}
    for key in ('server_cpus', 'client_cpus', 'control_cpus'):
        if not isinstance(context[key], str) or not CPU_LIST.match(context[key]):
            raise ValueError('%s must be a Linux CPU list' % key)
        roles[key] = cpu_set(context[key])
    if roles['server_cpus'] & roles['client_cpus'] or roles['control_cpus'] & (roles['server_cpus'] | roles['client_cpus']):
        raise ValueError('server_cpus, client_cpus and control_cpus must be disjoint')
    if spare and cpu_set(spare) & (roles['server_cpus'] | roles['client_cpus'] | roles['control_cpus']):
        raise ValueError('spare_cpus must lie outside the server, client and control CPUs')
    first, last = context['ports']
    if not (isinstance(first, int) and isinstance(last, int) and 1024 <= first and last - first + 1 >= 40 and last <= 65535):
        raise ValueError('ports must name forty consecutive ports')
    for key in ('server_memory', 'client_memory', 'maxmemory'):
        if key not in context['limits']:
            raise ValueError('limits.%s is required' % key)
    for key in ('first', 'count', 'steps'):
        if not isinstance(context['seeds'].get(key), int):
            raise ValueError('seeds.%s must be an integer' % key)
    if not context['python'] or not all(isinstance(part, str) for part in context['python']):
        raise ValueError('python must be an argv prefix')
    return context


def first_cpu(cpus):
    return re.split(r'[,-]', cpus)[0]


def cpu_set(cpus):
    found = set()
    for part in cpus.split(','):
        low, _, high = part.partition('-')
        found.update(range(int(low), int(high or low) + 1))
    return found


def cpu_count(cpus):
    return len(cpu_set(cpus))


def multicore_roles(server_cpus, client_cpus, level, spare_cpus=''):
    server = sorted(cpu_set(server_cpus))
    pool = server + [cpu for cpu in sorted(cpu_set(client_cpus)) if cpu not in server]
    pool += [cpu for cpu in sorted(cpu_set(spare_cpus)) if cpu not in pool] if spare_cpus else []
    spare = len(pool) - level
    if spare < level:
        return None, ('%d server threads need %d server CPUs and at least as many client CPUs, %d role CPUs in all, beside the controller; '
                      'the server, client and spare roles give %d (%s, %s and %s), so this level cannot be fair here and is not planned'
                      % (level, level, 2 * level, len(pool), server_cpus, client_cpus, spare_cpus or 'none'))
    return dict(server=pool[:level], client=pool[level:level + min(MULTICORE_CLIENT_CAP, spare)]), None


def eski_keyspace_workers(level):
    return level - 1


RETRIEVAL_STEP = 'access-retrieval'
RETRIEVAL_DRIVER = 'bench/tenants/retrieval.py'
RETRIEVAL_ENGINES = 3
RETRIEVAL_WINDOWS = 3
RETRIEVAL_WARMUP = 3
SHIP_CONFIGS = 5
SHIP_CLIENT_CPUS = 4
MIXED_ENGINES = {'off': (3, 2), 'labelled': (3, 0), 'owners': (3, 0)}
MIXED_WINDOWS = 4
MIXED_QUICK_KEYS = 100000
MIXED_PAGE_KINDS = 4


def retrieval_estimate(s):
    levels = [int(level) for level in s['retrieval_levels'].split(',')]
    documents = s['retrieval_shared'] + 20 * s['retrieval_users'] + levels[-1]
    window = s['retrieval_seconds'] + RETRIEVAL_WARMUP + 1
    loads = documents * (2 * PLANNING['load_per_document'] + PLANNING['vadd_per_element']) + 2 * PLANNING['container_start']
    windows = 2 * len(levels) * window * (1 + s['retrieval_repetitions'] * RETRIEVAL_WINDOWS)
    return RETRIEVAL_ENGINES * ((1 + s['retrieval_repetitions']) * loads + windows)


def ship_estimate(s):
    start = 2 * PLANNING['container_start']
    fill = s['ship_writes'] * (PLANNING['fsync_write'] / 100 + PLANNING['write'])
    followed = 3 * start + 3 * fill + 2 * len(s['ship_rates'].split(',')) * (s['ship_seconds'] + 3)
    return SHIP_CONFIGS * (s['ship_repetitions'] * followed + s['ship_loss_rounds'] * (start + 2 * s['ship_loss_seconds']))


def mixed_estimate(s, before):
    cases = sum(own - (not before) + other for own, other in MIXED_ENGINES.values())
    load = PLANNING['container_start'] + 1.5 * s['mixed_documents'] * PLANNING['load_per_document'] + MIXED_QUICK_KEYS * PLANNING['write']
    replies = 2 * s['mixed_requests'] * PLANNING['search_request'] * 10
    window = s['mixed_warmup'] + s['mixed_seconds'] + 2
    timed = load + MIXED_WINDOWS * window + MIXED_PAGE_KINDS * s['mixed_page_seconds']
    return cases * (2 * load + replies + window + s['mixed_repetitions'] * timed)


def paths_work(s):
    module = paths_module()
    listed = module.cases(s['paths_dim'])
    return dict(variants=len(module.VARIANTS), kinds=len(set(module.VARIANTS.values())), cases=len(listed), graphs=len(module.builds()),
                verified=sum(len(module.EFS) if case['graph'] else 1 for case in listed))


def paths_estimate(s):
    work = paths_work(s)
    query = PLANNING['vset_request'] * (1 + s['paths_elements'] * s['paths_dim'] / 4e6)
    load = PLANNING['container_start'] + s['paths_elements'] * (work['graphs'] * PLANNING['vadd_per_element'] * (1 + s['paths_dim'] / 256) + 20 * PLANNING['load_per_document'])
    checked = work['kinds'] * (load + work['verified'] * s['paths_queries'] * query)
    return checked + s['paths_rounds'] * work['variants'] * (load + work['cases'] * (s['paths_seconds'] + 2 * s['paths_queries'] * query))


def fixed_rate_estimate(s, engines, repetitions):
    workloads = min(s['fixed_rate_workloads'], s['exam_workloads'])
    return workloads * repetitions * engines * (FIXED_RATES * s['fixed_rate_seconds'] + s['fixed_rate_warmup'] + s['exam_case_overhead'])


def vectordb_estimate(s, engines, dim=VECTORDB_DIM):
    scale = dim / 1536
    efs = [int(value) for value in s['vdb_ef'].split(',')]
    per_setting = s['vdb_queries'] * s['vdb_passes'] + s['vdb_warmup']
    sweep = 2 * sum(per_setting * ef for ef in efs) * scale * PLANNING['vdb_query_per_ef']
    warm = s['vdb_queries'] * max(efs) * scale * PLANNING['vdb_query_per_ef']
    build = s['vdb_vectors'] * scale * PLANNING['vdb_build_per_vector']
    exact = s['vdb_exact'] * s['vdb_vectors'] * scale * PLANNING['vdb_exact_per_vector']
    case = s['vdb_rest'] + s['vdb_gate_stable'] + PLANNING['vdb_engine_start'] + build + exact + warm + sweep
    encode = s['vdb_vectors'] * dim * PLANNING['vdb_encode_per_value'] if engines > VECTORDB_ESKI_ENGINES else 0
    return PLANNING['vdb_dataset_check'] + s['vdb_repetitions'] * (engines * case + encode)


def ann_estimate(s, verify):
    if verify:
        return PLANNING['ann_verify']
    case = sum(row['rows'] * row['dim'] / 128 * PLANNING['vadd_per_element'] * PLANNING['ann_insertion_factor']
               + s['ann_runs'] * row['queries'] * ANN_EF_TOTAL * PLANNING['ann_query_per_ef'] + PLANNING['ann_overhead'] for row in ann_pins()['datasets'].values())
    return ANN_CASES * s['ann_repetitions'] * case


def shared_reader():
    if 'reader' not in READER:
        spec = importlib.util.spec_from_file_location('eski_reference_run', Path(__file__).resolve().parent / 'reference_run.py')
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        READER['reader'] = module
    return READER['reader']


def reference_paths(context):
    value = context.get('reference')
    if value in (None, ''):
        return []
    return [value] if isinstance(value, str) else list(value)


def reference_of(path):
    reader = shared_reader()
    try:
        source = reader.opened(path)
    except Exception as error:
        return None, None, 'the reference %s cannot be read: %s' % (path, error)
    try:
        record = reader.reference_record(source)['reference']
    except Exception:
        record = None
    return source, record, None


def check_repetitions(record):
    floor = (record or {}).get('noise_floor')
    if isinstance(floor, (int, float)) and not isinstance(floor, bool) and math.isfinite(floor) and floor > 0:
        return match_repetitions(record)
    return CHECK_STOCK_REPETITIONS


def match_reference(path=None):
    try:
        value = json.loads(Path(path or Path(__file__).resolve().parent / 'match_reference.json').read_text())
    except (OSError, ValueError):
        return None
    reference = value.get('reference') if isinstance(value, dict) else None
    return reference if isinstance(reference, dict) else None


def match_repetitions(reference):
    floor = (reference or {}).get('noise_floor')
    spread = (reference or {}).get('repetition_spread')
    low, high = MATCH_REPETITIONS
    if not all(isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) for value in (floor, spread)) or floor <= 0 or spread < 0:
        return high
    return max(low, min(high, math.ceil((spread / floor) ** 2)))


def profile_sizes(profile, reference=None, check=False):
    if profile == 'rehearsal' or (profile == 'full' and not check):
        return dict(SIZES[profile])
    sizes = dict(SIZES['full'])
    repetitions = match_repetitions(reference)
    for key in MATCH_REPEATED:
        sizes[key] = min(sizes[key], repetitions) if key == 'spec_repetitions' else repetitions
    if check:
        stock = check_repetitions(reference)
        sizes.update(exam_repetitions=stock, multicore_repetitions=stock)
    for key in ALTERNATED:
        sizes[key] = min(MATCH_REPETITIONS[1], sizes[key] + sizes[key] % 2)
    return sizes


class Plan:
    def __init__(self, context):
        self.c = validate(context)
        self.reference_paths = reference_paths(context)
        self.references = []
        for path in self.reference_paths:
            source, record, error = reference_of(path)
            self.references.append(dict(path=path, source=source, record=record, error=error,
                                        run=source.name if source is not None else Path(path).name))
        self.holdings = {step: self.holding(step) for step in REUSABLE} if self.references else {}
        unreadable = [ref for ref in self.references if ref['error']]
        self.reference_error = '; '.join(ref['error'] for ref in unreadable) if unreadable and len(unreadable) == len(self.references) else None
        self.calibration_reference = self.calibration_choice()
        if self.references:
            self.reference = (self.calibration_reference or {}).get('record')
        else:
            self.reference = match_reference() if context['profile'] == 'match' else None
        self.s = profile_sizes(context['profile'], self.reference, check=bool(self.references))
        self.spare = context.get('spare_cpus') or ''
        self.native = bool(context.get('stock_native'))
        self.tool_profile = 'rehearsal' if context['profile'] == 'rehearsal' else 'full'
        self.py = list(context['python'])
        self.out = context['out'].rstrip('/')
        self.eski_image = '%s/%s/result.json' % (self.out, IMAGE_STEP)
        self.port = context['ports'][0]
        self.server = context['server_cpus']
        self.client = context['client_cpus']
        self.control = context['control_cpus']
        self.bin = context['binaries']
        self.earlier = {name: 'earlier-' + name for name in EARLIER if (context.get('earlier') or {}).get(name)}
        self.images = context['images']
        self.rows = []

    def add(self, name, area, command, timeout, estimate, needs=(), artifact=None):
        environment = {}
        if name != IMAGE_STEP and self.bin['eski'] in command:
            images = [self.eski_image] + ['%s/%s/result.json' % (self.out, step) for step in self.earlier.values() if self.earlier_binary(step) in command]
            environment = {SERVER_IMAGES: os.pathsep.join(images), SERVER_MEMORY: self.c['limits']['server_memory']}
        row = dict(name=name, area=area, command=[str(part) for part in command], artifact=artifact or name + '/result.json',
                   timeout=int(timeout), environment=environment, needs=list(needs), estimate_seconds=int(estimate))
        if name in METHOD_VERSIONS:
            row['method_version'] = METHOD_VERSIONS[name]
            row['competitors'] = self.competitors(name)
        self.rows.append(row)

    def earlier_binary(self, step):
        return '%s/%s/eski' % (self.out, step)

    def earlier_images(self):
        build = PLANNING['image_build']
        for name, step in self.earlier.items():
            self.add(step, EARLIER[name], [*self.py, 'bench/stock_image.py', '--profile', self.tool_profile, '--out', '%s/%s' % (self.out, step),
                                           '--earlier', self.c['earlier'][name]], max(900, 4 * build), build)

    def mixed(self):
        s = self.s
        roles, _ = multicore_roles(self.server, self.client, 2, self.spare)
        if roles is None:
            return
        server, client = (','.join(map(str, roles[key])) for key in ('server', 'client'))
        before = ['--before', self.earlier_binary(self.earlier['search-workers'])] if 'search-workers' in self.earlier else []
        driver = [*self.py, 'bench/search_mixed.py', '--server', self.bin['eski'], *before, '--image', self.images['redis-search'],
                  '--server-cpus', server, '--client-cpus', client, '--port', self.port, '--out', '{dir}/run', '--documents', s['mixed_documents'],
                  '--requests', s['mixed_requests'], '--seconds', s['mixed_seconds'], '--warmup', s['mixed_warmup'], '--page-seconds', s['mixed_page_seconds'],
                  '--repetitions', s['mixed_repetitions'], '--maxmemory', self.c['limits']['maxmemory']]
        self.wrapped('search-mixed', 'mixed', driver, mixed_estimate(s, before), collect=('run/summary.json',), needs=('redis-search',), pin=False)

    def holding(self, name):
        reader = shared_reader()
        passed = []
        for ref in self.references:
            if ref['source'] is None:
                passed.append(dict(run=ref['run'], path=ref['path'], reason=ref['error']))
                continue
            try:
                found = reader.step_holding(ref['source'], name, METHOD_VERSIONS[name])
            except Exception as error:
                found = dict(usable=False, reason='the reference %s cannot be read: %s' % (ref['path'], error))
            if found.get('usable'):
                return dict(found, path=ref['path'], passed_over=passed)
            reason = found.get('reason') or 'the reference does not hold this step'
            if 'borrowed_from' in found and found['borrowed_from'] not in [other['run'] for other in self.references]:
                reason += '; give that run as a later reference to reuse them'
            passed.append(dict(run=ref['run'], path=ref['path'], reason=reason))
        if len(passed) == 1:
            reason = passed[0]['reason']
        else:
            reason = 'no reference holds it: ' + '; '.join('%s: %s' % (row['run'], row['reason']) for row in passed)
        return dict(step=name, usable=False, reason=reason, passed_over=passed)

    def calibration_choice(self):
        exam = self.holdings.get('stock-exam') or {}
        ordered = sorted(self.references, key=lambda ref: not (exam.get('usable') and ref['path'] == exam.get('path')))
        return next((ref for ref in ordered if ref['record'] is not None), None)

    def reused(self, name):
        return bool((self.holdings.get(name) or {}).get('usable'))

    def competitors(self, name):
        if not self.references:
            return dict(source='this run', reason='no reference run was given')
        holding = self.holdings.get(name) or {}
        passed = holding.get('passed_over') or []
        if holding.get('usable'):
            row = dict(source='reference', run=holding['run'], path=holding['path'], method_version=holding['method_version'],
                       cpu_model=holding.get('cpu_model'), cases=holding.get('cases'), reference_state=holding.get('state'),
                       not_valid_in_reference=holding.get('not_valid') or [],
                       note='the step measures its competitors after all when its own cases or settings differ from the reference step; '
                            'its result then says why; a competitor cell without a valid measurement in the reference is not measured '
                            'again and is named in not_valid_in_reference')
            if passed:
                row['passed_over'] = passed
            return row
        row = dict(source='this run', reason=self.reference_error or holding.get('reason') or 'the reference does not hold this step')
        if len(passed) > 1:
            row['passed_over'] = passed
        return row

    def reference_args(self, name):
        return ['--reference-run', self.holdings[name]['path'], '--reference-step', name] if self.reused(name) else []

    def wrapped(self, name, area, driver, estimate, repeat=1, collect=(), needs=(), sample=True, eski_port=None, eski_args=(), timeout=None, containers=(),
                pin=True):
        command = (['taskset', '-c', self.client] if pin else []) + [*self.py, RUNNER, '--name', name, '--area', area, '--profile', self.tool_profile,
                   '--out', self.out, '--artifact', name + '/result.json', '--repeat', repeat, '--server-cpus', self.server,
                   '--client-cpus', self.client, '--sample-seconds', 2 if sample else 0]
        for pattern in collect:
            command += ['--collect', pattern]
        for pattern in containers:
            command += ['--guard-container', pattern]
        if eski_port:
            command += ['--eski', self.bin['eski'], '--eski-port', eski_port]
            for arg in eski_args:
                command += ['--eski-arg=' + arg]
        self.add(name, area, command + ['--', *driver], timeout or max(900, 6 * estimate), estimate, needs)

    def images_args(self, keys):
        argv = []
        for key in keys:
            argv += ['--image', '%s=%s' % (key, self.images[key])]
        return argv

    def limits_args(self):
        limits = self.c['limits']
        return ['--server-memory', limits['server_memory'], '--client-memory', limits['client_memory'], '--maxmemory', limits['maxmemory']]

    def stock(self):
        s = self.s
        ports = '%d-%d' % (self.port, self.port + 9)
        common = ['--profile', self.tool_profile, '--eski', self.bin['eski'], '--server-cpus', self.server, '--client-cpus', self.client,
                  '--control-cpus', self.control, '--ports', ports, *self.images_args(('redis', 'valkey', 'dragonfly', 'memtier')),
                  *self.limits_args()]
        rows = ['--eski-rows', 'both' if self.native else 'container', '--eski-image-result', self.eski_image]
        own = 2 if self.native else 1
        build = PLANNING['image_build']
        self.add(IMAGE_STEP, 'stock', [*self.py, 'bench/stock_image.py', '--profile', self.tool_profile, '--out', self.out + '/stock-image',
                                          '--eski', self.bin['eski'],
                                          *(['--candidate', self.c['candidate']] if self.c.get('candidate') else [])], max(900, 4 * build), build)
        engines = lambda name: own + (0 if self.reused(name) else 3)
        fixed = lambda repetitions: ['--fixed-rate-repetitions', repetitions, '--fixed-rate-seconds', s['fixed_rate_seconds'],
                                     '--fixed-rate-workloads', s['fixed_rate_workloads']]
        cases = (s['exam_workloads'] * s['exam_repetitions'] + 1) * engines('stock-exam')
        exam = (s['exam_idle_watch'] + cases * (s['exam_test_seconds'] + s['exam_warmup_seconds'] + s['exam_case_overhead'])
                + fixed_rate_estimate(s, engines('stock-exam'), s['fixed_rate_repetitions']))
        self.add('stock-exam', 'stock', [*self.py, 'bench/stock_exam.py', 'exam', '--repetitions', s['exam_repetitions'], '--out', self.out + '/stock-exam',
                                         *common, *rows, *fixed(s['fixed_rate_repetitions']), *self.reference_args('stock-exam')],
                 max(1800, 3 * exam), exam, ('redis', 'valkey', 'dragonfly', 'memtier'), 'stock-exam/result.json')
        for level in MULTICORE_LEVELS:
            if multicore_roles(self.server, self.client, level, self.spare)[0] is None:
                continue
            if self.tool_profile == 'rehearsal' and level != MULTICORE_LEVELS[0]:
                continue
            name = 'stock-multicore-%d' % level
            cases = (s['exam_workloads'] * s['multicore_repetitions'] + 1) * engines(name)
            estimate = (s['exam_idle_watch'] + cases * (s['exam_test_seconds'] + s['exam_warmup_seconds'] + s['exam_case_overhead'])
                        + fixed_rate_estimate(s, engines(name), s['multicore_fixed_rate_repetitions']))
            self.add(name, 'stock', [*self.py, 'bench/stock_exam.py', 'multicore', '--threads', level, '--repetitions', s['multicore_repetitions'],
                                     '--out', '%s/%s' % (self.out, name), *common, *rows, *fixed(s['multicore_fixed_rate_repetitions']),
                                     *(['--spare-cpus', self.spare] if self.spare else []),
                                     *self.reference_args(name)],
                     max(1800, 3 * estimate), estimate, ('redis', 'valkey', 'dragonfly', 'memtier'), name + '/result.json')
        spec_cases = s['spec_groups'] * s['spec_case_limit'] * s['spec_repetitions'] * (1 if self.reused('stock-spec') else 4)
        spec = 60 + s['exam_idle_watch'] + spec_cases * (s['spec_test_seconds'] + s['exam_case_overhead'])
        self.add('stock-spec', 'stock', [*self.py, 'bench/stock_exam.py', 'spec', '--out', self.out + '/stock-spec', *common,
                                         '--spec-test-seconds', s['spec_test_seconds'], '--spec-repetitions', s['spec_repetitions'],
                                         '--spec-cases-per-group', s['spec_case_limit'], '--spec-max-groups', s['spec_max_groups'],
                                         '--spec-archive', SPEC_ARCHIVE, *rows, *self.reference_args('stock-spec')],
                 max(1800, 3 * spec), spec, ('redis', 'valkey', 'dragonfly', 'memtier'), 'stock-spec/result.json')
        fill = engines('stock-fill') * s['fill_seconds_per_engine']
        self.add('stock-fill', 'memory', [*self.py, 'bench/stock_exam.py', 'fill', '--out', self.out + '/stock-fill', *common,
                                          '--fill-keys', s['fill_keys'], *rows, *self.reference_args('stock-fill')],
                 max(1800, 4 * fill), fill, ('redis', 'valkey', 'dragonfly', 'memtier'), 'stock-fill/result.json')

    def search(self):
        s = self.s
        image = self.images['redis-search']
        for area, name, documents in (('search-hash', 'search-hash', s['search_documents']), ('search-json', 'search-json-fields', s['search_documents']),
                                      ('full-text', 'full-text', s['search_documents']), ('vector-search', 'vector-search', s['search_documents']),
                                      ('hybrid', 'hybrid', s['search_documents']), ('aggregate', 'aggregate', s['search_documents']),
                                      ('json', 'json-commands', s['search_documents'])):
            driver = [*self.py, 'bench/search_bench.py', '--area', area, '--server', self.bin['eski'], '--image', image,
                      '--server-cpus', self.server, '--port', self.port, '--out', '{dir}/run', '--documents', documents,
                      '--requests', s['search_requests'], '--warmup', s['search_warmup'], '--repetitions', s['search_repetitions'],
                      '--connections', '1,%d' % s['search_connections'], '--server-memory', self.c['limits']['server_memory'],
                      '--sustained-seconds', s['search_sustained_seconds'], '--eski-image-result', self.eski_image,
                      *self.reference_args(name)]
            cost = PLANNING['json_request'] if area == 'json' else PLANNING['search_request']
            variants = 2 if area == 'json' else 1
            requests = s['search_requests'] * 2 + s['search_warmup']
            verify = 2 * (PLANNING['container_start'] + documents * PLANNING['load_per_document'] + requests * cost)
            per_rep = 2 * variants * (PLANNING['container_start'] + documents * PLANNING['load_per_document'] + requests * cost)
            sustained = 2 * 2 * (s['search_sustained_seconds'] * (1 + SUSTAINED_SUMMARY_SHARE) + SUSTAINED_OVERHEAD) if area in SUSTAINED_AREAS else 0
            wide = SUSTAINED_PLAN_SHARE * s['search_sustained_seconds'] if area in SUSTAINED_AREAS else 0
            estimate = 5 + verify + wide + s['search_repetitions'] * (per_rep + sustained)
            self.wrapped(name, area, driver, estimate, collect=('run/summary.json',), needs=('redis-search',))
        driver = [*self.py, 'bench/search_bench.py', '--area', 'by-design', '--server', self.bin['eski'], '--image', image,
                  '--server-cpus', self.server, '--port', self.port, '--out', '{dir}/run', '--documents', s['search_documents'],
                  '--requests', s['search_requests'], '--warmup', s['search_warmup'], '--repetitions', s['search_repetitions'],
                  '--connections', '1,%d' % s['search_connections'], '--server-memory', self.c['limits']['server_memory'],
                  '--eski-image-result', self.eski_image, *self.reference_args('search-by-design')]
        requests = s['search_requests'] * 2 + s['search_warmup']
        one = PLANNING['container_start'] + s['search_documents'] * PLANNING['load_per_document'] + requests * PLANNING['search_request']
        self.wrapped('search-by-design', 'full-text', driver, 5 + 2 * one + s['search_repetitions'] * 2 * one, collect=('run/summary.json',),
                     needs=('redis-search',))
        estimate = 5 + s['json_rounds'] * 2 * (PLANNING['container_start'] + s['json_documents'] * PLANNING['load_per_document']
                                               + (s['json_requests'] + s['json_warmup']) * PLANNING['search_request'])
        self.wrapped('search-json', 'search-json', [*self.py, 'bench/search_json.py', '--server', self.bin['eski'], '--image', image, '--server-cpus', self.server,
                                                    '--port', self.port, '--out', '{dir}/run', '--documents', s['json_documents'],
                                                    '--warmup', s['json_warmup'], '--requests', s['json_requests'], '--rounds', s['json_rounds'],
                                                    '--eski-image-result', self.eski_image, *self.reference_args('search-json')],
                     estimate, collect=('run/summary.json',), needs=('redis-search',), containers=('eski-search-%d-{pid}' % self.port,))

    def vector_sets(self):
        s = self.s
        driver = [*self.py, 'bench/vectorset/vset_compare.py', '--server', self.bin['eski'], '--image', self.images['redis-search'],
                  '--server-cpus', self.server, '--port', self.port, '--out', '{dir}/run', '--elements', s['vset_elements'], '--dim', s['vset_dim'],
                  '--queries', s['vset_queries'], '--repetitions', s['vset_repetitions'], '--connections', '1,%d' % s['vset_connections'],
                  '--server-memory', self.c['limits']['server_memory'], '--eski-image-result', self.eski_image,
                  *self.reference_args('vector-sets')]
        build = s['vset_elements'] * s['vset_dim'] / 128 * PLANNING['vadd_per_element']
        queries = (2 * s['vset_queries'] + 200) * PLANNING['vset_request']
        estimate = 5 + 2 * (PLANNING['container_start'] + build + queries) + s['vset_repetitions'] * 2 * (PLANNING['container_start'] + build + queries)
        self.wrapped('vector-sets', 'vector-sets', driver, estimate, collect=('run/summary.json',), needs=('redis-search',))
        threads = len(s['threads_list'].split(','))
        estimate = s['threads_repetitions'] * threads * 2 * (60 if s['threads_size'] == 'full' else PLANNING['server_start'])
        self.wrapped('vector-sets-threads', 'vector-sets', [*self.py, 'bench/vectorset/vsim_threads.py', '--server', self.bin['eski'],
                                                            '--port', self.port, '--size', s['threads_size'], '--threads', s['threads_list'],
                                                            '--cpu', self.server, '--work-dir', '{new}', '--out', '{json}'],
                     estimate, repeat=s['threads_repetitions'], collect=('result.json',))
        estimate = s['graph_repetitions'] * (2 * PLANNING['server_start'] + s['graph_elements'] * PLANNING['vadd_per_element'] * (1 + s['graph_rounds']))
        self.wrapped('graph-load', 'vector-sets', [*self.py, 'bench/vectorset/graph_load.py', '--server', self.bin['eski'], '--cpu', self.server,
                                                   '--port', self.port + 6, '--size', 'custom', '--elements', s['graph_elements'],
                                                   '--rounds', s['graph_rounds'], '--work-dir', '{new}', '--out', '{json}'],
                     estimate, repeat=s['graph_repetitions'], collect=('result.json',))
        self.wrapped(PATHS_STEP, 'vector-sets', [*self.py, 'bench/vectorset/paths.py', '--server', self.bin['eski'], '--server-cpus', self.server, '--port', self.port,
                                                 '--out', '{dir}/run', '--elements', s['paths_elements'], '--dim', s['paths_dim'], '--queries', s['paths_queries'],
                                                 '--rounds', s['paths_rounds'], '--seconds', s['paths_seconds'], '--maxmemory', self.c['limits']['maxmemory'],
                                                 *(['--require-comparison'] if self.c.get('require_vector_paths') else [])],
                     paths_estimate(s), collect=('run/summary.json',))

    def ann_benchmarks(self):
        s = self.s
        verify = self.tool_profile == 'rehearsal'
        driver = [ANN_PYTHON, '-IB', ANN_DRIVER, '--eski-image-result', self.eski_image, '--image', self.images['redis-search'], '--server-cpus', self.server,
                  '--client-cpus', self.client, '--port', self.port, '--out', '{dir}/run', '--runs', s['ann_runs'], '--repetitions', s['ann_repetitions'],
                  '--server-memory', self.c['limits']['server_memory'], '--maxmemory', self.c['limits']['maxmemory'], *(['--verify-only'] if verify else [])]
        self.wrapped(ANN_STEP, 'vector-sets', driver, ann_estimate(s, verify), collect=('run/summary.json',), needs=('redis-search',))

    def vector_databases(self):
        s = self.s
        engines = VECTORDB_ESKI_ENGINES if self.reused(VECTORDB_STEP) else VECTORDB_ENGINES
        driver = [*self.py, VECTORDB_DRIVER, '--server', self.bin['eski'], '--eski-image-result', self.eski_image,
                  *self.images_args(('redis-search', 'qdrant', 'pgvector')), '--pins', VECTORDB_PINS, '--data-root', VECTORDB_DATA,
                  '--server-cpus', self.server, '--port', self.port, '--out', '{dir}/run', '--vectors', s['vdb_vectors'], '--queries', s['vdb_queries'],
                  '--passes', s['vdb_passes'], '--warmup', s['vdb_warmup'], '--ef', s['vdb_ef'], '--repetitions', s['vdb_repetitions'],
                  '--connections', '1,%d' % s['vdb_connections'], '--exact', s['vdb_exact'], '--rest', s['vdb_rest'], '--gate-wait', s['vdb_gate_wait'],
                  '--gate-stable', s['vdb_gate_stable'], '--build-timeout', s['vdb_build_timeout'], '--server-memory', self.c['limits']['server_memory'],
                  '--maxmemory', self.c['limits']['maxmemory'], *self.reference_args(VECTORDB_STEP)]
        self.wrapped(VECTORDB_STEP, 'vector-databases', driver, vectordb_estimate(s, engines), collect=('run/summary.json',),
                     needs=('redis-search', 'qdrant', 'pgvector'))

    def persistence(self):
        s = self.s
        configs = 9
        estimate = s['append_repetitions'] * configs * (PLANNING['server_start'] + s['append_writes'] * PLANNING['fsync_write'] / 10
                                                  + s['latency_samples'] * PLANNING['fsync_write'])
        self.wrapped('aof-append', 'persistence', [*self.py, 'bench/persist/aof_append.py', '--server', self.bin['eski'], '--cpu', self.server,
                                                   '--port', self.port, '--modes', 'off,labels,owners', '--encryption', 'off,on', '--fsync', 'always',
                                                   '--size', 'custom', '--writes', s['append_writes'], '--latency-samples', s['latency_samples'],
                                                   '--work-dir', '{new}', '--out', '{json}'],
                     estimate, repeat=s['append_repetitions'], collect=('result.json',))
        configs = 6
        estimate = s['save_repetitions'] * configs * (2 * PLANNING['server_start'] + s['save_partitions'] * (s['save_keys'] + s['save_elements']) * PLANNING['write'] * 3)
        self.wrapped('save-load', 'persistence', [*self.py, 'bench/persist/save_load.py', '--server', self.bin['eski'], '--cpu', self.server,
                                                  '--port', self.port, '--size', 'custom', '--partitions', s['save_partitions'],
                                                  '--keys', s['save_keys'], '--elements', s['save_elements'], '--work-dir', '{new}', '--out', '{json}'],
                     estimate, repeat=s['save_repetitions'], collect=('result.json',))
        driver = [*self.py, 'bench/persist/engine_compare.py', '--server', self.bin['eski'], *self.images_args(('redis', 'valkey')),
                  '--server-cpus', self.server, '--port', self.port, '--out', '{dir}/run', '--keys', s['engine_keys'], '--writes', s['engine_writes'],
                  '--repetitions', s['engine_repetitions'], '--server-memory', self.c['limits']['server_memory'],
                  *self.reference_args('persistence-engines')]
        estimate = s['engine_repetitions'] * 3 * (8 * PLANNING['container_start'] + s['engine_keys'] * PLANNING['write'] * 8
                                                   + s['engine_writes'] * (PLANNING['fsync_write'] / 10 + PLANNING['write']))
        self.wrapped('persistence-engines', 'persistence', driver, estimate, collect=('run/summary.json',), needs=('redis', 'valkey'))
        before = ['--before', self.earlier_binary(self.earlier['scoped-log'])] if 'scoped-log' in self.earlier else []
        estimate = s['mirror_rounds'] * (8 if before else 6) * (PLANNING['server_start'] + s['mirror_writes'] * PLANNING['fsync_write'] / 10
                                             + s['latency_samples'] * PLANNING['fsync_write'])
        self.wrapped('change-log-append', 'change-log', [*self.py, 'bench/persist/aof_append.py', '--server', self.bin['eski'], '--cpu', self.server,
                                                         '--port', self.port + 4, '--size', 'custom', '--writes', s['mirror_writes'], '--fsync', 'always',
                                                         '--change-log-reader', self.bin['eski-change-log'], '--mirror-rounds', s['mirror_rounds'],
                                                         '--mirror-modes', 'off,labels,owners', *before,
                                                         '--latency-samples', s['latency_samples'],
                                                         '--work-dir', '{new}', '--out', '{json}'],
                     estimate, collect=('result.json',))
        if cpu_count(self.client) >= SHIP_CLIENT_CPUS:
            driver = [*self.py, 'bench/persist/ship_bench.py', '--server', self.bin['eski'], '--reader', self.bin['eski-change-log'], '--server-cpus', self.server,
                      '--client-cpus', self.client, '--port', self.port, '--out', '{dir}/run', '--writes', s['ship_writes'], '--rates', s['ship_rates'],
                      '--seconds', s['ship_seconds'], '--repetitions', s['ship_repetitions'], '--loss-rounds', s['ship_loss_rounds'],
                      '--loss-seconds', s['ship_loss_seconds']]
            self.wrapped('change-log-ship', 'change-log', driver, ship_estimate(s), collect=('run/summary.json',))

    def access(self):
        s = self.s
        self.wrapped('access-owner-scale', 'access', [*self.py, 'bench/owners/scale.py', '--binary', self.bin['eski'], '--port', self.port,
                                                      '--size', s['owners_size'], '--probes', '--cpu', self.server, '--workdir', '{new}', '--out', '{json}'],
                     1800 if s['owners_size'] == 'full' else 10, collect=('result.json',))
        self.wrapped('access-owner-forms', 'access', [*self.py, 'bench/owners/forms.py', '--binary', self.bin['eski'], '--port', self.port,
                                                      '--users', s['forms_users'], '--rounds', s['forms_rounds'], '--cpu', self.server,
                                                      '--workdir', '{new}', '--out', '{json}'],
                     2 * PLANNING['server_start'] + s['forms_users'] * s['forms_rounds'] * 14 * PLANNING['write'], collect=('result.json',))
        self.wrapped('access-owner-bytes', 'access', [*self.py, 'bench/owners/bytes.py', '--binary', self.bin['eski'], '--port', self.port,
                                                      '--users', s['bytes_users'], '--shape', 'vset', '--cpu', self.server, '--workdir', '{new}',
                                                      '--out', '{json}'],
                     PLANNING['server_start'] + s['bytes_users'] * 4 * PLANNING['write'], collect=('result.json',))
        for mode in ('off', 'labelled', 'owners'):
            self.wrapped('access-scripts-' + mode, 'access', [*self.py, 'bench/scripts/load.py', '--binary', self.bin['eski'], '--mode', mode,
                                                              '--port', self.port, '--commands', s['script_commands'], '--rounds', s['script_rounds'],
                                                              '--cpu', self.server, '--workdir', '{new}', '--out', '{json}'],
                         PLANNING['server_start'] + s['script_commands'] * 5 * s['script_rounds'] * PLANNING['write'], collect=('result.json',))
        owners, graph, rounds = (int(v) for v in s['vset_owners'].split())
        self.wrapped('access-owner-vset', 'access', [*self.py, 'bench/probe_run.py', 'owners-vset', '--work', '{dir}/build', '--cpu', first_cpu(self.server),
                                                     '--owners', owners, '--graph', graph, '--rounds', rounds, '--out', '{json}'],
                     PLANNING['odin_package_build'] + owners * PLANNING['write'] * 4 + graph * PLANNING['vadd_per_element'] + rounds * 0.05,
                     collect=('result.json',))

    def tenants(self):
        s = self.s
        engines = TENANT_ENGINES[0] + (0 if self.reused(TENANT_STEP) else TENANT_ENGINES[1])
        advisory = self.tool_profile == 'rehearsal'
        driver = [*self.py, TENANT_DRIVER, '--server', self.bin['eski'], *self.images_args(('redis', 'valkey', 'dragonfly')),
                  '--server-cpus', self.server, '--port', self.port, '--out', '{dir}/run', '--tenants', s['tenant_counts'], '--keys', s['tenant_keys'],
                  '--repetitions', s['exam_repetitions'], '--test-seconds', s['tenant_test_seconds'], '--warmup-seconds', s['tenant_warmup_seconds'],
                  '--auth-samples', s['tenant_auth_samples'], '--server-memory', self.c['limits']['server_memory'],
                  '--maxmemory', self.c['limits']['maxmemory'], *(['--advisory-gates'] if advisory else []), *self.reference_args(TENANT_STEP)]
        self.wrapped(TENANT_STEP, 'access', driver, tenant_estimate(s, engines, advisory), collect=('run/summary.json',),
                     needs=('redis', 'valkey', 'dragonfly'))

    def retrieval(self):
        s = self.s
        driver = [*self.py, RETRIEVAL_DRIVER, '--server', self.bin['eski'], '--image', self.images['redis-search'], '--server-cpus', self.server,
                  '--client-cpus', self.client, '--port', self.port, '--out', '{dir}/run', '--shared', s['retrieval_shared'], '--users', s['retrieval_users'],
                  '--levels', s['retrieval_levels'], '--requests', s['retrieval_requests'], '--seconds', s['retrieval_seconds'],
                  '--repetitions', s['retrieval_repetitions'], '--maxmemory', self.c['limits']['maxmemory']]
        self.wrapped(RETRIEVAL_STEP, 'access', driver, retrieval_estimate(s), collect=('run/summary.json',), needs=('redis-search',))

    def internal(self):
        s = self.s
        self.wrapped('internal-store', 'internal', [*self.py, 'bench/probe_run.py', 'store', '--work', '{dir}/build', '--keys', s['store_keys'],
                                                    '--reps', s['store_reps'], '--rounds', s['store_rounds'], '--cpu', first_cpu(self.server),
                                                    '--out', '{json}'],
                     PLANNING['odin_tree_build'] + s['store_rounds'] * 2 * s['store_reps'] * s['store_keys'] * 7 * 0.0000005, collect=('result.json',))
        for kind in ('hash', 'set', 'zset'):
            self.wrapped('internal-%s-resize' % kind, 'internal', [*self.py, 'bench/%s_resize.py' % kind, '--source', '.', '--label', kind + '-resize',
                                                                    '--sizes', s['resize_sizes'], '--rounds', s['resize_rounds'],
                                                                    '--cpu', first_cpu(self.server), '--output', '{json}'],
                         PLANNING['odin_package_build'] / 3 + s['resize_rounds'] * len(s['resize_sizes'].split(',')) * 6, collect=('result.json',))
        self.wrapped('internal-sort', 'internal', [*self.py, 'bench/sort.py', '--target', 'eski:{port}', '--seconds', s['sort_seconds'],
                                                   '--rounds', s['sort_rounds'], '--output', '{json}'],
                     PLANNING['server_start'] + s['sort_seconds'] * s['sort_rounds'] * 2, collect=('result.json',), eski_port=self.port,
                     eski_args=('--maxmemory', '1gb'))
        workloads = ','.join(FLOOR_WORKLOADS[:s['floor_workloads']])
        passes = 1 if cpu_count(self.server) >= 2 and cpu_count(self.client) >= 4 else 2
        floor = s['floor_rounds'] * passes * (2 * PLANNING['server_start'] + s['floor_workloads'] * (s['floor_seconds'] + s['floor_warmup'] + 2 * PLANNING['container_start']))
        self.wrapped('noise-floor', 'internal', [*self.py, 'bench/ab_floor_run.py', '--binary', self.bin['eski'], '--server-cpus', self.server,
                                                 '--client-cpus', self.client, '--control-cpus', self.control, '--port', self.port,
                                                 '--memtier-image', self.images['memtier'],
                                                 '--rounds', s['floor_rounds'], '--seconds', s['floor_seconds'], '--warmup', s['floor_warmup'],
                                                 '--workloads', workloads,
                                                 '--out', '{dir}/session', '--result', '{json}'],
                     floor, collect=('result.json',), needs=('memtier',), sample=False, pin=False)

    def simulation(self):
        s = self.s
        seeds = self.c['seeds']
        count = seeds['count'] if self.c['profile'] == 'full' else min(seeds['count'], 2)
        estimate = s['simulation_repetitions'] * (5 + count * max(1, seeds['steps']) * 7 * PLANNING['simulation_worker_step'])
        self.wrapped('simulation-rate', 'simulation', [*self.py, 'test/simulation/exercise.py', 'virtual', '--binary', self.bin['eski-simulation'],
                                                       '--out', '{new}', '--first-seed', seeds['first'], '--seeds', count,
                                                       '--steps', seeds['steps'], '--measure'],
                     estimate, repeat=s['simulation_repetitions'], collect=('data/summary.json',))

    def trace(self):
        s = self.s
        for target in TRACE_TARGETS:
            driver = [*self.py, 'bench/trace.py', '--target', target, '--server', self.bin['eski-debug'], '--server-cpus', self.server,
                      '--client-cpus', self.client, '--port', self.port, '--seconds', s['trace_seconds'], '--scale', s['trace_scale'],
                      '--out', '{dir}/trace', '--result', '{json}', '--memtier-image', self.images['memtier']]
            setup = 20 if s['trace_scale'] else 2
            self.wrapped('trace-' + target, 'trace', driver, PLANNING['server_start'] + setup + s['trace_seconds'] + PLANNING['perf_report'], collect=('result.json',),
                         needs=('memtier',) if target == 'stock' else (), sample=False)

    def calibration(self):
        s = self.s
        reps = s['calibration_repetitions']
        estimate = (s['exam_idle_watch'] + reps * (s['exam_test_seconds'] + s['exam_warmup_seconds'] + s['exam_case_overhead'])
                    + s['floor_rounds'] * 2 * (2 * PLANNING['server_start'] + s['floor_workloads'] * (s['floor_seconds'] + s['floor_warmup']
                                                                                                       + 2 * PLANNING['container_start'])))
        driver = [*self.py, 'bench/match_calibration.py', '--profile', self.tool_profile, '--eski', self.bin['eski'], '--server-cpus', self.server,
                  '--client-cpus', self.client, '--control-cpus', self.control, '--ports', '%d-%d' % (self.port, self.port + 9), '--repetitions', reps,
                  '--floor-rounds', s['floor_rounds'], '--floor-seconds', s['floor_seconds'], '--floor-warmup', s['floor_warmup'],
                  '--floor-workloads', ','.join(FLOOR_WORKLOADS[:s['floor_workloads']]), *self.images_args(('redis', 'valkey', 'dragonfly', 'memtier')),
                  *self.limits_args(), *self.calibration_args(),
                  '--out', '{dir}/calibration', '--result', '{json}']
        self.wrapped(CALIBRATION_STEP, 'internal', driver, estimate, collect=('result.json',), needs=('redis', 'valkey', 'dragonfly', 'memtier'),
                     sample=False, pin=False)

    def calibration_args(self):
        if not self.references:
            return ['--reference', MATCH_REFERENCE]
        return ['--reference-run', (self.calibration_reference or self.references[0])['path']]

    def build(self):
        if self.c['profile'] == 'match' or self.references:
            self.calibration()
        if self.c['profile'] == 'match':
            self.stock()
            self.search()
            self.vector_sets()
            self.ann_benchmarks()
            self.vector_databases()
            self.persistence()
            self.internal()
            self.tenants()
            return [row for row in self.rows if row['name'] in MATCH_STEPS or row['name'] == CALIBRATION_STEP]
        self.stock()
        self.earlier_images()
        self.search()
        self.mixed()
        self.vector_sets()
        self.ann_benchmarks()
        self.vector_databases()
        self.persistence()
        self.access()
        self.internal()
        self.tenants()
        self.retrieval()
        self.simulation()
        self.trace()
        return self.rows


def steps(context):
    return Plan(context).build()


def findings(context):
    validate(context)
    found = []
    for level in MULTICORE_LEVELS:
        roles, reason = multicore_roles(context['server_cpus'], context['client_cpus'], level, context.get('spare_cpus') or '')
        if roles is None:
            found.append(dict(steps=['stock-multicore-%d' % level] + (['search-mixed'] if level == 2 else []), finding=reason))
    given = context.get('earlier') or {}
    if context['profile'] != 'match':
        if cpu_count(context['client_cpus']) < SHIP_CLIENT_CPUS:
            found.append(dict(steps=['change-log-ship'], finding='the writers, the tools, the standby and the sampler need a client CPU each, four in all, so the '
                                                                 'step is not planned here'))
        for name, step in (('search-workers', 'search-mixed'), ('scoped-log', 'change-log-append')):
            if name not in given:
                found.append(dict(steps=[step], finding='no engine from before the change was given with --earlier %s=DIR, so the step has no row for it' % name))
    if reference_paths(context):
        plan = Plan(context)
        several = len(plan.references) > 1
        if plan.reference_error:
            found.append(dict(steps=[CALIBRATION_STEP], finding=plan.reference_error + '; every step measures its competitors'))
        else:
            for ref in plan.references:
                if ref['error']:
                    found.append(dict(steps=[CALIBRATION_STEP], finding=ref['error'] + '; the other references are consulted without it'))
            if plan.reference is None:
                found.append(dict(steps=[CALIBRATION_STEP], finding='%s holds no stock exam with the calibration workload on Redis, so '
                                                                     'the calibration has nothing to compare with and fails' % (
                                                                         'no reference run' if several else 'the reference run')))
            else:
                if several:
                    exam = plan.holdings.get('stock-exam') or {}
                    why = ('the run the stock exam\'s competitor numbers come from' if exam.get('usable') and exam.get('path') == plan.calibration_reference['path']
                           else 'the first reference whose stock exam measured the calibration workload on Redis')
                    found.append(dict(steps=[CALIBRATION_STEP], finding='the calibration compares with the reference run %s, %s' % (
                        plan.calibration_reference['run'], why)))
                if plan.reference.get('noise_floor') is None:
                    found.append(dict(steps=[CALIBRATION_STEP, 'stock-exam'], finding='the reference run %smeasured no A/A noise floor, so the '
                                                                                       'calibration compares within this host\'s floor alone and the '
                                                                                       'stock exam and multicore steps use %d repetitions' % (
                                                                                           plan.calibration_reference['run'] + ' ' if several else '',
                                                                                           CHECK_STOCK_REPETITIONS)))
        for row in plan.build():
            competitors = row.get('competitors') or {}
            if row['name'] in METHOD_VERSIONS:
                missing = '; '.join('%s on %s (%s)' % (cell['target'], cell['case'] if 'field' not in cell else '%s %s' % (cell['case'], cell['field']),
                                                         ', '.join(cell['reasons'])) for cell in competitors.get('not_valid_in_reference') or [])
                passed = '; '.join('%s passed over: %s' % (item['run'], item['reason']) for item in competitors.get('passed_over') or [])
                if competitors.get('source') == 'reference':
                    finding = 'competitor numbers come from the reference run %s%s%s' % (
                        competitors.get('run'), '; not valid there and not measured again: ' + missing if missing else '',
                        '; ' + passed if passed else '')
                else:
                    finding = 'competitors are measured in this run: %s' % competitors.get('reason')
                found.append(dict(steps=[row['name']], finding=finding))
    elif context['profile'] == 'match':
        reference = match_reference()
        if reference is None:
            found.append(dict(steps=[CALIBRATION_STEP], finding='%s records no reference run, so the calibration has nothing to compare with and '
                                                                 'fails, and the match profile uses the full repetitions; tools/improve_report.py '
                                                                 'reference writes the reference from the bundle of a full run' % MATCH_REFERENCE))
    return found


def uncovered():
    return dict(UNCOVERED)
