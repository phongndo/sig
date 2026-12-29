package store

import "../model"
import "core:slice"
import "core:strings"

// Optional read-only working set for a long-lived editor. Created only by
// load/save. The snapshot and the state returned alongside it must remain
// immutable and alive through the next request. Nothing survives by pointer
// into the previous request's arena.
Validated :: struct {
	manifest: []byte,
	disk:     Disk_State,
}

// Copy the compact form first. A run reused by 16 history entries needs its
// strings copied only once. Expand reconstructs the arrays in the new arena.
@(private)
detach :: proc(previous: ^Validated) -> Disk_State {
	d := previous.disk
	d.origin, d.request_id = strings.clone(d.origin), strings.clone(d.request_id)
	d.project = detach_project(&d.project)
	d.undo = slice.clone(d.undo)
	d.redo = slice.clone(d.redo)
	for stack in ([2][]Disk_Snapshot{d.undo, d.redo}) {
		for &snap in stack {
			snap.origin = strings.clone(snap.origin)
			snap.request_id = strings.clone(snap.request_id)
			snap.project = detach_project(&snap.project)
			snap.reuse = slice.clone(snap.reuse)
			for &r in snap.reuse {r.pattern = strings.clone(r.pattern)}
		}
	}
	return d
}

@(private)
detach_project :: proc(p: ^model.Project) -> model.Project {
	result := model.Project {
		name           = strings.clone(p.name),
		tempo_milli    = p.tempo_milli,
		meter          = p.meter,
		tracks         = slice.clone(p.tracks),
		patterns       = slice.clone(p.patterns),
		clips          = slice.clone(p.clips),
		samples        = slice.clone(p.samples),
		routes         = slice.clone(p.routes),
		effects        = slice.clone(p.effects),
		audio_clips    = slice.clone(p.audio_clips),
		automation     = slice.clone(p.automation),
		plugin_presets = slice.clone(p.plugin_presets),
		freezes        = slice.clone(p.freezes),
		blends         = slice.clone(p.blends),
		prints         = slice.clone(p.prints),
		tempo_points   = slice.clone(p.tempo_points),
		meter_points   = slice.clone(p.meter_points),
		track_delays   = slice.clone(p.track_delays),
		articulations  = slice.clone(p.articulations),
		cc_fanout      = slice.clone(p.cc_fanout),
		macros         = slice.clone(p.macros),
		plugin_slots   = slice.clone(p.plugin_slots),
		track_colors   = slice.clone(p.track_colors),
		track_groups   = slice.clone(p.track_groups),
		note_details   = slice.clone(p.note_details),
	}
	for &td in result.track_delays {td.track = strings.clone(td.track)}
	for &art in result.articulations {
		art.track, art.id, art.name =
			strings.clone(art.track), strings.clone(art.id), strings.clone(art.name)
	}
	for &cf in result.cc_fanout {cf.track = strings.clone(cf.track)}
	for &m in result.macros {
		m.id, m.name, m.track = strings.clone(m.id), strings.clone(m.name), strings.clone(m.track)
		m.targets = slice.clone(m.targets)
		for &tgt in m.targets {
			tgt.kind, tgt.track = strings.clone(tgt.kind), strings.clone(tgt.track)
			tgt.target, tgt.param = strings.clone(tgt.target), strings.clone(tgt.param)
			tgt.curve = strings.clone(tgt.curve)
		}
	}
	for &sl in result.plugin_slots {
		sl.id, sl.track, sl.name =
			strings.clone(sl.id), strings.clone(sl.track), strings.clone(sl.name)
		sl.role, sl.format = strings.clone(sl.role), strings.clone(sl.format)
		sl.module_path, sl.class_id = strings.clone(sl.module_path), strings.clone(sl.class_id)
		sl.preset = strings.clone(sl.preset)
		sl.parameters = slice.clone(sl.parameters)
		for &prm in sl.parameters {prm.name = strings.clone(prm.name)}
	}
	for &tc in result.track_colors {
		tc.track, tc.color = strings.clone(tc.track), strings.clone(tc.color)
	}
	for &tg in result.track_groups {
		tg.id, tg.name, tg.color =
			strings.clone(tg.id), strings.clone(tg.name), strings.clone(tg.color)
		tg.tracks = slice.clone(tg.tracks)
		for &tid in tg.tracks {tid = strings.clone(tid)}
	}
	for &nd in result.note_details {
		nd.pattern, nd.note = strings.clone(nd.pattern), strings.clone(nd.note)
	}
	for &t in result.tracks {t.id, t.name = strings.clone(t.id), strings.clone(t.name)}
	for &s in result.samples {
		s.id, s.name = strings.clone(s.id), strings.clone(s.name)
		s.kind, s.preset = strings.clone(s.kind), strings.clone(s.preset)
	}
	for &r in result.routes {
		r.source, r.destination = strings.clone(r.source), strings.clone(r.destination)
	}
	for &fx in result.effects {
		fx.id, fx.track = strings.clone(fx.id), strings.clone(fx.track)
		fx.kind, fx.asset = strings.clone(fx.kind), strings.clone(fx.asset)
		fx.parameters = slice.clone(fx.parameters)
		for &param in fx.parameters {param.name = strings.clone(param.name)}
	}
	for &c in result.prints {
		c.track, c.preset = strings.clone(c.track), strings.clone(c.preset)
		c.source_sha256, c.media_sha256 =
			strings.clone(c.source_sha256), strings.clone(c.media_sha256)
		c.wav_sha256 = strings.clone(c.wav_sha256)
	}
	for &b in result.blends {b.from, b.to = strings.clone(b.from), strings.clone(b.to)}
	for &f in result.freezes {
		f.track, f.sample = strings.clone(f.track), strings.clone(f.sample)
		f.source_sha256, f.wav_sha256 = strings.clone(f.source_sha256), strings.clone(f.wav_sha256)
	}
	for &preset in result.plugin_presets {
		preset.id, preset.name = strings.clone(preset.id), strings.clone(preset.name)
		preset.track, preset.format = strings.clone(preset.track), strings.clone(preset.format)
		preset.class_id = strings.clone(preset.class_id)
		preset.sha256 = strings.clone(preset.sha256)
	}
	for &lane in result.automation {
		lane.track, lane.parameter = strings.clone(lane.track), strings.clone(lane.parameter)
		lane.points = slice.clone(lane.points)
		for &point in lane.points {point.shape = strings.clone(point.shape)}
	}
	for &a in result.audio_clips {
		a.id, a.sample = strings.clone(a.id), strings.clone(a.sample)
	}
	for &c in result.clips {
		c.id = strings.clone(c.id)
		c.track, c.pattern = strings.clone(c.track), strings.clone(c.pattern)
	}
	for &pat in result.patterns {
		pat.id, pat.name = strings.clone(pat.id), strings.clone(pat.name)
		pat.expression = slice.clone(pat.expression)
		for &e in pat.expression {
			e.id, e.kind, e.phase =
				strings.clone(e.id), strings.clone(e.kind), strings.clone(e.phase)
		}
		pat.notes = slice.clone(pat.notes)
		for &n in pat.notes {
			n.id, n.sample = strings.clone(n.id), strings.clone(n.sample)
			n.articulation = strings.clone(n.articulation)
		}
	}
	return result
}
