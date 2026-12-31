import pytest
from contract import connection

import eski
import eski.asyncio

pytest.importorskip('redisvl')
pytest.importorskip('langchain_redis')

from langchain_core.documents import Document
from langchain_core.embeddings import Embeddings
from langchain_redis import RedisConfig, RedisVectorStore
from redisvl.exceptions import RedisSearchError
from redisvl.extensions.message_history import MessageHistory
from redisvl.index import AsyncSearchIndex, SearchIndex
from redisvl.query import CountQuery, FilterQuery, TextQuery, VectorQuery
from redisvl.query.filter import Tag

SHARED = {'label': 'INTERNAL', 'trust': 'VETTED'}
DEFINITION = {'label': 'PUBLIC', 'trust': 'VETTED'}
ALICE = {'label': 'INTERNAL', 'owner': 'alice'}
BOB = {'label': 'INTERNAL', 'owner': 'bob'}
SCHEMA = {
    'index': {'name': 'rvl', 'prefix': 'rvl', 'storage_type': 'json'},
    'fields': [
        {'name': 'text', 'type': 'text'},
        {'name': 'kind', 'type': 'tag'},
        {'name': 'embedding', 'type': 'vector',
         'attrs': {'dims': 2, 'algorithm': 'flat', 'distance_metric': 'cosine', 'datatype': 'float32'}},
    ],
}

pytestmark = pytest.mark.filterwarnings('ignore::DeprecationWarning', 'ignore::UserWarning')


class Axis(Embeddings):
    def embed_query(self, text):
        return [1.0, 0.0] if 'refund' in text else [0.0, 1.0]

    def embed_documents(self, texts):
        return [self.embed_query(text) for text in texts]


def rows(owner, count):
    return [{'id': f'{owner}{number}', 'text': f'refund case {number}', 'kind': 'note', 'embedding': [1.0, number / 100]}
            for number in range(count)]


def test_redisvl_runs_on_a_scoped_client(connect):
    curator, client = connect('curator', decode_responses=False), connect('pooled', decode_responses=False)
    with eski.scope(**DEFINITION):
        SearchIndex.from_dict(SCHEMA, redis_client=curator).create()
    with eski.scope(**SHARED):
        SearchIndex.from_dict(SCHEMA, redis_client=curator).load([{**rows('policy', 1)[0], 'kind': 'policy'}], id_field='id')
    index = SearchIndex.from_dict(SCHEMA, redis_client=client)
    with eski.scope(**ALICE):
        assert index.exists()
        index.load(rows('alice', 2), id_field='id')
    with eski.scope(**BOB):
        index.load(rows('bob', 40), id_field='id')
    nearest = VectorQuery([1.0, 0.0], 'embedding', return_fields=['text'], num_results=50)
    with eski.scope(**ALICE):
        assert {row['id'] for row in index.query(nearest)} == {'rvl:policy0', 'rvl:alice0', 'rvl:alice1'}
        assert index.query(CountQuery(Tag('kind') == 'note')) == 2
        assert [row['id'] for row in index.query(FilterQuery(filter_expression=Tag('kind') == 'policy'))] == ['rvl:policy0']
        assert len(index.query(TextQuery('refund', 'text', num_results=50))) == 3
        assert index.fetch('alice0')['text'] == 'refund case 0' and index.fetch('bob0') is None
        assert index.drop_keys('rvl:bob0') == 0
    with eski.scope(**{**ALICE, 'trust': 'VETTED'}):
        assert [row['id'] for row in index.query(nearest)] == ['rvl:policy0']
    with eski.scope(**BOB):
        assert len(index.query(nearest)) == 41
    with pytest.raises(RedisSearchError) as caught:
        index.query(nearest)
    assert isinstance(caught.value.__cause__, eski.ScopeMissing)


async def test_redisvl_async_runs_on_a_scoped_client(connect):
    with eski.scope(**DEFINITION):
        SearchIndex.from_dict(SCHEMA, redis_client=connect('curator', decode_responses=False)).create()
    client = eski.asyncio.Eski(**{**connection({'login': 'pooled'}), 'decode_responses': False})
    index = AsyncSearchIndex.from_dict(SCHEMA, redis_client=client)
    nearest = VectorQuery([1.0, 0.0], 'embedding', num_results=50)
    async with eski.scope(**ALICE):
        await index.load(rows('alice', 3), id_field='id')
        assert len(await index.query(nearest)) == 3
    async with eski.scope(**BOB):
        assert await index.query(nearest) == []
    await client.aclose()


def test_redisvl_message_history_is_private(connect):
    alice, bob = (connect(name, mode='fixed', owner=name, decode_responses=False) for name in ('alice', 'bob'))
    own, other = (MessageHistory('chat', redis_client=client) for client in (alice, bob))
    own.add_message({'role': 'user', 'content': 'my refund'})
    assert [entry['content'] for entry in own.get_recent()] == ['my refund'] and other.get_recent() == []


@pytest.mark.parametrize('storage', ('hash', 'json'))
def test_langchain_runs_on_a_scoped_client(connect, storage):
    curator, client = connect('curator', decode_responses=False), connect('pooled', decode_responses=False)

    def store(on):
        return RedisVectorStore(Axis(), config=RedisConfig(
            index_name='lc', key_prefix='lc', redis_client=on, storage_type=storage, embedding_dimensions=2,
            metadata_schema=[{'name': 'kind', 'type': 'tag'}]))

    with eski.scope(**DEFINITION):
        shared = store(curator)
    with eski.scope(**SHARED):
        shared.add_texts(['refund policy'], [{'kind': 'policy'}], keys=['policy'])
    with eski.scope(**ALICE):
        memory = store(client)
        memory.add_texts(['refund for a lamp', 'holiday'], [{'kind': 'note'}, {'kind': 'note'}], keys=['a1', 'a2'])
        found = memory.similarity_search('refund', k=2)
        assert {item.page_content for item in found} == {'refund policy', 'refund for a lamp'} and isinstance(found[0], Document)
        assert [item.page_content for item in memory.similarity_search('refund', k=5, filter=Tag('kind') == 'policy')] == ['refund policy']
        assert memory.as_retriever(search_kwargs={'k': 1}).invoke('holiday')[0].page_content == 'holiday'
    with eski.scope(**BOB):
        assert [item.page_content for item in memory.similarity_search('refund', k=5)] == ['refund policy']
        memory.delete(['a1'])
    with eski.scope(**ALICE):
        assert len(memory.similarity_search('refund', k=5)) == 3
        memory.delete(['a1'])
        assert len(memory.similarity_search('refund', k=5)) == 2


