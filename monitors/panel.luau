--!nonstrict
-- nic/monitors panel - runtime monitor setup + workspace mover.
--
-- Displays tab: monitor cards (mode / scale / position / mirror / enable) + workspaces.
-- Advanced tab: per-monitor transform (rotation/flip) and VRR settings.
-- Open with: noctalia msg panel-toggle nic/monitors:board

local codec = require("./codec.luau")

local WS_DRAG = "nic-ws"
local TRANSFORM_OPTS = {}
for i = 0, 7 do
  table.insert(TRANSFORM_OPTS, noctalia.tr("transform_" .. tostring(i)))
end
local VRR_OPTS = {
  noctalia.tr("vrr_unset"),
  noctalia.tr("vrr_off"),
  noctalia.tr("vrr_on"),
  noctalia.tr("vrr_fullscreen"),
  noctalia.tr("vrr_fullscreen_video"),
}

local showSpecial = false
local isOpen = false

local function refreshConfig()
  local v = noctalia.getConfig("show_special")
  showSpecial = type(v) == "boolean" and v or false
end

refreshConfig()

local monitors = noctalia.state.get("monitors.list") or {}
local workspaces = noctalia.state.get("monitors.workspaces") or {}
local errMsg = noctalia.state.get("monitors.error")
local initialMeta = noctalia.state.get("monitors.meta") or {}
local statusMsg = type(initialMeta.status) == "string" and initialMeta.status or noctalia.tr("status_idle")
local confirmState = initialMeta.confirm
local disableScaleChecks = initialMeta.disableScaleChecks == true

local drafts = {}
local baseDrafts = {}
local snapTargetIdx = {}
local moveWsIdx = 0
local moveMonIdx = 0
local activeTab = "basic"
local lastResyncSeq = nil

local function sendCmd(cmd)
  noctalia.state.set("monitors.cmd", cmd)
end

local function cloneDraft(src)
  local copy = {}
  for k, v in pairs(src) do
    copy[k] = v
  end
  return copy
end

local function initDraft(mon)
  local base = codec.initDraft(mon)
  baseDrafts[mon.name] = base
  drafts[mon.name] = cloneDraft(base)
end

local function isDraftDirty(mon, draft)
  return codec.draftDiffers(mon, draft, baseDrafts[mon.name])
end

local function clearDependentMirrors(sourceName)
  for otherName, otherDraft in pairs(drafts) do
    if otherName ~= sourceName and otherDraft.mirror == sourceName then
      otherDraft.mirror = ""
    end
  end
end

local function isValidMirrorTarget(targetName)
  if type(targetName) ~= "string" or targetName == "" then
    return false
  end
  local targetDraft = drafts[targetName]
  return targetDraft ~= nil and targetDraft.enabled and (targetDraft.mirror or "") == ""
end

local function resetDraft(mon)
  initDraft(mon)
  local draft = drafts[mon.name]
  if draft.mirror ~= "" and not isValidMirrorTarget(draft.mirror) then
    draft.mirror = ""
  end
  if not draft.enabled or draft.mirror ~= "" then
    clearDependentMirrors(mon.name)
  end
end

local function syncDrafts(prevByName)
  local seen = {}
  for _, mon in ipairs(monitors) do
    seen[mon.name] = true
    local prev = prevByName and prevByName[mon.name]
    local prevBase = prev and baseDrafts[mon.name] or nil
    local nextBase = codec.initDraft(mon)
    baseDrafts[mon.name] = nextBase
    if drafts[mon.name] == nil or (prev and not codec.draftDiffers(prev, drafts[mon.name], prevBase)) then
      drafts[mon.name] = cloneDraft(nextBase)
    end
  end
  for name in pairs(drafts) do
    if not seen[name] then
      drafts[name] = nil
      baseDrafts[name] = nil
      snapTargetIdx[name] = nil
    end
  end
end

local function liveTargetStates()
  local states = {}
  for _, mon in ipairs(monitors) do
    states[mon.name] = { enabled = not mon.disabled, mirror = mon.mirroredFrom or "" }
  end
  return states
end

local function extendedOtherMonitors(excludeName)
  local list, names = {}, {}
  for _, other in ipairs(monitors) do
    local otherDraft = drafts[other.name]
    if other.name ~= excludeName and otherDraft and otherDraft.enabled and (otherDraft.mirror or "") == "" then
      table.insert(list, other)
      table.insert(names, other.name)
    end
  end
  return list, names
end

local function monitorSubtitle(mon)
  local parts = {}
  if type(mon.make) == "string" and mon.make ~= "" then
    table.insert(parts, mon.make)
  end
  if type(mon.model) == "string" and mon.model ~= "" then
    table.insert(parts, mon.model)
  end
  if #parts > 0 then
    return table.concat(parts, " ")
  end
  return (type(mon.description) == "string" and mon.description ~= "") and mon.description or nil
end

local function currentModeString(mon)
  if mon.width > 0 and mon.height > 0 and mon.refreshRate > 0 then
    return string.format("%dx%d@%s", mon.width, mon.height, tostring(mon.refreshRate))
  end
  return "preferred"
end

local function draftDimensions(mon, draft)
  local w, h = codec.draftModeDimensions(mon, draft)
  return codec.logicalSize({
    width = w,
    height = h,
    scale = draft and draft.scale or mon.scale,
    transform = draft and draft.transform or mon.transform,
  })
end

local function draftPosition(mon, draft)
  if draft and codec.POS_PRESETS[(draft.posIdx or 0) + 1] == "custom" then
    local x = codec.parseInteger(draft.customX)
    local y = codec.parseInteger(draft.customY)
    if x ~= nil and y ~= nil then
      return x, y
    end
  end
  return mon.x or 0, mon.y or 0
end

local function snapPosition(mon, other, side)
  local draft, otherDraft = drafts[mon.name], drafts[other.name]
  local ox, oy = draftPosition(other, otherDraft)
  local ow, oh = draftDimensions(other, otherDraft)
  local sw, sh = draftDimensions(mon, draft)
  local x, y = ox, oy
  if side == "right" then
    x = ox + ow
  elseif side == "left" then
    x = ox - sw
  elseif side == "below" then
    y = oy + oh
  elseif side == "above" then
    y = oy - sh
  end
  draft.customX = tostring(x)
  draft.customY = tostring(y)
end

local function formatValidationError(errKey, detail)
  if type(detail) == "table" then
    return noctalia.tr(errKey or "err_unsafe_rule", detail)
  end
  return noctalia.tr(errKey or "err_unsafe_rule")
end

local function applySingleCard(mon)
  local draft = drafts[mon.name]
  if not draft then
    return
  end
  local snippet, errKey, detail = codec.draftToSnippet(mon, draft, liveTargetStates(), {
    disableScaleChecks = disableScaleChecks,
  })
  if snippet == nil then
    if errKey == "warn_mirror_target" then
      errMsg = nil
      statusMsg = noctalia.tr("warn_mirror_target", { target = detail or mon.name })
    else
      errMsg = formatValidationError(errKey, detail)
    end
    render()
    return
  end
  errMsg = nil
  sendCmd({ op = "apply", name = mon.name, snippet = snippet })
end

local function cardHeader(mon, isDirty)
  local badges = {}
  if mon.focused then
    table.insert(badges, ui.label({ text = "●", color = "primary", fontSize = 12 }))
  end
  if mon.disabled then
    table.insert(badges, ui.label({ text = noctalia.tr("badge_disabled"), fontSize = 12, color = "error" }))
  end
  if mon.mirroredFrom ~= nil and mon.mirroredFrom ~= "" then
    table.insert(badges, ui.label({
      text = noctalia.tr("mirroring_src", { src = mon.mirroredFrom }),
      fontSize = 12,
      color = "primary",
    }))
  end
  if isDirty then
    table.insert(badges, ui.label({ text = noctalia.tr("badge_modified"), fontSize = 12, color = "primary" }))
  end

  local titleNodes = { ui.label({ text = mon.name, fontWeight = "bold" }) }
  local sub = monitorSubtitle(mon)
  if sub then
    table.insert(titleNodes, ui.label({ text = sub, fontSize = 11, color = "on_surface_variant" }))
  end

  return ui.row({ gap = 8, align = "center" }, {
    ui.glyph({ name = "device-desktop", size = 15, color = "primary" }),
    ui.column({ gap = 2, flexGrow = 1 }, titleNodes),
    ui.row({ gap = 6 }, badges),
  })
end

local function cardShell(key, mon, isDirty, leftActions, bodyNodes)
  local children = { cardHeader(mon, isDirty) }
  for _, node in ipairs(bodyNodes) do
    table.insert(children, node)
  end
  local actionRow = {}
  for _, node in ipairs(leftActions) do
    table.insert(actionRow, node)
  end
  if isDirty then
    table.insert(actionRow, ui.button({
      text = noctalia.tr("reset"),
      variant = "ghost",
      onClick = function()
        resetDraft(mon)
        render()
      end,
    }))
  end
  table.insert(actionRow, ui.button({
    text = noctalia.tr("apply"),
    variant = "primary",
    onClick = function()
      applySingleCard(mon)
    end,
  }))
  table.insert(children, ui.row({ gap = 8, align = "center" }, actionRow))

  return ui.column({
    key = key,
    gap = 10,
    padding = 12,
    radius = 14,
    fill = "surface_variant/0.15",
  }, children)
end

local function customPositionControls(mon, draft, others, otherNames)
  local name = mon.name
  local rows = {
    ui.row({ gap = 8, align = "center" }, {
      ui.label({ text = noctalia.tr("custom_x"), color = "on_surface_variant" }),
      ui.input({ key = "x-" .. name, value = draft.customX, width = 100, placeholder = "0", onChange = function(v)
        drafts[name].customX = v
        render()
      end }),
      ui.label({ text = noctalia.tr("custom_y"), color = "on_surface_variant" }),
      ui.input({ key = "y-" .. name, value = draft.customY, width = 100, placeholder = "0", onChange = function(v)
        drafts[name].customY = v
        render()
      end }),
    }),
  }

  if #others > 0 then
    local idx = math.min(snapTargetIdx[name] or 0, #others - 1)
    snapTargetIdx[name] = idx
    local targetMon = others[idx + 1]
    local snapButtons = {
      ui.label({ text = noctalia.tr("snap_relative"), fontSize = 12, color = "on_surface_variant" }),
      ui.select({
        options = otherNames,
        selectedIndex = idx,
        onChange = function(selected)
          snapTargetIdx[name] = tonumber(selected) or 0
          render()
        end,
      }),
    }
    for _, side in ipairs({ "left", "right", "above", "below" }) do
      table.insert(snapButtons, ui.button({
        text = noctalia.tr("snap_" .. side),
        variant = "ghost",
        onClick = function()
          snapPosition(mon, targetMon, side)
          render()
        end,
      }))
    end
    table.insert(rows, ui.row({ gap = 6, align = "center" }, snapButtons))
  end
  return ui.column({ gap = 6 }, rows)
end

local function monitorCard(mon)
  local name = mon.name
  local draft = drafts[name]
  if draft == nil then
    return ui.box({})
  end
  local isDirty = isDraftDirty(mon, draft)
  local others, otherNames = extendedOtherMonitors(name)
  local mirrorOpts = { noctalia.tr("mirror_off") }
  local mirrorIdx = 0
  for _, otherName in ipairs(otherNames) do
    table.insert(mirrorOpts, otherName)
    if draft.mirror == otherName then
      mirrorIdx = #mirrorOpts - 1
    end
  end
  local isMirroring = isValidMirrorTarget(draft.mirror)

  local body = {
    ui.label({
      text = string.format("%s: %s s=%s", noctalia.tr("current"), currentModeString(mon), codec.formatScale(mon.scale)),
      fontSize = 12,
      color = "on_surface_variant",
    }),
    ui.label({
      text = string.format("%s: %d   %s: %d", noctalia.tr("custom_x"), mon.x, noctalia.tr("custom_y"), mon.y),
      fontSize = 12,
      color = "on_surface_variant",
    }),
    ui.label({ text = noctalia.tr("mirror"), fontSize = 12, color = "on_surface_variant" }),
    ui.select({
      options = mirrorOpts,
      selectedIndex = mirrorIdx,
      onChange = function(idx)
        local i = tonumber(idx) or 0
        local nextMirror = i == 0 and "" or (mirrorOpts[i + 1] or "")
        drafts[name].mirror = nextMirror
        if nextMirror ~= "" then
          clearDependentMirrors(name)
        end
        render()
      end,
    }),
  }

  if not isMirroring then
    table.insert(body, ui.label({ text = noctalia.tr("mode"), fontSize = 12, color = "on_surface_variant" }))
    table.insert(body, ui.select({
      options = codec.modeOptions(mon),
      selectedIndex = draft.modeIdx,
      onChange = function(idx)
        drafts[name].modeIdx = tonumber(idx) or 0
        render()
      end,
    }))
    table.insert(body, ui.label({
      text = string.format("%s — %s", noctalia.tr("scale"), codec.formatScale(draft.scale)),
      fontSize = 12,
      color = "on_surface_variant",
    }))
    table.insert(body, ui.slider({
      min = 0.5,
      max = 3,
      step = 0.05,
      value = draft.scale,
      onChange = function(v)
        drafts[name].scale = codec.roundScale(v)
        render()
      end,
    }))
    if not disableScaleChecks then
      local mw, mh = codec.draftModeDimensions(mon, draft)
      if not codec.validScaleForResolution(mw, mh, draft.scale) then
        local valid = codec.validScalesForResolution(mw, mh)
        table.insert(body, ui.label({
          text = noctalia.tr("warn_invalid_scale", {
            scale = codec.formatScale(draft.scale),
            width = tostring(mw),
            height = tostring(mh),
            valid = #valid > 0 and table.concat(valid, ", ") or "1",
          }),
          fontSize = 11,
          color = "error",
        }))
      end
    end
    table.insert(body, ui.label({ text = noctalia.tr("position"), fontSize = 12, color = "on_surface_variant" }))
    table.insert(body, ui.select({
      options = codec.POS_PRESETS,
      selectedIndex = draft.posIdx,
      onChange = function(idx)
        drafts[name].posIdx = tonumber(idx) or 0
        render()
      end,
    }))
    if codec.POS_PRESETS[draft.posIdx + 1] == "custom" then
      table.insert(body, customPositionControls(mon, draft, others, otherNames))
    end
  end

  local leftActions = {
    ui.toggle({
      checked = draft.enabled,
      onChange = function(v)
        local enabled = v == true or v == "true"
        drafts[name].enabled = enabled
        if not enabled then
          clearDependentMirrors(name)
        end
        render()
      end,
    }),
    ui.label({ text = noctalia.tr("enabled"), flexGrow = 1 }),
  }
  return cardShell("card-" .. name, mon, isDirty, leftActions, body)
end

local function advancedCard(mon)
  local name = mon.name
  local draft = drafts[name]
  if draft == nil then
    return ui.box({})
  end
  local isDirty = isDraftDirty(mon, draft)
  local body = {}

  if not draft.enabled or isValidMirrorTarget(draft.mirror) then
    table.insert(body, ui.label({
      text = noctalia.tr("advanced_unavailable"),
      fontSize = 12,
      color = "on_surface_variant",
    }))
  else
    local transformIdx = (table.find(codec.TRANSFORM_VALUES, draft.transform or 0) or 1) - 1
    table.insert(body, ui.label({ text = noctalia.tr("transform"), fontSize = 12, color = "on_surface_variant" }))
    table.insert(body, ui.select({
      options = TRANSFORM_OPTS,
      selectedIndex = transformIdx,
      onChange = function(idx)
        drafts[name].transform = codec.TRANSFORM_VALUES[(tonumber(idx) or 0) + 1] or 0
        render()
      end,
    }))
    table.insert(body, ui.label({ text = noctalia.tr("vrr"), fontSize = 12, color = "on_surface_variant" }))
    if mon.vrrCapable == false then
      table.insert(body, ui.label({
        text = noctalia.tr("vrr_unsupported"),
        fontSize = 12,
        color = "on_surface_variant",
      }))
    else
      local vrrIdx = (table.find(codec.VRR_VALUES, draft.vrr or -1) or 1) - 1
      table.insert(body, ui.select({
        options = VRR_OPTS,
        selectedIndex = vrrIdx,
        onChange = function(idx)
          drafts[name].vrr = codec.VRR_VALUES[(tonumber(idx) or 0) + 1] or -1
          render()
        end,
      }))
    end
  end

  return cardShell("adv-card-" .. name, mon, isDirty, { ui.box({ flexGrow = 1 }) }, body)
end

local function copyLua()
  local snippets, skipped, err = codec.validateDrafts(monitors, drafts, {
    disableScaleChecks = disableScaleChecks,
  })
  if err then
    errMsg = formatValidationError(err.key, err.detail)
    render()
    return
  end
  if #skipped > 0 then
    errMsg = nil
    statusMsg = noctalia.tr("warn_mirror_target", { target = table.concat(skipped, ", ") })
    render()
    return
  end
  local lines = {}
  for _, rule in ipairs(snippets) do
    table.insert(lines, codec.configLine(rule.snippet))
  end
  if noctalia.copyToClipboard(table.concat(lines, "\n"), "text/plain") then
    errMsg = nil
    statusMsg = noctalia.tr("copied")
  else
    errMsg = noctalia.tr("err_copy_failed")
  end
  render()
end

local function applyAll()
  local snippets, skipped, err = codec.validateDrafts(monitors, drafts, {
    disableScaleChecks = disableScaleChecks,
  })
  if err then
    errMsg = formatValidationError(err.key, err.detail)
    render()
    return
  end
  errMsg = nil
  local warning = #skipped > 0 and noctalia.tr("warn_mirror_target", { target = table.concat(skipped, ", ") }) or nil
  sendCmd({ op = "apply_all", snippets = snippets, warning = warning })
end

function onWsDropped(payload, value)
  sendCmd({ op = "move", ws = payload, monitor = value })
end

local function confirmBanner()
  if type(confirmState) ~= "table" or not confirmState.active then
    return nil
  end
  return ui.row({
    gap = 8,
    align = "center",
    padding = 10,
    radius = 12,
    fill = "surface_variant/0.3",
  }, {
    ui.label({
      text = noctalia.tr("confirm_prompt", { seconds = tostring(confirmState.seconds or 0) }),
      fontSize = 12,
      fontWeight = "bold",
      flexGrow = 1,
    }),
    ui.button({
      text = noctalia.tr("confirm_keep"),
      variant = "primary",
      onClick = function()
        sendCmd({ op = "confirm_layout" })
      end,
    }),
    ui.button({
      text = noctalia.tr("confirm_revert"),
      variant = "destructive",
      onClick = function()
        sendCmd({ op = "revert" })
      end,
    }),
  })
end

local function wsChip(w)
  return ui.dragSource({
    key = "ws-" .. tostring(w.id),
    dragType = WS_DRAG,
    payload = tostring(w.id),
    previewAncestor = 0,
    liftFromLayout = false,
    tooltip = noctalia.tr("ws_drag_tooltip"),
  }, {
    ui.row({ gap = 6, align = "center", padding = 6, fill = "surface_variant/0.4", radius = 10 }, {
      ui.glyph({ name = "drag-drop", size = 13, color = "on_surface_variant" }),
      ui.label({ text = w.name, flexGrow = 1 }),
    }),
  })
end

local function workspaceSection(body)
  local visWs, wsNames, byMonitor = {}, {}, {}
  for _, w in ipairs(workspaces) do
    if showSpecial or string.sub(w.name or "", 1, 8) ~= "special:" then
      table.insert(visWs, w)
      table.insert(wsNames, w.name)
      byMonitor[w.monitor] = byMonitor[w.monitor] or {}
      table.insert(byMonitor[w.monitor], w)
    end
  end

  local wsCols, monNames = {}, {}
  for _, mon in ipairs(monitors) do
    if not mon.disabled and (mon.mirroredFrom == nil or mon.mirroredFrom == "") then
      table.insert(monNames, mon.name)
      local children = {
        ui.label({ text = mon.name, fontWeight = "bold", fontSize = 12, color = "on_surface_variant" }),
      }
      local monWs = byMonitor[mon.name]
      if monWs and #monWs > 0 then
        for _, w in ipairs(monWs) do
          table.insert(children, wsChip(w))
        end
      else
        table.insert(children, ui.label({ text = noctalia.tr("empty_column"), fontSize = 12, color = "on_surface_variant" }))
      end
      table.insert(wsCols, ui.dropZone({
        key = "ws-col-" .. mon.name,
        accepts = { WS_DRAG },
        value = mon.name,
        onDrop = "onWsDropped",
        gap = 6,
        padding = 8,
        radius = 12,
        fill = "surface_variant/0.15",
        flexGrow = 1,
      }, children))
    end
  end

  if #wsNames == 0 then
    wsNames = { "—" }
  end
  if #monNames == 0 then
    monNames = { "—" }
  end
  moveWsIdx = math.min(moveWsIdx, #wsNames - 1)
  moveMonIdx = math.min(moveMonIdx, #monNames - 1)

  table.insert(body, ui.label({ text = noctalia.tr("workspaces_title"), fontSize = 14, fontWeight = "bold" }))
  if #wsCols > 0 then
    table.insert(body, ui.row({ gap = 10, align = "stretch" }, wsCols))
  end
  table.insert(body, ui.row({ gap = 8, align = "center" }, {
    ui.column({ gap = 4, flexGrow = 1 }, {
      ui.label({ text = noctalia.tr("move_ws"), fontSize = 12, color = "on_surface_variant" }),
      ui.select({
        options = wsNames,
        selectedIndex = moveWsIdx,
        onChange = function(idx)
          moveWsIdx = tonumber(idx) or 0
          render()
        end,
      }),
    }),
    ui.column({ gap = 4, flexGrow = 1 }, {
      ui.label({ text = noctalia.tr("move_target"), fontSize = 12, color = "on_surface_variant" }),
      ui.select({
        options = monNames,
        selectedIndex = moveMonIdx,
        onChange = function(idx)
          moveMonIdx = tonumber(idx) or 0
          render()
        end,
      }),
    }),
    ui.button({
      text = noctalia.tr("move"),
      onClick = function()
        local w = visWs[moveWsIdx + 1]
        local target = monNames[moveMonIdx + 1]
        if w ~= nil and target ~= nil and target ~= "—" then
          sendCmd({ op = "move", ws = tostring(w.id), monitor = target })
        end
      end,
    }),
  }))
end

function render()
  if not isOpen then
    return
  end
  local body = {
    ui.label({
      text = noctalia.tr(activeTab == "advanced" and "advanced.subtitle" or "header.subtitle"),
      fontSize = 12,
      color = "on_surface_variant",
    }),
  }

  local banner = confirmBanner()
  if banner ~= nil then
    table.insert(body, banner)
  end
  if errMsg ~= nil and errMsg ~= "" then
    table.insert(body, ui.label({ text = errMsg, fontSize = 12, color = "error" }))
  end
  table.insert(body, ui.label({ text = statusMsg, fontSize = 12, color = "primary" }))

  if activeTab == "advanced" then
    for _, mon in ipairs(monitors) do
      table.insert(body, advancedCard(mon))
    end
  else
    for _, mon in ipairs(monitors) do
      table.insert(body, monitorCard(mon))
    end
    workspaceSection(body)
  end

  table.insert(body, ui.row({ gap = 8 }, {
    ui.button({ text = noctalia.tr("apply_all"), variant = "primary", onClick = applyAll }),
    ui.button({
      text = noctalia.tr("save_defaults"),
      onClick = function()
        sendCmd({ op = "save_defaults" })
      end,
    }),
    ui.button({ text = noctalia.tr("copy_lua"), onClick = copyLua }),
  }))

  panel.render(ui.column({ flexGrow = 1, gap = 12 }, {
    ui.row({ align = "center", gap = 8 }, {
      ui.label({ text = noctalia.tr("title"), fontSize = 16, fontWeight = "bold", flexGrow = 1 }),
      ui.button({
        text = noctalia.tr("tab_displays"),
        variant = activeTab == "basic" and "primary" or "ghost",
        onClick = function()
          activeTab = "basic"
          render()
        end,
      }),
      ui.button({
        text = noctalia.tr("tab_advanced"),
        variant = activeTab == "advanced" and "primary" or "ghost",
        onClick = function()
          activeTab = "advanced"
          render()
        end,
      }),
      ui.button({
        glyph = "refresh",
        tooltip = noctalia.tr("refresh"),
        onClick = function()
          sendCmd({ op = "refresh", resync = true })
        end,
      }),
      ui.button({
        glyph = "history",
        tooltip = noctalia.tr("revert"),
        onClick = function()
          sendCmd({ op = "revert" })
        end,
      }),
      ui.button({
        glyph = "close",
        tooltip = noctalia.tr("close"),
        onClick = function()
          panel.close()
        end,
      }),
    }),
    ui.scroll({ flexGrow = 1, gap = 12 }, body),
  }))
end

function onOpen(_context)
  isOpen = true
  refreshConfig()
  syncDrafts()
  render()
  sendCmd({ op = "refresh", silent = true })
end

function onClose()
  isOpen = false
end

noctalia.state.watch("monitors.list", function(value)
  if type(value) == "table" then
    local prevByName = {}
    for _, mon in ipairs(monitors) do
      prevByName[mon.name] = mon
    end
    monitors = value
    syncDrafts(prevByName)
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

noctalia.state.watch("monitors.meta", function(value)
  if type(value) ~= "table" then
    return
  end
  if type(value.status) == "string" then
    statusMsg = value.status
  end
  confirmState = value.confirm
  disableScaleChecks = value.disableScaleChecks == true
  local resync = value.resync
  if type(resync) == "table" and type(resync.names) == "table" and resync.seq ~= lastResyncSeq then
    lastResyncSeq = resync.seq
    monitors = noctalia.state.get("monitors.list") or monitors
    for _, mon in ipairs(monitors) do
      if table.find(resync.names, mon.name) then
        initDraft(mon)
      end
    end
  end
  render()
end)
