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
local rememberWorkspaces
local lastWorkspaces = {}
local workspaceDirty = true
local workspaceElapsed = 0
local workspaceGeneration = 0
local workspaceFallbackMs = 15000

local function setStatus(msg)
  noctalia.state.set("monitors.status", msg)
end

local function setError(msg)
  noctalia.state.set("monitors.error", msg)
end

local function commandError(command, result)
  local detail = (result.stderr or "") .. " " .. (result.stdout or "")
  detail = string.match(string.gsub(detail, "%s+", " "), "^%s*(.-)%s*$") or ""
  if #detail > 240 then
    -- Back up to a UTF-8 character boundary before cutting the output.
    local cut = 241
    while cut > 1 and bit32.band(string.byte(detail, cut), 0xc0) == 0x80 do
      cut -= 1
    end
    detail = string.sub(detail, 1, cut - 1) .. "..."
  end
  return noctalia.tr("err_command_exit", { command = command, code = tostring(result.exitCode) })
    .. (detail ~= "" and ": " .. detail or "")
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

local function fetchWorkspaces(done)
  workspaceDirty = false
  workspaceElapsed = 0
  workspaceGeneration += 1
  local generation, topology, displayRead = workspaceGeneration, topologyGeneration, readGeneration
  local function fail(message)
    setError(message)
    if done then done(nil) end
  end
  local accepted = noctalia.runAsync("hyprctl workspaces -j", function(res)
    if generation ~= workspaceGeneration or topology ~= topologyGeneration or displayRead ~= readGeneration then
      workspaceDirty = true
      if done then done(nil) end
      return
    end
    if res.exitCode ~= 0 then
      fail(commandError("hyprctl workspaces", res))
      return
    end
    local data, err = noctalia.json.decode(res.stdout)
    if data == nil then
      fail("workspaces parse failed: " .. (err or "?"))
      return
    end
    local ws = {}
    for _, w in ipairs(data) do
      if type(w.id) == "number" then
        table.insert(ws, { id = w.id, name = w.name or tostring(w.id), monitor = w.monitor or "" })
      end
    end
    local changed = #ws ~= #lastWorkspaces
    for i, w in ipairs(ws) do
      local old = lastWorkspaces[i]
      if changed or w.id ~= old.id or w.name ~= old.name or w.monitor ~= old.monitor then
        changed = true
        break
      end
    end
    if changed then
      lastWorkspaces = ws
      noctalia.state.set("monitors.workspaces", ws)
    end
    if done then
      done(ws)
    elseif not writing then
      rememberWorkspaces(ws)
    end
  end)
  if not accepted then
    fail(noctalia.tr("err_no_hyprctl"))
  end
end

local function fetch(done, checkForDrift, refreshWorkspaces)
  if done == nil and (reading or writing) then
    return
  end
  readGeneration += 1
  local generation = readGeneration
  local topology = topologyGeneration
  reading = true
  local function finish(ok, err)
    reading = false
    if err ~= nil then
      setError(err)
    end
    if done ~= nil then
      done(ok, err)
    elseif ok and checkForDrift and topology == topologyGeneration then
      reconcile()
    end
  end
  local accepted = noctalia.runAsync("hyprctl monitors all -j", function(res)
    if generation ~= readGeneration then
      return
    end
    if res.exitCode ~= 0 then
      finish(false, commandError("hyprctl monitors", res))
      return
    end
    local data, err = noctalia.json.decode(res.stdout)
    if data == nil then
      finish(false, "monitors parse failed: " .. (err or "?"))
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
          activeWorkspace = type(m.activeWorkspace) == "table" and m.activeWorkspace.id or nil,
        })
      end
    end
    lastMonitors = list
    noctalia.state.set("monitors.list", list)
    if refreshWorkspaces and not writing then
      fetchWorkspaces()
    end
    finish(true)
  end)
  if not accepted then
    finish(false, noctalia.tr("err_no_hyprctl"))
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
    cb(false, noctalia.tr("err_unsafe_rule"))
    return
  end
  local accepted = noctalia.runAsync("hyprctl eval '" .. snippet .. "'", function(res)
    if res.exitCode ~= 0 then
      cb(false, commandError("hyprctl eval", res))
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

-- Keep the last placement observed while the intended extended state was live.
-- A mirrored or missing output may already have lost its workspaces.
rememberWorkspaces = function(workspaces)
  local byName = monitorsByName()
  -- Do not treat workspaces displaced onto another tracked output as its own.
  for name, target in pairs(desired) do
    if not target.disabled and target.mirror == nil then
      local mon = byName[name]
      if not mon or mon.identity ~= target.identity or mon.disabled or mon.mirroredFrom ~= nil then
        return
      end
    end
  end
  for name, target in pairs(desired) do
    local mon = byName[name]
    if not target.disabled and target.mirror == nil and mon and mon.identity == target.identity and matches(target, mon) then
      local assigned = {}
      for _, ws in ipairs(workspaces) do
        if ws.monitor == name and ws.id > 0 and ws.id % 1 == 0 then
          assigned[ws.id] = ws.name
        end
      end
      target.workspaces = assigned
      target.activeWorkspace = mon.activeWorkspace
    end
  end
end

local function dispatchWorkspaceMove(id, monitor, cb)
  local cmd = string.format('hyprctl dispatch \'hl.dsp.workspace.move({ workspace = %d, monitor = "%s" })\'', id, monitor)
  if not noctalia.runAsync(cmd, function(res)
    if res.exitCode == 0 then
      cb(true, nil)
    else
      cb(false, commandError("hyprctl dispatch", res))
    end
  end) then
    cb(false, noctalia.tr("err_no_hyprctl"))
  end
end

-- Move only existing numbered workspaces after a verified return to extend.
-- Do not create workspaces or enforce their placement on later polls.
local function restoreWorkspaces(target, current, done)
  local topology = topologyGeneration
  fetchWorkspaces(function(workspaces)
    local moves = {}
    local active
    for _, ws in ipairs(workspaces or {}) do
      if target.workspaces[ws.id] == ws.name then
        if ws.id == target.activeWorkspace then
          if ws.monitor ~= target.name or current.activeWorkspace ~= ws.id then
            active = ws.id
          end
        elseif ws.monitor ~= target.name then
          table.insert(moves, ws.id)
        end
      end
    end
    local function moveNext(i)
      if topology ~= topologyGeneration then
        done()
        return
      end
      if moves[i] == nil then
        if active == nil then
          done()
          return
        end
        -- The Lua method moves and shows the workspace without focusing the
        -- output. Recheck existence inside Hyprland so it cannot create one.
        local cmd = string.format(
          'hyprctl eval \'local m = hl.get_monitor("%s"); local w = hl.get_workspace(%d); if m and w then if m.set_workspace then m:set_workspace(w) else hl.dispatch(hl.dsp.workspace.move({ workspace = w.id, monitor = m.name })) end end\'',
          target.name, active
        )
        workspaceDirty = true
        if not noctalia.runAsync(cmd, function(res)
          if res.exitCode ~= 0 then
            setError(noctalia.tr("err_workspace_show", { ws = tostring(active), name = target.name,
              detail = commandError("hyprctl eval", res) }))
          end
          done()
        end) then
          setError(noctalia.tr("err_workspace_show", { ws = tostring(active), name = target.name,
            detail = noctalia.tr("err_no_hyprctl") }))
          done()
        end
        return
      end
      dispatchWorkspaceMove(moves[i], target.name, function(ok, err)
        if not ok then
          setError(noctalia.tr("err_workspace_move", { ws = tostring(moves[i]), name = target.name, detail = err }))
        end
        workspaceDirty = true
        moveNext(i + 1)
      end)
    end
    moveNext(1)
  end)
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
      if not target.disabled and target.mirror == nil then
        target.activeWorkspace = mon.activeWorkspace
      end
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
            plain = { target = target, snippet = snippet, restoreWorkspaces = mon.disabled or mon.mirroredFrom ~= nil }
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
    fetch(function(readOk, readErr)
      local mon = readOk and monitorsByName()[target.name]
      if ok and mon and mon.identity == target.identity and matches(target, mon) then
        setStatus(noctalia.tr("status_restored", { name = target.name }))
        workspaceDirty = true
        if repair.restoreWorkspaces and target.workspaces and next(target.workspaces) then
          restoreWorkspaces(target, mon, function() writing = false end)
          return
        end
      elseif target.attempts >= 2 then
        setStatus(noctalia.tr("status_restore_failed", { name = target.name }))
        local detail
        if not ok then
          detail = noctalia.tr("err_restore_apply", { detail = err })
        elseif not readOk then
          detail = noctalia.tr("err_restore_read", { detail = readErr })
        elseif not mon or mon.identity ~= target.identity then
          detail = noctalia.tr("err_restore_output")
        else
          detail = noctalia.tr("err_restore_mismatch")
        end
        setError(detail)
      end
      writing = false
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
      if readOk then fetchWorkspaces() end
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
      if readOk then fetchWorkspaces() end
    end)
  end)
end

local function moveWorkspace(ws, monitor)
  local id = tonumber(ws)
  if writing or id == nil or id % 1 ~= 0 or monitor == nil or monitor == "" then
    return
  end
  if string.find(monitor, "^[%w%-%._/]+$") == nil then
    setError("move failed: invalid monitor name")
    return
  end
  dispatchWorkspaceMove(id, monitor, function(ok, err)
    if not ok then
      setError("move failed: " .. (err or ""))
    else
      setStatus(noctalia.tr("status_moved", { ws = tostring(id), monitor = monitor }))
      workspaceDirty = true
      fetch(nil, false, true)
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
    workspaceDirty = true
    fetch(nil, false, true)
  end
end)

local eventChecks = 0
local eventTimerPending = false

local function scheduleEventCheck()
  if eventChecks == 0 or eventTimerPending then
    return
  end
  eventTimerPending = true
  local generation = topologyGeneration
  local delay = eventChecks == 2 and "0.25" or "0.50"
  local accepted = noctalia.runAsync("exec sleep " .. delay, function(result)
    eventTimerPending = false
    if result.exitCode ~= 0 then
      eventChecks = 0 -- let the periodic poll take over
    elseif generation ~= topologyGeneration or reading or writing then
      scheduleEventCheck()
    else
      eventChecks -= 1
      fetch(function(ok)
        if ok and generation == topologyGeneration then
          reconcile()
        end
        end, false, workspaceDirty)
      -- A manual write can supersede this read and discard its callback.
      scheduleEventCheck()
    end
  end)
  if not accepted then
    eventTimerPending = false
    eventChecks = 0
  end
end

local function requestEventCheck()
  topologyGeneration += 1
  workspaceDirty = true
  for _, target in pairs(desired) do
    target.drift = 0
  end
  eventChecks = 2
  scheduleEventCheck()
end

function onOutputsChanged()
  snapshot = nil
  requestEventCheck()
end

local function startEventListener()
  -- Optional clients. Keep the normal poll if neither can open the socket.
  if not noctalia.commandExists("socat") and not noctalia.commandExists("nc") then
    return
  end
  noctalia.runStream([=[
    [ -n "$XDG_RUNTIME_DIR" ] && [ -n "$HYPRLAND_INSTANCE_SIGNATURE" ] || exit 0
    socket="$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock"
    [ -S "$socket" ] || exit 0
    if command -v socat >/dev/null 2>&1; then
      exec socat -u "UNIX-CONNECT:$socket" STDOUT
    fi
    exec nc -d -U "$socket"
  ]=], function(line)
    local event = string.match(line, "^(%w+)>>")
    if event == "monitoraddedv2" or event == "monitorremovedv2" then
      onOutputsChanged()
    elseif event == "configreloaded" then
      requestEventCheck()
    elseif event == "createworkspacev2" or event == "destroyworkspacev2" or event == "moveworkspacev2"
        or event == "renameworkspace" then
      workspaceDirty = true
    end
  end)
end

function onConfigChanged()
  local ms = noctalia.getConfig("poll_ms")
  if type(ms) == "number" then
    pollMs = ms
    noctalia.setUpdateInterval(ms)
  end
end

function onIpc(event, payload)
  if event == "refresh" then
    workspaceDirty = true
    fetch(nil, false, true)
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
  workspaceElapsed += pollMs
  if eventChecks == 0 then
    fetch(nil, true, workspaceDirty or workspaceElapsed >= workspaceFallbackMs)
  end
end

fetch(nil, false, true)
startEventListener()
