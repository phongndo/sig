// A private one-pass preview. The UI explicitly names one trusted class,
// project snapshot and mixer row. Neither the project nor MCP can arm it.
package main

import "../../src/api"
import "../../src/files"
import m "../../src/monitor"
import host "../../src/pluginhost"
import "core:os"
import "core:strconv"
import "core:sync"
import "core:time"

Listen_Mode :: enum {
	Track,
	Source,
	Song,
}

listen_child :: proc(args: []string, mode: Listen_Mode) -> int {
	rehearse := mode == .Song
	count := 9 if rehearse else 8
	if len(args) != count && len(args) != count + 1 {return 2}
	if rehearse && (args[8] == "" || len(args[8]) > 64) {return 2}
	region, ok := m.attach(args[0], audition = true)
	if !ok {return 2}
	defer m.close(&region)
	p := region.page
	if why := stream_listen(p, args, mode); why != "" {
		m.fail(p, why)
		return 1
	}
	sync.atomic_store(&p.phase, .Stopped)
	return 0
}

@(private)
stream_listen :: proc(p: ^m.Page, args: []string, mode: Listen_Mode) -> string {
	rehearse := mode == .Song
	if sync.atomic_load(&p.stop) {return ""}
	format, path, id := args[1], args[2], args[3]
	root, track, expected := args[4], args[5], args[7]
	revision, valid := strconv.parse_int(args[6], 10)
	if (format != "clap" && format != "vst3") ||
	   !os.is_absolute_path(path) ||
	   len(id) == 0 ||
	   len(id) > 1024 ||
	   !os.is_absolute_path(root) ||
	   !os.is_absolute_path(expected) ||
	   !valid ||
	   revision < 0 ||
	   len(args[6]) > 16 ||
	   p.window != .None ||
	   p.capture ||
	   sync.atomic_load(&p.phase) != .Opening ||
	   sync.atomic_load(&p.read) != 0 ||
	   sync.atomic_load(&p.write) != 0 ||
	   sync.atomic_load(&p.total) != 0 ||
	   sync.atomic_load(&p.wet) > 1000 {
		return "Invalid plug-in audition request"
	}
	state := ""
	state_index := 9 if rehearse else 8
	if len(args) > state_index {
		state = args[state_index]
		if !os.is_absolute_path(state) {return "Invalid plug-in state path"}
	}
	keep: api.Validated
	head, err := api.head(root, &keep)
	if err != "" {return err}
	manifest, why := files.read(expected, len(keep.manifest))
	if why != "" ||
	   revision != head.revision ||
	   p.tempo_milli != head.project.tempo_milli ||
	   string(manifest) != string(keep.manifest) {
		return "Project changed. Reopen Plug-ins."
	}
	listener: ^host.Listener
	issue: string
	if rehearse {
		listener, issue = host.plan_rehearsal(head.project, root, track, args[8], m.RATE, p.meter)
	} else {
		listener, issue = host.plan_listener(
			head.project,
			root,
			track,
			m.RATE,
			preinsert = mode == .Source,
		)
	}
	if issue != "" {return issue}
	if sync.atomic_load(&p.stop) {return ""}
	initial: [m.MAX_PARAMS]host.Setting
	n := p.initial_count
	if n < 0 || n > len(initial) {return "Invalid plug-in parameters"}
	for value, i in p.initial[:n] {initial[i] = {value.id, value.value}}
	inst, reason := host.open(format, path, id, state, live = true)
	if reason != "" {return reason}
	defer host.close(inst)
	if sync.atomic_load(&p.stop) {return ""}
	problem := host.prepare_listener(
		listener,
		inst,
		m.BLOCK,
		initial[:n],
		sync.atomic_load(&p.wet),
	)
	if problem != "" {return problem}
	sync.atomic_store(&p.latency, u32(inst.latency))
	sync.atomic_store(&p.total, u32(listener.frames))
	sync.atomic_store(&p.progress, 1)
	if issue = listen_blocks(p, listener, rehearse); issue != "" {return issue}
	if rehearse {return host.release_rehearsal(listener)}
	return ""
}

@(private)
listen_blocks :: proc(p: ^m.Page, listener: ^host.Listener, rehearse: bool) -> string {
	values: [m.MAX_CHANGES]m.Control
	changes: [m.MAX_CHANGES]host.Setting
	total := u32(listener.frames)
	lead := min(total, u32(clamp(p.lead, m.BLOCK, m.CAPACITY - m.BLOCK)))
	heart := sync.atomic_load(&p.heart)
	last := time.tick_now()
	head: u32
	primed := false
	for !sync.atomic_load(&p.stop) {
		if next := sync.atomic_load(&p.heart); next != heart {
			last, heart = time.tick_now(), next
			sync.atomic_add(&p.progress, 1)
		} else if time.tick_since(last) > 3 * time.Second {return "Editor disconnected"}
		read := sync.atomic_load(&p.read)
		if read > head ||
		   head - read >
			   m.CAPACITY {return "Invalid rehearsal stream position" if rehearse else "Invalid effect stream position"}
		if read == total {return ""}
		if head - read >= lead || head == total {
			if !primed {sync.atomic_store(&p.phase, .Playing); primed = true}
			time.sleep(500 * time.Microsecond)
			continue
		}
		count := 0
		if primed {
			count = m.drain_controls(p, &values)
			for value, i in values[:count] {changes[i] = {value.id, value.value}}
		}
		out, why := host.listen_block(listener, changes[:count], sync.atomic_load(&p.wet))
		if why != "" {return why}
		n := len(out[0])
		if n == 0 {continue}
		if n > m.BLOCK || n > int(total - head) {return "Invalid audition stream length"}
		// Latency trimming can split a block anywhere, including ring wrap.
		for i in 0 ..< n {
			p.samples[(head + u32(i)) & (m.CAPACITY - 1)] = {out[0][i], out[1][i]}
		}
		head += u32(n)
		sync.atomic_store(&p.write, head)
	}
	return ""
}
