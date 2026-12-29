// Bundle adapter. A writer holds a stable directory handle from
// before reading the head until after atomic replacement. Readers open
// exactly one immutable manifest and require no lock.
package store

import "../files"
import "../model"
import "../session"
import "../wire"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"

load :: proc(
	root: string,
	dir: files.Directory = files.INVALID,
	previous: ^Validated = nil,
	keep: ^Validated = nil,
	matches_previous: ^bool = nil,
) -> (
	^session.State,
	string,
) {
	if matches_previous != nil {matches_previous^ = false}
	data: []byte
	err: string
	if dir == files.INVALID {
		data, err = files.read_child(root, "project.json", 16 << 20)
	} else {
		data, err = files.read_leaf(dir, "project.json", 16 << 20)
	}
	if err != "" {return nil, err}
	if previous != nil && len(data) > 0 && string(data) == string(previous.manifest) {
		if matches_previous != nil {matches_previous^ = true}
		copy := detach(previous)
		state, why := expand(&copy)
		if keep != nil && why == "" {keep^ = {data, copy}}
		return state, why
	}
	disk: Disk_State
	if !manifest(data) ||
	   json.unmarshal(
		   data,
		   &disk,
		   .JSON,
		   flags = {.Disallow_Unknown_Fields, .Disallow_Integer_Wrap},
	   ) !=
		   nil {
		return nil, "malformed or oversized project.json"
	}
	// Migrate every snapshot before it can participate in undo or redo.
	// A v10 manifest must state its meter, even when it uses common time.
	if disk.schema < 10 {
		disk.project.meter = {4, 4}
		for &snap in disk.undo {snap.project.meter = {4, 4}}
		for &snap in disk.redo {snap.project.meter = {4, 4}}
	} else {
		if !model.valid_meter(disk.project.meter) {return nil, "invalid project meter"}
		for stack in ([2][]Disk_Snapshot{disk.undo, disk.redo}) {
			for &snap in stack {
				if !model.valid_meter(snap.project.meter) {return nil, "invalid history meter"}
			}
		}
	}
	// Restore the seek index once per independent snapshot. No derived
	// value from an external document participates in clock arithmetic.
	if !model.index_meters(
		model.meter_map(&disk.project),
	) {return nil, "invalid project meter map"}
	if !model.index_tempos(model.clock(&disk.project)) {return nil, "invalid project tempo map"}
	for stack in ([2][]Disk_Snapshot{disk.undo, disk.redo}) {
		for &snap in stack {
			if !model.index_meters(
				model.meter_map(&snap.project),
			) {return nil, "invalid history meter map"}
			if !model.index_tempos(
				model.clock(&snap.project),
			) {return nil, "invalid history tempo map"}
		}
	}
	disk.schema = session.SCHEMA
	s, why := expand(&disk)
	if why != "" {return nil, why}
	if why = session.validate(s); why != "" {return nil, why}
	if keep != nil {keep^ = {data, disk}}
	return s, ""
}

// Bound history by count and serialized resources. Drop oldest entries first.
// The newest state must always be reopenable by the same input checks.
save :: proc(
	root: string,
	state: ^session.State,
	create := false,
	dir: files.Directory = files.INVALID,
	keep: ^Validated = nil,
	expected: []byte = nil,
) -> string {
	retained := context.allocator
	parent := dir
	if dir == files.INVALID {
		why: string
		parent, why = files.open_dir(root)
		if why != "" {return why}
	}
	defer if dir == files.INVALID {files.close(parent)}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	s := state^
	s.schema = session.SCHEMA
	// Compact metadata belongs to the receipt when requested. Otherwise
	// keep it alongside the temporary output, before the retry checkpoint.
	temporary := vm.arena_allocator(&scratch)
	context.allocator = retained if keep != nil else temporary
	disk := compress(&s)
	context.allocator = temporary
	for {
		attempt := vm.arena_temp_begin(&scratch)
		defer vm.arena_temp_end(attempt)
		data, ok := encode(disk)
		if ok && wire.safe(data) {
			why := files.publish_leaf(parent, "project.json", data, !create, expected)
			if why == "" {
				state^ = s
				if keep != nil {keep^ = {slice.clone(data, retained), disk}}
			}
			return why
		}
		if len(s.undo) + len(s.redo) == 0 {return "project exceeds serialization budget"}
		// Runs point only toward the head. Dropping an oldest element
		// cannot invalidate any of the remaining references.
		if len(s.undo) >= len(s.redo) {
			s.undo = s.undo[1:]
			disk.undo = disk.undo[1:]
		} else {
			s.redo = s.redo[1:]
			disk.redo = disk.redo[1:]
		}
	}
}

create :: proc(root, name: string) -> string {
	s := session.create(name)
	if why := session.validate(&s); why != "" {return why}
	if os.mkdir(root) !=
	   nil {return "cannot create project directory (already exists or parent missing)"}
	assets, renders := fmt.aprintf("%s/assets", root), fmt.aprintf("%s/renders", root)
	if os.mkdir(assets) == nil && os.mkdir(renders) == nil {
		if why := save(root, &s, true); why == "" {return ""}
	}
	os.remove(assets)
	os.remove(renders)
	os.remove(root)
	return "cannot initialize project bundle"
}
