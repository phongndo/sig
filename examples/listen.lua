-- Preview with sig-editor Take.sigproj --config examples/listen.lua
local ui, dock = sig.ui, sig.layout

local cue = ui.panel(
  "Listen",
  ui.column({
    ui.heading("Playback"),
    ui.readout("time", { text = "Elapsed" }),
    ui.readout("position"),
    ui.divider(),
    ui.heading("Selection"),
    ui.row({
      ui.button("view.fit_song", "Fit song"),
      ui.button("view.fit_selection", "Fit selection"),
    }),
    ui.row({
      ui.button("transport.clear_loop", "Clear loop"),
      ui.button("file.export_loop", "Export loop"),
    }),
    ui.divider(),
    ui.heading("Track mix"),
    ui.control("track.gain"),
    ui.control("track.pan"),
    ui.meter("master"),
    ui.button("file.reference", "New from recording"),
  }, { gap = 5 })
)

return sig.config({
  theme = { base = "graphite", accent = "#FFA674", playhead = "#FF9956" },
  workspaces = {
    listen = dock.horizontal(
      0.25,
      dock.vertical(0.7, "cue", "inspector"),
      dock.vertical(0.54, dock.tabs({ "arrangement", "mixer" }), "spectrum")
    ),
  },
  panels = { cue = cue },
  workspace = "listen",
})
