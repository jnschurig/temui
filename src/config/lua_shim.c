#include <string.h>

#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"

enum temui_lua_kind {
   TEMUI_LUA_NIL = 0,
   TEMUI_LUA_BOOLEAN = 1,
   TEMUI_LUA_INTEGER = 2,
   TEMUI_LUA_FLOAT = 3,
   TEMUI_LUA_STRING = 4,
   TEMUI_LUA_TABLE_BEGIN = 5,
   TEMUI_LUA_TABLE_END = 6,
   TEMUI_LUA_OTHER = 7,
};

typedef struct {
   int kind;
   int is_key;
   int boolean;
   long long integer;
   double number;
   const char *str;
   size_t len;
} temui_lua_event;

typedef struct {
   void *user;
   const char *chunk;
   size_t chunk_len;
   const char *chunk_name;
   int budget_ms;
   int (*expired)(void *user);
   int (*output)(void *user, const char *s, size_t len);
   int (*module)(void *user, const char *name, size_t name_len,
                 const char **bytes, size_t *len, const char **chunk_name);
   int (*event)(void *user, const temui_lua_event *ev);
   void (*error)(void *user, const char *msg, size_t len);
} temui_lua_config;

enum {
   TEMUI_LUA_OK = 0,
   TEMUI_LUA_FAILED = 1,
   TEMUI_LUA_NO_STATE = 2,
};

typedef struct {
   const temui_lua_config *cfg;
   int stopped;
   char stop_msg[512];
   int warn_off;
   int warn_cont;
} run_ctx;

#define MAX_DEPTH 64
#define HOOK_COUNT 1000

static run_ctx *ctx_of(lua_State *L)
{
   return (run_ctx *)lua_touserdata(L, lua_upvalueindex(1));
}

static void emit_output(lua_State *L, run_ctx *c, const char *s, size_t len)
{
   if (c->cfg->output(c->cfg->user, s, len) != 0) luaL_error(L, "out of memory");
}

static void stop(lua_State *L, run_ctx *c)
{
   if (!c->stopped) {
      c->stopped = 1;
      luaL_where(L, 0);
      lua_pushfstring(L, "%sstopped: ran longer than the %d ms limit (an endless loop?)",
                      lua_tostring(L, -1), c->cfg->budget_ms);
      size_t n;
      const char *m = lua_tolstring(L, -1, &n);
      if (n >= sizeof c->stop_msg) n = sizeof c->stop_msg - 1;
      memcpy(c->stop_msg, m, n);
      c->stop_msg[n] = 0;
      lua_pop(L, 2);
      lua_sethook(L, lua_gethook(L), LUA_MASKCOUNT, 1);
   }
   lua_pushstring(L, c->stop_msg);
   lua_error(L);
}

static const char ctx_key = 'k';

static run_ctx *registry_ctx(lua_State *L)
{
   lua_rawgetp(L, LUA_REGISTRYINDEX, &ctx_key);
   run_ctx *c = (run_ctx *)lua_touserdata(L, -1);
   lua_pop(L, 1);
   return c;
}

static void hook(lua_State *L, lua_Debug *ar)
{
   (void)ar;
   run_ctx *c = registry_ctx(L);
   if (c->stopped || c->cfg->expired(c->cfg->user)) stop(L, c);
}

static int after_protected(lua_State *L, int status, lua_KContext k)
{
   (void)status;
   (void)k;
   run_ctx *c = ctx_of(L);
   if (c->stopped) stop(L, c);
   return lua_gettop(L);
}

static int protected_wrapper(lua_State *L)
{
   lua_pushvalue(L, lua_upvalueindex(2));
   lua_insert(L, 1);
   lua_callk(L, lua_gettop(L) - 1, LUA_MULTRET, 0, after_protected);
   return after_protected(L, LUA_OK, 0);
}

static int handler_until_stopped(lua_State *L)
{
   if (ctx_of(L)->stopped) return 1;
   lua_pushvalue(L, lua_upvalueindex(2));
   lua_insert(L, 1);
   lua_call(L, lua_gettop(L) - 1, 1);
   return 1;
}

static int xpcall_wrapper(lua_State *L)
{
   luaL_checktype(L, 2, LUA_TFUNCTION);
   lua_pushvalue(L, lua_upvalueindex(1));
   lua_pushvalue(L, 2);
   lua_pushcclosure(L, handler_until_stopped, 2);
   lua_replace(L, 2);
   return protected_wrapper(L);
}

static void wrap_protected(lua_State *L, run_ctx *c, const char *name, lua_CFunction wrapper)
{
   lua_pushlightuserdata(L, c);
   lua_getfield(L, -2, name);
   lua_pushcclosure(L, wrapper, 2);
   lua_setfield(L, -2, name);
}

static int l_print(lua_State *L)
{
   run_ctx *c = ctx_of(L);
   int n = lua_gettop(L);
   for (int i = 1; i <= n; i++) {
      size_t len;
      const char *s = luaL_tolstring(L, i, &len);
      if (i > 1) emit_output(L, c, "\t", 1);
      emit_output(L, c, s, len);
      lua_pop(L, 1);
   }
   emit_output(L, c, "\n", 1);
   return 0;
}

static void write_args(lua_State *L, run_ctx *c, int first)
{
   int n = lua_gettop(L);
   for (int i = first; i <= n; i++) {
      size_t len;
      const char *s = luaL_checklstring(L, i, &len);
      emit_output(L, c, s, len);
   }
}

static int l_io_write(lua_State *L)
{
   write_args(L, ctx_of(L), 1);
   lua_pushvalue(L, lua_upvalueindex(2));
   return 1;
}

static int l_stdout_write(lua_State *L)
{
   luaL_checktype(L, 1, LUA_TTABLE);
   write_args(L, ctx_of(L), 2);
   lua_pushvalue(L, 1);
   return 1;
}

static int l_stdout_self(lua_State *L)
{
   lua_settop(L, 1);
   return 1;
}

static int l_stdout_setvbuf(lua_State *L)
{
   lua_pushboolean(L, 1);
   return 1;
}

static int l_stdout_close(lua_State *L)
{
   luaL_pushfail(L);
   lua_pushliteral(L, "cannot close standard file");
   return 2;
}

static int l_io_output(lua_State *L)
{
   if (lua_isnone(L, 1)) {
      lua_pushvalue(L, lua_upvalueindex(2));
      return 1;
   }
   lua_pushvalue(L, lua_upvalueindex(3));
   lua_insert(L, 1);
   lua_call(L, lua_gettop(L) - 1, LUA_MULTRET);
   return lua_gettop(L);
}

static void warnf(void *ud, const char *msg, int tocont)
{
   run_ctx *c = (run_ctx *)ud;
   const temui_lua_config *cfg = c->cfg;
   if (!c->warn_cont && !tocont && msg[0] == '@') {
      if (strcmp(msg, "@off") == 0) c->warn_off = 1;
      else if (strcmp(msg, "@on") == 0) c->warn_off = 0;
      return;
   }
   if (c->warn_off) return;
   if (!c->warn_cont) (void)cfg->output(cfg->user, "Lua warning: ", 13);
   (void)cfg->output(cfg->user, msg, strlen(msg));
   if (!tocont) (void)cfg->output(cfg->user, "\n", 1);
   c->warn_cont = tocont;
}

static void redirect_output(lua_State *L, run_ctx *c)
{
   lua_pushlightuserdata(L, c);
   lua_pushcclosure(L, l_print, 1);
   lua_setglobal(L, "print");

   lua_getglobal(L, "io");
   lua_createtable(L, 0, 5);
   lua_pushlightuserdata(L, c);
   lua_pushcclosure(L, l_stdout_write, 1);
   lua_setfield(L, -2, "write");
   lua_pushcfunction(L, l_stdout_self);
   lua_setfield(L, -2, "flush");
   lua_pushcfunction(L, l_stdout_setvbuf);
   lua_setfield(L, -2, "setvbuf");
   lua_pushcfunction(L, l_stdout_close);
   lua_setfield(L, -2, "close");

   lua_pushlightuserdata(L, c);
   lua_pushvalue(L, -2);
   lua_pushcclosure(L, l_io_write, 2);
   lua_setfield(L, -3, "write");

   lua_pushlightuserdata(L, c);
   lua_pushvalue(L, -2);
   lua_getfield(L, -4, "output");
   lua_pushcclosure(L, l_io_output, 3);
   lua_setfield(L, -3, "output");

   lua_setfield(L, -2, "stdout");
   lua_pop(L, 1);
}

static int searcher(lua_State *L)
{
   run_ctx *c = ctx_of(L);
   size_t name_len;
   const char *name = luaL_checklstring(L, 1, &name_len);
   const char *bytes = NULL, *chunk_name = NULL;
   size_t len = 0;
   int r = c->cfg->module(c->cfg->user, name, name_len, &bytes, &len, &chunk_name);
   if (r == 1) {
      lua_pushlstring(L, bytes, len);
      return 1;
   }
   if (r != 0) {
      lua_pushlstring(L, bytes, len);
      return lua_error(L);
   }
   if (luaL_loadbufferx(L, bytes, len, chunk_name, "t") != LUA_OK) return lua_error(L);
   lua_pushstring(L, chunk_name + 1);
   return 2;
}

static void restrict_require(lua_State *L, run_ctx *c)
{
   lua_getglobal(L, "package");
   lua_createtable(L, 1, 0);
   lua_pushlightuserdata(L, c);
   lua_pushcclosure(L, searcher, 1);
   lua_rawseti(L, -2, 1);
   lua_setfield(L, -2, "searchers");
   lua_pushnil(L);
   lua_setfield(L, -2, "loadlib");
   lua_pushliteral(L, "");
   lua_setfield(L, -2, "path");
   lua_pushliteral(L, "");
   lua_setfield(L, -2, "cpath");
   lua_pop(L, 1);
}

static void emit(lua_State *L, run_ctx *c, temui_lua_event *ev)
{
   if (c->cfg->event(c->cfg->user, ev) != 0) luaL_error(L, "out of memory");
}

static void walk_scalar(lua_State *L, run_ctx *c, int idx, int is_key)
{
   temui_lua_event ev;
   memset(&ev, 0, sizeof ev);
   ev.is_key = is_key;
   switch (lua_type(L, idx)) {
   case LUA_TNIL: ev.kind = TEMUI_LUA_NIL; break;
   case LUA_TBOOLEAN:
      ev.kind = TEMUI_LUA_BOOLEAN;
      ev.boolean = lua_toboolean(L, idx);
      break;
   case LUA_TNUMBER:
      if (lua_isinteger(L, idx)) {
         ev.kind = TEMUI_LUA_INTEGER;
         ev.integer = (long long)lua_tointeger(L, idx);
      } else {
         ev.kind = TEMUI_LUA_FLOAT;
         ev.number = (double)lua_tonumber(L, idx);
      }
      break;
   case LUA_TSTRING:
      ev.kind = TEMUI_LUA_STRING;
      ev.str = lua_tolstring(L, idx, &ev.len);
      break;
   default:
      ev.kind = TEMUI_LUA_OTHER;
      ev.str = luaL_typename(L, idx);
      ev.len = strlen(ev.str);
      break;
   }
   emit(L, c, &ev);
}

static void walk(lua_State *L, run_ctx *c, int idx, int depth)
{
   if (lua_type(L, idx) != LUA_TTABLE) {
      walk_scalar(L, c, idx, 0);
      return;
   }
   if (depth >= MAX_DEPTH)
      luaL_error(L, "the returned table is nested more than %d levels deep (does a table contain itself?)", MAX_DEPTH);
   luaL_checkstack(L, 3, "walking the returned table");
   temui_lua_event ev;
   memset(&ev, 0, sizeof ev);
   ev.kind = TEMUI_LUA_TABLE_BEGIN;
   emit(L, c, &ev);
   lua_pushnil(L);
   while (lua_next(L, idx) != 0) {
      walk_scalar(L, c, lua_absindex(L, -2), 1);
      walk(L, c, lua_absindex(L, -1), depth + 1);
      lua_pop(L, 1);
   }
   ev.kind = TEMUI_LUA_TABLE_END;
   emit(L, c, &ev);
}

static int msgh(lua_State *L)
{
   if (lua_type(L, 1) == LUA_TSTRING) return 1;
   if (luaL_callmeta(L, 1, "__tostring") && lua_type(L, -1) == LUA_TSTRING) return 1;
   lua_pushfstring(L, "(error object is a %s value)", luaL_typename(L, 1));
   return 1;
}

static int protected_main(lua_State *L)
{
   run_ctx *c = (run_ctx *)lua_touserdata(L, 1);
   const temui_lua_config *cfg = c->cfg;

   lua_pushlightuserdata(L, c);
   lua_rawsetp(L, LUA_REGISTRYINDEX, &ctx_key);

   luaL_openlibs(L);
   redirect_output(L, c);
   restrict_require(L, c);

   lua_pushglobaltable(L);
   wrap_protected(L, c, "pcall", protected_wrapper);
   wrap_protected(L, c, "xpcall", xpcall_wrapper);
   lua_pop(L, 1);
   lua_getglobal(L, "coroutine");
   wrap_protected(L, c, "resume", protected_wrapper);
   wrap_protected(L, c, "close", protected_wrapper);
   lua_pop(L, 1);
   lua_getglobal(L, "debug");
   lua_pushnil(L);
   lua_setfield(L, -2, "sethook");
   lua_pop(L, 1);

   if (luaL_loadbufferx(L, cfg->chunk, cfg->chunk_len, cfg->chunk_name, "t") != LUA_OK)
      return lua_error(L);
   lua_sethook(L, hook, LUA_MASKCOUNT, HOOK_COUNT);
   lua_call(L, 0, 1);
   if (c->stopped) stop(L, c);

   walk(L, c, lua_gettop(L), 0);
   return 0;
}

int temui_lua_run(const temui_lua_config *cfg)
{
   run_ctx c;
   memset(&c, 0, sizeof c);
   c.cfg = cfg;

   lua_State *L = luaL_newstate();
   if (L == NULL) return TEMUI_LUA_NO_STATE;
   lua_setwarnf(L, warnf, &c);

   lua_pushcfunction(L, msgh);
   lua_pushcfunction(L, protected_main);
   lua_pushlightuserdata(L, &c);
   int status = lua_pcall(L, 1, 0, 1);

   int result = TEMUI_LUA_OK;
   if (status != LUA_OK || c.stopped) {
      if (c.stopped) {
         cfg->error(cfg->user, c.stop_msg, strlen(c.stop_msg));
      } else {
         size_t n = 0;
         const char *m = lua_tolstring(L, -1, &n);
         if (m == NULL) {
            m = "unknown error";
            n = strlen(m);
         }
         cfg->error(cfg->user, m, n);
      }
      result = TEMUI_LUA_FAILED;
   }
   lua_close(L);
   return result;
}

const char *temui_lua_version(void)
{
   return LUA_RELEASE;
}
