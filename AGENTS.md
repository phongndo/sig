# Working on Sig

Build a fast native DAW for both musicians and programmable clients.
Preserve offline use, portable files, low latency, and predictable behavior.
Prefer small tested Odin changes with explicit ownership. Keep the editor
usable without agents and every musical change accessible without a GUI.

- Start with `jj status` and `jj log -n 8`. Preserve unrelated work.
  Use logical local jj changes. No push or remote creation unless requested.
- Use the checkout's pinned flake. Verify `direnv exec . odin version`
  on first use. For batch fallback use `nix develop -c just check`.
  Run `jj status` to snapshot new source files before evaluating Nix.
- In the shell use `just build`, `just run --help`, `just test` for headless
  checks, `just check` for both apps and boundaries, `just fmt`, `just bench`
  and `just clean`. Run `nix build` and `nix flake check` for packaging.
  Keep valuable projects out of `build/`. See [development](docs/development.md).
- `just studio` opens the playable example. Read
  [the workflow evidence](docs/decisions/002-workflows.md) before changing
  editor defaults.
- `src/model` owns musical values and time. `src/session` owns typed edits
  and history. `src/store` owns manifests and `src/files` owns native I/O.
  `src/api` validates requests
  and coordinates reads, writes and renders. `src/mcp` and `apps/` are
  adapters. Extend the tagged command union and its registration together.
  Keep the allowlist in `tools/boundaries.py` aligned with the architecture.
- Keep personal configuration separate from music. See [Lua](docs/configuration.md)
  for `src/config`, `src/luavm`, `src/workspace` and `src/blocks`.
  Keep Lua on the control thread and third-party plug-ins in workers.
  See [plug-ins](docs/plugins.md) and [recording](docs/inputs.md).
  Verify narrow panes, stable readouts and shortcut conflicts on UI changes.
- Run `just quality` and `just lsp` for the [language tools](docs/toolchain.md).
  For live native previews use `just watch PROJECT.sigproj`. The editor saves
  edits to that project, so use a fixture for test gestures.
- Use immutable snapshots through one request or plan arena. No GUI
  pointers in the document. No editor mutation from a callback. Compile
  in `src/audio` outside playback. Never allocate, free, log, block, wait
  unboundedly or perform I/O in processing. Preserve block-size equivalence.
  Review [audio](docs/audio.md) and [handoff rules](docs/desktop.md) first.
- Add deterministic tests for edits, malformed input and DSP changes.
  Benchmark optimized builds. Report machine, workload, limitations and
  measured values. Never infer device reliability from the null backend.
- Keep [commands](docs/commands.md), [format](docs/project-format.md)
  and [MCP](docs/agent-protocol.md) synchronized. Next priorities are
  native device measurements, overdub timing and edit latency with deep history.
  See the [roadmap](docs/roadmap.md) and [decisions](docs/decisions/001-bootstrap.md).
