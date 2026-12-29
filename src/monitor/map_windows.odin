package monitor

import w "core:sys/windows"

// A mapped view keeps the pages alive. A name needs an open handle
// until the worker has opened it. Only the creator owns this lease.
@(private)
Name_Lease :: struct {
	handle: w.HANDLE,
}

@(private)
map_page :: proc(m: ^Mapping) -> ^Page {
	// The key is checked ASCII and always scoped to this Windows session.
	buf: [32]u16
	for b, i in m.name {buf[i] = u16(b)}
	handle: w.HANDLE
	if m.owner {
		handle = w.CreateFileMappingW(
			w.INVALID_HANDLE_VALUE,
			nil,
			w.PAGE_READWRITE,
			0,
			size_of(Page),
			cstring16(&buf[0]),
		)
		if handle == nil {return nil}
		if w.GetLastError() == w.ERROR_ALREADY_EXISTS {
			w.CloseHandle(handle)
			return nil
		}
	} else {
		handle = w.OpenFileMappingW(w.FILE_MAP_WRITE, false, cstring16(&buf[0]))
		if handle == nil {return nil}
	}
	page := (^Page)(w.MapViewOfFile(handle, w.FILE_MAP_WRITE, 0, 0, size_of(Page)))
	if page != nil && m.owner {
		m.lease.handle = handle
	} else {
		w.CloseHandle(handle)
	}
	return page
}

@(private)
unlink_name :: proc(m: ^Mapping) -> bool {
	if m.lease.handle == nil {return true}
	if !w.CloseHandle(m.lease.handle) {return false}
	m.lease.handle = nil
	return true
}

@(private)
unmap_page :: proc(m: ^Mapping) {
	unlink(m)
	w.UnmapViewOfFile(m.page)
}
