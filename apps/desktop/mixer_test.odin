package main

import pref "../../src/preferences"
import "core:testing"

@(test)
mixer_geometry_and_drag_sync :: proc(t: ^testing.T) {
	sizes := [?][2]int{{1060, 680}, {1280, 720}, {1440, 900}, {1708, 1064}}
	counts := [?]int{1, 2, 4, 8, 16, 32}

	for density in pref.Mixer_Density {
		for sz in sizes {
			cw, ch := sz[0], sz[1]
			bottom := ch - FOOT
			for n_tracks in counts {
				vis_cap := max(1, (cw - SIDE - 178) / 104)
				rows := min(clamp(n_tracks, 3, clamp((ch - 516) / 64, 4, 7)), vis_cap)
				lane := clamp((ch - 523) / rows, 38, 72)
				split := LANES + rows * lane

				for first in ([?]int{0, max(0, n_tracks / 2), max(0, n_tracks - 1)}) {
					ml := mixer_layout(cw, split, bottom, n_tracks, first, density)
					testing.expect(t, ml.fader_len >= 120)
					testing.expect(t, ml.master_x + ml.master_w <= cw)
					testing.expect(t, ml.count >= 1 && ml.count <= ml.visible)

					h_inter := bottom - split - 72
					for my in ([?]int{ml.fader_top - 20, ml.fader_top, ml.fader_top + ml.fader_len / 6, ml.fader_top + ml.fader_len / 2, ml.fader_top + ml.fader_len, ml.fader_top + ml.fader_len + 20}) {
						want := clamp(
							120 - (my - split - 158) * 720 / max(1, h_inter - 186),
							-600,
							120,
						)
						testing.expect_value(t, mixer_fader_gain(ml, my), want)
					}
					testing.expect(t, ml.rail_y >= ml.y + ml.h && ml.rail_y + ml.rail_h <= bottom)
					testing.expect_value(t, mixer_fader_y(ml, 120), ml.fader_top)
					testing.expect_value(t, mixer_fader_y(ml, -600), ml.fader_top + ml.fader_len)

					for col in 0 ..< ml.count {
						parts := mixer_strip_parts(ml, col)
						s := parts.strip
						testing.expect(t, s.x >= SIDE)
						testing.expect(t, s.x + s.w <= ml.master_x)
						if col > 0 {
							prev := mixer_strip_parts(ml, col - 1).strip
							testing.expect(t, prev.x + prev.w < s.x)
						}

						// Internal controls stay inside strip bounds and never collide.
						testing.expect(
							t,
							parts.mute.x >= s.x && parts.solo.x > parts.mute.x + parts.mute.w,
						)
						testing.expect(t, parts.listen.x > parts.solo.x + parts.solo.w)
						if parts.pan_read.w > 0 {
							testing.expect(t, parts.pan_read.x > parts.listen.x + parts.listen.w)
							testing.expect(t, parts.pan_read.x + parts.pan_read.w <= s.x + s.w)
						}
						testing.expect(
							t,
							parts.pan_bar.x >= s.x &&
							parts.pan_bar.x + parts.pan_bar.w <= s.x + s.w,
						)
						testing.expect(
							t,
							parts.stereo_bar.x >= s.x &&
							parts.stereo_bar.x + parts.stereo_bar.w <= s.x + s.w &&
							parts.stereo_bar.y >= parts.pan_bar.y + parts.pan_bar.h,
						)
						testing.expect(t, parts.meter_well.x >= s.x)
						if parts.scale_w > 0 {
							testing.expect(
								t,
								parts.scale_x >= parts.meter_well.x + parts.meter_well.w,
							)
							testing.expect(
								t,
								parts.fader_x - parts.cap_w / 2 >= parts.scale_x + parts.scale_w,
							)
						}
						testing.expect(t, parts.fader_x + parts.cap_w / 2 <= s.x + s.w)
						testing.expect(
							t,
							parts.readout.y + parts.readout.h < parts.output.y &&
							parts.output.y + parts.output.h < parts.latency.y &&
							parts.latency.y + parts.latency.h < s.y + s.h,
						)
						testing.expect(
							t,
							parts.clip_l.y >= s.y + 99 &&
							parts.clip_l.y + parts.clip_l.h < parts.meter_well.y,
						)
					}

					if ml.empty_bay.w > 0 {
						last := mixer_strip_parts(ml, ml.count - 1).strip
						testing.expect(t, ml.empty_bay.x >= last.x + last.w)
						testing.expect(t, ml.empty_bay.x + ml.empty_bay.w <= ml.master_x)
					}
				}
			}
		}
	}
}
