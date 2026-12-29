local terminal = "com.superlogical.terminal"

-- Rex and the TUIs expose the selection through the pasteboard. Write UTF-8
-- directly because the Rex server sets no locale.
local pasteboard = [=[
ObjC.import("AppKit")
function run(argv) {
  const pb = $.NSPasteboard.generalPasteboard
  const out = s => $.NSFileHandle.fileHandleWithStandardOutput.writeData($(s).dataUsingEncoding($.NSUTF8StringEncoding))
  if (argv[0] === "save") {
    const items = []
    for (const item of pb.pasteboardItems.js || []) {
      // Restoring a concealed item would prevent the password manager from clearing it.
      if (item.types.containsObject("org.nspasteboard.ConcealedType")) {
        return out(JSON.stringify({ count: Number(pb.changeCount) }))
      }
      const entry = []
      for (const type of item.types.js) {
        const data = item.dataForType(type)
        if (!data.isNil()) entry.push([type.js, data.base64EncodedStringWithOptions(0).js])
      }
      items.push(entry)
    }
    return out(JSON.stringify({ count: Number(pb.changeCount), items }))
  }
  const saved = JSON.parse($.NSString.alloc.initWithDataEncoding($.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile, $.NSUTF8StringEncoding).js)
  const deadline = Date.now() + Number(argv[1])
  while (pb.changeCount <= saved.count) {
    if (Date.now() > deadline) return
    delay(0.01)
  }
  const text = pb.stringForType($.NSPasteboardTypeString)
  if (saved.items) {
    pb.clearContents
    pb.writeObjects($(saved.items.map(entry => {
      const item = $.NSPasteboardItem.alloc.init
      for (const [type, data] of entry) item.setDataForType($.NSData.alloc.initWithBase64EncodedStringOptions(data, 0), type)
      return item
    })))
  }
  if (!text.isNil()) out(text.js)
}
]=]

local function input(block_id, parts)
  assert(rex.block.call(terminal, "input", { block_id = block_id, parts = parts }))
end

local saved

local function selection(block_id, app)
  -- Reusing a snapshot would overwrite later copies.
  local snapshot = saved
  saved = nil
  if not snapshot then return "" end
  -- Shift-drag is already copied by Rex. Only these TUIs copy on Cmd+C
  -- and ignore it without a selection.
  local cmd_c = app == "claude" or app == "codex"
  if cmd_c then
    input(block_id, { { key = "cmd+c" } })
  end
  local wait = cmd_c and "500" or "0"
  local result = rex.exec({ "osascript", "-l", "JavaScript", "-e", pasteboard, "take", wait }, { stdin = snapshot })
  return result and result.ok and result.stdout or ""
end

-- Only the left dock puts a divider before the cursor on every row.
local function has_agents_dock(screen)
  for row in (screen .. "\n"):gmatch("(.-)\n") do
    if not row:find("│") then return false end
  end
  return true
end

-- Leave one blank line after typed text, counting a newline already entered.
local function separator(block_id, app)
  local function read(from, rectangle)
    local area = { from = from, to = "cursor", rectangle = rectangle }
    local screen = rex.block.call(terminal, "format", { block_id = block_id, area = area })
    return screen and screen.content or ""
  end
  local top = { tag = "active", x = 0, y = 0 }
  local codex = app == "codex"
  local screen = read(top, codex)
  local line = screen:match("^.*\n(.*)") or screen
  -- Rex includes a drawn placeholder cell but can omit an empty cursor cell.
  local cell = line:find("%S$") and read("cursor")
  if cell and line:sub(-#cell) == cell then line = line:sub(1, -#cell - 1) end
  local dock = codex and line:find("│ ") and has_agents_dock(screen)

  local function draft(row)
    row = row:gsub("\194\160", " ")
    if codex then
      if dock then row = row:gsub("^.-│ ?", "") end
      -- The prompt and its animated padding occupy two single-cell characters.
      local body = row:gsub(".[\128-\191]*", "", 2)
      return body:find("%S"), row:find("^%S")
    end
    local prompt = row:match("^%s*❯()") or row:match("^%s*›()")
    return row:find("%S", prompt or row:match("^%s*∙()")), prompt
  end

  local typed, first = draft(line)
  if typed then return "\n\n" end
  if first then return "" end
  -- A rectangle can cut off indented text above a continuation line.
  if codex then screen = read(top) end
  local above = ("\n" .. screen):match("^.*\n(.-)\n") or ""
  -- Pi and Claude Code can show status text in the input box border.
  if not codex and above:find("^%s*─") then return "" end
  return draft(above) and "\n" or ""
end

local function quote(text, before)
  -- Drop the common left margin while preserving relative indentation.
  local start = math.huge
  for line in text:gmatch("[^\n]+") do
    start = math.min(start, line:find("%S") or start)
  end
  local parts = before ~= "" and { { paste = before } } or {}
  text = text:gsub("^%s*\n", ""):gsub("%s+$", "")
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local body = line:sub(start):gsub("%s+$", "")
    local quoted = body == "" and ">" or "> " .. body
    -- Claude Code collapses multiline pastes and delays a paste ending in
    -- an image filename until after later pastes. Split at the last dot.
    local head, tail = quoted:match("^(.*%.)(.+)")
    if head then parts[#parts + 1] = { paste = head } end
    parts[#parts + 1] = { paste = tail or quoted }
    -- On a `> ` line Codex adds a blank line if the paste includes the newline.
    parts[#parts + 1] = { paste = "\n" }
  end
  parts[#parts + 1] = { paste = "\n" }
  return parts
end

rex.action{
  name = "quote_selection",
  title = "Quote Selection into Prompt",
  args = { paste = "boolean?" },
  run = function(ctx, args)
    if not args.paste then
      saved = assert(rex.exec({ "osascript", "-l", "JavaScript", "-e", pasteboard, "save" })).stdout
      rex.client.queue("pane.copy")
      rex.client.queue("quote_selection", { paste = true })
      return
    end

    local block_id = ctx.block_id
    local info = rex.block.call(terminal, "process", { block_id = block_id })
    local process = info and info.foreground
    local app = process and (process.argv0 or process.name or ""):match("[^/]*$")
    local text = selection(block_id, app)
    if text:find("%S") then
      input(block_id, quote(text, separator(block_id, app)))
    elseif app == "pi" then
      -- Only fullscreen Pi tracks the mouse and needs its own quote extension.
      local modes = rex.block.call(terminal, "modes", { block_id = block_id })
      for _, mode in ipairs(modes and modes.modes or {}) do
        if mode.number == 1000 and mode.set then
          input(block_id, { { key = "alt+shift+q" } })
        end
      end
    end
  end,
}
