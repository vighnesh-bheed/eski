import asyncio
import os
import sys

from eski import EskiError, error_code
from redis.exceptions import RedisError

from .config import Settings, SettingsError
from .server import build, check


def main() -> int:
    if len(sys.argv) > 1:
        print("eski-mcp takes no arguments; it is configured through ESKI_MCP_ variables", file=sys.stderr)
        return 2
    try:
        settings = Settings.from_environment(os.environ)
        asyncio.run(check(settings))
    except SettingsError as error:
        print(f"eski-mcp: {error}", file=sys.stderr)
        return 2
    except (EskiError, RedisError) as error:
        print(f"eski-mcp: the store refused the start: {error_code(error)}: {error}", file=sys.stderr)
        return 1
    build(settings).run("stdio")
    return 0


if __name__ == "__main__":
    sys.exit(main())
