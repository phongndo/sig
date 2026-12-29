package session

import "../model"

Mixer_Output_Gain :: struct {
	track:   string,
	gain_db: f64,
}

Mixer_Route :: struct {
	track, output: string,
}
Mixer_Send :: struct {
	track, output: string,
	gain_db:       f64,
}
Mixer_Remove_Send :: struct {
	track, output: string,
}

@(private)
edit_route :: proc(d: ^Draft, c: Mixer_Route) -> string {
	if model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
	if c.output != "" {
		if model.index(d.tracks[:], c.output) < 0 {return "unknown output track"}
		if c.track == c.output {return "route cannot target its own track"}
	}
	for &r, i in d.routes {
		if !r.send && r.source == c.track {
			if c.output == "" {
				ordered_remove(&d.routes, i)
			} else {
				r.destination = c.output
				r.gain_db = 0
			}
			return ""
		}
	}
	if c.output != "" {
		append(&d.routes, model.Route{c.track, c.output, 0, false})
	}
	return ""
}

@(private)
edit_send :: proc(d: ^Draft, c: Mixer_Send) -> string {
	if model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
	if model.index(d.tracks[:], c.output) < 0 {return "unknown output track"}
	if c.track == c.output {return "route cannot target its own track"}
	if !(c.gain_db >= -120 && c.gain_db <= 0) {return "send gain must be -120..0 dB"}
	gain := 0.0 if c.gain_db == 0 else c.gain_db
	for &r in d.routes {
		if r.send && r.source == c.track && r.destination == c.output {
			r.gain_db = gain
			return ""
		}
	}
	append(&d.routes, model.Route{c.track, c.output, gain, true})
	return ""
}

@(private)
remove_send :: proc(d: ^Draft, c: Mixer_Remove_Send) -> string {
	if model.index(d.tracks[:], c.track) < 0 {return "unknown track"}
	for r, i in d.routes {
		if r.send && r.source == c.track && r.destination == c.output {
			ordered_remove(&d.routes, i)
			return ""
		}
	}
	return "unknown send"
}
