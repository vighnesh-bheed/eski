import struct

EPOCH = bytes(range(1, 17))


def log_epoch(flags=None):
    if flags is None:
        return b"ESKICE01" + EPOCH + bytes(4)
    return b"ESKICE02" + EPOCH + bytes([flags, 0, 0, 0]) + bytes(4)


def log_scope(flags, forget, levels, compartments=(), trusts=()):
    lists = (levels, compartments, trusts)
    out = struct.pack("<BBHQ3HH", 1, flags, 0, forget, *map(len, lists), 0)
    return out + b"".join(bytes([len(name)]) + name for names in lists for name in names)


def log_frame(position, db, payload):
    return b"CLF1" + struct.pack("<IQiII", len(payload), position, db, 0, 0) + payload


def log_segment(first, frames, scope=None):
    head = EPOCH + struct.pack("<Q", first)
    if scope is None:
        start = b"ESKICS01" + head + bytes(4)
    else:
        start = b"ESKICS02" + head + struct.pack("<II", len(scope), 0) + scope + bytes(4)
    return start + b"".join(log_frame(first + i, db, payload) for i, (db, payload) in enumerate(frames))


def log_anchor(version, flags, position, scope=b""):
    return struct.pack("<4B16sQI", 1, version, flags, 0, EPOCH, position, len(scope)) + scope + bytes(4)


def snapshot_fields(*fields):
    return b"REDIS0012" + b"".join(b"\xfa" + bytes([len(name)]) + name + bytes([len(value)]) + value for name, value in fields)


def ship_manifest(*lines, mode=0):
    return bytes([mode]) + b"".join(line.encode() + b"\n" for line in ("eski-ship 1", *lines))


def ship_epoch(number, state="open", version=2, flags=3):
    return "epoch %032x version %d flags %d state %s" % (number, version, flags, state)


def ship_snapshot(position, forget=0, size=500):
    return "snapshot %d size %d sha256 %s forget %d" % (position, size, "1" * 64, forget)


def ship_log(first, last, forget=0, size=9000):
    return "log %d %d size %d sha256 %s forget %d" % (first, last, size, "2" * 64, forget)


def log_files(*files, mode=0):
    return bytes([mode]) + b"".join(struct.pack("<H", len(f)) + f for f in files)


SEEDS = {
    "resp": [
        b"*1\r\n$4\r\nPING\r\n",
        b"*3\r\n$3\r\nSET\r\n$1\r\nk\r\n$1\r\nv\r\n*2\r\n$3\r\nGET\r\n$1\r\nk\r\n",
        b"*0\r\n*-1\r\n",
        b"*2\r\n$4\r\nECHO\r\n$0\r\n\r\n",
        b"*2\r\n$3\r\nGET\r\n$10\r\nabc",
        b"PING\r\n",
        b"SET k \"a b\\x41\\n\" 'it''s'\r\n",
        b"  set   k\tv  \n\nGET k\n",
        b"*1\r\n$-1\r\n",
        b"*2\r\n+OK\r\n",
        b"*1\r\n$4\r\nPING\r\nPING\r\n*1\r\n$4\r\nQUIT\r\n",
        b"\"unbalanced\r\n",
        b"*9999999999\r\n",
        b"*1\r\n$536870913\r\n",
    ],
    "query": [
        b"\x00hello world",
        b"\x01@t:(foo|bar) -@u:baz",
        b"\x01@n:[1 (5] @g:{x | y}",
        b"\x02@loc:[-122.4 37.7 10 km]",
        b"\x01*=>[KNN 3 @v $vec AS dist]",
        b"\x01(@g:{x})=>[KNN $k @h $vec EF_RUNTIME 10]",
        b"\x01@v:[VECTOR_RANGE $r $vec]=>{$YIELD_DISTANCE_AS: d}",
        b"\x01@t:\"exact phrase\" ~optional",
        b"\x00hel* *llo %fuzzy% %%fuzz%%",
        b"\x01@t:(lamp rock) => {$weight: 2.0}",
        b"\x01ismissing(@c) -isempty(@c)",
        b"\x01@shape:[WITHIN $pt]",
        b"\x02@t:w'*ell*' @g:{w'x*'}",
        b"\x03@n:[$a $b] @t:$p",
        b"\x00@n >= 5 @n < 10",
        b"\x01@t|u:(a b) @c:{CaseKept}",
    ],
    "json": [
        b'{"a":1,"b":[true,false,null],"c":{"d":"e"}}',
        b"[1, -2.5e10, 3E-2, 0, -0, 12345678901234567890, 18446744073709551616]",
        b'"\\u00e9\\ud83d\\ude00\\n\\t\\"\\\\"',
        b"  {\"nested\": [[[[{}]]]]}  ",
        b'{"a":1,"a":2}',
        b"[1,]",
        b'{"x": 1e400}',
        b"tru",
        b"\xff",
        b"-",
        b"[" * 130,
        b'{"k": "v", "arr": [1, {"o": [2, 3]}], "f": 0.1}',
    ],
    "jsonpath": [
        b"$.a.b[0]\n",
        b"$..i\n",
        b"$.a.b[*]\n",
        b"$.a.b[-1:0:2]\n",
        b"$[?(@.i>1)]\n[{\"i\":1},{\"i\":2}]",
        b"$.f.g.h[?(@.i==2 && @.i!=3)].i\n",
        b".a.d\n",
        b"a.b\n",
        b"$['a']['b'][1,2]\n",
        b"$.a.b.length()\n",
        b"$..*\n",
        b"$[?(@ =~ \"x.*\")]\n[\"xa\",\"b\"]",
        b"$.e[0][-1]\n",
        b"$.s\n",
    ],
    "vfilter": [
        b".year > 2025\n",
        b".year >= 1980 and .rating > 4\n",
        b".genre == \"drama\" or not (.seen)\n",
        b"\"a\" in .tags\n",
        b".year in [1980, 1990]\n{\"year\":1990}",
        b"(.rating * 2 - 1) / 3 % 2 ** 2 > 0\n",
        b".name == 'x y' && !.nothing || .seen\n",
        b".missing == null\n",
        b"1 + 2 == 3\n",
        b".year > \n",
        b"((((((.year))))))\n",
    ],
    "snapshot": [
        b"\x00\x05\x05abcde",
        b"\x01\x02\xc0\x7f\x02\xc1\x01\x02\x02\xc2\x01\x02\x03\x04",
        b"\x00\x02\xc3\x04\x08\x03abcde",
        b"\x00\x03\x03\x033.5\x03\xfd\x03\xfe",
        b"\x00\x02\x80\x00\x00\x00\x10",
        b"\x00\x05\x0b\x0b\x00\x00\x00\x0a\x00\x00\x00\x00\x00\xff",
        b"\x00\x09\x07\x07\x00\x00\x00\x01\x00\xff",
        b"\x00\x07\x05\x01\x01k\x01\x00v\xff",
        b"\x00\x04\x01\x02\x03\x04\x05\x06\x07\x08",
    ],
    "changelog": [
        log_files(log_epoch(), log_segment(1, [(-1, b"one"), (0, b"two")])),
        log_files(log_epoch(), log_segment(4, [(0, b"four")]), log_segment(5, [(2, b"five"), (2, b"six")])),
        log_files(log_epoch(), log_segment(1, [(0, b"one")]) + b"CLF1\x05\x00"),
        log_files(log_epoch(1), log_segment(1, [(0, b"one")], log_scope(1, 0, [b"U", b"S"], [b"A"], [b"WEB"]))),
        log_files(log_epoch(3), log_segment(1, [(0, b"one")], log_scope(3, 0, [b"U", b"S"])),
                  log_segment(2, [(0, b"two")], log_scope(3, 1, [b"U", b"TOP SECRET"]))),
        log_files(log_epoch(2), log_segment(7, [], log_scope(2, 9, [b"UNCLASSIFIED"]))),
        log_files(log_epoch(2), log_segment(7, [(1, b"x")])),
        log_files(b"ESKICE03" + EPOCH, log_segment(1, [])),
        log_files(log_epoch(), log_segment(1, [(0, b"one")]), mode=1),
        b"\x01" + log_scope(1, 0, [b"U", b"C", b"S"], [b"A-1", b"B_2"], [b"WEB", b"VETTED"]),
        b"\x00" + log_anchor(1, 0, 9),
        b"\x00" + log_anchor(2, 3, 1 << 40, log_scope(3, 2, [b"U", b"S"])),
        b"\x01" + snapshot_fields((b"redis-ver", b"7.4.11"), (b"aof-base", b"1"), (b"eski-change-anchor", log_anchor(1, 0, 1))) + b"\xff",
    ],
    "ship": [
        ship_manifest(),
        ship_manifest(ship_epoch(1), ship_snapshot(1), ship_log(1, 40), ship_log(41, 60), mode=2),
        ship_manifest(ship_epoch(1, "ended", 1, 0), ship_snapshot(1), ship_log(1, 9),
                      ship_epoch(2), ship_snapshot(1), ship_log(1, 10), ship_snapshot(5), ship_log(11, 20), mode=6),
        ship_manifest(ship_epoch(1, "lost"), ship_log(3, 20), ship_snapshot(9), ship_log(21, 30, 4), mode=20),
        ship_manifest(ship_epoch(1), ship_snapshot(1), ship_log(1, 10), ship_snapshot(20), ship_log(20, 30), ship_snapshot(31)),
        ship_manifest(ship_epoch(1), ship_snapshot(1), ship_log(1, 10), ship_log(11, 12, 1), ship_log(13, 15, 1), ship_log(16, 20, 2), mode=4),
        ship_manifest(ship_epoch(1), ship_log(1, (1 << 64) - 2), ship_snapshot((1 << 64) - 2)),
        ship_manifest(ship_epoch(1), ship_snapshot(1), mode=1),
    ],
}

DICTIONARIES = {
    "resp": [b"*", b"$", b"\r\n", b"\"", b"'", b"\\x", b"$-1", b"*-1", b"PING", b"SET"],
    "query": [b"@t:", b"@u:", b"@g:{", b"@c:{", b"@n:[", b"@loc:[", b"@v", b"@h", b"@shape:[", b"=>", b"[KNN", b"VECTOR_RANGE",
              b"$vec", b"$k", b"$r", b"$p", b"$a", b"$b", b"$pt", b"AS", b"EF_RUNTIME", b"EPSILON", b"$YIELD_DISTANCE_AS",
              b"$weight", b"$slop", b"$inorder", b"$phonetic", b"WITHIN", b"CONTAINS", b"INTERSECTS", b"DISJOINT",
              b"ismissing(", b"isempty(", b"w'", b"%", b"*", b"|", b"-", b"~", b"(", b")", b"{", b"}", b"\"", b"inf", b"-inf",
              b"km", b"mi", b"ft", b"m", b">=", b"<=", b"==", b"!="],
    "json": [b"{", b"}", b"[", b"]", b"\"", b":", b",", b"true", b"false", b"null", b"\\u", b"\\ud83d", b"e+", b"E-", b"-0", b"1e400"],
    "jsonpath": [b"$", b"..", b".", b"[*]", b"[?(", b")]", b"@", b"==", b"!=", b"<", b">=", b"&&", b"||", b"=~", b"length()",
                 b"[-1]", b"[0:2]", b"['", b"']", b"\n"],
    "vfilter": [b".year", b".rating", b".genre", b".tags", b".seen", b".name", b"and", b"or", b"not", b"in", b"==", b"!=",
                b">=", b"<=", b"**", b"&&", b"||", b"!", b"(", b")", b"[", b"]", b"null", b"true", b"false", b"\n"],
    "snapshot": [b"\xc0", b"\xc1", b"\xc2", b"\xc3", b"\x80", b"\x81", b"\xfd", b"\xfe", b"\xff", b"\x00\x00\x00\x00"],
    "changelog": [b"ESKICE01", b"ESKICE02", b"ESKICE03", b"ESKICS01", b"ESKICS02", b"ESKICS03", b"CLF1", EPOCH, b"\x01\x00\x00\x00",
                  b"\x14\x00\x00\x00", b"\xff\xff\xff\xff", b"\x01\x01\x00\x00", b"\x01U", b"\x01S", b"\x03WEB",
                  b"REDIS0012", b"\xfa\x12eski-change-anchor", b"\xc3"],
    "ship": [b"eski-ship 1\n", b"eski-ship 2\n", b"epoch ", b" version ", b" flags ", b" state ", b"open\n", b"ended\n", b"lost\n",
             b"snapshot ", b"log ", b" size ", b" sha256 ", b" forget ", b"end ", b"1" * 32, b"2" * 64, b"18446744073709551614"],
}
