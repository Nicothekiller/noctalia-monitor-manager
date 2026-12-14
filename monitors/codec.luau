--!nonstrict
-- Shared monitor rule codec, mode/geometry helpers, and draft validation.

local codec = {}

codec.OUTPUT_NAME_PATTERN = "^[%w%-%._/]+$"
codec.POS_PRESETS = { "auto", "auto-right", "auto-left", "auto-up", "auto-down", "custom" }
codec.TRANSFORM_VALUES = { 0, 1, 2, 3, 4, 5, 6, 7 }
codec.VRR_VALUES = { -1, 0, 1, 2, 3 } -- -1 = global / unset (omitted from snippet)

local PRESET_SET = {
  auto = true,
  ["auto-right"] = true,
  ["auto-left"] = true,
  ["auto-up"] = true,
  ["auto-down"] = true,
}

local MODE_PRESET_SET = {
  preferred = true,
  highres = true,
  highrr = true,
}

function codec.outputNameSafe(name)
  return type(name) == "string" and string.find(name, codec.OUTPUT_NAME_PATTERN) ~= nil
end

function codec.snippetSafe(s)
  return type(s) == "string" and string.find(s, "['\n\r`$\\]") == nil
end

function codec.identifiable(mon)
  return mon ~= nil and mon.identity ~= nil and mon.identity ~= "\n\n\n"
end

function codec.roundScale(v)
  local n = tonumber(v) or 1
  if n <= 0 then
    n = 1
  end
  return math.floor(n * 100 + 0.5) / 100
end

function codec.formatScale(v)
  local s = string.format("%.2f", codec.roundScale(v))
  s = string.gsub(s, "0+$", "")
  s = string.gsub(s, "%.$", "")
  return s
end

function codec.validScaleForResolution(width, height, scale)
  local s = codec.roundScale(scale)
  if s <= 0 then
    return false
  end
  local w = tonumber(width)
  local h = tonumber(height)
  if w == nil or h == nil or w <= 0 or h <= 0 then
    return true
  end
  local sw = w / s
  local sh = h / s
  return math.abs(sw - math.floor(sw + 0.5)) < 1e-3
    and math.abs(sh - math.floor(sh + 0.5)) < 1e-3
end

function codec.validScalesForResolution(width, height)
  local out = {}
  for step = 50, 300, 5 do
    local s = step / 100
    if codec.validScaleForResolution(width, height, s) then
      table.insert(out, codec.formatScale(s))
    end
  end
  return out
end

function codec.draftModeDimensions(mon, draft)
  local w, h = tonumber(mon and mon.width) or 0, tonumber(mon and mon.height) or 0
  if draft then
    local opts = codec.modeOptions(mon)
    local mode = opts[(draft.modeIdx or 0) + 1]
    if type(mode) == "string" then
      local mw, mh = string.match(mode, "^(%d+)x(%d+)@")
      if mw and mh then
        w, h = tonumber(mw) or w, tonumber(mh) or h
      end
    end
  end
  return w, h
end

function codec.modeOptions(mon)
  local opts = { "preferred", "highres", "highrr" }
  for _, m in ipairs((mon and mon.modes) or {}) do
    table.insert(opts, m)
  end
  return opts
end

-- Match current mode by resolution + numeric rate within 0.5 Hz because raw
-- floats from hyprctl rarely reproduce exact mode strings.
function codec.resolveMode(mon)
  if not mon or (mon.width or 0) <= 0 or (mon.height or 0) <= 0 then
    return "preferred"
  end
  local prefix = string.format("%dx%d@", mon.width, mon.height)
  for _, mode in ipairs(mon.modes or {}) do
    if string.sub(mode, 1, #prefix) == prefix and (mon.refreshRate or 0) > 0 then
      local rate = tonumber(string.sub(mode, #prefix + 1))
      if rate ~= nil and math.abs(rate - mon.refreshRate) < 0.5 then
        return mode
      end
    end
  end
  return "preferred"
end

function codec.resolveModeIndex(mon, options)
  if not mon or (mon.width or 0) <= 0 then
    return 0
  end
  local prefix = string.format("%dx%d@", mon.width, mon.height)
  for i, opt in ipairs(options) do
    if string.sub(opt, 1, #prefix) == prefix and (mon.refreshRate or 0) > 0 then
      local rate = tonumber(string.sub(opt, #prefix + 1))
      if rate ~= nil and math.abs(rate - mon.refreshRate) < 0.5 then
        return i - 1
      end
    end
  end
  return 0
end

function codec.logicalSize(mon)
  local scale = tonumber(mon and mon.scale) or 1
  if scale <= 0 then
    scale = 1
  end
  local w = tonumber(mon and mon.width) or 0
  local h = tonumber(mon and mon.height) or 0
  local transform = math.floor(tonumber(mon and mon.transform) or 0)
  if transform % 2 == 1 then
    w, h = h, w
  end
  return math.floor(w / scale + 0.5), math.floor(h / scale + 0.5)
end

function codec.parseInteger(raw: any)
  if type(raw) == "number" then
    if raw % 1 == 0 then
      return raw
    end
    return nil
  elseif type(raw) == "string" then
    local trimmed = string.match(raw, "^%s*(%-?%d+)%s*$")
    if trimmed == nil then
      return nil
    end
    return tonumber(trimmed)
  end
  return nil
end

local function validModeString(mode)
  if type(mode) ~= "string" then
    return false
  end
  if MODE_PRESET_SET[mode] then
    return true
  end
  local w, h, hz = string.match(mode, "^(%d+)x(%d+)@([%d%.]+)$")
  return w ~= nil and h ~= nil and tonumber(hz) ~= nil
end

local function validPositionString(pos)
  if type(pos) ~= "string" then
    return false
  end
  if PRESET_SET[pos] then
    return true
  end
  local x, y = string.match(pos, "^(%-?%d+)x(%-?%d+)$")
  return x ~= nil and y ~= nil
end

local function validIntRange(v, minVal, maxVal)
  return type(v) == "number" and v % 1 == 0 and v >= minVal and v <= maxVal
end

-- Build an `hl.monitor({...})` Lua snippet from a normalized spec table.
-- Returns snippet string, or nil when validation fails.
function codec.buildSnippet(spec)
  if type(spec) ~= "table" or not codec.outputNameSafe(spec.output) then
    return nil
  end
  if spec.disabled then
    return string.format('hl.monitor({ output = "%s", disabled = true })', spec.output)
  end
  local mirror = spec.mirror or ""
  if mirror ~= "" then
    if not codec.outputNameSafe(mirror) or mirror == spec.output then
      return nil
    end
    return string.format('hl.monitor({ output = "%s", mirror = "%s", disabled = false })', spec.output, mirror)
  end
  local mode = spec.mode or "preferred"
  local pos = spec.position or "auto"
  if not validModeString(mode) or not validPositionString(pos) then
    return nil
  end
  local scaleStr = codec.formatScale(spec.scale or 1)
  local parts = {
    string.format('output = "%s"', spec.output),
    string.format('mode = "%s"', mode),
    string.format('position = "%s"', pos),
    string.format('scale = %s', scaleStr),
    'mirror = ""',
    'disabled = false',
  }
  if spec.transform ~= nil then
    local tr = tonumber(spec.transform)
    if not validIntRange(tr, 0, 7) then
      return nil
    end
    table.insert(parts, string.format("transform = %d", tr))
  end
  if spec.vrr ~= nil then
    local vrr = tonumber(spec.vrr)
    if not validIntRange(vrr, -1, 3) then
      return nil
    end
    table.insert(parts, string.format("vrr = %d", vrr))
  end
  return "hl.monitor({ " .. table.concat(parts, ", ") .. " })"
end

function codec.buildSnippetFromMonitor(mon, priorTarget)
  if mon.disabled then
    return codec.buildSnippet({ output = mon.name, disabled = true })
  end
  if mon.mirroredFrom ~= nil and mon.mirroredFrom ~= "" then
    return codec.buildSnippet({ output = mon.name, mirror = mon.mirroredFrom })
  end
  local vrr = nil
  if mon.vrrCapable ~= false then
    vrr = -1
    local sameIdentity = priorTarget ~= nil
      and (priorTarget.identity == nil or priorTarget.identity == mon.identity)
    if sameIdentity and priorTarget.vrr ~= nil then
      local pv = priorTarget.vrr
      local conflicts = (pv == 0 and mon.vrr == true) or (pv == 1 and mon.vrr ~= true)
      if not conflicts then
        vrr = pv
      elseif mon.vrr == true then
        vrr = 1
      end
    elseif mon.vrr == true then
      vrr = 1
    end
  end
  return codec.buildSnippet({
    output = mon.name,
    mode = codec.resolveMode(mon),
    position = string.format("%dx%d", mon.x or 0, mon.y or 0),
    scale = mon.scale or 1,
    transform = mon.transform or 0,
    vrr = vrr,
  })
end

-- Strictly parse only the `hl.monitor({ ... })` forms emitted by this plugin.
function codec.parseSnippet(snippet)
  if type(snippet) ~= "string" then
    return nil
  end
  local inner = string.match(snippet, "^hl%.monitor%({ (.+) }%)$")
  if not inner then
    return nil
  end
  local fields = {}
  local pos = 1
  while pos <= #inner do
    local comma = string.find(inner, ", ", pos, true)
    local chunk = comma and string.sub(inner, pos, comma - 1) or string.sub(inner, pos)
    local key, val = string.match(chunk, "^([%a_]+) = (.+)$")
    if not key or fields[key] ~= nil then
      return nil
    end
    fields[key] = val
    if not comma then
      break
    end
    pos = comma + 2
  end

  local output = fields.output and string.match(fields.output, '^"([^"]*)"$')
  if not codec.outputNameSafe(output) then
    return nil
  end

  if fields.disabled == "true" then
    for k in pairs(fields) do
      if k ~= "output" and k ~= "disabled" then
        return nil
      end
    end
    return { output = output, disabled = true }
  end

  local mirrorVal = fields.mirror and string.match(fields.mirror, '^"([^"]*)"$')
  if mirrorVal ~= nil and mirrorVal ~= "" then
    for k in pairs(fields) do
      if k ~= "output" and k ~= "mirror" and k ~= "disabled" then
        return nil
      end
    end
    if fields.disabled ~= nil and fields.disabled ~= "false" then
      return nil
    end
    if not codec.outputNameSafe(mirrorVal) or mirrorVal == output then
      return nil
    end
    return { output = output, disabled = false, mirror = mirrorVal }
  end

  if fields.disabled ~= "false" or mirrorVal ~= "" then
    return nil
  end
  local mode = fields.mode and string.match(fields.mode, '^"([^"]*)"$')
  local position = fields.position and string.match(fields.position, '^"([^"]*)"$')
  local scale = fields.scale and tonumber(fields.scale)
  if not validModeString(mode) or not validPositionString(position) or scale == nil or scale <= 0 then
    return nil
  end

  local transform = nil
  if fields.transform ~= nil then
    transform = tonumber(fields.transform)
    if not validIntRange(transform, 0, 7) then
      return nil
    end
  end

  local vrr = nil
  if fields.vrr ~= nil then
    vrr = tonumber(fields.vrr)
    if not validIntRange(vrr, -1, 3) then
      return nil
    end
  end

  for k in pairs(fields) do
    if k ~= "output" and k ~= "mode" and k ~= "position" and k ~= "scale"
        and k ~= "mirror" and k ~= "disabled" and k ~= "transform" and k ~= "vrr" then
      return nil
    end
  end

  return {
    output = output,
    disabled = false,
    mode = mode,
    position = position,
    scale = scale,
    transform = transform,
    vrr = vrr,
  }
end

function codec.configLine(snippet)
  local parsed = codec.parseSnippet(snippet)
  if parsed and parsed.mirror then
    return string.format('if hl.get_monitor("%s") then %s end', parsed.mirror, snippet)
  end
  return snippet
end

function codec.orderRules(rules)
  local plain, mirrors = {}, {}
  for _, rule in ipairs(rules or {}) do
    local parsed = type(rule) == "table" and codec.parseSnippet(rule.snippet) or nil
    if parsed and parsed.mirror then
      table.insert(mirrors, rule)
    else
      table.insert(plain, rule)
    end
  end
  local ordered = {}
  for _, rule in ipairs(plain) do
    table.insert(ordered, rule)
  end
  for _, rule in ipairs(mirrors) do
    table.insert(ordered, rule)
  end
  return ordered
end

function codec.targetFor(rule, byName)
  local mon = byName[rule.name]
  if not codec.identifiable(mon) then
    return nil
  end
  local parsed = codec.parseSnippet(rule.snippet)
  if not parsed or parsed.output ~= rule.name then
    return nil
  end
  local canonical = codec.buildSnippet(parsed) or rule.snippet
  local target = {
    name = parsed.output,
    identity = mon.identity,
    snippet = canonical,
    drift = 0,
    attempts = 0,
  }
  if parsed.disabled then
    target.disabled = true
    return target
  end
  if parsed.mirror then
    local source = byName[parsed.mirror]
    if not codec.identifiable(source) then
      return nil
    end
    target.mirror = parsed.mirror
    target.sourceIdentity = source.identity
    return target
  end
  local w, h, hz = string.match(parsed.mode, "^(%d+)x(%d+)@([%d%.]+)$")
  local x, y = string.match(parsed.position, "^(%-?%d+)x(%-?%d+)$")
  target.width = tonumber(w)
  target.height = tonumber(h)
  target.rate = tonumber(hz)
  target.x = tonumber(x)
  target.y = tonumber(y)
  target.positionPreset = PRESET_SET[parsed.position] and parsed.position or "custom"
  target.scale = parsed.scale
  target.transform = parsed.transform
  target.vrr = parsed.vrr
  return target
end

function codec.describeMismatch(target, mon)
  if target.disabled then
    if mon.disabled == true then
      return nil
    end
    return "disabled (wanted true, live false)"
  end
  if mon.disabled then
    return "disabled (wanted false, live true)"
  end
  if mon.mirroredFrom ~= target.mirror then
    return string.format("mirror (wanted %s, live %s)", target.mirror or "none", mon.mirroredFrom or "none")
  end
  if target.mirror ~= nil then
    return nil
  end
  if not ((mon.width or 0) > 0 and (mon.height or 0) > 0 and (mon.refreshRate or 0) > 0) then
    return "mode (no active mode)"
  end
  local reasons = {}
  if target.width ~= nil and (mon.width ~= target.width or mon.height ~= target.height
      or math.abs(mon.refreshRate - target.rate) >= 0.5) then
    table.insert(reasons, string.format(
      "mode (wanted %dx%d@%.2f, live %dx%d@%.2f)",
      target.width,
      target.height,
      target.rate or 0,
      mon.width or 0,
      mon.height or 0,
      mon.refreshRate or 0
    ))
  end
  if math.abs((mon.scale or 1) - target.scale) >= 0.005 then
    table.insert(reasons, string.format(
      "scale (wanted %s, live %s)",
      codec.formatScale(target.scale),
      codec.formatScale(mon.scale or 1)
    ))
  end
  if target.x ~= nil and (mon.x ~= target.x or mon.y ~= target.y) then
    table.insert(reasons, string.format(
      "position (wanted %dx%d, live %dx%d)",
      target.x,
      target.y,
      mon.x or 0,
      mon.y or 0
    ))
  end
  if target.transform ~= nil and (mon.transform or 0) ~= target.transform then
    table.insert(reasons, string.format("transform (wanted %d, live %d)", target.transform, mon.transform or 0))
  end
  -- hyprctl reports runtime active VRR state (boolean), so mode 2/3
  -- (fullscreen-only) appears false on the desktop and cannot be refuted here.
  if target.vrr == 0 and mon.vrr == true then
    table.insert(reasons, "vrr (wanted off, live on)")
  elseif target.vrr == 1 and mon.vrr ~= true then
    table.insert(reasons, "vrr (wanted on, live off)")
  end
  if #reasons > 0 then
    return table.concat(reasons, ", ")
  end
  return nil
end

function codec.matches(target, mon)
  return codec.describeMismatch(target, mon) == nil
end

function codec.matchesSnippet(snippet, mon)
  local parsed = codec.parseSnippet(snippet)
  if not parsed or not mon or parsed.output ~= mon.name then
    return false
  end
  if parsed.disabled then
    return codec.matches({ disabled = true }, mon)
  end
  if parsed.mirror then
    return codec.matches({ mirror = parsed.mirror }, mon)
  end
  local w, h, hz = string.match(parsed.mode, "^(%d+)x(%d+)@([%d%.]+)$")
  local x, y = string.match(parsed.position, "^(%-?%d+)x(%-?%d+)$")
  return codec.matches({
    width = tonumber(w),
    height = tonumber(h),
    rate = tonumber(hz),
    x = tonumber(x),
    y = tonumber(y),
    scale = parsed.scale,
    transform = parsed.transform,
    vrr = parsed.vrr,
  }, mon)
end

-- Hyprland separates `--batch` JSON arrays with a blank line; avoid `%s+`
-- because descriptions containing `] [` would split inside a JSON string.
function codec.splitBatchJson(stdout)
  if type(stdout) ~= "string" then
    return nil, nil
  end
  return string.match(stdout, "^(%s*%[.-%])\r?\n%s*\r?\n(%[.*%])%s*$")
end

function codec.initDraft(mon)
  local opts = codec.modeOptions(mon)
  local posIdx = 5
  local cx, cy = tostring(mon.x or 0), tostring(mon.y or 0)
  if type(mon.positionPreset) == "string" and PRESET_SET[mon.positionPreset] then
    for i, preset in ipairs(codec.POS_PRESETS) do
      if preset == mon.positionPreset then
        posIdx = i - 1
        break
      end
    end
  end
  local vrr = -1
  if mon.vrrMode ~= nil then
    vrr = mon.vrrMode
  elseif mon.vrr == true then
    vrr = 1
  end
  return {
    modeIdx = codec.resolveModeIndex(mon, opts),
    scale = codec.roundScale(mon.scale or 1),
    posIdx = posIdx,
    customX = cx,
    customY = cy,
    enabled = not mon.disabled,
    mirror = mon.mirroredFrom or "",
    transform = mon.transform or 0,
    vrr = vrr,
  }
end

function codec.draftDiffers(mon, draft)
  if not mon or not draft then
    return false
  end
  local base = codec.initDraft(mon)
  return draft.modeIdx ~= base.modeIdx
    or math.abs((tonumber(draft.scale) or 1) - base.scale) >= 0.005
    or draft.posIdx ~= base.posIdx
    or (draft.posIdx == 5 and (tostring(draft.customX) ~= base.customX or tostring(draft.customY) ~= base.customY))
    or draft.enabled ~= base.enabled
    or (draft.mirror or "") ~= base.mirror
    or (draft.transform or 0) ~= base.transform
    or (draft.vrr or -1) ~= base.vrr
end

-- Build a single monitor's rule spec from draft, checking custom position syntax,
-- scale divisibility (unless disabled), and mirror target validity against
-- `draftsByName` (intended post-apply state).
function codec.draftToSnippet(mon, draft, draftsByName, opts)
  if not codec.outputNameSafe(mon.name) then
    return nil, "err_bad_name"
  end
  if not draft.enabled then
    return codec.buildSnippet({ output = mon.name, disabled = true }), nil
  end
  local mirror = draft.mirror or ""
  if mirror ~= "" then
    if not codec.outputNameSafe(mirror) or mirror == mon.name then
      return nil, "err_bad_name"
    end
    local targetDraft = draftsByName and draftsByName[mirror]
    if not targetDraft or not targetDraft.enabled or (targetDraft.mirror or "") ~= "" then
      return nil, "warn_mirror_target", mirror
    end
    return codec.buildSnippet({ output = mon.name, mirror = mirror }), nil
  end

  local modeOpts = codec.modeOptions(mon)
  local mode = modeOpts[(draft.modeIdx or 0) + 1] or "preferred"
  local pos = codec.POS_PRESETS[(draft.posIdx or 0) + 1] or "auto"
  if pos == "custom" then
    local x = codec.parseInteger(draft.customX)
    local y = codec.parseInteger(draft.customY)
    if x == nil or y == nil then
      return nil, "err_invalid_position"
    end
    pos = string.format("%dx%d", x, y)
  end

  local scale = codec.roundScale(draft.scale)
  if not (opts and opts.disableScaleChecks) then
    local mw, mh = codec.draftModeDimensions(mon, draft)
    if not codec.validScaleForResolution(mw, mh, scale) then
      local valid = codec.validScalesForResolution(mw, mh)
      return nil, "err_invalid_scale", {
        name = mon.name,
        scale = codec.formatScale(scale),
        width = tostring(mw),
        height = tostring(mh),
        valid = #valid > 0 and table.concat(valid, ", ") or "1",
      }
    end
  end

  local vrr = draft.vrr
  if mon.vrrCapable == false then
    vrr = nil
  end
  local snippet = codec.buildSnippet({
    output = mon.name,
    mode = mode,
    position = pos,
    scale = scale,
    transform = draft.transform or 0,
    vrr = vrr,
  })
  if not snippet then
    return nil, "err_unsafe_rule"
  end
  return snippet, nil
end

-- Build ordered { plain..., mirrors... } list for apply_all.
-- Returns snippets, warnings (array of target names), error (or nil).
function codec.validateDrafts(monitors, drafts, opts)
  local plain, mirrors = {}, {}
  local skippedMirrors = {}
  for _, mon in ipairs(monitors) do
    local draft = drafts[mon.name]
    if draft ~= nil then
      local snippet, errKey, detail = codec.draftToSnippet(mon, draft, drafts, opts)
      if snippet == nil then
        if errKey == "warn_mirror_target" then
          table.insert(skippedMirrors, detail or mon.name)
        else
          return nil, skippedMirrors, { key = errKey, name = mon.name, detail = detail }
        end
      elseif draft.enabled and (draft.mirror or "") ~= "" then
        table.insert(mirrors, { name = mon.name, snippet = snippet })
      else
        table.insert(plain, { name = mon.name, snippet = snippet })
      end
    end
  end
  local snippets = {}
  for _, rule in ipairs(plain) do
    table.insert(snippets, rule)
  end
  for _, rule in ipairs(mirrors) do
    table.insert(snippets, rule)
  end
  return snippets, skippedMirrors, nil
end

return codec
