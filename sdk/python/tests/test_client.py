import contextvars
import threading
import time

import pytest
from contract import SETTINGS, Cut, connection, control
from redis.exceptions import ConnectionError as BaseConnectionError
from redis.exceptions import NoPermissionError, NoScriptError, ResponseError, WatchError

import eski

ALICE = {'label': 'INTERNAL', 'owner': 'alice'}
BOB = {'label': 'INTERNAL', 'owner': 'bob'}


def test_foreign_pipelines_fail_closed(connect):
    client = connect('pooled')
    with eski.scope(**ALICE):
        client.set('k', '1')
        own = client.pipeline()
        own.json().get('doc')
        assert own.get('k').execute() == [None, '1']
        foreign = client.json().pipeline()
        foreign.get('k')
        with pytest.raises(eski.ScopeMissing):
            foreign.execute()


def test_a_new_thread_has_no_scope(connect):
    client = connect('pooled')
    seen = []

    def work():
        try:
            client.get('k')
        except eski.ScopeMissing as error:
            seen.append(error.code)

    with eski.scope(**ALICE):
        thread = threading.Thread(target=work)
        thread.start()
        thread.join()
    assert seen == ['scope_missing']


def test_a_pipeline_belongs_to_the_scope_it_was_created_in(connect):
    client = connect('pooled')
    with eski.scope(**ALICE):
        pipe = client.pipeline().set('k', 'alice')
    with eski.scope(**BOB):
        pipe.execute()
        assert client.get('k') is None
    assert client.bind(**ALICE).get('k') == 'alice'


def test_command_names_in_other_forms_are_checked(connect):
    client = connect('pooled').bind(**ALICE)
    refused = (
        (b"AUTH", "bob", "x"), ("LABEL\tAS OWNER bob GET", "k"), (" label  as", "x"), (b"client reply", "off"),
        (7,), (bytearray(b"RESET"),), ("CLIENT", memoryview(b"REPLY"), "OFF"), ("LABEL", bytearray(b"SESSION"), "PUBLIC"),
        ("CLIENT", "RE\udc80PLY", "OFF"),
    )
    for command in refused:
        with pytest.raises(eski.CommandRefused):
            client.execute_command(*command)
        for name in ('execute_command', 'pipeline_execute_command', 'immediate_execute_command'):
            with pytest.raises(eski.CommandRefused):
                getattr(client.pipeline(), name)(*command)


def test_the_server_reads_split_names_like_the_client(connect):
    client = connect('pooled').bind(**ALICE)
    assert client.execute_command('object encoding', 'none') is None
    assert client.execute_command(b'memory usage', 'none') is None


def test_errors_stay_catchable_as_library_errors(connect):
    client = connect('pooled').bind(**ALICE)
    with pytest.raises(NoScriptError) as script:
        client.evalsha('0' * 40, 0)
    assert type(script.value) is NoScriptError and eski.error_code(script.value) == 'server_error'
    agent = connect('agent-alice', mode='fixed', owner='alice')
    with pytest.raises(NoPermissionError) as refused:
        agent.set('kb:policy', 'mine')
    assert isinstance(refused.value, eski.PermissionDenied) and isinstance(refused.value, ResponseError)
    assert issubclass(eski.TransactionAborted, WatchError) and issubclass(eski.ConnectionLost, BaseConnectionError)
    client.set('s', 'x')
    assert client.register_script('return redis.call("GET", KEYS[1])')(keys=['s']) == 'x'


def test_unsupported_options_and_methods_are_named(connect):
    for option in ('cache', 'connection_pool', 'retry', 'single_connection_client'):
        with pytest.raises(eski.Unsupported, match=option):
            eski.Eski(**{option: None})
    client = connect('pooled').bind(**ALICE)
    for method in (client.client, client.monitor, client.keyspace_notifications):
        with pytest.raises(eski.Unsupported):
            method()


def test_urls_carry_the_same_settings():
    secret = SETTINGS['logins']['alice']
    url = f"redis://alice:{secret}@127.0.0.1:{SETTINGS['port']}/0?decode_responses=true"
    with eski.Eski.from_url(url, fixed_owner='alice') as client:
        client.set('k', 'v')
        assert client.whoami().owner == 'alice' and client.get('k') == 'v'
        assert secret not in repr(client.scope)
    for option in ('ordinary=false', 'fixed_owner=alice'):
        with pytest.raises(eski.Unsupported):
            eski.Eski.from_url(f'redis://localhost:1/?{option}')
    secure = eski.Eski.from_url('rediss://localhost:1/')
    assert secure.connection_pool.connection_class.__name__ == 'EskiSSLConnection'
    local = eski.Eski.from_url('unix:///nowhere.sock')
    assert local.connection_pool.connection_kwargs['path'] == '/nowhere.sock'


def test_a_lost_write_is_not_sent_again(connect):
    client = connect('pooled').bind(**ALICE)
    client.set('n', '0')
    failures = []

    def wait():
        try:
            client.blpop('never', timeout=5)
        except eski.ConnectionLost as error:
            failures.append(error.outcome_unknown)

    thread = threading.Thread(target=wait)
    thread.start()
    time.sleep(0.2)
    control('drop pooled')
    thread.join()
    assert failures == [True]
    assert client.incr('n') == 1


def test_a_batch_whose_reply_is_lost_has_an_unknown_outcome(connect):
    direct = connect('pooled').bind(**ALICE)
    with Cut(b'batch') as cut:
        client = connect('pooled', port=cut.port).bind(**ALICE)
        for transaction, watched in ((False, False), (True, False), (True, True)):
            direct.set('batch', '0')
            pipe = client.pipeline(transaction=transaction)
            if watched:
                pipe.watch('other')
                pipe.multi()
            pipe.incr('batch')
            with pytest.raises(eski.ConnectionLost) as caught:
                pipe.execute()
            assert caught.value.outcome_unknown and direct.get('batch') == '1'


def test_a_transaction_that_was_not_atomic_has_an_unknown_outcome(connect):
    operator = connect('operator', eski.EskiAdmin)
    operator.execute_command('ACL', 'SETUSER', 'half', 'on', '>half', '~*', '+@all', '-multi', 'clearance:*', 'owners:*')
    try:
        client = connect('pooled', username='half', password='half').bind(**ALICE)
        with pytest.raises(eski.PermissionDenied) as caught:
            client.pipeline().set('a', '1').set('b', '2').execute()
        assert caught.value.outcome_unknown and client.mget('a', 'b') == ['1', '2']
    finally:
        operator.execute_command('ACL', 'DELUSER', 'half')


def test_one_scope_object_serves_overlapping_threads(connect):
    client = connect('pooled')
    shared = eski.scope(**ALICE)
    entered, leave = threading.Barrier(2), threading.Event()
    seen = []

    def work(first):
        with shared:
            entered.wait(5)
            if not first:
                leave.wait(2)
        try:
            client.get('k')
        except eski.ScopeMissing:
            seen.append(first)
        if first:
            leave.set()

    threads = [threading.Thread(target=work, args=(first,)) for first in (True, False)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()
    assert seen == [True, False]


def test_a_scope_closed_out_of_order_leaves_none():
    def stream():
        with eski.scope(**ALICE):
            yield

    leaking = stream()
    next(leaking)
    with pytest.raises(eski.ScopeConflict):
        with eski.scope(label='PUBLIC', owner='alice'):
            leaking.close()
    assert eski.current_scope() is None


def test_a_scope_closed_in_another_context_is_reported():
    def stream():
        with eski.scope(**ALICE):
            yield

    def consume():
        leaking = stream()
        next(leaking)

        def close():
            with pytest.raises(eski.ScopeConflict):
                leaking.close()
            assert eski.current_scope() is None

        contextvars.copy_context().run(close)

    contextvars.copy_context().run(consume)
    assert eski.current_scope() is None


def test_an_unreachable_server_is_a_certain_failure():
    client = eski.Eski(port=1).bind(**ALICE)
    with pytest.raises(eski.ConnectionLost) as caught:
        client.set('k', 'v')
    assert not caught.value.outcome_unknown


def test_subscriptions_use_the_fixed_owner(connect):
    alice = connect('alice', mode='fixed', owner='alice')
    bob = connect('bob', mode='fixed', owner='bob')
    with alice.pubsub(ignore_subscribe_messages=True) as own, bob.pubsub(ignore_subscribe_messages=True) as other:
        for subscription in (own, other):
            subscription.subscribe('news')
            subscription.get_message(timeout=1)
        assert alice.publish('news', 'hello') == 1
        assert own.get_message(timeout=2)['data'] == 'hello'
        assert other.get_message(timeout=0.2) is None
        with pytest.raises(eski.CommandRefused):
            own.execute_command('AUTH', 'bob', 'x')


def test_tokens_are_formatted_as_the_server_expects():
    given = SETTINGS['tokens']['alice']
    statement = eski.token_statement(eski.Scope(**ALICE), audience=SETTINGS['tokens']['audience'], expires=4102444800000)
    assert statement.decode() == given['statement']
    assert eski.encode_token(statement, bytes.fromhex(given['signature'])) == given['token']
    client = eski.Eski(**connection({'login': 'signed'}))
    with eski.scope(token=given['token']) as active:
        assert client.whoami().owner == 'alice'
        assert given['token'] not in repr(active)
    client.close()
