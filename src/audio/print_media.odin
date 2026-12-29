// Only an effect's actual source WAVs belong to its media identity. A
// renamed project, reordered browser or unrelated missing kit is immaterial.
package audio

import "../files"
import "../model"
import "core:crypto/sha2"
import "core:encoding/hex"
import "core:fmt"
import "core:slice"
import "core:sync"

@(private)
Media_Digest :: [sha2.DIGEST_SIZE_256]byte

@(private)
Proof_Cache :: struct {
	mutex:   sync.Mutex,
	entries: [model.MAX_ITEMS]struct {
		stamp:  files.Reader_Stamp,
		digest: Media_Digest,
	},
}

// One immutable project and one assets directory per pass. Even an
// uncached export hashes each input once across all printed tracks.
Media_Check :: struct {
	read:  [model.MAX_ITEMS]bool,
	hash:  [model.MAX_ITEMS]Media_Digest,
	bytes: int,
	cache: ^Proof_Cache,
}

@(private)
media_digest :: proc(
	assets: files.Directory,
	id: string,
	i: int,
	check: ^Media_Check,
) -> (
	Media_Digest,
	string,
) {
	if check.read[i] {return check.hash[i], ""}
	leaf := fmt.aprintf("%s.wav", id)
	defer delete(leaf)
	r, why := files.open_leaf_reader(assets, leaf, MAX_WAVE_BYTES)
	if why != "" {return {}, fmt.aprintf("cannot open assets/%s", leaf)}
	defer files.close_reader(&r)
	before, ok := files.reader_stamp(&r)
	if !ok {return {}, "cannot inspect channel print input"}
	if r.size > MAX_PROJECT_WAVE - check.bytes {return {}, WAVE_BUDGET_ERROR}
	check.bytes += r.size
	cache := check.cache
	if cache != nil && files.reusable_stamp(before) {
		sync.mutex_lock(&cache.mutex)
		proof := cache.entries[i]
		sync.mutex_unlock(&cache.mutex)
		if proof.stamp == before {
			check.hash[i], check.read[i] = proof.digest, true
			return proof.digest, ""
		}
	}
	h: sha2.Context_256
	sha2.init_256(&h)
	block: [64 * 1024]byte
	for at := 0; at < r.size; {
		data := block[:min(len(block), r.size - at)]
		if !files.read_exact(&r, at, data) {return {}, "short read of channel print input"}
		sha2.update(&h, data)
		at += len(data)
	}
	if after, valid := files.reader_stamp(&r); !valid || after != before {
		return {}, "channel print input changed during read"
	}
	sha2.final(&h, check.hash[i][:])
	check.read[i] = true
	if cache != nil && files.reusable_stamp(before) {
		sync.mutex_lock(&cache.mutex)
		cache.entries[i] = {before, check.hash[i]}
		sync.mutex_unlock(&cache.mutex)
	}
	return check.hash[i], ""
}

print_media :: proc(
	assets: files.Directory,
	p: ^model.Project,
	source: ^model.Print_Source,
	check: ^Media_Check,
) -> (
	string,
	string,
) {
	if p == nil || source == nil || check == nil || len(p.samples) > model.MAX_ITEMS {
		return "", "invalid channel print input"
	}
	ids: [model.MAX_ITEMS]string
	n := 0
	for &s, i in p.samples {
		if !source.samples[i] {continue}
		if s.kind != "" || !model.valid_id(s.id) {return "", "invalid channel print sample"}
		ids[n] = s.id
		n += 1
	}
	slice.sort(ids[:n])
	h: sha2.Context_256
	sha2.init_256(&h)
	domain := "Sig print media v1"
	sha2.update(&h, transmute([]byte)domain)
	for id in ids[:n] {
		digest, why := media_digest(assets, id, model.index(p.samples, id), check)
		if why != "" {return "", why}
		size := [1]byte{byte(len(id))}
		sha2.update(&h, size[:])
		sha2.update(&h, transmute([]byte)id)
		sha2.update(&h, digest[:])
	}
	digest: Media_Digest
	sha2.final(&h, digest[:])
	return string(hex.encode(digest[:])), ""
}
