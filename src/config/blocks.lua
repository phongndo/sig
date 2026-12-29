-- Constructors only. The host validates the returned tree, then closes Lua.
-- Options are copied, so one table can be reused for a whole bank of controls.
local function options(fields, opts)
  if opts == nil then
    return fields
  end
  if type(opts) == "string" then
    opts = { text = opts }
  end
  assert(type(opts) == "table", "expected an options table")
  for k, v in pairs(opts) do
    assert(fields[k] == nil, "duplicate block field " .. k)
    fields[k] = v
  end
  return fields
end

local ui, layout = {}, {}

function ui.panel(title, body, opts)
  return options({ title = title, body = body }, opts)
end

function ui.row(children, opts)
  return options({ kind = "row", children = children }, opts)
end
function ui.column(children, opts)
  return options({ kind = "column", children = children }, opts)
end
function ui.heading(text, opts)
  return options({ kind = "heading", text = text }, opts)
end
function ui.label(text, opts)
  return options({ kind = "label", text = text }, opts)
end
function ui.button(command, opts)
  return options({ kind = "button", command = command }, opts)
end
function ui.readout(source, opts)
  return options({ kind = "readout", source = source }, opts)
end
function ui.control(source, opts)
  return options({ kind = "control", source = source }, opts)
end
function ui.meter(source, opts)
  return options({ kind = "meter", source = source }, opts)
end
function ui.divider(opts)
  return options({ kind = "divider" }, opts)
end
function ui.space(height, opts)
  return options({ kind = "space", height = height }, opts)
end

function layout.tabs(panels, active)
  assert(type(panels) == "table", "tabs requires a list of panel IDs")
  if active == nil then
    active = panels[1]
  end
  return { tabs = panels, active = active }
end

function layout.horizontal(ratio, left, right)
  return { axis = "horizontal", ratio = ratio, first = left, second = right }
end

function layout.vertical(ratio, top, bottom)
  return { axis = "vertical", ratio = ratio, first = top, second = bottom }
end

sig = { ui = ui, layout = layout, version = 1 }
function sig.config(t)
  assert(type(t) == "table", "sig.config requires a table")
  if t.version == nil then
    t.version = 1
  end
  return t
end
