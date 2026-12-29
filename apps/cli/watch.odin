// A bounded CLI read of committed heads. Only scalar values and owned
// bytes cross polls. Each validated manifest lives in one request arena.
package main

import "../../src/api"
import "../../src/files"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:time"

@(private = "file")
Watch_Cursor :: struct {
	revision:     int,
	id:           [64]byte,
	stamp:        files.Reader_Stamp,
	verify_after: time.Duration,
}

watch_command :: proc(root: string, opts: json.Object, machine: bool) -> int {
	cursor := Watch_Cursor {
		revision = -1,
	}
	limit, timeout := 1, 30_000
	for key, value in opts {
		switch key {
		case "after":
			cursor.revision = int(value.(i64))
			if cursor.revision < 0 || cursor.revision > 9_007_199_254_740_991 {
				return usage(machine, "--after must be a nonnegative project revision")
			}
		case "after-id":
			id := value.(string)
			if len(id) !=
			   len(cursor.id) {return usage(machine, "--after-id requires a full event ID")}
			for c in id {
				if !('0' <= c && c <= '9' || 'a' <= c && c <= 'f') {
					return usage(machine, "--after-id requires lowercase hexadecimal")
				}
			}
			copy(cursor.id[:], id)
		case "limit":
			limit = int(value.(i64))
			if limit < 1 || limit > 256 {return usage(machine, "--limit must be 1..256")}
		case "timeout-ms":
			timeout = int(value.(i64))
			if timeout < 0 ||
			   timeout > 600_000 {return usage(machine, "--timeout-ms must be 0..600000")}
		case:
			return usage(machine, fmt.tprintf("unexpected watch option --%s", key))
		}
	}
	if cursor.id != {} &&
	   cursor.revision < 0 {return usage(machine, "--after-id requires --after")}
	start := time.tick_now()
	until := time.Duration(timeout) * time.Millisecond
	for {
		elapsed := time.tick_since(start)
		last := elapsed >= until
		sent, result := watch_poll(root, &cursor, machine, elapsed, last)
		if result != 0 {return result}
		if sent {
			limit -= 1
			if limit == 0 {return 0}
		}
		if last {
			return watch_error(
				machine,
				4,
				"timeout",
				"timed out waiting for a newer revision",
				cursor.revision,
			)
		}
		left := until - time.tick_since(start)
		if left > 0 {time.sleep(min(left, 100 * time.Millisecond))}
	}
}

@(private = "file")
watch_error :: proc(machine: bool, status: int, code, why: string, revision := -1) -> int {
	if machine {
		line, _ := api.failure(code, why, revision)
		fmt.println(string(line))
	} else {
		fmt.eprintf("sig: %s\n", why)
	}
	return status
}

// Take the stamp *before* reading a snapshot. A save racing that read
// can cause one redundant validation, never a missed replacement.
@(private = "file")
watch_stamp :: proc(root: string) -> files.Reader_Stamp {
	dir, why := files.open_dir(root)
	if why != "" {return {}}
	defer files.close(dir)
	file, err := files.open_leaf_reader(dir, "project.json", 16 << 20)
	if err != "" {return {}}
	defer files.close_reader(&file)
	stamp, ok := files.reader_stamp(&file)
	if !ok {return {}}
	return stamp
}

@(private = "file")
watch_digest :: proc(data: []byte) -> string {
	sha: sha2.Context_256
	hash: [sha2.DIGEST_SIZE_256]byte
	sha2.init_256(&sha)
	sha2.update(&sha, data)
	sha2.final(&sha, hash[:])
	return string(hex.encode(hash[:]))
}

@(private = "file")
watch_poll :: proc(
	root: string,
	cursor: ^Watch_Cursor,
	machine: bool,
	elapsed: time.Duration,
	last: bool,
) -> (
	sent: bool,
	status: int,
) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	// Stamps are a hint only. Recheck the bytes every second and on
	// timeout. Only skip decoding a digest we validated ourselves.
	stamp := watch_stamp(root)
	if cursor.verify_after != 0 && stamp == cursor.stamp {
		if !last && elapsed < cursor.verify_after {return false, 0}
		data, why := files.read_child(root, "project.json", 16 << 20)
		if why != "" {return false, watch_error(machine, 1, "project", why)}
		if watch_digest(data) == string(cursor.id[:]) {
			cursor.verify_after = elapsed + time.Second
			return false, 0
		}
	}
	cursor.stamp, cursor.verify_after = stamp, elapsed + time.Second
	keep: api.Validated
	head, why := api.head(root, &keep)
	if why != "" {return false, watch_error(machine, 1, "project", why)}
	id := watch_digest(keep.manifest)
	r := head.revision
	if r < cursor.revision ||
	   r == cursor.revision && cursor.id != {} && string(cursor.id[:]) != id {
		return false, watch_error(
			machine,
			3,
			"conflict",
			"project revision went backwards or was replaced",
			r,
		)
	}
	copy(cursor.id[:], id)
	if r == cursor.revision {return false, 0}

	skipped := 0
	event := "head"
	if cursor.revision >= 0 {event = "change"; skipped = r - cursor.revision - 1}
	cursor.revision = r
	p := head.project
	line: string
	if machine {
		data, err := json.marshal(struct {
			ok:                                                       bool,
			event, event_id:                                          string,
			revision, skipped:                                        int,
			origin, request_id, name:                                 string,
			tempo_milli:                                              int,
			meter:                                                    struct {
				numerator, denominator: int,
			},
			tracks, patterns, clips, samples, undo_depth, redo_depth: int,
		} {
			true,
			event,
			id,
			r,
			skipped,
			head.origin,
			keep.disk.request_id,
			p.name,
			p.tempo_milli,
			{p.meter.numerator, p.meter.denominator},
			len(p.tracks),
			len(p.patterns),
			len(p.clips),
			len(p.samples),
			head.undo_depth,
			head.redo_depth,
		})
		if err !=
		   nil {return false, watch_error(true, 1, "internal", "cannot encode watch event", r)}
		line = fmt.tprintf("%s\n", string(data))
	} else {
		gap := ""
		if skipped > 0 {gap = fmt.tprintf("   ·   skipped %d", skipped)}
		line = fmt.tprintf(
			"r%d   %s   ·   %s   ·   %.3f BPM   ·   %d/%d%s\n",
			r,
			p.name,
			head.origin,
			f64(p.tempo_milli) / 1000,
			p.meter.numerator,
			p.meter.denominator,
			gap,
		)
	}
	if n, err := os.write(os.stdout, transmute([]byte)line);
	   err != nil || n != len(line) {return false, 1}
	return true, 0
}
