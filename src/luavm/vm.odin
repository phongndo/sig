// One isolated, text-only Lua VM per configuration. The only values that
// survive it are copied JSON data or an error in the caller's arena.
package luavm

import c "core:c"
import "core:c/libc"
import "core:encoding/json"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import lua "vendor:lua/5.4"

MAX_SOURCE_BYTES :: 256 << 10
MAX_LIVE_BYTES :: 8 << 20
MAX_INSTRUCTIONS :: 1_000_000
MAX_TIME :: 500 * time.Millisecond

@(private)
Budget :: struct {
	live, growth:                      c.size_t,
	steps, table_work, compared_bytes: int,
	exhausted, timed_out:              bool,
	start:                             time.Tick,
}

// Lua passes a type tag in osize on initial allocations. Charge the growth
// of live blocks as well as the live total, bounding repeated large copies.
@(private)
allocate :: proc "c" (opaque, ptr: rawptr, osize, nsize: c.size_t) -> rawptr {
	b := (^Budget)(opaque)
	old := osize if ptr != nil else 0
	if nsize == 0 {
		libc.free(ptr)
		b.live -= old
		return nil
	}
	growth := nsize - min(old, nsize)
	if growth > MAX_LIVE_BYTES - b.live || growth > (64 << 20) - b.growth {
		return nil
	}
	resized := libc.realloc(ptr, nsize)
	if resized != nil {
		b.live = b.live - old + nsize
		b.growth += growth
	}
	return resized
}

@(private)
budget :: proc "c" (L: ^lua.State) -> ^Budget {
	ptr: rawptr
	lua.getallocf(L, &ptr)
	return (^Budget)(ptr)
}

@(private)
interrupt :: proc "c" (L: ^lua.State, b: ^Budget) {
	// No user-accessible protected calls, finalizers, threads or hook API.
	// Avoid allocating the error message in a potentially exhausted VM.
	b.exhausted = true
	lua.pushnil(L)
	lua.error(L)
}

@(private)
HOOK_STEP :: 100

@(private)
instruction_hook :: proc "c" (L: ^lua.State, _: ^lua.Debug) {
	b := budget(L)
	b.steps += HOOK_STEP
	if b.steps >= MAX_INSTRUCTIONS {interrupt(L, b)}
	// A single Lua instruction can delegate substantial work to native
	// code, e.g. traversing a large table from which every key was deleted.
	if time.tick_since(b.start) >= MAX_TIME {
		b.timed_out = true
		interrupt(L, b)
	}
}

// VM instruction hooks don't count loops inside the C table library.
// Bound aggregate shifts and concatenations independently. Appending a
// single element costs constant work, even on a long array.
@(private)
table_call :: proc "c" (L: ^lua.State) -> c.int {
	b := budget(L)
	n := lua.gettop(L)
	work := 1
	if n > 0 && lua.istable(L, 1) {
		insert := lua.toboolean(L, UPVALUE - 2)
		if insert {
			size := lua.rawlen(L, 1)
			// Sparse integer keys can create a border near math.maxinteger.
			// Check the border before either library or host adds one.
			if size > MAX_INSTRUCTIONS {interrupt(L, b)}
			if n == 3 {
				pos := lua.tointeger(L, 2)
				if pos < 1 || pos > lua.Integer(size) + 1 {
					lua.L_error(L, "table.insert position out of bounds")
				}
				work += int(size) + 1 - int(pos)
			}
		} else {
			first, last := i64(1), i64(lua.rawlen(L, 1))
			if n >= 3 && !lua.isnil(L, 3) {first = i64(lua.tointeger(L, 3))}
			if n >= 4 && !lua.isnil(L, 4) {last = i64(lua.tointeger(L, 4))}
			if last >= first {
				delta := u64(last) - u64(first)
				if delta >= MAX_INSTRUCTIONS {interrupt(L, b)}
				work += int(delta)
			}
		}
	}
	b.table_work += work
	if b.table_work > MAX_INSTRUCTIONS {interrupt(L, b)}
	lua.pushvalue(L, UPVALUE - 1)
	lua.insert(L, 1)
	lua.call(L, n, lua.MULTRET)
	return lua.gettop(L)
}

// Install a new global table from an explicit allowlist, never open all
// libraries. In particular, opening string installs methods on every string
// even if the global is later deleted.
@(private)
initialize :: proc "c" (L: ^lua.State) -> c.int {
	lua.open_base(L)
	lua.newtable(L)
	for key in ([?]cstring{"assert", "error", "ipairs", "select", "tonumber", "type"}) {
		lua.getfield(L, 1, key)
		lua.setfield(L, 2, key)
	}
	lua.pushcfunction(L, scalar_string)
	lua.setfield(L, 2, "tostring")
	lua.open_math(L)
	lua.newtable(L)
	math_names := [?]cstring {
		"abs",
		"acos",
		"asin",
		"atan",
		"ceil",
		"cos",
		"deg",
		"exp",
		"floor",
		"fmod",
		"log",
		"max",
		"maxinteger",
		"min",
		"mininteger",
		"modf",
		"pi",
		"rad",
		"sin",
		"sqrt",
		"tan",
		"tointeger",
		"type",
		"ult",
	}
	for key in math_names {
		lua.getfield(L, 3, key)
		lua.setfield(L, 4, key)
	}
	lua.setfield(L, 2, "math")
	lua.pop(L, 1)
	lua.open_table(L)
	lua.getfield(L, 3, "sort")
	lua.pushcclosure(L, ordered_pairs, 1)
	lua.setfield(L, 2, "pairs")
	lua.newtable(L)
	for key, i in ([2]cstring{"insert", "concat"}) {
		lua.getfield(L, 3, key)
		lua.pushboolean(L, i == 0)
		lua.pushcclosure(L, table_call, 2)
		lua.setfield(L, 4, key)
	}
	lua.setfield(L, 2, "table")
	lua.pop(L, 1)
	lua.rawseti(L, lua.REGISTRYINDEX, lua.RIDX_GLOBALS)
	return 0
}

@(private)
report_error :: proc(L: ^lua.State, b: ^Budget, status: lua.Status) -> string {
	if b.timed_out {return "Lua time limit exceeded"}
	if b.exhausted {return "Lua instruction limit exceeded"}
	if status == .ERRMEM {return "Lua memory limit exceeded"}
	if lua.type(L, -1) == .STRING {
		msg := borrowed_string(L, -1)
		if len(msg) > 0 &&
		   len(msg) <= 1024 &&
		   utf8.valid_string(msg) &&
		   !strings.contains_any(msg, "\x00\x1b") {
			return strings.clone(msg)
		}
	}
	return "Lua configuration failed"
}

@(private)
chunk :: proc(L: ^lua.State, b: ^Budget, data: []byte, name: cstring, results: c.int) -> string {
	status := lua.L_loadbuffer(L, raw_data(data), c.size_t(len(data)), name, "t")
	if status == .OK {status = lua.Status(lua.pcall(L, 0, results, 0))}
	if status != .OK {return report_error(L, b, status)}
	return ""
}

// The trusted prelude may define helpers in the same restricted environment.
// It shares both budgets with the user's chunk. Never call during processing.
evaluate :: proc(source: []byte, prelude: string) -> (json.Value, string) {
	if len(source) == 0 || len(source) > MAX_SOURCE_BYTES || len(prelude) > MAX_SOURCE_BYTES {
		return nil, "Lua source must be 1..262144 bytes"
	}
	if !utf8.valid_string(string(source)) || strings.contains(string(source), "\x00") {
		return nil, "expected UTF-8 Lua text without NUL"
	}
	b := Budget {
		start = time.tick_now(),
	}
	L := lua.newstate(allocate, &b)
	if L == nil {return nil, "cannot create Lua state"}
	defer lua.close(L)
	lua.pushcfunction(L, initialize)
	if result := lua.Status(lua.pcall(L, 0, 0, 0)); result != .OK {
		return nil, report_error(L, &b, result)
	}
	lua.sethook(L, instruction_hook, lua.MASKCOUNT, HOOK_STEP)
	if prelude != "" {
		if err := chunk(L, &b, transmute([]byte)prelude, "=prelude", 0); err != "" {
			return nil, err
		}
	}
	if err := chunk(L, &b, source, "=config", lua.MULTRET); err != "" {return nil, err}
	if lua.gettop(L) != 1 || !lua.istable(L, 1) {
		return nil, "Lua configuration must return exactly one table"
	}
	out := Conversion {
		remaining = MAX_NODES - 1,
		bytes     = MAX_TEXT_BYTES,
		start     = b.start,
	}
	result, why := convert(L, &out, 0)
	if time.tick_since(b.start) >= MAX_TIME {return nil, "Lua time limit exceeded"}
	return result, why
}
