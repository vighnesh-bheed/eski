import argparse
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
SDK = HERE.parent


def words(values, indent, width=108):
    lines, line = [], ''
    for value in values:
        item = json.dumps(value) + ','
        if line and len(indent) + len(line) + 1 + len(item) > width:
            lines.append(indent + line)
            line = item
        else:
            line = (line + ' ' + item).strip()
    return '\n'.join(lines + [indent + line])


def tables(contract):
    refused = sorted((command, group) for group, commands in contract['refused'].items() for command in commands)
    return {
        'refused': refused,
        'unscoped': sorted(contract['unscoped']),
        'blocking': sorted(contract['blocking']),
        'blocking_with_option': sorted(contract['blocking_with_option']),
        'retryable': sorted(contract['retryable']),
        'reserved_names': sorted(contract['reserved_names']),
        'errors': contract['errors'],
    }


def python(data):
    def names(title, values):
        return f'{title}: frozenset[str] = frozenset((\n{words(values, "    ")}\n))\n'
    refused = '\n'.join(f'    {json.dumps(a)}: {json.dumps(b)},' for a, b in data['refused'])
    errors = '\n'.join(f'    ({json.dumps(a)}, {json.dumps(b)}),' for a, b in data['errors'])
    return '\n'.join((
        f'REFUSED: dict[str, str] = {{\n{refused}\n}}\n',
        names('UNSCOPED', data['unscoped']),
        names('RETRYABLE', data['retryable']),
        names('RESERVED_NAMES', data['reserved_names']),
        f'ERRORS: tuple[tuple[str, str], ...] = (\n{errors}\n)\n'))


def typescript(data):
    def names(title, values):
        return f'export const {title}: ReadonlySet<string> = new Set([\n{words(values, "  ")}\n]);\n'
    refused = '\n'.join(f'  [{json.dumps(a)}, {json.dumps(b)}],' for a, b in data['refused'])
    errors = '\n'.join(f'  [{json.dumps(a)}, {json.dumps(b)}],' for a, b in data['errors'])
    return '\n'.join((
        f'export const REFUSED: ReadonlyMap<string, string> = new Map([\n{refused}\n]);\n',
        names('UNSCOPED', data['unscoped']),
        names('RETRYABLE', data['retryable']),
        names('RESERVED_NAMES', data['reserved_names']),
        f'export const ERRORS = [\n{errors}\n] as const;\n'))


def go(data):
    def table(title, rows):
        size = max(len(json.dumps(a)) for a, _ in rows)
        body = '\n'.join(f'\t{json.dumps(a)}:{" " * (size - len(json.dumps(a)) + 1)}{b},' for a, b in rows)
        return f'var {title} = map[string]{"string" if rows[0][1] != "true" else "bool"}{{\n{body}\n}}\n'
    def flags(title, values):
        return table(title, [(value, 'true') for value in values])
    errors = '\n'.join(f'\t{{{json.dumps(a)}, {json.dumps(b)}}},' for a, b in data['errors'])
    return 'package eski\n\n' + '\n'.join((
        table('refusedCommands', [(a, json.dumps(b)) for a, b in data['refused']]),
        flags('unscopedCommands', data['unscoped']),
        flags('retryableCommands', data['retryable']),
        flags('reservedNames', data['reserved_names']),
        f'var errorPrefixes = []struct{{ prefix, code string }}{{\n{errors}\n}}\n'))


def rust(data):
    def names(title, values):
        return f'pub(crate) const {title}: &[&str] = &[\n' + '\n'.join(f'    {json.dumps(v)},' for v in values) + '\n];\n'
    def pairs(title, rows):
        out = []
        for a, b in rows:
            line = f'    ({json.dumps(a)}, {json.dumps(b)}),'
            out.append(line if len(line) <= 100 else f'    (\n        {json.dumps(a)},\n        {json.dumps(b)},\n    ),')
        return f'pub(crate) const {title}: &[(&str, &str)] = &[\n' + '\n'.join(out) + '\n];\n'
    return '\n'.join((
        pairs('REFUSED', data['refused']),
        names('UNSCOPED', data['unscoped']),
        names('BLOCKING', data['blocking']),
        names('BLOCKING_WITH_OPTION', data['blocking_with_option']),
        names('RETRYABLE', data['retryable']),
        names('RESERVED_NAMES', data['reserved_names']),
        pairs('ERRORS', data['errors'])))


TARGETS = {
    'python': ('python/src/eski/_contract.py', python),
    'typescript': ('typescript/src/contract.ts', typescript),
    'go': ('go/contract.go', go),
    'rust': ('rust/src/contract.rs', rust),
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--check', action='store_true')
    arguments = parser.parse_args()
    data = tables(json.loads((HERE / 'contract.json').read_text()))
    stale = []
    for language, (name, render) in TARGETS.items():
        path = SDK / name
        if not (SDK / language).is_dir():
            continue
        text = render(data)
        if path.is_file() and path.read_text() == text:
            continue
        if arguments.check:
            stale.append(name)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            print('wrote sdk/' + name)
    if stale:
        print('out of date: ' + ', '.join('sdk/' + name for name in stale), file=sys.stderr)
    return 1 if stale else 0


if __name__ == '__main__':
    sys.exit(main())
