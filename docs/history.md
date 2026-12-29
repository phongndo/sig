# Review a project change

Use `sig history` to see which states you can reach. Use `sig diff` to see what
would change if you went there or applied a batch. Both commands read a
single saved snapshot and leave the project, assets and history untouched.
They work while the editor is open.

## Compare with a retained snapshot

```sh
sig --project Beat.sigproj history
sig --project Beat.sigproj diff undo
sig --project Beat.sigproj diff undo 2 --json
sig --project Beat.sigproj diff redo
```

The comparison runs **from the current project to the target**. For example,
after adding a note, `diff undo` reports its removal. A distance of two
compares the current project with the result of two undo steps. Repeated
edits to one note appear as one change. Edits that cancel out disappear.

The API method `history_list` and MCP tool `sig_history_list` return
`revision`, `current`, `undo` and `redo`. The two stacks are nearest first.
Each entry includes `steps`, the stored `origin` and `request_id`, project
name, tempo in milli-BPM, meter and counts of tracks, samples, patterns,
clips, notes, routes, effects, audio clips and automation lanes. The current entry has zero
steps. The two stacks together retain up to 16 snapshots.

Only the current state has a revision number. Undo and redo each advance
the revision and set the origin to the caller. The resulting head has an
empty request ID. A new edit clears the redo stack. Distances describe
what is reachable at the revision you read.

## Compare with a proposal

On a fresh `sig studio Beat` project, save this as `try.json`.

```json
{
  "version": 1,
  "expected_revision": 1,
  "request_id": "lower-kit",
  "commands": [
    {"op": "mixer.set", "track": "kit", "gain_db": -9, "pan": 0}
  ]
}
```

```sh
sig --project Beat.sigproj diff --edits try.json
sig --project Beat.sigproj analyze peaks --edits try.json
sig --project Beat.sigproj apply try.json
```

The first command compares the same private draft used for
[auditioning](commands.md#listen-before-committing). It validates the
entire batch and respects its revision guard. Diff always evaluates the
draft privately, even if the batch sets `dry_run` to false. Only the last
command above commits a change.

## Page through changes

The shared API method `diff` and MCP tool `sig_diff` take exactly one of
`undo` or `redo` (a positive step count) or `edits` (the complete batch
object). The CLI defaults to one step for `diff undo` and `diff redo`.

```json
{"undo": 1, "expected_revision": 42, "offset": 0, "limit": 32}
```

The reply contains the current `revision`, `ppq`, `target`, and the two
snapshot summaries `before` and `after`. A proposal has zero steps, the
calling client's origin and the proposal's request ID. Its revision guard
and any outer `expected_revision` must both match.

- `summary` groups the counts `added`, `removed`, `updated` and `moved` by
  entity kind across the **whole comparison**. Unchanged kinds are omitted.
- `total` counts changed entities. `items` contains the requested page.
  Offset starts at zero. The default limit is 32 and the maximum is 128.
  A comparison with no changes has `total: 0`, `summary: {}` and `items: []`.
- If `has_more` is true, repeat the same comparison with
  `offset + returned` and the first response's `revision` as
  `expected_revision`. A stale guard returns `conflict` with the current
  revision. Restart from the first page. Keep proposal contents identical
  across requests.

Each item has `kind`, `change`, `before_index`, `after_index`, `before` and
`after`. Values contain the complete fields of the entity. An absent value
is `null` and its index is −1. The `project` item holds name, initial tempo and meter.
A `tempo` item identifies a later change by its absolute tick. Moving one
removes the old tick and adds the new one in the same transaction.
Other kinds use their project IDs, with these details.

- A `route` uses `source>destination` as its ID. Its value includes gain
  and whether it is a send. An `effect` includes all stored parameter
  overrides and its bypass state.
- An `automation` item describes the lane and bypass flag. Each
  `automation_point` uses `track/parameter@tick` as its ID. Moving a
  point in time removes its old key and adds its new one. Value and
  shape changes in place appear as updates.
- A `pattern` lists its ID, name and length. Every `note` is a separate
  item keyed by pattern and note ID, even when an entire pattern is
  created or removed. Each `expression` item uses the same convention
  with its own controller event ID. Both use pattern-relative ticks.
- A `clip` uses absolute project ticks. The optional `audio_clip` entry
  with the same ID describes the [source interval and fades](linear.md)
  in frames. A `sample` describes the asset by ID, name and loop points.
  Audio files and rendered samples are outside the comparison.

Rows follow project, track, sample, route, effect, automation lane, point,
pattern, clip, audio clip, note and expression order. Each collection lists removals in source order, then
changes in destination order. Notes and expression are grouped by pattern,
with removed patterns first. Indices are zero-based within each collection.
A move reports a change in relative order among otherwise unchanged rows.
An insertion at the front of a large pattern therefore needs only one row.

To reconstruct the ordered result, set aside every changed source row,
place each non-null destination value at its `after_index`, then fill
remaining positions with untouched rows in their original order.
