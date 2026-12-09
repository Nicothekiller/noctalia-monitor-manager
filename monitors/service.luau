--!nonstrict
-- nic/monitors service - owns Hyprland monitor/workspace state.
--
-- Publishes (via noctalia.state):
--   monitors.list       array of { name, focused, disabled, width, height,
--                         refreshRate, x, y, scale, modes[], mirroredFrom }
--                         (`mirroredFrom` is the source output name or nil;
--                         hyprctl reports it as `mirrorOf`, which is "none"
--                         or a monitor *id* string, resolved via the id field.)
--   monitors.workspaces array of { id, name, monitor }
--   monitors.error      string or nil
-- Consumes:
--   monitors.cmd        { op = "apply", name, snippet }
--                       { op = "apply_all", snippets = { { name, snippet } } }
--                       { op = "revert" }
--                       { op = "move", ws, monitor }
--   monitors.status     last action result for the panel to display
--   monitors.resync     output names whose drafts need a post-write refresh
-- IPC (target `all`): refresh | revert | move "<wsId> <monitor>"
--
-- Runtime-only by design: applies with `hyprctl eval 'hl.monitor({...})'`
-- (the Lua config provider rejects `hyprctl keyword`), never writes config
-- files. A snapshot of pre-apply snippets supports Revert.

local pollMs = noctalia.getConfig("poll_ms")
if type(pollMs) ~= "number" then
  pollMs = 2000
end
noctalia.setUpdateInterval(pollMs)

local lastMonitors = {}
local snapshot = nil -- array of { name, rule } or nil
local desired = {} -- verified rules by connector, guarded by display identity
local writing = false
local reading = false
local readGeneration = 0
local topologyGeneration = 0
local reconcile

local function setStatus(msg)
  noctalia.state.set("monitors.status", msg)
end

local function setError(msg)
  noctalia.state.set("monitors.error", msg)
end

-- Snapshot/extend mode: resolve the live float geometry against the
-- reported availableModes (same 0.5 Hz tolerance the panel uses), because
-- raw floats like 120.003 rarely reproduce an exact mode string and a
-- non-existent mode would fail the revert apply.
local function resolveMode(mon)
  if (mon.width or 0) <= 0 or (mon.height or 0) <= 0 then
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

local function buildSnippetFromState(mon)
  if mon.disabled then
    return string.format('hl.monitor({ output = "%s", disabled = true })', mon.name)
  end
  if mon.mirroredFrom ~= nil and mon.mirroredFrom ~= "" then
    return string.format('hl.monitor({ output = "%s", mirror = "%s" })', mon.name, mon.mirroredFrom)
  end
  local mode = resolveMode(mon)
  -- Always send disabled = false: re-enabling a previously disabled output
  -- requires it explicitly, omitting the field is not enough.
  -- Always send mirror = "": a plain rule without the mirror field does NOT
  -- clear an active mirror (verified live), only mirror = "" unmirrors.
  return string.format(
    'hl.monitor({ output = "%s", mode = "%s", position = "%dx%d", scale = %s, mirror = "", disabled = false })',
    mon.name,
    mode,
    mon.x,
    mon.y,
    tostring(mon.scale)
  )
end

local function takeSnapshot()
  if snapshot ~= nil then
    return
  end
  snapshot = {}
  for _, mon in ipairs(lastMonitors) do
    table.insert(snapshot, { name = mon.name, snippet = buildSnippetFromState(mon) })
  end
end

local function fetchWorkspaces()
  local accepted = noctalia.runAsync("hyprctl workspaces -j", function(res)
    if res.exitCode ~= 0 then
      setError("hyprctl workspaces failed: " .. (res.stderr or ""))
      return
    end
    local data, err = noctalia.json.decode(res.stdout)
    if data == nil then
      setError("workspaces parse failed: " .. (err or "?"))
      return
    end
    local ws = {}
    for _, w in ipairs(data) do
      if type(w.id) == "number" then
        table.insert(ws, { id = w.id, name = w.name or tostring(w.id), monitor = w.monitor or "" })
      end
    end
    noctalia.state.set("monitors.workspaces", ws)
    setError(nil)
  end)
  if not accepted then
    setError(noctalia.tr("err_no_hyprctl"))
  end
end

local function fetch(done, checkForDrift)
  if done == nil and (reading or writing) then
    return
  end
  readGeneration += 1
  local generation = readGeneration
  local topology = topologyGeneration
  reading = true
  local function finish(ok)
    reading = false
    if done ~= nil then
      done(ok)
    elseif ok and checkForDrift and topology == topologyGeneration then
      reconcile()
    end
  end
  local accepted = noctalia.runAsync("hyprctl monitors all -j", function(res)
    if generation ~= readGeneration then
      return
    end
    if res.exitCode ~= 0 then
      setError("hyprctl monitors failed: " .. (res.stderr or ""))
      finish(false)
      return
    end
    local data, err = noctalia.json.decode(res.stdout)
    if data == nil then
      setError("monitors parse failed: " .. (err or "?"))
      finish(false)
      return
    end
    local list = {}
    -- mirrorOf is "none" or a monitor id string: resolve ids to names first.
    local idToName = {}
    for _, m in ipairs(data) do
      if type(m.name) == "string" and m.id ~= nil then
        idToName[tostring(m.id)] = m.name
      end
    end
    for _, m in ipairs(data) do
      if type(m.name) == "string" then
        local modes = {}
        if type(m.availableModes) == "table" then
          for _, mode in ipairs(m.availableModes) do
            if type(mode) == "string" then
              -- hyprctl reports e.g. "1920x1080@60.00Hz"; rules take no Hz.
              -- (parens: gsub returns 2 values, insert must see 1).
              table.insert(modes, (string.gsub(mode, "Hz$", "")))
            end
          end
        end
        table.insert(list, {
          name = m.name,
          identity = table.concat({ m.make or "", m.model or "", m.serial or "", m.description or "" }, "\n"),
          focused = m.focused == true,
          disabled = m.disabled == true,
          width = m.width or 0,
          height = m.height or 0,
          refreshRate = m.refreshRate or 0,
          x = m.x or 0,
          y = m.y or 0,
          scale = m.scale or 1,
          modes = modes,
          mirroredFrom = idToName[tostring(m.mirrorOf)],
        })
      end
    end
    lastMonitors = list
    noctalia.state.set("monitors.list", list)
    fetchWorkspaces()
    finish(true)
  end)
  if not accepted then
    setError(noctalia.tr("err_no_hyprctl"))
    finish(false)
  end
end

-- Applies under the Lua config provider via `hyprctl eval` (`keyword` only
-- works with the legacy hyprlang parser). Snippet fields are constrained-safe
-- (connector names, WxH@rate, XxY, numbers); the argv form of runAsync
-- (plugin_api 24) would remove even the theoretical quoting risk.
-- Defense in depth for the `hyprctl eval '<snippet>'` shell composition:
-- our snippets are built from fixed templates + validated names/numbers,
-- but reject anything with shell-active or control characters outright so
-- no path (apply, apply-all, snapshot revert) can ever execute surprises.
local function snippetSafe(s)
  return type(s) == "string" and string.find(s, "['\n\r`$\\]") == nil
end

local function applyOne(snippet, cb)
  if not snippetSafe(snippet) then
    cb(false, "unsafe snippet rejected")
    return
  end
  local accepted = noctalia.runAsync("hyprctl eval '" .. snippet .. "'", function(res)
    if res.exitCode ~= 0 then
      local detail = res.stderr or ""
      if res.stdout ~= nil and res.stdout ~= "" then
        detail = detail .. " " .. res.stdout
      end
      cb(false, detail)
    else
      cb(true, nil)
    end
  end)
  if not accepted then
    cb(false, noctalia.tr("err_no_hyprctl"))
  end
end

local function applyRules(rules, done)
  local function next(i)
    if i > #rules then
      done(true, nil, i - 1)
      return
    end
    applyOne(rules[i].snippet, function(ok, err)
      if ok then
        next(i + 1)
      else
        done(false, err, i - 1)
      end
    end)
  end
  next(1)
end

local function monitorsByName()
  local byName = {}
  for _, mon in ipairs(lastMonitors) do
    byName[mon.name] = mon
  end
  return byName
end

local function identifiable(mon)
  return mon ~= nil and mon.identity ~= "\n\n\n"
end

-- Decode only the rule forms generated by the panel. Compare the requested
-- fields with a fresh read before keeping a rule for automatic replay.
local function targetFor(rule, byName)
  local mon = byName[rule.name]
  if not identifiable(mon) then
    return nil
  end
  local snippet = rule.snippet
  local name, rest = string.match(snippet, '^hl%.monitor%({ output = "([%w%-%._/]+)", (.+) }%)$')
  if name ~= rule.name then
    return nil
  end
  local target = { name = name, identity = mon.identity, snippet = snippet, drift = 0, attempts = 0 }
  if rest == "disabled = true" then
    target.disabled = true
    return target
  end
  local mirror = string.match(rest, '^mirror = "([%w%-%._/]+)"$')
  if mirror ~= nil then
    local source = byName[mirror]
    if not identifiable(source) then
      return nil
    end
    target.mirror = mirror
    target.sourceIdentity = source.identity
    return target
  end
  local mode, pos, scale = string.match(rest, '^mode = "([%w@%.]+)", position = "([%w%-]+)", scale = ([%d%.]+), mirror = "", disabled = false$')
  if mode == nil or tonumber(scale) == nil then
    return nil
  end
  local w, h, hz = string.match(mode, "^(%d+)x(%d+)@([%d%.]+)$")
  if (w ~= nil and tonumber(hz) == nil) or (w == nil and mode ~= "preferred" and mode ~= "highres" and mode ~= "highrr") then
    return nil
  end
  local x, y = string.match(pos, "^(%-?%d+)x(%-?%d+)$")
  target.width, target.height, target.rate = tonumber(w), tonumber(h), tonumber(hz)
  target.x, target.y, target.scale = tonumber(x), tonumber(y), tonumber(scale)
  -- Compare coordinates only for explicit positions. Automatic positions
  -- can move when the topology changes; the snippet retains the preset.
  return target
end

local function matches(target, mon)
  if target.disabled then
    return mon.disabled
  end
  if mon.disabled or mon.mirroredFrom ~= target.mirror then
    return false
  end
  if target.mirror ~= nil then
    return true
  end
  return mon.width > 0 and mon.height > 0 and mon.refreshRate > 0
    and (target.width == nil or (mon.width == target.width and mon.height == target.height
      and math.abs(mon.refreshRate - target.rate) < 0.5))
    and math.abs(mon.scale - target.scale) < 0.005
    and (target.x == nil or (mon.x == target.x and mon.y == target.y))
end

local function repairRule(target, mon, byName, enabledCount)
  if target.mirror ~= nil then
    local source = byName[target.mirror]
    if source == nil or source.identity ~= target.sourceIdentity or source.disabled then
      return nil, "restore_wait_source"
    end
    if mon.disabled then
      return string.format('hl.monitor({ output = "%s", mirror = "%s", disabled = false })', target.name, target.mirror)
    end
  elseif target.disabled then
    if mon.mirroredFrom == nil and enabledCount <= 1 then
      return nil, "restore_keep_one"
    end
  else
    local mode = resolveMode({
      width = target.width, height = target.height, refreshRate = target.rate, modes = mon.modes,
    })
    if mode == "preferred" then
      return nil, "restore_wait_mode"
    end
    return (string.gsub(target.snippet, 'mode = "[%w@%.]+"', 'mode = "' .. mode .. '"', 1))
  end
  return target.snippet
end

local function startWrite()
  writing = true
  readGeneration += 1 -- discard a poll that started before this write
  reading = false
  setError(nil)
end

reconcile = function()
  if next(desired) == nil then
    return
  end
  local byName = monitorsByName()
  local enabledCount = 0
  for _, mon in pairs(byName) do
    if not mon.disabled and mon.mirroredFrom == nil then
      enabledCount += 1
    end
  end
  local plain, mirror = nil, nil
  for name, target in pairs(desired) do
    local mon = byName[name]
    if mon == nil or mon.identity ~= target.identity then
      target.drift = 0
    elseif matches(target, mon) then
      target.drift = 0
      target.attempts = 0
      target.warning = nil
    elseif target.attempts < 2 then
      target.drift += 1
      if target.drift >= 2 then
        local snippet, reason = repairRule(target, mon, byName, enabledCount)
        if snippet == nil then
          if target.warning ~= reason then
            setStatus(noctalia.tr(reason, { name = name }))
            target.warning = reason
          end
        elseif target.mirror == nil then
          plain = { target = target, snippet = snippet }
        else
          mirror = { target = target, snippet = snippet }
        end
      end
    end
  end
  -- Repair one output at a time. Restore an extended source before a mirror.
  local repair = plain or mirror
  if repair == nil then
    return
  end
  local target = repair.target
  target.attempts += 1
  target.drift = 0
  startWrite()
  applyOne(repair.snippet, function(ok, err)
    fetch(function(readOk)
      writing = false
      local mon = readOk and monitorsByName()[target.name]
      if ok and mon and mon.identity == target.identity and matches(target, mon) then
        setStatus(noctalia.tr("status_restored", { name = target.name }))
      elseif target.attempts >= 2 then
        setStatus(noctalia.tr("status_restore_failed", { name = target.name }))
        if err ~= nil then
          setError(err)
        end
      end
    end)
  end)
end

local function applyManual(rules, label)
  if writing or #rules == 0 then
    return
  end
  local byName = monitorsByName()
  local targets = {}
  for i, rule in ipairs(rules) do
    if type(rule.name) == "string" and type(rule.snippet) == "string" then
      targets[i] = targetFor(rule, byName)
      desired[rule.name] = nil
    end
  end
  startWrite()
  takeSnapshot()
  applyRules(rules, function(ok, err, completed)
    fetch(function(readOk)
      writing = false
      local unverified = {}
      if readOk then
        local current = monitorsByName()
        for i = 1, completed do
          local rule = rules[i]
          local target = targets[i]
          local mon = current[rule.name]
          if not target or not mon or mon.identity ~= target.identity or not matches(target, mon) then
            table.insert(unverified, rule.name)
          else
            -- For presets, keep the actual selected mode so a later fallback
            -- to a different preferred mode does not become the new target.
            if not target.disabled and target.mirror == nil and target.width == nil then
              target.width, target.height, target.rate = mon.width, mon.height, mon.refreshRate
            end
            desired[rule.name] = target
          end
        end
        local names = {}
        for i = 1, completed do
          table.insert(names, rules[i].name)
        end
        noctalia.state.set("monitors.resync", names)
        noctalia.state.set("monitors.resync", nil)
      end
      if not ok then
        setStatus(noctalia.tr("status_apply_failed"))
        setError("apply failed: " .. (err or ""))
      elseif not readOk or #unverified > 0 then
        setStatus(noctalia.tr("status_apply_unverified", { name = #unverified > 0 and table.concat(unverified, ", ") or label }))
      else
        setStatus(noctalia.tr("status_applied", { name = label }))
      end
    end)
  end)
end

local function revert()
  if writing then
    return
  end
  if snapshot == nil or #snapshot == 0 then
    setStatus(noctalia.tr("status_nothing_to_revert"))
    return
  end
  local rules = snapshot
  snapshot = nil
  -- Revert opts the affected outputs out of automatic replay until the next Apply.
  for _, rule in ipairs(rules) do
    desired[rule.name] = nil
  end
  startWrite()
  applyRules(rules, function(ok, err, completed)
    fetch(function(readOk)
      writing = false
      if readOk then
        local names = {}
        for i = 1, completed do
          table.insert(names, rules[i].name)
        end
        noctalia.state.set("monitors.resync", names)
        noctalia.state.set("monitors.resync", nil)
      end
      if ok then
        setStatus(noctalia.tr("status_reverted"))
      else
        setError("revert failed: " .. (err or ""))
      end
    end)
  end)
end

local function moveWorkspace(ws, monitor)
  local id = tonumber(ws)
  if id == nil or monitor == nil or monitor == "" then
    return
  end
  if string.find(monitor, "^[%w%-%._/]+$") == nil then
    setError("move failed: invalid monitor name")
    return
  end
  local cmd = string.format('hyprctl dispatch \'hl.dsp.workspace.move({ workspace = %d, monitor = "%s" })\'', id, monitor)
  noctalia.runAsync(cmd, function(res)
    if res.exitCode ~= 0 then
      setError("move failed: " .. (res.stderr or ""))
    else
      setStatus(noctalia.tr("status_moved", { ws = tostring(id), monitor = monitor }))
      fetch()
    end
  end)
end

noctalia.state.watch("monitors.cmd", function(cmd)
  if type(cmd) ~= "table" then
    return
  end
  -- Clear first so a handler crash can't replay the command.
  noctalia.state.set("monitors.cmd", nil)
  if cmd.op == "apply" and type(cmd.name) == "string" and type(cmd.snippet) == "string" then
    applyManual({ { name = cmd.name, snippet = cmd.snippet } }, cmd.name)
  elseif cmd.op == "apply_all" and type(cmd.snippets) == "table" then
    applyManual(cmd.snippets, "all")
  elseif cmd.op == "revert" then
    revert()
  elseif cmd.op == "move" then
    moveWorkspace(cmd.ws, cmd.monitor)
  elseif cmd.op == "refresh" then
    fetch()
  end
end)

function onOutputsChanged()
  snapshot = nil
  topologyGeneration += 1
  for _, target in pairs(desired) do
    target.drift = 0
  end
  fetch()
end

function onConfigChanged()
  local ms = noctalia.getConfig("poll_ms")
  if type(ms) == "number" then
    noctalia.setUpdateInterval(ms)
  end
end

function onIpc(event, payload)
  if event == "refresh" then
    fetch()
  elseif event == "revert" then
    revert()
  elseif event == "move" then
    local clean = string.gsub(payload or "", "^%s*(.-)%s*$", "%1")
    local ws, mon = string.match(clean, "^(%S+)%s+(.+)$")
    if ws ~= nil and mon ~= nil and mon ~= "" then
      moveWorkspace(ws, mon)
    end
  end
end

function update()
  fetch(nil, true)
end

fetch()
