// Minimal macOS Audio Unit v2 (aufx) effect host over Apple's public
// AudioToolbox C API. Control-thread discovery, open, parameter, reset, and
// teardown are strictly separated from contextless render_audio.
package audiounit

import "core:math"
import CF "core:sys/darwin/CoreFoundation"

@(require) foreign import audiotoolbox "system:AudioToolbox.framework"

fourcc :: proc "contextless" (a, b, c, d: u8) -> u32 {
	return (u32(a) << 24) | (u32(b) << 16) | (u32(c) << 8) | u32(d)
}

TYPE_EFFECT :: u32(('a' << 24) | ('u' << 16) | ('f' << 8) | 'x')
MFR_APPLE :: u32(('a' << 24) | ('p' << 16) | ('p' << 8) | 'l')
SUBTYPE_LOWPASS :: u32(('l' << 24) | ('p' << 16) | ('a' << 8) | 's')
SUBTYPE_DELAY :: u32(('d' << 24) | ('e' << 16) | ('l' << 8) | 'y')

MAX_DISCOVER :: 256
MAX_PARAMS :: 256
MAX_BLOCK :: 4096
MIN_RATE :: 8000.0
MAX_RATE :: 192000.0

ERR_BAD_ARG :: i32(-50)
ERR_NOT_FOUND :: i32(-3000)
ERR_ALLOC :: i32(-108)

Descriptor :: struct {
	type:         u32,
	subtype:      u32,
	manufacturer: u32,
}

Entry :: struct {
	desc:     Descriptor,
	name_buf: [128]byte,
	name_len: int,
	flags:    u32,
}

entry_name :: proc(e: ^Entry) -> string {
	if e == nil {return ""}
	return string(e.name_buf[:e.name_len])
}

Param_Info :: struct {
	id:          u32,
	min_value:   f32,
	max_value:   f32,
	default_val: f32,
	flags:       u32,
	logarithmic: bool,
	readable:    bool,
	writable:    bool,
	name_buf:    [96]byte,
	name_len:    int,
}

param_name :: proc(p: ^Param_Info) -> string {
	if p == nil {return ""}
	return string(p.name_buf[:p.name_len])
}

Unit :: struct {
	instance:    AudioComponentInstance,
	desc:        Descriptor,
	sample_rate: f64,
	max_frames:  int,
	sample_time: f64,
	initialized: bool,
	offline:     bool,
	in_l, in_r:  []f32,
	cur_frames:  int,
}

// --- Private AudioToolbox / CoreAudioTypes ABI declarations ---

@(private = "file")
AudioComponent :: distinct rawptr
@(private = "file")
AudioComponentInstance :: distinct rawptr
@(private = "file")
OSStatus :: i32

@(private = "file")
AudioComponentDescription :: struct {
	componentType:         u32,
	componentSubType:      u32,
	componentManufacturer: u32,
	componentFlags:        u32,
	componentFlagsMask:    u32,
}
#assert(size_of(AudioComponentDescription) == 20)

@(private = "file")
AudioStreamBasicDescription :: struct {
	mSampleRate:       f64,
	mFormatID:         u32,
	mFormatFlags:      u32,
	mBytesPerPacket:   u32,
	mFramesPerPacket:  u32,
	mBytesPerFrame:    u32,
	mChannelsPerFrame: u32,
	mBitsPerChannel:   u32,
	mReserved:         u32,
}
#assert(size_of(AudioStreamBasicDescription) == 40)

@(private = "file")
AudioBuffer :: struct {
	mNumberChannels: u32,
	mDataByteSize:   u32,
	mData:           rawptr,
}
#assert(size_of(AudioBuffer) == 16)

@(private = "file")
AudioBufferList :: struct {
	mNumberBuffers: u32,
	mBuffers:       [1]AudioBuffer,
}

@(private = "file")
Stereo_Buffer_List :: struct {
	mNumberBuffers: u32,
	mBuffers:       [2]AudioBuffer,
}
#assert(offset_of(Stereo_Buffer_List, mBuffers) == 8 && size_of(Stereo_Buffer_List) == 40)

@(private = "file")
SMPTETime :: struct {
	mSubframes:       i16,
	mSubframeDivisor: i16,
	mCounter:         u32,
	mType:            u32,
	mFlags:           u32,
	mHours:           i16,
	mMinutes:         i16,
	mSeconds:         i16,
	mFrames:          i16,
}
#assert(size_of(SMPTETime) == 24)

@(private = "file")
AudioTimeStamp :: struct {
	mSampleTime:    f64,
	mHostTime:      u64,
	mRateScalar:    f64,
	mWordClockTime: u64,
	mSMPTETime:     SMPTETime,
	mFlags:         u32,
	mReserved:      u32,
}
#assert(size_of(AudioTimeStamp) == 64)

@(private = "file")
AURenderCallback :: #type proc "c" (
	inRefCon: rawptr,
	ioActionFlags: ^u32,
	inTimeStamp: ^AudioTimeStamp,
	inBusNumber: u32,
	inNumberFrames: u32,
	ioData: ^AudioBufferList,
) -> OSStatus

@(private = "file")
AURenderCallbackStruct :: struct {
	inputProc:       AURenderCallback,
	inputProcRefCon: rawptr,
}
#assert(size_of(AURenderCallbackStruct) == 16)

@(private = "file")
AudioUnitParameterInfo :: struct {
	name:         [52]u8,
	unitName:     CF.StringRef,
	clumpID:      u32,
	cfNameString: CF.StringRef,
	unit:         u32,
	minValue:     f32,
	maxValue:     f32,
	defaultValue: f32,
	flags:        u32,
}
#assert(size_of(AudioUnitParameterInfo) == 104)

@(private = "file")
FOURCC_LPCM :: u32(('l' << 24) | ('p' << 16) | ('c' << 8) | 'm')
@(private = "file")
K_FORMAT_FLOAT_NONINTERLEAVED :: u32((1 << 0) | (1 << 3) | (1 << 5))
@(private = "file")
K_TIMESTAMP_SAMPLE_TIME_VALID :: u32(1 << 0)

@(private = "file")
K_SCOPE_GLOBAL :: u32(0)
@(private = "file")
K_SCOPE_INPUT :: u32(1)
@(private = "file")
K_SCOPE_OUTPUT :: u32(2)

@(private = "file")
K_PROP_PARAMETER_LIST :: u32(3)
@(private = "file")
K_PROP_PARAMETER_INFO :: u32(4)
@(private = "file")
K_PROP_STREAM_FORMAT :: u32(8)
@(private = "file")
K_PROP_LATENCY :: u32(12)
@(private = "file")
K_PROP_MAX_FRAMES_PER_SLICE :: u32(14)
@(private = "file")
K_PROP_TAIL_TIME :: u32(20)
@(private = "file")
K_PROP_SET_RENDER_CALLBACK :: u32(23)
@(private = "file")
K_PROP_OFFLINE_RENDER :: u32(37)

@(private = "file")
K_PARAM_FLAG_CFNAME_RELEASE :: u32(1 << 4)
@(private = "file")
K_PARAM_FLAG_DISPLAY_MASK :: u32((7 << 16) | (1 << 22))
@(private = "file")
K_PARAM_FLAG_DISPLAY_LOG :: u32(1 << 22)
@(private = "file")
K_PARAM_FLAG_HAS_CFNAME :: u32(1 << 27)
@(private = "file")
K_PARAM_FLAG_IS_READABLE :: u32(1 << 30)
@(private = "file")
K_PARAM_FLAG_IS_WRITABLE :: u32(1 << 31)

@(private = "file")
K_CF_STRING_ENCODING_UTF8 :: CF.StringEncoding(0x08000100)

@(private = "file", default_calling_convention = "c")
foreign audiotoolbox {
	AudioComponentFindNext :: proc(inComponent: AudioComponent, inDesc: ^AudioComponentDescription) -> AudioComponent ---
	AudioComponentCount :: proc(inDesc: ^AudioComponentDescription) -> u32 ---
	AudioComponentCopyName :: proc(inComponent: AudioComponent, outName: ^CF.StringRef) -> OSStatus ---
	AudioComponentGetDescription :: proc(inComponent: AudioComponent, outDesc: ^AudioComponentDescription) -> OSStatus ---
	AudioComponentInstanceNew :: proc(inComponent: AudioComponent, outInstance: ^AudioComponentInstance) -> OSStatus ---
	AudioComponentInstanceDispose :: proc(inInstance: AudioComponentInstance) -> OSStatus ---

	AudioUnitInitialize :: proc(inUnit: AudioComponentInstance) -> OSStatus ---
	AudioUnitUninitialize :: proc(inUnit: AudioComponentInstance) -> OSStatus ---
	AudioUnitGetPropertyInfo :: proc(inUnit: AudioComponentInstance, inID: u32, inScope: u32, inElement: u32, outDataSize: ^u32, outWritable: ^u8) -> OSStatus ---
	AudioUnitGetProperty :: proc(inUnit: AudioComponentInstance, inID: u32, inScope: u32, inElement: u32, outData: rawptr, ioDataSize: ^u32) -> OSStatus ---
	AudioUnitSetProperty :: proc(inUnit: AudioComponentInstance, inID: u32, inScope: u32, inElement: u32, inData: rawptr, inDataSize: u32) -> OSStatus ---
	AudioUnitGetParameter :: proc(inUnit: AudioComponentInstance, inID: u32, inScope: u32, inElement: u32, outValue: ^f32) -> OSStatus ---
	AudioUnitSetParameter :: proc(inUnit: AudioComponentInstance, inID: u32, inScope: u32, inElement: u32, inValue: f32, inBufferOffsetInFrames: u32) -> OSStatus ---
	AudioUnitRender :: proc(inUnit: AudioComponentInstance, ioActionFlags: ^u32, inTimeStamp: ^AudioTimeStamp, inOutputBusNumber: u32, inNumberFrames: u32, ioData: ^AudioBufferList) -> OSStatus ---
	AudioUnitReset :: proc(inUnit: AudioComponentInstance, inScope: u32, inElement: u32) -> OSStatus ---
}

@(private = "file")
copy_cf_string :: proc(s: CF.StringRef, dst: []byte) -> int {
	if s == nil || len(dst) == 0 {return 0}
	if !CF.StringGetCString(
		s,
		cstring(raw_data(dst)),
		CF.Index(len(dst)),
		K_CF_STRING_ENCODING_UTF8,
	) {
		return 0
	}
	for b, i in dst {if b == 0 {return i}}
	return len(dst) - 1
}

// Enumerate registered AUv2 effect ('aufx') components matching optional
// manufacturer/subtype FourCC filters without instantiating any component.
enumerate_effects :: proc(
	out: []Entry,
	manufacturer: u32 = 0,
	subtype: u32 = 0,
) -> (
	count: int,
	total: int,
) {
	query := AudioComponentDescription {
		componentType         = TYPE_EFFECT,
		componentSubType      = subtype,
		componentManufacturer = manufacturer,
	}
	total = int(AudioComponentCount(&query))
	limit := min(len(out), MAX_DISCOVER)
	comp: AudioComponent
	for visited := 0; visited < MAX_DISCOVER && count < limit; visited += 1 {
		comp = AudioComponentFindNext(comp, &query)
		if comp == nil {break}
		desc: AudioComponentDescription
		if AudioComponentGetDescription(comp, &desc) != 0 {continue}
		e: Entry
		e.desc = {desc.componentType, desc.componentSubType, desc.componentManufacturer}
		e.flags = desc.componentFlags
		cf_name: CF.StringRef
		if AudioComponentCopyName(comp, &cf_name) == 0 && cf_name != nil {
			e.name_len = copy_cf_string(cf_name, e.name_buf[:])
			CF.Release(CF.TypeRef(cf_name))
		}
		out[count] = e
		count += 1
	}
	return count, total
}

@(private = "file")
input_render_callback :: proc "c" (
	inRefCon: rawptr,
	ioActionFlags: ^u32,
	inTimeStamp: ^AudioTimeStamp,
	inBusNumber: u32,
	inNumberFrames: u32,
	ioData: ^AudioBufferList,
) -> OSStatus {
	_ = ioActionFlags
	_ = inTimeStamp
	if inRefCon == nil || ioData == nil || inBusNumber != 0 {return ERR_BAD_ARG}
	u := (^Unit)(inRefCon)
	if ioData.mNumberBuffers < 2 {return ERR_BAD_ARG}
	frames := int(inNumberFrames)
	if frames < 0 || frames > u.max_frames {return ERR_BAD_ARG}
	avail := min(frames, u.cur_frames)
	bufs := ([^]AudioBuffer)(&ioData.mBuffers[0])
	srcs := [2][^]f32{raw_data(u.in_l), raw_data(u.in_r)}
	byte_size := u32(frames * size_of(f32))
	for ch in 0 ..< 2 {
		bufs[ch].mNumberChannels = 1
		bufs[ch].mDataByteSize = byte_size
		if bufs[ch].mData == nil {
			bufs[ch].mData = srcs[ch]
			for i in avail ..< frames {srcs[ch][i] = 0}
		} else {
			dst := ([^]f32)(bufs[ch].mData)
			src := srcs[ch]
			for i in 0 ..< avail {dst[i] = src[i]}
			for i in avail ..< frames {dst[i] = 0}
		}
	}
	return 0
}

// Open, configure for non-interleaved stereo f32, preallocate staging buffers,
// and initialize an AUv2 effect component on the control thread.
open :: proc(
	desc: Descriptor,
	sample_rate: f64,
	max_frames: int,
	offline := false,
) -> (
	^Unit,
	i32,
) {
	if desc.type != TYPE_EFFECT || desc.subtype == 0 || desc.manufacturer == 0 {
		return nil, ERR_BAD_ARG
	}
	if !(sample_rate >= MIN_RATE && sample_rate <= MAX_RATE) ||
	   max_frames < 1 ||
	   max_frames > MAX_BLOCK {
		return nil, ERR_BAD_ARG
	}

	query := AudioComponentDescription {
		componentType         = desc.type,
		componentSubType      = desc.subtype,
		componentManufacturer = desc.manufacturer,
	}
	comp := AudioComponentFindNext(nil, &query)
	if comp == nil {return nil, ERR_NOT_FOUND}

	u, u_err := new(Unit)
	if u_err != nil {return nil, ERR_ALLOC}
	u.desc = desc
	u.sample_rate = sample_rate
	u.max_frames = max_frames
	u.offline = offline

	in_l, al := make([]f32, max_frames)
	in_r, ar := make([]f32, max_frames)
	if al != nil || ar != nil {
		delete(in_l)
		delete(in_r)
		free(u)
		return nil, ERR_ALLOC
	}
	u.in_l, u.in_r = in_l, in_r

	if st := AudioComponentInstanceNew(comp, &u.instance); st != 0 {
		close(u)
		return nil, st
	}

	asbd := AudioStreamBasicDescription {
		mSampleRate       = sample_rate,
		mFormatID         = FOURCC_LPCM,
		mFormatFlags      = K_FORMAT_FLOAT_NONINTERLEAVED,
		mBytesPerPacket   = size_of(f32),
		mFramesPerPacket  = 1,
		mBytesPerFrame    = size_of(f32),
		mChannelsPerFrame = 2,
		mBitsPerChannel   = 32,
	}
	if st := AudioUnitSetProperty(
		u.instance,
		K_PROP_STREAM_FORMAT,
		K_SCOPE_INPUT,
		0,
		&asbd,
		size_of(asbd),
	); st != 0 {
		close(u)
		return nil, st
	}
	if st := AudioUnitSetProperty(
		u.instance,
		K_PROP_STREAM_FORMAT,
		K_SCOPE_OUTPUT,
		0,
		&asbd,
		size_of(asbd),
	); st != 0 {
		close(u)
		return nil, st
	}

	max_u32 := u32(max_frames)
	if st := AudioUnitSetProperty(
		u.instance,
		K_PROP_MAX_FRAMES_PER_SLICE,
		K_SCOPE_GLOBAL,
		0,
		&max_u32,
		size_of(max_u32),
	); st != 0 {
		close(u)
		return nil, st
	}

	off_u32 := u32(1 if offline else 0)
	_ = AudioUnitSetProperty(
		u.instance,
		K_PROP_OFFLINE_RENDER,
		K_SCOPE_GLOBAL,
		0,
		&off_u32,
		size_of(off_u32),
	)

	cb := AURenderCallbackStruct {
		inputProc       = input_render_callback,
		inputProcRefCon = u,
	}
	if st := AudioUnitSetProperty(
		u.instance,
		K_PROP_SET_RENDER_CALLBACK,
		K_SCOPE_INPUT,
		0,
		&cb,
		size_of(cb),
	); st != 0 {
		close(u)
		return nil, st
	}

	if st := AudioUnitInitialize(u.instance); st != 0 {
		close(u)
		return nil, st
	}
	u.initialized = true
	return u, 0
}

// Deterministically uninitialize, detach callback, dispose, and free on the control thread.
close :: proc(u: ^Unit) {
	if u == nil {return}
	if u.instance != nil {
		if u.initialized {
			_ = AudioUnitUninitialize(u.instance)
			u.initialized = false
		}
		empty := AURenderCallbackStruct{}
		_ = AudioUnitSetProperty(
			u.instance,
			K_PROP_SET_RENDER_CALLBACK,
			K_SCOPE_INPUT,
			0,
			&empty,
			size_of(empty),
		)
		_ = AudioComponentInstanceDispose(u.instance)
		u.instance = nil
	}
	delete(u.in_l)
	delete(u.in_r)
	u.in_l, u.in_r = nil, nil
	free(u)
}

// Audio-thread processing entry point. Contextless, allocation-free, safe for
// both out-of-place and in-place stereo non-interleaved f32 buffers.
render_audio :: proc "contextless" (
	u: ^Unit,
	in_l, in_r, out_l, out_r: [^]f32,
	frames: int,
) -> i32 {
	if u == nil ||
	   !u.initialized ||
	   u.instance == nil ||
	   in_l == nil ||
	   in_r == nil ||
	   out_l == nil ||
	   out_r == nil ||
	   frames < 1 ||
	   frames > u.max_frames {
		return ERR_BAD_ARG
	}
	dst_l := raw_data(u.in_l)
	dst_r := raw_data(u.in_r)
	for i in 0 ..< frames {
		dst_l[i] = in_l[i]
		dst_r[i] = in_r[i]
	}
	u.cur_frames = frames

	byte_size := u32(frames * size_of(f32))
	out_list := Stereo_Buffer_List {
		mNumberBuffers = 2,
		mBuffers       = {
			{mNumberChannels = 1, mDataByteSize = byte_size, mData = out_l},
			{mNumberChannels = 1, mDataByteSize = byte_size, mData = out_r},
		},
	}
	flags: u32
	ts := AudioTimeStamp {
		mSampleTime = u.sample_time,
		mFlags      = K_TIMESTAMP_SAMPLE_TIME_VALID,
	}
	st := AudioUnitRender(u.instance, &flags, &ts, 0, u32(frames), (^AudioBufferList)(&out_list))
	u.cur_frames = 0
	if st != 0 {return st}

	if out_list.mBuffers[0].mData != nil && out_list.mBuffers[0].mData != rawptr(out_l) {
		src := ([^]f32)(out_list.mBuffers[0].mData)
		for i in 0 ..< frames {out_l[i] = src[i]}
	}
	if out_list.mBuffers[1].mData != nil && out_list.mBuffers[1].mData != rawptr(out_r) {
		src := ([^]f32)(out_list.mBuffers[1].mData)
		for i in 0 ..< frames {out_r[i] = src[i]}
	}
	u.sample_time += f64(frames)
	return 0
}

reset :: proc(u: ^Unit) -> i32 {
	if u == nil || !u.initialized || u.instance == nil {return ERR_BAD_ARG}
	for i in 0 ..< len(u.in_l) {
		u.in_l[i] = 0
		u.in_r[i] = 0
	}
	u.cur_frames = 0
	u.sample_time = 0
	return AudioUnitReset(u.instance, K_SCOPE_GLOBAL, 0)
}

set_offline :: proc(u: ^Unit, offline: bool) -> i32 {
	if u == nil || u.instance == nil {return ERR_BAD_ARG}
	val := u32(1 if offline else 0)
	st := AudioUnitSetProperty(
		u.instance,
		K_PROP_OFFLINE_RENDER,
		K_SCOPE_GLOBAL,
		0,
		&val,
		size_of(val),
	)
	if st == 0 {u.offline = offline}
	return st
}

latency_seconds :: proc(u: ^Unit) -> (f64, bool) {
	if u == nil || u.instance == nil {return 0, false}
	val: f64
	sz := u32(size_of(val))
	if AudioUnitGetProperty(u.instance, K_PROP_LATENCY, K_SCOPE_GLOBAL, 0, &val, &sz) != 0 ||
	   math.is_nan(val) ||
	   math.is_inf(val) ||
	   val < 0 {
		return 0, false
	}
	return val, true
}

latency_frames :: proc(u: ^Unit) -> int {
	sec, ok := latency_seconds(u)
	if !ok {return 0}
	return int(math.round(sec * u.sample_rate))
}

tail_seconds :: proc(u: ^Unit) -> (f64, bool) {
	if u == nil || u.instance == nil {return 0, false}
	val: f64
	sz := u32(size_of(val))
	if AudioUnitGetProperty(u.instance, K_PROP_TAIL_TIME, K_SCOPE_GLOBAL, 0, &val, &sz) != 0 ||
	   math.is_nan(val) ||
	   math.is_inf(val) ||
	   val < 0 {
		return 0, false
	}
	return val, true
}

tail_frames :: proc(u: ^Unit) -> int {
	sec, ok := tail_seconds(u)
	if !ok {return 0}
	return int(math.round(sec * u.sample_rate))
}

list_parameters :: proc(u: ^Unit, out: []Param_Info) -> (count: int, status: i32) {
	if u == nil || u.instance == nil {return 0, ERR_BAD_ARG}
	byte_sz: u32
	if st := AudioUnitGetPropertyInfo(
		u.instance,
		K_PROP_PARAMETER_LIST,
		K_SCOPE_GLOBAL,
		0,
		&byte_sz,
		nil,
	); st != 0 {
		return 0, st
	}
	n_ids := int(byte_sz) / size_of(u32)
	if n_ids <= 0 {return 0, 0}
	if n_ids > MAX_PARAMS {n_ids = MAX_PARAMS}
	ids: [MAX_PARAMS]u32
	read_sz := u32(n_ids * size_of(u32))
	if st := AudioUnitGetProperty(
		u.instance,
		K_PROP_PARAMETER_LIST,
		K_SCOPE_GLOBAL,
		0,
		&ids[0],
		&read_sz,
	); st != 0 {
		return 0, st
	}
	got := min(int(read_sz) / size_of(u32), len(out))
	for i in 0 ..< got {
		raw_info: AudioUnitParameterInfo
		info_sz := u32(size_of(raw_info))
		if AudioUnitGetProperty(
			   u.instance,
			   K_PROP_PARAMETER_INFO,
			   K_SCOPE_GLOBAL,
			   ids[i],
			   &raw_info,
			   &info_sz,
		   ) !=
		   0 {
			continue
		}
		p := Param_Info {
			id          = ids[i],
			min_value   = raw_info.minValue,
			max_value   = raw_info.maxValue,
			default_val = raw_info.defaultValue,
			flags       = raw_info.flags,
			logarithmic = (raw_info.flags & K_PARAM_FLAG_DISPLAY_MASK) == K_PARAM_FLAG_DISPLAY_LOG,
			readable    = (raw_info.flags & K_PARAM_FLAG_IS_READABLE) != 0,
			writable    = (raw_info.flags & K_PARAM_FLAG_IS_WRITABLE) != 0,
		}
		if (raw_info.flags & K_PARAM_FLAG_HAS_CFNAME) != 0 && raw_info.cfNameString != nil {
			p.name_len = copy_cf_string(raw_info.cfNameString, p.name_buf[:])
			if (raw_info.flags & K_PARAM_FLAG_CFNAME_RELEASE) != 0 {
				CF.Release(CF.TypeRef(raw_info.cfNameString))
			}
		} else {
			n := 0
			for n < len(raw_info.name) && n < len(p.name_buf) && raw_info.name[n] != 0 {
				p.name_buf[n] = raw_info.name[n]
				n += 1
			}
			p.name_len = n
		}
		out[count] = p
		count += 1
	}
	return count, 0
}

get_param :: proc(u: ^Unit, id: u32) -> (f32, i32) {
	if u == nil || u.instance == nil {return 0, ERR_BAD_ARG}
	val: f32
	st := AudioUnitGetParameter(u.instance, id, K_SCOPE_GLOBAL, 0, &val)
	return val, st
}

set_param :: proc(u: ^Unit, id: u32, value: f32) -> i32 {
	if u == nil || u.instance == nil || math.is_nan(value) || math.is_inf(value) {
		return ERR_BAD_ARG
	}
	return AudioUnitSetParameter(u.instance, id, K_SCOPE_GLOBAL, 0, value, 0)
}

raw_from_normalized :: proc "contextless" (info: ^Param_Info, norm: f32) -> f32 {
	if info == nil {return 0}
	t := clamp(norm, 0, 1)
	lo, hi := info.min_value, info.max_value
	if !(hi > lo) {return lo}
	if info.logarithmic && lo > 0 {
		return f32(f64(lo) * math.pow(f64(hi) / f64(lo), f64(t)))
	}
	return lo + t * (hi - lo)
}

normalized_from_raw :: proc "contextless" (info: ^Param_Info, raw: f32) -> f32 {
	if info == nil {return 0}
	lo, hi := info.min_value, info.max_value
	if !(hi > lo) {return 0}
	v := clamp(raw, lo, hi)
	if info.logarithmic && lo > 0 {
		return clamp(f32(math.ln(f64(v) / f64(lo)) / math.ln(f64(hi) / f64(lo))), 0, 1)
	}
	return clamp((v - lo) / (hi - lo), 0, 1)
}

set_param_normalized :: proc(u: ^Unit, info: ^Param_Info, norm: f32) -> i32 {
	if info == nil || math.is_nan(norm) || math.is_inf(norm) {return ERR_BAD_ARG}
	return set_param(u, info.id, raw_from_normalized(info, norm))
}

get_param_normalized :: proc(u: ^Unit, info: ^Param_Info) -> (f32, i32) {
	if info == nil {return 0, ERR_BAD_ARG}
	raw, st := get_param(u, info.id)
	if st != 0 {return 0, st}
	return normalized_from_raw(info, raw), 0
}
