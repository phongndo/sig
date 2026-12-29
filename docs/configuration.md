# Configure Sig with Lua

A personal `config.lua` can give you a writing layout, a mixing layout and
a set of controls that travel between them. Sig evaluates Lua 5.4 when it
loads the profile, then closes Lua. The editor draws native controls and
uses its ordinary commands for playback and editing. Projects carry no
profile code.

## Try the channel strip

In a scratch directory, generate the [example](../examples/config.lua)
and preview it on a new demo project.

```sh
sig config example > studio.lua
sig config check studio.lua
sig studio Sketch
sig-editor Sketch.sigproj --config studio.lua --snapshot preview.png
```

For an interactive preview, omit `--snapshot preview.png`. The explicit
`--config` preview uses factory defaults for omitted preferences and
leaves personal settings and layouts alone. **Project edits still save.**
The CLI check uses your normal preference base, so a locally reassigned
shortcut can conflict even when a clean preview works.

The example opens **produce** with the arrangement above the piano roll.
The **Channel** panel shares a tab group with Sounds. Use **Workspaces**
in command search to switch to **balance**. The mixer takes the right side
and the same Channel panel stays above the spectrum on the left. Select a
track, drag Gain up or down and drag Pan left or right. The meters and
readouts follow the editor.

For a single recording try [Listen](reference.md#listen-workspace).
Its playback, loop and export controls dispatch the same commands as
the menus. Arrangement and Mixer share a tab group above the spectrum.

## Install and update

`sig config path --json` reports the path, whether a file is installed
and its revision. Set `SIG_CONFIG_HOME` to an absolute directory you own
to isolate a profile. Give the editor and CLI the same environment.

```sh
sig config path --json
sig config install studio.lua --dry-run
sig config install studio.lua
sig workspace list
sig workspace use balance
sig config show --json
```

A first install expects revision `none`. To replace a file, inspect the
installed version and keep its full lowercase SHA-256 revision **before**
you prepare the update. For example, with `jq` available, capture the
revision and export your current setup to a new file.

```sh
rev=$(sig config path --json | jq -r .revision)
sig config export > portable.lua
```

Edit and review `portable.lua`, then use the same revision for both steps.

```sh
sig config install portable.lua --expect "$rev" --dry-run
sig config install portable.lua --expect "$rev"
```

Both commands check the expected revision and validate the candidate.
Only the second publishes it. A conflict or busy writer returns status 3.
Reconcile the latest file before retrying. The revision covers the exact
Lua bytes. It does not change when someone edits a shortcut in Settings.

Use a regular file for `config.lua`. On macOS and Linux the file and its
directory must belong to you and deny group and other users write access.
Sig never looks for Lua in the current directory or in a project. The
profile commands are local tools. MCP clients cannot install scripts.

## Discover and generate a profile

`sig config schema` lists the supported names and limits even if the
installed Lua is broken. Its JSON output gives generators the version,
helpers, settings and defaults, constraints, theme fields, panel names,
layout presets and actions. Use action IDs for buttons and shortcuts.
The titles are display labels.

```sh
sig config schema --json | jq '.sources, .constraints, .limits'
sig config schema --json | jq -r '.actions[] | select(.group == "File") | .id'
sig config example | sig config check -
```

Use `-` for standard input with `check` or `install`. With no argument,
`sig config check` validates the installed profile. Add `--json` to read
errors in `error.message`, or the accepted values and revision on success.
The JSON forms of `example` and `export` include both `source` and its
revision. For editor diagnostics in the checkout, see
[the Lua tools](toolchain.md#tool-map).

Return one table. `sig.config` supplies version 1. This smaller example
builds two views around one reusable panel.

```lua
local ui, dock = sig.ui, sig.layout
local controls = {}
for i, name in ipairs({ "tempo", "track.gain", "track.pan" }) do
  controls[i] = ui.control(name)
end

return sig.config({
  settings = {
    clip_snap = "step",
    new_velocity = 103,
    on_launch = "sketchpad",
    mixer_density = "compact", -- "normal" | "compact" | "wide"
    guide_mode = "off",        -- "off" (strict pattern isolation) | "pattern" | "arrangement"
    scale_mode = "none",       -- "none" | "major" | "minor" | "dorian" | "phrygian" | "lydian" | "mixolydian" | "pentatonic" | "blues" | "harmonic_minor"
    scale_root = 0,            -- 0..11 (C..B)
  },
  keys = { ["keys.keep_take"] = "F6" },
  theme = { base = "graphite", accent = "#78CFF8" },
  panels = {
    strip = ui.panel("Channel", ui.column({
      ui.readout("track"),
      ui.column(controls),
      ui.meter("track"),
      ui.row({ ui.button("transport.play"), ui.button("transport.stop") }),
    }, { gap = 6 })),
  },
  workspaces = {
    write = dock.horizontal(0.24, "strip", dock.tabs({ "roll", "sequencer" })),
    mixdown = dock.horizontal(0.24, dock.vertical(0.7, "strip", "spectrum"), "mixer"),
  },
  workspace = "write",
})
```

Use Lua integers, booleans and strings for [settings](commands.md#user-settings).
Choose `wheel_glide = "short"` for quicker mouse wheel stops or `"off"` for immediate steps.
A quoted number fails an integer check. For example,
`settings = { recording_count_in_bars = 1 }` gives you one bar of clicks
when you start recording from a stop. Use `2` for two bars or `0` to
turn off the count-in. Recording during playback always starts immediately.
See [shortcuts](shortcuts.md)
for chord names. A theme starts from `studio`, `graphite`, `fjord`, `violet`
or `paper`. Colors use `#RRGGBB`. Each optional palette, `tracks` or
`samples`, takes exactly eight colors.

### Build a panel

| Helper on `sig.ui` | Purpose |
| --- | --- |
| `panel(title, body)` | Wrap one root block. Padding defaults to 10 and accepts 0–32. |
| `row(children)`, `column(children)` | Arrange a nonempty list. Gap defaults to 4 and accepts 0–24. Rows share width by child weight, from 1 to 12. |
| `heading(text)`, `label(text)` | Add single-line text. |
| `space(height)`, `divider()` | Separate sections with space or a rule. |
| `button(command)` | Run an editor command when available. A second string argument replaces its label. |
| `readout(source)` | Show `position`, `time`, `tempo`, `project`, `track`, `pattern`, `sample`, `notes`, `clips`, `revision`, `track.gain` or `track.pan`. |
| `control(source)` | Drag to edit `tempo`, `track.gain` or `track.pan`. |
| `meter(source)` | Show stereo levels for `track` or `master`. |

Pass options as a final table, as in
`ui.button("transport.play", { text = "Go", tone = "accent", weight = 2 })`.
Text tones are `normal`, `muted` and `accent`. Leaf heights accept 16–128,
or 1–128 for space and divider. Titles and labels must be nonblank and
fit in 128 UTF-8 bytes. Each of the eight custom panels can have up to
128 blocks, counting the root, and eight levels of nesting.

### Arrange panels

Give panels and workspaces IDs of 1–64 lowercase ASCII letters, digits,
hyphens or underscores. Start with a letter or digit. Avoid Windows
device names, reserved panel IDs such as `custom1`, built-in preset names
and the workspace name `current`.

Use each panel at most once in a layout. A panel ID can name your panel
or `arrangement`, `sequencer`, `roll`, `mixer`, `sounds`, `inspector`,
`spectrum` or `keyboard`. Combine them with `sig.layout`.

- `tabs(ids, active)` selects the first tab if you omit `active`.
- `horizontal(ratio, left, right)` gives the first fraction to the left.
- `vertical(ratio, top, bottom)` gives the first fraction to the top.

Ratios range from 0.0001 to 0.9999 in steps of 0.0001. Define up to 16
custom workspaces. Choose one for `workspace` or use a built-in preset
such as `Studio`, `Compose`, `Mix` or `Arrange`.

## Which changes persist

1. Without Lua, Sig uses ordinary personal preferences. An installed
   script inherits those settings, key bindings and theme. Supplied
   settings and keys replace individual values. Supplying a theme starts
   from its chosen base, or Studio if the base is omitted.
2. The script's `workspace` chooses its initial layout. A saved current
   layout for that revision takes precedence on later launches. Use
   `sig workspace use produce` to recall the example's original layout.
3. Native edits from the desktop or CLI take precedence for that exact
   script. Sig saves them under the `state_dir` reported by
   `sig config show --json`, leaving the source untouched. Even changing
   a comment selects a different revision. Restoring identical bytes
   brings back that revision's edits.
4. `SIG_SAMPLE_LIBRARY` and `SIG_PLUGIN_DIR` can override the saved folder
   selections at runtime. Inspect their effect with `sig settings show --json`.

`sig config export` writes standalone Lua for the effective settings, keys,
colors, panels, named layouts and active dock. It recompiles the result
against factory defaults to check the round trip. A modified dock may
need an extra layout named `editor` or `editor-1`. Export fails if the
result exceeds 16 custom layouts or the Lua size limit. Keep your
handwritten source for its comments and loops. Review device names and
folder paths before sharing an export.

Version 1 settings files can omit the recording count-in and offset.
Each defaults to zero. To reopen a profile in Sig 0.3.1, run
`sig settings reset recording_count_in_bars recording_offset_frames`
in the current version. This removes both keys from `settings.json`.
Lua exports include both values explicitly. Remove those fields before
loading an exported script in a release that predates the recording controls.

## If a live reload fails

The editor polls the installed file or explicit preview about every
250 ms. Finish the drag, close open dialogs and exit typing keyboard
mode to let it reload. Changes to audio output, engine block size or MIDI
input can also wait for transport and auditions to stop.

A background worker checks the replacement. If it fails, the editor
shows the error and keeps the last working profile. Run
`sig config check` or `sig config check studio.lua`, correct the file and
save again. At startup a broken installed profile falls back to defaults.
An invalid explicit preview exits with an error. For broken Lua you can
still obtain the revision with `sig config path --json` and install a
corrected copy with `--expect`.

## Lua environment and limits

You can use local functions, loops, arithmetic and concatenation.
The available globals are `sig`, `assert`, `error`, `ipairs`, `pairs`,
`select`, `tonumber`, `tostring`, `type`, `math` and `table`. Math excludes
random functions. The table library exposes `insert` and `concat`.
`pairs` visits sorted keys of one kind, numbers or strings.
`tostring` accepts only scalars. File and network I/O, process access,
module loading, the string library, debug hooks and bytecode are unavailable.

Return finite numbers, booleans, UTF-8 strings without NUL and tables.
Each table must have string keys or consecutive integer keys starting at
one. Empty tables count as objects. Cycles and callbacks are rejected.
Reused tables count each time they appear.

| Resource | Budget per load |
| --- | --- |
| Source | 1–262,144 bytes of UTF-8 text without NUL |
| Lua heap | 8 MiB live, 64 MiB cumulative allocation growth |
| Execution including helpers | 1,000,000 Lua instructions and a 500 ms time budget |
| Native table operations | 1,000,000 work units, 32 MiB of string comparisons during key sorting |
| Expanded result | 16,384 values, 32 table levels and 512 KiB of string data including keys |
