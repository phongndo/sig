// Runtime-independent description of a panel. A compiled tree is immutable
// for one configuration generation. No VM, renderer or audio state lives here.
package blocks

import pref "../preferences"

Kind :: enum u8 {
	Row,
	Column,
	Heading,
	Label,
	Divider,
	Space,
	Button,
	Readout,
	Meter,
	Control,
}

Source :: enum u8 {
	Position,
	Time,
	Tempo,
	Project,
	Track,
	Pattern,
	Sample,
	Notes,
	Clips,
	Revision,
	TrackGain,
	TrackPan,
	Master,
}

Tone :: enum u8 {
	Normal,
	Muted,
	Accent,
}

Block :: struct {
	kind:     Kind,
	text:     string,
	command:  pref.Key_Command,
	source:   Source,
	tone:     Tone,
	gap:      int,
	weight:   int,
	height:   int,
	children: []Block,
}

Panel :: struct {
	id, title: string,
	padding:   int,
	root:      Block,
}

MAX_NODES :: 128
MAX_DEPTH :: 8
