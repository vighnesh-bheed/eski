import time


def persistence_field(c, name):
    for line in c.call("INFO", "persistence").decode().split("\r\n"):
        if line.startswith(name + ":"):
            return line.split(":", 1)[1]
    return None


def hold(c, timeout=60):
    reply = c.check("CONFIG", "GET", "save")
    points = reply[1] if isinstance(reply, list) and len(reply) == 2 else b""
    c.check("CONFIG", "SET", "save", "")
    deadline = time.monotonic() + timeout
    while persistence_field(c, "rdb_bgsave_in_progress") != "0":
        if time.monotonic() >= deadline:
            raise AssertionError("a background save still runs %d seconds after the save points were cleared" % timeout)
        time.sleep(0.01)
    return points


def release(c, points):
    c.check("CONFIG", "SET", "save", points)
