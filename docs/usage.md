# Usage

Add these settings after [loading the plugin](../README.md#usage) in `init.lua`, then run `rex config reload`.

## Account names

Copy the agent name and masked email from the account details. Aliases change only the display name.

```lua
usage.aliases = { ["Codex:git••42@blame.example"] = "Personal" }
```

## Other Macs

Open the panel in a local session. Add each trusted Mac by its exact name from `rex hosts` and keep a Rex session open there. The peer only needs Rex, Python and the sources you use. Each refresh runs the collector there and returns account hashes, masked emails, display names, plans and quota readings.

```lua
usage.device = "Laptop"
usage.agy = "Ultra"
usage.peers = { { name = "Mac Mini", agy = "Pro" } }
```

Press Tab to filter by host. **Shared** shows the newest reading for each window when the agent, email and account or organization ID match. Antigravity appears separately on each Mac. Set `agy` for its plan and `agyAccount` or `goAccount` for a display name on each host.

## Reading quotas

**Updated** shows the age of the oldest reading on a row. A dash means no current reading is available. Of the limits with a known reset time, the footer shows the one with the lowest percentage left. Times are local to the Mac running the panel. Open details for reset times, available credits and banked resets. The title names the source Mac when all readings come from one host. Otherwise **Source** shows it for each reading.

Codex groups available resets by expiry. **Expiry unknown** means the total includes resets without details. **Next expiry** on an imported total applies to the earliest reset only.

Codex and Antigravity report limits through `codex app-server` and `agy usage --json`.

### Claude Code

Configure your status line to write `~/.cache/claude-statusline/rate-limits.json` on each Mac. Save each window under its own key, such as `five_hour` or `seven_day`, with `used_percentage`, `observed_at` and `resets_at`. Use Unix seconds for both timestamps.

After switching accounts, check the update times. Saved readings can belong to the previous login.

To read a different file, set `usage.claudeFile` to its path. Use `claudeFile` inside a peer entry for a remote Mac.

## Other sources

Each host checks `codex`, `claude` and `agy` by default. Set `sources` on that host to replace this list. To include [OpenCode Go](https://opencode.ai/docs/console/go/#usage), make `OPENCODE_GO_API_KEY` available to the Rex server and use curl 8.3 or later.

```lua
usage.sources = { "codex", "claude", "agy", "go" }
```

For Cursor, GitHub Copilot or Gemini, supply a saved CodexBar usage JSON export. Refresh rereads the file. It does not contact these providers.

```lua
usage.snapshots = { "~/quota.json" }
```

## Refresh

Press R in either view to check all configured hosts, even with a host filter active. The panel ignores repeat requests for ten seconds after a check. Each Mac rereads its files and reuses Codex results for five minutes and Antigravity and Go results for fifteen minutes, including failures. **Last known** means a check failed and the panel is showing saved data. After switching logins, check **Updated** before relying on a reading.
