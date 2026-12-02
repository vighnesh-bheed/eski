#include <assert.h>
#include <stdio.h>
#include "lua.h"
#include "lauxlib.h"

static unsigned deliveries;

static int record(lua_State *L) {
    (void)L;
    deliveries++;
    return 0;
}

int main(void) {
    lua_State *L = luaL_newstate();
    assert(L != NULL);
    lua_newtable(L);
    lua_pushcfunction(L, record);
    lua_setfield(L, 1, "__gc");
    lua_newtable(L);
    lua_gc(L, LUA_GCCOLLECT, 0);
    lua_gc(L, LUA_GCSETPAUSE, 150);
    lua_gc(L, LUA_GCSETSTEPMUL, 175);
    for (int i = 0; i < 2048; i++) {
        unsigned before = deliveries;
        lua_createtable(L, 1 + i % 3, i % 2);
        lua_newuserdata(L, i % 17);
        lua_pushvalue(L, 1);
        lua_setmetatable(L, -2);
        lua_rawseti(L, -2, 1);
        if (i % 3 == 0) lua_rawseti(L, 2, 1 + i % 32);
        else lua_pop(L, 1);
        if (deliveries != before) printf("%d %u\n", i, deliveries);
    }
    assert(deliveries > 0 && deliveries < 2048);
    lua_close(L);
    assert(deliveries == 2048);
    return 0;
}
