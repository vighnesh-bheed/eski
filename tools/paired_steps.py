import importlib.util
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


shared = load('eski_reference_run', ROOT / 'bench/reference_run.py')
number, middle, spread = shared.number, shared.middle, shared.spread
UNREACHED = 'never reached recall'
OWN = '(not a competitor)'
ANN_RECALLS = (0.9, 0.95, 0.99)
SHIPPING_SCHEMA = 'eski-change-log-shipping-v1'
APPEND_STEP = 'change-log-append'
PATHS_SCHEMA = 'eski-vector-paths-v1'
LOADS = {None: 'searches as fast as they go', 0: 'no searches', 0.25: 'a quarter of the slowest search rate', 0.5: 'half of the slowest search rate'}
RATES = {None: 'as fast as it goes', 0.25: 'a quarter of the slowest rate', 0.5: 'half of the slowest rate'}
MIXED = (('Eski with one compute thread', 'eski-worker', ('redis', 'redis-one-worker')),
         ('Eski without compute threads', 'eski-inline', ('redis', 'redis-one-worker')),
         ('one compute thread against none ' + OWN, 'eski-worker', ('eski-inline',)),
         ('no compute threads against the earlier version ' + OWN, 'eski-inline', ('before',)),
         ('one compute thread against the earlier version ' + OWN, 'eski-worker', ('before',)))
RETRIEVAL = (('owner mode', 'eski-owners', ('redis-filter',)), ('Eski with the application filter', 'eski-filter', ('redis-filter',)),
             ('owner mode against the application filter on Eski ' + OWN, 'eski-owners', ('eski-filter',)))
APPEND = (('change log on against off ' + OWN, 'eski-on', ('eski-off',)), ('change log off against the earlier version ' + OWN, 'eski-off', ('before-off',)),
          ('change log on against the earlier version ' + OWN, 'eski-on', ('before-on',)))
ANN = (('', 'eski', ('redis',)),)
PATHS = (('AVX-512 kernels against the kernels without them ' + OWN, 'wide', ('narrow',)),
         ('the kernels without AVX-512 against themselves ' + OWN, 'narrow-again', ('narrow',)))


def percentile(values, wanted):
    for name, value in (values or {}).items():
        if re.fullmatch(r'p\d+(\.\d+)?', name) and float(name[1:]) == wanted:
            return number(value)
    return None


def measured(samples):
    good = [value for value, _ in samples if value is not None]
    return dict(median=middle(good), spread=spread(good), valid=len(good), planned=len(samples), client_limited=0,
                reasons=sorted({reason for _, reasons in samples for reason in reasons}))


class Cells:
    def __init__(self):
        self.found, self.notes = {}, {}

    def add(self, engine, case, quantity, unit, higher, value, reasons=()):
        self.found.setdefault((case, quantity, unit, higher), {}).setdefault(engine, []).append((value, [str(reason) for reason in reasons]))

    def entries(self, step, area, groups, **more):
        rows = []
        for (case, quantity, unit, higher), engines in self.found.items():
            for title, own, others in groups:
                others = [other for other in others if other in engines]
                if own not in engines or not others:
                    continue
                name = ', '.join(part for part in (title, case) if part)
                values = {'eski': measured(engines[own]), **{other: measured(engines[other]) for other in others}}
                notes = [self.notes[(engine, case)] for engine in (own, *others) if (engine, case) in self.notes]
                rows.append(dict(step=step, area=area, case=name, name=name, quantity=quantity, unit=unit, higher=higher, values=values, notes=notes, **more))
        return rows


def mixed(step, area, summaries):
    cells = Cells()
    for summary in summaries:
        for row in summary.get('rows') or []:
            case = 'labels and owners off' if row['mode'] == 'off' else row['mode']
            errors, where = row.get('errors') or [], '%s, %s' % (case, LOADS.get(row['fraction'], row['fraction']))
            for name, part in sorted((row.get('quick') or {}).items()):
                cells.add(row['engine'], '%s beside %s' % (name, where), 'p99', 'ms', False,
                          percentile(part.get('from_schedule_ms'), 99) if row['valid'] else None, errors)
            if row['fraction'] is None:
                cells.add(row['engine'], where, 'throughput', 'searches/s', True, number((row.get('slow') or {}).get('answered_per_s')) if row['valid'] else None, errors)
            elif row['fraction']:
                cells.add(row['engine'], 'searches, ' + where, 'p99', 'ms', False,
                          percentile((row.get('slow') or {}).get('latency_ms'), 99) if row['valid'] else None, errors)
        for row in summary.get('pages') or []:
            case = 'labels and owners off' if row['mode'] == 'off' else row['mode']
            for name, part in sorted(row['pages'].items()):
                wrong = ['%d wrong replies' % part['wrong_replies']] if part['wrong_replies'] else []
                cells.add(row['engine'], '%s alone, %s' % (name, case), 'p99', 'ms', False, None if wrong else percentile(part['latency_ms'], 99), wrong)
    return cells.entries(step, area, MIXED)


def retrieval(step, area, summaries):
    cells, recalls = Cells(), {}
    for summary in summaries:
        for row in summary.get('verification') or []:
            if number(row.get('recall_at_10')) is not None:
                recalls.setdefault((row['engine'], row['index'], row['hidden']), []).append(row['recall_at_10'])
        for row in summary.get('rows') or []:
            where = '%s index, %d hidden documents, %s' % (row['index'], row['hidden'], RATES.get(row['fraction'], row['fraction']))
            errors, cases = row.get('errors') or [], [where]
            if row['fraction'] is None:
                cells.add(row['engine'], where, 'throughput', 'requests/s', True, number(row.get('answered_per_s')) if row['valid'] else None, errors)
                rss = number((row.get('memory') or {}).get('rss_bytes'))
                cells.add(row['engine'], '%s index, %d hidden documents' % (row['index'], row['hidden']), 'bytes', 'bytes resident', False, rss)
            else:
                for name, part in sorted((row.get('by_kind') or {}).items()):
                    cases.append('%s, %s' % (name, where))
                    cells.add(row['engine'], cases[-1], 'p99', 'ms', False, percentile(part.get('latency_ms'), 99) if row['valid'] else None, errors)
            found = recalls.get((row['engine'], row['index'], row['hidden']))
            for case in cases if found else ():
                cells.notes[(row['engine'], case)] = '%s returned %.4f of the exact ten' % (row['engine'], middle(found))
    return cells.entries(step, area, RETRIEVAL)


def ann(step, area, summaries):
    cells, matched = Cells(), {target: Cells() for target in ANN_RECALLS}
    for row in [row for summary in summaries for row in (summary.get('rows') or []) + (summary.get('exclusions') or [])]:
        case, reason = '%s %s' % (row['dataset'], row['quantisation']), [row['reason']] if row.get('reason') else []
        points = row.get('points') or []
        cells.add(row['engine'], case, 'build', 's', False, number((row.get('insertion') or {}).get('seconds')), reason)
        cells.add(row['engine'], case, 'bytes', 'bytes resident per vector', False, number((row.get('bytes_per_vector') or {}).get('resident')), reason)
        for target in ANN_RECALLS:
            reached = [point['queries_per_s'] for point in points if point['recall'] >= target]
            why = reason or ([] if reached else ['%s %g in its sweep, best %.4f at ef %d' % (
                (UNREACHED, target) + max((point['recall'], point['ef']) for point in points))] if points else ['no point was measured'])
            matched[target].add(row['engine'], '%s at recall %g' % (case, target), 'throughput', 'queries/s', True, max(reached) if reached else None, why)
    found = cells.entries(step, area, ANN)
    for target, part in matched.items():
        found += part.entries(step, area, ANN, vectordb=True, target_recall=target)
    return found


def append(step, area, summaries):
    cells = Cells()
    for row in [row for summary in summaries for row in summary.get('rows') or [] if row.get('timed')]:
        engine, case = '%s-%s' % (row['engine'], 'on' if row['change_log'] else 'off'), 'labels and owners off' if row['mode'] == 'off' else row['mode']
        cells.add(engine, case, 'throughput', 'writes/s', True, number(row.get('successful_writes_per_s')))
        cells.add(engine, case, 'server CPU', 'us per write', False, number(row.get('server_cpu_s')) * 1e6 / row['writes'])
    return cells.entries(step, area, APPEND)


def paths_refusal(summary):
    problems = summary.get('problems') or []
    if problems or summary.get('exit_code') != 0:
        return ['the comparison failed its own checks: %s%s' % (problems[0] if problems else 'it did not finish', ' and %d more' % (len(problems) - 1) if len(problems) > 1 else '')]
    return []


def left_out(part, refused, same):
    if refused:
        return refused
    if part.get('wrong_replies'):
        return ['%d wrong replies' % part['wrong_replies']]
    return [part['reason']] if part.get('reached') is False else same or []


def paths(step, area, summaries):
    plain, matched = Cells(), {}
    for summary in summaries:
        refused = paths_refusal(summary)
        same = {row['case']: [row['reason']] for row in summary.get('excluded') or []}
        for row in summary.get('rows') or []:
            for case, part in sorted((row.get('cases') or {}).items()):
                reasons = left_out(part, refused, same.get(case))
                cells = matched.setdefault(part['recall_target'], Cells()) if 'recall_target' in part else plain
                for quantity, unit, higher, value in (('throughput', 'queries/s', True, number(part['queries_per_s'])),
                                                      ('server CPU', 'us per query', False, number(part['server_cpu_us_per_query'])),
                                                      ('p99', 'ms', False, percentile(part.get('latency_us'), 99))):
                    cells.add(row['variant'], case, quantity, unit, higher, None if reasons or value is None else value / 1000 if quantity == 'p99' else value, reasons)
                if 'recall_target' in part:
                    cells.notes[(row['variant'], case)] = '%s returned %.4f of the exact ten at ef %d' % (row['variant'], part['recall'], part['ef'])
            for case, part in sorted((row.get('builds') or {}).items()):
                reasons = left_out(part, refused, same.get(case))
                plain.add(row['variant'], case, 'server CPU', 's', False, None if reasons else number(part['server_cpu_s']), reasons)
    found = plain.entries(step, area, PATHS)
    for target, cells in matched.items():
        found += cells.entries(step, area, PATHS, vectordb=True, target_recall=target)
    return found


READERS = {PATHS_SCHEMA: paths, 'eski-search-mixed-v1': mixed, 'eski-shared-private-retrieval-v1': retrieval, 'eski-baseline-ann-benchmarks-v1': ann}


def summaries(source):
    found = {}
    for name in source.names():
        match = re.fullmatch(r'([a-z0-9-]+)/rep-\d+/(run/summary|result)\.json', name)
        if match and (match[2] == 'run/summary' or match[1] == APPEND_STEP):
            value = source.json(name)
            if isinstance(value, dict):
                found.setdefault((match[1], APPEND_STEP if match[1] == APPEND_STEP else value.get('schema')), []).append(value)
    return found


def entries(source, area):
    rows = []
    for (step, schema), values in sorted(summaries(source).items(), key=str):
        reader = append if schema == APPEND_STEP else READERS.get(schema)
        timed = [value for value in values if value.get('timed', True)]
        if reader and timed:
            rows += reader(step, area(source, step), timed)
    return rows


def shipping(source):
    return [row for (_, schema), values in summaries(source).items() if schema == SHIPPING_SCHEMA for value in values if value.get('timed')
            for row in value.get('medians') or []]


def vector_paths(source):
    rows = []
    for (step, schema), values in sorted(summaries(source).items(), key=str):
        for value in values if schema == PATHS_SCHEMA else ():
            if value.get('timed'):
                checked = value.get('verification') or {}
                rows.append(dict(step=step, complete=value.get('complete') is True and not paths_refusal(value), problems=paths_refusal(value) and (value.get('problems') or ['it did not finish']),
                                 incomplete=value.get('incomplete') or [], comparable=value.get('comparable'), kernels=checked.get('kernels'), received=checked.get('received'),
                                 cpu_flags=(value.get('processor') or {}).get('flags'), settings=value.get('settings'),
                                 compared=[] if paths_refusal(value) else value.get('compared') or [], excluded=value.get('excluded') or []))
    return rows


def paths_lines(rows):
    lines = ['', '## The AVX-512 vector kernels against the kernels without them', '', 'One binary with the setting on, divided by the same binary with it off: the median over the rounds, '
             'the lowest and the highest. Noise is how far the second run with the setting off moved from the first, the most over the rounds; a difference within it '
             'says nothing. No other server is compared.']
    for row in rows:
        lines += ['', '%s: %s.' % (row['step'], 'complete' if row['complete'] else 'NOT COMPLETE, so it supports no claim')]
        lines += ['- ' + reason for reason in [*row['problems'], *row['incomplete']]]
        found = {}
        for item in row['compared']:
            found.setdefault(item['case'], {})[item['quantity']] = item
        if found:
            lines += ['', '| Case | Kernels | Recall | Throughput | Noise | Server CPU | Noise | p99 | Noise |', '| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |']
        for case, parts in found.items():
            first = next(iter(parts.values()))
            cells = [case, '%s against %s' % tuple(reversed(first['kernels'])), '%.4f at ef %d' % (first['recall'], first['ef']) if 'recall' in first else '']
            for quantity in ('throughput', 'server CPU', 'p99'):
                part = parts.get(quantity)
                cells += ['%.3f (%.3f to %.3f)' % (part['wide_over_narrow'], part['lowest'], part['highest']), '%.1f %%' % (100 * part['narrow_against_itself'])] if part else ['', '']
            lines.append('| %s |' % ' | '.join(cells))
        lines += ['', 'Left out of the comparison:'] * bool(row['excluded']) + ['- %s: %s' % (item['case'], item['reason']) for item in row['excluded']]
    return lines


def shown(part):
    return '' if not isinstance(part, dict) else '%.4g (%.4g to %.4g)' % (part['median'], part['low'], part['high'])


def shipping_lines(rows):
    lines = ['', '## The change log on its way to a second copy', '', 'Median, lowest and highest over the repetitions. No other server is compared: this shows '
             'what following costs and how far behind the copy and the standby are.', '',
             '| Configuration | Backlog shipped, MiB/s | Standby replay, writes/s | Restore and start, s | Acknowledged writes lost with the primary | Age of the newest restored write, ms |',
             '| --- | ---: | ---: | ---: | ---: | ---: |']
    lines += ['| %s |' % ' | '.join([row['config']] + [shown(row.get(name)) for name in ('ship_mib_per_s', 'replay_writes_per_s', 'recovery_s', 'lost_writes',
                                                                                         'newest_restored_age_ms')]) for row in rows]
    lines += ['', '| Configuration | Writes/s | Copy behind, p99 ms | Standby behind, p99 ms | Write p99 while followed, ms | Write p99 alone, ms |',
              '| --- | ---: | ---: | ---: | ---: | ---: |']
    return lines + ['| %s |' % ' | '.join([row['config'], str(rate['rate'])] + [shown(rate.get(name)) for name in (
        'copy_lag_p99_ms', 'standby_lag_p99_ms', 'write_p99_shipped_ms', 'write_p99_alone_ms')]) for row in rows for rate in row['rates']]
