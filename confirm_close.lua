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

local function process(block_id)
  return rex.block.call("com.superlogical.terminal", "process", { block_id = block_id })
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
  local status = rex.block.call("com.superlogical.terminal", "program_status", { block_id = block_id })
  for _, record in ipairs(status and status.records or {}) do
    if record.state == "working" or record.state == "blocked" then return true end
  end
  return false
end

local function warning(programs, target)
  local last = #programs
  local sentence
  if last == 1 then
    sentence = programs[1] .. " is still running. Closing the " .. target .. " will end it."
  else
    local names = last > 3 and programs[1] .. ", " .. programs[2] .. ", and " .. last - 2 .. " others"
      or table.concat(programs, ", ", 1, last - 1) .. (last > 2 and "," or "") .. " and " .. programs[last]
    sentence = names .. " are still running. Closing the " .. target .. " will end them."
  end
  -- Capitalize the unknown-status phrase, not program names.
  return (sentence:gsub("^a program", "A program"))
end

local function setting(key)
  return (rex.exec({ "defaults", "read", "com.superlogical.rex", "Workspace." .. key }).stdout:gsub("%s+$", ""))
end

-- The transfer endpoint used by rex cp has no view or terminal process.
local function is_transfer(block)
  return block.flavor == "com.superlogical.fs.fs"
end

-- The live detached blocks, such as agents' workers, that would be all the
-- session has left after `target` closes, or nil if tabs remain.
local function left_behind(target, block_ids)
  local detached, tabs_remain = {}, false
  for _, block in ipairs(assert(rex.call("session.list_blocks", { session_id = target.session_id })).blocks) do
    if not block.window_id then
      if not is_transfer(block) then detached[#detached + 1] = block.block_id end
    elseif block.window_id == target.window_id then
      assert(block_ids[block.block_id], "a pane joined the tab while asking")
    elseif block.block_id ~= target.block_id then
      tabs_remain = true
    end
  end
  if tabs_remain then return nil end
  local live = {}
  for _, block_id in ipairs(detached) do
    local info = process(block_id)
    -- An idle shell counts as live: jobs may run behind its prompt.
    if not (info and info.last_exit) then live[#live + 1] = block_id end
  end
  return live
end

-- The programs to ask about before closing `target`, or nil to let Rex ask,
-- which it does once for a whole tab.
local function programs_in(target, block_ids)
  local programs, ask_here = {}, false
  for _, block_id in ipairs(block_ids) do
    if not ask_here and rex_asks(block_id) then
      -- Rex's own close would end these with the session.
      ask_here = #(left_behind(target, block_ids) or {}) > 0
      if not ask_here then return nil end
    end
    programs[#programs + 1] = running(block_id)
  end
  return programs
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
local function confirm(kind, app_close, method, target, block_ids)
  local programs = programs_in(target, block_ids)
  if not programs then
    rex.client.queue(app_close)
    return
  end
  if #programs > 0 then
    local dialog = assert(rex.exec.start({
      "osascript", "-l", "JavaScript", "-e", alert, kind, warning(programs, kind:lower()),
    }))
    pending = dialog
    -- Time out rather than close on a stale process snapshot, also when the
    -- dialog hangs before it shows: Rex then stops it as the action returns,
    -- and the app's later keys stop waiting behind it.
    local result = dialog:wait(20)
    if pending ~= dialog or not (result and result.ok) or result.stdout:match("^%s*(.-)%s*$") ~= "close" then return end
  end
  -- The app destroys an emptied session it shows, detached blocks included,
  -- unless Closing last tab (Settings > Interface) keeps it. So live ones come
  -- back into view before the close, and without any, destroying the session
  -- while it has a tab keeps the undo that the app's destroy loses.
  local live = left_behind(target, block_ids)
  for _, block_id in ipairs(live or {}) do show_in_tab(target.session_id, block_id) end
  if live and #live == 0 and setting("lastTabCloseBehavior") ~= "keepSession" then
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
    if not ctx.block_id then
      rex.client.queue("client.close")
      return
    end
    local target = { session_id = ctx.session_id, block_id = ctx.block_id }
    local blocks = assert(rex.call("session.list_blocks", { session_id = ctx.session_id })).blocks
    for _, block in ipairs(blocks) do
      if block.block_id == ctx.block_id then
        confirm("Pane", "client.close", "block.close", target, is_transfer(block) and {} or { ctx.block_id })
        return
      end
    end
  end),
}

rex.action{
  name = "confirm_close_tab",
  title = "Close Tab with Confirmation",
  run = drop_queued(function(ctx)
    if not ctx.block_id then
      rex.client.queue("client.tab.close")
      return
    end
    local blocks = assert(rex.call("session.list_blocks", { session_id = ctx.session_id })).blocks
    local window_id
    for _, block in ipairs(blocks) do
      if block.block_id == ctx.block_id then window_id = block.window_id end
    end
    assert(window_id)
    local block_ids = {}
    for _, block in ipairs(blocks) do
      if block.window_id == window_id then
        if not is_transfer(block) then block_ids[#block_ids + 1] = block.block_id end
        block_ids[block.block_id] = true
      end
    end
    confirm("Tab", "client.tab.close", "session.close_window",
      { session_id = ctx.session_id, window_id = window_id }, block_ids)
  end),
}
