# noctalia-monitor-manager

Noctalia v5 plugin for Hyprland monitor layouts and workspace moves. Apply and
Revert affect the current session. **Save defaults** writes the current layout
to a single Lua file after you have applied and checked it.

## Layout

```
catalog.toml          source catalog (single plugin for now)
flake.nix             Nix devShell (lune, luau) and offline test check
monitors/             the plugin (id `nic/monitors`)
  plugin.toml
  codec.luau          shared rule codec, mode/geometry helpers, and draft validation
  service.luau        handles display events, saved defaults, auto-revert, and workspace moves
  panel.luau          board panel (id `nic/monitors:board`) with Displays and Advanced tabs
  widget.luau         bar widget summary, click opens the board
  translations/en.json
tests/
  run.luau            offline mock test suite (Lune)
```

## Develop

Add as a path source (repo root acts as the source dir):

```
noctalia msg plugins source add monitors-dev path /home/nic/Documents/programacion/noctalia-monitor-manager
```

Then enable `nic/monitors` in Settings → Plugins (or
`noctalia msg plugins enable nic/monitors`), add the widget from the bar
picker, and open the board with:

```
noctalia msg panel-toggle nic/monitors:board
```

`.luau` edits hot-reload; `plugin.toml` edits need a config reload.

## Load saved defaults

Put this in your `hyprland.lua`, or in its NixOS/Home Manager source:

```lua
local configHome = os.getenv("XDG_CONFIG_HOME")
if not configHome or configHome == "" then
  configHome = os.getenv("HOME") .. "/.config"
end
local loaded = pcall(dofile, configHome .. "/hypr/monitors-plugin.lua")
if not loaded then
  -- Put your fallback monitor rules here.
end
```

Use this file as the only source of rules for managed outputs. Apply the
layout in the panel, then click **Save defaults**. Unplugging a display does
not change the file. Saved rules match connectors, so a different display on
the same connector can inherit the saved settings. Hard disables are
session-only. **Copy Lua** exports panel drafts.

## Test

```
noctalia plugins lint monitors
nix develop -c lune run tests/run.luau
noctalia msg plugin nic/monitors:state all refresh
noctalia msg plugin nic/monitors:state all move "3 DP-1"
noctalia msg plugin nic/monitors:state all confirm
noctalia msg plugin nic/monitors:state all revert
```

## Notes

- Requires Hyprland 0.55+ with the **Lua config provider** (i.e. `hyprland.lua`).
  Applies go through `hyprctl eval 'hl.monitor({...})'` because `hyprctl keyword`
  is rejected by non-legacy parsers. Re-enables always send `disabled = false`
  explicitly (omitting it leaves the output off).
- The service reads monitors and workspaces in one batch at startup. Hotplug,
  config reload and listener reconnect trigger short delayed checks. There is
  no idle poll. Workspace events trigger grouped workspace reads.
- The listener needs `socat` or compatible `nc`. Use Refresh if a change
  produces no event. Automatic recovery checks display identity, mode and
  mirror source before restoring saved or verified session rules.
- After the service repairs an extended display that was mirrored or disabled,
  it moves back existing numbered workspaces last seen on that display. It
  restores the previously visible workspace if it still exists and Hyprland
  supports `set_workspace`. This runs once per repair. It does not recreate
  deleted workspaces or save their placement to disk.
- If automatic recovery stops after two attempts, check the panel before
  clicking Apply again. The error detail distinguishes a failed command, a
  failed verification read, a changed display identity, and a layout mismatch.
- `hyprctl monitors all -j` is the source of modes/geometry; reported mode
  strings have any `Hz` suffix stripped before use in rules. `mirrorOf` is
  `"none"` or a monitor *id* string, resolved to a name via the `id` field.
- Mirroring notes (all verified live): a mirror rule is minimal
  (`output` + `mirror` only; mode/position/scale are inherited from the
  source). A plain rule *without* the mirror field does **not** clear an
  active mirror — only `mirror = ""` unmirrors, so every extend snippet
  carries it explicitly. Applying rules can trigger an auto-relayout of
  auto-positioned outputs; the service refetches after every apply so the
  board always shows reality. Apply-all sends extend rules before mirror
  rules (a mirror whose source doesn't exist yet would silently apply as
  unmirrored); mirror targets must be connected and enabled, otherwise the
  card is skipped with a warning and the extend form is sent instead.
- Not affiliated with the Noctalia project.
