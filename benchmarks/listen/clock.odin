#+build darwin, linux
package main

import "core:sys/posix"

// Keep CPU time paired with each wall interval. Only the processing
// thread is counted, even for a plug-in with additional worker threads.
thread_ns :: proc() -> i64 {
	stamp: posix.timespec
	if posix.clock_gettime(.THREAD_CPUTIME_ID, &stamp) !=
	   .OK {panic("Thread CPU clock unavailable")}
	return i64(stamp.tv_sec) * 1_000_000_000 + i64(stamp.tv_nsec)
}
