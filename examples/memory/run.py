import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
STORY = json.loads((HERE / 'story.json').read_text())
VERIFIED = HERE / 'verified.json'


def walk(steps, scope=None):
    for step in steps:
        inner = step['scope'] if step['do'] == 'enter' else scope
        yield step, scope
        yield from walk(step.get('steps', ()), inner)


def fill(step):
    def put(number):
        value = {**step['value'], 'text': step['value']['text'].replace('{n}', str(number))}
        return ['JSON.SET', step['key'].replace('{n}', str(number)), '$', json.dumps(value)]
    numbers = range(1, step['count'] + 1)
    for start in range(0, step['count'], step['batch']):
        commands = [put(number) for number in numbers[start:start + step['batch']]]
        yield {'do': 'pipeline', 'on': step['on'], 'commands': commands, 'expect': ['OK'] * len(commands)}


def expand(steps, results):
    out = []
    for step in steps:
        if step['do'] == 'fill':
            out.extend(fill(step))
            continue
        step = dict(step)
        name = step.pop('result', None)
        step.pop('same_as', None)
        step.pop('only', None)
        if name is not None:
            step['save'] = name
            if results is not None:
                step['expect'] = results[name]
        if 'steps' in step:
            step['steps'] = expand(step['steps'], results)
        out.append(step)
    return out


def cases(results):
    steps = [step for scene in STORY['scenes'] for step in expand(scene['steps'], results)]
    return {'cases': [{'name': 'the memory example', 'steps': steps}]}


def compact(value):
    if isinstance(value, dict):
        return {name: compact(item) for name, item in value.items() if item is not None}
    return [compact(item) for item in value] if isinstance(value, list) else value


def record(path):
    sys.path[:0] = [str(ROOT / 'sdk/python/src'), str(ROOT / 'sdk/python/tests')]
    from test_contract import Runner, control
    control('reset')
    runner = Runner()
    try:
        runner.steps(cases(None)['cases'][0]['steps'])
    finally:
        runner.close()
    Path(path).write_text(json.dumps(runner.saved))


def report(found):
    scenes, same = [], []
    for scene in STORY['scenes']:
        shown = []
        for step, scope in walk(scene['steps']):
            entry = {'scope': scope, 'call': step.get('api') or ' '.join(map(str, step.get('args', ()))) or step['do']}
            if 'with' in step:
                entry['input'] = step['with']
            if 'result' in step:
                output = compact(found[step['result']])
                if 'only' in step:
                    output = {name: output[name] for name in step['only']}
                shown.append({**entry, 'name': step['result'], 'output': output})
                if 'same_as' in step:
                    same.append((step['same_as'], step['result']))
            elif 'error' in step:
                shown.append({**entry, 'error': step['error']})
        scenes.append({name: scene[name] for name in ('number', 'title', 'text')} | {'results': shown})
    for before, after in same:
        if json.dumps(found[before]) != json.dumps(found[after]):
            raise SystemExit(f'{after} differs from {before}')
    return {'title': STORY['title'], 'scenes': scenes, 'identical': [list(pair) for pair in same]}


def outputs(verified):
    return {entry['name']: entry['output'] for scene in verified['scenes'] for entry in scene['results'] if 'name' in entry}


def harness(server, directory, command):
    launcher = [sys.executable, '-I', str(ROOT / 'sdk/contract/harness.py'), '--server', str(server), '--cases', str(directory), '--', *command]
    return subprocess.run(launcher).returncode


def main():
    parser = argparse.ArgumentParser(description='Run the memory example and compare every reply with the recorded ones.')
    parser.add_argument('--server', type=Path, default=ROOT / 'bin/eski')
    parser.add_argument('--write', action='store_true', help='record the replies anew')
    parser.add_argument('--record', type=Path, help=argparse.SUPPRESS)
    parser.add_argument('command', nargs=argparse.REMAINDER, help='after --, the contract tests of a client')
    arguments = parser.parse_args()
    if arguments.record:
        return record(arguments.record)
    command = arguments.command[1:] if arguments.command[:1] == ['--'] else arguments.command
    with tempfile.TemporaryDirectory(prefix='eski-example-') as work:
        if command:
            (Path(work) / 'cases.json').write_text(json.dumps(cases(outputs(json.loads(VERIFIED.read_text())))))
            return harness(arguments.server, work, command)
        saved = Path(work) / 'saved.json'
        (Path(work) / 'cases.json').write_text(json.dumps(cases(None)))
        code = harness(arguments.server, work, [sys.executable, str(Path(__file__)), '--record', str(saved)])
        if code != 0:
            return code
        text = json.dumps(report(json.loads(saved.read_text())), indent=1) + '\n'
    if arguments.write:
        VERIFIED.write_text(text)
    elif VERIFIED.read_text() != text:
        print('the replies differ from verified.json', file=sys.stderr)
        return 1
    for scene in json.loads(text)['scenes']:
        print(f"{scene['number']:>2}  {scene['title']}")
        for entry in scene['results']:
            print('    ' + entry['call'] + ': ' + brief(entry))
    return 0


def brief(entry):
    if 'error' in entry:
        return 'refused, ' + entry['error']
    output = entry['output']
    if isinstance(output, dict) and 'hits' in output:
        hits = ', '.join(f"{hit['key']} {hit.get('score', hit.get('distance')):.4f}" for hit in output['hits'])
        return f"{output['total']} found" + (f': {hits}' if hits else '')
    return json.dumps(output)


if __name__ == '__main__':
    sys.exit(main())
