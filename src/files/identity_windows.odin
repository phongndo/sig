#+build windows
package files

import win32 "core:sys/windows"

Reader_Stamp :: struct {
	id:                win32.FILE_ID_INFO,
	size:              int,
	modified, changed: win32.LARGE_INTEGER,
}

reusable_stamp :: proc(st: Reader_Stamp) -> bool {
	return st.id.FileId.Identifier != {} && st.changed != 0
}

reader_stamp :: proc(r: ^Reader) -> (Reader_Stamp, bool) {
	if r == nil || r.size <= 0 {return {}, false}
	st: win32.FILE_STANDARD_INFO
	basic: win32.FILE_BASIC_INFO
	id: win32.FILE_ID_INFO
	if !win32.GetFileInformationByHandleEx(r.fd, .FileStandardInfo, &st, size_of(st)) ||
	   bool(st.Directory) ||
	   i64(st.EndOfFile) != i64(r.size) ||
	   !win32.GetFileInformationByHandleEx(
			   r.fd,
			   .FileBasicInfo,
			   &basic,
			   size_of(basic),
		   ) {return {}, false}
	// Some filesystems do not provide an ID. They remain readable but
	// never hit the cache by a timestamp alone.
	if !win32.GetFileInformationByHandleEx(r.fd, .FileIdInfo, &id, size_of(id)) {id = {}}
	return {id, r.size, basic.LastWriteTime, basic.ChangeTime}, true
}
