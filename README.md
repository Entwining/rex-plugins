# Rex Plugins

Plugins for [Rex](https://www.superlogical.com/rex) on macOS. Each plugin is one Lua file that defines [custom actions](https://www.superlogical.com/rex/docs/customize/actions); you choose the keys that run them.

## Plugins

### `confirm_close`

Asks before `⌘W` ends a program that Rex's own confirmation lets close, such as `sleep`, a Git log pager, or an idle coding agent. An idle shell closes at once, and the panes Rex asks about are left to Rex, so each close asks at most once. The alert names what is running and opens over the Rex window without switching apps: Return closes, and Escape or a click elsewhere cancels. Undo Close (`⇧⌘T`) brings back what it closed, a session's last pane included, and panes hosted on another Mac work the same way. When closing the last tab would leave only programs running out of view, such as an agent's background workers, each comes back in a tab of its own, and the plugin asks even about a pane that Rex would. Needs Rex 1.0.1-preview.1 or later. [Watch the demo](https://github.com/Entwining/rex-plugins/issues/1).

```lua
rex.bind("cmd+w", "confirm_close")
rex.bind("alt+cmd+w", "confirm_close_tab")
```

### `quote_selection`

Puts the selected text into the prompt you are writing as a Markdown quote. Needs Rex 1.0.1-preview.1 or later, and Rex Server 1.0.2-preview.1 or later on remote hosts. In fullscreen Pi, also enable [`quote-selection.ts` from Pi Extensions](https://github.com/Entwining/pi-extensions#extensions). [Watch the demo](https://github.com/Entwining/rex-plugins/issues/2).

```lua
rex.bind("shift+cmd+r", "quote_selection")
```

## Install

Install on the Mac where you press the keys: actions run on that Mac's Rex server, which shows dialogs and reads the clipboard there.

Put the plugins beside your `init.lua`; the commands below assume it is in `~/.config/rex`. Clone the repository there:

```sh
git clone https://github.com/Entwining/rex-plugins.git ~/.config/rex/rex-plugins
```

```lua
-- init.lua
require("rex-plugins.confirm_close")
require("rex-plugins.quote_selection")
```

Or download only the plugin you want:

```sh
curl -fL --create-dirs -o ~/.config/rex/confirm_close.lua https://raw.githubusercontent.com/Entwining/rex-plugins/main/confirm_close.lua
```

```lua
-- init.lua
require("confirm_close")
```

Add the bindings of the plugins you load and run `rex config reload`. To update, pull the clone or download the file again, then run `rex config reload`.

## Development

After changing a plugin, [check both install layouts and try the changed actions in Rex](AGENTS.md#checks).

Rex Plugins is released under the [MIT License](LICENSE).
