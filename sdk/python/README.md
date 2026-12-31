# Eski for Python

A Python client for [Eski](https://github.com/vighnesh-bheed/eski), a Redis-compatible in-memory store that keeps the data of many users apart inside one database. The client is a thin layer over [redis-py](https://github.com/redis/redis-py): every redis-py method works, and the owner, label and trust level of each request travel with it from a scope that your code sets.

The package needs Python 3.11 or newer and redis-py 8.
