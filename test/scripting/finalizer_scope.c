#include <assert.h>
#include <stdint.h>
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
#include "lstate.h"

static unsigned deliveries;

static int record(lua_State *L) {
    (void)L;
    deliveries++;
    return 0;
}

static lua_State *new_vm(void) {
    lua_State *L = luaL_newstate();
    assert(L != NULL);
    lua_pushcfunction(L, luaopen_base);
    lua_pushliteral(L, "");
    lua_call(L, 1, 0);
    return L;
}

static void proxy(lua_State *L, uint64_t scope) {
    G(L)->finalizer_scope = scope;
    lua_getglobal(L, "newproxy");
    lua_pushboolean(L, 1);
    lua_call(L, 1, 1);
    assert(uvalue(L->top - 1)->proxy_scope == scope);
    assert(lua_getmetatable(L, -1));
}

static void check(uint64_t owner, uint64_t installer, uint64_t collector,
                  uint64_t call_scope, int raw, int close_vm, unsigned want) {
    lua_State *L = new_vm();
    proxy(L, owner);
    G(L)->finalizer_scope = installer;
    lua_pushliteral(L, "__gc");
    if (call_scope != 0) {
        lua_newtable(L);
        lua_newtable(L);
        G(L)->finalizer_scope = call_scope;
        lua_pushcfunction(L, record);
        lua_setfield(L, -2, "__call");
        lua_setmetatable(L, -2);
        G(L)->finalizer_scope = installer;
    } else {
        lua_pushcfunction(L, record);
    }
    if (raw) lua_rawset(L, -3);
    else lua_settable(L, -3);
    G(L)->finalizer_scope = collector;
    deliveries = 0;
    lua_settop(L, 0);
    if (!close_vm) lua_gc(L, LUA_GCCOLLECT, 0);
    lua_close(L);
    assert(deliveries == want);
}

int main(void) {
    const uint64_t a = UINT64_C(0x200000004);
    const uint64_t b = UINT64_C(0x200000005);
    const uint64_t operator_a = a | (UINT64_C(1) << 48);
    for (int raw = 0; raw <= 1; raw++) {
        for (int close_vm = 0; close_vm <= 1; close_vm++) {
            check(a, a, a, 0, raw, close_vm, 1);
            check(a, a, b, 0, raw, close_vm, 0);
            check(a, b, a, 0, raw, close_vm, 0);
            check(a, b, b, 0, raw, close_vm, 0);
            check(a, a, operator_a, 0, raw, close_vm, 0);
            check(a, a, UINT64_MAX, 0, raw, close_vm, 0);
            check(a, a, a, a, raw, close_vm, 1);
            check(a, a, a, b, raw, close_vm, 0);
            check(1, 1, 1, 0, raw, close_vm, 1);
        }
    }
    return 0;
}
