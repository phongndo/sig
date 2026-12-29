# 004 · Let musicians find settings while a session is open

**Decision, 29 December 2026.** Use a searchable set of native settings
pages. Keep device and editing preferences in the user's profile, so sending
a collaborator a song never changes their workstation.

## Evidence

[FL Studio's audio options](https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/envsettings_audio.htm)
and [Bitwig's dashboard](https://www.bitwig.com/userguide/latest/the_dashboard/)
helped identify the controls that belong near each other. [Apple's monitoring
guide](https://support.apple.com/en-au/105040) explains the tradeoff between
a small I/O buffer and processing headroom. A buffer duration cannot establish
the round-trip latency a performer experiences.

[Musicians looking for preferences in Cubase](https://forums.steinberg.net/t/achieved-search-bar-in-preferences/651189)
describe losing time searching through categories. A [discussion about
automatic scrolling](https://forums.steinberg.net/t/permanently-disable-automatic-scrolling/136872)
shows that someone working on a stationary passage can need a different
view from someone following playback. These accounts inform the design.
We still need observation of people using Sig.

## Tradeoffs

- Use Audio and MIDI for device selection, requested buffer size, audition
  level, rescan and panic. Keep clip snap, new velocity, guides and
  playhead follow in Editing. Keep musical tempo in the project.
- Give shortcuts their own searchable list. Command search can start a
  rebind in context. Existing assignments win when new default chords ship.
- Separate Appearance, Workspace and Locations. Keep file selection local.
  Advanced panel composition uses [Lua](../configuration.md). A profile
  evaluates on load and closes its VM before rendering any frame.
- A single scrolling list would avoid page switching but makes stable
  keyboard targets difficult. A script-only interface would make a basic
  device change too expensive. Avoid controls for unsupported backends,
  sample rates or plug-in scanning policies.

Revisit the page boundaries after measuring time and wrong turns to
connect a controller, disable follow, change a binding and restore a
saved layout. Add device options after verifying them against hardware.
