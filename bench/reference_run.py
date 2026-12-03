import csv
import io
import json
import math
import re
import statistics
import tarfile
from pathlib import Path

LIMIT = 256 << 20
WANTED = re.compile(r'summary\.json|[a-z0-9-]+/(result\.json|benchmark/results/measurements\.csv|rep-\d+/(result\.json|run/summary\.json))'
                    r'|trace-[a-z0-9-]+/.*report\.txt')
ESKI = ('eski', 'eski-docker')
STOCK_COMPETITORS = ('redis', 'valkey', 'dragonfly')
SEARCH_COMPETITORS = ('redis-search',)
PERSISTENCE_COMPETITORS = ('redis', 'valkey')
VECTORDB_STEP = 'vector-databases'
VECTORDB_COMPETITORS = ('redis-search-ft', 'redis-search-vset', 'qdrant', 'pgvector')
STOCK_STEP = re.compile(r'stock-(exam|spec|multicore-\d+)$')
CALIBRATION_WORKLOAD = 'mixed64-p16'
CALIBRATION_TARGET = 'redis'
REFERENCE_SCHEMA = 'eski-match-reference-v1'
FLOOR_CLIENT_BEFORE = 'memtier'
SEARCH_SETTINGS = ('area', 'documents', 'requests', 'warmup', 'connections', 'seed', 'elements', 'dim', 'quant', 'queries', 'sustained_seconds',
                   'sustained_rate', 'reference_image')
JSON_SETTINGS = ('documents', 'seed', 'requests', 'warmup', 'reference')
PERSISTENCE_SETTINGS = ('keys', 'writes', 'pipeline', 'fsync')
TENANT_STEP = 'access-tenants'
_OPENED = {}


class Source:
    def __init__(self, path):
        self.path = Path(path)
        self.archive = None
        if self.path.is_dir():
            self.files = {str(item.relative_to(self.path)): item for item in sorted(self.path.rglob('*')) if item.is_file() and not item.is_symlink()}
            self.name = self.path.name
            return
        self.archive = tarfile.open(self.path, 'r:gz')
        self.files = {}
        self.cache = {}
        roots = set()
        for member in self.archive:
            if not member.isfile() or '/' not in member.name:
                continue
            root, _, rest = member.name.partition('/')
            parts = Path(rest).parts
            if not rest or rest.startswith('/') or '..' in parts:
                continue
            roots.add(root)
            self.files[rest] = member
            if WANTED.fullmatch(rest) and member.size <= LIMIT:
                self.cache[rest] = self.archive.extractfile(member).read()
        if len(roots) != 1:
            raise ValueError('%s does not hold exactly one run directory' % self.path)
        self.name = roots.pop()

    def names(self):
        return sorted(self.files)

    def read(self, name):
        entry = self.files[name]
        if self.archive is None:
            if entry.stat().st_size > LIMIT:
                raise ValueError('%s is larger than %d bytes' % (name, LIMIT))
            return entry.read_bytes()
        if name in self.cache:
            return self.cache[name]
        if entry.size > LIMIT:
            raise ValueError('%s is larger than %d bytes' % (name, LIMIT))
        return self.archive.extractfile(entry).read()

    def json(self, name):
        try:
            value = json.loads(self.read(name))
        except (KeyError, ValueError, UnicodeDecodeError):
            return None
        return value if isinstance(value, dict) else None

    def text(self, name):
        return self.read(name).decode('utf-8', 'replace')


def opened(path):
    path = Path(path)
    try:
        stamp = path.stat().st_mtime_ns
    except OSError as error:
        raise ValueError('the reference %s cannot be read: %s' % (path, error))
    key = (str(path.resolve()), stamp)
    if key not in _OPENED:
        for older in [item for item in _OPENED if item[0] == key[0]]:
            del _OPENED[older]
        _OPENED[key] = Source(path)
    return _OPENED[key]


def number(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return float(value) if math.isfinite(value) else None
    if isinstance(value, str) and value.strip():
        try:
            parsed = float(value)
        except ValueError:
            return None
        return parsed if math.isfinite(parsed) else None
    return None


def middle(values):
    values = [value for value in values if value is not None]
    return statistics.median(values) if values else None


def spread(values):
    values = [value for value in values if value is not None]
    if len(values) < 2:
        return None
    centre = statistics.median(values)
    return (max(values) - min(values)) / centre if centre else None


def cpu_model_text(value):
    if isinstance(value, dict):
        value = value.get('model')
    if isinstance(value, str):
        value = value.split(';')
    if isinstance(value, (list, tuple)):
        names = sorted({item.strip() for item in value if isinstance(item, str) and item.strip()})
        return '; '.join(names) or None
    return None


def run_cpu_model(source):
    summary = source.json('summary.json') or {}
    host = ((summary.get('preflight') or {}).get('host') or {})
    return cpu_model_text(host.get('cpu_model') or host.get('cpu'))


def noise_floor(source):
    for name in ('noise-floor/rep-01/result.json', 'match-calibration/rep-01/result.json'):
        result = source.json(name)
        if not result:
            continue
        workloads = ((result.get('floor') or {}).get('workloads') or {})
        floors = {key: number(row.get('floor')) for key, row in workloads.items() if isinstance(row, dict) and row.get('verdict') == 'ok'}
        floors = {key: value for key, value in floors.items() if value is not None}
        if floors:
            return dict(source=name, workloads=floors, floor=max(floors.values()), client=floor_client(result))
    return None


def floor_client(result):
    client = (result or {}).get('fixed_rate_client')
    tool = client.get('tool') if isinstance(client, dict) else None
    return tool if isinstance(tool, str) and tool else FLOOR_CLIENT_BEFORE


def stock_cells(source, step):
    name = step + '/benchmark/results/measurements.csv'
    if name not in source.files:
        return None
    cells = {}
    for row in csv.DictReader(io.StringIO(source.text(name))):
        cell = cells.setdefault(row.get('case'), {}).setdefault(row.get('target'), dict(valid=0, planned=0))
        cell['planned'] += 1
        if row.get('state') == 'successful' and number(row.get('ops_per_sec')) is not None:
            cell['valid'] += 1
    return cells


def reference_record(source):
    floor = noise_floor(source)
    cells = {}
    name = 'stock-exam/benchmark/results/measurements.csv'
    if name not in source.files:
        raise ValueError('the run holds no %s' % name)
    for row in csv.DictReader(io.StringIO(source.text(name))):
        if row.get('state') == 'successful':
            cells.setdefault((row.get('case'), row.get('target')), []).append(number(row.get('ops_per_sec')))
    spreads = [value for value in (spread(values) for values in cells.values()) if value is not None]
    picked = [value for value in cells.get((CALIBRATION_WORKLOAD, CALIBRATION_TARGET), []) if value is not None]
    if not spreads or not picked:
        raise ValueError('the run lacks repeated stock cases or the calibration workload on %s' % CALIBRATION_TARGET)
    summary = source.json('summary.json') or {}
    engines = ((source.json('stock-exam/result.json') or {}).get('design') or {}).get('engines') or []
    image = next((row.get('image') for row in engines if isinstance(row, dict) and row.get('target') == CALIBRATION_TARGET), None)
    return dict(schema=REFERENCE_SCHEMA, reference=dict(run=source.name, revision=(summary.get('settings') or {}).get('revision'), redis_image=image,
                                                         qualified=summary.get('qualified'), plan_profile=(summary.get('plan') or {}).get('profile'),
                                                         cpu_model=run_cpu_model(source), noise_floor=floor['floor'] if floor else None,
                                                         noise_floor_workloads=floor['workloads'] if floor else None,
                                                         noise_floor_client=floor['client'] if floor else None,
                                                         repetition_spread=max(spreads),
                                                         calibration=dict(workload=CALIBRATION_WORKLOAD, target=CALIBRATION_TARGET,
                                                                          ops_per_sec=statistics.median(picked), repetitions=len(picked))),
                note='written by tools/improve_report.py reference from a run directory or its main bundle; bench/baseline.py reads it for the '
                     'match profile, and a run given --reference derives the same record from that run')


def family(step):
    if step == TENANT_STEP:
        return 'tenants'
    if STOCK_STEP.match(step):
        return 'stock'
    if step == 'stock-fill':
        return 'fill'
    if step == 'persistence-engines':
        return 'persistence'
    if step == VECTORDB_STEP:
        return 'vectordb'
    return 'search'


def competitors_of(step):
    return dict(stock=STOCK_COMPETITORS, fill=STOCK_COMPETITORS, persistence=PERSISTENCE_COMPETITORS, search=SEARCH_COMPETITORS,
                vectordb=VECTORDB_COMPETITORS, tenants=STOCK_COMPETITORS)[family(step)]


def summaries(source, step):
    return [source.json(name) or {} for name in source.names() if re.fullmatch(re.escape(step) + r'/rep-\d+/run/summary\.json', name)]


def fill_invalid_fields(row):
    found = {}
    peak, resident = number(row.get('bytes_per_key_peak_rss')), number(row.get('bytes_per_key_rss'))
    if peak is not None and resident is not None and peak < resident:
        found['bytes_per_key_peak_rss'] = ('peak resident per key below the same engine\'s resident per key, so the peak was read from '
                                           'another process than the server')
    return found


def measured_state(source, step, stage):
    if family(step) not in ('stock', 'fill') or stage.get('state') != 'measured':
        return None
    result = source.json(step + '/result.json') or {}
    measured = result.get('measured')
    if result.get('qualifying') is not True or not isinstance(measured, dict):
        return None
    numbers = [measured.get(key) for key in ('excluded', 'valid', 'cases')]
    if not all(isinstance(value, int) and not isinstance(value, bool) for value in numbers):
        return None
    excluded, valid, cases = numbers
    if excluded < 1 or valid < 1 or excluded + valid != cases:
        return None
    return result


def excluded_reasons(result):
    found = {}
    for row in (((result or {}).get('phases') or {}).get('benchmark') or {}).get('excluded') or []:
        if isinstance(row, dict) and isinstance(row.get('workload'), str) and isinstance(row.get('target'), str):
            reasons = [str(reason) for reason in row.get('reasons') or [] if isinstance(reason, (str, int, float))] or [str(row.get('state'))]
            found.setdefault((row['workload'], row['target']), set()).update(reasons)
    return {key: sorted(value) for key, value in found.items()}


def held_cases(source, step, measured=None):
    competitors = competitors_of(step)
    kind = family(step)
    if kind == 'stock':
        cells = stock_cells(source, step)
        if not cells:
            return None, 'the reference holds no %s/benchmark/results/measurements.csv' % step, []
        lacking = sorted((case, target) for case, targets in cells.items() for target in competitors
                         if (targets.get(target) or {}).get('valid', 0) < 1)
        if not lacking:
            return sorted(cells), None, []
        if measured is None:
            return None, 'cases %s lack a valid measurement of every competitor' % ', '.join(sorted({str(case) for case, _ in lacking})), []
        reasons = excluded_reasons(measured)
        named = {}
        for row in ((measured.get('phases') or {}).get('benchmark') or {}).get('excluded') or []:
            if isinstance(row, dict):
                named[(row.get('workload'), row.get('target'))] = named.get((row.get('workload'), row.get('target')), 0) + 1
        unnamed = sorted('%s on %s' % (target, case) for case, target in lacking
                         if (case, target) not in reasons or named.get((case, target), 0) < (cells[case].get(target) or {}).get('planned', 1))
        if unnamed:
            return None, 'the reference measured %s with no valid result and no exclusion naming it' % ', '.join(unnamed), []
        return sorted(cells), None, [dict(case=case, target=target, reasons=reasons[(case, target)]) for case, target in lacking]
    if kind == 'fill':
        result = source.json(step + '/result.json') or {}
        engines = {row.get('target'): row for row in result.get('engines') or [] if isinstance(row, dict)}
        invalid = []
        for target in competitors:
            row = engines.get(target)
            if row is None:
                return None, 'the fill holds no measurement of %s' % target, []
            if row.get('status') != 'valid':
                invalid.append(dict(case='fill', target=target, reasons=[str(row.get('status'))] + ([str(row['error'])] if row.get('error') else [])))
                continue
            for field, reason in sorted(fill_invalid_fields(row).items()):
                invalid.append(dict(case='fill', target=target, field=field, reasons=[reason]))
        whole = sorted(row['target'] for row in invalid if 'field' not in row)
        if whole and measured is None:
            return None, 'the fill lacks a valid measurement of %s' % ', '.join(whole), []
        if len(whole) == len(competitors):
            return None, 'the fill holds no valid measurement of any competitor', []
        return ['fill'], None, invalid
    if kind == 'vectordb':
        found = summaries(source, step)
        if not found or any(summary.get('exit_code') != 0 for summary in found):
            return None, 'the reference holds no summary of %s that exited 0' % step, []
        seen = {row.get('target') for summary in found for row in summary.get('rows') or []
                if isinstance(row, dict) and not row.get('error') and row.get('sweep')}
        missing = sorted(set(competitors) - seen)
        if missing:
            return None, 'the reference summary of %s holds no sweep of %s' % (step, ', '.join(missing)), []
        return ['sweep'], None, []
    found = summaries(source, step)
    if not found or any(summary.get('exit_code') != 0 for summary in found):
        return None, 'the reference holds no summary of %s that exited 0' % step, []
    cases, seen = set(), set()
    for summary in found:
        for row in summary.get('rows') or []:
            if isinstance(row, dict) and row.get('target') in competitors and (row.get('levels') or row.get('kind') or 'successful_requests_per_s' in row):
                cases.add(str(row.get('variant', row.get('kind', 'index'))))
                seen.add(row['target'])
    if set(competitors) - seen:
        return None, 'the reference summary of %s holds no measurement of %s' % (step, ', '.join(sorted(set(competitors) - seen))), []
    return sorted(cases), None, []


def step_holding(source, step, version):
    summary = source.json('summary.json') or {}
    stage = (summary.get('stages') or {}).get(step)
    base = dict(step=step, run=source.name, path=str(source.path), method_version=version, cpu_model=run_cpu_model(source))
    if not isinstance(stage, dict) or stage.get('kind') != 'baseline':
        return dict(base, usable=False, reason='the reference run has no timed step %s' % step)
    measured = measured_state(source, step, stage) if stage.get('exit_code') != 0 else None
    if stage.get('exit_code') != 0 and measured is None:
        return dict(base, usable=False, reason='the reference step did not finish (exit %s, state %s), so it counts as missing' % (
            stage.get('exit_code'), stage.get('state') or 'none'))
    have = stage.get('method_version', 1)
    if have != version:
        return dict(base, usable=False, reason='the reference step was measured by method version %s and this plan measures by version %s' % (have, version))
    if (stage.get('competitors') or {}).get('source') == 'reference':
        borrowed = (stage.get('competitors') or {}).get('run')
        return dict(base, usable=False, borrowed_from=borrowed, reason='the reference step took its own competitor numbers from another run, %s' % (
            borrowed or 'not named'))
    cases, reason, invalid = tenant_holding(source, step) if family(step) == 'tenants' else held_cases(source, step, measured)
    if cases is None:
        return dict(base, usable=False, reason=reason)
    return dict(base, usable=True, reason=None, cases=cases, state='measured' if measured else 'finished', not_valid=invalid)


def holdings(path, versions):
    source = opened(path)
    return {step: step_holding(source, step, version) for step, version in versions.items()}


def stock_method(design):
    design = design or {}
    resources = design.get('resources') or {}
    workloads = {row.get('key'): row for row in design.get('workloads') or [] if isinstance(row, dict)}
    engines = {row.get('target'): row.get('image') for row in design.get('engines') or [] if isinstance(row, dict) and row.get('target') in STOCK_COMPETITORS}
    return dict(workloads=workloads, client=design.get('client'), dataset=design.get('dataset'),
                server_cpus=len(str(resources.get('server_cpus', '')).split(',')), client_cpus=len(str(resources.get('client_cpus', '')).split(',')),
                dragonfly_threads=resources.get('dragonfly_threads'), server_memory=resources.get('server_memory'), maxmemory=resources.get('maxmemory'),
                competitor_images=engines, fixed_rate=design.get('fixed_rate'))


def stock_cover(reference_result, design, cases):
    theirs = stock_method((reference_result or {}).get('design'))
    mine = stock_method(design)
    different = sorted(key for key in mine if key != 'workloads' and mine[key] != theirs.get(key))
    if different:
        return 'the reference design differs in %s' % ', '.join(different)
    for key in cases:
        if key not in theirs['workloads']:
            return 'the reference did not plan the workload %s' % key
        if theirs['workloads'][key] != mine['workloads'].get(key, theirs['workloads'][key]):
            return 'the reference defines the workload %s differently' % key
    return None


def search_cover(reference_summaries, mine, settings=SEARCH_SETTINGS):
    if not reference_summaries:
        return 'the reference holds no summary of this step'
    theirs = dict(reference_summaries[0])
    for key in settings:
        if theirs.get(key) is None:
            recorded = {json.dumps(row.get(key)) for row in theirs.get('rows') or [] if isinstance(row, dict) and row.get(key) is not None}
            if len(recorded) == 1:
                theirs[key] = json.loads(recorded.pop())
    different = sorted(key for key in settings if theirs.get(key) != mine.get(key))
    if different:
        return 'the reference settings differ in %s' % ', '.join(different)
    if sorted(theirs.get('timed_shapes') or []) != sorted(mine.get('timed_shapes') or []):
        return 'the reference timed other shapes'
    return None


def reuse_targets(path, step, summary, targets, own, settings=SEARCH_SETTINGS):
    if not path:
        return list(targets)
    try:
        source = opened(path)
        reason = search_cover(summaries(source, step), summary, settings)
    except Exception as error:
        source, reason = None, '%s: %s' % (type(error).__name__, error)
    if reason:
        summary['reference_not_used'] = dict(run=str(path), step=step, reason=reason)
        return list(targets)
    summary['competitors_from_reference'] = dict(run=source.name, path=str(path), step=step, cpu_model=run_cpu_model(source))
    return [own]


def tenant_holding(source, step):
    found = summaries(source, step)
    if not found or any(summary.get('exit_code') != 0 for summary in found):
        return None, 'the reference holds no summary of %s that exited 0' % step, []
    cases, lacking, invalid = set(), [], []
    for summary in found:
        planned = {'%s/%s' % (count, workload) for count in summary.get('tenant_counts') or [] for workload in summary.get('workloads') or []}
        cases |= planned
        for target in STOCK_COMPETITORS:
            check = (summary.get('verify') or {}).get(target)
            if not isinstance(check, dict):
                lacking.append('%s (not verified)' % target)
                continue
            if check.get('holds') is False:
                invalid.append(dict(case='isolation', target=target, reasons=[str(check.get('reason') or 'the verification did not pass')]))
                continue
            valid, named = set(), {}
            for block in summary.get('blocks') or []:
                if isinstance(block, dict) and block.get('timed') and block.get('target') == target:
                    if block.get('failure') == 'refused':
                        for workload in summary.get('workloads') or []:
                            named.setdefault('%s/%s' % (block.get('tenants'), workload), set()).add(
                                str(block.get('error') or 'the engine refused the tenant line'))
                    for run in block.get('runs') or []:
                        if not isinstance(run, dict):
                            continue
                        cell = '%s/%s' % (block.get('tenants'), run.get('workload'))
                        if run.get('valid') is True:
                            valid.add(cell)
                        elif (run.get('isolation') or {}).get('passed') is False:
                            named.setdefault(cell, set()).add(str(run.get('reason') or 'the isolation check failed'))
            lacking += ['%s on %s' % (target, case) for case in sorted(planned - valid - set(named))]
            invalid += [dict(case=case, target=target, reasons=sorted(named[case])) for case in sorted(set(named) - valid)]
    if lacking:
        return None, 'the reference summary of %s lacks a valid measurement of %s' % (step, ', '.join(lacking[:8])), []
    if not cases:
        return None, 'the reference summary of %s plans no tenant count' % step, []
    return sorted(cases), None, invalid
