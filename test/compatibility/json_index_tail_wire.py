import json
from pathlib import Path
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import scoped_log as sl
from wire_compare import collector, run

WORDS = ('amber', 'basil', 'cedar', 'delta', 'ember', 'fennel', 'gamma', 'harbor', 'maple', 'running', 'runs', 'bramble')
DOCUMENTS = 600
STEPS = 2400
INFO_FIELDS = ('num_docs', 'max_doc_id', 'num_terms', 'num_records', 'total_inverted_index_blocks', 'hash_indexing_failures',
               'indexing', 'percent_indexed', 'number_of_uses')


def words(n, salt, count):
    return ' '.join(WORDS[(n * 7 + salt * 3 + k * k) % (len(WORDS) if k else 4)] for k in range(count))


def document(n, revision):
    return json.dumps({'title': words(n, revision % 5, 3), 'body': words(n + 1, revision % 3, 6), 'tag': f't{(n + revision) % 9}',
                       'num': n % 97, 'tags': [f'k{n % 5}', f'k{(n + revision) % 7}'], 'vec': [n % 3, 1, 2]}, separators=(',', ':'))


def info(pair, scope, name):
    rows = []
    for client in pair.sockets[0]:
        client.send(*scope, 'FT.INFO', name)
        _, value = client.frame()
        data = dict(zip(value[::2], value[1::2]))
        picked = {key: data.get(key.encode(), data.get(key)) for key in INFO_FIELDS}
        rows.append(picked)
    if rows[0] != rows[1]:
        raise AssertionError(f'FT.INFO {name} differs: {rows[0]} != {rows[1]}')
    return rows[0]


def observe(pair, scope, hashes):
    for query in ('amber', 'basil cedar', '"amber basil"', 'running', 'run*', '@title:maple', '@body:(harbor|gamma)', '-amber delta', '%%brambel%%'):
        pair.call(*scope, 'FT.SEARCH', 'jt', query, 'WITHSCORES', 'EXPLAINSCORE', 'NOCONTENT', 'LIMIT', 0, 40, 'DIALECT', 2)
        pair.call(*scope, 'FT.SEARCH', 'jt', query, 'WITHSCORES', 'NOCONTENT', 'SCORER', 'BM25', 'LIMIT', 0, 40, 'DIALECT', 2)
    pair.call(*scope, 'FT.SEARCH', 'jt', 'amber basil', 'SLOP', 2, 'INORDER', 'WITHSCORES', 'NOCONTENT', 'LIMIT', 0, 40)
    pair.call(*scope, 'FT.SEARCH', 'jt', '*', 'NOCONTENT', 'LIMIT', 0, 1000)
    pair.call(*scope, 'FT.SEARCH', 'jt', '@num:[10 40]', 'SORTBY', 'num', 'DESC', 'RETURN', 2, 'tag', 'num', 'LIMIT', 0, 60, 'DIALECT', 2)
    pair.call(*scope, 'FT.SEARCH', 'jt', '@tag:{t3|t4} @tags:{k2}', 'NOCONTENT', 'LIMIT', 0, 200, 'DIALECT', 2)
    pair.call(*scope, 'FT.TAGVALS', 'jt', 'tag')
    pair.call(*scope, 'FT.TAGVALS', 'jt', 'tags')
    pair.call(*scope, 'FT.AGGREGATE', 'jt', '*', 'LOAD', 1, '@num', 'GROUPBY', 1, '@tag', 'REDUCE', 'COUNT', 0, 'AS', 'n',
              'REDUCE', 'SUM', 1, '@num', 'AS', 's', 'SORTBY', 2, '@tag', 'ASC')
    pair.call(*scope, 'FT.SEARCH', 'jt2', 'amber', 'WITHSCORES', 'EXPLAINSCORE', 'NOCONTENT', 'LIMIT', 0, 40)
    pair.call(*scope, 'FT.SEARCH', 'jt2', '*', 'NOCONTENT', 'LIMIT', 0, 1000)
    info(pair, scope, 'jt')
    info(pair, scope, 'jt2')
    if hashes:
        pair.call(*scope, 'FT.SEARCH', 'ht', 'amber|basil', 'WITHSCORES', 'EXPLAINSCORE', 'NOCONTENT', 'LIMIT', 0, 40)
        pair.call(*scope, 'FT.SEARCH', 'ht', '*', 'SORTBY', 'num', 'ASC', 'RETURN', 1, 'title', 'LIMIT', 0, 300)
        pair.call(*scope, 'FT.SEARCH', 'ht', '*', 'SORTBY', 'title', 'DESC', 'NOCONTENT', 'LIMIT', 0, 300)
        pair.call(*scope, 'FT.AGGREGATE', 'ht', '*', 'GROUPBY', 1, '@tag', 'REDUCE', 'COUNT', 0, 'AS', 'n', 'SORTBY', 2, '@tag', 'ASC')
        info(pair, scope, 'ht')


def churn(pair, scope, clients, hashes):
    for step in range(STEPS):
        n = (step * 37) % DOCUMENTS
        key = f'doc:{n}'
        cmds = [(*scope, 'JSON.SET', key, '$', document(n, step // DOCUMENTS)),
                (*scope, 'JSON.NUMINCRBY', key, '$.num', '3'), (*scope, 'JSON.NUMINCRBY', key, '$.num', '-3'),
                (*scope, 'JSON.ARRAPPEND', key, '$.tags', '"extra"'), (*scope, 'JSON.ARRPOP', key, '$.tags'),
                (*scope, 'JSON.SET', key, '$.extra', '1'), (*scope, 'JSON.DEL', key, '$.extra'),
                (*scope, 'JSON.MERGE', key, '$', json.dumps({'tag': f't{(n + step) % 9}'})),
                (*scope, 'JSON.SET', key, '$.num', str(n % 97))]
        if step % 3 == 0:
            cmds.append((*scope, 'JSON.SET', key, '$.title', json.dumps(words(n, step, 2 + step % 3))))
        if step % 17 == 0:
            cmds += [(*scope, 'DEL', key), (*scope, 'JSON.SET', key, '$', document(n, step))]
        if step % 29 == 0:
            cmds += [(*scope, 'JSON.SET', key, '$.num', '"not a number"'), (*scope, 'JSON.SET', key, '$.num', str(n % 97))]
        if step % 41 == 0:
            cmds += [(*scope, 'RENAME', key, f'alt:{n}'), (*scope, 'JSON.SET', f'alt:{n}', '$.title', '"maple running"'),
                     (*scope, 'RENAME', f'alt:{n}', key)]
        if hashes and step % 2 == 0:
            h = f'h:{n % 300}'
            cmds += [(*scope, 'HSET', h, 'title', words(n, step, 3), 'tag', f't{n % 4}', 'num', str((n * step) % 101)),
                     (*scope, 'HSET', h, 'title', words(n, step, 3))]
            if step % 23 == 0:
                cmds.append((*scope, 'HDEL', h, 'tag'))
        pair.batch(cmds, connection=clients[step % len(clients)], allow_errors=True)
        if step % 113 == 0:
            victim = f'doc:{(n + 11) % DOCUMENTS}'
            pair.call(*scope, 'PEXPIRE', victim, 3, connection=clients[0])
            time.sleep(0.03)
            pair.call(*scope, 'EXISTS', victim, connection=clients[0])
            pair.call(*scope, 'JSON.SET', victim, '$', document((n + 11) % DOCUMENTS, step), connection=clients[0])
        if step % 400 == 0 or step == STEPS - 1:
            observe(pair, scope, hashes)


def check(pair, mode=''):
    scope = ()
    if mode:
        opts = sl.MODES[mode]
        pair.call('ACL', 'SETUSER', 'default', *(sl.OWNER_OPERATOR if opts['owners'] else sl.OPERATOR))
        scope = sl.at(mode, opts['top'], 'u1' if opts['owners'] else None)
    hashes = not mode
    clients = [0] + [pair.connect() for _ in range(7)]
    pair.call(*scope, 'FT.CREATE', 'jt', 'ON', 'JSON', 'PREFIX', 1, 'doc:', 'SCHEMA', '$.title', 'AS', 'title', 'TEXT',
              '$.body', 'AS', 'body', 'TEXT', 'WEIGHT', 2, '$.tag', 'AS', 'tag', 'TAG', '$.num', 'AS', 'num', 'NUMERIC', 'SORTABLE',
              '$.tags[*]', 'AS', 'tags', 'TAG')
    pair.call(*scope, 'FT.CREATE', 'jt2', 'ON', 'JSON', 'PREFIX', 2, 'doc:', 'alt:', 'SCHEMA', '$.title', 'AS', 'title', 'TEXT', 'NOSTEM',
              '$.num', 'AS', 'num', 'NUMERIC')
    if hashes:
        pair.call(*scope, 'FT.CREATE', 'ht', 'ON', 'HASH', 'PREFIX', 1, 'h:', 'SCHEMA', 'title', 'TEXT', 'SORTABLE', 'tag', 'TAG', 'SORTABLE',
                  'num', 'NUMERIC', 'SORTABLE')
    for start in range(0, DOCUMENTS, 50):
        pair.batch([(*scope, 'JSON.SET', f'doc:{n}', '$', document(n, 0)) for n in range(start, start + 50)], connection=clients[start % 8])
    observe(pair, scope, hashes)
    churn(pair, scope, clients, hashes)
    collector(pair, *scope, 'FT.INFO', 'jt')
    pair.call(*scope, 'FT.DROPINDEX', 'jt2')
    pair.call(*scope, 'FT.DROPINDEX', 'jt', 'DD')
    pair.call(*scope, 'DBSIZE')


PATH_KINDS = ('TEXT', 'TAG', 'NUMERIC')


def path_value(group, field, n, revision):
    if field % 3 == 0:
        return words(n + field, revision % 4 + group, 2)
    if field % 3 == 1:
        return f't{(n + revision + field) % 7}'
    return (n * 7 + revision + field + group) % 50


def many_paths(pair):
    clients = [0] + [pair.connect() for _ in range(3)]
    for group in range(5):
        schema = []
        for field in range(16):
            schema += [f'$.g{group}.f{field}', 'AS', f'f{field}', PATH_KINDS[field % 3]]
        pair.call('FT.CREATE', f'mp{group}', 'ON', 'JSON', 'PREFIX', 1, 'mp:', 'SCHEMA', *schema)
    for step in range(480):
        n = step % 96
        doc = {f'g{group}': {f'f{field}': path_value(group, field, n, step // 96) for field in range(16)} for group in range(5)}
        group, field = step % 5, step % 16
        commands = [('JSON.SET', f'mp:{n}', '$', json.dumps(doc, separators=(',', ':'))),
                    ('JSON.SET', f'mp:{n}', f'$.g{group}.f{field}', json.dumps(path_value(group, field, n, step + 1)))]
        if step % 7 == 0:
            commands.append(('JSON.DEL', f'mp:{(n + 5) % 96}', f'$.g{group}'))
            commands.append(('JSON.SET', f'mp:{(n + 5) % 96}', f'$.g{group}.f0', '"amber"'))
        pair.batch(commands, connection=clients[step % len(clients)], allow_errors=True)
        if step % 120 == 119:
            for index in range(5):
                pair.call('FT.SEARCH', f'mp{index}', '*', 'NOCONTENT', 'LIMIT', 0, 200)
                pair.call('FT.SEARCH', f'mp{index}', '@f0:(amber|basil) @f3:cedar', 'WITHSCORES', 'EXPLAINSCORE', 'NOCONTENT', 'LIMIT', 0, 50)
                pair.call('FT.SEARCH', f'mp{index}', '@f1:{t3} @f4:{t1|t2}', 'NOCONTENT', 'LIMIT', 0, 100)
                pair.call('FT.SEARCH', f'mp{index}', '@f2:[10 40] @f14:[0 25]', 'NOCONTENT', 'LIMIT', 0, 100)
                pair.call('FT.AGGREGATE', f'mp{index}', '*', 'LOAD', 1, '@f5', 'GROUPBY', 1, '@f7', 'REDUCE', 'COUNT', 0, 'AS', 'n',
                          'REDUCE', 'SUM', 1, '@f5', 'AS', 's', 'SORTBY', 2, '@f7', 'ASC')
                info(pair, (), f'mp{index}')
    collector(pair, 'FT.INFO', 'mp0')
    for index in range(5):
        pair.call('FT.DROPINDEX', f'mp{index}')


if __name__ == '__main__':
    scenarios = [('JSON writes against three indexes', ('--debug-hash-seed', '11'), check),
                 ('JSON writes through 80 distinct paths in five indexes', ('--debug-hash-seed', '13'), many_paths)]
    for mode in ('labels', 'owners'):
        scenarios.append((f'JSON writes against two indexes with {mode} on', (*sl.MODES[mode]['args'], *sl.SEEDS),
                          lambda pair, mode=mode: check(pair, mode)))
    run(scenarios)
