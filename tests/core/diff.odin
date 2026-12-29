package core_tests

import "../../src/api"
import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
large_note_diff :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	tmp, err := os.mkdir_temp("", "sig-diff-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/Many.sigproj", tmp)
	if !testing.expect_value(t, store.create(root, "Many"), "") {return}
	notes := make([]model.Note, model.MAX_NOTES)
	for &n, i in notes {
		n = {fmt.aprintf("n%d", i), "hit", 7, 60, 100, 120, ""}
	}
	s := session.create("Many")
	s.project.samples = []model.Sample{{id = "hit", name = "Hit"}}
	s.project.patterns = []model.Pattern{{"p", "Pattern", model.BAR, notes[1:], nil}}
	prev := s.project
	prev.patterns = []model.Pattern{{"p", "Pattern", model.BAR, notes, nil}}
	s.revision = 42
	s.undo = []session.Snapshot{{prev, "cli", "first"}}
	if !testing.expect_value(t, store.save(root, &s), "") {return}

	// An early insertion shifts MAX_NOTES-1 positions. The diff should need
	// just one row. A full-lane quantization still returns one small page.
	expected_total := model.MAX_NOTES - 1
	qbody := fmt.aprintf(
		`{{"offset":%d,"limit":4,"edits":{{"version":1,"commands":[{{"op":"note.quantize","sample":"hit","pattern":"p","from_tick":0,"to_tick":3840,"grid":240,"strength":100}}]}}}}`,
		expected_total - 2,
	)
	for body, i in ([2]string{`{"expected_revision":42,"undo":1}`, qbody}) {
		request: vm.Arena
		defer vm.arena_destroy(&request)
		context.allocator = vm.arena_allocator(&request)
		context.temp_allocator = context.allocator
		data, ok := api.call(root, "diff", transmute([]byte)body, "cli")
		if !testing.expect(t, ok && len(data) < 2048, string(data)) {return}
		result, why := json.parse(data, .JSON, true)
		if !testing.expect(t, why == nil) {return}
		obj := result.(json.Object)
		items := obj["items"].(json.Array)
		testing.expect(t, !obj["has_more"].(bool) && obj["revision"].(i64) == 42)
		if i == 0 {
			if !testing.expect(t, len(items) == 1 && obj["total"].(i64) == 1) {return}
			row := items[0].(json.Object)
			testing.expect(t, row["change"].(string) == "added" && row["id"].(string) == "n0")
			_, absent := row["before"].(json.Null)
			testing.expect(t, absent && row["after_index"].(i64) == 0)
		} else {
			if !testing.expect(
				t,
				len(items) == 2 && obj["total"].(i64) == i64(expected_total),
			) {return}
			row := items[1].(json.Object)
			last_id := fmt.aprintf("n%d", expected_total)
			testing.expect(t, row["id"].(string) == last_id && row["pattern"].(string) == "p")
			testing.expect(
				t,
				row["before"].(json.Object)["tick"].(i64) == 7 &&
				row["after"].(json.Object)["tick"].(i64) == 0,
			)
		}
	}
}
