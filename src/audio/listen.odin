package audio

import "../model"
import "core:mem"

// Transient monitor controls identify notes by destination track and sample
// ID, independent of pattern reuse, clip order, pitch and impulse assets.
Lane_ID :: struct {
	track, sample: string,
}

Listen :: struct {
	bus:        string, // exclusive monitored bus in place of persisted track solos
	mute, solo: []Lane_ID,
}

@(private)
Listen_Mask :: struct {
	mute, solo: [model.MAX_ITEMS][model.MAX_ITEMS]bool,
	any_solo:   bool,
}

@(private)
listen_mask :: proc(
	p: ^model.Project,
	listen: Listen,
	temp: mem.Allocator,
) -> (
	^Listen_Mask,
	string,
) {
	if listen.bus != "" &&
	   model.index(p.tracks, listen.bus) < 0 {return nil, "listen bus references unknown track"}
	if len(listen.mute) + len(listen.solo) == 0 {return nil, ""}
	if len(p.samples) > model.MAX_ITEMS ||
	   len(p.tracks) > model.MAX_ITEMS {return nil, "too many tracks or samples for listen"}
	mask := new(Listen_Mask, temp)
	mask.any_solo = len(listen.solo) > 0
	for lanes, k in ([2][]Lane_ID{listen.mute, listen.solo}) {
		if len(lanes) > len(p.tracks) * len(p.samples) {return nil, "too many listen lanes"}
		for lane in lanes {
			track, sample := model.index(p.tracks, lane.track), model.index(p.samples, lane.sample)
			if track < 0 ||
			   sample < 0 {return nil, "listen lane references unknown track or sample"}
			flag := &mask.mute[track][sample] if k == 0 else &mask.solo[track][sample]
			if flag^ {return nil, "duplicate listen lane"}
			flag^ = true
		}
	}
	return mask, ""
}

validate_listen :: proc(p: ^model.Project, listen: Listen) -> string {
	_, err := listen_mask(p, listen, context.temp_allocator)
	return err
}

@(private)
lane_enabled :: proc(mask: ^Listen_Mask, track, sample: int) -> bool {
	return(
		mask == nil ||
		(!mask.mute[track][sample] && (!mask.any_solo || mask.solo[track][sample])) \
	)
}
