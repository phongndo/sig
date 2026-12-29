package main

import "core:testing"

@(test)
mixer_geometry_and_drag_sync :: proc(t: ^testing.T) {
	sizes := [?][2]int{{1060, 680}, {1280, 720}, {1440, 900}, {1708, 1064}}
	counts := [?]int{1, 2, 4, 8, 16, 32}

	for sz in sizes {
		cw, ch := sz[0], sz[1]
		bottom := ch - FOOT
		for n_tracks in counts {
			// Mirror interface.odin layout() for Mixer view.
			vis_cap := max(1, (cw - SIDE - 184) / 130)
			rows := min(clamp(n_tracks, 3, clamp((ch - 516) / 64, 4, 7)), vis_cap)
			lane := clamp((ch - 523) / rows, 38, 72)
			split := LANES + rows * lane

			for first in ([?]int{0, max(0, n_tracks / 2), max(0, n_tracks - 1)}) {
				ml := mixer_layout(cw, split, bottom, n_tracks, first)
				testing.expect(t, ml.fader_len >= 120)
				testing.expect(t, ml.master_x + ml.master_w <= cw)
				testing.expect(t, ml.count >= 1 && ml.count <= ml.visible)

				// Exact sync with interaction.odin .Fader drag formula.
				h_inter := bottom - split - 60
				for my in ([?]int{ml.fader_top - 20, ml.fader_top, ml.fader_top + ml.fader_len / 6, ml.fader_top + ml.fader_len / 2, ml.fader_top + ml.fader_len, ml.fader_top + ml.fader_len + 20}) {
					want := clamp(
						120 - (my - split - 162) * 720 / max(1, h_inter - 178),
						-600,
						120,
					)
					testing.expect_value(t, mixer_fader_gain(ml, my), want)
				}
				// Round-trip key dB marks (+12, 0, -60).
				testing.expect_value(t, mixer_fader_y(ml, 120), ml.fader_top)
				testing.expect_value(t, mixer_fader_y(ml, -600), ml.fader_top + ml.fader_len)

				// Verify every visible channel strip fits cleanly with zero clipping/overlap
				// and matches interaction.odin .Pan drag coordinates identically.
				x_inter := cw - SIDE - 184
				w_inter := min(290, x_inter / min(max(1, x_inter / 130), max(1, n_tracks)))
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
					testing.expect(t, parts.pan_read.x > parts.listen.x + parts.listen.w)
					testing.expect(t, parts.pan_read.x + parts.pan_read.w <= s.x + s.w)
					testing.expect(
						t,
						parts.pan_bar.x >= s.x && parts.pan_bar.x + parts.pan_bar.w <= s.x + s.w,
					)
					testing.expect(t, parts.meter_well.x >= s.x)
					testing.expect(t, parts.scale_x >= parts.meter_well.x + parts.meter_well.w)
					testing.expect(
						t,
						parts.fader_x - parts.cap_w / 2 >= parts.scale_x + parts.scale_w,
					)
					testing.expect(t, parts.fader_x + parts.cap_w / 2 <= s.x + s.w)
					testing.expect(
						t,
						parts.readout.y + parts.readout.h < parts.output.y &&
						parts.output.y + parts.output.h < s.y + s.h,
					)
					testing.expect(
						t,
						parts.clip_l.y >= s.y + 99 &&
						parts.clip_l.y + parts.clip_l.h < parts.meter_well.y,
					)

					// Exact sync with interaction.odin .Pan drag formula.
					left_inter := SIDE + 25 + w_inter * col
					testing.expect_value(t, parts.pan_bar.x, left_inter)
					testing.expect_value(t, parts.pan_bar.w, max(1, w_inter - 36))
					for mx in ([?]int{left_inter - 10, left_inter, left_inter + parts.pan_bar.w / 2, left_inter + parts.pan_bar.w, left_inter + parts.pan_bar.w + 10}) {
						want_pan := clamp(
							(mx - left_inter) * 200 / max(1, w_inter - 36) - 100,
							-100,
							100,
						)
						testing.expect_value(t, mixer_pan_delta(parts.pan_bar, mx), want_pan)
					}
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
