--!nonstrict
-- nic/monitors panel - runtime monitor setup + workspace mover.
--
-- Displays tab: monitor cards (mode / scale / position / mirror / enable) + workspaces.
-- Advanced tab: per-monitor transform (rotation/flip) and VRR settings.
-- Open with: noctalia msg panel-toggle nic/monitors:board

local codec = require("./codec.luau")

local WS_DRAG = "nic-ws"
local TRANSFORM_KEYS = {
  "transform_0", "transform_1", "transform_2", "transform_3",
  "transform_4", "transform_5", "transform_6", "transform_7",
}
local VRR_KEYS = { "vrr_unset", "vrr_off", "vrr_on", "vrr_fullscreen", "vrr_fullscreen_video" }

local showSpecial = false

local function refreshConfig()
  local v = noctalia.getConfig("show_special")
  showSpecial = type(v) == "boolean" and v or false
end

refreshConfig()

local monitors = noctalia.state.get("monitors.list") or {}
local workspaces = noctalia.state.get("monitors.workspaces") or {}
local errMsg = noctalia.state.get("monitors.error")
local statusMsg = noctalia.state.get("monitors.status") or noctalia.tr("status_idle")
local confirmState = noctalia.state.get("monitors.confirm")
local disableScaleChecks = noctalia.state.get("monitors.disableScaleChecks") == true

local drafts = {}
local snapTargetIdx = {}
local moveWsIdx = 0
local moveMonIdx = 0
local activeTab = "basic"
local lastResyncSeq = nil

local function sendCmd(cmd)
  noctalia.state.set("monitors.cmd", cmd)
end

local function initDraft(mon)
  drafts[mon.name] = codec.initDraft(mon)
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
    if drafts[mon.name] == nil or (prev and not codec.draftDiffers(prev, drafts[mon.name])) then
      initDraft(mon)
    end
  end
  for name in pairs(drafts) do
    if not seen[name] then
      drafts[name] = nil
      snapTargetIdx[name] = nil
    end
  end
end

local function liveTargetStates()
  local states = {}
  for _, mon in ipairs(monitors) do
    states[mon.name] = {
      enabled = not mon.disabled,
      mirror = mon.mirroredFrom or "",
    }
  end
  return states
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
  if type(mon.description) == "string" and mon.description ~= "" then
    return mon.description
  end
  return nil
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
  local draft = drafts[mon.name]
  local otherDraft = drafts[other.name]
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

local function cardHeader(mon, draft)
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
  if codec.draftDiffers(mon, draft) then
    table.insert(badges, ui.label({ text = noctalia.tr("badge_modified"), fontSize = 12, color = "primary" }))
  end

  local titleNodes = {
    ui.label({ text = mon.name, fontWeight = "bold" }),
  }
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

local function visibleWorkspaces()
  local out = {}
  for _, w in ipairs(workspaces) do
    if showSpecial or string.sub(w.name or "", 1, 8) ~= "special:" then
      table.insert(out, w)
    end
  end
  return out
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
    ui.row({
      gap = 6,
      align = "center",
      padding = 6,
      fill = "surface_variant/0.4",
      radius = 10,
    }, {
      ui.glyph({ name = "drag-drop", size = 13, color = "on_surface_variant" }),
      ui.label({ text = w.name, flexGrow = 1 }),
    }),
  })
end

local function wsColumn(mon)
  local children = {
    ui.label({ text = mon.name, fontWeight = "bold", fontSize = 12, color = "on_surface_variant" }),
  }
  local count = 0
  for _, w in ipairs(visibleWorkspaces()) do
    if w.monitor == mon.name then
      table.insert(children, wsChip(w))
      count += 1
    end
  end
  if count == 0 then
    table.insert(children, ui.label({ text = noctalia.tr("empty_column"), fontSize = 12, color = "on_surface_variant" }))
  end
  return ui.dropZone({
    key = "ws-col-" .. mon.name,
    accepts = { WS_DRAG },
    value = mon.name,
    onDrop = "onWsDropped",
    gap = 6,
    padding = 8,
    radius = 12,
    fill = "surface_variant/0.15",
    flexGrow = 1,
  }, children)
end

local function customPositionControls(mon, draft)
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

  local others = {}
  local otherNames = {}
  for _, other in ipairs(monitors) do
    local otherDraft = drafts[other.name]
    if other.name ~= name and otherDraft and otherDraft.enabled and (otherDraft.mirror or "") == "" then
      table.insert(others, other)
      table.insert(otherNames, other.name)
    end
  end
  if #others > 0 then
    local idx = math.min(snapTargetIdx[name] or 0, #others - 1)
    snapTargetIdx[name] = idx
    local targetMon = others[idx + 1]
    table.insert(rows, ui.row({ gap = 6, align = "center" }, {
      ui.label({ text = noctalia.tr("snap_relative"), fontSize = 12, color = "on_surface_variant" }),
      ui.select({
        options = otherNames,
        selectedIndex = idx,
        onChange = function(selected)
          snapTargetIdx[name] = tonumber(selected) or 0
          render()
        end,
      }),
      ui.button({ text = noctalia.tr("snap_left"), variant = "ghost", onClick = function()
        snapPosition(mon, targetMon, "left")
        render()
      end }),
      ui.button({ text = noctalia.tr("snap_right"), variant = "ghost", onClick = function()
        snapPosition(mon, targetMon, "right")
        render()
      end }),
      ui.button({ text = noctalia.tr("snap_above"), variant = "ghost", onClick = function()
        snapPosition(mon, targetMon, "above")
        render()
      end }),
      ui.button({ text = noctalia.tr("snap_below"), variant = "ghost", onClick = function()
        snapPosition(mon, targetMon, "below")
        render()
      end }),
    }))
  end
  return ui.column({ gap = 6 }, rows)
end

local function monitorCard(mon)
  local name = mon.name
  local draft = drafts[name]
  if draft == nil then
    return ui.box({})
  end
  local opts = codec.modeOptions(mon)
  local posOpts = codec.POS_PRESETS
  local posIsCustom = posOpts[draft.posIdx + 1] == "custom"

  -- Mirror targets: every other monitor whose intended draft is enabled and extended.
  local mirrorOpts = { noctalia.tr("mirror_off") }
  local mirrorIdx = 0
  for _, other in ipairs(monitors) do
    local otherDraft = drafts[other.name]
    if other.name ~= name and otherDraft and otherDraft.enabled and (otherDraft.mirror or "") == "" then
      table.insert(mirrorOpts, other.name)
      if draft.mirror == other.name then
        mirrorIdx = #mirrorOpts - 1
      end
    end
  end
  local targetDraft = draft.mirror ~= "" and drafts[draft.mirror] or nil
  local isMirroring = draft.mirror ~= nil and draft.mirror ~= ""
    and targetDraft ~= nil and targetDraft.enabled and (targetDraft.mirror or "") == ""

  local cardChildren = {
    cardHeader(mon, draft),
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
    table.insert(cardChildren, ui.label({ text = noctalia.tr("mode"), fontSize = 12, color = "on_surface_variant" }))
    table.insert(cardChildren, ui.select({
      options = opts,
      selectedIndex = draft.modeIdx,
      onChange = function(idx)
        drafts[name].modeIdx = tonumber(idx) or 0
        render()
      end,
    }))
    table.insert(cardChildren, ui.label({
      text = string.format("%s — %s", noctalia.tr("scale"), codec.formatScale(draft.scale)),
      fontSize = 12,
      color = "on_surface_variant",
    }))
    table.insert(cardChildren, ui.slider({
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
        table.insert(cardChildren, ui.label({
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
    table.insert(cardChildren, ui.label({ text = noctalia.tr("position"), fontSize = 12, color = "on_surface_variant" }))
    table.insert(cardChildren, ui.select({
      options = posOpts,
      selectedIndex = draft.posIdx,
      onChange = function(idx)
        drafts[name].posIdx = tonumber(idx) or 0
        render()
      end,
    }))
    if posIsCustom then
      table.insert(cardChildren, customPositionControls(mon, draft))
    end
  end

  local actionRow = {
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
  if codec.draftDiffers(mon, draft) then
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
  table.insert(cardChildren, ui.row({ gap = 8, align = "center" }, actionRow))

  return ui.column({
    key = "card-" .. name,
    gap = 10,
    padding = 12,
    radius = 14,
    fill = "surface_variant/0.15",
  }, cardChildren)
end

local function advancedCard(mon)
  local name = mon.name
  local draft = drafts[name]
  if draft == nil then
    return ui.box({})
  end

  local transformOpts = {}
  local transformIdx = 0
  for i, val in ipairs(codec.TRANSFORM_VALUES) do
    table.insert(transformOpts, noctalia.tr(TRANSFORM_KEYS[i]))
    if (draft.transform or 0) == val then
      transformIdx = i - 1
    end
  end

  local vrrOpts = {}
  local vrrIdx = 0
  for i, val in ipairs(codec.VRR_VALUES) do
    table.insert(vrrOpts, noctalia.tr(VRR_KEYS[i]))
    if (draft.vrr or -1) == val then
      vrrIdx = i - 1
    end
  end

  local children = {
    cardHeader(mon, draft),
  }

  local isMirrored = isValidMirrorTarget(draft.mirror)
  if not draft.enabled or isMirrored then
    table.insert(children, ui.label({
      text = noctalia.tr("advanced_unavailable"),
      fontSize = 12,
      color = "on_surface_variant",
    }))
  else
    table.insert(children, ui.label({ text = noctalia.tr("transform"), fontSize = 12, color = "on_surface_variant" }))
    table.insert(children, ui.select({
      options = transformOpts,
      selectedIndex = transformIdx,
      onChange = function(idx)
        local i = (tonumber(idx) or 0) + 1
        drafts[name].transform = codec.TRANSFORM_VALUES[i] or 0
        render()
      end,
    }))
    table.insert(children, ui.label({ text = noctalia.tr("vrr"), fontSize = 12, color = "on_surface_variant" }))
    if mon.vrrCapable == false then
      table.insert(children, ui.label({
        text = noctalia.tr("vrr_unsupported"),
        fontSize = 12,
        color = "on_surface_variant",
      }))
    else
      table.insert(children, ui.select({
        options = vrrOpts,
        selectedIndex = vrrIdx,
        onChange = function(idx)
          local i = (tonumber(idx) or 0) + 1
          drafts[name].vrr = codec.VRR_VALUES[i] or -1
          render()
        end,
      }))
    end
  end

  local actionRow = {
    ui.box({ flexGrow = 1 }),
  }
  if codec.draftDiffers(mon, draft) then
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
    key = "adv-card-" .. name,
    gap = 10,
    padding = 12,
    radius = 14,
    fill = "surface_variant/0.15",
  }, children)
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
  local warning = nil
  if #skipped > 0 then
    warning = noctalia.tr("warn_mirror_target", { target = table.concat(skipped, ", ") })
  end
  sendCmd({ op = "apply_all", snippets = snippets, warning = warning })
end

function onWsDropped(payload, value)
  sendCmd({ op = "move", ws = payload, monitor = value })
end

function onCloseClicked()
  panel.close()
end

function onRefreshClicked()
  sendCmd({ op = "refresh", resync = true })
end

function onRevertClicked()
  sendCmd({ op = "revert" })
end

function applyAllFromBtn()
  applyAll()
end

function saveDefaultsFromBtn()
  sendCmd({ op = "save_defaults" })
end

function copyLuaFromBtn()
  copyLua()
end

function onConfirmLayout()
  sendCmd({ op = "confirm_layout" })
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
      onClick = "onConfirmLayout",
    }),
    ui.button({
      text = noctalia.tr("confirm_revert"),
      variant = "destructive",
      onClick = "onRevertClicked",
    }),
  })
end

local function workspaceSection(body)
  local wsCols = {}
  for _, mon in ipairs(monitors) do
    if not mon.disabled and (mon.mirroredFrom == nil or mon.mirroredFrom == "") then
      table.insert(wsCols, wsColumn(mon))
    end
  end

  local visWs = visibleWorkspaces()
  local wsNames, monNames = {}, {}
  for _, w in ipairs(visWs) do
    table.insert(wsNames, w.name)
  end
  for _, mon in ipairs(monitors) do
    if not mon.disabled and (mon.mirroredFrom == nil or mon.mirroredFrom == "") then
      table.insert(monNames, mon.name)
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
    ui.button({ text = noctalia.tr("apply_all"), variant = "primary", onClick = "applyAllFromBtn" }),
    ui.button({ text = noctalia.tr("save_defaults"), onClick = "saveDefaultsFromBtn" }),
    ui.button({ text = noctalia.tr("copy_lua"), onClick = "copyLuaFromBtn" }),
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
      ui.button({ glyph = "refresh", tooltip = noctalia.tr("refresh"), onClick = "onRefreshClicked" }),
      ui.button({ glyph = "history", tooltip = noctalia.tr("revert"), onClick = "onRevertClicked" }),
      ui.button({ glyph = "close", tooltip = noctalia.tr("close"), onClick = "onCloseClicked" }),
    }),
    ui.scroll({ flexGrow = 1, gap = 12 }, body),
  }))
end

function onOpen(_context)
  refreshConfig()
  syncDrafts()
  render()
  sendCmd({ op = "refresh", silent = true })
end

function onClose()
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

noctalia.state.watch("monitors.resync", function(payload)
  if type(payload) ~= "table" or type(payload.names) ~= "table" then
    return
  end
  if payload.seq ~= nil and payload.seq == lastResyncSeq then
    return
  end
  lastResyncSeq = payload.seq
  monitors = noctalia.state.get("monitors.list") or monitors
  for _, mon in ipairs(monitors) do
    if table.find(payload.names, mon.name) then
      initDraft(mon)
    end
  end
  render()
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

noctalia.state.watch("monitors.status", function(value)
  if type(value) == "string" then
    statusMsg = value
    render()
  end
end)

noctalia.state.watch("monitors.confirm", function(value)
  confirmState = value
  render()
end)

noctalia.state.watch("monitors.disableScaleChecks", function(value)
  disableScaleChecks = value == true
  render()
end)
