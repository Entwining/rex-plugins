-- rex.ui.pick asks every connected app, including those on other devices.
local alert = [=[
ObjC.import("AppKit")
ObjC.import("QuartzCore")
ObjC.bindFunction("alarm", ["unsigned int", ["unsigned int"]])

function place(panel, rex) {
  const windows = ObjC.deepUnwrap(ObjC.castRefToObject($.CGWindowListCopyWindowInfo($.kCGWindowListOptionOnScreenOnly, 0)))
    .filter(w => w.kCGWindowOwnerPID == rex.processIdentifier && w.kCGWindowLayer == 0)
  // Rex sometimes puts an offset, untitled window first. Titles require Screen Recording.
  const front = windows.find(w => w.kCGWindowName) || windows[0]
  if (!front) return panel.center
  const { X, Y, Width, Height } = front.kCGWindowBounds
  const screens = $.NSScreen.screens.js
  const bounds = $.NSMakeRect(X, screens[0].frame.size.height - Y - Height, Width, Height)
  const area = screen => {
    const size = $.NSIntersectionRect(screen.visibleFrame, bounds).size
    return size.width * size.height
  }
  const screen = screens.reduce((a, b) => area(a) >= area(b) ? a : b)
  const { width, height } = panel.frame.size
  const visible = screen.visibleFrame
  const clamp = (value, start, span) => Math.min(Math.max(value, start), start + span)
  panel.setFrameOrigin($.NSMakePoint(
    clamp(X + (Width - width) / 2, visible.origin.x, visible.size.width - width),
    clamp(bounds.origin.y + (Height - height) * 0.7, visible.origin.y, visible.size.height - height),
  ))
}

function run() {
  const app = $.NSApplication.sharedApplication
  app.setActivationPolicy($.NSApplicationActivationPolicyAccessory)
  const alert = $.NSAlert.alloc.init
  const bundle = "com.superlogical.rex"
  const findRex = () => $.NSRunningApplication.runningApplicationsWithBundleIdentifier(bundle).firstObject
  alert.icon = findRex().icon
  const closeCell = alert.addButtonWithTitle("Close").cell
  alert.addButtonWithTitle("Cancel")
  alert.layout
  const window = alert.window
  // Activating another app makes Rex refocus a tab we just closed. The mask exceeds 32 bits.
  const panel = $.NSPanel.alloc.initWithContentRectStyleMaskBackingDefer(window.frame,
    Number(BigInt(window.styleMask) | BigInt($.NSWindowStyleMaskNonactivatingPanel)), $.NSBackingStoreBuffered, false)
  panel.titlebarAppearsTransparent = window.titlebarAppearsTransparent
  panel.titleVisibility = window.titleVisibility
  panel.opaque = window.isOpaque
  panel.backgroundColor = window.backgroundColor
  panel.level = $.NSModalPanelWindowLevel
  panel.animationBehavior = $.NSWindowAnimationBehaviorNone
  place(panel, findRex())
  // The first frame ignores alphaValue. Prime it off-screen, then hide it until needed.
  panel.setFrameOrigin($.NSMakePoint(-20000, -20000))
  panel.orderFrontRegardless
  panel.alphaValue = 0
  panel.orderOut($())

  const settings = $.NSUserDefaults.alloc.initWithSuiteName(bundle)
  settings.stringForKey("Workspace.appIcon")
  const input = $.NSFileHandle.fileHandleWithStandardInput
  const pulse = $(" ").dataUsingEncoding($.NSUTF8StringEncoding)
  do {
    $.alarm(5)
  } while (input.readDataOfLength(1).isEqualToData(pulse))
  // Reload can cancel the waiting action while this detached panel is already open.
  $.alarm(20)
  const data = input.readDataToEndOfFile
  if (!data.length) return
  const [kind, message] = ObjC.deepUnwrap($.NSJSONSerialization.JSONObjectWithDataOptionsError(data, 0, $()))

  const choice = settings.stringForKey("Workspace.appIcon").js
  const rex = findRex()
  const art = choice && $.NSBundle.bundleWithURL(rex.bundleURL).imageForResource(choice[0].toUpperCase() + choice.slice(1) + "AppIcon")
  if (art && !art.isNil()) {
    // Rex's alternate artwork lacks the standard macOS icon inset.
    const icon = $.NSImage.alloc.initWithSize($.NSMakeSize(1024, 1024))
    icon.lockFocus
    art.drawInRect($.NSMakeRect(100, 100, 824, 824))
    icon.unlockFocus
    alert.icon = icon
  }
  alert.messageText = "Close " + kind + "?"
  alert.informativeText = message
  alert.layout
  panel.setContentSize(window.frame.size)
  panel.contentView = window.contentView
  panel.orderFrontRegardless
  place(panel, rex)
  panel.makeKeyWindow
  panel.defaultButtonCell = closeCell
  $.NSNotificationCenter.defaultCenter.addObserverForNameObjectQueueUsingBlock(
    $.NSWindowDidResignKeyNotification, panel, $(), () => app.abortModal)
  $.NSAnimationContext.beginGrouping
  $.NSAnimationContext.currentContext.duration = 0.1
  $.NSAnimationContext.currentContext.timingFunction = $.CAMediaTimingFunction.functionWithControlPoints(0.23, 1, 0.32, 1)
  panel.animator.alphaValue = 1
  $.NSAnimationContext.endGrouping
  return app.runModalForWindow(panel) == $.NSAlertFirstButtonReturn ? "close" : "cancel"
}
]=]

local standby, pending

local function prepare()
  if standby and standby:running() then return end
  local dialog = assert(rex.exec.start({
    "osascript", "-l", "JavaScript", "-e", alert,
  }, { stdin = true, detach = true }))
  standby = dialog
  -- Reload cancels timers but leaves detached processes alive. The idle reader expires after five seconds.
  local function renew()
    if standby == dialog and dialog:write(" ") then rex.after(2, renew) end
  end
  renew()
end

local function prewarm()
  -- A recurring timer keeps one-off `rex do` scripts alive.
  if not rex.args then rex.after(0, prepare) end
end
prewarm()

local function ask(kind, message)
  prepare()
  local dialog = standby
  pending, standby = dialog, nil
  dialog:write("!" .. rex.json.encode{ kind, message })
  dialog:close_stdin()
  local result = dialog:wait(20)
  if not result then dialog:kill("SIGKILL") end
  prewarm()
  if pending ~= dialog then return end
  pending = nil
  return result and result.ok and result.stdout == "close\n"
end

local terminal = "com.superlogical.terminal"
local shells = { bash = true, fish = true, sh = true, zsh = true }

local function setting(key)
  return (rex.exec({ "defaults", "read", "com.superlogical.rex", "Workspace." .. key }).stdout:gsub("%s+$", ""))
end

local function process(id)
  return rex.block.call(terminal, "process", { block_id = id }) or {}
end

local function running(id)
  local info = process(id)
  if info.last_exit then return end
  local foreground = info.foreground
  -- A shell running a script isn't an idle login shell.
  if foreground and shells[foreground.name] and (foreground.argv0 or ""):match("^-") then return end
  return foreground and (foreground.script or foreground.argv0 or foreground.name):match("[^/]+$")
    or "a program of unknown status"
end

local function warning(names, target, services)
  local lines, count = {}, #names
  if count == 1 then
    lines[1] = names[1] .. " is still running. Closing the " .. target .. " will end it."
  elseif count > 1 then
    local list = count > 3 and names[1] .. ", " .. names[2] .. ", and " .. count - 2 .. " others"
      or table.concat(names, ", ", 1, count - 1) .. (count == 3 and ", and " or " and ") .. names[count]
    lines[1] = list .. " are still running. Closing the " .. target .. " will end them."
  end
  local risk
  for _, service in pairs(services) do
    risk = risk and risk ~= service and "file transfers or forwarded connections" or service
  end
  if risk then
    lines[#lines + 1] = "Closing this " .. target .. " will close the session and may interrupt " .. risk .. "."
  end
  return (table.concat(lines, "\n\n"):gsub("^a program", "A program"))
end

local function scope(ctx, key, before)
  local blocks = assert(rex.session.list_blocks{}).blocks
  local id = before and before.id or ctx[key]
  if not id then
    for _, block in ipairs(blocks) do
      if block.block_id == ctx.block_id then id = block[key] end
    end
  end
  local close = { id = id, panes = {}, terminals = {}, workers = {}, services = {} }
  local workers, services, last = {}, {}, true
  for _, block in ipairs(blocks) do
    local block_id = block.block_id
    local is_terminal = block.creator_name == terminal
      or (not block.creator_name and (not block.flavor or block.flavor == terminal .. ".shell"))
    if not block.window_id then
      if is_terminal then
        workers[#workers + 1] = block_id
      elseif block.flavor == "com.superlogical.fs.fs" then
        services[block_id] = "file transfers"
      elseif block.creator_name == "com.superlogical.tunnel" then
        services[block_id] = "forwarded connections"
      end
    elseif block[key] == id then
      if before and not before.panes[block_id] then return end
      close.panes[block_id] = true
      if is_terminal then close.terminals[#close.terminals + 1] = block_id end
    else
      last = false
    end
  end
  if not next(close.panes) then return end
  if not last then return close end
  -- Only a service warning needs a remote worker lookup before the prompt.
  if not before and not next(services) then
    close.workers = workers
    return close
  end
  for _, worker in ipairs(workers) do
    -- Even an idle detached shell can have background jobs.
    if not process(worker).last_exit then
      close.workers[#close.workers + 1] = worker
      if not before then return close end
    end
  end
  if #close.workers == 0 and setting("lastTabCloseBehavior") ~= "keepSession" then
    for service in pairs(services) do
      if before and not before.services[service] then return end
    end
    close.services, close.destroy = services, true
  end
  return close
end

local function confirm(ctx, kind, key, app_close, method)
  if not ctx.block_id then return rex.client.queue(app_close) end
  local before = scope(ctx, key)
  if not before then return end
  local names, native = {}, false
  local can_delegate = #before.workers == 0 and not next(before.services)
  for _, id in ipairs(before.terminals) do
    if can_delegate then
      -- With automatic confirmation Rex asks for done/error only if the result is unseen.
      local status = rex.block.call(terminal, "program_status", { block_id = id })
      for _, record in ipairs(status and status.records or {}) do
        if record.state == "working" or record.state == "blocked" then native = true end
      end
      if native then break end
    end
    names[#names + 1] = running(id)
  end
  if not native and (#names > 0 or next(before.services)) then
    if not ask(kind, warning(names, kind:lower(), before.services)) then return end
  end
  local current = scope(ctx, key, before)
  if not current then return end
  if native then
    if #current.workers == 0 then rex.client.queue(app_close) end
    return
  end
  -- Without tabs Rex destroys the session. Each worker needs an anchor in a new tab.
  for _, id in ipairs(current.workers) do
    local shell = assert(rex.session.new_window{
      focus = false, layout = { block = { flavor = terminal .. ".shell" } },
    }).block_ids[1]
    assert(rex.session.move_block{ block_id = id, anchor_block_id = shell })
    assert(rex.call("block.close", { session_id = ctx.session_id, block_id = shell }))
  end
  -- Close by ID on the calling client to preserve Undo without a second prompt.
  local target = { session_id = ctx.session_id }
  target.undoable_for_secs = tonumber(setting("undoCloseSeconds")) or 60
  -- The app loses Undo if it destroys the empty session first.
  if current.destroy then
    method = "session.destroy"
  else
    target[key] = current.id
  end
  assert(rex.call(method, target))
end

local previous, ended
local function register(kind, name, key, app_close, method)
  rex.action{
    name = name,
    title = "Close " .. kind .. " with Confirmation",
    run = function(ctx)
      -- A repeated key can queue behind its own confirmation. Rex's os.clock measures elapsed time.
      if previous and ctx.client_id == previous.client_id and ctx.block_id == previous.block_id
        and os.clock() - ended < 0.2 then return end
      if pending then pending:kill() end
      pending = nil
      confirm(ctx, kind, key, app_close, method)
      previous, ended = ctx, os.clock()
    end,
  }
end

register("Pane", "confirm_close", "block_id", "client.close", "block.close")
register("Tab", "confirm_close_tab", "window_id", "client.tab.close", "session.close_window")
