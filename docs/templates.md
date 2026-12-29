# Project templates

Save a project once and start as many independent sessions from it as you
like. The default template includes the full arrangement, linked patterns,
notes, tempo map, samples and loop points, mixer levels, mute and solo settings,
bus routing, sends, native effects, saved plug-in presets, frozen MIDI
lanes and printed channel effects. Every copy starts at revision 0 with fresh undo and redo history.

Choose **File > Save template…** (Cmd/Ctrl+Shift+S), give the template a
name and choose **Full project** or **Setup only**. Tab or either horizontal
arrow switches between the two. Press Enter to save.

Use **File > New from template…** (Cmd/Ctrl+Shift+N) to start a song.
Type to filter, use Up or Down to select and press Enter to choose a
destination. The editor opens the new copy after creation succeeds.

## Command line

```sh
sig --project "First take.sigproj" template save "Live band"
sig template list
sig template new "Live band" "Second take"
```

The last command creates `Second take.sigproj` in the current directory.
You can give a path with an existing parent directory. The CLI adds
`.sigproj` when omitted and uses the destination name as the project title.
Edit the new project freely. Each copy has its own WAV files and can play
without the template, source project or original sample library.

## Start with just the setup

```sh
sig --project "First take.sigproj" template save "Band setup" --setup-only
sig template new "Band setup" "New song"
```

This version keeps the sounds, mixer, routing, effects, MIDI channel
assignments, tempo map and meter. It leaves out frozen renders and clears gain
and pan automation. A blank two-bar clip replaces the music on each
track that had a clip or has no incoming routes. Empty returns and buses
stay empty. An entirely trackless setup gets one playable track.

## Scripting

Pass `--expected-revision N` when saving from a specific project revision.
A stale revision or busy writer exits with code 3. Existing templates
and projects are never overwritten. To revise a template, create a
project from it, make your changes and save under another name.

```sh
sig --project "First take.sigproj" template save "Live band v2" --expected-revision 42 --json
sig template list --json
sig template new "Live band v2" "Third take.sigproj" --json
```

The save response includes the source revision, template path, name and
`setup_only`. List returns a sorted `templates` array with each name, path,
`tempo_milli` and counts of tracks, samples, effects, routes, patterns,
clips, notes, plug-in presets, frozen lanes and channel effects. The
`freezes` and `prints` counts include bypassed and stale entries. Notes count pattern events once, regardless of how many
clips use them. Check each entry's `error` for manifest problems. Sig checks
the actual audio when it makes a copy. The new response includes the
destination path and the new revision.

## Storage and limits

Each template lives in `templates/NAME.sigtemplate` under the personal
configuration directory. Set `SIG_CONFIG_HOME` to choose that directory.
Use a name of up to 128 UTF-8 bytes. Spaces inside names are fine. Avoid
leading or trailing spaces or dots and filename punctuation such as
slashes. Listing scans up to 1,024 directory entries.

Sig copies the current project, referenced WAVs and [saved plug-in
sounds](plugins.md#project-presets). Both template modes keep [built-in
keys and MIDI lanes](commands.md#compose-without-a-sample-file) by ID
without looking for matching WAV files. Saved plug-in sounds keep their
track associations. Sig checks each state file and copies identical
content once. Opaque state may include personal data. Review it before
sharing. Starting from the template never arms a live instrument.
Exports in `renders/`, orphan files, external plug-ins, scripts and personal preferences
stay outside the copy. A template never loads executable plug-ins. The
project audio budget is 768 MiB in total, with 256 MiB per asset.
Each WAV counts as the larger of
its file size or decoded stereo buffer. WAVs larger than 16 MiB can be up
to ten minutes long.

Full templates also copy [frozen MIDI lanes](project-format.md#frozen-midi-lanes)
and [channel effects](project-format.md#channel-effects)
from the current revision, including bypassed and stale prints. Each unique
print counts once toward the same audio budget. Sig verifies the format,
length and SHA-256 of the copied audio. A setup-only template works even
if a freeze file is missing.

Sig rejects linked templates, linked media and missing or malformed audio.
It writes the manifest last, after checking the files in the new bundle.
If a copy fails, Sig removes the files it created.
