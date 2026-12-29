# Keyboard shortcuts

Press **Command-K** on macOS or **Ctrl-K** on Windows and Linux to find
a command. Type its name, choose with ↑ or ↓ and press **Enter** to run
it. To change the shortcut instead, press **Command-Enter** or
**Ctrl-Enter** on the highlighted command. Try this with **Keep last take**
and press **F6** when Sig starts listening.

Press **Command-Shift-M** or **Ctrl-Shift-M** to
[measure the mix](loudness.md#listen-to-a-reading-in-the-editor)
(`analysis.mix`). Bind **Measure loop loudness** (`analysis.loop`)
separately for comparisons of selected passages.

Right-click the [time signature](desktop.md#time-signature) next to BPM
to add a change at the playhead. Type `7/8` and press Enter. In this
editor, **[** and **]** visit existing signatures, **P** targets the
playhead and **Cmd/Ctrl+Backspace** removes a change.

Press **A** to show or hide [automation](automation-editor.md)
(`view.automation`). With a point selected, use the arrow keys to nudge it
by a tick, 0.1 dB or 1% pan. Hold Shift for a larger step. Option or Alt
with Left or Right selects a neighbor.

## Edit in Settings

Open Settings with **Command-comma** or **Ctrl-comma** and choose
**Shortcuts**. Search by title, command ID or current shortcut.
Select a row and press **Enter**, or click the shortcut in the row.
The same recorder works here and in command search.

| While listening | Result |
| --- | --- |
| Press a valid combination | Save it immediately |
| Escape | Cancel |
| Delete or Backspace | Clear the shortcut and keep the command |
| Enter | Restore the factory shortcut |

Release modifiers before clearing or restoring. Moving focus to the
sidebar, another section or another window cancels recording. After
saving, Settings keeps the edited command selected for **Clear** or
**Reset**. It clears the filter if the command no longer matches.

Use Command on macOS or Ctrl elsewhere with a letter or digit. You can
add Shift, Alt (Option) or both. F2 through F12 work alone or with Shift.
Some keyboards require Fn. Your operating system can intercept a shortcut
before Sig receives it.

Sig reserves common window and text shortcuts. Command search and
Settings have fixed bindings. **F1** and **Command/Ctrl-Shift-P** also
open search. If a shortcut is taken, Sig names the other command. Clear
that binding first, then try again.

Some factory commands use single letters. New bindings leave plain letters
available for playing and editing. A shortcut follows the same availability
rules as the menu. For example, select notes in a visible piano roll before
running Legato. Delete and Backspace act on clips in Arrangement or on
selected notes in Piano roll, depending on focus.

## File, navigation and recording defaults

`Mod` means Command on macOS and Ctrl elsewhere. Search for unassigned
commands by name or bind them in Settings.

| Command | Shortcut | ID |
| --- | --- | --- |
| New project | Mod+N | `file.new` |
| New from template | Mod+Shift+N | `file.new_from_template` |
| Save template | Mod+Shift+S | `file.save_template` |
| New from recording | Mod+Shift+O | `file.reference` |
| New with these sounds | Unassigned | `file.sketch` |
| Open project | Mod+O | `file.open` |
| Open recent | Mod+Alt+O | `file.open_recent` |
| Add electric keys | Unassigned | `sounds.add_keys` |
| Add MIDI-only lane | Unassigned | `sounds.add_midi` |
| Import WAV | Mod+I | `file.import_wav` |
| Import audio track | Mod+Alt+I | `file.import_audio` |
| Import MIDI | Mod+Shift+I | `file.import_midi` |
| Export mix | Mod+E | `file.export_mix` |
| Export loop | Unassigned | `file.export_loop` |
| Export MIDI | Mod+Shift+E | `file.export_midi` |
| Reload from disk | R | `file.reload` |
| Record audio | Mod+R | `transport.record` |
| Metronome | Mod+Shift+C | `transport.click` |
| Split audio at playhead | Mod+Shift+X | `clip.split` |
| Fit arrangement | Mod+0 | `view.fit_song` |
| Zoom to loop or clip | Mod+Shift+0 | `view.fit_selection` |

If an existing profile assigned Mod+Shift+N, Mod+Shift+S, Mod+Shift+O,
Mod+0, Mod+Shift+0, Mod+Alt+I, Mod+R, Mod+Shift+C or Mod+Shift+X to
another command, Sig keeps that assignment when loading the file.
The new command stays available without a shortcut. Explicitly
assigning the same combination to two commands still fails.

[Save template](templates.md) creates a reusable starting point. Sig
already saves project edits as you work. **Reload from disk** rereads
the project and its media. [Lua profiles](configuration.md) reload
automatically when the source changes.

## Local tools

These commands edit personal preferences across projects. They work
without opening a project or starting the editor.

```sh
sig keys list
sig keys list file --json
sig keys list legato --json
sig keys set notes.legato Mod+Shift+Y
sig keys set keys.keep_take F6
sig keys clear view.ghost_notes
sig keys reset notes.legato
```

The JSON listing includes the file path and each command's stable ID,
title, group, chord, factory default, fixed status and whether it has
changed. An empty chord means unassigned. `Mod`, `Cmd` and `Ctrl` all
name the platform's primary modifier. Add `--json` to a change to read
back the affected entries.

To define shortcuts in Lua, put a `keys` table in your profile. The
compiler checks the final set together, so two commands can trade keys.
This complete example swaps the shortcuts for repeating and cloning
a clip, and clears the ghost notes shortcut.

```lua
return sig.config({
  keys = {
    ["clip.repeat"] = "Mod+Shift+D",
    ["clip.clone"] = "Mod+D",
    ["view.ghost_notes"] = "",
  },
})
```

Check the file with `sig config check studio.lua` before installing it.
Use `sig config schema --json` to discover action IDs and defaults.
The desktop and CLI save changes in `keys.json` for the current profile
revision. They leave the Lua source intact. A running editor picks up
changes after you close Settings and leave command search.

**`sig keys reset` without an ID restores every factory shortcut** for the
active profile, including shortcuts the Lua script assigned. A single
reset also uses the factory default and can conflict with a binding
you moved. Use `sig config export` to capture a working profile first.

Set `SIG_CONFIG_HOME` to an absolute directory you own for separate
preferences. Listing defaults creates no files. Unknown IDs, newer
versions and conflicting bindings in `keys.json` block individual edits.
Back up an incompatible file before using the full reset. These changes
stay outside project history and the remote command API.
