import argparse
import json
import os
from pathlib import Path
import sys

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'test/threading'))
import search_support as ss
import vsim_support as vs

EXPECTED = ROOT / 'test/search/scoped-expected.json'
SHOWN = 20


def capture(binary, threads, modes, seed):
    found = {'seed': seed, 'steps': ss.steps(), 'modes': {}}
    for mode in modes:
        server = vs.Server(binary, threads, mode)
        try:
            server.start()
            readers = ss.load(server.client(), mode, seed)
            found['modes'][mode] = {str(resp): ss.encode(ss.battery_replies(server, readers, resp)) for resp in ss.RESPS}
            jobs = vs.compute(server.client(), mode)['compute_jobs_submitted']
            if (jobs > 0) != (threads > 0):
                raise AssertionError('%s mode: %d searches left the coordinator with %d compute threads' % (mode, jobs, threads))
        finally:
            server.close()
    return found


def compare(expected, found):
    problems = []
    if expected.get('seed') != found['seed']:
        problems.append('the recorded replies use seed %r, this run used %r' % (expected.get('seed'), found['seed']))
    if expected.get('steps') != found['steps']:
        problems.append('the recorded requests differ from the requests of test/threading/search_support.py')
    for mode, protocols in found['modes'].items():
        recorded = expected.get('modes', {}).get(mode)
        if recorded is None:
            problems.append('no recorded replies for mode %s' % mode)
            continue
        for resp, rows in protocols.items():
            if resp not in recorded:
                problems.append('no recorded RESP%s replies for mode %s' % (resp, mode))
                continue
            for line in ss.differences(ss.decode(recorded[resp]), ss.decode(rows), SHOWN):
                problems.append('%s mode, RESP%s: %s' % (mode, resp, line))
    return problems


def main(argv=None):
    parser = argparse.ArgumentParser(description='Records the RESP2 and RESP3 replies of FT.SEARCH, FT.AGGREGATE and FT.HYBRID with scopes off, labels on and owners on, or checks them against a recording.')
    parser.add_argument('--server', type=Path, default=Path(os.environ.get('ESKI_SEARCH_SERVER', ROOT / 'bin/eski')))
    parser.add_argument('--compute-threads', type=int, default=0)
    parser.add_argument('--modes', default=','.join(ss.MODES), help='comma-separated modes: plain, labels, owners')
    parser.add_argument('--seed', type=int, default=0)
    parser.add_argument('--ports', default=os.environ.get('ESKI_SEARCH_PORTS', ''), help='inclusive port range such as 7200-7299; default: ESKI_SEARCH_PORTS, otherwise any free port')
    group = parser.add_mutually_exclusive_group()
    group.add_argument('--record', type=Path, help='write the replies to this file instead of checking them')
    group.add_argument('--expected', type=Path, default=EXPECTED, help='recorded replies to check against')
    args = parser.parse_args(argv)
    binary = args.server.resolve()
    modes = [mode for mode in args.modes.split(',') if mode]
    if not binary.is_file() or not 0 <= args.compute_threads <= 64 or not modes or set(modes) - set(ss.MODES):
        parser.error('an existing --server binary, a thread count from 0 through 64 and modes among %s are required' % ', '.join(ss.MODES))
    if args.record is None and not args.expected.is_file():
        parser.error('no recorded replies at %s; record them first with --record' % args.expected)
    vs.use_ports(args.ports)
    found = capture(binary, args.compute_threads, modes, args.seed)
    count = sum(len(rows) for protocols in found['modes'].values() for rows in protocols.values())
    if args.record is not None:
        args.record.write_text(json.dumps(found, indent=1, sort_keys=True) + '\n', encoding='ascii')
        print('recorded %d steps in %s with %d compute threads' % (count, args.record, args.compute_threads))
        return 0
    problems = compare(json.loads(args.expected.read_text(encoding='ascii')), found)
    for line in problems[:SHOWN]:
        print(line)
    if problems:
        print('%d of the replies differ from %s' % (len(problems), args.expected))
        return 1
    print('%d steps in %s answered as recorded with %d compute threads' % (count, ', '.join(modes), args.compute_threads))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
