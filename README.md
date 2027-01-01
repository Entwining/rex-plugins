# Rex Plugins

Each plugin adds actions to the [Rex](https://www.superlogical.com/rex) Command Palette on macOS without changing your shortcuts.

## Install

On the Mac where you use Rex, clone the repository beside your Rex `init.lua` (usually in `~/.config/rex`).

```sh
git clone https://github.com/Entwining/rex-plugins.git ~/.config/rex/rex-plugins
```

Or download one Lua file beside `init.lua`. Replace `quote_selection` with the plugin name in both places.

```sh
curl -fL --create-dirs -o ~/.config/rex/quote_selection.lua https://raw.githubusercontent.com/Entwining/rex-plugins/main/quote_selection.lua
```

In `init.lua`, paste the snippets for the [plugins](#plugins) you want. For a single file, drop the `rex-plugins.` prefix, as in `require("quote_selection")`. Uncomment `rex.bind` lines to enable shortcuts.

Run `rex config reload` after installing or updating. Press ⇧⌘P and search for an action by name.

## Plugins

### `confirm_close`

**Close Pane with Confirmation** and **Close Tab with Confirmation** [ask before closing a running program](https://github.com/Entwining/rex-plugins/issues/1), even an agent waiting at its prompt or a `git log` pager. An idle login shell closes immediately.

```lua
require("rex-plugins.confirm_close")
-- rex.bind("ctrl+cmd+w", "confirm_close")
-- rex.bind("ctrl+alt+cmd+w", "confirm_close_tab")
```

To replace Rex’s [standard close shortcuts](https://www.superlogical.com/rex/docs/reference/mac-actions) (⌘W for a pane and ⌥⌘W for a tab), remove `ctrl+` from both bindings. Close buttons and menus keep their usual behavior.

When you close the last tab with these actions, each live detached terminal opens in its own tab. Undo Close (⇧⌘T) can restore the last pane within Rex’s undo time limit.

If closing the session could interrupt a file transfer or forwarded connection, the close dialog warns you. Rex can’t tell the plugin whether a transfer has finished. Cancel to keep a copy running. Undo Close won’t restart an interrupted copy.

Requires [Rex Server 1.1.0-preview.2](https://www.superlogical.com/rex/changelog) or later on the Mac that loads the plugin. One `osascript` process waits in the background so the dialog can open quickly.

### `quote_selection`

Select text in a Claude Code, Codex or Pi pane. **Quote Selection into Prompt** [inserts it as a Markdown quote](https://github.com/Entwining/rex-plugins/issues/2) in your draft and leaves room for your reply below.

```lua
require("rex-plugins.quote_selection")
-- rex.bind("shift+cmd+r", "quote_selection")
```

Fullscreen Pi also needs [`quote-selection.ts` from Pi Extensions](https://github.com/Entwining/pi-extensions/blob/08b22c85645e5822ad8b4d4fce030f7594e7fab5/docs/usage.md#quote-selection).

Requires Rex 1.0.1-preview.1 or later and Rex Server 1.0.2-preview.1 or later on remote hosts.

### `agent_usage`

Choose **Show Agent Usage** to see how much quota you have left and when it resets. Usage checks [supported clients](docs/usage.md#automatic-discovery) such as Codex, Claude Code, Antigravity and GitHub Copilot with your existing logins. You can also [query providers directly](docs/usage.md#direct-apis) or [read saved quotas](docs/usage.md#saved-readings).

```lua
require("rex-plugins.agent_usage")
-- rex.bind("ctrl+cmd+u", "agent_usage")
```

Press → or Enter for details, ← or Esc to go back, R to refresh all accounts and Q to close. Running the action again returns to the same panel in that tab.

To [compare accounts across Rex hosts](docs/usage.md#compare-hosts), load the plugin on each host. Press **D** in the account list to choose which hosts to include. Each uses its own logins, even with no tabs open.

Requires [Rex Server 1.1.0-preview.2](https://www.superlogical.com/rex/changelog) or later and Python 3.9+ on each host.
