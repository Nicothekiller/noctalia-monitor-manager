--!nonstrict
-- Offline mock test suite for nic/monitors (run with `lune run tests/run.luau`).

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")
local serde = require("@lune/serde")

local translations = serde.decode("json", fs.readFile("monitors/translations/en.json"))

local passed = 0
local failed = 0

local function assertTrue(cond, msg)
  if not cond then
    error(msg or "expected truthy value", 2)
  end
end

local function assertEq(actual, expected, msg)
  if actual ~= expected then
    error(string.format("%s: expected %s, got %s", msg or "mismatch", tostring(expected), tostring(actual)), 2)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed += 1
    print("PASS " .. name)
  else
    failed += 1
    print("FAIL " .. name .. ": " .. tostring(err))
  end
end

local function findNode(node, pred)
  if type(node) ~= "table" then
    return nil
  end
  if pred(node) then
    return node
  end
  for _, child in ipairs(node.children or {}) do
    local found = findNode(child, pred)
    if found then
      return found
    end
  end
  return nil
end

local function clickButton(tree, text)
  local btn = findNode(tree, function(n)
    return n.kind == "button" and n.props and n.props.text == text
  end)
  assertTrue(btn ~= nil and type(btn.props.onClick) == "function", "missing clickable button: " .. tostring(text))
  btn.props.onClick()
end

local function makeMockHarness(opts)
  opts = opts or {}
  local state = {}
  local watchers = {}
  local vfs = opts.files or {}
  local asyncQueue = {}
  local streamCb = nil
  local clipboardText = nil
  local panelClosed = false
  local lastRenderedTree = nil
  local renderCount = 0

  local noctalia = {
    getenv = function(key)
      return key == "XDG_CONFIG_HOME" and "/home/test/.config" or nil
    end,
    expandPath = function(p)
      return (string.gsub(p, "^~", "/home/test"))
    end,
    fileExists = function(path)
      return vfs[path] ~= nil
    end,
    readFile = function(path)
      if vfs[path] == nil then
        return nil, "ENOENT"
      end
      return vfs[path], nil
    end,
    writeFile = function(path, content)
      vfs[path] = content
      return true, nil
    end,
    renameFile = function(src, dst)
      if vfs[src] == nil then
        return false, "ENOENT"
      end
      vfs[dst], vfs[src] = vfs[src], nil
      return true, nil
    end,
    removeFile = function(path)
      vfs[path] = nil
      return true
    end,
    mkdirAll = function()
      return true, nil
    end,
    commandExists = function(cmd)
      return cmd == "socat"
    end,
    copyToClipboard = function(text)
      clipboardText = text
      return true
    end,
    getConfig = function(key)
      if opts.config and opts.config[key] ~= nil then
        return opts.config[key]
      end
      return false
    end,
    tr = function(key, vars)
      local template = translations[key]
      assertTrue(template ~= nil, "missing translation key: " .. tostring(key))
      if type(vars) == "table" then
        for k, v in pairs(vars) do
          template = string.gsub(template, "{" .. k .. "}", tostring(v))
        end
      end
      return template
    end,
    json = {
      decode = function(raw)
        local ok, res = pcall(serde.decode, "json", raw)
        return ok and res or nil, ok and nil or tostring(res)
      end,
      encode = function(tbl)
        return serde.encode("json", tbl)
      end,
    },
    state = {
      get = function(key)
        return state[key]
      end,
      set = function(key, val)
        state[key] = val
        for _, cb in ipairs(watchers[key] or {}) do
          cb(val)
        end
      end,
      watch = function(key, cb)
        watchers[key] = watchers[key] or {}
        table.insert(watchers[key], cb)
      end,
    },
    runAsync = function(argv, cb)
      assertTrue(type(argv) == "table", "expected argv array form for runAsync")
      table.insert(asyncQueue, { argv = argv, cb = cb })
      return true
    end,
    runStream = function(_cmd, cb)
      streamCb = cb
      return true
    end,
  }

  local STDLIB = {
    assert = assert, bit32 = bit32, error = error, getmetatable = getmetatable,
    ipairs = ipairs, math = math, next = next, pairs = pairs, pcall = pcall,
    select = select, setmetatable = setmetatable, string = string, table = table,
    tonumber = tonumber, tostring = tostring, type = type, unpack = unpack,
  }

  local moduleCache = {}
  local function loadRelative(path)
    local rel = string.match(path, "^%./([%w_%-]+%.luau)$")
    assertTrue(rel ~= nil, "unexpected require path: " .. tostring(path))
    if moduleCache[rel] then
      return moduleCache[rel]
    end
    local modEnv = setmetatable({ noctalia = noctalia, require = loadRelative }, { __index = STDLIB })
    local filePath = "monitors/" .. rel
    local fn = luau.load(fs.readFile(filePath), {
      debugName = filePath,
      environment = modEnv,
      injectGlobals = false,
    })
    local mod = fn()
    moduleCache[rel] = mod
    return mod
  end

  local uiProxy = setmetatable({}, {
    __index = function(_, kind)
      return function(props, children)
        return { kind = kind, props = props, children = children }
      end
    end,
  })

  local serviceEnv = setmetatable({ noctalia = noctalia, require = loadRelative }, { __index = STDLIB })
  local panelEnv = setmetatable({
    noctalia = noctalia,
    require = loadRelative,
    ui = uiProxy,
    panel = {
      render = function(tree)
        lastRenderedTree = tree
        renderCount += 1
      end,
      close = function()
        panelClosed = true
      end,
    },
  }, { __index = STDLIB })

  local widgetState = { glyph = nil, text = nil, tooltip = nil }
  local widgetEnv = setmetatable({
    noctalia = noctalia,
    require = loadRelative,
    barWidget = {
      setGlyph = function(g) widgetState.glyph = g end,
      setText = function(t) widgetState.text = t end,
      setTooltip = function(tip) widgetState.tooltip = tip end,
    },
  }, { __index = STDLIB })

  local h = {
    state = state,
    vfs = vfs,
    asyncQueue = asyncQueue,
    noctalia = noctalia,
    loadCodec = function()
      return loadRelative("./codec.luau")
    end,
    meta = function()
      return state["monitors.meta"] or {}
    end,
    startService = function()
      luau.load(fs.readFile("monitors/service.luau"), {
        debugName = "monitors/service.luau",
        environment = serviceEnv,
        injectGlobals = false,
      })()
    end,
    startPanel = function()
      local src = fs.readFile("monitors/panel.luau") .. "\nreturn { onOpen = onOpen, onClose = onClose }\n"
      return luau.load(src, {
        debugName = "monitors/panel.luau",
        environment = panelEnv,
        injectGlobals = false,
      })()
    end,
    startWidget = function()
      luau.load(fs.readFile("monitors/widget.luau"), {
        debugName = "monitors/widget.luau",
        environment = widgetEnv,
        injectGlobals = false,
      })()
      return widgetState
    end,
    emitStream = function(line)
      assertTrue(streamCb ~= nil, "stream listener not started")
      streamCb(line)
    end,
    popAsync = function()
      assertTrue(#asyncQueue > 0, "expected pending async command")
      return table.remove(asyncQueue, 1)
    end,
    flushAsync = function(handler)
      local guard = 0
      while #asyncQueue > 0 do
        guard += 1
        assertTrue(guard < 100, "infinite async loop")
        local item = table.remove(asyncQueue, 1)
        if item.cb then
          item.cb(handler(item.argv))
        end
      end
    end,
    flushUntilSleep = function(handler)
      local guard = 0
      while #asyncQueue > 0 and asyncQueue[1].argv[1] ~= "sleep" do
        guard += 1
        assertTrue(guard < 50, "infinite async loop before sleep")
        local item = table.remove(asyncQueue, 1)
        if item.cb then
          item.cb(handler(item.argv))
        end
      end
    end,
    makeHyprResponder = function(liveMonitors, liveWorkspaces, hooks)
      hooks = hooks or {}
      local function encodeWs()
        return (liveWorkspaces and #liveWorkspaces > 0) and noctalia.json.encode(liveWorkspaces) or "[]"
      end
      return function(argv)
        if argv[1] == "hyprctl" and argv[2] == "--batch" then
          return { exitCode = 0, stdout = noctalia.json.encode(liveMonitors) .. "\n\n" .. encodeWs() .. "\n" }
        elseif argv[1] == "hyprctl" and argv[2] == "monitors" then
          return { exitCode = 0, stdout = noctalia.json.encode(liveMonitors) }
        elseif argv[1] == "hyprctl" and argv[2] == "workspaces" then
          return { exitCode = 0, stdout = encodeWs() }
        elseif argv[1] == "hyprctl" and argv[2] == "getoption" then
          if hooks.onGetOption then
            return hooks.onGetOption(argv)
          end
          return { exitCode = 0, stdout = '{"option":"debug:disable_scale_checks","bool":false,"set":false}' }
        elseif argv[1] == "hyprctl" and argv[2] == "eval" then
          if hooks.onEval then
            return hooks.onEval(argv[3])
          end
          return { exitCode = 0, stdout = "ok" }
        elseif argv[1] == "hyprctl" and argv[2] == "dispatch" then
          if hooks.onDispatch then
            return hooks.onDispatch(argv[3])
          end
          return { exitCode = 0, stdout = "ok" }
        elseif argv[1] == "sleep" then
          return { exitCode = 0, stdout = "" }
        end
        return { exitCode = 1, stderr = "unexpected: " .. table.concat(argv, " ") }
      end
    end,
    getLastTree = function() return lastRenderedTree end,
    getRenderCount = function() return renderCount end,
    getClipboard = function() return clipboardText end,
    wasPanelClosed = function() return panelClosed end,
  }
  return h
end

local function makeMonitor(overrides)
  local base = {
    id = 0, name = "DP-1", make = "Dell", model = "U2723QE", serial = "SER1",
    description = "Dell U2723QE [DP] [HDR]", focused = true, disabled = false,
    width = 3840, height = 2160, refreshRate = 60.0, x = 0, y = 0, scale = 1.5,
    transform = 0, vrr = false, availableModes = { "3840x2160@60.00Hz", "2560x1440@60.00Hz" },
    mirrorOf = "none", activeWorkspace = { id = 1, name = "1" },
  }
  for k, v in pairs(overrides or {}) do
    base[k] = v
  end
  return base
end

-- Codec tests
test("codec.splitBatchJson handles ] [ inside monitor descriptions", function()
  local h = makeMockHarness()
  local codec = h.loadCodec()
  local monJson = h.noctalia.json.encode({ makeMonitor({ description = "Dell [HDMI] [DP]" }) })
  local wsJson = h.noctalia.json.encode({ { id = 1, name = "1", monitor = "DP-1" } })
  local mOut, wOut = codec.splitBatchJson(monJson .. "\n\n" .. wsJson .. "\n")
  assertTrue(mOut ~= nil and wOut ~= nil, "splitBatchJson should succeed")
  assertEq(h.noctalia.json.decode(mOut)[1].description, "Dell [HDMI] [DP]")
  assertEq(h.noctalia.json.decode(wOut)[1].name, "1")
end)

test("codec.formatScale removes IEEE-754 slider artifacts", function()
  local codec = makeMockHarness().loadCodec()
  assertEq(codec.formatScale(1.1500000000000001), "1.15")
  assertEq(codec.formatScale(1.00), "1")
  assertEq(codec.formatScale(1.50), "1.5")
end)

test("codec.logicalSize accounts for scale and odd rotation", function()
  local codec = makeMockHarness().loadCodec()
  local w1, h1 = codec.logicalSize({ width = 3840, height = 2160, scale = 1.5, transform = 0 })
  assertEq(w1, 2560)
  assertEq(h1, 1440)
  local w2, h2 = codec.logicalSize({ width = 1920, height = 1080, scale = 1, transform = 1 })
  assertEq(w2, 1080)
  assertEq(h2, 1920)
end)

test("codec.buildSnippet and parseSnippet handle transform, vrr, and legacy rules", function()
  local codec = makeMockHarness().loadCodec()
  local s = codec.buildSnippet({
    output = "DP-1", mode = "3840x2160@60.00", position = "0x0", scale = 1.5, transform = 3, vrr = 2,
  })
  local parsed = s and codec.parseSnippet(s)
  assertTrue(parsed ~= nil and parsed.output == "DP-1" and parsed.transform == 3 and parsed.vrr == 2)

  local legacy = 'hl.monitor({ output = "eDP-1", mode = "1920x1080@60.00", position = "auto", scale = 1, mirror = "", disabled = false })'
  local parsedLegacy = codec.parseSnippet(legacy)
  assertTrue(parsedLegacy ~= nil and parsedLegacy.transform == nil and parsedLegacy.vrr == nil)

  assertEq(codec.buildSnippet({ output = "DP-1", mirror = "DP-1" }), nil)
  assertEq(codec.snippetSafe("hl.monitor({ output = \"DP-1'; rm -rf\" })"), false)
end)

test("codec.validateDrafts allows enabling target and mirroring in one applyAll", function()
  local codec = makeMockHarness().loadCodec()
  local mons = {
    { name = "eDP-1", disabled = true, width = 1920, height = 1080, refreshRate = 60, x = 0, y = 0, scale = 1, modes = { "1920x1080@60.00" } },
    { name = "HDMI-A-1", disabled = false, width = 1920, height = 1080, refreshRate = 60, x = 0, y = 0, scale = 1, modes = { "1920x1080@60.00" } },
  }
  local drafts = {
    ["eDP-1"] = { enabled = true, mirror = "", modeIdx = 0, scale = 1, posIdx = 0, customX = "0", customY = "0", transform = 0, vrr = -1 },
    ["HDMI-A-1"] = { enabled = true, mirror = "eDP-1", modeIdx = 0, scale = 1, posIdx = 0, customX = "0", customY = "0", transform = 0, vrr = -1 },
  }
  local snippets, skipped, err = codec.validateDrafts(mons, drafts)
  assertEq(err, nil)
  assertEq(#skipped, 0)
  assertEq(#snippets, 2)
  assertEq(snippets[1].name, "eDP-1")
  assertEq(snippets[2].name, "HDMI-A-1")
end)

test("codec.validateDrafts rejects invalid custom X/Y and detects mirror cycles", function()
  local codec = makeMockHarness().loadCodec()
  local mons = {
    { name = "DP-1", disabled = false, width = 1920, height = 1080, refreshRate = 60, x = 0, y = 0, scale = 1, modes = {} },
    { name = "DP-2", disabled = false, width = 1920, height = 1080, refreshRate = 60, x = 1920, y = 0, scale = 1, modes = {} },
  }
  local snippets, _, err = codec.validateDrafts(mons, {
    ["DP-1"] = { enabled = true, mirror = "", modeIdx = 0, scale = 1, posIdx = 5, customX = "abc", customY = "0" },
  })
  assertEq(snippets, nil)
  assertEq(err.key, "err_invalid_position")

  local cSnippets, skipped, cErr = codec.validateDrafts(mons, {
    ["DP-1"] = { enabled = true, mirror = "DP-2", modeIdx = 0, scale = 1, posIdx = 0, customX = "0", customY = "0" },
    ["DP-2"] = { enabled = true, mirror = "DP-1", modeIdx = 0, scale = 1, posIdx = 0, customX = "0", customY = "0" },
  })
  assertEq(cErr, nil)
  assertEq(#cSnippets, 0)
  assertEq(#skipped, 2)
end)

test("codec mirror snippets include disabled = false, legacy mirrors parse, and orderRules orders extend before mirror", function()
  local codec = makeMockHarness().loadCodec()
  local m = codec.buildSnippet({ output = "eDP-1", mirror = "DP-1" })
  assertEq(m, 'hl.monitor({ output = "eDP-1", mirror = "DP-1", disabled = false })')
  local parsedNew = codec.parseSnippet(m)
  assertTrue(parsedNew ~= nil and parsedNew.mirror == "DP-1" and parsedNew.disabled == false)

  local parsedLegacy = codec.parseSnippet('hl.monitor({ output = "eDP-1", mirror = "DP-1" })')
  assertTrue(parsedLegacy ~= nil and parsedLegacy.mirror == "DP-1" and parsedLegacy.disabled == false)

  local ordered = codec.orderRules({
    { name = "eDP-1", snippet = m },
    { name = "DP-1", snippet = 'hl.monitor({ output = "DP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false })' },
  })
  assertEq(ordered[1].name, "DP-1")
  assertEq(ordered[2].name, "eDP-1")
end)

-- Service tests
test("service auto-reverts after confirmation timeout and confirm_layout cancels it", function()
  local liveMonitors = {
    makeMonitor({ name = "DP-1", width = 1920, height = 1080, refreshRate = 60, scale = 1, availableModes = { "1920x1080@60.00Hz", "1280x720@60.00Hz" } }),
  }
  local h = makeMockHarness()
  h.startService()
  local respond = h.makeHyprResponder(liveMonitors, { { id = 1, name = "1", monitor = "DP-1" } }, {
    onEval = function(expr)
      if string.find(expr, "1280x720", 1, true) then
        liveMonitors[1].width, liveMonitors[1].height = 1280, 720
      elseif string.find(expr, "1920x1080", 1, true) then
        liveMonitors[1].width, liveMonitors[1].height = 1920, 1080
      end
      return { exitCode = 0, stdout = "ok" }
    end,
  })

  h.flushAsync(respond)
  assertEq(#h.state["monitors.list"], 1)

  local applyCmd = {
    op = "apply", name = "DP-1",
    snippet = 'hl.monitor({ output = "DP-1", mode = "1280x720@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0 })',
  }
  h.noctalia.state.set("monitors.cmd", applyCmd)
  h.flushUntilSleep(respond)
  assertTrue(h.meta().confirm ~= nil and h.meta().confirm.active == true, "confirm banner should be active")
  assertEq(liveMonitors[1].width, 1280)

  h.flushAsync(respond)
  assertEq(h.meta().confirm, nil)
  assertEq(liveMonitors[1].width, 1920)
  assertEq(h.meta().status, h.noctalia.tr("status_auto_reverted"))

  h.noctalia.state.set("monitors.cmd", applyCmd)
  h.flushUntilSleep(respond)
  assertTrue(h.meta().confirm ~= nil)
  h.noctalia.state.set("monitors.cmd", { op = "confirm_layout" })
  assertEq(h.meta().confirm, nil)
  assertEq(h.meta().status, h.noctalia.tr("status_confirmed"))
  h.flushAsync(respond)
  assertEq(liveMonitors[1].width, 1280, "confirmed layout must not revert")
end)

test("service recovery repairs drifted monitor and restores workspaces in one batched eval", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "eDP-1", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, availableModes = { "1920x1080@60.00Hz" }, activeWorkspace = { id = 1 } }),
    makeMonitor({ id = 1, name = "DP-1", serial = "SER2", width = 2560, height = 1440, refreshRate = 60, scale = 1, x = 1920, y = 0, availableModes = { "2560x1440@60.00Hz" }, activeWorkspace = { id = 4 } }),
  }
  local liveWorkspaces = {
    { id = 1, name = "1", monitor = "eDP-1" },
    { id = 3, name = "3", monitor = "DP-1" },
    { id = 4, name = "4", monitor = "DP-1" },
  }
  local savedFile = "-- Generated by Noctalia Monitor Manager.\n"
    .. 'hl.monitor({ output = "DP-1", mode = "2560x1440@60.00", position = "1920x0", scale = 1, mirror = "", disabled = false, transform = 0 })\n'
    .. 'hl.monitor({ output = "eDP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0 })\n'

  local restoreCalls = {}
  local h = makeMockHarness({ files = { ["/home/test/.config/hypr/monitors-plugin.lua"] = savedFile } })
  h.startService()
  local respond = h.makeHyprResponder(liveMonitors, liveWorkspaces, {
    onEval = function(expr)
      if string.find(expr, "set_workspace", 1, true) then
        table.insert(restoreCalls, expr)
        liveWorkspaces[2].monitor = "DP-1"
        liveWorkspaces[3].monitor = "DP-1"
      elseif string.find(expr, 'output = "DP-1"', 1, true) then
        liveMonitors[2].disabled = false
        liveMonitors[2].mirrorOf = "none"
        liveMonitors[2].width, liveMonitors[2].height = 2560, 1440
        liveMonitors[2].x, liveMonitors[2].y = 1920, 0
      end
      return { exitCode = 0, stdout = "ok" }
    end,
  })

  h.flushAsync(respond)
  liveMonitors[2].disabled = true
  liveMonitors[2].width, liveMonitors[2].height = 0, 0
  liveWorkspaces[2].monitor = "eDP-1"
  liveWorkspaces[3].monitor = "eDP-1"
  h.emitStream("monitoraddedv2>>1,DP-1,Dell")
  h.flushAsync(respond)

  assertEq(liveMonitors[2].disabled, false)
  assertEq(#restoreCalls, 1, "workspace restore should batch moves and focus into one eval")
  assertTrue(string.find(restoreCalls[1], "{ 3 }", 1, true) ~= nil, "batched restore should include displaced ws 3")
  assertTrue(string.find(restoreCalls[1], "hl.get_workspace(4)", 1, true) ~= nil, "batched restore should focus active ws 4")
  assertEq(h.meta().status, h.noctalia.tr("status_restored", { name = "DP-1" }))
end)

test("service saveDefaults rejects disabled displays and preserves disconnected mirror", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "eDP-1", width = 1920, height = 1080, refreshRate = 60, scale = 1, availableModes = { "1920x1080@60.00Hz" } }),
    makeMonitor({ id = 1, name = "HDMI-A-1", serial = "SER3", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 1920, y = 0, availableModes = { "1920x1080@60.00Hz" } }),
  }
  local savedFile = "-- Generated by Noctalia Monitor Manager.\n"
    .. 'hl.monitor({ output = "eDP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false })\n'
    .. 'if hl.get_monitor("DP-9") then hl.monitor({ output = "HDMI-A-1", mirror = "DP-9" }) end\n'

  local h = makeMockHarness({ files = { ["/home/test/.config/hypr/monitors-plugin.lua"] = savedFile } })
  h.startService()
  local respond = h.makeHyprResponder(liveMonitors, {})

  h.flushAsync(respond)
  h.noctalia.state.set("monitors.cmd", { op = "save_defaults" })
  h.flushAsync(respond)

  local written = h.vfs["/home/test/.config/hypr/monitors-plugin.lua"] or ""
  assertTrue(string.find(written, 'if hl.get_monitor("DP-9") then hl.monitor({ output = "HDMI-A-1", mirror = "DP-9" }) end', 1, true) ~= nil)

  liveMonitors[2].disabled = true
  h.noctalia.state.set("monitors.cmd", { op = "save_defaults" })
  h.flushAsync(respond)
  assertTrue(string.find(h.state["monitors.error"] or "", h.noctalia.tr("err_save_disabled"), 1, true) ~= nil)
end)

test("service recovery stops after two failed attempts and moveWorkspace clears error", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "DP-1", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, availableModes = { "1920x1080@60.00Hz", "1280x720@60.00Hz" } }),
  }
  local savedFile = "-- Generated by Noctalia Monitor Manager.\n"
    .. 'hl.monitor({ output = "DP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0 })\n'

  local h = makeMockHarness({ files = { ["/home/test/.config/hypr/monitors-plugin.lua"] = savedFile } })
  h.startService()
  local respond = h.makeHyprResponder(liveMonitors, { { id = 1, name = "1", monitor = "DP-1" } })

  h.flushAsync(respond)
  liveMonitors[1].width, liveMonitors[1].height = 1280, 720
  h.emitStream("configreloaded>>")
  h.flushAsync(respond)

  assertEq(h.meta().status, h.noctalia.tr("status_restore_failed", { name = "DP-1" }))
  assertEq(
    h.state["monitors.error"],
    h.noctalia.tr("err_restore_mismatch", { detail = "mode (wanted 1920x1080@60.00, live 1280x720@60.00)" })
  )

  h.noctalia.state.set("monitors.cmd", { op = "move", ws = "1", monitor = "DP-1" })
  h.flushAsync(respond)
  assertEq(h.state["monitors.error"], nil)
  assertEq(h.meta().status, h.noctalia.tr("status_moved", { ws = "1", monitor = "DP-1" }))
end)

test("service resyncs auto-relayouted sibling monitor, preserves VRR mode, and keeps confirm timer on failed save", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "eDP-1", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 3200, y = 0, availableModes = { "1920x1080@60.00Hz" } }),
    makeMonitor({ id = 1, name = "HDMI-A-1", serial = "SER2", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, availableModes = { "1920x1080@60.00Hz" } }),
  }
  local h = makeMockHarness()
  h.startService()
  local evalSnippets = {}
  local respond = h.makeHyprResponder(liveMonitors, {}, {
    onEval = function(expr)
      table.insert(evalSnippets, expr)
      if string.find(expr, 'output = "HDMI-A-1"', 1, true) and string.find(expr, 'position = "auto-right"', 1, true) then
        liveMonitors[1].x = 0
        liveMonitors[2].x = 1920
      elseif string.find(expr, "vrr = -1", 1, true) then
        liveMonitors[2].vrr = false
      elseif string.find(expr, "vrr = 1", 1, true) then
        liveMonitors[2].vrr = true
      end
      return { exitCode = 0, stdout = "ok" }
    end,
  })

  h.flushAsync(respond)
  h.noctalia.state.set("monitors.cmd", {
    op = "apply", name = "HDMI-A-1",
    snippet = 'hl.monitor({ output = "HDMI-A-1", mode = "1920x1080@60.00", position = "auto-right", scale = 1, mirror = "", disabled = false, transform = 0, vrr = 2 })',
  })
  h.flushUntilSleep(respond)

  local resync = h.meta().resync
  assertTrue(resync ~= nil and table.find(resync.names, "HDMI-A-1") ~= nil and table.find(resync.names, "eDP-1") ~= nil)
  assertEq(h.state["monitors.list"][2].vrrMode, 2)
  assertEq(h.loadCodec().initDraft(h.state["monitors.list"][2]).vrr, 2)

  liveMonitors[1].disabled = true
  h.noctalia.state.set("monitors.cmd", { op = "save_defaults" })
  h.flushUntilSleep(respond)
  assertTrue(h.meta().confirm ~= nil and h.meta().confirm.active == true, "failed save_defaults must not cancel auto-revert")

  h.flushAsync(respond)
  local sawResetVrr = false
  for _, s in ipairs(evalSnippets) do
    if string.find(s, "vrr = -1", 1, true) then
      sawResetVrr = true
    end
  end
  assertTrue(sawResetVrr, "revert should emit vrr = -1 to reset VRR back to global")
end)

test("service preserves confirm/snapshot across monitorremovedv2, orders revert extend-before-mirror, and restores desired/vrrMode", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "eDP-1", serial = "SER1", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, mirrorOf = "1", availableModes = { "1920x1080@60.00Hz" } }),
    makeMonitor({ id = 1, name = "DP-1", serial = "SER2", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, vrr = false, availableModes = { "1920x1080@60.00Hz" } }),
  }
  local savedFile = "-- Generated by Noctalia Monitor Manager.\n"
    .. 'hl.monitor({ output = "DP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0, vrr = 2 })\n'
    .. 'if hl.get_monitor("DP-1") then hl.monitor({ output = "eDP-1", mirror = "DP-1", disabled = false }) end\n'

  local h = makeMockHarness({ files = { ["/home/test/.config/hypr/monitors-plugin.lua"] = savedFile } })
  h.startService()
  local evalOrder, failNextEval = {}, false
  local respond = h.makeHyprResponder(liveMonitors, {}, {
    onEval = function(expr)
      table.insert(evalOrder, expr)
      if failNextEval then
        failNextEval = false
        return { exitCode = 1, stderr = "transient error" }
      end
      if string.find(expr, 'output = "DP-1"', 1, true) then
        liveMonitors[2].disabled = string.find(expr, "disabled = true", 1, true) ~= nil
      elseif string.find(expr, 'output = "eDP-1"', 1, true) and string.find(expr, 'mirror = "DP-1"', 1, true) then
        liveMonitors[1].disabled = false
        liveMonitors[1].mirrorOf = "1"
      end
      return { exitCode = 0, stdout = "ok" }
    end,
  })

  h.flushAsync(respond)
  assertEq(h.state["monitors.list"][2].vrrMode, 2)

  h.noctalia.state.set("monitors.cmd", { op = "apply", name = "DP-1", snippet = 'hl.monitor({ output = "DP-1", disabled = true })' })
  local first = h.popAsync()
  first.cb(respond(first.argv))
  h.emitStream("monitorremovedv2>>1,DP-1,Dell")
  h.flushUntilSleep(respond)
  assertTrue(h.meta().confirm ~= nil and h.meta().confirm.active == true)

  h.emitStream("monitorremovedv2>>1,DP-1,Dell")
  assertTrue(h.meta().confirm ~= nil and h.meta().confirm.active == true)

  evalOrder, failNextEval = {}, true
  h.noctalia.state.set("monitors.cmd", { op = "revert" })
  h.flushAsync(respond)
  assertTrue(h.state["monitors.error"] ~= nil, "failed revert should set error")

  evalOrder = {}
  h.noctalia.state.set("monitors.cmd", { op = "revert" })
  h.flushAsync(respond)
  assertEq(h.meta().status, h.noctalia.tr("status_reverted"))
  assertTrue(string.find(evalOrder[1] or "", 'output = "DP-1"', 1, true) ~= nil)
  assertTrue(string.find(evalOrder[2] or "", 'output = "eDP-1"', 1, true) ~= nil)
  assertTrue(string.find(evalOrder[2] or "", "disabled = false", 1, true) ~= nil)
  assertEq(h.state["monitors.list"][2].vrrMode, 2)
end)

test("service saveDefaults updates stale desired, handles unidentifiable monitor, and apply verifies disabled EDID recovery", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "DP-1", make = "", model = "", serial = "", description = "", disabled = true, width = 0, height = 0, refreshRate = 0, scale = 1, availableModes = { "1920x1080@60.00Hz", "2560x1440@60.00Hz" } }),
    makeMonitor({ id = 1, name = "HEADLESS-1", make = "", model = "", serial = "", description = "", disabled = false, width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, availableModes = { "1920x1080@60.00Hz" } }),
  }
  local h = makeMockHarness()
  h.startService()
  local respond = h.makeHyprResponder(liveMonitors, {}, {
    onEval = function(expr)
      if string.find(expr, 'output = "DP-1"', 1, true) then
        liveMonitors[1].disabled = false
        liveMonitors[1].make, liveMonitors[1].model, liveMonitors[1].serial, liveMonitors[1].description = "Dell", "U2723QE", "SER-NEW", "Dell U2723QE"
        liveMonitors[1].width, liveMonitors[1].height, liveMonitors[1].refreshRate = 1920, 1080, 60
      end
      return { exitCode = 0, stdout = "ok" }
    end,
  })

  h.flushAsync(respond)
  h.noctalia.state.set("monitors.cmd", {
    op = "apply", name = "DP-1",
    snippet = 'hl.monitor({ output = "DP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0 })',
  })
  h.flushUntilSleep(respond)
  assertEq(h.meta().status, h.noctalia.tr("status_applied", { name = "DP-1" }))
  h.noctalia.state.set("monitors.cmd", { op = "confirm_layout" })

  h.noctalia.state.set("monitors.cmd", { op = "refresh", silent = true })
  assertEq(h.meta().status, h.noctalia.tr("status_confirmed"))
  h.flushAsync(respond)

  liveMonitors[1].width, liveMonitors[1].height = 2560, 1440
  h.noctalia.state.set("monitors.cmd", { op = "save_defaults" })
  h.flushAsync(respond)
  assertEq(h.state["monitors.error"], nil)
  assertEq(h.meta().status, h.noctalia.tr("status_saved"))

  h.emitStream("configreloaded>>")
  h.flushAsync(respond)
  assertEq(liveMonitors[1].width, 2560, "desired target must be updated after save_defaults")
end)

-- Panel & widget tests
test("panel renders Displays and Advanced tabs, snaps mixed-DPI custom position, resyncs on Refresh, and skips renders when closed", function()
  local h = makeMockHarness()
  h.state["monitors.list"] = {
    {
      name = "DP-1", make = "Dell", model = "U2723QE", description = "Dell U2723QE",
      focused = true, disabled = false, width = 3840, height = 2160, refreshRate = 60,
      x = 0, y = 0, scale = 1.5, transform = 0, vrr = false, modes = { "3840x2160@60.00" },
    },
    {
      name = "DP-2", make = "LG", model = "27GL850", description = "LG 27GL850",
      focused = false, disabled = false, width = 1920, height = 1080, refreshRate = 60,
      x = 2560, y = 0, scale = 1, transform = 1, vrr = true, modes = { "1920x1080@60.00" },
    },
  }
  h.state["monitors.workspaces"] = { { id = 1, name = "1", monitor = "DP-1" } }
  local p = h.startPanel()
  assertEq(h.getRenderCount(), 0, "panel should not render before onOpen")

  p.onOpen()
  assertTrue(h.getLastTree() ~= nil, "panel should render on open")

  clickButton(h.getLastTree(), h.noctalia.tr("tab_advanced"))
  local advSelect = findNode(h.getLastTree(), function(n)
    return n.kind == "select" and n.props and n.props.options and n.props.options[2] == h.noctalia.tr("transform_1")
  end)
  assertTrue(advSelect ~= nil)
  advSelect.props.onChange(1)

  clickButton(h.getLastTree(), h.noctalia.tr("copy_lua"))
  assertTrue(string.find(h.getClipboard() or "", "transform = 1", 1, true) ~= nil)

  clickButton(h.getLastTree(), h.noctalia.tr("tab_displays"))
  local posSelect = findNode(h.getLastTree(), function(n)
    return n.kind == "select" and n.props and n.props.options and n.props.options[6] == "custom"
  end)
  posSelect.props.onChange(5)
  clickButton(h.getLastTree(), h.noctalia.tr("snap_right"))
  clickButton(h.getLastTree(), h.noctalia.tr("copy_lua"))
  assertTrue(string.find(h.getClipboard() or "", 'position = "3640x0"', 1, true) ~= nil)

  local nextList = {}
  for i, mon in ipairs(h.state["monitors.list"]) do
    local copy = {}
    for k, v in pairs(mon) do copy[k] = v end
    nextList[i] = copy
  end
  nextList[2].x = 0
  h.noctalia.state.set("monitors.list", nextList)
  clickButton(h.getLastTree(), h.noctalia.tr("copy_lua"))
  assertTrue(string.find(h.getClipboard() or "", 'output = "DP-2", mode = "1920x1080@60.00", position = "0x0"', 1, true) ~= nil)

  local refreshBtn = findNode(h.getLastTree(), function(n)
    return n.kind == "button" and n.props and n.props.glyph == "refresh"
  end)
  refreshBtn.props.onClick()
  assertEq(h.state["monitors.cmd"].op, "refresh")
  assertEq(h.state["monitors.cmd"].resync, true)
  h.state["monitors.list"][1].scale = 2
  h.noctalia.state.set("monitors.list", h.state["monitors.list"])
  h.noctalia.state.set("monitors.meta", { resync = { seq = 1, names = { "DP-1", "DP-2" } } })
  clickButton(h.getLastTree(), h.noctalia.tr("copy_lua"))
  assertTrue(string.find(h.getClipboard() or "", "scale = 2", 1, true) ~= nil)

  -- Closing panel suppresses background renders on workspace updates
  p.onClose()
  local before = h.getRenderCount()
  h.noctalia.state.set("monitors.workspaces", { { id = 2, name = "2", monitor = "DP-1" } })
  assertEq(h.getRenderCount(), before, "closed panel must not re-render on background state updates")
end)

test("panel excludes mirrored monitors from workspaces, orders Copy Lua, resets mirror draft safely, and widget formats tooltips", function()
  local cfg = { show_special = false }
  local h = makeMockHarness({ config = cfg })
  h.state["monitors.list"] = {
    {
      name = "eDP-1", make = "BOE", model = "Panel", description = "BOE Panel",
      focused = false, disabled = false, width = 1920, height = 1080, refreshRate = 60,
      x = 0, y = 0, scale = 1, transform = 0, vrr = false, modes = { "1920x1080@60.00" }, mirroredFrom = "DP-1",
    },
    {
      name = "DP-1", make = "Dell", model = "U2723QE", description = "Dell U2723QE",
      focused = true, disabled = false, width = 3840, height = 2160, refreshRate = 60,
      x = 0, y = 0, scale = 1.2000000000000002, transform = 0, vrr = false, modes = { "3840x2160@60.00" },
    },
    {
      name = "HDMI-A-1", make = "LG", model = "TV", description = "LG TV",
      focused = false, disabled = true, width = 0, height = 0, refreshRate = 0,
      x = 0, y = 0, scale = 1, transform = 0, vrr = false, modes = {},
    },
  }
  h.state["monitors.workspaces"] = {
    { id = 1, name = "1", monitor = "DP-1" },
    { id = -98, name = "special:magic", monitor = "DP-1" },
  }

  local w = h.startWidget()
  assertTrue(string.find(w.tooltip or "", "s=1.2 (1 ws)", 1, true) ~= nil)
  assertTrue(string.find(w.tooltip or "", "HDMI-A-1 (disabled)", 1, true) ~= nil)

  local p = h.startPanel()
  p.onOpen()
  assertEq(h.state["monitors.cmd"].silent, true)

  local mirroredCol = findNode(h.getLastTree(), function(n)
    return n.kind == "dropZone" and n.props and n.props.value == "eDP-1"
  end)
  assertEq(mirroredCol, nil)

  clickButton(h.getLastTree(), h.noctalia.tr("copy_lua"))
  local clip = h.getClipboard() or ""
  local dpIdx = string.find(clip, 'output = "DP-1"', 1, true)
  local edpIdx = string.find(clip, 'if hl.get_monitor("DP-1") then hl.monitor({ output = "eDP-1", mirror = "DP-1", disabled = false }) end', 1, true)
  assertTrue(dpIdx ~= nil and edpIdx ~= nil and dpIdx < edpIdx)

  local dpCard = findNode(h.getLastTree(), function(n)
    return n.kind == "column" and n.props and n.props.key == "card-DP-1"
  end)
  findNode(dpCard, function(n) return n.kind == "toggle" end).props.onChange(false)
  local edpCard = findNode(h.getLastTree(), function(n)
    return n.kind == "column" and n.props and n.props.key == "card-eDP-1"
  end)
  clickButton(edpCard, h.noctalia.tr("reset"))
  clickButton(h.getLastTree(), h.noctalia.tr("copy_lua"))
  assertEq(string.find(h.getClipboard() or "", 'mirror = "DP-1"', 1, true), nil)

  cfg.show_special = true
  p.onOpen()
  local specialChip = findNode(h.getLastTree(), function(n)
    return n.kind == "dragSource" and n.props and n.props.payload == "-98"
  end)
  assertTrue(specialChip ~= nil)
end)

test("scale pre-validation, vrrCapable gating, and mismatch reason reporting", function()
  local h = makeMockHarness()
  local codec = h.loadCodec()

  assertEq(codec.validScaleForResolution(1366, 768, 1), true)
  assertEq(codec.validScaleForResolution(1366, 768, 2), true)
  assertEq(codec.validScaleForResolution(1366, 768, 1.25), false)
  assertEq(codec.validScaleForResolution(1366, 768, 1.5), false)
  assertEq(codec.validScaleForResolution(1920, 1080, 1.25), true)
  assertEq(codec.validScaleForResolution(1920, 1080, 1.5), true)
  assertEq(codec.validScaleForResolution(1920, 1080, 1.15), false)

  local edp = {
    name = "eDP-1", make = "AUO", model = "0x5B94", description = "AUO 0x5B94",
    focused = true, disabled = false, width = 1366, height = 768, refreshRate = 60.01,
    x = 0, y = 0, scale = 1, transform = 0, vrr = false, vrrCapable = false,
    modes = { "1366x768@60.01" },
  }
  local badDraft = {
    enabled = true, mirror = "", modeIdx = 3, scale = 1.25, posIdx = 5,
    customX = "0", customY = "0", transform = 0, vrr = -1,
  }
  local snip, errKey, detail = codec.draftToSnippet(edp, badDraft, { ["eDP-1"] = badDraft }, { disableScaleChecks = false })
  assertEq(snip, nil)
  assertEq(errKey, "err_invalid_scale")
  assertEq(detail.valid, "0.5, 1, 2")

  local allowedSnip, allowedErr = codec.draftToSnippet(edp, badDraft, { ["eDP-1"] = badDraft }, { disableScaleChecks = true })
  assertEq(allowedErr, nil)
  assertTrue(allowedSnip ~= nil and string.find(allowedSnip, "scale = 1.25", 1, true) ~= nil)
  assertEq(string.find(allowedSnip, "vrr =", 1, true), nil)

  h.state["monitors.list"] = { edp }
  h.state["monitors.workspaces"] = {}
  local p = h.startPanel()
  p.onOpen()
  clickButton(h.getLastTree(), h.noctalia.tr("tab_advanced"))
  local vrrUnsupported = findNode(h.getLastTree(), function(n)
    return n.kind == "label" and n.props and n.props.text == h.noctalia.tr("vrr_unsupported")
  end)
  assertTrue(vrrUnsupported ~= nil)
  local vrrSelect = findNode(h.getLastTree(), function(n)
    return n.kind == "select" and n.props and n.props.options and n.props.options[1] == h.noctalia.tr("vrr_unset")
  end)
  assertEq(vrrSelect, nil)

  local liveMonitors = {
    makeMonitor({
      id = 0, name = "eDP-1", width = 1366, height = 768, refreshRate = 60.01,
      scale = 1, x = 0, y = 0, availableModes = { "1366x768@60.01Hz" },
      hardwareDetails = { vrrCapable = false },
    }),
  }
  local h2 = makeMockHarness()
  h2.startService()
  local respond = h2.makeHyprResponder(liveMonitors, {}, {
    onGetOption = function()
      return { exitCode = 0, stdout = '{"option":"debug:disable_scale_checks","bool":true,"set":true}' }
    end,
  })
  h2.flushAsync(respond)
  assertEq(h2.meta().disableScaleChecks, true)
  assertEq(h2.state["monitors.list"][1].vrrCapable, false)

  h2.noctalia.state.set("monitors.cmd", {
    op = "apply", name = "eDP-1",
    snippet = 'hl.monitor({ output = "eDP-1", mode = "1366x768@60.01", position = "0x0", scale = 1.25, mirror = "", disabled = false, transform = 0 })',
  })
  h2.flushUntilSleep(respond)
  assertEq(h2.meta().status, h2.noctalia.tr("status_apply_unverified", { name = "eDP-1" }))
  assertTrue(string.find(h2.state["monitors.error"] or "", "eDP-1: scale (wanted 1.25, live 1)", 1, true) ~= nil)
end)

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
  process.exit(1)
end
