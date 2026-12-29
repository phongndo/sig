package main

import "../../src/audio"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import s "vendor:sdl3"

MAX_HELD_KEYS :: 64

Key_Player :: struct {
	banks:      [4]Key_Bank,
	voices:     [16]Key_Voice,
	next_token: u64, // producer-only monotonic per-trigger ownership token
	held:       [MAX_HELD_KEYS]Held_Voice, // producer-only keycode -> voice bindings
}
Key_Bank :: struct {
	arena:                virtual.Arena,
	id, root, kind:       string,
	loop_start, loop_end: int,
	keys:                 ^audio.Keyboard,
}
Key_Voice :: struct {
	active:       bool, // atomic: producer arms true, consumer retires false
	release_gen:  u64, // atomic: producer writes generation to request release of this trigger
	generation:   u64, // written by producer while !active; read by consumer while active
	released_gen: u64, // consumer-only: last generation passed to audio.release_voice
	gated:        bool, // producer-only
	bank:         ^Key_Bank, // written and inspected only by the producer
	voice:        audio.Live_Voice,
}
Voice_Handle :: struct {
	slot:  int,
	token: u64,
}
Held_Voice :: struct {
	active: bool,
	code:   s.Keycode,
	handle: Voice_Handle,
	order:  u64,
}

// One producer arms a voice, one consumer retires it after the last read.
// An inactive voice cannot become active during the producer's scan.
trigger_key :: proc(
	player: ^Key_Player,
	root, id: string,
	key: int,
	loop_start := 0,
	loop_end := 0,
	gated := false,
	kind := "",
) -> (
	Voice_Handle,
	string,
) {
	if key < 0 || key > 127 {return {}, "Key out of range"}
	slot_index := -1
	for &v, i in player.voices {
		if !sync.atomic_load(&v.active) {slot_index = i; break}
	}
	if slot_index < 0 {return {}, "All 16 live voices are playing"}
	slot := &player.voices[slot_index]
	bank, unused: ^Key_Bank
	for &b in player.banks {
		if b.keys != nil &&
		   b.id == id &&
		   b.root == root &&
		   b.kind == kind &&
		   b.loop_start == loop_start &&
		   b.loop_end == loop_end {
			bank = &b
			break
		}
		in_use := false
		for &v in player.voices {if v.bank == &b && sync.atomic_load(&v.active) {in_use = true; break}}
		if !in_use && (unused == nil || b.keys == nil) {unused = &b}
	}
	if bank == nil {
		if unused == nil {return {}, "Four different keyboard samples are still playing"}
		bank = unused
		virtual.arena_free_all(&bank.arena)
		bank.keys = nil
		bank.id = ""
		bank.root = ""
		bank.kind = ""
		bank.loop_start = 0
		bank.loop_end = 0
		context.allocator = virtual.arena_allocator(&bank.arena)
		err: string
		bank.keys, err = audio.prepare_keyboard(root, id, RATE, loop_start, loop_end, kind)
		if err != "" {return {}, err}
		bank.id = strings.clone(id)
		bank.kind = strings.clone(kind)
		bank.root = strings.clone(root)
		bank.loop_start = loop_start
		bank.loop_end = loop_end
	}
	player.next_token += 1
	token := player.next_token
	slot.bank = bank
	slot.gated = gated
	slot.generation = token
	if kind == "" {
		slot.voice = audio.trigger(bank.keys, key, 0.25, gated)
	} else {
		// Keep the velocity and timbre of the take re-playable.
		velocity := f32(TYPING_VELOCITY) / 127
		slot.voice = audio.trigger(bank.keys, key, velocity, gated, velocity)
	}
	sync.atomic_store(&slot.release_gen, 0)
	sync.atomic_store(&slot.active, true)
	return {slot = slot_index, token = token}, ""
}

play_key :: proc(
	player: ^Key_Player,
	root, id: string,
	key: int,
	loop_start := 0,
	loop_end := 0,
	kind := "",
) -> string {
	_, err := trigger_key(player, root, id, key, loop_start, loop_end, false, kind)
	return err
}

// Request release only if the voice slot still belongs to this trigger token.
release_voice_handle :: proc(player: ^Key_Player, handle: Voice_Handle) -> bool {
	if handle.token == 0 || handle.slot < 0 || handle.slot >= len(player.voices) {return false}
	slot := &player.voices[handle.slot]
	if slot.generation != handle.token {return false}
	if !sync.atomic_load(&slot.active) {return false}
	sync.atomic_store(&slot.release_gen, handle.token)
	return true
}

hold_key_voice :: proc(player: ^Key_Player, code: s.Keycode, handle: Voice_Handle) {
	if handle.token == 0 {return}
	free_idx := -1
	oldest_idx := 0
	for &entry, i in player.held {
		if entry.active && entry.code == code {
			release_voice_handle(player, entry.handle)
			entry = {
				active = true,
				code   = code,
				handle = handle,
				order  = handle.token,
			}
			return
		}
		if !entry.active && free_idx < 0 {free_idx = i}
		if entry.active &&
		   (!player.held[oldest_idx].active || entry.order < player.held[oldest_idx].order) {
			oldest_idx = i
		}
	}
	target := free_idx
	if target < 0 {
		target = oldest_idx
		release_voice_handle(player, player.held[target].handle)
	}
	player.held[target] = {
		active = true,
		code   = code,
		handle = handle,
		order  = handle.token,
	}
}

release_key_voice :: proc(player: ^Key_Player, code: s.Keycode) -> bool {
	for &entry in player.held {
		if entry.active && entry.code == code {
			handle := entry.handle
			entry = {}
			return release_voice_handle(player, handle)
		}
	}
	return false
}

release_all_key_voices :: proc(player: ^Key_Player) {
	for &entry in player.held {
		if entry.active {
			handle := entry.handle
			entry = {}
			release_voice_handle(player, handle)
		}
	}
}

mix_keys :: proc "contextless" (player: ^Key_Player, out: [][2]f32) -> bool {
	heard := false
	for &v in player.voices {
		if sync.atomic_load(&v.active) {
			heard = true
			gen := v.generation
			if v.released_gen != gen && sync.atomic_load(&v.release_gen) == gen {
				audio.release_voice(&v.voice)
				v.released_gen = gen
			}
			if !audio.play_voice(&v.voice, out) {sync.atomic_store(&v.active, false)}
		}
	}
	return heard
}

forget_keys :: proc(player: ^Key_Player) {
	// Release active gated voices so looped notes cannot pin stale banks.
	release_all_key_voices(player)
	for &v in player.voices {
		if v.gated && sync.atomic_load(&v.active) {
			sync.atomic_store(&v.release_gen, v.generation)
		}
	}
	// Invalidate cache hits without freeing a sounding sample.
	for &b in player.banks {b.keys = nil}
}

close_keys :: proc(player: ^Key_Player) {
	player.held = {}
	for &b in player.banks {virtual.arena_destroy(&b.arena)}
}
