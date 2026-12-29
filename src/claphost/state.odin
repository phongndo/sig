// CLAP 1.2 state and stream extensions. Run save/load on the initialization
// thread while the plug-in is deactivated. Native bytes stay opaque to Sig.
package claphost

EXT_STATE :: "clap.state"
State_Input :: struct {
	ctx:  rawptr,
	read: proc "c" (stream: ^State_Input, buffer: rawptr, size: u64) -> i64,
}
State_Output :: struct {
	ctx:   rawptr,
	write: proc "c" (stream: ^State_Output, buffer: rawptr, size: u64) -> i64,
}
Plugin_State :: struct {
	save: proc "c" (plugin: ^Plugin, stream: ^State_Output) -> bool,
	load: proc "c" (plugin: ^Plugin, stream: ^State_Input) -> bool,
}

@(private)
State_Cursor :: struct {
	data:   []byte,
	at:     int,
	failed: bool,
}

@(private)
state_read :: proc "c" (stream: ^State_Input, buffer: rawptr, size: u64) -> i64 {
	c := (^State_Cursor)(stream.ctx)
	if size > 0 && buffer == nil {c.failed = true; return -1}
	n := int(min(size, u64(len(c.data) - c.at)))
	if n > 0 {
		copy(([^]byte)(buffer)[:n], c.data[c.at:c.at + n])
		c.at += n
	}
	return i64(n)
}

@(private)
state_write :: proc "c" (stream: ^State_Output, buffer: rawptr, size: u64) -> i64 {
	c := (^State_Cursor)(stream.ctx)
	if size > u64(len(c.data) - c.at) || (size > 0 && buffer == nil) {c.failed = true; return -1}
	if size > 0 {
		copy(c.data[c.at:], ([^]byte)(buffer)[:int(size)])
		c.at += int(size)
	}
	return i64(size)
}

save_native :: proc(inst: ^Instance, storage: []byte) -> (int, bool, string) {
	if inst == nil ||
	   inst.state != .Initialized {return 0, false, "inactive CLAP instance required"}
	ext := (^Plugin_State)(inst.plugin.get_extension(inst.plugin, EXT_STATE))
	if ext == nil {return 0, false, ""}
	if ext.save == nil || ext.load == nil {return 0, false, "invalid CLAP state extension"}
	cursor := State_Cursor {
		data = storage,
	}
	output := State_Output{&cursor, state_write}
	if !ext.save(inst.plugin, &output) ||
	   cursor.failed {return 0, false, "cannot capture CLAP state"}
	return cursor.at, true, ""
}

restore_native :: proc(inst: ^Instance, data: []byte) -> string {
	if inst == nil || inst.state != .Initialized {return "inactive CLAP instance required"}
	ext := (^Plugin_State)(inst.plugin.get_extension(inst.plugin, EXT_STATE))
	if ext == nil || ext.load == nil {return "CLAP plug-in cannot load state"}
	cursor := State_Cursor {
		data = data,
	}
	input := State_Input{&cursor, state_read}
	if !ext.load(inst.plugin, &input) || cursor.failed {return "cannot restore CLAP state"}
	// State may change the active port configuration. Refresh it before
	// exposing parameter metadata or preparing a block.
	for desc in inst.mod.descriptors {
		if desc.id != inst.desc_id {continue}
		caps, why := probe_ports(inst, desc)
		if why != .None {return "unsupported CLAP port layout after state restore"}
		inst.ports = caps
		return ""
	}
	return "missing CLAP descriptor"
}
