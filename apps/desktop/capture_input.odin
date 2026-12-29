// The list is a user-requested snapshot. Never keep a device, context or
// driver-owned pointer alive between a scan and a take.
package main

import vm "core:mem/virtual"
import "core:slice"
import "core:sync"
import "core:thread"
import ma "vendor:miniaudio"

Capture_Channel :: enum {
	Stereo,
	Mono_1,
	Mono_2,
}

Capture_Input :: struct {
	backend: ma.backend,
	id:      ma.device_id,
	name:    [ma.MAX_DEVICE_NAME_LENGTH + 1]byte,
	size:    int, // zero is the system default
	system:  bool,
}

Capture_Choice :: struct {
	source:  Capture_Input,
	channel: Capture_Channel,
}

Capture_Picker :: struct {
	choice, draft: Capture_Choice,
	list:          []Capture_Input,
	first:         int,
	scanned:       bool,
	problem:       string,
	scan:          ^Capture_Scan,
	worker:        ^thread.Thread,
}

@(private)
Capture_Scan :: struct {
	arena:   vm.Arena,
	done:    bool,
	list:    []Capture_Input,
	problem: string,
}

@(private)
capture_same_input :: proc(a, b: ^Capture_Input) -> bool {
	if a.size == 0 || b.size == 0 {return a.size == b.size}
	return(
		a.backend == b.backend &&
		a.size == b.size &&
		a.name == b.name &&
		bool(ma.device_id_equal(&a.id, &b.id)) \
	)
}

@(private)
capture_index :: proc(source: ^Capture_Input, list: []Capture_Input) -> int {
	if source.size == 0 {return 0}
	match := -1
	for &item, i in list {
		if item.backend == source.backend && ma.device_id_equal(&item.id, &source.id) {
			// Reject recycled IDs and ambiguity. Never guess by display name or row.
			if match >= 0 || !capture_same_input(&item, source) {return -1}
			match = i + 1
		}
	}
	return match
}

@(private)
capture_list :: proc(ctx: ^ma.context_type) -> ([]Capture_Input, string) {
	infos: [^]ma.device_info
	count: u32
	if ctx.backend == .null || ma.context_get_devices(ctx, nil, nil, &infos, &count) != .SUCCESS {
		return nil, "Cannot list audio inputs. Check device connections and permissions."
	}
	n := 0
	for &info in infos[:count] {if info.name[0] != 0 {n += 1}}
	items := make([]Capture_Input, n)
	n = 0
	for &info in infos[:count] {
		if info.name[0] == 0 {continue}
		item := &items[n]
		item.backend, item.id, item.system = ctx.backend, info.id, bool(info.isDefault)
		for ch in info.name {
			if ch == 0 {break}
			item.name[item.size] = byte(ch)
			item.size += 1
		}
		n += 1
	}
	return items, ""
}

@(private)
capture_scan_worker :: proc(scan: ^Capture_Scan) {
	defer sync.atomic_store(&scan.done, true)
	ctx: ma.context_type
	if ma.context_init(nil, 0, nil, &ctx) != .SUCCESS {
		scan.problem = "Cannot start the audio backend to list inputs."
		return
	}
	defer ma.context_uninit(&ctx)
	context.allocator = vm.arena_allocator(&scan.arena)
	scan.list, scan.problem = capture_list(&ctx)
}

@(private)
capture_scan :: proc(p: ^Capture_Picker) {
	if p.scan != nil {return}
	p.scan = new(Capture_Scan)
	p.worker = thread.create_and_start_with_poly_data(p.scan, capture_scan_worker)
	if p.worker == nil {
		free(p.scan)
		p.scan = nil
		p.problem = "Cannot start the input scan."
	}
}

@(private)
capture_picker_finish :: proc(p: ^Capture_Picker) {
	thread.join(p.worker)
	thread.destroy(p.worker)
	delete(p.list)
	p.list, p.problem = slice.clone(p.scan.list), p.scan.problem
	vm.arena_destroy(&p.scan.arena)
	capture_scroll_choice(p)
	p.scanned = true
	free(p.scan)
	p.scan, p.worker = nil, nil
}

capture_picker_poll :: proc(p: ^Capture_Picker) -> bool {
	if p.scan == nil || !sync.atomic_load(&p.scan.done) {return false}
	capture_picker_finish(p)
	return true
}

capture_picker_close :: proc(p: ^Capture_Picker) {
	if p.scan != nil {capture_picker_finish(p)}
	delete(p.list)
	p^ = {}
}

@(private)
capture_width :: proc "contextless" (channel: Capture_Channel) -> int {
	return 2 if channel == .Stereo else 1
}

@(private)
capture_channels_ok :: proc "contextless" (channel: Capture_Channel, count: u32) -> bool {
	return count >= 1 && count <= ma.MAX_CHANNELS && (channel != .Mono_2 || count >= 2)
}
