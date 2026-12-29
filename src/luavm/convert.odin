package luavm

import c "core:c"
import "core:encoding/json"
import "core:math"
import "core:strings"
import "core:time"
import "core:unicode/utf8"
import lua "vendor:lua/5.4"

MAX_NODES :: 16384
MAX_TEXT_BYTES :: 512 << 10
MAX_DEPTH :: 32

@(private)
Conversion :: struct {
	ancestors:        [MAX_DEPTH]rawptr,
	remaining, bytes: int,
	start:            time.Tick,
}

// Only call on known strings. Coercing a number would allocate, and could
// change the key used by lua_next. The returned bytes belong to the VM.
@(private)
borrowed_string :: proc "contextless" (L: ^lua.State, index: c.int) -> string {
	size: c.size_t
	ptr := lua.tolstring(L, index, &size)
	return string(([^]byte)(ptr)[:int(size)])
}

@(private)
copy_string :: proc(L: ^lua.State, out: ^Conversion, index: c.int) -> (string, string) {
	s := borrowed_string(L, index)
	if len(s) > out.bytes {return "", "Lua result exceeds text budget"}
	if !utf8.valid_string(s) || strings.contains(s, "\x00") {
		return "", "Lua result strings must be UTF-8 without NUL"
	}
	out.bytes -= len(s)
	return strings.clone(s), ""
}

// Check shape and reserve all direct children before allocating a container.
// An empty table is an object. Never size an array from an unchecked Lua key.
@(private)
shape :: proc(
	L: ^lua.State,
	out: ^Conversion,
	table: c.int,
) -> (
	count: int,
	array: bool,
	err: string,
) {
	highest: i64
	lua.pushnil(L)
	for lua.next(L, table) != 0 {
		if count >= out.remaining {return 0, false, "Lua result exceeds node budget"}
		count += 1
		key := lua.type(L, -2)
		if count == 1 {array = key == .NUMBER}
		if array && lua.isinteger(L, -2) {
			n := i64(lua.tointeger(L, -2))
			if n < 1 {return 0, false, "Lua array keys must start at one"}
			highest = max(highest, n)
		} else if array || key != .STRING {
			return 0, false, "use only string keys or a dense array in each Lua table"
		}
		lua.pop(L, 1)
	}
	if array && highest != i64(count) {return 0, false, "sparse Lua array"}
	out.remaining -= count
	return
}

// Conversion uses only raw, non-throwing stack operations after pcall.
// Shared subtrees are copied by value and charged once per expanded path.
@(private)
convert :: proc(L: ^lua.State, out: ^Conversion, depth: int) -> (json.Value, string) {
	#partial switch lua.type(L, -1) {
	case .STRING:
		s, why := copy_string(L, out, -1)
		if why != "" {return nil, why}
		return s, ""
	case .NUMBER:
		if lua.isinteger(L, -1) {return i64(lua.tointeger(L, -1)), ""}
		value := f64(lua.tonumber(L, -1))
		if math.is_inf(value) || math.is_nan(value) {return nil, "non-finite Lua number"}
		return value, ""
	case .BOOLEAN:
		return bool(lua.toboolean(L, -1)), ""
	case .TABLE:
	case:
		return nil, "unsupported value in Lua configuration"
	}
	if depth >= MAX_DEPTH {return nil, "Lua result too deeply nested"}
	if time.tick_since(out.start) >= MAX_TIME {return nil, "Lua time limit exceeded"}
	if lua.checkstack(L, 3) == 0 {return nil, "insufficient Lua stack space"}
	ptr := lua.topointer(L, -1)
	for ancestor in out.ancestors[:depth] {
		if ancestor == ptr {return nil, "cycle in Lua configuration"}
	}
	out.ancestors[depth] = ptr
	table := lua.gettop(L)
	n, array, why := shape(L, out, table)
	if why != "" {return nil, why}
	if array {
		items := make(json.Array, n)
		for &item, i in items {
			lua.rawgeti(L, table, lua.Integer(i + 1))
			item, why = convert(L, out, depth + 1)
			if why != "" {return nil, why}
			lua.pop(L, 1)
		}
		return items, ""
	}
	obj := make(json.Object, n)
	lua.pushnil(L)
	for lua.next(L, table) != 0 {
		key, key_err := copy_string(L, out, -2)
		if key_err != "" {return nil, key_err}
		value, value_err := convert(L, out, depth + 1)
		if value_err != "" {return nil, value_err}
		obj[key] = value
		lua.pop(L, 1)
	}
	return obj, ""
}
