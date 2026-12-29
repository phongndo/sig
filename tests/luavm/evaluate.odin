package luavm_tests

import "../../src/luavm"
import "core:encoding/json"
import vm "core:mem/virtual"
import "core:strings"
import "core:testing"

run :: proc(source: string, prelude := "") -> (json.Value, string) {
	return luavm.evaluate(transmute([]byte)source, prelude)
}

@(test)
evaluate_configuration :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	result, why := run(
		`
local a = {}
for i, v in ipairs({"Kick", "Bass"}) do table.insert(a, v) end
table.insert(a, 2, "Clap")
local n = 0
for _, v in pairs({a=1, b=2}) do n = n + v end
assert(type(a) == "table")
local shared = {enabled=true}
return {name=table.concat(a, " · "), count=n, ratio=ratio(5), preset=shared,
        values={shared, false, { [2]=2, [1]=1 }, {}}, count2=select("#",1,2,3)}
`,
		`function ratio(n) return math.floor(n) / 2 end`,
	)
	testing.expect_value(t, why, "")
	if why != "" {return}
	obj := result.(json.Object)
	testing.expect_value(t, obj["name"].(string), "Kick · Clap · Bass")
	testing.expect_value(t, obj["count"].(i64), 3)
	testing.expect_value(t, obj["count2"].(i64), 3)
	testing.expect_value(t, obj["ratio"].(f64), 2.5)
	values := obj["values"].(json.Array)
	testing.expect(t, !values[1].(bool))
	testing.expect_value(t, values[2].(json.Array)[0].(i64), 1)
	testing.expect_value(t, len(values[3].(json.Object)), 0)
	nested := values[0].(json.Object)
	nested["enabled"] = false
	testing.expect(t, obj["preset"].(json.Object)["enabled"].(bool))
}

@(test)
isolation :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	_, why := run(
		`
assert(_G == nil and load == nil and loadfile == nil and dofile == nil and loadstring == nil)
assert(io == nil and debug == nil and os == nil and package == nil and require == nil)
assert(print == nil and warn == nil and pcall == nil and xpcall == nil and coroutine == nil)
assert(setmetatable == nil and getmetatable == nil and collectgarbage == nil and rawset == nil)
assert(string == nil and utf8 == nil and math.random == nil and math.randomseed == nil)
assert(table.sort == nil and table.unpack == nil and table.move == nil)
secret = 42
math.floor = nil
return {}
`,
	)
	testing.expect_value(t, why, "")
	_, fresh := run(`assert(secret == nil and math.floor(2.5) == 2) return {}`)
	testing.expect_value(t, fresh, "")
	_, prelude := run("return {}", "while true do end")
	testing.expect(t, strings.contains(prelude, "instruction"))
}

@(test)
reject_malformed :: proc(t: ^testing.T) {
	sources := [?]string {
		"",
		"\x1bLua",
		"\xff",
		"return {}\x00",
		"invalid syntax",
		"return",
		"return nil",
		"return 1",
		"return true",
		"return {}, 2",
		"return {math.floor}",
		"return {1/0}",
		"return {0/0}",
		"return {1, a=1}",
		"return {[0]=1}",
		"return {[-1]=1}",
		"return {[1.5]=1}",
		"return {[true]=1}",
		"return {[{}]=1}",
		"return {1,nil,3}",
		"return {[9223372036854775807]=true}",
		"local t={} t.t=t return t",
		"local t={} t.a={b=t} return t",
		"error({})",
		"error('')",
		"error(1)",
		`return {["\0"]=1}`,
		`return {"\xFF"}`,
		`return {("x"):rep(10)}`,
		`return {require("os")}`,
		`return {pcall(function() end)}`,
		"local v={} for i=1,32 do v={v} end return v",
		"return {tostring({})}",
		"return {tostring(type)}",
		"return {pairs({[false]=1})}",
		"local t={} table.insert(t, math.mininteger, 1) return t",
		"local t={} table.insert(t, math.maxinteger, 1) return t",
		"return {table.concat({},'',math.mininteger,math.maxinteger)}",
		"return {table.concat({},'',0,math.maxinteger)}",
	}
	for source in sources {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		result, why := run(source)
		testing.expect(t, result == nil && why != "", source)
	}
}

@(test)
reject_resource_exhaustion :: proc(t: ^testing.T) {
	cases := [?][2]string {
		{"while true do end", "instruction"},
		{"local function f() return f() end return f()", "instruction"},
		{"local s='a' for i=1,30 do s=s..s end return {s}", "memory"},
		{"local a={} for i=1,5000 do table.insert(a,1,i) end return a", "instruction"},
		{"local t={1} for i=1,16 do t={t,t} end return t", "node"},
		{
			"local s='x' for i=1,15 do s=s..s end local a={} for i=1,32 do a[i]=s end return a",
			"text",
		},
		{
			"local s='x' for i=1,15 do s=s..s end local a={} for i=1,32 do a[i]={[s]=i} end return a",
			"text",
		},
	}
	for item in cases {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		result, why := run(item.x)
		testing.expect(t, result == nil && strings.contains(why, item.y), why)
	}
}

@(test)
deterministic_pairs :: proc(t: ^testing.T) {
	for _ in 0 ..< 10 {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		result, why := run(
			`
local keys = {}
local obj = { z=2, x=0, a=1, b=2 }
for k,v in pairs(obj) do
  table.insert(keys,k)
  obj.x = nil
  obj.y = true
end
for k,v in pairs({[3] = 1, [-2] = 0, [7] = 6}) do table.insert(keys,tostring(k)) end
assert(tostring(true) == "true" and tostring(nil) == "nil")
return {table.concat(keys, ",")}
`,
		)
		testing.expect_value(t, why, "")
		if why == "" {testing.expect_value(t, result.(json.Array)[0].(string), "a,b,z,-2,3,7")}
	}
}

@(test)
bounds :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	oversized := make([]byte, luavm.MAX_SOURCE_BYTES + 1)
	_, why := luavm.evaluate(oversized, "")
	testing.expect(t, why != "")
	_, limit := run("local v={} for i=1,31 do v={v} end return v")
	testing.expect_value(t, limit, "")
	data, ok := run("local t={} for i=1,16383 do table.insert(t,i) end return t")
	testing.expect_value(t, ok, "")
	if ok == "" {testing.expect_value(t, len(data.(json.Array)), 16383)}
	_, nodes := run("local t={} for i=1,16384 do table.insert(t,i) end return t")
	testing.expect(t, strings.contains(nodes, "node"))
}

@(test)
native_work_deadline :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	// next() still scans the backing array of a cleared table. Each scan
	// is a single native call and invisible to Lua's instruction counter.
	_, why := run(
		`
local t = {}
for i = 1, 65536 do t[i] = true end
for i = 1, 65536 do t[i] = nil end
while true do for k in pairs(t) do break end end
`,
	)
	testing.expect_value(t, why, "Lua time limit exceeded")
	_, fresh := run("return {}")
	testing.expect_value(t, fresh, "")
}
