from functools import partial
from pathlib import Path
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import scoped_log as sl
from wire_compare import run

SOURCE = "local p=newproxy(true);local e={x=ARGV[1]};local f=function()return x end;setfenv(f,e);return {f(),type(p)}"

AUTOMATIC_GC = """
local seen, when, live = 0, {}, {}
local sample=newproxy(true)
getmetatable(sample).__gc=function() seen=seen+1 end
collectgarbage("collect")
collectgarbage("setpause",150)
collectgarbage("setstepmul",175)
for i=1,1024 do
    local p=newproxy(sample)
    if i%3==0 then live[1+i%32]={p} end
    if i%8==0 then when[#when+1]=seen end
end
return when
"""


def compare(pair, mode):
    scopes = [(), ()]
    if mode:
        opts = sl.MODES[mode]
        pair.call('ACL', 'SETUSER', 'default', *(sl.OWNER_OPERATOR if opts['owners'] else sl.OPERATOR))
        scopes = [sl.at(mode, opts['low'], 'a'), sl.at(mode, opts['top'], 'b')]
    pair.connect()
    for i in range(16):
        scope = scopes[i % 2]
        entry = pair.call(*scope, 'SCRIPT', 'LOAD', SOURCE, connection=i % 2)
        value = pair.call(*scope, 'EVALSHA', entry, 0, f'arg-{i}', connection=i % 2)
        if value != [f'arg-{i}'.encode(), b'userdata']:
            raise AssertionError(value)
        pair.call(*scope, 'EVAL', "collectgarbage('collect');return cjson.encode({2,3})", 0)
    deliveries = pair.call(*scopes[0], 'EVAL', AUTOMATIC_GC, 0)
    if len(deliveries) != 128 or not 0 < deliveries[-1] < 1024:
        raise AssertionError(deliveries)
    pair.call('PING')


if __name__ == '__main__':
    run([(mode or 'off', (*sl.MODES[mode]['args'], *sl.SEEDS, '--lua-enable-deprecated-api', 'yes')
          if mode else ('--lua-enable-deprecated-api', 'yes'), partial(compare, mode=mode))
         for mode in ('', 'labels', 'owners', 'both')])
