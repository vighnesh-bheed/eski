import argparse
import hashlib
import importlib.util
import json
from pathlib import Path
import platform
import sys


sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
PACKAGE = Path(__file__).resolve().parent
FAMILIES = {
    'vectors': ['src/vset_threads.odin', 'src/compute_integration.odin', 'src/compute/pool.odin', 'src/cmd_vset.odin',
                'src/store.odin', 'src/lazyfree.odin', 'src/vsettype/vset.odin'],
    'search': ['src/search_threads.odin', 'src/search_walk.odin', 'src/search_hashes.odin', 'src/search_registry.odin',
               'src/ftindex/ftindex.odin', 'src/ftindex/document.odin', 'src/compute_integration.odin',
               'src/compute/pool.odin', 'src/acl.odin', 'src/owner_commands.odin', 'src/keyspace_owners_forget.odin'],
}


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def module(name):
    spec = importlib.util.spec_from_file_location('pins_' + name, PACKAGE / (name + '.py'))
    loaded = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = loaded
    spec.loader.exec_module(loaded)
    return loaded


def main():
    parser = argparse.ArgumentParser(description='Bounded exhaustive models of the pin protocols of vector set and index searches.')
    parser.add_argument('--output', required=True, type=Path)
    parser.add_argument('--server', type=Path, default=ROOT / 'bin/eski')
    parser.add_argument('--tsan-server', type=Path)
    args = parser.parse_args()
    if not args.output.is_absolute():
        parser.error('--output must be an absolute path')
    output = args.output.resolve()
    if output in (ROOT, PACKAGE) or output in PACKAGE.parents or PACKAGE in output.parents:
        parser.error('output must be outside the public verification sources')
    output.mkdir(parents=True, exist_ok=True)
    receipt = output / 'receipt.json'
    receipt.unlink(missing_ok=True)
    failure = output / 'failure.json'
    failure.unlink(missing_ok=True)
    try:
        tools = {str(p.relative_to(ROOT)): digest(p) for p in sorted(PACKAGE.iterdir()) if p.is_file()}
        sources = {name: digest(ROOT / name) for names in FAMILIES.values() for name in names}
        explorer = module('explorer')
        models = {name: explorer.verify(module(name)) for name in FAMILIES}
        (output / 'models.json').write_text(json.dumps(models, indent=2) + '\n')
        families = {name: {'exhausted': model['exhausted'], 'states': model['states'], 'edges': model['edges'],
                           'scenarios': model['scenario_count'], 'bounds': model['bounds'],
                           'mutant_witnesses': model['rejected_mutants'],
                           'invariant_coverage': model['invariant_coverage'],
                           'transition_coverage': model['transition_coverage'], 'modelled_sources': FAMILIES[name]}
                    for name, model in models.items()}
        totals = {field: sum(family[field] for family in families.values()) for field in ('states', 'edges', 'scenarios')}
        result = {'success': True, 'area': 'pins', 'exhausted': all(family['exhausted'] for family in families.values()),
                  **totals, 'invariants': {name: model['invariants'] for name, model in models.items()},
                  'families': families, 'tool_sha256': tools, 'source_sha256': sources,
                  'versions': {'python': platform.python_version()},
                  'limits': ['The models are bounded transition systems, not formal refinements of the executable.',
                             'Vector set jobs read one set each; a flush acts on every set; a forget is modelled as closing the owner connections before its writes.',
                             'The walks of an index search are one step over all its partitions; the comparison of its query, options and configuration is left to the unit tests.',
                             'No actual implementation check runs here; the unit tests and the threading drivers exercise the code.',
                             'No weak-memory, unbounded concurrency, out-of-memory or performance claim.']}
        receipt.write_text(json.dumps(result, indent=2) + '\n')
        print(json.dumps({'success': True, 'area': 'pins', **totals,
                          'families': {name: {'states': family['states'], 'edges': family['edges'],
                                              'scenarios': family['scenarios'],
                                              'mutants': sorted(family['mutant_witnesses'])}
                                       for name, family in families.items()}, 'receipt': str(receipt)}))
    except BaseException as error:
        failure.write_text(json.dumps({'success': False, 'area': 'pins', 'error': str(error)}, indent=2) + '\n')
        raise


if __name__ == '__main__':
    main()
