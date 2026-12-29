package luavm

import c "core:c"
import lua "vendor:lua/5.4"

// The standard tostring on a table or function can expose its address.
@(private)
scalar_string :: proc "c" (L: ^lua.State) -> c.int {
	#partial switch lua.type(L, 1) {
	case .STRING, .NUMBER, .BOOLEAN, .NIL:
		lua.L_tostring(L, 1)
		return 1
	case:
		lua.L_error(L, "tostring expects a scalar")
		return 0
	}
}

// Lua upvalues are pseudo-indices immediately below its registry index.
@(private)
UPVALUE :: lua.REGISTRYINDEX

// Avoid locale-sensitive ordering and charge long common prefixes.
@(private)
key_less :: proc "c" (L: ^lua.State) -> c.int {
	b := budget(L)
	b.table_work += 1
	if b.table_work > MAX_INSTRUCTIONS {interrupt(L, b)}
	if lua.type(L, 1) == .STRING {
		a, z := borrowed_string(L, 1), borrowed_string(L, 2)
		b.compared_bytes += min(len(a), len(z))
		if b.compared_bytes > 32 << 20 {interrupt(L, b)}
		lua.pushboolean(L, a < z)
	} else {
		lua.pushboolean(L, lua.compare(L, 1, 2, .LT))
	}
	return 1
}

@(private)
ordered_next :: proc "c" (L: ^lua.State) -> c.int {
	i := lua.tointeger(L, UPVALUE - 3)
	for {
		i += 1
		lua.rawgeti(L, UPVALUE - 2, i)
		if lua.isnil(L, -1) {return 0}
		lua.pushvalue(L, -1)
		lua.rawget(L, UPVALUE - 1)
		if !lua.isnil(L, -1) {
			lua.pushinteger(L, i)
			lua.replace(L, UPVALUE - 3)
			return 2
		}
		lua.pop(L, 2)
	}
}

// Hash iteration order varies by VM. Snapshot keys in the budgeted Lua
// heap, then sort numbers or byte strings. The iterator skips deleted keys
// and observes current values. New keys appear on the next pairs() call.
@(private)
ordered_pairs :: proc "c" (L: ^lua.State) -> c.int {
	if !lua.istable(L, 1) {lua.L_error(L, "pairs expects a table")}
	lua.settop(L, 1)
	lua.newtable(L)
	b := budget(L)
	count := 0
	kind: lua.Type
	lua.pushnil(L)
	for lua.next(L, 1) != 0 {
		key := lua.type(L, -2)
		if count == 0 {kind = key}
		if key != kind || (kind != .STRING && kind != .NUMBER) {
			lua.L_error(L, "pairs expects string or numeric keys of one kind")
		}
		count += 1
		b.table_work += 1
		if count > MAX_NODES || b.table_work > MAX_INSTRUCTIONS {interrupt(L, b)}
		lua.pop(L, 1)
		lua.pushvalue(L, -1)
		lua.rawseti(L, 2, lua.Integer(count))
	}
	lua.pushvalue(L, UPVALUE - 1)
	lua.pushvalue(L, 2)
	lua.pushcfunction(L, key_less)
	lua.call(L, 2, 0)
	lua.pushvalue(L, 1)
	lua.pushvalue(L, 2)
	lua.pushinteger(L, 0)
	lua.pushcclosure(L, ordered_next, 3)
	lua.pushvalue(L, 1)
	lua.pushnil(L)
	return 3
}
