# 002 · Help musicians keep an idea

**Decision, 28 December 2026.** Keep the sound, the song and a reversible
way to try the next phrase in one window. Give the user explicit control
over what becomes a project edit.

## Evidence and choices

This is a qualitative review of published first-person accounts, interviews
and public discussions. It covers beatmaking, improvisation and mix setup.
The observations below informed design hypotheses. Nobody in these sources
has evaluated Sig for us.

### A familiar starting point

[Hammer's studio walkthrough, MusicRadar, April 2026](https://www.musicradar.com/music-tech/it-makes-my-productivity-faster-better-more-creative-5-production-tips-we-learned-from-watching-house-producer-hammer-create-a-track-from-scratch)
shows him paring an older session down to a few useful sounds. In
[MusicRadar's interviews with engineers](https://www.musicradar.com/news/mixing-tips-pros),
Mark Rankin describes sorting and colour coding a session and Rhiannon
Mair describes labeling stems and sometimes starting with a template.
[FL Studio users](https://www.reddit.com/r/FL_Studio/comments/zn04cd/)
also describe the value of templates and synchronized names.

**Sig** offers *New with these sounds* in the project menu. Reuse the local
samples, track names and order, tempo, levels and pan in a fresh project.
Reset mute and solo so the first note can sound. Independent sample copies
cost disk space but allow either project to move. An inline track rename
updates the arrangement and mixer together. The same eight track colours
repeat in display order. [Personal themes](../configuration.md) now set
those colours. Save a [setup template](../templates.md) to reuse buses,
sends, effects and instrument presets across projects.

### Recover a phrase without interrupting play

[Flying Lotus, Ableton, March 2026](https://www.ableton.com/en/blog/flying-lotus-from-the-sketchbook-to-the-stage/)
describes collecting several drum loops from a kit to draw on later.
[Kayla Painter](https://www.musicradar.com/news/13-artists-on-how-they-use-ableton-live)
describes finding ideas by playing with existing material.
[An FL Studio user's account of trimming the score log](https://www.reddit.com/r/FL_Studio/comments/1qn1ivi/)
identifies a specific friction point. A musician wanted the last couple of
bars and had to delete most of a longer capture and line it up again.
[Other musicians disagree on retrospective capture](https://www.reddit.com/r/FL_Studio/comments/j45qly/).
One prefers arming early because realigning the recovered notes takes work.

**Sig** makes retrospective capture opt-in through Keys. Play against
the arrangement or start an unaccompanied phrase. Keep up to one, two
or four bars, ending with the bar of the last hit, on a separate track.
Running takes use the transport's bar positions. Free takes start on the
first hit. The original tempo and timing survive. Quantizing is a separate
gesture. A take is recoverable in memory only until the next reset, project
change or quit. A new take never changes a previously linked pattern.
Use Repeat to propagate a change, Clone to explore independently or Unlink
to change only this instance.

### See just enough of the other parts

[One composer](https://www.reddit.com/r/FL_Studio/comments/17i5ujy/)
wanted to see chord notes alongside another part while writing a melody.
[Another](https://www.reddit.com/r/FL_Studio/comments/1kj69hd/)
asked how to remove visual noise from other channels in a note property panel.

**Sig** draws switchable guides at the other parts' actual onsets in
arrangement time. They have no input targets. The velocity lane belongs
only to the selected sound, with separate handles for coincident notes.
This keeps both preferences available without changing project data.

## When to revisit

The sources are self-selected. Published interviews can reflect vendor
or editorial framing. The musicians posting in public threads are
self-described. These observations cannot establish prevalence, an
advantage over another workstation or whether a first-time user will
discover these controls.

For the next usability session, invite producers with different working
habits to bring their own sounds. With consent, watch them perform the
same tasks in Sig and their familiar workstation, alternating which goes
first. Start with a plain prompt and offer no shortcut coaching.

1. Begin a new beat with yesterday's kit. Reopen yesterday's project.
2. Play several ideas over drums. Keep just the last phrase, change its
   feel, then recover the original timing.
3. Write a counterline against a chord part. Make a variation in bar five
   without changing bar one. Export both versions.

Record time to first audible edit, lost phrases, unwanted changes to other
clips, help requests, undo attempts and the musician's preference after
listening. Ask which moment broke concentration and which felt worth
keeping. Track the reasons separately from the timings. Treat silent
overwrites or lost work as release blockers. Revisit capture boundaries,
the guide default and template contents based on observed failures.
