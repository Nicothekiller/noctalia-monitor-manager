# Noctalia Monitor Manager

`nic/monitors` is a Noctalia v5 Luau plugin for Hyprland 0.55+ with the Lua config provider. Apply and Revert are temporary. Save defaults writes the single managed `hypr/monitors-plugin.lua` file under the user's config directory.

- `monitors/service.luau`: event-driven display reads, apply/revert, saved defaults, recovery, and workspace moves. Restore only existing workspaces after verified display recovery.
- `monitors/panel.luau`: monitor controls and error details. `monitors/widget.luau`: bar summary. Put user-facing strings in `monitors/translations/en.json`.
- Run `noctalia plugins lint monitors` and `git diff --check`. Use mocks for recovery tests. Ask before changing live displays or workspaces. See [README.md](README.md) for local setup.

## Commit messages

Use Angular-style commit subjects: `type(scope): description`.
Use a short, lowercase imperative description without a final period.
Example: `fix(monitors): restore workspace focus after display recovery`.