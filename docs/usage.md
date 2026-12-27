# Agent Usage

After [loading the plugin](../README.md#agent_usage), press ⇧⌘P in a Rex tab and choose **Show Agent Usage**. Start with your existing CLI logins. Opening the panel can contact those providers.

The session host runs the panel. If you open a Mac mini tab on a laptop, you see the mini’s accounts. Load the plugin on both Macs and [select the laptop](#compare-hosts) to include its accounts too.

You can use the same `init.lua` on each Mac. For example, to load all three plugins from a clone, use these lines.

```lua
require("rex-plugins.confirm_close")
require("rex-plugins.quote_selection")
require("rex-plugins.agent_usage")
```

## Read a quota

Use ↑ and ↓ to move between accounts. Click any highlighted row or press → or Enter to see all the account’s limits. Press ← or Esc to go back. Q closes the panel.

In the account and device lists, ↑ and ↓ wrap at the ends. In details they scroll. The scroll wheel, Page Up and Page Down always stop at the ends.

Check both the account limit and any limit for the model you want. Claude can have weekly quota left while Fable has reached its own weekly limit.

Antigravity groups models that share limits. In **Gemini**, Flash and Pro share a five-hour limit and a weekly limit. Each limit has its own reset time. **Claude + GPT** is a separate group.

When accounts use other periods, such as a month, **Remaining** pairs each percentage with its period. A dash means a reading is missing or the window ended. A measured zero stays at 0%. **Usage restricted** means Codex has blocked ordinary usage, even if a window has quota left.

The reset hint below the list picks the lowest percentage left among this account’s windows with a known future reset. A tie goes to the earlier reset. For example, **Gemini · Week · 65% left** refers to Gemini’s weekly quota, even if its five-hour quota resets sooner.

**Updated** shows the age of the oldest reading on each list row. In details, it shows when the host read the quota. Consecutive windows in the same group share a timestamp only if the source and time match. All times use the session host’s time zone.

When the panel is narrower than 83 columns, the list hides **Plan** and **Updated**. Open details to see them. Below 76 columns, details show times on a second line.

**Resets / Expires** shows when a limit resets or a balance expires. Usage groups Codex banked resets by expiry. **Expiry unknown** means the total includes resets without details. **Next** marks the earliest expiry in an imported total.

## Refresh

If you just switched accounts, press **R**. **Refresh all** checks the session host and all selected hosts, even in a filtered list or an account’s details. After a check finishes, the open panel waits ten seconds before accepting another refresh.

Usage remembers the last session’s results in memory. Reopen in that session within 30 seconds to see the same accounts without another login check. From 30 seconds to five minutes, Usage shows **Previous reading** while it checks again. It retries offline hosts on the next open.

Each host caches Codex, Claude and Copilot results for five minutes and Antigravity and direct API results for fifteen. Check **Updated** to see when the quota was measured. Rate limits and other failures use the same interval. After a timeout or connection failure, try again in one minute.

**Cached** means Usage reused a previous check. **Last known** marks an older sample after a failed check or an expired OpenUsage snapshot.

## Automatic discovery

Usage looks for installed commands and checks supported app bundles. **Desktop · No CLI** means Usage found the app but needs a supported command to read its quota. A bundled command can use a different login from the app window. Usage keeps distinct logins separate and leaves unknown accounts and plans blank.

- Codex reports its account and rate limits through `codex app-server`. After switching workspaces with the same email, check **Updated**. Codex may report the same user and workspace name until the next rate limit check.
- Claude Code 2.1.328 and later in the 2.1 series can supply a [structured report for the built-in `/usage` command](https://code.claude.com/docs/en/agent-sdk/typescript#sdkusagereport). Usage checks the CLI version and subscription login first. A status line is optional.
- Antigravity reports its login through `agy login --status` and [model quotas through `agy usage --json`](https://antigravity.google/docs/cli/commands/usage/). The plan stays blank if the CLI omits it.
- GitHub Copilot uses the installed `copilot` CLI’s account and quota methods. The short GH label distinguishes logins without showing the full username.
- Grok and compatible Grok Build aliases use the CLI’s plan report with an existing agent service. Older Grok builds can report billing over ACP. Session token counts do not measure the remaining subscription.
- Muse Code reports allowances through `muse usage --json`. MiniMax reports plan windows through `mmx quota show --output json`. A cash balance alone does not tell you how much of a MiniMax plan remains.
- Legacy Cursor and Devin CLIs can report a login without a quota. For those accounts, [choose a direct API](#direct-apis) or use a saved reading.

## Compare hosts

Press **D** in the account list to open **Devices**. **Session on** names the host that remembers your selection across tabs. Its own accounts are always included.

Choose which hosts to read quotas from. Press **Space** or click a row to toggle it. **A** selects or clears all entries. **Enter** saves. **Esc** or ← cancels. Other open panels pick up changes on refresh or reopen.

New hosts start unchecked. Usage verifies newly selected hosts before saving. If one is offline, uncheck it or try again later. Two names for one server count once. Renaming an entry keeps the selection if the Rex entry ID stays the same.

Each selected host [chooses its own sources](#choose-sources) and returns masked accounts, comparison hashes, plans and readings. It never forwards the request to other hosts. Set `usage.share = false` on a host to withhold its readings.

Use **All hosts** to compare accounts and Tab to see what each host reported. Two Macs signed into different Codex accounts get separate rows. Two Macs reporting the same Claude login and organization share one row marked **Shared**. Its newest active weekly reading can come from one Mac and its Fable reading from another. Details identify the source of each reading.

Usage combines readings only when the provider, email and account or organization ID match. Antigravity and saved files stay separate on each host.

### If a host is missing

The picker uses the default Rex server’s [own host list](https://www.superlogical.com/rex/docs/reference/api#hostslist). It skips `pair://` routes and entries without a stable ID. If **D** is missing, check that the default server hosts the session and that [`usage.peers`](#upgrade-from-usagelua) is unset.

| Message | What to do |
| --- | --- |
| **D Retry** | Press D to reload the saved selection. If the list was unavailable on open or refresh, only the session host was queried. |
| **Devices changed** or **Not saved** | Press Esc, then D to see the latest selection before editing again. |
| **Check device identity** | Verify the destination in Rex. If the change was intentional, uncheck the host, check it again and press Enter. |
| **Identity changed** | The server differs from the one Rex expects. Check the host entry in Rex before retrying. |
| **Load Usage on this host** | Load a compatible version of the plugin on the destination. |

## Upgrade from `usage.lua`

Both filenames contain the same plugin. Clones can keep `require("rex-plugins.usage")`. Single-file installs can keep downloading `usage.lua` and calling `require("usage")`. Existing shortcuts still call `usage`.

An explicit `usage.peers` list replaces the device picker. Rex resolves those names just as it does for `rex -S`. To switch to the picker, remove that setting, run `rex config reload` and reopen the panel.

Usage saves the selected entry and server IDs on the session host under `~/Library/Application Support/rex/` on macOS or `$XDG_STATE_HOME/rex/` on Linux (default `~/.local/state/rex/`).

## Optional settings

Replace the import with `local usage = require("rex-plugins.agent_usage")` or `local usage = require("agent_usage")` for a single file. Add settings below it, then run `rex config reload`.

To name an account, copy the agent name and masked email from details. An alias applies to every matching row across all hosts, even when two accounts have the same masked email. Labels never determine whether accounts share a quota.

`device` overrides the computer name or hostname shown when this host runs the session. If Antigravity omits the plan, `agy` supplies a label for that host. Check it after switching logins.

```lua
usage.device = "Laptop"
usage.aliases = { ["Codex:git••42@blame.example"] = "Personal" }
usage.agy = "Pro"
```

## Choose sources

By default Usage looks for `codex`, `claude`, `agy`, `copilot`, `grok`, `cursor`, `devin`, `muse` and `mmx`. An empty `sources = {}` keeps those defaults.

Set a source to `true` to include it or `false` to skip it. For example, to add OpenCode Go and skip Claude Code on one Mac, put this in that Mac’s configuration.

```lua
usage.sources = { go = true, claude = false }
```

Set `usage.sources = { auto = false, codex = true }` to check only Codex or `usage.sources = { auto = false }` to read only the files in `snapshots`. If a host shows **Invalid sources**, check the spelling of every source on that host, including disabled ones.

### Direct APIs

With discovery on, selecting `cursor-api`, `devin-api`, `minimax` or `minimax-cn` replaces the corresponding automatic CLI check. Include the CLI name explicitly to run both, as in `{ ["cursor-api"] = true, cursor = true }`.

Direct API queries require curl 8.3 or later. Enable a source only if the Rex server on that host already has a credential for the listed service and region. Usage sends it to that service, even if your agent uses a proxy. Keep credentials out of `init.lua`. Usage does not import browser sessions or search for keys in other apps. A service can change or retire a private endpoint.

| Source | Plan or account | Environment on the host running the query |
| --- | --- | --- |
| `go` | [OpenCode Go](https://opencode.ai/docs/console/go/#usage) | `OPENCODE_GO_API_KEY` |
| `zai` | Z.ai Coding Plan | `Z_AI_API_KEY` |
| `glm` | BigModel GLM Coding Plan in China | `ZHIPU_API_KEY` |
| `kimi` | Kimi Code on api.kimi.com | `KIMI_CODE_API_KEY` |
| `minimax` or `minimax-cn` | MiniMax plan on api.minimax.io or api.minimax.cn | `MINIMAX_API_KEY` or `MINIMAX_CN_API_KEY` respectively |
| `mistral` | Mistral Vibe monthly budget | `MISTRAL_API_KEY` |
| `ollama` | Ollama Cloud included and purchased credits or legacy limits | `OLLAMA_API_KEY` |
| `cursor-api` | Cursor individual plan on api2.cursor.sh | `CURSOR_ACCESS_TOKEN` |
| `devin-api` | Devin daily and weekly quotas on app.devin.ai | `DEVIN_BEARER_TOKEN` and `DEVIN_ORGANIZATION` (an `org_` ID) |

API readings stay separate across hosts. A matching plan or CLI login alone cannot prove that an API key belongs to that account.

### Saved readings

If you already use a tracker, you can include its last readings.

```lua
usage.sources = { openusage = true }
usage.snapshots = { "~/codexbar.json", "~/magpie.json" }
```

Usage looks for `openusage` on PATH and in OpenUsage in either Applications folder. Only a helper advertising `openusage.limits.v2` qualifies. Refresh those accounts in OpenUsage. Short `OU` labels distinguish them from CLI accounts. OpenUsage calls its `cursor` provider [Grok Build](https://github.com/robinebers/openusage/blob/cfe5f9439bffc8ebfc9b0bbac7e840c7c1b39438/Sources/OpenUsage/Models/Account.swift#L27-L34).

Refresh rereads saved CodexBar usage and Magpie quota JSON files without running either app. Usage skips readings forwarded by another Magpie host and percentages inferred after a reset. A current CLI reading takes precedence for a matching account and window. When identity is uncertain, the panel keeps separate rows.

If Claude Code is missing or the check fails, Usage looks for `~/.cache/claude-statusline/rate-limits.json`. It skips that fallback when Claude Code reports a sign-out, an account change during the check or a login without a subscription.

To use a file alone, set `claudeFile` to its path and keep `claude` enabled. Each window, such as `five_hour` or `seven_day`, takes `used_percentage`, `observed_at` and `resets_at` with times in Unix seconds. File readings can belong to a previous login and appear with **Account unknown**.
