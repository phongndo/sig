package monitor

import w "core:sys/windows"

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
	defer w.CloseHandle(handle)
	return (^Page)(w.MapViewOfFile(handle, w.FILE_MAP_WRITE, 0, 0, size_of(Page)))
}

@(private)
unlink_name :: proc(m: ^Mapping) -> bool {
	// Named mappings live until the last view or handle closes.
	return true
}

@(private)
unmap_page :: proc(m: ^Mapping) {
	w.UnmapViewOfFile(m.page)
}
