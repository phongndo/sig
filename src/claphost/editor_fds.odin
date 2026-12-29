package claphost

import "../pluginhost/eventloop"

@(private)
FD_Ext :: struct {
	on_fd: proc "c" (plugin: ^Plugin, fd: i32, flags: u32),
}
@(private)
FD_Host :: struct {
	register, modify: proc "c" (host: ^Host, fd: i32, flags: u32) -> bool,
	unregister:       proc "c" (host: ^Host, fd: i32) -> bool,
}

@(private)
fd_host := FD_Host {
	register = proc "c" (host: ^Host, fd: i32, flags: u32) -> bool {
		return eventloop.register(&editor_of(host).files, host, fd, flags)
	},
	modify = proc "c" (host: ^Host, fd: i32, flags: u32) -> bool {
		if flags & ~u32(7) != 0 {return false}
		for &w in editor_of(host).files {
			if w.owner == host && w.fd == fd {
				w.flags = flags
				w.ready &= flags
				return true
			}
		}
		return false
	},
	unregister = proc "c" (host: ^Host, fd: i32) -> bool {
		for &w in editor_of(host).files {
			if w.owner == host && w.fd == fd {w = {}; return true}
		}
		return false
	},
}
