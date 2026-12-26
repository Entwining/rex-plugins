local flavor = "org.entwining.usage"

if not rex.block_type then
  local settings = {}
  rex.plugin{ name = "usage", module = ... }
  local function target(view, block_id)
    for _, window in ipairs(view.windows) do
      if not block_id and window.window_id == view.active_window_id then return window end
      for _, layer in ipairs(window.layers) do
        for _, block in ipairs(layer.blocks) do
          if block.block_id == block_id then return window end
        end
      end
    end
  end

  rex.action{
    name = "usage", title = "Show Agent Usage",
    run = function(ctx)
      assert(ctx.session_id and not ctx.server,
        "Open Usage in a local Rex session and configure peers for other Macs.")
      local view = rex.session.view{}
      local window = view and target(view, ctx.block_id)
      if not window then return end
      for _, layer in ipairs(window.layers) do
        for _, block in ipairs(layer.blocks) do
          if block.flavor == flavor then
            rex.session.focus_block{ block_id = block.block_id }
            return
          end
        end
      end
      local size = ctx.block_id and rex.block.call("com.superlogical.terminal", "size", { block_id = ctx.block_id })
      local w = math.min(0.96, 88 / (size and size.columns or 120))
      local h = math.min(0.96, 21 / (size and size.rows or 32))
      assert(rex.session.new_layer{
        window_id = window.window_id, focus = true,
        -- Concurrent clients can see the same empty tab. Closing changes its revision.
        idempotency_key = flavor .. window.window_id .. "/" .. view.revision,
        bounds = { (1-w)/2, (1-h)/2, w, h },
        layout = { block = { flavor = flavor, options = settings } },
      })
    end,
  }
  return settings
end

-- Only masked identities, comparison keys and meter readings leave a host.
local collect = [=[
import datetime, fcntl, hashlib, json, os, pathlib, re, shutil, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

home = pathlib.Path.home()
config = json.loads(sys.argv[1])
now = int(time.time())
errors = (KeyError, IndexError, AttributeError, TypeError, ValueError, OSError, subprocess.SubprocessError)

def stamp(value):
    if isinstance(value, str) and value:
        value = re.sub(r"\.\d+", "", value).upper()
        return int(datetime.datetime.fromisoformat(value.replace("Z","+00:00")).timestamp())
    return int(value or 0)

def account(provider, email="", scope="", plan=""):
    name, _, domain = (email or "").partition("@")
    prefix = min(3, len(name)//2)
    suffix = min(2, max(0, len(name)-prefix-2))
    masked = name[:prefix] + "••" + (name[-suffix:] if suffix else "") + "@" + domain if domain else ""
    identity = hashlib.sha256(json.dumps([provider, email.lower(), scope]).encode()).hexdigest() if email else ""
    return dict(provider=provider, key=identity if scope else "", localId=identity, user=masked, plan=plan or "",
                meters=[], extras=[], observed=now)

def add(a, group, window, left, reset, observed=None):
    if not 0 <= left <= 100:
        return
    a["meters"].append(dict(group=group, window=window, left=round(left, 5),
                            reset=stamp(reset), observed=stamp(observed) if observed is not None else now))

def period(minutes, fallback):
    return {300:"5h",1440:"Day",10080:"Week",43200:"30d"}.get(minutes, str(minutes)+"m" if minutes else fallback)

def extra(a, label, value, expires=0, **info):
    if value is not None:
        a["extras"].append(dict(label=label, value=str(value), expires=stamp(expires), **info))

def codex():
    with subprocess.Popen(["codex", "app-server"], text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as proc:
        import threading
        timer = threading.Timer(10, proc.kill)
        timer.start()
        def call(i, method, params):
            print(json.dumps(dict(id=i, method=method, params=params)), file=proc.stdin, flush=True)
            for line in proc.stdout:
                msg = json.loads(line)
                if msg.get("id") == i:
                    return msg["result"]
            raise ValueError()
        try:
            call(0, "initialize", {"clientInfo":{"name":"rex-usage","version":"1"}})
            print('{"method":"initialized"}', file=proc.stdin, flush=True)
            account_data = call(1, "account/read", {"refreshToken":False})["account"]
            limits = call(2, "account/rateLimits/read", {})
        finally:
            timer.cancel()
            proc.kill()
    a = account("Codex", account_data.get("email"), limits.get("accountId"), account_data.get("planType"))
    if limits.get("ordinaryUsageAllowed") is False:
        a["warning"] = "Usage restricted"
    bank = limits.get("rateLimitResetCredits")
    if bank:
        from collections import Counter
        dates = Counter(c.get("expiresAt") or 0 for c in bank.get("credits") or [] if c["status"]=="available")
        for expiry, count in sorted(dates.items()):
            extra(a, "Banked resets", count, expiry)
        # A capped credit list leaves some expiration dates unknown.
        missing = bank["availableCount"] - sum(dates.values())
        if missing>0:
            extra(a, "Banked resets", missing, partial=True)
    primary = limits["rateLimits"]
    credits = primary.get("credits") or {}
    extra(a, "Credits", "Unlimited" if credits.get("unlimited") else credits.get("balance"))
    for name, q in (limits.get("rateLimitsByLimitId") or {"codex":primary}).items():
        group = "" if name == "codex" else q.get("limitName") or name
        for slot in ("primary","secondary"):
            w = q.get(slot)
            if w:
                add(a, group, period(w.get("windowDurationMins"),slot), 100-w["usedPercent"], w.get("resetsAt"))
        individual = q.get("individualLimit")
        if individual and individual.get("limit") != "unlimited" and individual.get("remainingPercent") is not None:
            add(a, group, "Budget", individual["remainingPercent"], individual.get("resetsAt"))
    return a

def cli(*args):
    return json.loads(subprocess.check_output(args, timeout=6, stderr=subprocess.DEVNULL))

def claude():
    path = pathlib.Path(config.get("claudeFile") or home/".cache/claude-statusline/rate-limits.json").expanduser()
    if not path.is_file():
        if shutil.which("claude") or config.get("claudeFile"):
            return dict(account("Claude"), warning="Connect statusline")
        return None
    login = {}
    for args in ([], ["--subscription"]):
        try:
            status = cli("claude", *args, "auth", "status")
            if status.get("loggedIn"):
                login = status
            break
        except subprocess.CalledProcessError:
            continue
        except errors:
            break
    a = account("Claude", login.get("email"), login.get("orgId"), login.get("planTier") or login.get("subscriptionType"))
    modified = path.stat().st_mtime
    data = json.loads(path.read_text())
    data = data.get("rate_limits",data)
    for kind, w in data.items():
        if not isinstance(w,dict) or w.get("used_percentage") is None:
            continue
        group = ""
        if kind.startswith("weekly_scoped:") or kind.startswith("seven_day_"):
            group = kind.split(":",1)[1] if ":" in kind else kind[10:]
            kind = "seven_day"
        window = {"five_hour":"5h","seven_day":"Week"}.get(kind,kind)
        add(a, group, window, 100-w["used_percentage"], w.get("resets_at"), w.get("observed_at", modified) or 0)
    a["observed"] = max((m["observed"] for m in a["meters"]), default=0)
    return a

def agy():
    a = account("agy")
    for group in cli("agy","usage","--json")["command"]["data"]["groups"]:
        for w in group["buckets"]:
            if w.get("remaining_fraction") is not None:
                add(a, group["name"], "Week" if w["window"]=="weekly" else w["window"],
                    100*w["remaining_fraction"], w.get("reset_time"))
    return a

def go():
    data = cli("curl","-q","-fsS","--max-time","5","--variable","%OPENCODE_GO_API_KEY",
               "--expand-header","Authorization: Bearer {{OPENCODE_GO_API_KEY}}",
               "https://opencode.ai/inference/go/v1/usage")
    a = account("Go")
    for name,w in data["usage"].items():
        window = {"rolling":"5h","weekly":"Week","monthly":"Month"}.get(name,name)
        add(a, "", window, 100-w["percent"], w.get("resetsAt"))
    return a

def snapshot(item):
    u = item["usage"]
    ident = u.get("identity") or u
    provider = {"opencodego":"Go","copilot":"Copilot","cursor":"Cursor","gemini":"Gemini",
                "codex":"Codex","claude":"Claude","antigravity":"agy"}.get(item["provider"],item["provider"])
    a = account(provider, ident.get("accountEmail"), plan=ident.get("loginMethod"))
    a["observed"] = stamp(u.get("updatedAt"))
    if u.get("dataConfidence")=="estimated" or not a["observed"]:
        a["warning"] = "Unverified reading"
        return a
    for slot in ("primary","secondary","tertiary"):
        w = u.get(slot)
        if w and w.get("usedPercent") is not None:
            label = (item.get("rateWindowLabels") or {}).get(slot) or slot
            add(a, "", period(w.get("windowMinutes"),label), 100-w["usedPercent"], w.get("resetsAt"), a["observed"])
    credits = item.get("credits") or {}
    extra(a, "Credits", credits.get("remaining"), credits.get("expiresAt"))
    bank = item.get("resetCredits") or {}
    extra(a, "Banked resets", bank.get("available"), bank.get("nextExpiresAt"), summary=True)
    if not a["meters"] and not a["extras"]:
        a["warning"]="No readings"
    return a

providers = {"go":("Go",go,900), "codex":("Codex",codex,300),
             "agy":("agy",agy,900), "claude":("Claude",claude,0)}

# Share the cooldown across panels on this host, including failed probes.
def probe(name):
    if name not in providers:
        return dict(account("Source"),warning="Unknown source")
    if name=="go" and not os.environ.get("OPENCODE_GO_API_KEY"):
        return dict(account("Go"),warning="Not configured")
    if name not in ("go","claude") and not shutil.which(name):
        return None
    provider, fn, ttl = providers[name]
    failed = account(provider)
    failed["warning"] = "Unavailable"
    try:
        if not ttl:
            return fn()
        folder = home/".cache/rex-usage"
        folder.mkdir(parents=True, exist_ok=True, mode=0o700)
        path = folder/(name+".json")
        with (folder/(name+".lock")).open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            saved = {}
            if path.exists():
                try:
                    saved = json.loads(path.read_text())
                except ValueError:
                    pass
            checked = int(time.time())
            if checked < saved.get("until",0) <= checked+ttl:
                return saved["data"]
            try:
                result = fn()
            except errors:
                result = saved.get("data",failed)
                result["stale"] = bool(result["meters"] or result["extras"])
                if not result["stale"]:
                    result["warning"] = "Unavailable"
            tmp = path.with_suffix(".tmp")
            tmp.write_text(json.dumps(dict(until=int(time.time())+ttl,data=result)))
            tmp.replace(path)
            return result
    except errors:
        return failed

with ThreadPoolExecutor() as pool:
    rows = [a for a in pool.map(probe,config.get("sources",["codex","claude","agy"])) if a]
for a in rows:
    if a["provider"]=="agy":
        a.update(plan=config.get("agy") or "", user=config.get("agyAccount") or "")
    if a["provider"]=="Go":
        a["user"]=config.get("goAccount") or "OpenCode Go"
for filename in config.get("snapshots",[]):
    try:
        path = pathlib.Path(filename).expanduser()
        data = json.loads(path.read_text())
        for item in data if isinstance(data,list) else [data]:
            try:
                rows.append(snapshot(item))
            except errors:
                rows.append(dict(account("Import"),warning="Invalid export"))
    except errors:
        rows.append(dict(account("Import"),warning="Unavailable"))
print(json.dumps(dict(rows=rows)))
]=]

-- rex.exec runs on the caller. The session determines where the probe runs.
local peer = [=[
import json, subprocess, sys
cmd = ["rex","--autostart=false","-S",sys.argv[1]]
sessions = json.loads(subprocess.check_output(cmd+["--timeout","4s","ls","--json"]))["sessions"]
if not sessions:
    print(json.dumps({"rows":[{"provider":"Host","warning":"No session"}]}))
    sys.exit()
result = subprocess.check_output(cmd+["--timeout","16s","do","-s",sessions[0]["session_id"],"--json","--args","-","-e",
    'return assert(rex.exec.session({"python3","-c",rex.args.source,rex.args.config},{timeout=14}))'],
    input=json.dumps(dict(source=sys.argv[2],config=sys.argv[3])).encode())
run = json.loads(result)
if run["ok"]:
    print(run["output"])
]=]

local Usage = rex.block_type{ name = flavor, title = "Usage" }
local bold = rex.tui.style{ bold = true }
local dim = rex.tui.style{ dim = true }
local plans = { promax = "Pro Max", pro = "Pro", plus = "Plus", max_20x = "Ultra", ultra = "Ultra" }

local function read(job)
  local result = job and job:wait()
  if not (result and result.ok) then return end
  local ok, data = pcall(rex.json.decode, result.stdout)
  if ok and type(data) == "table" then return data end
end

local function groupName(name)
  if name=="" then return "Account" end
  return (name:gsub(" [Mm]odels$",""):gsub(" and "," + "))
end

local function expired(m)
  return m.reset>0 and m.reset<=os.time()
end

local function newer(m, old)
  if not old then return true end
  if expired(old)~=expired(m) then return expired(old) end
  return m.observed>old.observed
end

local function overview(rows)
  local lines, models = {}, false
  for i,r in ipairs(rows) do
    if i>1 and rows[i-1].provider~=r.provider then table.insert(lines,false) end
    r.models=#r.groups>1 or (#r.groups==1 and r.groups[1].name~="")
    models=models or r.models
    r.start=#lines+1
    local function add(title, short, week, other)
      local oldest
      for _,m in pairs({short,week,other}) do
        oldest=math.min(oldest or m.observed,m.observed)
      end
      table.insert(lines,{i=i, title=title, short=short, week=week, other=other, observed=oldest})
    end
    if #r.groups==0 then add(r.warning or "—") end
    for _,g in ipairs(r.groups) do
      local title = r.models and groupName(g.name) or ""
      if g.windows["5h"] then table.insert(r.meters,g.windows["5h"]) end
      if g.windows.Week then table.insert(r.meters,g.windows.Week) end
      if g.windows["5h"] or g.windows.Week then add(title,g.windows["5h"],g.windows.Week) end
      for _,label in ipairs(g.other) do
        table.insert(r.meters,g.windows[label])
        add(title,nil,nil,g.windows[label])
      end
    end
    for _,m in ipairs(r.meters) do
      if m.stale then r.stale=true end
    end
    if r.stale then r.warning=r.warning and "Last known · "..r.warning or "Last known" end
    r.finish=#lines
  end
  return lines, models
end

local function rebuild(self)
  local previous = self.rows[self.selected]
  local byId, rows, order = {}, {}, {}
  for i, host in ipairs(self.hosts) do
    if self.filter == 0 or self.filter == i then
      local data = host.data and host.data.rows
      if not data or not data[1] then
        data = {{ provider = "Host", warning = host.pending and "Reading…" or data and "No sources" or "Offline" }}
      end
      local seen = {}
      for _, a in ipairs(data) do
        local id = a.key
        if not id or id == "" then
          local localId = a.provider .. "/" .. (a.localId or a.user or "")
          seen[localId] = (seen[localId] or 0) + 1
          id = i .. "/" .. localId .. "/" .. seen[localId]
        end
        local r = byId[id]
        if not r then
          if not order[a.provider] then order[a.provider] = #rows+1 end
          r = { id=id, provider=a.provider, user=a.user or "",
                host=host.name, meters={}, groups={}, index={}, position=#rows+1 }
          r.alias = self.aliases[a.provider .. ":" .. r.user]
          r.label = r.alias or r.user:match("^[^@]+") or "—"
          rows[#rows+1], byId[id] = r, r
        elseif r.host~=host.name then
          r.host = "Shared"
        end
        if not r.observed or (a.observed or 0)>r.observed then
          r.source, r.warning, r.stale = host.name, a.warning, a.stale
          r.plan = plans[a.plan] or a.plan or ""
          r.extras, r.observed = a.extras or {}, a.observed or 0
        end

        for _, m in ipairs(a.meters or {}) do
          m.source, m.stale = host.name, a.stale
          local g = r.index[m.group]
          if not g then
            g = { name=m.group, windows={}, other={} }
            r.index[m.group] = g
            table.insert(r.groups,g)
          end
          local old = g.windows[m.window]
          if not old and m.window ~= "5h" and m.window ~= "Week" then table.insert(g.other,m.window) end
          if newer(m,old) then g.windows[m.window] = m end
        end
      end
    end
  end
  table.sort(rows,function(a,b)
    if a.provider == b.provider then return a.position < b.position end
    return order[a.provider] < order[b.provider]
  end)
  self.lines,self.models=overview(rows)
  self.rows, self.selected = rows, 1
  if previous then
    for i,r in ipairs(rows) do
      if r.id == previous.id then self.selected=i return end
    end
    self.detail = false
  end
end

local function later(self,seconds,fn)
  if rex.after then rex.after(seconds,fn) else self:after(seconds,fn) end
end

local function refresh(self)
  if self.loading then return end
  if (self.nextRead or 0)>os.time() then
    if self.waiting then return end
    local function tick()
      self.waiting=math.max(0,self.nextRead-os.time())
      if self.waiting>0 then later(self,1,tick) else self.waiting=nil end
      self:redraw()
    end
    tick()
    return
  end
  self.notice=nil
  self.loading = true
  local function fetch()
    local opts = { timeout=22, stderr=false, env={ PATH=rex.exec.login_path() } }
    local jobs = {}
    for i,host in ipairs(self.hosts) do
      local config = rex.json.encode(host.config)
      local cmd = i==1 and {"python3","-c",collect,config} or {"python3","-c",peer,host.name,collect,config}
      host.pending = true
      jobs[i] = rex.exec.start(cmd,opts)
    end
    local before=self.rows[self.selected]
    for i,host in ipairs(self.hosts) do
      host.data,host.pending=read(jobs[i]),false
      rebuild(self)
      if i<#self.hosts then self:redraw() end
    end
    local after=self.rows[self.selected]
    if before and after and before.id==after.id and #after.meters>0 and
        #before.meters==#after.meters and after.observed<=before.observed then
      self.notice="No newer reading for this account"
      for _,m in ipairs(after.meters) do
        local group=before.index[m.group]
        local old=group and group.windows[m.window]
        if not old or m.observed~=old.observed or m.left~=old.left or m.reset~=old.reset or m.source~=old.source then
          self.notice=nil
          break
        end
      end
    end
    self.loading, self.nextRead = false, os.time()+10
    self:redraw()
  end
  later(self,0,fetch)
end

function Usage:create()
  local o = self.options
  self.aliases = o.aliases or {}
  self.hosts = {{ name=o.device or "Local", config={ agy=o.agy, agyAccount=o.agyAccount, goAccount=o.goAccount, sources=o.sources, snapshots=o.snapshots, claudeFile=o.claudeFile } }}
  for _,host in ipairs(o.peers or {}) do table.insert(self.hosts,{name=host.name,config=host}) end
  self.lines, self.rows, self.filter, self.selected, self.offset = {},{},0,1,0
  self:every(30,function() self:redraw() end)
  refresh(self)
end

local function choose(self,i)
  if self.detail or self.filter==i then return end
  self.filter, self.first, self.notice = i,1,nil
  if self.rows[1] then rebuild(self) end
end

local function inspect(self,i)
  self.notice=nil
  if self.rows[i] then self.selected,self.detail,self.offset=i,true,0 end
end

local function move(self,step)
  if self.detail then
    self.offset=math.min(self.maxOffset or 0,math.max(0,self.offset+step))
  else
    self.notice=nil
    self.selected=math.max(1,math.min(#self.rows,self.selected+step))
  end
end

function Usage.keys:up() move(self,-1) end
function Usage.keys:down() move(self,1) end
function Usage.keys:tab()
  if #self.hosts>1 then choose(self,(self.filter+1)%(#self.hosts+1)) end
end
function Usage.keys:enter()
  if not self.detail then inspect(self,self.selected) end
end
function Usage.keys:q() self:close() end
function Usage.keys:escape()
  if self.detail then self.detail=false else self:close() end
end
Usage.keys.right = Usage.keys.enter
function Usage.keys:left()
  self.detail=false
end
Usage.keys.r = refresh

function Usage.on:mouse(e)
  if e.kind=="wheel" and e.dy~=0 then
    move(self,e.dy>0 and 1 or -1)
  elseif e.kind=="press" and e.button=="left" then
    for _,hit in ipairs(self.hits) do
      if e.y==hit.y and e.x>=hit.x and e.x<hit.stop then hit.run(self,hit.arg) return end
    end
  end
end

local function date(t)
  return t and t>0 and os.date("%m-%d %H:%M",t) or "—"
end

local function interval(s)
  if s>=86400 then return math.floor(s/86400).."d "..math.floor(s%86400/3600).."h" end
  if s>=3600 then return math.floor(s/3600).."h "..math.floor(s%3600/60).."m" end
  return math.max(1,math.floor(s/60)).."m"
end

local function age(t)
  if not t or t==0 then return "—" end
  local s=os.time()-t
  if s<60 then return "now" end
  if s<3600 then return math.floor(s/60).."m ago" end
  if s<86400 then return math.floor(s/3600).."h ago" end
  return math.floor(s/86400).."d ago"
end

local width, clip = rex.text.width, rex.text.truncate
local low = rex.tui.style{fg=3,bold=true}
local empty = rex.tui.style{fg=1,bold=true}

local shade = "#394153"
local selected = rex.tui.style{bg=shade}
local highlight = {
  [dim]=rex.tui.style{bg=shade,fg="#b8becb"},
  [low]=rex.tui.style{bg=shade,fg=3,bold=true},
  [empty]=rex.tui.style{bg=shade,fg=1,bold=true},
}

function Usage:draw(s)
  self.hits={}
  local w,h = math.min(s.width-4,82),math.min(s.height,19)
  local narrow=w<79
  if not self.models then w=math.min(w,74) end
  local left,top = math.floor((s.width-w)/2)+1,math.floor((s.height-h)/2)
  if w<53 or h<12 then s:print(1,1,"Enlarge pane · Q Close") return end
  local shaded
  local function put(x,y,value,style)
    if x>=0 and x<w then
      if shaded then style=highlight[style] or selected end
      value=clip(value,w-x)
      s:print(left+x,top+y,style and style(value) or value)
    end
  end
  local function right(x,y,value,style) put(x-width(value),y,value,style) end
  local function hit(x,y,len,fn,arg)
    table.insert(self.hits,{x=x+left,y=y+top,stop=x+left+len,run=fn,arg=arg})
  end
  local function meter(x,y,m)
    if not m or expired(m) then return right(x,y,"—",dim) end
    local left=math.floor(m.left)
    local label=left==0 and m.left>0 and "<1%" or left.."%"
    right(x,y,label,left<=5 and empty or left<=20 and low or nil)
  end
  local row=self.rows[self.selected]
  local divider=string.rep("─",w)
  put(0,5,divider,dim)
  local space=h-10
  local last=h-1
  if self.detail and row then
    local lines={}
    local origin, mixed
    local function add(item,host)
      origin=origin or host
      if origin~=host then mixed=true end
      table.insert(lines,item)
    end
    for _,m in ipairs(row.meters) do add(m,m.source) end
    for _,e in ipairs(row.extras) do
      if tonumber(e.value)~=0 and (e.expires==0 or e.expires>os.time()) then
        if #lines==#row.meters and #lines>0 then table.insert(lines,false) end
        add(e,row.source)
      end
    end
    put(1,2,row.provider,bold)
    local plan=row.plan
    if origin and not mixed then plan=plan=="" and origin or plan.." · "..origin end
    plan=clip(plan,math.max(0,w-width(row.provider)-24))
    put(3+width(row.provider),2,plan,dim)
    local identity=row.alias and row.user~="" and row.alias.."  ·  "..row.user or row.alias or row.user
    right(w-1,2,clip(identity,math.max(0,w-6-width(row.provider..plan))))
    self.maxOffset=math.max(0,#lines-space)
    self.offset=math.min(self.offset,self.maxOffset)
    local compact=w<72
    local models=row.models
    local amount=compact and w-15 or math.max(40,w-36)
    local source=models and math.min(17,amount-23) or 1
    local col=mixed and math.min(source+14,amount-12) or models and 19 or 1
    if not mixed and not models then amount=math.floor((w-13)/2) end
    local resets=math.floor((amount+w-24)/2)
    if models then put(1,4,"Model",dim) end
    if mixed then put(source,4,"Source",dim) end
    put(col,4,"Window",dim)
    right(amount,4,"Left",dim)
    if not compact then put(resets,4,"Resets",dim) end
    put(w-13,4,"Updated",dim)
    if #lines==0 then put(1,6,row.warning or "No readings",dim) end
    local lastLine=math.min(#lines,self.offset+space)
    for i=self.offset+1,lastLine do
      local item=lines[i]
      local y=5+i-self.offset
      if not item then
        if i>self.offset+1 then put(0,y,divider,dim) end
      elseif item.window then
        if models and (i==self.offset+1 or lines[i-1].group~=item.group) then
          put(1,y,clip(groupName(item.group),(mixed and source or col)-2))
        end
        if mixed then put(source,y,clip(item.source,col-source-1),dim) end
        put(col,y,clip(item.window,amount-col-5),dim)
        meter(amount,y,item)
        if not compact then put(resets,y,expired(item) and "Ended" or date(item.reset),dim) end
        put(w-13,y,date(item.observed),dim)
      else
        put(models and 1 or col,y,item.label,dim)
        local available = models and (mixed and amount-col or amount-15) or amount-col-width(item.label)-1
        right(amount,y,width(item.value)>available and "…" or item.value)
        local expiry
        if item.expires>0 then
          expiry=(compact and "" or item.summary and "Next expiry " or "Expires ")..date(item.expires)
        elseif item.partial or item.summary then expiry=compact and "Unknown" or "Expiry unknown"
        elseif item.label=="Banked resets" then expiry="No expiry" end
        if mixed then put(source,y,clip(row.source,col-source-1),dim) end
        if expiry then right(w-1,y,expiry,dim) end
      end
    end
    if row.warning or self.notice then right(w-1,h-3,row.warning or self.notice,dim) end
    if self.maxOffset>0 then right(w-1,last,lastLine.."/"..#lines,dim) end
  else
    if #self.hosts>1 then
      local x=1
      local function tab(i,label)
        put(x,2,label,i==self.filter and bold or dim)
        hit(x,2,width(label),choose,i)
        x=x+width(label)+4
      end
      tab(0,"All hosts")
      local endX=w-15
      local start=1
      local size=0
      for i=1,self.filter do
        size=size+width(clip(self.hosts[i].name,endX-22))+4
        while size>endX-19 and start<i do
          size=size-width(clip(self.hosts[start].name,endX-22))-4
          start=start+1
        end
      end
      if start>1 then tab(start-1,"‹") end
      for i=start,#self.hosts do
        local label=clip(self.hosts[i].name,endX-22)
        if x+width(label)>endX-2 then tab(i,"›") break end
        tab(i,label)
      end
    else put(1,2,clip(self.hosts[1].name,w-15),bold) end
    if self.loading then right(w-1,2,"Refreshing…",dim) end
    local lines=self.lines
    local edge=narrow and w-1 or w-11
    local accountX=9
    local planX=self.models and 18 or 20
    local hostX=narrow and 18 or planX+10
    local hideHost=self.models and w<64
    local quotaX=hideHost and hostX or hostX+10
    put(1,4,"Agent",dim)
    put(accountX,4,"Account",dim)
    if not narrow then put(planX,4,"Plan",dim) end
    if not hideHost then put(hostX,4,"Host",dim) end
    if self.models then put(quotaX,4,"Model",dim) end
    right(edge-11,4,"5h left",dim)
    right(edge,4,"Week left",dim)
    if not narrow then right(w-1,4,"Updated",dim) end
    local first=math.min(self.first or 1,math.max(1,#lines-space+1))
    if row then first=math.min(row.start,math.max(first,row.finish-space+1)) end
    self.first=first
    for j=first,math.min(#lines,first+space-1) do
      local l=lines[j]
      local y=6+j-first
      if l then
        local r=self.rows[l.i]
        shaded=l.i==self.selected
        if shaded then put(0,y,string.rep(" ",w)) end
        if j==r.start or j==first then
          put(1,y,clip(r.provider,7))
          put(accountX,y,clip(r.label,(narrow and hostX or planX)-accountX-1))
          if not narrow then put(planX,y,clip(r.plan,8),dim) end
          if not hideHost then put(hostX,y,clip(r.host,9),dim) end
        end
        if #r.groups==0 then
          put(quotaX,y,clip(l.title,edge-quotaX),dim)
        else
          if l.title~="" then put(quotaX,y,clip(l.title,edge-quotaX-19)) end
          if l.other then
            right(edge-7,y,clip(l.other.window,10),dim)
            meter(edge,y,l.other)
          else
            meter(edge-11,y,l.short)
            meter(edge,y,l.week)
          end
        end
        if not narrow then right(w-1,y,age(l.observed),dim) end
        shaded=false
        hit(0,y,w,inspect,l.i)
      elseif j>first then
        put(0,y,divider,dim)
      end
    end
    if not row then put(1,6,"Reading quotas…",dim) end
    if row then
      local nextLimit
      for _,m in ipairs(row.meters) do
        if m.reset>0 and not expired(m) and (not nextLimit or m.left<nextLimit.left or
          (m.left==nextLimit.left and m.reset<nextLimit.reset)) then nextLimit=m end
      end
      if row.warning or self.notice then right(w-1,h-3,clip(row.warning or self.notice,w-2),dim)
      elseif nextLimit then
        local group=nextLimit.group=="" and "" or groupName(nextLimit.group).." · "
        local label=nextLimit.window=="Week" and "Weekly" or nextLimit.window
        local when=date(nextLimit.reset)
        local prefix=clip(group..label.." resets",w-width(when)-3)
        put(1,h-3,prefix,dim)
        put(width(prefix)+2,h-3,when,dim)
        local suffix=" · "..interval(nextLimit.reset-os.time())
        local x=width(prefix)+width(when)+2
        if x+width(suffix)<w then put(x,h-3,suffix,dim) end
      end
    end
    if #lines>space then right(w-1,last,self.selected.."/"..#self.rows,dim) end
  end
  local x=1
  local function hint(key,label,fn)
    put(x,last,key,bold)
    put(x+width(key)+1,last,label,dim)
    if fn then hit(x,last,width(key..label)+1,fn) end
    x=x+width(key..label)+(narrow and 3 or 5)
  end
  if self.detail then
    hint("←","Back",Usage.keys.left)
    if self.maxOffset>0 and not narrow then hint("↑↓","Scroll") end
  else
    if not narrow then hint("↑↓","Select") end
    if #self.hosts>1 then hint("Tab","Host",Usage.keys.tab) end
    hint("→","Details",Usage.keys.right)
  end
  hint("R",self.loading and "Reading" or self.waiting and self.waiting.."s" or "Refresh",refresh)
  hint("Q","Close",Usage.keys.q)
end
