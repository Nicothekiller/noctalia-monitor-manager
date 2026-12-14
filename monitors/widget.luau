--!nonstrict
-- nic/monitors bar widget - compact monitor summary, opens the board panel.
-- Click toggles nic/monitors:board; tooltip lists per-monitor details.

local codec = require("./codec.luau")

local monitors = noctalia.state.get("monitors.list") or {}
local workspaces = noctalia.state.get("monitors.workspaces") or {}
local errMsg = noctalia.state.get("monitors.error")

local function showSpecialEnabled()
  local v = noctalia.getConfig("show_special")
  return type(v) == "boolean" and v or false
end

local function render()
  if #monitors == 0 then
    local hasError = errMsg ~= nil and errMsg ~= ""
    barWidget.setGlyph("device-desktop")
    barWidget.setText(hasError and "!" or "…")
    barWidget.setTooltip(hasError and noctalia.tr("widget_error", { detail = errMsg }) or noctalia.tr("title"))
    return
  end
  local includeSpecial = showSpecialEnabled()
  local parts = {}
  local tips = {}
  for _, mon in ipairs(monitors) do
    local count = 0
    for _, w in ipairs(workspaces) do
      if w.monitor == mon.name and (includeSpecial or string.sub(w.name or "", 1, 8) ~= "special:") then
        count += 1
      end
    end
    local mark = mon.focused and "●" or "○"
    if mon.disabled then
      mark = "✕"
    end
    table.insert(parts, string.format("%s%d", mark, count))
    local detail
    if mon.disabled then
      detail = string.format("%s (%s)", mon.name, noctalia.tr("badge_disabled"))
    elseif mon.mirroredFrom ~= nil and mon.mirroredFrom ~= "" then
      detail = string.format("%s (%s, %d ws)", mon.name, noctalia.tr("mirroring_src", { src = mon.mirroredFrom }), count)
    else
      detail = string.format("%s: %dx%d s=%s (%d ws)", mon.name, mon.width, mon.height, codec.formatScale(mon.scale), count)
    end
    table.insert(tips, detail)
  end
  if errMsg ~= nil and errMsg ~= "" then
    table.insert(tips, noctalia.tr("widget_error", { detail = errMsg }))
  end
  barWidget.setGlyph("device-desktop")
  barWidget.setText(table.concat(parts, " ") .. (errMsg and errMsg ~= "" and " !" or ""))
  barWidget.setTooltip(table.concat(tips, "\n"))
end

noctalia.state.watch("monitors.list", function(value)
  if type(value) == "table" then
    monitors = value
    render()
  end
end)

noctalia.state.watch("monitors.workspaces", function(value)
  if type(value) == "table" then
    workspaces = value
    render()
  end
end)

noctalia.state.watch("monitors.error", function(value)
  errMsg = value
  render()
end)

render()

function onClick()
  noctalia.togglePanel("nic/monitors:board")
end

function onIpc(event, _payload)
  if event == "refresh" then
    noctalia.state.set("monitors.cmd", { op = "refresh" })
  end
end
