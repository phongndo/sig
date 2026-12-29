# 001 · Shared headless session and block engine

**Status** Accepted for the first vertical slice.

**Context** A musical edit must work in an offline process, an interactive
editor and an agent session. The audio deadline must remain independent of
JSON processing, file locks, UI progress and object reclamation.

**Decision** Put the edit semantics in a typed Odin union. Register the wire
names once. Derive required fields by inspecting the tagged payload on the
control thread. Validate a private draft and publish one revision. Use
plain JSON snapshots in a directory beside immutable WAVs. Serialize writers
with a POSIX lock and publish with rename. Compile project references into
immutable, sorted one-shot lanes. Use the same scalar mixer for live and
offline blocks. Use SDL3 and miniaudio in the editor only.

**Alternatives considered** A binary bundle would save space but make
recovery and independent inspection harder. An operation journal would
reduce rewrites at the cost of replay, migration and checkpoint logic.
An always-running daemon would add discovery, permissions and shutdown
requirements before the local command contract is stable. Direct CoreAudio
and Metal would reduce backend indirection and increase platform-specific
work. The selected bindings support a real editor and headless tests now.

**Consequences** Atomic edits and inspectable history are straightforward.
Single-note edits still copy project arrays. Snapshot encoding and reloading
grow expensive with history. Polling only transfers committed state and has
visible latency. Each live plan can retain a full decoded sample set.

**Revisit** Use [benchmarks](../performance.md) to evaluate deltas, shared
immutable assets and worker compilation before increasing document limits.
Add IPC when remote control of a running transport becomes necessary.
Measure hardware callback overhead and display latency before specializing
the backends. Add explicit node dependencies, cycle rejection and buffer
lifetimes before introducing user routing or plugin hosts.
