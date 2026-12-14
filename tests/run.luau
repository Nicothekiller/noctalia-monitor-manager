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

  local noctalia
  noctalia = {
    getenv = function(key)
      if key == "XDG_CONFIG_HOME" then
        return "/home/test/.config"
      end
      return nil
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
      vfs[dst] = vfs[src]
      vfs[src] = nil
      return true, nil
    end,
    removeFile = function(path)
      vfs[path] = nil
      return true
    end,
    mkdirAll = function(_dir)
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
        if not ok then
          return nil, tostring(res)
        end
        return res, nil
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
        local list = watchers[key]
        if list then
          for _, cb in ipairs(list) do
            cb(val)
          end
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
    assert = assert,
    bit32 = bit32,
    error = error,
    getmetatable = getmetatable,
    ipairs = ipairs,
    math = math,
    next = next,
    pairs = pairs,
    pcall = pcall,
    select = select,
    setmetatable = setmetatable,
    string = string,
    table = table,
    tonumber = tonumber,
    tostring = tostring,
    type = type,
    unpack = unpack,
  }

  local moduleCache = {}
  local function loadRelative(path)
    assertEq(path, "./codec.luau", "unexpected require path")
    if moduleCache[path] then
      return moduleCache[path]
    end
    local codecEnv = setmetatable({ noctalia = noctalia }, { __index = STDLIB })
    local fn = luau.load(fs.readFile("monitors/codec.luau"), {
      debugName = "monitors/codec.luau",
      environment = codecEnv,
      injectGlobals = false,
    })
    local mod = fn()
    moduleCache[path] = mod
    return mod
  end

  local uiProxy = setmetatable({}, {
    __index = function(_, kind)
      return function(props, children)
        return { kind = kind, props = props, children = children }
      end
    end,
  })

  local serviceEnv = setmetatable({
    noctalia = noctalia,
    require = loadRelative,
  }, { __index = STDLIB })

  local panelEnv = setmetatable({
    noctalia = noctalia,
    require = loadRelative,
    ui = uiProxy,
    panel = {
      render = function(tree)
        lastRenderedTree = tree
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
      setGlyph = function(g)
        widgetState.glyph = g
      end,
      setText = function(t)
        widgetState.text = t
      end,
      setTooltip = function(tip)
        widgetState.tooltip = tip
      end,
    },
  }, { __index = STDLIB })

  local h = {
    state = state,
    vfs = vfs,
    asyncQueue = asyncQueue,
    noctalia = noctalia,
    serviceEnv = serviceEnv,
    panelEnv = panelEnv,
    loadCodec = function()
      return loadRelative("./codec.luau")
    end,
    startService = function()
      local fn = luau.load(fs.readFile("monitors/service.luau"), {
        debugName = "monitors/service.luau",
        environment = serviceEnv,
        injectGlobals = false,
      })
      fn()
    end,
    startPanel = function()
      local src = fs.readFile("monitors/panel.luau")
        .. "\nreturn { onOpen = onOpen, onRefreshClicked = onRefreshClicked, copyLuaFromBtn = copyLuaFromBtn, applyAllFromBtn = applyAllFromBtn, onConfirmLayout = onConfirmLayout }\n"
      local fn = luau.load(src, {
        debugName = "monitors/panel.luau",
        environment = panelEnv,
        injectGlobals = false,
      })
      return fn()
    end,
    startWidget = function()
      local fn = luau.load(fs.readFile("monitors/widget.luau"), {
        debugName = "monitors/widget.luau",
        environment = widgetEnv,
        injectGlobals = false,
      })
      fn()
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
        local res = handler(item.argv)
        if item.cb then
          item.cb(res)
        end
      end
    end,
    getLastTree = function()
      return lastRenderedTree
    end,
    getClipboard = function()
      return clipboardText
    end,
    wasPanelClosed = function()
      return panelClosed
    end,
  }
  return h
end

local function makeMonitor(overrides)
  local base = {
    id = 0,
    name = "DP-1",
    make = "Dell",
    model = "U2723QE",
    serial = "SER1",
    description = "Dell U2723QE [DP] [HDR]",
    focused = true,
    disabled = false,
    width = 3840,
    height = 2160,
    refreshRate = 60.0,
    x = 0,
    y = 0,
    scale = 1.5,
    transform = 0,
    vrr = false,
    availableModes = { "3840x2160@60.00Hz", "2560x1440@60.00Hz" },
    mirrorOf = "none",
    activeWorkspace = { id = 1, name = "1" },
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
  local batch = monJson .. "\n\n" .. wsJson .. "\n"
  local mOut, wOut = codec.splitBatchJson(batch)
  assertTrue(mOut ~= nil and wOut ~= nil, "splitBatchJson should succeed")
  local mDecoded = h.noctalia.json.decode(mOut)
  local wDecoded = h.noctalia.json.decode(wOut)
  assertEq(mDecoded[1].description, "Dell [HDMI] [DP]")
  assertEq(wDecoded[1].name, "1")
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
    output = "DP-1",
    mode = "3840x2160@60.00",
    position = "0x0",
    scale = 1.5,
    transform = 3,
    vrr = 2,
  })
  assertTrue(s ~= nil, "expected valid snippet")
  local parsed = codec.parseSnippet(s)
  assertTrue(parsed ~= nil, "expected snippet to parse")
  assertEq(parsed.output, "DP-1")
  assertEq(parsed.transform, 3)
  assertEq(parsed.vrr, 2)

  -- Legacy v0.4.0 format without transform/vrr still parses
  local legacy = 'hl.monitor({ output = "eDP-1", mode = "1920x1080@60.00", position = "auto", scale = 1, mirror = "", disabled = false })'
  local parsedLegacy = codec.parseSnippet(legacy)
  assertTrue(parsedLegacy ~= nil, "legacy snippet should parse")
  assertEq(parsedLegacy.transform, nil)
  assertEq(parsedLegacy.vrr, nil)

  -- Unsafe or self-mirroring rejected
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
  -- Extend must precede mirror
  assertEq(snippets[1].name, "eDP-1")
  assertEq(snippets[2].name, "HDMI-A-1")
end)

test("codec.validateDrafts rejects invalid custom X/Y and detects mirror cycles", function()
  local codec = makeMockHarness().loadCodec()
  local mons = {
    { name = "DP-1", disabled = false, width = 1920, height = 1080, refreshRate = 60, x = 0, y = 0, scale = 1, modes = {} },
    { name = "DP-2", disabled = false, width = 1920, height = 1080, refreshRate = 60, x = 1920, y = 0, scale = 1, modes = {} },
  }
  local badPos = {
    ["DP-1"] = { enabled = true, mirror = "", modeIdx = 0, scale = 1, posIdx = 5, customX = "abc", customY = "0" },
  }
  local snippets, _, err = codec.validateDrafts(mons, badPos)
  assertEq(snippets, nil)
  assertEq(err.key, "err_invalid_position")

  local cycle = {
    ["DP-1"] = { enabled = true, mirror = "DP-2", modeIdx = 0, scale = 1, posIdx = 0, customX = "0", customY = "0" },
    ["DP-2"] = { enabled = true, mirror = "DP-1", modeIdx = 0, scale = 1, posIdx = 0, customX = "0", customY = "0" },
  }
  local cSnippets, skipped, cErr = codec.validateDrafts(mons, cycle)
  assertEq(cErr, nil)
  assertEq(#cSnippets, 0)
  assertEq(#skipped, 2)
end)

-- Service tests
test("service auto-reverts after confirmation timeout and confirm_layout cancels it", function()
  local liveMonitors = {
    makeMonitor({ name = "DP-1", width = 1920, height = 1080, refreshRate = 60, scale = 1, availableModes = { "1920x1080@60.00Hz", "1280x720@60.00Hz" } }),
  }
  local liveWorkspaces = { { id = 1, name = "1", monitor = "DP-1" } }
  local evalCalls = {}

  local h = makeMockHarness()
  h.startService()

  local function respondHypr(argv)
    if argv[1] == "hyprctl" and argv[2] == "--batch" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) .. "\n\n" .. h.noctalia.json.encode(liveWorkspaces) .. "\n" }
    elseif argv[1] == "hyprctl" and argv[2] == "monitors" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) }
    elseif argv[1] == "hyprctl" and argv[2] == "workspaces" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveWorkspaces) }
    elseif argv[1] == "hyprctl" and argv[2] == "eval" then
      table.insert(evalCalls, argv[3])
      -- Simulate applying 1280x720 or reverting back to 1920x1080
      if string.find(argv[3], "1280x720", 1, true) then
        liveMonitors[1].width, liveMonitors[1].height = 1280, 720
      elseif string.find(argv[3], "1920x1080", 1, true) then
        liveMonitors[1].width, liveMonitors[1].height = 1920, 1080
      end
      return { exitCode = 0, stdout = "ok" }
    elseif argv[1] == "sleep" then
      return { exitCode = 0, stdout = "" }
    end
    return { exitCode = 1, stderr = "unexpected" }
  end

  -- Drain startup batch read
  h.flushAsync(respondHypr)
  assertEq(#h.state["monitors.list"], 1)

  -- Trigger apply (1280x720); step without draining sleep ticks to inspect countdown
  h.noctalia.state.set("monitors.cmd", {
    op = "apply",
    name = "DP-1",
    snippet = 'hl.monitor({ output = "DP-1", mode = "1280x720@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0 })',
  })

  -- Execute eval -> fetch -> fetchWorkspaces (leave sleep("1") in queue)
  local steps = 0
  while #h.asyncQueue > 0 and steps < 10 do
    if h.asyncQueue[1].argv[1] == "sleep" then
      break
    end
    local item = h.popAsync()
    item.cb(respondHypr(item.argv))
    steps += 1
  end
  assertTrue(h.state["monitors.confirm"] ~= nil and h.state["monitors.confirm"].active == true, "confirm banner should be active")
  assertEq(liveMonitors[1].width, 1280)

  -- Drain remaining countdown + auto-revert
  h.flushAsync(respondHypr)
  assertEq(h.state["monitors.confirm"], nil)
  assertEq(liveMonitors[1].width, 1920)
  assertEq(h.state["monitors.status"], h.noctalia.tr("status_auto_reverted"))

  -- Apply again and explicitly confirm
  h.noctalia.state.set("monitors.cmd", {
    op = "apply",
    name = "DP-1",
    snippet = 'hl.monitor({ output = "DP-1", mode = "1280x720@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0 })',
  })
  while #h.asyncQueue > 0 do
    if h.asyncQueue[1].argv[1] == "sleep" then
      break
    end
    local item = h.popAsync()
    item.cb(respondHypr(item.argv))
  end
  assertTrue(h.state["monitors.confirm"] ~= nil, "confirm should start again")
  h.noctalia.state.set("monitors.cmd", { op = "confirm_layout" })
  assertEq(h.state["monitors.confirm"], nil)
  assertEq(h.state["monitors.status"], h.noctalia.tr("status_confirmed"))
  h.flushAsync(respondHypr)
  assertEq(liveMonitors[1].width, 1280, "confirmed layout must not revert")
end)

test("service recovery repairs drifted monitor and restores workspaces", function()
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

  local movedCalls = {}
  local setWorkspaceCalls = {}
  local h = makeMockHarness({
    files = { ["/home/test/.config/hypr/monitors-plugin.lua"] = savedFile },
  })
  h.startService()

  local function respondHypr(argv)
    if argv[1] == "hyprctl" and argv[2] == "--batch" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) .. "\n\n" .. h.noctalia.json.encode(liveWorkspaces) .. "\n" }
    elseif argv[1] == "hyprctl" and argv[2] == "monitors" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) }
    elseif argv[1] == "hyprctl" and argv[2] == "workspaces" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveWorkspaces) }
    elseif argv[1] == "hyprctl" and argv[2] == "eval" then
      if string.find(argv[3], "set_workspace", 1, true) then
        table.insert(setWorkspaceCalls, argv[3])
        liveWorkspaces[3].monitor = "DP-1"
      elseif string.find(argv[3], 'output = "DP-1"', 1, true) then
        liveMonitors[2].disabled = false
        liveMonitors[2].mirrorOf = "none"
        liveMonitors[2].width, liveMonitors[2].height = 2560, 1440
        liveMonitors[2].x, liveMonitors[2].y = 1920, 0
      end
      return { exitCode = 0, stdout = "ok" }
    elseif argv[1] == "hyprctl" and argv[2] == "dispatch" then
      table.insert(movedCalls, argv[3])
      liveWorkspaces[2].monitor = "DP-1"
      return { exitCode = 0, stdout = "ok" }
    elseif argv[1] == "sleep" then
      return { exitCode = 0, stdout = "" }
    end
    return { exitCode = 1, stderr = "unexpected" }
  end

  h.flushAsync(respondHypr)

  -- Simulate DP-1 temporarily disabled and its workspaces displaced onto eDP-1
  liveMonitors[2].disabled = true
  liveMonitors[2].width, liveMonitors[2].height = 0, 0
  liveWorkspaces[2].monitor = "eDP-1"
  liveWorkspaces[3].monitor = "eDP-1"
  h.emitStream("monitoraddedv2>>1,DP-1,Dell")
  h.flushAsync(respondHypr)

  assertEq(liveMonitors[2].disabled, false)
  assertEq(#movedCalls, 1)
  assertEq(#setWorkspaceCalls, 1)
  assertEq(h.state["monitors.status"], h.noctalia.tr("status_restored", { name = "DP-1" }))
end)

test("service saveDefaults rejects disabled displays and preserves disconnected mirror", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "eDP-1", width = 1920, height = 1080, refreshRate = 60, scale = 1, availableModes = { "1920x1080@60.00Hz" } }),
    makeMonitor({ id = 1, name = "HDMI-A-1", serial = "SER3", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 1920, y = 0, availableModes = { "1920x1080@60.00Hz" } }),
  }
  local savedFile = "-- Generated by Noctalia Monitor Manager.\n"
    .. 'hl.monitor({ output = "eDP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false })\n'
    .. 'if hl.get_monitor("DP-9") then hl.monitor({ output = "HDMI-A-1", mirror = "DP-9" }) end\n'

  local h = makeMockHarness({
    files = { ["/home/test/.config/hypr/monitors-plugin.lua"] = savedFile },
  })
  h.startService()

  local function respondHypr(argv)
    if argv[1] == "hyprctl" and argv[2] == "--batch" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) .. "\n\n[]" }
    elseif argv[1] == "hyprctl" and argv[2] == "monitors" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) }
    elseif argv[1] == "hyprctl" and argv[2] == "workspaces" then
      return { exitCode = 0, stdout = "[]" }
    end
    return { exitCode = 0, stdout = "" }
  end

  h.flushAsync(respondHypr)
  h.noctalia.state.set("monitors.cmd", { op = "save_defaults" })
  h.flushAsync(respondHypr)

  local written = h.vfs["/home/test/.config/hypr/monitors-plugin.lua"] or ""
  assertTrue(string.find(written, 'if hl.get_monitor("DP-9") then hl.monitor({ output = "HDMI-A-1", mirror = "DP-9" }) end', 1, true) ~= nil,
    "disconnected mirror default should be preserved")

  -- Disabled monitor must block save_defaults
  liveMonitors[2].disabled = true
  h.noctalia.state.set("monitors.cmd", { op = "save_defaults" })
  h.flushAsync(respondHypr)
  assertTrue(string.find(h.state["monitors.error"] or "", h.noctalia.tr("err_save_disabled"), 1, true) ~= nil,
    "disabled monitor should fail save_defaults")
end)

test("service recovery stops after two failed attempts and moveWorkspace clears error", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "DP-1", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, availableModes = { "1920x1080@60.00Hz", "1280x720@60.00Hz" } }),
  }
  local liveWorkspaces = { { id = 1, name = "1", monitor = "DP-1" } }
  local savedFile = "-- Generated by Noctalia Monitor Manager.\n"
    .. 'hl.monitor({ output = "DP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0 })\n'

  local h = makeMockHarness({
    files = { ["/home/test/.config/hypr/monitors-plugin.lua"] = savedFile },
  })
  h.startService()

  local function respondHypr(argv)
    if argv[1] == "hyprctl" and argv[2] == "--batch" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) .. "\n\n" .. h.noctalia.json.encode(liveWorkspaces) .. "\n" }
    elseif argv[1] == "hyprctl" and argv[2] == "monitors" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) }
    elseif argv[1] == "hyprctl" and argv[2] == "workspaces" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveWorkspaces) }
    elseif argv[1] == "hyprctl" and argv[2] == "eval" then
      -- Return exitCode=0 but leave monitor mismatched so verification fails twice
      return { exitCode = 0, stdout = "ok" }
    elseif argv[1] == "hyprctl" and argv[2] == "dispatch" then
      return { exitCode = 0, stdout = "ok" }
    elseif argv[1] == "sleep" then
      return { exitCode = 0, stdout = "" }
    end
    return { exitCode = 1, stderr = "unexpected" }
  end

  h.flushAsync(respondHypr)
  liveMonitors[1].width, liveMonitors[1].height = 1280, 720
  h.emitStream("configreloaded>>")
  h.flushAsync(respondHypr)

  assertEq(h.state["monitors.status"], h.noctalia.tr("status_restore_failed", { name = "DP-1" }))
  assertEq(
    h.state["monitors.error"],
    h.noctalia.tr("err_restore_mismatch", { detail = "mode (wanted 1920x1080@60.00, live 1280x720@60.00)" })
  )

  -- Successful moveWorkspace should clear stale error
  h.noctalia.state.set("monitors.cmd", { op = "move", ws = "1", monitor = "DP-1" })
  h.flushAsync(respondHypr)
  assertEq(h.state["monitors.error"], nil)
  assertEq(h.state["monitors.status"], h.noctalia.tr("status_moved", { ws = "1", monitor = "DP-1" }))
end)

-- Panel tests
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

test("panel renders Displays and Advanced tabs, snaps mixed-DPI custom position, and resyncs on Refresh", function()
  local h = makeMockHarness()
  h.state["monitors.list"] = {
    {
      name = "DP-1",
      make = "Dell",
      model = "U2723QE",
      description = "Dell U2723QE",
      focused = true,
      disabled = false,
      width = 3840,
      height = 2160,
      refreshRate = 60,
      x = 0,
      y = 0,
      scale = 1.5,
      transform = 0,
      vrr = false,
      modes = { "3840x2160@60.00" },
      mirroredFrom = nil,
    },
    {
      name = "DP-2",
      make = "LG",
      model = "27GL850",
      description = "LG 27GL850",
      focused = false,
      disabled = false,
      width = 1920,
      height = 1080,
      refreshRate = 60,
      x = 2560,
      y = 0,
      scale = 1,
      transform = 1,
      vrr = true,
      modes = { "1920x1080@60.00" },
      mirroredFrom = nil,
    },
  }
  h.state["monitors.workspaces"] = { { id = 1, name = "1", monitor = "DP-1" } }
  local p = h.startPanel()
  p.onOpen()
  assertTrue(h.getLastTree() ~= nil, "panel should render on open")

  -- Switch to Advanced tab and edit transform + VRR on DP-1
  local advBtn = findNode(h.getLastTree(), function(n)
    return n.kind == "button" and n.props and n.props.text == h.noctalia.tr("tab_advanced")
  end)
  assertTrue(advBtn ~= nil, "Advanced tab button should exist")
  advBtn.props.onClick()
  local advSelect = findNode(h.getLastTree(), function(n)
    return n.kind == "select" and n.props and n.props.options and n.props.options[2] == h.noctalia.tr("transform_1")
  end)
  assertTrue(advSelect ~= nil, "Transform selector should render in Advanced tab")
  advSelect.props.onChange(1) -- 90 degrees (transform = 1)

  p.copyLuaFromBtn()
  assertTrue(string.find(h.getClipboard() or "", "transform = 1", 1, true) ~= nil, "Copy Lua should preserve Advanced tab edits")

  -- Switch to Displays tab, set DP-1 position to custom, and snap Right of rotated DP-2
  local displaysBtn = findNode(h.getLastTree(), function(n)
    return n.kind == "button" and n.props and n.props.text == h.noctalia.tr("tab_displays")
  end)
  displaysBtn.props.onClick()
  local posSelect = findNode(h.getLastTree(), function(n)
    return n.kind == "select" and n.props and n.props.options and n.props.options[6] == "custom"
  end)
  assertTrue(posSelect ~= nil, "Position selector should render on Displays tab")
  posSelect.props.onChange(5)
  local snapRightBtn = findNode(h.getLastTree(), function(n)
    return n.kind == "button" and n.props and n.props.text == h.noctalia.tr("snap_right")
  end)
  assertTrue(snapRightBtn ~= nil, "Snap Right button should appear for custom position")
  snapRightBtn.props.onClick()
  p.copyLuaFromBtn()
  assertTrue(string.find(h.getClipboard() or "", 'position = "3640x0"', 1, true) ~= nil,
    "Snap Right relative to rotated DP-2 should compute 2560 + 1080 = 3640")

  -- Unedited DP-2 should auto-sync when its live coordinates change on monitors.list
  local nextList = {}
  for i, mon in ipairs(h.state["monitors.list"]) do
    local copy = {}
    for k, v in pairs(mon) do
      copy[k] = v
    end
    nextList[i] = copy
  end
  nextList[2].x = 0
  h.noctalia.state.set("monitors.list", nextList)
  p.copyLuaFromBtn()
  assertTrue(string.find(h.getClipboard() or "", 'output = "DP-2", mode = "1920x1080@60.00", position = "0x0"', 1, true) ~= nil,
    "Unedited sibling draft should sync to explicit 0x0 when Hyprland moves it to 0x0")

  -- Trigger Refresh and simulate service publishing monitors.list + monitors.resync
  p.onRefreshClicked()
  assertEq(h.state["monitors.cmd"].op, "refresh")
  assertEq(h.state["monitors.cmd"].resync, true)
  h.state["monitors.list"][1].scale = 2
  h.noctalia.state.set("monitors.list", h.state["monitors.list"])
  h.noctalia.state.set("monitors.resync", { seq = 1, names = { "DP-1", "DP-2" } })

  p.copyLuaFromBtn()
  assertTrue(string.find(h.getClipboard() or "", "scale = 2", 1, true) ~= nil, "Refresh should resync drafts to newly fetched monitors")
end)

test("service resyncs auto-relayouted sibling monitor, preserves VRR mode, and keeps confirm timer on failed save", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "eDP-1", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 3200, y = 0, availableModes = { "1920x1080@60.00Hz" } }),
    makeMonitor({ id = 1, name = "HDMI-A-1", serial = "SER2", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, availableModes = { "1920x1080@60.00Hz" } }),
  }
  local h = makeMockHarness()
  h.startService()

  local evalSnippets = {}
  local function respondHypr(argv)
    if argv[1] == "hyprctl" and argv[2] == "--batch" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) .. "\n\n[]" }
    elseif argv[1] == "hyprctl" and argv[2] == "monitors" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) }
    elseif argv[1] == "hyprctl" and argv[2] == "workspaces" then
      return { exitCode = 0, stdout = "[]" }
    elseif argv[1] == "hyprctl" and argv[2] == "eval" then
      table.insert(evalSnippets, argv[3])
      if string.find(argv[3], 'output = "HDMI-A-1"', 1, true) and string.find(argv[3], 'position = "auto-right"', 1, true) then
        -- Simulate Hyprland auto-relayout moving eDP-1 from 3200x0 to 0x0
        liveMonitors[1].x = 0
        liveMonitors[2].x = 1920
      elseif string.find(argv[3], "vrr = -1", 1, true) then
        liveMonitors[2].vrr = false
      elseif string.find(argv[3], "vrr = 1", 1, true) then
        liveMonitors[2].vrr = true
      end
      return { exitCode = 0, stdout = "ok" }
    elseif argv[1] == "sleep" then
      return { exitCode = 0, stdout = "" }
    end
    return { exitCode = 1, stderr = "unexpected" }
  end

  h.flushAsync(respondHypr)

  -- Apply HDMI-A-1 with auto-right and vrr = 2 (fullscreen only)
  h.noctalia.state.set("monitors.cmd", {
    op = "apply",
    name = "HDMI-A-1",
    snippet = 'hl.monitor({ output = "HDMI-A-1", mode = "1920x1080@60.00", position = "auto-right", scale = 1, mirror = "", disabled = false, transform = 0, vrr = 2 })',
  })

  while #h.asyncQueue > 0 do
    if h.asyncQueue[1].argv[1] == "sleep" then
      break
    end
    local item = h.popAsync()
    item.cb(respondHypr(item.argv))
  end

  -- Sibling eDP-1 moved from 3200x0 to 0x0, so resync must include BOTH HDMI-A-1 and eDP-1
  local resync = h.state["monitors.resync"]
  assertTrue(resync ~= nil and table.find(resync.names, "HDMI-A-1") ~= nil, "resync should include applied HDMI-A-1")
  assertTrue(table.find(resync.names, "eDP-1") ~= nil, "resync should include auto-relayouted eDP-1")
  -- monitors.list must preserve configured vrrMode = 2 on HDMI-A-1
  assertEq(h.state["monitors.list"][2].vrrMode, 2)
  assertEq(h.loadCodec().initDraft(h.state["monitors.list"][2]).vrr, 2)

  -- Failed save_defaults (because eDP-1 is disabled) must NOT cancel the active confirm countdown
  liveMonitors[1].disabled = true
  h.noctalia.state.set("monitors.cmd", { op = "save_defaults" })
  while #h.asyncQueue > 0 do
    if h.asyncQueue[1].argv[1] == "sleep" then
      break
    end
    local item = h.popAsync()
    item.cb(respondHypr(item.argv))
  end
  assertTrue(h.state["monitors.confirm"] ~= nil and h.state["monitors.confirm"].active == true,
    "failed save_defaults must not cancel auto-revert timer")

  -- Drain countdown -> auto-revert sends vrr = -1 to reset HDMI-A-1 back to global
  h.flushAsync(respondHypr)
  local sawResetVrr = false
  for _, s in ipairs(evalSnippets) do
    if string.find(s, "vrr = -1", 1, true) then
      sawResetVrr = true
    end
  end
  assertTrue(sawResetVrr, "revert should emit vrr = -1 to reset VRR back to global")
end)

test("codec mirror snippets include disabled = false, legacy mirrors parse, and orderRules orders extend before mirror", function()
  local codec = makeMockHarness().loadCodec()
  local m = codec.buildSnippet({ output = "eDP-1", mirror = "DP-1" })
  assertEq(m, 'hl.monitor({ output = "eDP-1", mirror = "DP-1", disabled = false })')
  local parsedNew = codec.parseSnippet(m)
  assertTrue(parsedNew ~= nil and parsedNew.mirror == "DP-1" and parsedNew.disabled == false)

  local legacyMirror = 'hl.monitor({ output = "eDP-1", mirror = "DP-1" })'
  local parsedLegacy = codec.parseSnippet(legacyMirror)
  assertTrue(parsedLegacy ~= nil and parsedLegacy.mirror == "DP-1" and parsedLegacy.disabled == false)

  local ordered = codec.orderRules({
    { name = "eDP-1", snippet = m },
    { name = "DP-1", snippet = 'hl.monitor({ output = "DP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false })' },
  })
  assertEq(ordered[1].name, "DP-1")
  assertEq(ordered[2].name, "eDP-1")
end)

test("service preserves confirm/snapshot across monitorremovedv2, orders revert extend-before-mirror, and restores desired/vrrMode", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "eDP-1", serial = "SER1", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, mirrorOf = "1", availableModes = { "1920x1080@60.00Hz" } }),
    makeMonitor({ id = 1, name = "DP-1", serial = "SER2", width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, vrr = false, availableModes = { "1920x1080@60.00Hz" } }),
  }
  local savedFile = "-- Generated by Noctalia Monitor Manager.\n"
    .. 'hl.monitor({ output = "DP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0, vrr = 2 })\n'
    .. 'if hl.get_monitor("DP-1") then hl.monitor({ output = "eDP-1", mirror = "DP-1", disabled = false }) end\n'

  local h = makeMockHarness({
    files = { ["/home/test/.config/hypr/monitors-plugin.lua"] = savedFile },
  })
  h.startService()

  local evalOrder = {}
  local failNextEval = false
  local function respondHypr(argv)
    if argv[1] == "hyprctl" and argv[2] == "--batch" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) .. "\n\n[]" }
    elseif argv[1] == "hyprctl" and argv[2] == "monitors" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) }
    elseif argv[1] == "hyprctl" and argv[2] == "workspaces" then
      return { exitCode = 0, stdout = "[]" }
    elseif argv[1] == "hyprctl" and argv[2] == "eval" then
      table.insert(evalOrder, argv[3])
      if failNextEval then
        failNextEval = false
        return { exitCode = 1, stderr = "transient error" }
      end
      if string.find(argv[3], 'output = "DP-1"', 1, true) then
        liveMonitors[2].disabled = string.find(argv[3], "disabled = true", 1, true) ~= nil
      elseif string.find(argv[3], 'output = "eDP-1"', 1, true) then
        if string.find(argv[3], 'mirror = "DP-1"', 1, true) then
          liveMonitors[1].disabled = false
          liveMonitors[1].mirrorOf = "1"
        end
      end
      return { exitCode = 0, stdout = "ok" }
    elseif argv[1] == "sleep" then
      return { exitCode = 0, stdout = "" }
    end
    return { exitCode = 1, stderr = "unexpected" }
  end

  h.flushAsync(respondHypr)
  assertEq(h.state["monitors.list"][2].vrrMode, 2)

  -- Disable DP-1 and fire monitorremovedv2 both during apply and right after confirm starts
  h.noctalia.state.set("monitors.cmd", {
    op = "apply",
    name = "DP-1",
    snippet = 'hl.monitor({ output = "DP-1", disabled = true })',
  })
  local first = h.popAsync()
  first.cb(respondHypr(first.argv))
  h.emitStream("monitorremovedv2>>1,DP-1,Dell")
  while #h.asyncQueue > 0 do
    if h.asyncQueue[1].argv[1] == "sleep" then
      break
    end
    local item = h.popAsync()
    item.cb(respondHypr(item.argv))
  end
  assertTrue(h.state["monitors.confirm"] ~= nil and h.state["monitors.confirm"].active == true,
    "monitorremovedv2 during apply must not suppress confirm countdown")

  h.emitStream("monitorremovedv2>>1,DP-1,Dell")
  assertTrue(h.state["monitors.confirm"] ~= nil and h.state["monitors.confirm"].active == true,
    "delayed monitorremovedv2 must not cancel active confirm countdown")

  -- First manual revert fails transiently -> snapshot must be retained for retry
  evalOrder = {}
  failNextEval = true
  h.noctalia.state.set("monitors.cmd", { op = "revert" })
  while #h.asyncQueue > 0 do
    local item = h.popAsync()
    item.cb(respondHypr(item.argv))
  end
  assertTrue(h.state["monitors.error"] ~= nil, "failed revert should set error")

  -- Retry revert succeeds: DP-1 (extend) must be applied BEFORE eDP-1 (mirror)
  evalOrder = {}
  h.noctalia.state.set("monitors.cmd", { op = "revert" })
  h.flushAsync(respondHypr)
  assertEq(h.state["monitors.status"], h.noctalia.tr("status_reverted"))
  assertTrue(string.find(evalOrder[1] or "", 'output = "DP-1"', 1, true) ~= nil, "extend source must be reverted before mirror")
  assertTrue(string.find(evalOrder[2] or "", 'output = "eDP-1"', 1, true) ~= nil, "mirror must be reverted after source")
  assertTrue(string.find(evalOrder[2] or "", "disabled = false", 1, true) ~= nil, "mirror revert must explicitly pass disabled = false")
  assertEq(h.state["monitors.list"][2].vrrMode, 2, "revert must restore prior desired vrrMode")
end)

test("service saveDefaults updates stale desired, handles unidentifiable monitor, and apply verifies disabled EDID recovery", function()
  local liveMonitors = {
    makeMonitor({ id = 0, name = "DP-1", make = "", model = "", serial = "", description = "", disabled = true, width = 0, height = 0, refreshRate = 0, scale = 1, availableModes = { "1920x1080@60.00Hz", "2560x1440@60.00Hz" } }),
    makeMonitor({ id = 1, name = "HEADLESS-1", make = "", model = "", serial = "", description = "", disabled = false, width = 1920, height = 1080, refreshRate = 60, scale = 1, x = 0, y = 0, availableModes = { "1920x1080@60.00Hz" } }),
  }
  local h = makeMockHarness()
  h.startService()

  local function respondHypr(argv)
    if argv[1] == "hyprctl" and argv[2] == "--batch" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) .. "\n\n[]" }
    elseif argv[1] == "hyprctl" and argv[2] == "monitors" then
      return { exitCode = 0, stdout = h.noctalia.json.encode(liveMonitors) }
    elseif argv[1] == "hyprctl" and argv[2] == "workspaces" then
      return { exitCode = 0, stdout = "[]" }
    elseif argv[1] == "hyprctl" and argv[2] == "eval" then
      if string.find(argv[3], 'output = "DP-1"', 1, true) then
        liveMonitors[1].disabled = false
        liveMonitors[1].make = "Dell"
        liveMonitors[1].model = "U2723QE"
        liveMonitors[1].serial = "SER-NEW"
        liveMonitors[1].description = "Dell U2723QE"
        liveMonitors[1].width = 1920
        liveMonitors[1].height = 1080
        liveMonitors[1].refreshRate = 60
      end
      return { exitCode = 0, stdout = "ok" }
    elseif argv[1] == "sleep" then
      return { exitCode = 0, stdout = "" }
    end
    return { exitCode = 1, stderr = "unexpected" }
  end

  h.flushAsync(respondHypr)

  -- Re-enabling DP-1 (which had empty EDID while disabled) must verify cleanly
  h.noctalia.state.set("monitors.cmd", {
    op = "apply",
    name = "DP-1",
    snippet = 'hl.monitor({ output = "DP-1", mode = "1920x1080@60.00", position = "0x0", scale = 1, mirror = "", disabled = false, transform = 0 })',
  })
  while #h.asyncQueue > 0 do
    if h.asyncQueue[1].argv[1] == "sleep" then
      break
    end
    local item = h.popAsync()
    item.cb(respondHypr(item.argv))
  end
  assertEq(h.state["monitors.status"], h.noctalia.tr("status_applied", { name = "DP-1" }))
  h.noctalia.state.set("monitors.cmd", { op = "confirm_layout" })

  -- Silent refresh while writing/reading must not clobber status with status_busy
  h.noctalia.state.set("monitors.cmd", { op = "refresh", silent = true })
  assertEq(h.state["monitors.status"], h.noctalia.tr("status_confirmed"))
  h.flushAsync(respondHypr)

  -- Change DP-1 externally to 2560x1440 and save defaults (including unidentifiable HEADLESS-1)
  liveMonitors[1].width, liveMonitors[1].height = 2560, 1440
  h.noctalia.state.set("monitors.cmd", { op = "save_defaults" })
  h.flushAsync(respondHypr)
  assertEq(h.state["monitors.error"], nil)
  assertEq(h.state["monitors.status"], h.noctalia.tr("status_saved"))

  -- Subsequent config reload must NOT revert DP-1 back to stale 1920x1080
  h.emitStream("configreloaded>>")
  h.flushAsync(respondHypr)
  assertEq(liveMonitors[1].width, 2560, "desired target must be updated after save_defaults")
end)

test("panel excludes mirrored monitors from workspaces, orders Copy Lua, resets mirror draft safely, and widget formats tooltips", function()
  local cfg = { show_special = false }
  local h = makeMockHarness({ config = cfg })
  h.state["monitors.list"] = {
    {
      name = "eDP-1", make = "BOE", model = "Panel", description = "BOE Panel",
      focused = false, disabled = false, width = 1920, height = 1080, refreshRate = 60,
      x = 0, y = 0, scale = 1, transform = 0, vrr = false, modes = { "1920x1080@60.00" },
      mirroredFrom = "DP-1",
    },
    {
      name = "DP-1", make = "Dell", model = "U2723QE", description = "Dell U2723QE",
      focused = true, disabled = false, width = 3840, height = 2160, refreshRate = 60,
      x = 0, y = 0, scale = 1.2000000000000002, transform = 0, vrr = false, modes = { "3840x2160@60.00" },
      mirroredFrom = nil,
    },
    {
      name = "HDMI-A-1", make = "LG", model = "TV", description = "LG TV",
      focused = false, disabled = true, width = 0, height = 0, refreshRate = 0,
      x = 0, y = 0, scale = 1, transform = 0, vrr = false, modes = {},
      mirroredFrom = nil,
    },
  }
  h.state["monitors.workspaces"] = {
    { id = 1, name = "1", monitor = "DP-1" },
    { id = -98, name = "special:magic", monitor = "DP-1" },
  }

  local w = h.startWidget()
  assertTrue(string.find(w.tooltip or "", "s=1.2 (1 ws)", 1, true) ~= nil, "widget should format scale cleanly and exclude special ws when show_special=false")
  assertTrue(string.find(w.tooltip or "", "HDMI-A-1 (disabled)", 1, true) ~= nil, "widget should label disabled monitors cleanly")

  local p = h.startPanel()
  p.onOpen()
  assertEq(h.state["monitors.cmd"].silent, true, "onOpen refresh should be silent")

  -- Mirrored eDP-1 must NOT appear as a workspace dropZone
  local mirroredCol = findNode(h.getLastTree(), function(n)
    return n.kind == "dropZone" and n.props and n.props.value == "eDP-1"
  end)
  assertEq(mirroredCol, nil, "mirrored monitor should not render a workspace column")

  -- Copy Lua must order extend (DP-1) before guarded mirror (eDP-1)
  p.copyLuaFromBtn()
  local clip = h.getClipboard() or ""
  local dpIdx = string.find(clip, 'output = "DP-1"', 1, true)
  local edpIdx = string.find(clip, 'if hl.get_monitor("DP-1") then hl.monitor({ output = "eDP-1", mirror = "DP-1", disabled = false }) end', 1, true)
  assertTrue(dpIdx ~= nil and edpIdx ~= nil and dpIdx < edpIdx, "Copy Lua must place extend rules before guarded mirror rules")

  -- Disabling DP-1 clears eDP-1 mirror; clicking Reset on eDP-1 must NOT re-attach invalid mirror DP-1
  local dpCard = findNode(h.getLastTree(), function(n)
    return n.kind == "column" and n.props and n.props.key == "card-DP-1"
  end)
  local dpToggle = findNode(dpCard, function(n) return n.kind == "toggle" end)
  dpToggle.props.onChange(false)
  local edpCard = findNode(h.getLastTree(), function(n)
    return n.kind == "column" and n.props and n.props.key == "card-eDP-1"
  end)
  local resetBtn = findNode(edpCard, function(n)
    return n.kind == "button" and n.props and n.props.text == h.noctalia.tr("reset")
  end)
  assertTrue(resetBtn ~= nil, "Reset button should appear on eDP-1 after dependent mirror cleared")
  resetBtn.props.onClick()
  p.copyLuaFromBtn()
  assertTrue(string.find(h.getClipboard() or "", 'mirror = "DP-1"', 1, true) == nil,
    "Resetting eDP-1 while DP-1 is disabled in draft must not re-enable invalid mirror")

  -- Toggling show_special in config should take effect on next onOpen()
  cfg.show_special = true
  p.onOpen()
  local specialChip = findNode(h.getLastTree(), function(n)
    return n.kind == "dragSource" and n.props and n.props.payload == "-98"
  end)
  assertTrue(specialChip ~= nil, "show_special config update should take effect on panel open")
end)

test("scale pre-validation, vrrCapable gating, and mismatch reason reporting", function()
  local h = makeMockHarness()
  local codec = h.loadCodec()

  -- 1366x768 only divides cleanly by 0.5, 1, 2 in 0.05 steps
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
    modes = { "1366x768@60.01" }, mirroredFrom = nil,
  }
  local badDraft = {
    enabled = true, mirror = "", modeIdx = 3, scale = 1.25, posIdx = 5,
    customX = "0", customY = "0", transform = 0, vrr = -1,
  }
  local snip, errKey, detail = codec.draftToSnippet(edp, badDraft, { ["eDP-1"] = badDraft }, { disableScaleChecks = false })
  assertEq(snip, nil)
  assertEq(errKey, "err_invalid_scale")
  assertEq(detail.valid, "0.5, 1, 2")

  -- Allowed when disableScaleChecks = true, and omits vrr when vrrCapable = false
  local allowedSnip, allowedErr = codec.draftToSnippet(edp, badDraft, { ["eDP-1"] = badDraft }, { disableScaleChecks = true })
  assertEq(allowedErr, nil)
  assertTrue(allowedSnip ~= nil and string.find(allowedSnip, "scale = 1.25", 1, true) ~= nil)
  assertTrue(string.find(allowedSnip, "vrr =", 1, true) == nil, "vrr should be omitted for vrrCapable=false monitor")

  -- Panel hides VRR dropdown for vrrCapable=false and warns on invalid scale
  h.state["monitors.list"] = { edp }
  h.state["monitors.workspaces"] = {}
  local p = h.startPanel()
  p.onOpen()
  local advBtn = findNode(h.getLastTree(), function(n)
    return n.kind == "button" and n.props and n.props.text == h.noctalia.tr("tab_advanced")
  end)
  advBtn.props.onClick()
  local vrrUnsupported = findNode(h.getLastTree(), function(n)
    return n.kind == "label" and n.props and n.props.text == h.noctalia.tr("vrr_unsupported")
  end)
  assertTrue(vrrUnsupported ~= nil, "Advanced tab should show vrr_unsupported label when vrrCapable is false")
  local vrrSelect = findNode(h.getLastTree(), function(n)
    return n.kind == "select" and n.props and n.props.options and n.props.options[1] == h.noctalia.tr("vrr_unset")
  end)
  assertEq(vrrSelect, nil, "VRR select dropdown should be hidden when vrrCapable is false")

  -- Service surfaces exact mismatch reason on unverified apply and reads disable_scale_checks
  local liveMonitors = {
    makeMonitor({
      id = 0, name = "eDP-1", width = 1366, height = 768, refreshRate = 60.01,
      scale = 1, x = 0, y = 0, availableModes = { "1366x768@60.01Hz" },
      hardwareDetails = { vrrCapable = false },
    }),
  }
  local h2 = makeMockHarness()
  h2.startService()
  local function respondHypr(argv)
    if argv[1] == "hyprctl" and argv[2] == "getoption" then
      return { exitCode = 0, stdout = '{"option":"debug:disable_scale_checks","bool":true,"set":true}' }
    elseif argv[1] == "hyprctl" and argv[2] == "--batch" then
      return { exitCode = 0, stdout = h2.noctalia.json.encode(liveMonitors) .. "\n\n[]" }
    elseif argv[1] == "hyprctl" and argv[2] == "monitors" then
      return { exitCode = 0, stdout = h2.noctalia.json.encode(liveMonitors) }
    elseif argv[1] == "hyprctl" and argv[2] == "workspaces" then
      return { exitCode = 0, stdout = "[]" }
    elseif argv[1] == "hyprctl" and argv[2] == "eval" then
      -- Simulate Hyprland snapping scale 1.25 back to 1
      return { exitCode = 0, stdout = "ok" }
    elseif argv[1] == "sleep" then
      return { exitCode = 0, stdout = "" }
    end
    return { exitCode = 1, stderr = "unexpected" }
  end
  h2.flushAsync(respondHypr)
  assertEq(h2.state["monitors.disableScaleChecks"], true)
  assertEq(h2.state["monitors.list"][1].vrrCapable, false)

  h2.noctalia.state.set("monitors.cmd", {
    op = "apply",
    name = "eDP-1",
    snippet = 'hl.monitor({ output = "eDP-1", mode = "1366x768@60.01", position = "0x0", scale = 1.25, mirror = "", disabled = false, transform = 0 })',
  })
  while #h2.asyncQueue > 0 do
    if h2.asyncQueue[1].argv[1] == "sleep" then
      break
    end
    local item = h2.popAsync()
    item.cb(respondHypr(item.argv))
  end
  assertEq(h2.state["monitors.status"], h2.noctalia.tr("status_apply_unverified", { name = "eDP-1" }))
  assertTrue(
    string.find(h2.state["monitors.error"] or "", "eDP-1: scale (wanted 1.25, live 1)", 1, true) ~= nil,
    "unverified apply should surface exact scale mismatch detail"
  )
end)

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
  process.exit(1)
end
