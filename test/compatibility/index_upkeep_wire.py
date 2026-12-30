import json
from pathlib import Path
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
from wire_compare import collector, run


def document(number, revision):
    tag = f'group{(number + revision) % 7}'
    return json.dumps({'title': f'common common token{number} edit{revision % 13}',
                       'tag': tag, 'n': number, 'arr': [1, 2]}, separators=(',', ':'))


def observations(pair):
    for query in ('common', '"common common"', '@title:token11', 'edit5', '@tag:{group3}', '@n:[10 27]'):
        pair.call('FT.SEARCH', 'items', query, 'WITHSCORES', 'NOCONTENT', 'LIMIT', 0, 90)
    pair.call('FT.SEARCH', 'items', '*', 'SORTBY', 'n', 'DESC', 'RETURN', 1, 'title', 'LIMIT', 0, 90)
    pair.call('FT.TAGVALS', 'items', 'tag')


def check(pair):
    clients = [0] + [pair.connect() for _ in range(7)]
    schema = ('FT.CREATE', 'items', 'ON', 'JSON', 'PREFIX', 1, 'doc:', 'STOPWORDS', 0,
              'SCHEMA', '$.title', 'AS', 'title', 'TEXT', 'NOSTEM', '$.tag', 'AS', 'tag', 'TAG',
              '$.n', 'AS', 'n', 'NUMERIC', 'SORTABLE')
    pair.call(*schema)
    for n in range(64):
        pair.call('JSON.SET', f'doc:{n}', '$', document(n, 0), connection=clients[n % 8])
    observations(pair)
    for step in range(512):
        n = (step * 17) % 64
        key = f'doc:{n}'
        commands = [('JSON.SET', key, '$', document(n, step + 1)),
                    ('JSON.NUMINCRBY', key, '$.n', '1'), ('JSON.NUMINCRBY', key, '$.n', '-1'),
                    ('JSON.SET', key, '$.field', 'true'), ('JSON.DEL', key, '$.field'),
                    ('JSON.ARRAPPEND', key, '$.arr', '0'), ('JSON.ARRPOP', key, '$.arr'),
                    ('JSON.GET', key)]
        if step % 11 == 0:
            commands.extend([('DEL', key), ('FT.SEARCH', 'items', f'token{n}', 'NOCONTENT'),
                             ('JSON.SET', key, '$', document(n, step + 1))])
        pair.batch(commands, connection=clients[step % 8])
        if step % 64 in (0, 63):
            observations(pair)
    collector(pair, 'FT.INFO', 'items')
    pair.call('FT.DROPINDEX', 'items', 'DD')
    pair.call('DBSIZE')
    pair.call(*schema)
    observations(pair)


if __name__ == '__main__':
    run([('indexed JSON churn on eight connections', ['--debug-hash-seed', '11'], check)])
