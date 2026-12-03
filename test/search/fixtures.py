import struct


def smoke(replay, protocols):
    for proto in protocols:
        replay.reset()
        call = replay.connection(proto).case
        query = struct.pack("<2f", 1, 0)
        call("introspection", "modules", "MODULE", "LIST")
        call("introspection", "suggestion-dictionary", "FT.SUGLEN", "suggestions")
        call("hash search", "create", "FT.CREATE", "articles", "ON", "HASH", "PREFIX", 1, "article:",
             "SCHEMA", "title", "TEXT", "NOSTEM", "topic", "TAG", "price", "NUMERIC", "SORTABLE",
             "v", "VECTOR", "FLAT", 6, "TYPE", "FLOAT32", "DIM", 2, "DISTANCE_METRIC", "L2")
        replay.wait_indexed("articles")
        for index, (title, topic, price, vector) in enumerate((
            ("memory stores", "db", 10, (1, 0)),
            ("memory search", "db", 20, (0, 1)),
            ("outdoor maps", "travel", 30, (-1, 0)),
        )):
            call("hash search", "write-%d" % index, "HSET", "article:%d" % index, "title", title,
                 "topic", topic, "price", price, "v", struct.pack("<2f", *vector))
        call("hash search", "filter-project", "FT.SEARCH", "articles", "@title:memory @topic:{db}",
             "SORTBY", "price", "ASC", "RETURN", 2, "title", "price", "DIALECT", 2)
        call("hash search", "vector", "FT.SEARCH", "articles", "@topic:{db}=>[KNN 2 @v $query AS d]",
             "PARAMS", 2, "query", query, "SORTBY", "d", "RETURN", 1, "d", "DIALECT", 2)
        call("hash search", "missing-index", "FT.SEARCH", "missing", "*")
        call("aggregate", "group", "FT.AGGREGATE", "articles", "*", "LOAD", 1, "@topic",
             "GROUPBY", 1, "@topic", "REDUCE", "COUNT", 0, "AS", "n", "SORTBY", 2, "@topic", "ASC")
        cursor = call("aggregate", "cursor", "FT.AGGREGATE", "articles", "*", "LOAD", 1, "@price",
                      "SORTBY", 2, "@price", "ASC", "WITHCURSOR", "COUNT", 1)
        call("aggregate", "cursor-read", "FT.CURSOR", "READ", "articles", cursor, "COUNT", 1)
        call("aggregate", "cursor-delete", "FT.CURSOR", "DEL", "articles", cursor)
        call("hybrid", "terms-and-vector", "FT.HYBRID", "articles", "SEARCH", "memory",
             "VSIM", "@v", "$query", "COMBINE", "RRF", 2, "YIELD_SCORE_AS", "rank",
             "LOAD", 1, "@__key", "LIMIT", 0, 3, "PARAMS", 2, "query", query)
        call("JSON", "write", "JSON.SET", "note:1", "$", '{"text":"memory","rank":1,"tags":["db"]}')
        call("JSON", "increment", "JSON.NUMINCRBY", "note:1", "$.rank", 2)
        call("JSON", "projection", "JSON.GET", "note:1", "$.rank", "$.tags")
        call("JSON", "create-json-index", "FT.CREATE", "notes", "ON", "JSON", "PREFIX", 1, "note:",
             "SCHEMA", "$.text", "AS", "text", "TEXT", "$.rank", "AS", "rank", "NUMERIC")
        replay.wait_indexed("notes")
        call("JSON", "search", "FT.SEARCH", "notes", "@rank:[3 3]", "RETURN", 2, "text", "rank", "DIALECT", 2)
        call("JSON", "replace-field", "JSON.SET", "note:1", "$.rank", "4")
        call("JSON", "update-index", "FT.SEARCH", "notes", "@rank:[3 3]", "NOCONTENT", "DIALECT", 2)
        call("introspection", "index-inventory", "FT._LIST")
        call("hash search", "drop-with-documents", "FT.DROPINDEX", "articles", "DD")
        call("hash search", "documents-dropped", "EXISTS", "article:0", "article:1", "article:2")
        replay.reset()
        call("number text", "create-hash", "FT.CREATE", "figures", "ON", "HASH", "PREFIX", 1, "figure:",
             "SCHEMA", "n", "NUMERIC", "g", "TAG", "m", "NUMERIC")
        replay.wait_indexed("figures")
        for index, value in enumerate(("50.0", "1e3", "-0.0", "123456789012345678", "2.50", "-12.50")):
            call("number text", "figure-%d" % index, "HSET", "figure:%d" % index, "n", value, "g", "a" if index < 3 else "b")
        call("number text", "write-measured", "HSET", "figure:6", "n", "7", "g", "c", "m", "5")
        call("number text", "return", "FT.SEARCH", "figures", "*", "RETURN", 1, "n", "SORTBY", "n", "LIMIT", 0, 10, "DIALECT", 2)
        call("number text", "return-alias", "FT.SEARCH", "figures", "*", "RETURN", 3, "n", "AS", "value", "SORTBY", "n",
             "LIMIT", 0, 10, "DIALECT", 2)
        call("number text", "load", "FT.AGGREGATE", "figures", "*", "LOAD", 2, "@__key", "@n", "SORTBY", 2, "@__key", "ASC",
             "DIALECT", 2)
        call("number text", "apply", "FT.AGGREGATE", "figures", "*", "LOAD", 1, "@n", "APPLY", "@n * 2", "AS", "twice",
             "SORTBY", 2, "@n", "ASC", "DIALECT", 2)
        call("empty groups", "sum", "FT.AGGREGATE", "figures", "*", "GROUPBY", 1, "@g", "REDUCE", "SUM", 1, "@m", "AS", "s",
             "REDUCE", "AVG", 1, "@m", "AS", "a", "REDUCE", "MIN", 1, "@m", "AS", "lo", "REDUCE", "MAX", 1, "@m", "AS", "hi",
             "SORTBY", 2, "@g", "ASC", "DIALECT", 2)
        call("empty groups", "compare", "FT.AGGREGATE", "figures", "*", "GROUPBY", 1, "@g", "REDUCE", "SUM", 1, "@m", "AS", "s",
             "APPLY", "@s > 0", "AS", "above", "APPLY", "@s <= 0", "AS", "below", "APPLY", "@s == 1", "AS", "same",
             "SORTBY", 2, "@g", "ASC", "DIALECT", 2)
        call("number text", "create-json", "FT.CREATE", "sheets", "ON", "JSON", "PREFIX", 1, "sheet:",
             "SCHEMA", "$.n", "AS", "n", "NUMERIC", "$.g", "AS", "g", "TAG")
        replay.wait_indexed("sheets")
        call("number text", "write-json", "JSON.SET", "sheet:1", "$", '{"n":50.0,"g":"a","x":1e3,"y":2.50}')
        replay.wait_indexed("sheets")
        call("number text", "json-return", "FT.SEARCH", "sheets", "*", "RETURN", 3, "n", "$.x", "$.y", "DIALECT", 2)
        call("number text", "json-load", "FT.AGGREGATE", "sheets", "*", "LOAD", 3, "@n", "$.x", "$.y", "DIALECT", 2)
        call("number text", "json-group", "FT.AGGREGATE", "sheets", "*", "GROUPBY", 1, "@n", "DIALECT", 2)
        replay.reset()
        call("score order", "create-passages", "FT.CREATE", "passages", "ON", "HASH", "PREFIX", 1, "passage:",
             "SCHEMA", "body", "TEXT", "NOSTEM")
        replay.wait_indexed("passages")
        for index, body in enumerate(("rock lamp", "rock fish road lamp lamp rock", "coin coin", "salt rock coin fish",
                                      "salt road fish coin", "lamp rock road rock salt", "salt", "fish lamp",
                                      "salt road road lamp coin", "lamp road fish fish")):
            call("score order", "passage-%d" % index, "HSET", "passage:%d" % index, "body", body)
        call("score order", "union", "FT.SEARCH", "passages", "(road | rock | lamp | fish)", "WITHSCORES", "NOCONTENT",
             "DIALECT", 2)
        call("score order", "nested-intersection", "FT.SEARCH", "passages", "(coin salt) (fish road)", "WITHSCORES",
             "NOCONTENT", "DIALECT", 2)
        call("score order", "optional", "FT.SEARCH", "passages", "road ~fish lamp", "WITHSCORES", "NOCONTENT",
             "DIALECT", 2)
