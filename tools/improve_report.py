import argparse
import csv
import importlib.util
import io
import json
import math
import re
import sys
import tarfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


shared = load('eski_reference_run', ROOT / 'bench/reference_run.py')
Source, number, middle, spread, noise_floor = shared.Source, shared.number, shared.middle, shared.spread, shared.noise_floor
scorecard = load('eski_access_report', ROOT / 'tools/access_report.py')
paired = load('eski_paired_steps', ROOT / 'tools/paired_steps.py')
SCHEMA = 'eski-improve-report-v2'
REFERENCE_SCHEMA = shared.REFERENCE_SCHEMA
ESKI = shared.ESKI
SEARCH_SCHEMAS = ('eski-baseline-search-v1', 'eski-baseline-vector-sets-v1')
PERSISTENCE_SCHEMA = 'eski-baseline-persistence-v1'
VECTORDB_SCHEMA = 'eski-baseline-vector-databases-v1'
UNREACHED = paired.UNREACHED
TRACE_OF = {'stock': 'trace-stock', 'memory': 'trace-stock', 'search-hash': 'trace-search', 'search-json': 'trace-search', 'full-text': 'trace-search',
            'vector-search': 'trace-search', 'hybrid': 'trace-search', 'aggregate': 'trace-search', 'mixed': 'trace-search', 'json': 'trace-json',
            'vector-sets': 'trace-vector-sets', 'persistence': 'trace-persistence'}
STOCK_AREA = shared.STOCK_STEP
TRACE_LINE = re.compile(r'^\s*(\d+(?:\.\d+)?)%\s+(\S+)\s+(\S+)\s+\[[.k]\]\s+(\S.*?)\s*$')
TOP = 5
UNCOMPARED = ('stock-image',)
MEMTIER_STEP_MS = 0.004
PLAN = Path(__file__).resolve().parents[1] / 'bench/baseline.py'


def head_to_head():
    module = load('eski_baseline_plan', PLAN)
    steps = tuple(dict.fromkeys(module.MATCH_STEPS + (module.TENANT_STEP,)))
    return tuple(name for name in steps if not name.startswith('internal-') and name not in UNCOMPARED) + (module.PATHS_STEP,)


def step_area(source, step):
    summary = source.json('summary.json') or {}
    row = (summary.get('stages') or {}).get(step) or {}
    if isinstance(row.get('area'), str):
        return row['area']
    result = source.json(step + '/result.json') or {}
    if isinstance(result.get('area'), str):
        return result['area']
    return 'stock' if STOCK_AREA.match(step) else 'memory' if step == 'stock-fill' else 'unknown'


def entry(step, area, case, name, quantity, unit, higher, values):
    return dict(step=step, area=area, case=case, name=name, quantity=quantity, unit=unit, higher=higher, values=values)


def stock_cases(source):
    found = []
    for name in source.names():
        match = re.fullmatch(r'([a-z0-9-]+)/benchmark/results/measurements\.csv', name)
        if not match:
            continue
        step = match[1]
        annotated = {}
        result = source.json(step + '/result.json') or {}
        excluded = shared.excluded_reasons(result)
        for row in (((result.get('phases') or {}).get('benchmark') or {}).get('measurements') or []):
            if isinstance(row, dict) and 'client_limited' in (row.get('annotations') or []):
                annotated.setdefault((row.get('workload'), row.get('target')), 0)
                annotated[(row.get('workload'), row.get('target'))] += 1
        cells = {}
        for row in csv.DictReader(io.StringIO(source.text(name))):
            cell = cells.setdefault(row.get('case'), dict(name=row.get('name'), targets={}))
            target = cell['targets'].setdefault(row.get('target'), dict(ops=[], p99=[], states=[]))
            target['states'].append(row.get('state'))
            if row.get('state') == 'successful':
                target['ops'].append(number(row.get('ops_per_sec')))
                target['p99'].append(number(row.get('p99_ms')))
        for case, cell in sorted(cells.items()):
            for quantity, field, higher in (('throughput', 'ops', True), ('p99', 'p99', False)):
                values = {}
                for target, data in cell['targets'].items():
                    picked = [value for value in data[field] if value is not None]
                    values[target] = dict(median=middle(picked), spread=spread(picked), valid=len(picked), planned=len(data['states']),
                                          client_limited=annotated.get((case, target), 0),
                                          reasons=excluded.get((case, target)) or sorted({state for state in data['states'] if state != 'successful'}))
                found.append(entry(step, step_area(source, step), case, cell['name'], quantity, 'ops/s' if higher else 'ms', higher, values))
    return found


def fixed_rate_cases(source):
    found = []
    for name in source.names():
        match = re.fullmatch(r'([a-z0-9-]+)/result\.json', name)
        if not match or not STOCK_AREA.match(match[1]):
            continue
        record = (source.json(name) or {}).get('fixed_rate')
        if not isinstance(record, dict):
            continue
        rates = record.get('rates') if isinstance(record.get('rates'), dict) else {}
        cells = {}
        for cell in record.get('cells') or []:
            if isinstance(cell, dict) and isinstance(cell.get('workload'), str) and isinstance(cell.get('target'), str):
                rate = number(cell.get('requests_per_s')) or number((rates.get(cell['workload']) or {}).get('requests_per_s'))
                cells.setdefault((cell['workload'], rate), {})[cell['target']] = cell
        for (workload, rate), targets in sorted(cells.items(), key=lambda pair: (pair[0][0], -(pair[0][1] or 0))):
            if not rate:
                continue
            values = {}
            for target, cell in sorted(targets.items()):
                picked = [number(value) for value in cell.get('p99_ms_values') or []]
                values[target] = dict(median=number(cell.get('p99_ms_median')), spread=spread(picked), valid=int(cell.get('valid_repetitions') or 0),
                                      planned=int(cell.get('planned_repetitions') or 0), client_limited=int(cell.get('client_limited') or 0),
                                      reasons=[str(reason) for reason in cell.get('reasons') or []])
            case = '%s, p99 at %d requests/s' % (workload, rate)
            item = entry(match[1], step_area(source, match[1]), case, case, 'p99', 'ms', False, values)
            item['fixed_rate'] = dict(requests_per_s=rate, source=record.get('source'), client=(record.get('settings') or {}).get('client', 'memtier'),
                                      send_p99_ms={target: number(cell.get('send_p99_ms_median')) for target, cell in targets.items()},
                                      server_cpu_us_per_request={target: number(cell.get('server_cpu_us_per_request_median')) for target, cell in targets.items()})
            spent = ', '.join('%s %.2f' % (target, value) for target, value in sorted(item['fixed_rate']['server_cpu_us_per_request'].items())
                              if value is not None)
            if spent:
                item['notes'] = ['server CPU per request in microseconds at this rate (the CPU usage of the engine\'s container or server process over the rate\'s window): ' + spent]
            found.append(item)
    return found


def fill_cases(source):
    result = source.json('stock-fill/result.json')
    if not result:
        return []
    engines = [row for row in result.get('engines') or [] if isinstance(row, dict) and isinstance(row.get('target'), str)]
    found = []
    for quantity, field, unit, higher in (('bytes', 'bytes_per_key_rss', 'bytes per key, resident', False),
                                          ('bytes', 'bytes_per_key_used', 'bytes per key, used', False),
                                          ('bytes', 'bytes_per_key_peak_rss', 'bytes per key, peak resident', False),
                                          ('throughput', 'ops_per_sec', 'ops/s', True), ('p99', 'p99_ms', 'ms', False)):
        values = {}
        for row in engines:
            recorded = row.get('invalid_fields') if isinstance(row.get('invalid_fields'), dict) else {}
            invalid = dict(shared.fill_invalid_fields(row), **{str(key): str(reason) for key, reason in recorded.items()})
            value = number(row.get(field)) if row.get('status') == 'valid' and field not in invalid else None
            reasons = ([str(row.get('status'))] + ([str(row['error'])] if row.get('error') else [])) if row.get('status') != 'valid' else (
                [invalid[field]] if field in invalid else [])
            values[row['target']] = dict(median=value, spread=None, valid=int(value is not None), planned=1, client_limited=0, reasons=reasons)
        if any(value['median'] is not None for value in values.values()):
            found.append(entry('stock-fill', step_area(source, 'stock-fill'), 'fill', field, quantity, unit, higher, values))
    return found


NATIVE_NOTE = ('Eski ran as a native process and the competitors in containers, so the competitors\' figures also carry the container\'s '
               'seccomp filter and cgroup accounting: %s')
SUSTAINED_NOTE = ('p99 of the sustained window, which holds the periodic index upkeep of every engine; the ranking uses it in place of the '
                  'request-count window, whose p99 stays in the step summary')
SUSTAINED_ALONE = ('no competitor held a valid sustained window, so this sustained row is not compared and not ranked; the request-count row '
                   'of the same level stays in the ranking')
WINDOW_UNEXPLAINED = 'the window is marked not valid without a reason'


def window_reasons(found):
    counts = {}
    for reason in found:
        counts[reason] = counts.get(reason, 0) + 1
    return ['%d sustained window%s not valid: %s' % (count, '' if count == 1 else 's', reason) for reason, count in sorted(counts.items())]


def native_reason(summaries):
    for summary in summaries:
        runtime = summary.get('eski_container')
        if isinstance(runtime, dict) and runtime.get('native'):
            return str(runtime.get('reason') or 'the step had no Eski image')
    return None


def search_cases(source):
    found = []
    by_step = {}
    for name in source.names():
        match = re.fullmatch(r'([a-z0-9-]+)/rep-\d+/run/summary\.json', name)
        if match:
            by_step.setdefault(match[1], []).append(name)
    for step, names in sorted(by_step.items()):
        rows, persistence, tenants, searched, native_steps = [], [], [], [], set()
        for name in names:
            summary = source.json(name)
            if not summary:
                continue
            if not summary.get('eski_image'):
                native_steps.add(summary.get('schema'))
            if summary.get('schema') == PERSISTENCE_SCHEMA:
                persistence += [row for row in summary.get('rows') or [] if isinstance(row, dict) and row.get('timed', True)]
            elif summary.get('schema') == scorecard.TENANT_SCHEMA:
                tenants.append(summary)
            elif summary.get('schema') in SEARCH_SCHEMAS or (summary.get('schema') is None and summary.get('reference')):
                rows += [row for row in summary.get('rows') or [] if isinstance(row, dict)]
                searched.append(summary)
        area = step_area(source, step)
        if persistence:
            entries = persistence_cases(step, area, persistence)
            found += noted(entries, NATIVE_NOTE % 'the persistence comparison starts Eski natively') if PERSISTENCE_SCHEMA in native_steps else entries
        if tenants:
            entries = scorecard.tenant_entries(step, area, tenants)
            if scorecard.TENANT_SCHEMA in native_steps:
                noted([item for item in entries if item.get('against_competitors')], NATIVE_NOTE % 'the tenant comparison starts Eski natively')
            found += entries
        if not rows:
            continue
        native = native_reason(searched)
        start = len(found)
        cells = {}
        limited = {}
        slow = {}
        windows = {}
        sustained = set()
        for row in rows:
            target, variant = row.get('target'), row.get('variant', 'index')
            levels = row.get('levels')
            if levels is None and 'successful_requests_per_s' in row:
                levels = [dict(connections=1, successful_requests_per_s=row['successful_requests_per_s'], by_shape=row.get('by_command') or {},
                               client_limited=row.get('client_limited'), slowest=row.get('slowest'))]
            for window, group in (('', levels or []), (', sustained', row.get('sustained') or [])):
                for level in group:
                    connections = level.get('connections')
                    valid = not window or level.get('window_valid') is not False
                    why = str(level.get('window_invalid') or WINDOW_UNEXPLAINED)
                    key = ('%s, %s connections%s' % (variant, connections, window), 'requests/s', True, 'throughput')
                    cells.setdefault(key, {}).setdefault(target, []).append(number(level.get('successful_requests_per_s')) if valid else None)
                    if not valid:
                        windows.setdefault((key[0], target), []).append(why)
                    if level.get('client_limited') is True:
                        limited[(variant, connections, target)] = limited.get((variant, connections, target), 0) + 1
                    for shape, item in sorted((level.get('by_shape') or {}).items()):
                        key = ('%s, %s, %s connections%s' % (shape, variant, connections, window), 'us', False, 'p99')
                        cells.setdefault(key, {}).setdefault(target, []).append(number((item.get('latency_us') or {}).get('p99')) if valid else None)
                        if not valid:
                            windows.setdefault((key[0], target), []).append(why)
                        if window and valid:
                            sustained.add((shape, variant, connections, target))
                        if valid:
                            gather_slow(slow.setdefault((key[0], target), dict(by_shape={}, examples=[], requests=0)), level.get('slowest'), shape)
            for field in ('bytes_per_document', 'index_bytes', 'bytes_per_element'):
                if number(row.get(field)) is not None:
                    key = ('%s, %s' % (field, variant), 'bytes', False, 'bytes')
                    cells.setdefault(key, {}).setdefault(target, []).append(number(row.get(field)))
        short = {'%s, %s, %s connections' % (shape, variant, connections) for shape, variant, connections, target in sustained
                 if target in ESKI and any((shape, variant, connections, other) in sustained for other in {item[3] for item in sustained} - set(ESKI))}
        for (case, unit, higher, quantity), targets in sorted(cells.items()):
            if quantity == 'p99' and case in short:
                continue
            values = {}
            for target, data in targets.items():
                variant, _, rest = case.partition(', ')
                connections = rest.split(' ')[0] if quantity == 'throughput' else None
                count = sum(times for (v, c, t), times in limited.items() if t == target and v == variant and str(c) == connections)
                values[target] = dict(median=middle(data), spread=spread(data), valid=len([v for v in data if v is not None]), planned=len(data),
                                      client_limited=count)
                if windows.get((case, target)):
                    values[target]['reasons'] = window_reasons(windows[(case, target)])
            item = entry(step, area, case, case, quantity, unit, higher, values)
            if quantity == 'p99':
                item['slow'] = {target: slow_view(slow.get((case, target))) for target in targets if slow.get((case, target))}
            if case.endswith(', sustained'):
                item['sustained'] = True
                if quantity == 'p99':
                    item['notes'] = [SUSTAINED_NOTE]
            found.append(item)
        if native:
            noted(found[start:], NATIVE_NOTE % native)
    return found


def noted(items, note):
    for item in items:
        item['notes'] = list(item.get('notes') or []) + [note]
    return items


def gather_slow(into, slowest, shape):
    if not isinstance(slowest, dict):
        return
    into['requests'] += int(number(slowest.get('requests')) or 0)
    for name, row in (slowest.get('by_shape') or {}).items():
        if isinstance(row, dict):
            into['by_shape'][name] = into['by_shape'].get(name, 0) + int(number(row.get('requests')) or 0)
    into['examples'] += [example for example in ((slowest.get('examples_by_shape') or {}).get(shape) or []) if isinstance(example, dict)]


def slow_view(found):
    total = found['requests']
    if not total:
        return None
    shares = sorted(((name, count / total) for name, count in found['by_shape'].items() if count), key=lambda pair: (-pair[1], pair[0]))
    examples = sorted(found['examples'], key=lambda example: -(number(example.get('latency_us')) or 0))[:3]
    return dict(requests=total, shapes=[dict(shape=name, share=share) for name, share in shares],
                examples=[{key: example.get(key) for key in ('shape', 'latency_us', 'at_ms', 'cycle', 'request')} for example in examples])


def persistence_cases(step, area, rows):
    cells = {}
    for row in rows:
        target = row.get('target')
        if row.get('kind') == 'snapshot':
            for field in ('load_seconds', 'save_seconds', 'bgsave_seconds', 'restart_seconds', 'load_log_seconds'):
                cells.setdefault(('snapshot ' + field, 's', False, 'seconds'), {}).setdefault(target, []).append(number(row.get(field)))
            for field in ('file_bytes', 'bytes_per_key'):
                cells.setdefault(('snapshot ' + field, 'bytes', False, 'bytes'), {}).setdefault(target, []).append(number(row.get(field)))
        elif row.get('kind') == 'log':
            for field in ('rewrite_seconds', 'restart_written_seconds', 'restart_rewritten_seconds'):
                cells.setdefault(('log ' + field, 's', False, 'seconds'), {}).setdefault(target, []).append(number(row.get(field)))
            for field in ('log_bytes', 'rewritten_log_bytes'):
                cells.setdefault(('log ' + field, 'bytes', False, 'bytes'), {}).setdefault(target, []).append(number(row.get(field)))
        elif row.get('kind') == 'append':
            seconds, writes = number(row.get('seconds')), number(row.get('writes'))
            rate = writes / seconds if seconds and writes else None
            cells.setdefault(('append fsync %s' % row.get('fsync'), 'writes/s', True, 'throughput'), {}).setdefault(target, []).append(rate)
            cells.setdefault(('append fsync %s aof_bytes' % row.get('fsync'), 'bytes', False, 'bytes'), {}).setdefault(target, []).append(number(row.get('aof_bytes')))
    found = []
    for (case, unit, higher, quantity), targets in sorted(cells.items()):
        values = {target: dict(median=middle(data), spread=spread(data), valid=len([v for v in data if v is not None]), planned=len(data), client_limited=0)
                  for target, data in targets.items()}
        if any(value['median'] is not None for value in values.values()):
            found.append(entry(step, area, case, case, quantity, unit, higher, values))
    return found


def vectordb_cases(source):
    found = []
    for name in source.names():
        match = re.fullmatch(r'([a-z0-9-]+)/rep-\d+/run/summary\.json', name)
        if not match:
            continue
        summary = source.json(name)
        if not summary or summary.get('schema') != VECTORDB_SCHEMA:
            continue
        area = step_area(source, match[1])
        for cell in summary.get('cells') or []:
            if not isinstance(cell, dict) or not isinstance(cell.get('values'), dict) or not isinstance(cell.get('case'), str):
                continue
            values = {}
            for target, value in cell['values'].items():
                if isinstance(value, dict):
                    values[target] = dict(median=number(value.get('median')), spread=number(value.get('spread')), valid=int(value.get('valid') or 0),
                                          planned=int(value.get('planned') or 0), client_limited=int(value.get('client_limited') or 0),
                                          reasons=[str(reason) for reason in value.get('reasons') or []])
            item = entry(match[1], area, cell['case'], cell.get('name') or cell['case'], cell.get('quantity'), cell.get('unit'), bool(cell.get('higher')),
                         values)
            item.update(vectordb=True, target_recall=number(cell.get('target_recall')))
            found.append(item)
    return found


def recall_matched(row, values, target):
    own = values.get(row['eski']) or {}
    reasons = [str(reason) for reason in own.get('reasons') or []]
    competitors = [name for name in values if name not in ESKI]
    unreached = sorted(name for name in competitors if not usable(values[name])
                       and any(str(reason).startswith(UNREACHED) for reason in values[name].get('reasons') or []))
    notes = list(row['missing'])
    if not usable(own) and reasons:
        notes.append('Eski: ' + '; '.join(reasons))
    if target is not None and row['best'] is None and unreached and len(unreached) == len(competitors):
        if usable(own):
            notes.append('Eski reaches recall %g and %s do not in their sweeps: a lead' % (target, ', '.join(unreached)))
            row.update(loss=0.0, ratio=None)
        elif any(reason.startswith(UNREACHED) for reason in reasons):
            notes.append('no engine reached recall %g in its sweep' % target)
            row.update(loss=1.0, ratio=None)
    row.update(missing=notes, target_recall=target)
    return row


def usable(row):
    return bool(row) and row['median'] is not None and row['median'] > 0


def comparisons(step, area, case, name, quantity, unit, higher, values, across=None):
    competitors = {target: row for target, row in values.items() if target not in ESKI and usable(row)}
    missing = sorted(target for target in values if target not in ESKI and target not in competitors)
    where = ' in the reference run' if across is not None else ''
    named = ', '.join('%s%s' % (target, ' (%s)' % ', '.join(values[target].get('reasons')) if values[target].get('reasons') else '') for target in missing)
    rows = []
    best = (max if higher else min)(competitors, key=lambda target: competitors[target]['median']) if competitors else None
    theirs = competitors.get(best) or dict(median=None, spread=None, valid=0, planned=0, client_limited=0)
    for mine in ESKI:
        own = values.get(mine)
        if own is None:
            continue
        notes = []
        if not usable(own):
            notes.append('Eski had no valid measurement')
        if best is None:
            notes.append('no competitor had a valid measurement%s' % where + (': %s' % named if missing else ''))
        elif missing:
            notes.append('%s had no valid measurement%s' % (named, where))
        if usable(own) and best is not None:
            ratio = own['median'] / theirs['median']
            loss = 1 / ratio if higher else ratio
        else:
            ratio, loss = None, math.inf
        row = dict(step=step, area=area, case=case, name=name, quantity=quantity, unit=unit, higher_is_better=higher, eski=mine,
                   eski_value=own['median'], best=best, best_value=theirs['median'], ratio=ratio, loss=loss, eski_spread=own['spread'],
                   best_spread=theirs['spread'], eski_valid=own['valid'], eski_planned=own['planned'], best_valid=theirs['valid'],
                   best_planned=theirs['planned'], client_limited=own['client_limited'] + theirs['client_limited'], engines=sorted(values),
                   missing=notes, not_valid={target: list(values[target].get('reasons') or []) for target in missing},
                   compared_across_runs=across is not None)
        if across is not None:
            row.update(across)
        rows.append(row)
    return rows


def step_reference(source, step):
    names = [step + '/result.json'] + [name for name in source.names() if re.fullmatch(re.escape(step) + r'/rep-\d+/run/summary\.json', name)]
    for name in names:
        if name not in source.files:
            continue
        value = source.json(name) or {}
        for key in ('competitors_from_reference', 'reference_not_used'):
            if isinstance(value.get(key), dict):
                return key, value[key]
    return None, None


def borrowed_steps(source):
    summary = source.json('summary.json') or {}
    found = {}
    for name, stage in (summary.get('stages') or {}).items():
        competitors = stage.get('competitors') if isinstance(stage, dict) else None
        if isinstance(competitors, dict) and competitors.get('source') == 'reference':
            kind, named = step_reference(source, name)
            if kind == 'reference_not_used':
                continue
            found[name] = dict(competitors, run=named['run']) if kind and isinstance(named.get('run'), str) else competitors
    return found


def trace_tops(source, prefix=''):
    tops = {}
    for name in source.names():
        match = re.fullmatch(r'(trace-[a-z0-9-]+)/.*report\.txt', name)
        if not match or name.endswith('report-children.txt') or match[1] in tops:
            continue
        rows = []
        for line in source.text(name).splitlines():
            found = TRACE_LINE.match(line)
            if found and not found[4].startswith('0x'):
                rows.append(dict(percent=float(found[1]), command=found[2], object=found[3], symbol=found[4]))
            if len(rows) == TOP:
                break
        if rows:
            tops[match[1]] = dict(rows=rows, file=prefix + name)
    return tops


def gather(source):
    return stock_cases(source) + fixed_rate_cases(source) + fill_cases(source) + search_cases(source) + vectordb_cases(source) + paired.entries(source, step_area)


def calibration_of(source):
    result = source.json('match-calibration/rep-01/result.json')
    if not result:
        return None
    return dict(host_differs=result.get('host_differs'), findings=result.get('findings') or [], reference=(result.get('reference') or {}).get('run'),
                exit_code=result.get('exit_code'))


def rank(source, traces=None, reference=None):
    given = [] if reference is None else list(reference) if isinstance(reference, (list, tuple)) else [reference]
    borrowed = borrowed_steps(source)
    by_run = {}
    for other in given:
        by_run.setdefault(other.name, other)
    theirs = {}
    for name, other in by_run.items():
        steps = {step for step, recorded in borrowed.items() if recorded.get('run') == name}
        if not steps:
            continue
        for item in gather(other):
            if item['step'] in steps:
                theirs[(name, item['step'], item['case'], item['name'], item['quantity'])] = item
    cpus = {name: shared.run_cpu_model(other) for name, other in by_run.items()}
    unmatched = {}
    run_cpu = shared.run_cpu_model(source)
    rows = []
    for item in gather(source):
        values, across = item['values'], None
        recorded = borrowed.get(item['step'])
        if recorded and not any(target not in ESKI for target in values):
            name = recorded.get('run')
            if name not in by_run:
                unmatched[item['step']] = name
            else:
                other = theirs.get((name, item['step'], item['case'], item['name'], item['quantity']))
                values = dict(values, **{target: value for target, value in (other['values'] if other else {}).items() if target not in ESKI})
                across = dict(run=source.name, reference_run=name, cpu_model=run_cpu, reference_cpu_model=cpus[name])
        found = comparisons(item['step'], item['area'], item['case'], item['name'], item['quantity'], item['unit'], item['higher'], values, across)
        if item.get('vectordb'):
            found = [recall_matched(row, values, item.get('target_recall')) for row in found]
        for row in found:
            notes = list(item.get('notes') or [])
            if item.get('sustained'):
                own = values.get(row['eski']) or {}
                if not usable(own) and own.get('reasons'):
                    notes.insert(0, 'Eski: ' + '; '.join(own['reasons']))
                if row['best'] is None:
                    row.update(loss=None, ratio=None, comparable=False)
                    notes = [SUSTAINED_ALONE] + [note for note in notes if note != SUSTAINED_NOTE]
            row['missing'] = row['missing'] + notes
            if item.get('fixed_rate'):
                row['fixed_rate'] = item['fixed_rate']
            slow = item.get('slow') or {}
            if row['quantity'] == 'p99' and (slow.get(row['eski']) or slow.get(row['best'])):
                row['slowest_one_percent'] = dict(eski=slow.get(row['eski']), best=slow.get(row['best']))
        rows += found
    floor = noise_floor(source)
    tops = trace_tops(source)
    if traces is not None:
        for key, value in trace_tops(traces, traces.name + '/').items():
            tops.setdefault(key, value)
    for row in rows:
        width = max([value for value in (floor['floor'] if floor else None, row['eski_spread'], row['best_spread']) if value is not None] or [0])
        paced = (row.get('fixed_rate') or {}).get('client') == 'paced'
        if row['quantity'] == 'p99' and row['unit'] == 'ms' and not paced and (STOCK_AREA.match(row['step']) or row['step'] == 'stock-fill') and row['best_value']:
            width = max(width, MEMTIER_STEP_MS / row['best_value'])
        row['noise_floor'] = floor['floor'] if floor else None
        row['noise'] = width
        row['within_noise'] = abs(row['ratio'] - 1) <= width if width and row['ratio'] is not None else None
        trace = tops.get(TRACE_OF.get(row['area'], ''))
        row['trace'] = trace['rows'] if trace else []
        row['trace_file'] = trace['file'] if trace else None
    rows.sort(key=lambda row: (math.inf if row['loss'] is None else -row['loss'], row['step'], row['case'], row['quantity'], row['eski']))
    for index, row in enumerate(rows, 1):
        row['rank'] = index
    summary = source.json('summary.json') or {}
    read = sorted({row['step'] for row in rows})
    timed = sorted(name for name, stage in (summary.get('stages') or {}).items() if isinstance(stage, dict) and stage.get('kind') == 'baseline')
    expected = head_to_head()
    head = [name for name in timed if name in expected and name not in read]
    for row in rows:
        stage = (summary.get('stages') or {}).get(row['step']) or {}
        row['step_exit_code'] = stage.get('exit_code')
        row['step_state'] = stage.get('state')
    return dict(schema=SCHEMA, run=source.name, plan_profile=(summary.get('plan') or {}).get('profile'), qualified=summary.get('qualified'),
                rehearsal=summary.get('rehearsal'), noise_floor=floor, comparisons=rows, steps_read=read, timed_steps_without_comparison=head,
                traces={key: value['file'] for key, value in tops.items()}, cpu_model=run_cpu,
                reference=dict(run=given[0].name, cpu_model=cpus[given[0].name]) if len(given) == 1 else None,
                references=[dict(run=name, cpu_model=cpus[name]) for name in by_run],
                steps_compared_across_runs=sorted(name for name in borrowed if name not in unmatched),
                competitors_by_step={name: recorded.get('run') for name, recorded in sorted(borrowed.items()) if name not in unmatched},
                steps_needing_their_reference=dict(sorted(unmatched.items())), calibration=calibration_of(source), access=scorecard.section(source, rows), shipping=paired.shipping(source),
                vector_paths=paired.vector_paths(source),
                rule='ratio is Eski divided by the best competitor of the same case: the highest throughput, the lowest p99 and the lowest bytes; '
                     'loss is how many times worse Eski is (best over Eski for throughput, Eski over best otherwise), and rows are sorted by '
                     'loss, worst first; a row where Eski or every competitor has no valid measurement has an infinite loss and comes first; '
                     'noise is the larger of the run\'s A/A noise floor and the relative spread of either engine\'s repetitions, and '
                     'within_noise says whether the ratio lies within it; a step whose competitors were not measured in this run compares '
                     'Eski\'s numbers here with the competitor numbers of the reference run, and its rows say so; a stock row "p99 at N requests/s" '
                     'compares every engine under the same offered load from the evenly paced open-loop client, measured from each request\'s '
                     'scheduled send; memtier reports percentiles on a 4 us grid, so for a memtier p99 row of a stock step or the fill one grid step '
                     'counts as noise; where a JSON step has a sustained window that holds a valid value for Eski and a competitor, its p99 rows '
                     'replace the request-count window\'s p99 rows, and a sustained row, requests per second or p99, for which no competitor holds a valid window has no loss, is marked not comparable and comes last, while every window that is not valid is named with its own reason; a p99 row where Eski is behind names the shapes of Eski\'s slowest one percent '
                     'of all requests at that level and the slowest requests of the row\'s shape')


def cell(value, digits=3):
    if value is None:
        return ''
    if isinstance(value, float):
        if math.isinf(value):
            return 'inf'
        return ('%.' + str(digits) + 'g') % value
    return str(value).replace('|', '\\|')


def markdown(report):
    lines = ['# Where to improve: %s' % report['run'], '',
             'Plan profile %s; %s.' % (report['plan_profile'] or 'unknown', 'qualified' if report['qualified'] else 'not qualified'), '',
             report['rule'] + '.', '']
    calibration = report.get('calibration')
    if calibration and calibration.get('host_differs'):
        lines += ['Calibration: this host differs from the reference run: %s.' % '; '.join(calibration['findings']), '']
    elif calibration:
        lines += ['Calibration: this host matches the reference run %s within the noise floor.' % (calibration.get('reference') or ''), '']
    if report.get('steps_compared_across_runs'):
        cpus = {row['run']: row.get('cpu_model') for row in report.get('references') or []}
        by_step = report.get('competitors_by_step') or {}
        for run in dict.fromkeys(by_step[step] for step in report['steps_compared_across_runs'] if step in by_step):
            lines += ['Compared across runs: %s, Eski from %s (CPU %s) against the competitors of %s (CPU %s).' % (
                ', '.join(step for step in report['steps_compared_across_runs'] if by_step.get(step) == run), report['run'],
                report.get('cpu_model') or 'unknown', run, cpus.get(run) or 'unknown'), '']
    if report.get('steps_needing_their_reference'):
        lines += ['Steps whose competitor numbers live in a reference run that was not given: %s.' % ', '.join(
            '%s (%s)' % (step, run) for step, run in report['steps_needing_their_reference'].items()), '']
    floor = report['noise_floor']
    lines.append('Run noise floor: %s.' % ('%s from %s, its fixed-rate rows measured with the %s client' % (
        cell(floor['floor']), floor['source'], floor.get('client') or shared.FLOOR_CLIENT_BEFORE) if floor else 'none recorded'))
    if report['timed_steps_without_comparison']:
        lines.append('Timed steps this report does not read: %s.' % ', '.join(report['timed_steps_without_comparison']))
    lines += ['', '| Rank | Step | Case | Quantity | Engines | Eski | Value | Best competitor | Value | Ratio | Loss | Noise | Within noise | Notes | Top functions of the area |',
              '| ---: | --- | --- | --- | --- | --- | ---: | --- | ---: | ---: | ---: | ---: | --- | --- | --- |']
    for row in report['comparisons']:
        notes = list(row.get('missing') or [])
        if row.get('compared_across_runs'):
            notes.append('compared across runs: competitors from %s' % row.get('reference_run'))
        if row['client_limited']:
            notes.append('client limited in %d repetitions' % row['client_limited'])
        if row.get('step_exit_code') not in (0, None):
            notes.append('step %s with exit %s' % (row.get('step_state') or 'failed', row['step_exit_code']))
        if row['eski_valid'] < row['eski_planned'] or row['best_valid'] < row['best_planned']:
            notes.append('valid %d/%d and %d/%d' % (row['eski_valid'], row['eski_planned'], row['best_valid'], row['best_planned']))
        behind = row['quantity'] == 'p99' and row['ratio'] is not None and row['ratio'] > 1
        if behind and (row.get('slowest_one_percent') or {}).get('eski'):
            notes.append(slow_note(row['slowest_one_percent']['eski']))
        top = '; '.join('%s %.1f%%' % (item['symbol'], item['percent']) for item in row['trace'][:3])
        lines.append('| %d | %s | %s | %s (%s) | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s | %s |' % (
            row['rank'], row['step'], cell(row['case']), row['quantity'], row['unit'], ', '.join(row['engines']), row['eski'], cell(row['eski_value']),
            row['best'] or '', cell(row['best_value']), cell(row['ratio']), cell(row['loss']), cell(row['noise']),
            '' if row['within_noise'] is None else 'yes' if row['within_noise'] else 'no', '; '.join(notes), cell(top)))
    lines += paired.shipping_lines(report['shipping']) if report.get('shipping') else []
    lines += paired.paths_lines(report['vector_paths']) if report.get('vector_paths') else []
    lines += scorecard.markdown_lines(report['access']) if report.get('access') else []
    return '\n'.join(lines) + '\n'


def slow_note(slow):
    shapes = ', '.join('%s %.0f%%' % (item['shape'], 100 * item['share']) for item in slow['shapes'][:4])
    examples = '; '.join('%s %s us at %s ms: %s' % (example.get('shape'), cell(number(example.get('latency_us')), 4),
                                                    cell(number(example.get('at_ms')), 4), str(example.get('request')).replace('|', '\\|'))
                         for example in slow['examples'][:2])
    return 'Eski\'s slowest 1%% of all requests at this level (%d over the repetitions), by shape: %s%s' % (
        slow['requests'], shapes, '; slowest of this shape: ' + examples if examples else '')


def portable(report):
    rows = []
    for row in report['comparisons']:
        rows.append(dict(row, loss=None, loss_infinite=True) if isinstance(row['loss'], float) and math.isinf(row['loss']) else dict(row, loss_infinite=False))
    return dict(report, comparisons=rows)


def reference(source):
    return shared.reference_record(source)


def main():
    parser = argparse.ArgumentParser(description='Read a run directory or its main bundle and write the ranked table of every timed comparison '
                                     '(rank), or the reference record the match profile calibrates against (reference).')
    parser.add_argument('mode', choices=('rank', 'reference'))
    parser.add_argument('run', type=Path, help='a run directory or its main bundle RUN.tar.gz')
    parser.add_argument('--out', type=Path, required=True, help='rank: a new directory for improve.md and improve.json; reference: the JSON file to write')
    parser.add_argument('--traces', type=Path, help='rank: another run directory or bundle whose trace steps give the top functions when this run has none')
    parser.add_argument('--reference', type=Path, action='append',
                        help='rank: a reference run directory or bundle whose competitor numbers this run reused, and may be given more than '
                             'once; each step whose result names a given run compares across runs with that run\'s competitor numbers')
    args = parser.parse_args()
    try:
        source = Source(args.run)
        if args.mode == 'reference':
            value = reference(source)
            args.out.write_text(json.dumps(value, indent=1, sort_keys=True) + '\n')
            print('reference written to %s' % args.out)
            return 0
        report = rank(source, Source(args.traces) if args.traces else None, [Source(path) for path in args.reference or []] or None)
        args.out.mkdir(parents=True, exist_ok=False)
        (args.out / 'improve.json').write_text(json.dumps(portable(report), indent=1, sort_keys=True, allow_nan=False) + '\n')
        (args.out / 'improve.md').write_text(markdown(report))
        print('%d comparisons ranked in %s' % (len(report['comparisons']), args.out))
        return 0
    except (OSError, ValueError, KeyError, tarfile.TarError) as error:
        print(error, file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main())
