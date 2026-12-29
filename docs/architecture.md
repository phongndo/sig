# Architecture

Sig's public editing surface is a versioned batch. The desktop owns focus,
selection, layout and devices. The document owns music. CLI and MCP requests
can run without starting any editor subsystem.

```text
apps/desktop       apps/cli  ──► src/mcp
       │                │          │
       └────────────────┴──────────┘
                        ▼
                     src/api ◄── request arena per operation
                  ┌─────┼─────────────┐
                  ▼     ▼             ▼
              store ─► session       audio.compile
                        │              │
                        └──► model ◄───┘
                                       ▼
                                  immutable Plan
                                       │
                                   audio.process
                                  /             \
                       miniaudio callback     offline sink
```

## Dependency rules

- `model` is embeddable and holds no UI, file, JSON or device objects.
  `session` uses only that package and Odin core. All changes go through
  `apply` or `travel`. Typed imports are prepared locally by the API.
- `wire` bounds external JSON. `store` validates a typed manifest and
  expands compressed history. `files` isolates bounded reads, directory
  locks and atomic publication behind POSIX and Windows backends.
  `api` sequences lock, load, revision guard,
  transaction and publication. The CLI uses the bounded file reader for
  input, and sends edits through the same path as MCP and the editor.
- A writer uses the same directory descriptor from acquiring the lock
  through reading and replacing the manifest. Open the asset directory
  relative to that descriptor. Keep the export directory open across
  stream creation, sync, publication and cleanup. The final directory
  and filename cannot be links. Host-selected ancestors remain trusted.
- `audio` consumes validated document values. Its compile stage resolves
  sample files, flattens arrangement references and allocates lanes.
  The model validates the routing graph. The compiler prepares its
  execution order, gain coefficients and native `dsp` state. Live and
  offline blocks share the processor. [Execution contracts](audio.md)
  describe ownership, numeric behavior and tie order.
- `apps/desktop` owns SDL and miniaudio. Project arrays are read-only
  views. Every musical edit issues a guarded batch. An embedded caller can retain
  the successful commit view in its request arena and compile directly from
  that revision. The manifest stamp is sampled under lock. [Desktop](desktop.md)
  describes publication, reclamation and thread ownership.
- `config` uses a bounded Lua VM on the control side to build a typed
  profile. `workspace` places panels. `blocks` describes native controls.
  Each custom panel reads the same editor state and dispatches the same
  actions as built-in controls. Neither playback nor rendering calls Lua.
  See [configuration](configuration.md).
- `recording` decodes local MP3 and FLAC inputs for new songs or new tracks.
  `library` indexes shared samples. `api` publishes portable projects and
  [templates](templates.md) with their own WAV assets.
- `plugins` provides discovery. The CLAP and VST3 adapters behind
  `pluginhost` run in a CLI process, as do the macOS Audio Unit tools.
  The editor can import a rendered sound or monitor an explicitly opened
  CLAP or VST3 instrument through the mixer. Project loading never
  instantiates foreign code. See [plug-in trust and limits](plugins.md).
- `tools/boundaries.py` checks direct imports and flags common callback
  mistakes. It is a source-level check. Review transitive calls manually.

## Lifetimes and concurrency

For embedded use, provide an arena via `context.allocator`. Keep all input
strings and snapshot storage alive as long as a session references them.
Build a plan in a separate arena and keep it through the last reader's
final block. The CLI exits after one request. MCP resets request memory
each frame. The editor allocates a fixed bank of thirteen slots on the heap
on its first load. Their addresses stay stable through request arena resets.
The bank belongs to the editor until device shutdown and worker joins.
It retains the saved mix and an
audition through a crossfade. Two reservations let a pending publication
and a [mixer preparation worker](audio-effects.md#parallel-path-compensation)
hold older plans until both readers retire. The instrument monitor and the project writer
can each pin an input and a result until joined. Ordinary gestures and
take placement never claim that writer reservation simultaneously. A background
[loudness scan](loudness.md) may retain one older revision until the UI
joins the worker, even after cancellation. Proposals pass
through the same session validator as persistent commits.

One writer at a time per project is enforced by a nonblocking directory
lock. Readers can finish an old immutable snapshot while a new one is
published. The desktop polls for a replacement every 250 ms and defers
refresh during gestures. A stale revision fails even if a newer commit
has yet to reach the window. For editor writes the retained snapshot also
pins the exact manifest bytes under the lock. A replacement with an identical
revision, file size or modification time still requires a fresh gesture.

`ipc` carries [transport requests](control.md#control-an-open-desktop-session)
to a running editor. On macOS and Linux a project directory's device and
inode identify a Unix socket. Peers must share a user ID. The Windows
backend uses local named pipes. The UI polls nonblocking slots. The POSIX
limit is 16 clients and 8 KiB per frame. Each connection handles one request
and response. This path does no musical editing, opens no network listener
and runs outside the callback. MCP hosts opt in with `--transport`.

See [the initial decisions](decisions/001-bootstrap.md) and
[the validation roadmap](roadmap.md).
