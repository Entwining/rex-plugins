-- Run from the repository root with rex do tests/quote_selection.lua.
local run
local stub = {
  action = function(action) run = action.run end,
  client = { queue = function() end },
  block = {},
  exec = function() return { ok = true, stdout = "selection" } end,
}
setfenv(assert(loadfile("quote_selection.lua")), setmetatable({ rex = stub }, { __index = _G }))()

local function check(app, screen, cursor, separator, rectangle)
  local pasted = ""
  function stub.block.call(_, method, args)
    if method == "process" then return { foreground = { name = app } } end
    if method == "format" then
      if args.area.rectangle then return { content = rectangle or screen } end
      return { content = args.area.from == "cursor" and cursor or screen }
    end
    assert(method == "input")
    for _, part in ipairs(args.parts) do
      if part.paste then pasted = pasted .. part.paste else assert(part.key == "cmd+c") end
    end
    return true
  end
  local ctx = { block_id = "test" }
  run(ctx, {})
  run(ctx, { paste = true })
  local expected = separator .. "> selection\n\n"
  assert(pasted == expected, string.format("%q: expected %q, got %q", screen, expected, pasted))
end

check("codex", "status\n› A", "A", "")
check("codex", "status\n» A", "A", "")
check("codex", "»⠁A", "A", "")
check("codex", "!  ", " ", "")
check("codex", "» 字", "", "\n\n")
check("codex", "» › ", " ", "\n\n")
check("codex", "» draft\n  › ", " ", "\n\n")
check("codex", "» \n   ", " ", "")
check("codex", "» draft\n  ─\n   ", " ", "\n")
check("codex", "Agents │\n       │ » A", "A", "")
check("codex", "Agents │\n       │ »   草稿\n       │    ", " ", "\n", "Agents │\n       │ »  \n       │    ")
check("codex", "Agents │\n       │ » draft\n       │\n       │    ", " ", "")
check("codex", "          │\n» │ a ", " ", "\n\n", "      \n» │ a ")
check("claude", "─ status\n❯\194\160A", "A", "")
check("claude", "❯\194\160draft\n   ", " ", "\n")
check("pi", "─ Working…\n  ", " ", "")
check("zsh", "directory\n❯ ", "", "")
check("zsh", "❯ draft\n∙ ", "", "\n")
