# Repository instructions

Each plugin is one Lua file at the repository root. Requiring it registers its actions with `rex.action`; it binds no keys. Its README section under Plugins is headed by the file name without `.lua` and gives what it does, its minimum Rex version, and suggested bindings. Users either clone the repository into Rex's configuration directory and `require("rex-plugins.<plugin>")`, or download the file alone and `require("<plugin>")`, so a plugin must not require or read another file in this repository. Scripts it runs, such as JavaScript for `osascript`, stay inline.

When an interface changes, update its callers, examples and tests together. Remove the old interface and any code that exists only for backward compatibility.

Rex runs plugins in Lua 5.1 on the server, with the API in the [Lua reference](https://www.superlogical.com/rex/docs/reference/lua). An action runs on the server of the Mac where its key is pressed, also for a pane hosted on another machine.

## Checks

`rex config check --json <file>` loads a configuration without changing the running one. Check both install layouts with scratch files: one that requires `rex-plugins.<plugin>` beside a `rex-plugins/` copy of the repository, and, for each changed plugin, one that requires `<plugin>` beside that file alone. `actions` must list exactly the actions of the modules loaded, and `diagnostics` must be empty. When a change calls a Rex API method or argument, find the version that added it in the [Rex changelog](https://www.superlogical.com/rex/changelog), and if it is newer than the minimum in the plugin's README section, raise that minimum. Check dialogs, selection, and key routing in the Rex app: load the change, bind its keys, run `rex config reload`, and exercise every changed path.

## `confirm_close`

A change to its close flow keeps all of these, and the app check covers each:

- A close asks at most once, counting Rex's own confirmation.
- Undo Close (⇧⌘T) brings back what the plugin closed, a session's last pane included.
- Panes on another Mac close the same way.
- The app shows no error. A rare race is tolerable; an error on a path that repeats is not.
- It closes only what the key was pressed on, even if focus or layout changes while the dialog is open.
- Programs in the session's detached blocks outlive its last pane or tab and come back into view. The app destroys a session it shows once that has no tabs, so a test server without the app does not show such a loss.
- The dialog follows the key without a noticeable delay; time it when changing what runs before it appears.
- Return closes, Escape cancels, and leaving the dialog cancels it. A dialog that hangs does not hold up later keys.
- It follows Rex's Undo Close time limit and the Keep session choice of Closing last tab.

Earlier designs traded one of these for another, such as closing through the app, which asked twice. Prefer the design that keeps them all with the least mechanism.

## `agent_usage`

Compare the account list, details and device picker in Rex at the same size with sample data. Check a narrow pane and a list long enough to scroll. Switch views and filters as results arrive. The table edges, header rule and common shortcuts should stay in place.

Use Rex’s frame. Put a horizontal rule below the header. Separate agents in the list and model groups in details. Omit detail rules that would push readings off screen. Keep rows within a group together. Left-align text and right-align amounts and times, including their headers. Put filters or the session host at the top, instructions above choices, and notes above the shortcuts. Keep navigation on the left and actions on the right.

Bold the active view and available keys. Dim labels and dates. Reserve red and yellow for low quotas. Use the row background for focus and checkboxes for inclusion. Check that ← and Esc return to the list without saving and that scrolling stops at either end even where arrow keys wrap.

## Commits

Use Conventional Commits. There are no releases: what reaches `main` reaches users on their next pull or download, so push only checked changes.
