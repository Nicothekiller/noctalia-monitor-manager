# Noctalia Monitor Manager

`nic/monitors` is a Noctalia v5 Luau plugin for Hyprland 0.55+ with the Lua config provider. Display changes are runtime-only. Keep settings in memory and use `hyprctl eval` to apply them.

- `monitors/service.luau`: display reads, apply/revert, recovery, and workspace moves. Keep the periodic fallback for changes that Hyprland IPC does not report. Restore only existing workspaces after verified display recovery.
- `monitors/panel.luau`: monitor controls and error details. `monitors/widget.luau`: bar summary. Put user-facing strings in `monitors/translations/en.json`.
- Run `noctalia plugins lint monitors` and `git diff --check`. Use mocks for recovery tests. Ask before changing live displays or workspaces. See [README.md](README.md) for local setup.

## Commit messages

Use Angular-style commit subjects: `type(scope): description`.
Use a short, lowercase imperative description without a final period.
Example: `fix(monitors): restore workspace focus after display recovery`.