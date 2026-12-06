# Lua (vendored)

The config language (D11): `config.lua` is a Lua chunk that returns a table.
`src/config/lua_shim.c` exposes the one call temui makes (run a chunk, walk
the value it returns), so Zig never calls the Lua API and a Lua error never
`longjmp`s past a Zig frame. See `src/config/lua.zig`.

MIT (see [LICENSE](LICENSE), copied from the notice at the end of `lua.h`).

| | |
|---|---|
| Upstream | https://www.lua.org/ftp/ |
| Release | 5.5.1 (2026-07-24) |
| Fetched | 2026-12-05 |
| Tarball SHA-256 | `1c4b4068d67061f2a2231ad2b5422e77acea1487ea9890f6320af614f4373dce` (`lua-5.5.1.tar.gz`, matches the sum on lua.org) |

The files are `src/*.c` and `src/*.h` from the tarball, unmodified, except
that `lua.c` and `luac.c` (the stand-alone interpreter and compiler) and
`lua.hpp` (C++ only) are left out.

## Build options

`build.zig` compiles every `.c` file here into a static `lua` library with
`-std=c99`:

| Option | Why |
|---|---|
| `LUA_USE_POSIX` (Linux, macOS) | `mkstemp` for `os.tmpname`, `popen` for `io.popen`, as Lua's own `linux`/`macosx` targets do. |
| no `LUA_USE_DLOPEN` | Config loads no C modules, so `-ldl` isn't needed. |

On Windows `luaconf.h` defines `LUA_DL_DLL` by itself, so `loadlib.c`'s
`LoadLibrary` code is compiled in, but nothing can reach it: the shim removes
`package.loadlib` and replaces `package.searchers` with its own, which reads
Lua files from the config directory only.

## Measured

Linking Lua adds 450,352 bytes to temui (macOS aarch64, ReleaseSafe:
2,220,056 → 2,670,408 bytes, measured 2026-12-05).

## Updating

```sh
V=5.5.1   # the new release
curl -fsSLO "https://www.lua.org/ftp/lua-$V.tar.gz"
shasum -a 256 "lua-$V.tar.gz"   # compare with the sum on https://www.lua.org/ftp/
tar -xzf "lua-$V.tar.gz"
rm vendor/lua/*.c vendor/lua/*.h
cp lua-$V/src/*.c lua-$V/src/*.h vendor/lua/
rm vendor/lua/lua.c vendor/lua/luac.c
```

Then update `lua_sources` in `build.zig` if files were added or removed, the
release, date and SHA-256 above, check the license notice in `lua.h` is
unchanged, and run `zig build test` and `zig build cross`. The test
`version is 5.5.1` in `src/config/lua.zig` names the version.
