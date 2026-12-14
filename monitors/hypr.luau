--!nonstrict
-- Stateless Hyprland CLI/IPC transport and JSON parsers.

local codec = require("./codec.luau")

local hypr = {}

local WORKSPACE_EVENTS = {
  createworkspacev2 = false,
  destroyworkspacev2 = false,
  moveworkspacev2 = false,
  renameworkspace = false,
  activespecial = false,
  activespecialv2 = false,
  workspacev2 = true,
  focusedmon = true,
  focusedmonv2 = true,
}

local LISTENER_SCRIPT = [=[
  [ -n "$XDG_RUNTIME_DIR" ] && [ -n "$HYPRLAND_INSTANCE_SIGNATURE" ] || { echo listenerUnavailable; exit 1; }
  socket="$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/.socket2.sock"
  retry=no
  while :; do
    if [ -S "$socket" ]; then
      [ "$retry" = no ] || echo listenerRetry
      if command -v socat >/dev/null 2>&1; then
        socat -u "UNIX-CONNECT:$socket" STDOUT
      else
        nc -d -U "$socket"
      fi
    fi
    retry=yes
    sleep 2
  done
]=]

function hypr.commandError(command, result)
  local detail = (result.stderr or "") .. " " .. (result.stdout or "")
  detail = string.match(string.gsub(detail, "%s+", " "), "^%s*(.-)%s*$") or ""
  if #detail > 240 then
    local cut = 241
    while cut > 1 and bit32.band(string.byte(detail, cut), 0xc0) == 0x80 do
      cut -= 1
    end
    detail = string.sub(detail, 1, cut - 1) .. "..."
  end
  return noctalia.tr("err_command_exit", { command = command, code = tostring(result.exitCode) })
    .. (detail ~= "" and ": " .. detail or "")
end

function hypr.runCommand(argv, label, cb)
  local accepted = noctalia.runAsync(argv, function(res)
    if res.exitCode ~= 0 then
      cb(false, hypr.commandError(label, res))
    else
      cb(true, res.stdout or "")
    end
  end)
  if not accepted then
    cb(false, noctalia.tr("err_no_hyprctl"))
  end
end

function hypr.parseMonitorList(data)
  local list = {}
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
            table.insert(modes, (string.gsub(mode, "Hz$", "")))
          end
        end
      end
      local vrrCapable = nil
      if type(m.hardwareDetails) == "table" and type(m.hardwareDetails.vrrCapable) == "boolean" then
        vrrCapable = m.hardwareDetails.vrrCapable
      end
      table.insert(list, {
        name = m.name,
        identity = table.concat({ m.make or "", m.model or "", m.serial or "", m.description or "" }, "\n"),
        make = m.make or "",
        model = m.model or "",
        description = m.description or "",
        focused = m.focused == true,
        disabled = m.disabled == true,
        width = m.width or 0,
        height = m.height or 0,
        refreshRate = m.refreshRate or 0,
        x = m.x or 0,
        y = m.y or 0,
        scale = m.scale or 1,
        transform = m.transform or 0,
        vrr = m.vrr == true,
        vrrCapable = vrrCapable,
        modes = modes,
        mirroredFrom = idToName[tostring(m.mirrorOf)],
        activeWorkspace = type(m.activeWorkspace) == "table" and m.activeWorkspace.id or nil,
      })
    end
  end
  return list
end

function hypr.parseWorkspaceList(data)
  local ws = {}
  for _, w in ipairs(data) do
    if type(w.id) == "number" then
      table.insert(ws, { id = w.id, name = w.name or tostring(w.id), monitor = w.monitor or "" })
    end
  end
  return ws
end

function hypr.fetchMonitors(withWorkspaces, cb)
  local argv = withWorkspaces
    and { "hyprctl", "--batch", "j/monitors all;j/workspaces" }
    or { "hyprctl", "monitors", "all", "-j" }
  hypr.runCommand(argv, "hyprctl monitors", function(ok, outOrErr)
    if not ok then
      cb(false, nil, nil, outOrErr, nil)
      return
    end
    local monitorJson, workspaceJson = outOrErr, nil
    if withWorkspaces then
      monitorJson, workspaceJson = codec.splitBatchJson(outOrErr)
    end
    local data, err = noctalia.json.decode(monitorJson or "")
    if type(data) ~= "table" then
      cb(false, nil, nil, noctalia.tr("err_monitors_parse", { detail = err or "?" }), nil)
      return
    end
    local monitors = hypr.parseMonitorList(data)
    local workspaces, wsErr = nil, nil
    if workspaceJson then
      local wsData, decodeErr = noctalia.json.decode(workspaceJson)
      if type(wsData) == "table" then
        workspaces = hypr.parseWorkspaceList(wsData)
      else
        wsErr = noctalia.tr("err_workspaces_parse", { detail = decodeErr or "?" })
      end
    end
    cb(true, monitors, workspaces, nil, wsErr)
  end)
end

function hypr.fetchWorkspaces(cb)
  hypr.runCommand({ "hyprctl", "workspaces", "-j" }, "hyprctl workspaces", function(ok, outOrErr)
    if not ok then
      cb(false, nil, outOrErr)
      return
    end
    local data, err = noctalia.json.decode(outOrErr)
    if type(data) ~= "table" then
      cb(false, nil, noctalia.tr("err_workspaces_parse", { detail = err or "?" }))
      return
    end
    cb(true, hypr.parseWorkspaceList(data), nil)
  end)
end

function hypr.fetchScaleChecks(cb)
  hypr.runCommand({ "hyprctl", "getoption", "debug:disable_scale_checks", "-j" }, "hyprctl getoption", function(ok, outOrErr)
    if not ok then
      return
    end
    local data = noctalia.json.decode(outOrErr)
    if type(data) == "table" then
      cb(data.bool == true or data.int == 1)
    end
  end)
end

function hypr.applyOne(snippet, cb)
  if not codec.snippetSafe(snippet) then
    cb(false, noctalia.tr("err_unsafe_rule"))
    return
  end
  hypr.runCommand({ "hyprctl", "eval", snippet }, "hyprctl eval", cb)
end

function hypr.applyRules(rules, done)
  local function step(i)
    if i > #rules then
      done(true, nil, i - 1)
      return
    end
    hypr.applyOne(rules[i].snippet, function(ok, err)
      if ok then
        step(i + 1)
      else
        done(false, err, i - 1)
      end
    end)
  end
  step(1)
end

function hypr.moveWorkspace(id, monitor, cb)
  if not codec.outputNameSafe(monitor) then
    cb(false, noctalia.tr("err_move_invalid_monitor"))
    return
  end
  local cmd = string.format('hl.dsp.workspace.move({ workspace = %d, monitor = "%s" })', id, monitor)
  if not codec.snippetSafe(cmd) then
    cb(false, noctalia.tr("err_unsafe_rule"))
    return
  end
  hypr.runCommand({ "hyprctl", "dispatch", cmd }, "hyprctl dispatch", cb)
end

-- Move existing numbered workspaces and optionally focus the active one in a
-- single `hyprctl eval`, rechecking existence inside Hyprland so closed
-- workspaces are never implicitly recreated.
function hypr.restoreWorkspaces(monitorName, moveIds, activeId, cb)
  if #moveIds == 0 and activeId == nil then
    cb(true)
    return
  end
  if not codec.outputNameSafe(monitorName) then
    cb(false, noctalia.tr("err_move_invalid_monitor"))
    return
  end
  local parts = { string.format('local m = hl.get_monitor("%s"); if m then', monitorName) }
  if #moveIds > 0 then
    local idStrs = {}
    for _, id in ipairs(moveIds) do
      table.insert(idStrs, string.format("%d", id))
    end
    table.insert(
      parts,
      string.format(
        "for _, id in ipairs({ %s }) do local w = hl.get_workspace(id); if w then hl.dispatch(hl.dsp.workspace.move({ workspace = w.id, monitor = m.name })) end end;",
        table.concat(idStrs, ", ")
      )
    )
  end
  if activeId ~= nil then
    table.insert(
      parts,
      string.format(
        "local aw = hl.get_workspace(%d); if aw then if m.set_workspace then m:set_workspace(aw) else hl.dispatch(hl.dsp.workspace.move({ workspace = aw.id, monitor = m.name })) end end;",
        activeId
      )
    )
  end
  table.insert(parts, "end")
  local expr = table.concat(parts, " ")
  if not codec.snippetSafe(expr) then
    cb(false, noctalia.tr("err_unsafe_rule"))
    return
  end
  hypr.runCommand({ "hyprctl", "eval", expr }, "hyprctl eval", cb)
end

function hypr.startEventListener(handlers)
  if not noctalia.commandExists("socat") and not noctalia.commandExists("nc") then
    handlers.onUnavailable()
    return
  end
  local started = noctalia.runStream(LISTENER_SCRIPT, function(line)
    local event = string.match(line, "^(%w+)>>")
    if event == "monitoraddedv2" or event == "monitorremovedv2" then
      handlers.onOutputsChanged()
    elseif event == "configreloaded" then
      handlers.onConfigReloaded()
    elseif line == "listenerRetry" then
      handlers.onRetry()
    elseif line == "listenerUnavailable" then
      handlers.onUnavailable()
    elseif event ~= nil and WORKSPACE_EVENTS[event] ~= nil then
      handlers.onWorkspaceEvent(WORKSPACE_EVENTS[event])
    end
  end)
  if not started then
    handlers.onUnavailable()
  end
end

return hypr
