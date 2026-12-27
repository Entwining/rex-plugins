-- Retire once Rex can confirm closes by foreground process (Rex feedback post
-- 1566867932447772732).
local shells = { bash = true, fish = true, sh = true, zsh = true }

-- Not `rex.ui.pick`, which would ask every connected app, other devices too.
local alert = [=[
ObjC.import("AppKit")
ObjC.import("QuartzCore")
function run(argv) {
  const [kind, message] = argv
  const app = $.NSApplication.sharedApplication
  const rex = $.NSRunningApplication.runningApplicationsWithBundleIdentifier("com.superlogical.rex").firstObject
  const alert = $.NSAlert.alloc.init
  alert.messageText = "Close " + kind + "?"
  alert.informativeText = message
  // `rex.icon` is the bundle icon, not the user's choice.
  const choice = $.NSUserDefaults.alloc.initWithSuiteName("com.superlogical.rex").stringForKey("Workspace.appIcon").js
  const art = choice && $.NSBundle.bundleWithURL(rex.bundleURL).imageForResource(choice[0].toUpperCase() + choice.slice(1) + "AppIcon")
  if (art && !art.isNil()) {
    // Alternate artwork fills its canvas; macOS icons keep the body in 824/1024.
    const icon = $.NSImage.alloc.initWithSize($.NSMakeSize(1024, 1024))
    icon.lockFocus
    art.drawInRectFromRectOperationFraction($.NSMakeRect(100, 100, 824, 824), $.NSZeroRect, $.NSCompositingOperationSourceOver, 1)
    icon.unlockFocus
    alert.icon = icon
  } else {
    alert.icon = rex.icon
  }
  alert.addButtonWithTitle("Close")
  alert.addButtonWithTitle("Cancel")
  alert.layout
  // A panel that takes keys without making Rex inactive: when Rex becomes
  // active again it refocuses the tab it showed, which fails if the close
  // removed it ("The tab could not be activated"). It copies the alert
  // window's look; the style mask has bits past 32, which `|` would drop.
  const panel = $.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(alert.window.frame,
    Number(BigInt(alert.window.styleMask) | BigInt($.NSWindowStyleMaskNonactivatingPanel)), $.NSBackingStoreBuffered, false)
  panel.titlebarAppearsTransparent = alert.window.titlebarAppearsTransparent
  panel.titleVisibility = alert.window.titleVisibility
  panel.opaque = alert.window.isOpaque
  panel.backgroundColor = alert.window.backgroundColor
  panel.contentView = alert.window.contentView
  panel.level = $.NSModalPanelWindowLevel
  panel.animationBehavior = $.NSWindowAnimationBehaviorNone
  // A new window's first frame ignores alphaValue 0, so start off-screen.
  panel.setFrameOrigin($.NSMakePoint(-20000, -20000))
  panel.orderFrontRegardless
  panel.alphaValue = 0
  const size = panel.frame.size
  const windows = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo($.kCGWindowListOptionOnScreenOnly, 0)))
    .filter(w => w.kCGWindowOwnerPID == rex.processIdentifier && w.kCGWindowLayer == 0)
  // Rex can keep an untitled window in front of the one it shows, offset from
  // it. Titles need Screen Recording permission; without it, take the first.
  const front = windows.find(w => w.kCGWindowName) || windows[0]
  if (front) {
    const { X, Y, Width, Height } = front.kCGWindowBounds
    const screens = $.NSScreen.screens.js
    // Window-server Y counts from the primary display's top, AppKit's from its
    // bottom.
    const bounds = $.NSMakeRect(X, screens[0].frame.size.height - Y - Height, Width, Height)
    // The window may be the offset one or partly off-screen, so keep the alert
    // inside the screen showing most of it.
    let visible, largest = -1
    for (const screen of screens) {
      const part = $.NSIntersectionRect(screen.visibleFrame, bounds).size
      const area = part.width * part.height
      if (area > largest) {
        largest = area
        visible = screen.visibleFrame
      }
    }
    // 0.3 because a centered box looks low.
    const x = X + (Width - size.width) / 2
    const y = bounds.origin.y + Height - (Height - size.height) * 0.3 - size.height
    panel.setFrameOrigin($.NSMakePoint(
      Math.min(Math.max(x, visible.origin.x), visible.origin.x + visible.size.width - size.width),
      Math.min(Math.max(y, visible.origin.y), visible.origin.y + visible.size.height - size.height),
    ))
  } else {
    panel.center
  }
  app.setActivationPolicy($.NSApplicationActivationPolicyAccessory)
  panel.makeKeyWindow
  // Escape stops reaching the alert once it loses focus, so that cancels it.
  ObjC.registerSubclass({
    name: "ConfirmCloseAlert",
    methods: { "resign:": { types: ["void", ["id"]], implementation: () => app.abortModal } },
  })
  const handler = $.ConfirmCloseAlert.alloc.init
  $.NSNotificationCenter.defaultCenter.addObserverSelectorNameObject(handler, "resign:", $.NSWindowDidResignKeyNotification, panel)
  // Short, since a click during the fade already counts as leaving.
  $.NSAnimationContext.beginGrouping
  $.NSAnimationContext.currentContext.duration = 0.1
  $.NSAnimationContext.currentContext.timingFunction = $.CAMediaTimingFunction.functionWithControlPoints(0.23, 1, 0.32, 1)
  panel.animator.alphaValue = 1
  $.NSAnimationContext.endGrouping
  const response = app.runModalForWindow(panel)
  $.NSNotificationCenter.defaultCenter.removeObserver(handler)
  return response == $.NSAlertFirstButtonReturn ? "close" : "cancel"
}
]=]

-- A superseded alert could still close its target, so a close key ends it.
local pending

-- Rex runs an app's actions one at a time, so a key pressed before a remote
-- pane's alert appears runs right after that action ends; drop such repeats.
-- `os.clock` is elapsed time in Rex's Lua.
local previous = {}

local function drop_queued(run)
  return function(ctx)
    if previous.client_id == ctx.client_id and previous.block_id == ctx.block_id
      and os.clock() - previous.ended < 0.2 then
      return
    end
    if pending and pending:running() then pending:kill() end
    run(ctx)
    previous = { client_id = ctx.client_id, block_id = ctx.block_id, ended = os.clock() }
  end
end

local terminal = "com.superlogical.terminal"

local function process(block_id)
  return rex.block.call(terminal, "process", { block_id = block_id })
end

local function running(block_id)
  local info = process(block_id)
  local foreground = info and info.foreground
  -- `sh -c` also reports as a shell; only a login shell ("-zsh") is idle.
  if info and (info.last_exit or (foreground and shells[foreground.name] and (foreground.argv0 or ""):sub(1, 1) == "-")) then
    return nil
  end
  -- A failed lookup counts as running.
  return foreground and (foreground.script or foreground.argv0 or foreground.name):match("[^/]+$") or "a program of unknown status"
end

-- Rex asks itself before ending a `working` or `blocked` program; for `done`
-- and `error` only while the result is unseen, which we can't tell, so those
-- get our check. Confirm before closing (Settings > Interface) can change this.
local function rex_asks(block_id)
  local status = rex.block.call(terminal, "program_status", { block_id = block_id })
  for _, record in ipairs(status and status.records or {}) do
    if record.state == "working" or record.state == "blocked" then return true end
  end
  return false
end

local function warning(programs, target, services)
  local last = #programs
  local sentence = ""
  if last == 1 then
    sentence = programs[1] .. " is still running. Closing the " .. target .. " will end it."
  elseif last > 1 then
    local names = last > 3 and programs[1] .. ", " .. programs[2] .. ", and " .. last - 2 .. " others"
      or table.concat(programs, ", ", 1, last - 1) .. (last > 2 and "," or "") .. " and " .. programs[last]
    sentence = names .. " are still running. Closing the " .. target .. " will end them."
  end
  local risk
  for _, service in pairs(services) do
    if risk and risk ~= service then
      risk = "file transfers or forwarded connections"
      break
    end
    risk = service
  end
  if risk then
    if last > 0 then sentence = sentence .. "\n\n" end
    sentence = sentence .. "Closing this " .. target .. " will close the session and may interrupt " .. risk .. "."
  end
  -- Capitalize the unknown-status phrase, not program names.
  return (sentence:gsub("^a program", "A program"))
end

local function setting(key)
  return (rex.exec({ "defaults", "read", "com.superlogical.rex", "Workspace." .. key }).stdout:gsub("%s+$", ""))
end

local function blocks_in(session_id)
  return assert(rex.call("session.list_blocks", { session_id = session_id })).blocks
end

-- A terminal UI (e.g. the file browser) doesn't imply a terminal process.
local function scope(target, blocks, before)
  local close = { panes = {}, terminals = {}, workers = {}, services = {} }
  local detached, services, last = {}, {}, true
  for _, block in ipairs(blocks) do
    local id = block.block_id
    local is_terminal = block.creator_name == terminal
      or (not block.creator_name and (not block.flavor or block.flavor == terminal .. ".shell"))
    if not block.window_id then
      if is_terminal then
        detached[#detached + 1] = id
      elseif block.flavor == "com.superlogical.fs.fs" then
        services[id] = "file transfers"
      elseif block.creator_name == "com.superlogical.tunnel" then
        services[id] = "forwarded connections"
      end
    elseif id == target.block_id or block.window_id == target.window_id then
      if before and not before.panes[id] then return end
      close.panes[id] = true
      if is_terminal then close.terminals[#close.terminals + 1] = id end
    else
      last = false
    end
  end
  if not next(close.panes) then return end
  if not last then return close end
  -- Only a service warning needs to know before the dialog whether a
  -- worker will keep the session alive. Remote process calls can be slow.
  if not before and not next(services) then
    close.workers = detached
    return close
  end
  for _, block_id in ipairs(detached) do
    local info = process(block_id)
    -- An idle shell counts as live: jobs may run behind its prompt.
    if not (info and info.last_exit) then
      close.workers[#close.workers + 1] = block_id
      if not before then return close end
    end
  end
  -- Destroy the session while it still has a tab. The app loses undo if it destroys it first.
  if #close.workers == 0 and setting("lastTabCloseBehavior") ~= "keepSession" then
    for id in pairs(services) do
      if before and not before.services[id] then return end
    end
    close.destroy = true
    close.services = services
  end
  return close
end

-- A detached block can only be placed beside another, so its tab starts with a
-- shell.
local function show_in_tab(session_id, block_id)
  local shell = assert(rex.call("session.new_window", {
    session_id = session_id,
    focus = false,
    layout = { block = { flavor = "com.superlogical.terminal.shell" } },
  })).block_ids[1]
  assert(rex.call("session.move_block", { session_id = session_id, block_id = block_id, anchor_block_id = shell }))
  assert(rex.call("block.close", { session_id = session_id, block_id = shell }))
end

-- Close by ID from the action: only the requesting client can undo it, and it
-- skips Rex's own confirmation, which the app's close can add for a program
-- that reported `done` or `error`.
local function confirm(ctx, kind, app_close, method)
  if not ctx.block_id then
    rex.client.queue(app_close)
    return
  end
  local blocks = blocks_in(ctx.session_id)
  local target = { session_id = ctx.session_id }
  if kind == "Pane" then
    target.block_id = ctx.block_id
  else
    for _, block in ipairs(blocks) do
      if block.block_id == ctx.block_id then target.window_id = block.window_id end
    end
    if not target.window_id then return end
  end
  local close = scope(target, blocks)
  if not close then return end
  local programs = {}
  for _, id in ipairs(close.terminals) do
    -- Rex's own close can't restore workers or warn about services.
    if #close.workers == 0 and not next(close.services) and rex_asks(id) then
      local current = scope(target, blocks_in(ctx.session_id), close)
      if current and #current.workers == 0 then rex.client.queue(app_close) end
      return
    end
    programs[#programs + 1] = running(id)
  end
  if #programs > 0 or next(close.services) then
    local dialog = assert(rex.exec.start({
      "osascript", "-l", "JavaScript", "-e", alert, kind, warning(programs, kind:lower(), close.services),
    }))
    pending = dialog
    -- Time out rather than close on a stale process snapshot, also when the
    -- dialog hangs before it shows: Rex then stops it as the action returns,
    -- and the app's later keys stop waiting behind it.
    local result = dialog:wait(20)
    if pending ~= dialog or not (result and result.ok) or result.stdout:match("^%s*(.-)%s*$") ~= "close" then return end
  end
  close = scope(target, blocks_in(ctx.session_id), close)
  if not close then return end
  -- The app destroys a session with no tabs, including its detached workers.
  for _, block_id in ipairs(close.workers) do show_in_tab(target.session_id, block_id) end
  if close.destroy then
    method, target = "session.destroy", { session_id = target.session_id }
  end
  -- The app's Undo Close limit (Settings > Interface); unset is 60, Off is 0.
  target.undoable_for_secs = tonumber(setting("undoCloseSeconds")) or 60
  assert(rex.call(method, target))
end

rex.action{
  name = "confirm_close",
  title = "Close Pane with Confirmation",
  run = drop_queued(function(ctx)
    confirm(ctx, "Pane", "client.close", "block.close")
  end),
}

rex.action{
  name = "confirm_close_tab",
  title = "Close Tab with Confirmation",
  run = drop_queued(function(ctx)
    confirm(ctx, "Tab", "client.tab.close", "session.close_window")
  end),
}
