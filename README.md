# Rex Plugins

For [Rex](https://www.superlogical.com/rex) on macOS. [Confirm before closing an idle agent](#confirm_close), [quote a selection](#quote_selection) or [check quotas](#usage).

## Install

Install on the Mac where you press the keys. Clone the repository beside your Rex `init.lua` (usually in `~/.config/rex`).

```sh
git clone https://github.com/Entwining/rex-plugins.git ~/.config/rex/rex-plugins
```

Or download just one plugin beside `init.lua`.

```sh
curl -fL --create-dirs -o ~/.config/rex/quote_selection.lua https://raw.githubusercontent.com/Entwining/rex-plugins/main/quote_selection.lua
```

Add the snippets you want to `init.lua`. For a single file, omit `rex-plugins.` from the module name, as in `require("quote_selection")`.

Run `rex config reload`, then press ⇧⌘P and search for the action title below. Skip the `rex.bind` lines to use the command palette alone. After a pull or a fresh download, reload again.

## Plugins

### `confirm_close`

**Close Pane with Confirmation** and **Close Tab with Confirmation** [ask before closing an idle agent or pager](https://github.com/Entwining/rex-plugins/issues/1). An idle shell closes immediately.

```lua
require("rex-plugins.confirm_close")
rex.bind("ctrl+cmd+w", "confirm_close")
rex.bind("ctrl+alt+cmd+w", "confirm_close_tab")
```

To put confirmation on the [standard close shortcuts](https://www.superlogical.com/rex/docs/reference/mac-actions), remove `ctrl+` from both bindings. This replaces Rex’s ⌘W and ⌥⌘W actions.

When the last tab closes, detached programs get their own tabs. Undo Close (⇧⌘T) can restore the last pane within Rex’s undo time limit.

Requires Rex 1.0.1-preview.1 or later.

### `quote_selection`

**Quote Selection into Prompt** [inserts selected text as a Markdown quote](https://github.com/Entwining/rex-plugins/issues/2) in Claude Code, Codex or Pi. Type your reply below it.

```lua
require("rex-plugins.quote_selection")
rex.bind("shift+cmd+r", "quote_selection")
```

Fullscreen Pi also needs [`quote-selection.ts` from Pi Extensions](https://github.com/Entwining/pi-extensions/blob/08b22c85645e5822ad8b4d4fce030f7594e7fab5/docs/usage.md#quote-selection).

Requires Rex 1.0.1-preview.1 or later and Rex Server 1.0.2-preview.1 or later on remote hosts.

### `usage`

In a local Rex session, use **Show Agent Usage** to check remaining quotas and reset times for Codex, Claude Code and Antigravity. [Configure Claude Code, OpenCode Go, account names and other Macs](docs/usage.md) as needed.

```lua
local usage = require("rex-plugins.usage")
rex.bind("ctrl+cmd+u", "usage")
```

Press → or Enter for details and ← or Esc to go back. Esc closes the list. Q closes either view.

Requires [Rex Server 1.1.0-preview.2](https://www.superlogical.com/rex/changelog) or later on the Mac running the panel, Rex Server 1.0.2-preview.1 or later on peers and Python 3.9+ on each Mac.
