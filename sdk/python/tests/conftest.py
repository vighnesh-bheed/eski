import contract
import pytest


def pytest_configure(config):
    if contract.SETTINGS is None:
        raise pytest.UsageError('run the tests through sdk/contract/harness.py')


@pytest.fixture(autouse=True)
def clean():
    contract.control('reset')


@pytest.fixture
def connect():
    opened = []

    def open_client(login, kind=None, **options):
        import eski
        step = {'login': login, 'mode': options.pop('mode', 'scoped'), 'owner': options.pop('owner', None)}
        client = (kind or eski.Eski)(**{**contract.connection(step), **options})
        opened.append(client)
        return client

    yield open_client
    for client in opened:
        client.close()
