// Real-time safe, zero-allocation Custom DSP Sandbox processor.
// Supports built-in creative modes (:soft_clip, :tape, :wavefold, :bitcrush,
// :ring_mod, :mid_side) AND user/agent-authored mathematical DSP formulas
// ("expr:<formula>") compiled once outside playback into a bounded stack VM.
//
// Invariants:
// - Processing is contextless, performs zero allocations, zero I/O, zero locks.
// - Output is strictly finite (NaN/Inf guarded) and subnormal-flushed.
// - Block-size invariant across any chunk split (1, 16, 64, 128, 256, 512, ...).
package dsp

import "core:math"
import "core:strconv"
import "core:strings"

CUSTOM_DSP_MAX_OPS :: 64
CUSTOM_DSP_MAX_STACK :: 16
CUSTOM_DSP_MAX_EXPR_BYTES :: 128

Custom_DSP_Mode :: enum u8 {
	Soft_Clip,
	Tape,
	Wavefold,
	Bitcrush,
	Ring_Mod,
	Mid_Side,
	Formula,
}

Custom_DSP_Op_Kind :: enum u8 {
	Push_Const,
	Push_X,
	Push_L,
	Push_R,
	Push_Drive,
	Push_Bias,
	Push_Fold,
	Push_Mix,
	Neg,
	Add,
	Sub,
	Mul,
	Div,
	Sin,
	Cos,
	Tanh,
	Abs,
	Min,
	Max,
	Clamp,
}

Custom_DSP_Op :: struct {
	kind: Custom_DSP_Op_Kind,
	val:  f32,
}

Custom_DSP_Program :: struct {
	mode:     Custom_DSP_Mode,
	ops:      [CUSTOM_DSP_MAX_OPS]Custom_DSP_Op,
	op_count: int,
}

Custom_DSP_Params :: struct {
	drive:     f64, // 0.1..20.0 (default 2.0)
	bias:      f64, // -1.0..1.0 (default 0.0)
	fold:      f64, // 0.0..10.0 (default 1.0)
	crush:     f64, // 1.0..64.0 sample-hold divisor (default 1.0)
	bits:      f64, // 2.0..24.0 bit depth (default 24.0)
	width:     f64, // 0.0..2.0 stereo width (default 1.0)
	tone_hz:   f64, // 200.0..20000.0 low-pass / carrier freq (default 18000.0)
	mix:       f64, // 0.0..1.0 dry/wet (default 1.0)
	output_db: f64, // -24.0..+24.0 (default 0.0)
}

Custom_DSP :: struct {
	program:        Custom_DSP_Program,
	rate:           f64,
	drive:          f32,
	bias:           f32,
	fold:           f32,
	crush:          int,
	levels:         f32,
	width:          f32,
	lp_coeff:       f32,
	osc_inc:        f64,
	mix:            f32,
	out_gain:       f32,
	// Streaming state (reset on seek)
	lp_l, lp_r:     f32,
	hold_l, hold_r: f32,
	hold_count:     int,
	osc_phase:      f64,
}

@(private = "file")
Expr_Parser :: struct {
	src:  string,
	pos:  int,
	prog: ^Custom_DSP_Program,
	err:  string,
}

@(private = "file")
ep_skip_ws :: proc(p: ^Expr_Parser) {
	for p.pos < len(p.src) {
		c := p.src[p.pos]
		if c == ' ' || c == '\t' {p.pos += 1} else {break}
	}
}

@(private = "file")
ep_emit :: proc(p: ^Expr_Parser, kind: Custom_DSP_Op_Kind, val: f32 = 0) {
	if p.err != "" {return}
	if p.prog.op_count >= CUSTOM_DSP_MAX_OPS {
		p.err = "custom DSP formula exceeds 64 operations"
		return
	}
	p.prog.ops[p.prog.op_count] = {kind, val}
	p.prog.op_count += 1
}

@(private = "file")
ep_parse_expr :: proc(p: ^Expr_Parser, depth: int) {
	if depth > 16 {p.err = "custom DSP formula nesting too deep"; return}
	ep_parse_term(p, depth + 1)
	for p.err == "" {
		ep_skip_ws(p)
		if p.pos >= len(p.src) {break}
		c := p.src[p.pos]
		if c != '+' && c != '-' {break}
		p.pos += 1
		ep_parse_term(p, depth + 1)
		ep_emit(p, .Add if c == '+' else .Sub)
	}
}

@(private = "file")
ep_parse_term :: proc(p: ^Expr_Parser, depth: int) {
	if depth > 16 {p.err = "custom DSP formula nesting too deep"; return}
	ep_parse_unary(p, depth + 1)
	for p.err == "" {
		ep_skip_ws(p)
		if p.pos >= len(p.src) {break}
		c := p.src[p.pos]
		if c != '*' && c != '/' {break}
		p.pos += 1
		ep_parse_unary(p, depth + 1)
		ep_emit(p, .Mul if c == '*' else .Div)
	}
}

@(private = "file")
ep_parse_unary :: proc(p: ^Expr_Parser, depth: int) {
	ep_skip_ws(p)
	if p.pos < len(p.src) && p.src[p.pos] == '-' {
		p.pos += 1
		ep_parse_unary(p, depth + 1)
		ep_emit(p, .Neg)
		return
	}
	if p.pos < len(p.src) && p.src[p.pos] == '+' {
		p.pos += 1
		ep_parse_unary(p, depth + 1)
		return
	}
	ep_parse_primary(p, depth + 1)
}

@(private = "file")
ep_parse_primary :: proc(p: ^Expr_Parser, depth: int) {
	if depth > 16 {p.err = "custom DSP formula nesting too deep"; return}
	ep_skip_ws(p)
	if p.pos >= len(p.src) {p.err = "unexpected end of custom DSP formula"; return}
	c := p.src[p.pos]
	if c == '(' {
		p.pos += 1
		ep_parse_expr(p, depth + 1)
		ep_skip_ws(p)
		if p.pos >= len(p.src) || p.src[p.pos] != ')' {
			p.err = "missing closing ')' in custom DSP formula"
			return
		}
		p.pos += 1
		return
	}
	if (c >= '0' && c <= '9') || c == '.' {
		start := p.pos
		dots := 0
		for p.pos < len(p.src) {
			ch := p.src[p.pos]
			if ch >= '0' &&
			   ch <=
				   '9' {p.pos += 1} else if ch == '.' && dots == 0 {dots += 1; p.pos += 1} else {break}
		}
		val, ok := strconv.parse_f64(p.src[start:p.pos])
		if !ok || math.is_nan(val) || math.is_inf(val, 0) {
			p.err = "invalid number in custom DSP formula"
			return
		}
		ep_emit(p, .Push_Const, f32(val))
		return
	}
	if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' {
		start := p.pos
		for p.pos < len(p.src) {
			ch := p.src[p.pos]
			if (ch >= 'a' && ch <= 'z') ||
			   (ch >= 'A' && ch <= 'Z') ||
			   (ch >= '0' && ch <= '9') ||
			   ch == '_' {
				p.pos += 1
			} else {break}
		}
		ident := p.src[start:p.pos]
		ep_skip_ws(p)
		if p.pos < len(p.src) && p.src[p.pos] == '(' {
			// Function call
			p.pos += 1
			argc := 0
			switch ident {
			case "sin", "cos", "tanh", "abs":
				argc = 1
			case "min", "max":
				argc = 2
			case "clamp":
				argc = 3
			case:
				p.err = "unknown function in custom DSP formula"
				return
			}
			for arg in 0 ..< argc {
				if arg > 0 {
					ep_skip_ws(p)
					if p.pos >= len(p.src) || p.src[p.pos] != ',' {
						p.err = "expected ',' in custom DSP function call"
						return
					}
					p.pos += 1
				}
				ep_parse_expr(p, depth + 1)
				if p.err != "" {return}
			}
			ep_skip_ws(p)
			if p.pos >= len(p.src) || p.src[p.pos] != ')' {
				p.err = "missing ')' after custom DSP function arguments"
				return
			}
			p.pos += 1
			switch ident {
			case "sin":
				ep_emit(p, .Sin)
			case "cos":
				ep_emit(p, .Cos)
			case "tanh":
				ep_emit(p, .Tanh)
			case "abs":
				ep_emit(p, .Abs)
			case "min":
				ep_emit(p, .Min)
			case "max":
				ep_emit(p, .Max)
			case "clamp":
				ep_emit(p, .Clamp)
			}
			return
		}
		switch ident {
		case "x":
			ep_emit(p, .Push_X)
		case "l":
			ep_emit(p, .Push_L)
		case "r":
			ep_emit(p, .Push_R)
		case "drive":
			ep_emit(p, .Push_Drive)
		case "bias":
			ep_emit(p, .Push_Bias)
		case "fold":
			ep_emit(p, .Push_Fold)
		case "mix":
			ep_emit(p, .Push_Mix)
		case "pi":
			ep_emit(p, .Push_Const, f32(math.PI))
		case:
			p.err = "unknown variable in custom DSP formula"
		}
		return
	}
	p.err = "unexpected character in custom DSP formula"
}

// Compile a Custom DSP asset specification (built-in mode or "expr:<formula>")
// outside the audio thread. Returns empty error string on success.
custom_dsp_compile :: proc(asset: string) -> (Custom_DSP_Program, string) {
	prog: Custom_DSP_Program
	switch asset {
	case "", ":soft_clip":
		prog.mode = .Soft_Clip
		return prog, ""
	case ":tape":
		prog.mode = .Tape
		return prog, ""
	case ":wavefold":
		prog.mode = .Wavefold
		return prog, ""
	case ":bitcrush":
		prog.mode = .Bitcrush
		return prog, ""
	case ":ring_mod":
		prog.mode = .Ring_Mod
		return prog, ""
	case ":mid_side":
		prog.mode = .Mid_Side
		return prog, ""
	}
	if !strings.has_prefix(asset, "expr:") {
		return {},
			"unknown custom_dsp mode (use :soft_clip, :tape, :wavefold, :bitcrush, :ring_mod, :mid_side, or expr:<formula>)"
	}
	body := strings.trim_space(asset[5:])
	if len(body) == 0 || len(body) > CUSTOM_DSP_MAX_EXPR_BYTES {
		return {}, "custom DSP formula must be 1..128 bytes"
	}
	prog.mode = .Formula
	parser := Expr_Parser {
		src  = body,
		prog = &prog,
	}
	ep_parse_expr(&parser, 0)
	ep_skip_ws(&parser)
	if parser.err != "" {return {}, parser.err}
	if parser.pos != len(parser.src) {return {}, "trailing tokens in custom DSP formula"}
	if prog.op_count == 0 {return {}, "empty custom DSP formula"}
	// Verify stack depth statically so RT execution can never overflow/underflow.
	depth := 0
	for i in 0 ..< prog.op_count {
		switch prog.ops[i].kind {
		case .Push_Const,
		     .Push_X,
		     .Push_L,
		     .Push_R,
		     .Push_Drive,
		     .Push_Bias,
		     .Push_Fold,
		     .Push_Mix:
			depth += 1
		case .Neg, .Sin, .Cos, .Tanh, .Abs:
			if depth < 1 {return {}, "stack underflow in custom DSP formula"}
		case .Add, .Sub, .Mul, .Div, .Min, .Max:
			if depth < 2 {return {}, "stack underflow in custom DSP formula"}
			depth -= 1
		case .Clamp:
			if depth < 3 {return {}, "stack underflow in custom DSP formula"}
			depth -= 2
		}
		if depth > CUSTOM_DSP_MAX_STACK {return {}, "custom DSP formula exceeds stack depth"}
	}
	if depth != 1 {return {}, "custom DSP formula must evaluate to one scalar"}
	return prog, ""
}

custom_dsp_prepare :: proc(
	d: ^Custom_DSP,
	rate: f64,
	asset: string,
	p: Custom_DSP_Params,
) -> string {
	prog, err := custom_dsp_compile(asset)
	if err != "" {return err}
	d^ = {}
	d.program = prog
	d.rate = clamp(rate, 8000.0, 192000.0)
	d.drive = f32(clamp(p.drive, 0.1, 20.0))
	d.bias = f32(clamp(p.bias, -1.0, 1.0))
	d.fold = f32(clamp(p.fold, 0.0, 10.0))
	d.crush = max(1, int(math.round(clamp(p.crush, 1.0, 64.0))))
	bits := clamp(p.bits, 2.0, 24.0)
	d.levels = f32(math.pow(2.0, bits - 1.0))
	d.width = f32(clamp(p.width, 0.0, 2.0))
	tone := clamp(p.tone_hz, 200.0, min(20000.0, d.rate * 0.45))
	d.lp_coeff = f32(1.0 - math.exp(-2.0 * math.PI * tone / d.rate))
	d.osc_inc = 2.0 * math.PI * clamp(p.tone_hz, 20.0, min(20000.0, d.rate * 0.45)) / d.rate
	d.mix = f32(clamp(p.mix, 0.0, 1.0))
	d.out_gain = f32(math.pow(10.0, clamp(p.output_db, -24.0, 24.0) / 20.0))
	return ""
}

custom_dsp_reset :: proc "contextless" (d: ^Custom_DSP) {
	if d == nil {return}
	d.lp_l, d.lp_r = 0, 0
	d.hold_l, d.hold_r = 0, 0
	d.hold_count = 0
	d.osc_phase = 0
}

@(private = "file")
dsp_flush :: proc "contextless" (x: f32) -> f32 {
	if math.is_nan(x) || math.is_inf(x, 0) {return 0}
	if abs(x) < 1e-25 {return 0}
	return clamp(x, -8.0, 8.0)
}

@(private = "file")
eval_formula :: proc "contextless" (d: ^Custom_DSP, x, l, r: f32) -> f32 {
	stack: [CUSTOM_DSP_MAX_STACK]f32
	sp := 0
	for i in 0 ..< d.program.op_count {
		op := d.program.ops[i]
		switch op.kind {
		case .Push_Const:
			stack[sp] = op.val
			sp += 1
		case .Push_X:
			stack[sp] = x
			sp += 1
		case .Push_L:
			stack[sp] = l
			sp += 1
		case .Push_R:
			stack[sp] = r
			sp += 1
		case .Push_Drive:
			stack[sp] = d.drive
			sp += 1
		case .Push_Bias:
			stack[sp] = d.bias
			sp += 1
		case .Push_Fold:
			stack[sp] = d.fold
			sp += 1
		case .Push_Mix:
			stack[sp] = d.mix
			sp += 1
		case .Neg:
			stack[sp - 1] = -stack[sp - 1]
		case .Add:
			stack[sp - 2] = stack[sp - 2] + stack[sp - 1]
			sp -= 1
		case .Sub:
			stack[sp - 2] = stack[sp - 2] - stack[sp - 1]
			sp -= 1
		case .Mul:
			stack[sp - 2] = stack[sp - 2] * stack[sp - 1]
			sp -= 1
		case .Div:
			denom := stack[sp - 1]
			stack[sp - 2] = stack[sp - 2] / denom if abs(denom) > 1e-12 else 0
			sp -= 1
		case .Sin:
			stack[sp - 1] = math.sin(stack[sp - 1])
		case .Cos:
			stack[sp - 1] = math.cos(stack[sp - 1])
		case .Tanh:
			stack[sp - 1] = math.tanh(stack[sp - 1])
		case .Abs:
			stack[sp - 1] = abs(stack[sp - 1])
		case .Min:
			stack[sp - 2] = min(stack[sp - 2], stack[sp - 1])
			sp -= 1
		case .Max:
			stack[sp - 2] = max(stack[sp - 2], stack[sp - 1])
			sp -= 1
		case .Clamp:
			stack[sp - 3] = clamp(stack[sp - 3], stack[sp - 2], stack[sp - 1])
			sp -= 2
		}
	}
	return dsp_flush(stack[0])
}

// Process stereo interleaved buffer in-place. Zero allocations, contextless.
custom_dsp_process :: proc "contextless" (d: ^Custom_DSP, buf: [][2]f32) {
	if d == nil {return}
	dry_mix := 1.0 - d.mix
	for &frame in buf {
		dl, dr := frame[0], frame[1]
		wl, wr := dl, dr

		switch d.program.mode {
		case .Soft_Clip:
			norm := math.tanh(d.drive)
			inv := f32(1.0) / max(norm, f32(0.05))
			wl =
				(math.tanh((dl + d.bias * 0.25) * d.drive) - math.tanh(d.bias * 0.25 * d.drive)) *
				inv
			wr =
				(math.tanh((dr + d.bias * 0.25) * d.drive) - math.tanh(d.bias * 0.25 * d.drive)) *
				inv
		case .Tape:
			b := d.bias * 0.35
			al := dl * d.drive + b
			ar := dr * d.drive + b
			wl = (al / (1.0 + abs(al) + 0.2 * al * al) - b / (1.0 + abs(b)))
			wr = (ar / (1.0 + abs(ar) + 0.2 * ar * ar) - b / (1.0 + abs(b)))
		case .Wavefold:
			gain := d.drive * (1.0 + d.fold)
			wl = math.sin((dl + d.bias * 0.2) * gain)
			wr = math.sin((dr + d.bias * 0.2) * gain)
		case .Bitcrush:
			if d.hold_count <= 0 {
				d.hold_l = math.round(dl * d.levels) / d.levels
				d.hold_r = math.round(dr * d.levels) / d.levels
				d.hold_count = d.crush
			}
			d.hold_count -= 1
			wl, wr = d.hold_l, d.hold_r
		case .Ring_Mod:
			car := f32(math.sin(d.osc_phase))
			d.osc_phase += d.osc_inc
			if d.osc_phase >= 2.0 * math.PI {d.osc_phase -= 2.0 * math.PI}
			wl = math.tanh(dl * car * d.drive)
			wr = math.tanh(dr * car * d.drive)
		case .Mid_Side:
			mid := 0.5 * (dl + dr)
			side := 0.5 * (dl - dr) * d.width
			wl = mid + side
			wr = mid - side
		case .Formula:
			wl = eval_formula(d, dl, dl, dr)
			wr = eval_formula(d, dr, dl, dr)
		}

		// One-pole tone low-pass filter on wet path
		d.lp_l = dsp_flush(d.lp_l + d.lp_coeff * (wl - d.lp_l))
		d.lp_r = dsp_flush(d.lp_r + d.lp_coeff * (wr - d.lp_r))
		wl, wr = d.lp_l, d.lp_r

		// Mid/Side width control (applies to non-mid-side modes when width != 1.0)
		if d.program.mode != .Mid_Side && d.width != 1.0 {
			mid := 0.5 * (wl + wr)
			side := 0.5 * (wl - wr) * d.width
			wl = mid + side
			wr = mid - side
		}

		frame[0] = dsp_flush((dl * dry_mix + wl * d.mix) * d.out_gain)
		frame[1] = dsp_flush((dr * dry_mix + wr * d.mix) * d.out_gain)
	}
}
