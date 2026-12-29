-- Preview with sig-editor Sketch.sigproj --config examples/config.lua
-- Run sig config schema --json to inspect available commands and controls.
local ui, dock = sig.ui, sig.layout

local transport = {}
-- Use the native captions so the play button follows the transport.
for i, action in ipairs({ "play", "stop", "loop" }) do
  transport[i] = ui.button("transport." .. action)
end

local deck = ui.panel(
  "Channel",
  ui.column({
    ui.heading("Transport"),
    ui.readout("position"),
    ui.row(transport),
    ui.control("tempo"),
    ui.meter("master"),
    ui.space(6),
    ui.divider(),
    ui.heading("Selected track"),
    ui.readout("track"),
    ui.control("track.gain"),
    ui.control("track.pan"),
    ui.meter("track"),
    ui.space(6),
    ui.divider(),
    ui.readout("pattern"),
    ui.row({ ui.button("view.roll", "Notes"), ui.button("notes.legato", "Legato") }),
  }, { gap = 5 })
)

return sig.config({
  settings = { new_velocity = 103, clip_snap = "step" },
  keys = { ["notes.legato"] = "Mod+Shift+Y" },
  theme = { base = "graphite", accent = "#78CFF8", playhead = "#FF9F66" },
  panels = { deck = deck },
  workspaces = {
    produce = dock.horizontal(
      0.22,
      dock.vertical(0.72, dock.tabs({ "deck", "sounds" }), "spectrum"),
      dock.vertical(0.44, "arrangement", dock.tabs({ "sequencer", "roll", "mixer" }, "roll"))
    ),
    balance = dock.horizontal(0.24, dock.vertical(0.73, "deck", "spectrum"), "mixer"),
  },
  workspace = "produce",
})
