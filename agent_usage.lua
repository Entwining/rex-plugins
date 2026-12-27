local flavor = "org.entwining.usage"

local function query(settings, refresh)
  return rex.json.encode{
    sources=settings.sources, snapshots=settings.snapshots, claudeFile=settings.claudeFile,
    agy=settings.agy, refresh=refresh,
  }
end

local function decoded(result)
  if result and result.ok then
    local ok,data=pcall(rex.json.decode,result.stdout)
    if ok and type(data)=="table" then return data end
  end
end

local function hostRows(result, localHost)
  local warning = localHost and "Unavailable" or "Offline"
  if result and result.timed_out then
    warning = "Timed out"
  elseif result and result.ok then
    local data = decoded(result)
    if data and type(data.rows)=="table" then
      if data.rows[1] then return data.rows end
      warning = "No supported sources"
    end
  end
  return {{provider="Host", warning=warning}}
end

local function register(module, collect)
  local settings = {}
  if module=="rex-plugins.usage" or module=="rex-plugins.agent_usage" then
    package.loaded["rex-plugins.usage"] = settings
    package.loaded["rex-plugins.agent_usage"] = settings
  end
  rex.plugin{ name = "usage", module = module }

  -- Check the original Lua keys before JSON can drop or stringify them.
  local function list(values, path)
    assert(type(values)=="table", path.." must be a table")
    local count = 0
    for _ in pairs(values) do
      count = count+1
      assert(values[count]~=nil, path.." must be a list without gaps or named fields")
    end
  end

  local function validate()
    for key, value in pairs(settings) do
      if key=="sources" or key=="aliases" then
        local kind = key=="sources" and "boolean" or "string"
        assert(type(value)=="table", "usage."..key.." must be a table")
        for name, entry in pairs(value) do
          assert(type(name)=="string" and type(entry)==kind,
            "usage."..key.." must map names to "..kind.." values")
        end
      elseif key=="snapshots" then
        list(value, "usage.snapshots")
        for _, entry in ipairs(value) do
          assert(type(entry)=="string", "usage.snapshots must list strings")
        end
      elseif key=="agy" or key=="claudeFile" or key=="device" then
        assert(type(value)=="string", "usage."..key.." must be a string")
      elseif key=="share" then
        assert(type(value)=="boolean", "usage.share must be a boolean")
      elseif key=="peers" then
        list(value, "usage.peers")
        local seen = {}
        for i, name in ipairs(value) do
          local path = "usage.peers["..i.."]"
          assert(type(name)=="string" and name:find("%S") and not name:find("[%c:/]"),
            path.." needs a host label from rex hosts")
          assert(not seen[name], path.." repeats a host")
          seen[name] = true
        end
      else
        error("usage has an unknown setting")
      end
    end
  end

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

  local function open_remote(ctx)
    -- Let the session host use its own settings. An unrelated action can also be named "usage".
    local catalog = rex.call("block_creator.list")
    for _, creator in ipairs(catalog and catalog.creators or {}) do
      for _, entry in ipairs(creator.flavors or {}) do
        if entry.flavor == flavor then
          assert(rex.call("client.action", {
            action = "usage", session_id = ctx.session_id, block_id = ctx.block_id,
          }))
          return
        end
      end
    end
    error("Install Usage on the session host or open it in a local tab.", 0)
  end

  rex.action{
    name = "usage", title = "Show Agent Usage",
    args = { read_quotas = "object?" },
    run = function(ctx, args)
      if args and args.read_quotas then
        validate()
        if settings.share==false then return {rows={{provider="Host", warning="Sharing off"}}} end
        local result = rex.exec({"python3", "-c", collect, query(settings, args.read_quotas.refresh==true)},
          {timeout=14, stderr=false, env={PATH=rex.exec.login_path()}})
        return {rows=hostRows(result,true)}
      end
      assert(ctx.session_id, "Open a Rex session to show Usage.")
      if ctx.server then return open_remote(ctx) end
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
      validate()
      local options = {session=ctx.session_id, settings=settings}
      local server = rex.call("server.status")
      if server then
        options.id = server.host_id
        options.instance = server.instance_id
      end
      local size = ctx.block_id and rex.block.call("com.superlogical.terminal", "size", { block_id = ctx.block_id })
      local w = math.min(0.96, 88 / (size and size.columns or 120))
      local h = math.min(0.96, 21 / (size and size.rows or 32))
      assert(rex.session.new_layer{
        window_id = window.window_id, focus = true,
        -- Concurrent clients can see the same empty tab. Closing changes its revision.
        idempotency_key = flavor .. window.window_id .. "/" .. view.revision,
        bounds = { (1-w)/2, (1-h)/2, w, h },
        layout = { block = { flavor = flavor, options = options } },
      })
    end,
  }
  return settings
end

local collect = [=[
import datetime, fcntl, hashlib, json, math, os, pathlib, re, shutil, signal, subprocess, sys, tempfile, threading, time
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager

home = pathlib.Path.home()
config = json.loads(sys.argv[1]) or {}
now = int(time.time())
deadline = time.monotonic()+12  # A peer allows 14 seconds for collection.
errors = (KeyError, IndexError, AttributeError, TypeError, ValueError, OverflowError,
          OSError, subprocess.SubprocessError, RecursionError)

def stamp(value):
    if not value:
        return 0
    if isinstance(value, str) and not value.lstrip("-").isdigit():
        value = re.sub(r"\.\d+", "", value).upper()
        date = datetime.datetime.fromisoformat(value.replace("Z","+00:00"))
        value = date.timestamp() if date.year>=1970 else 0
    if isinstance(value, bool) or int(value) >= 253402300800:
        raise ValueError()
    return max(0,int(value))

def number(value):
    return type(value) in (float,int) and math.isfinite(value)

def label(value, fallback=""):
    if isinstance(value,str) and re.fullmatch(r"[\w .+&()/:-]{1,60}",value) and not re.search(r"[\w-]{24}",value):
        return value.strip() or fallback
    return fallback

def digest(*values):
    return hashlib.sha256(json.dumps(values,sort_keys=True).encode()).hexdigest()

def account(provider, email="", scope="", plan="", *, warning=None):
    if not isinstance(email,str) or not re.fullmatch(r"[\w.+%-]+@[a-zA-Z0-9.-]+",email):
        email = ""
    name, _, domain = email.partition("@")
    prefix = min(3, len(name)//2)
    suffix = min(2, max(0, len(name)-prefix-2))
    masked = name[:prefix] + "••" + (name[-suffix:] if suffix else "") + "@" + domain if domain else ""
    user = digest(provider,email.lower()) if email else ""
    identity = digest(user,scope) if user and isinstance(scope,str) and scope else ""
    row = dict(provider=provider,key=identity,localId=identity or user,user=masked,plan=label(plan),
               meters=[],extras=[],observed=0)
    if warning:
        row["warning"] = warning
    return row

def add(a, group, window, used, reset, observed=None):
    if not number(used) or not 0 <= used <= 100:
        return
    try:
        reset = stamp(reset)
        seen = stamp(observed) if observed is not None else a["observed"]
    except errors:
        return
    a["meters"].append(dict(group=label(group),window=label(window,"Limit"),left=round(100-used,5),
                            reset=reset,observed=seen))

def period(minutes, fallback):
    if not number(minutes) or minutes<=0:
        return fallback
    return {300:"5h",1440:"Day",10080:"Week",43200:"30d"}.get(minutes,f"{minutes:g}m")

def extra(a, name, value, expires=0, **info):
    if number(value) or (isinstance(value,str) and re.fullmatch(
            r"Unlimited|(?:[A-Z]{3} ?|[$€£¥])?-?\d[\d.,]*(?: ?(?:[A-Z]{3}|credits|points|requests|resets))?",value)):
        a["extras"].append(dict(label=name,value=str(value),expires=stamp(expires),**info))

def banked(a, total, dates):
    by_expiry = Counter(stamp(date) for date in dates)
    for expiry,count in sorted(by_expiry.items()):
        extra(a,"Banked resets",count,expiry)
    missing = total-sum(by_expiry.values())
    if missing>0:
        extra(a,"Banked resets",missing,partial=True)

def readings(a):
    return a["meters"] or a["extras"]

# Each CLI has its own process group, outside the signal Rex sends on close.
running = set()
def cancel(*_):
    global deadline
    deadline = None
    for stop in tuple(running):
        stop()
    sys.exit()

signal.signal(signal.SIGTERM, cancel)

def timeout(seconds):
    if deadline is None:
        sys.exit()
    left = deadline-time.monotonic()
    if left<=0:
        raise TimeoutError()
    return min(seconds,left)

@contextmanager
def process(cmd, seconds, **kwargs):
    seconds = timeout(seconds)
    with subprocess.Popen(cmd,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,
                          start_new_session=True,**kwargs) as proc:
        expired = False
        def stop(timed_out=False):
            nonlocal expired
            expired = timed_out
            try:
                os.killpg(proc.pid,signal.SIGKILL)
            except ProcessLookupError:
                pass
        timer = threading.Timer(seconds,stop,args=(True,))
        timer.start()
        running.add(stop)
        try:
            if deadline is None:
                sys.exit()
            yield proc
        finally:
            running.remove(stop)
            timer.cancel()
            timer.join()
            if expired:
                raise TimeoutError()
            if proc.returncode is None:
                stop()
            if deadline is None:
                sys.exit()

def run(args, seconds=6, check=False, **kwargs):
    with process(args,seconds,stdin=subprocess.DEVNULL,text=True,**kwargs) as proc:
        output,_ = proc.communicate()
    result = subprocess.CompletedProcess(args,proc.returncode,output)
    if check:
        result.check_returncode()
    return result

class RpcError(ValueError):
    pass

def frame(stream):
    size = 0
    while True:
        line = stream.readline(4096)
        if not line.endswith(b"\n"):
            raise ValueError()
        if not line.strip():
            break
        name,_,value = line.partition(b":")
        if name.lower()==b"content-length":
            size = int(value)
    if not 0<size<=1048576:
        raise ValueError()
    return stream.read(size)

@contextmanager
def rpc(cmd, framed=False, version=False, env=None):
    with process(cmd,10,stdin=subprocess.PIPE,cwd=home,env=env) as proc:
        def call(i, method, params):
            request = dict(method=method)
            if i is not None:
                request.update(id=i,params=params)
            if framed or version:
                request["jsonrpc"] = "2.0"
            data = json.dumps(request).encode()
            if framed:
                data = f"Content-Length: {len(data)}\r\n\r\n".encode()+data
            else:
                data += b"\n"
            proc.stdin.write(data)
            proc.stdin.flush()
            while i is not None:
                msg = json.loads(frame(proc.stdout) if framed else proc.stdout.readline(1048576))
                if msg.get("id")==i and "method" not in msg:
                    if msg.get("error"):
                        raise RpcError(msg["error"].get("code"))
                    return msg["result"]
        yield call

def codex_login(call):
    result = call(1,"account/read",{"refreshToken":False})
    info = result["account"]
    if info is None:
        return account("Codex",warning="Signed out")
    if info.get("type","chatgpt")!="chatgpt":
        return account("Codex",warning="No subscription")
    a = account("Codex",info.get("email"),plan=info.get("planType"))
    a["principal"] = a["localId"]
    user = result.get("userId")
    if a["localId"] or user:
        a["localId"] = digest(a["localId"],user,info.get("workspaceName"),a["plan"])
    return a

def codex(a, call):
    limits = call(2,"account/rateLimits/read",{})
    if limits.get("ordinaryUsageAllowed") is False:
        a["warning"] = "Usage restricted"
    bank = limits.get("rateLimitResetCredits")
    if bank:
        banked(a,bank["availableCount"],(c.get("expiresAt") for c in bank.get("credits") or []
                                         if c["status"]=="available"))
    primary = limits["rateLimits"]
    credits = primary.get("credits") or {}
    extra(a,"Credits","Unlimited" if credits.get("unlimited") else credits.get("balance"))
    for name,q in (limits.get("rateLimitsByLimitId") or {"codex":primary}).items():
        group = "" if name=="codex" else q.get("limitName") or name
        for slot in ("primary","secondary"):
            w = q.get(slot)
            if w:
                add(a,group,period(w.get("windowDurationMins"),slot),w.get("usedPercent"),w.get("resetsAt"))
        budget = q.get("individualLimit")
        if budget:
            if budget.get("limit")=="unlimited":
                extra(a,label(group,"Budget"),"Unlimited",budget.get("resetsAt"))
            elif number(budget.get("remainingPercent")):
                add(a,group,"Budget",100-budget["remainingPercent"],budget.get("resetsAt"))
    if a["principal"] and isinstance(limits.get("accountId"),str) and limits["accountId"]:
        a["key"] = digest(a["principal"],limits["accountId"])

def claude_login(cmd):
    result = run(cmd+["auth","status","--json"],3,cwd=home)
    if result.returncode and len(cmd)==1 and not result.stdout.strip():
        cmd.append("--subscription")
        result = run(cmd+["auth","status","--json"],3,cwd=home)
    info = json.loads(result.stdout)
    if info["loggedIn"] is False:
        return account("Claude",warning="Signed out")
    result.check_returncode()
    method = info.get("authMethod")
    plan = info.get("planTier") or info.get("subscriptionType")
    if info["loggedIn"] is not True or method not in ("claude.ai","oauth_token",None) or (
            not method and (info.get("apiKeySource") or not (plan or info.get("email")))):
        return account("Claude",warning="No subscription")
    return account("Claude",info.get("email"),info.get("orgId"),plan)

def claude(a, cmd):
    version = run(cmd+["--version"],2,check=True,cwd=home).stdout.strip()
    match = re.fullmatch(r"2\.1\.(\d+) \(Claude Code\)",version)
    if not match or int(match[1])<328 or os.environ.get("CLAUDE_CODE_SIMPLE") in ("1","true"):
        a["warning"] = "Unsupported CLI"
        return
    flags = ["-p","/usage","--output-format","json","--verbose","--safe-mode","--tools","","--strict-mcp-config",
             "--setting-sources","","--settings",'{"disableAllHooks":true,"disableDeepLinkRegistration":"disable"}',
             "--no-session-persistence"]
    env = dict(os.environ,DISABLE_TELEMETRY="1",DISABLE_ERROR_REPORTING="1",DISABLE_AUTOUPDATER="1")
    messages = json.loads(run(cmd+flags,check=True,cwd=home,env=env).stdout)
    for msg in messages if isinstance(messages,list) else [messages]:
        if not isinstance(msg,dict) or not msg.get("usage_report"):
            continue
        limits = msg["usage_report"]["rate_limits"]["limits"]
        if limits==[]:
            a["warning"] = "No meters"
        for w in limits:
            if not isinstance(w,dict):
                continue
            # is_active selects one indicator. Other windows still carry real readings.
            kind = w.get("kind")
            group = ""
            if kind=="weekly_scoped":
                scope = w.get("scope")
                if not isinstance(scope,dict):
                    continue
                model = scope.get("model") or scope.get("surface") or {}
                group = label(model.get("display_name")) if isinstance(model,dict) else ""
                if not group:
                    continue
            elif kind not in ("session","weekly_all"):
                continue
            add(a,group,"5h" if kind=="session" else "Week",w.get("percent"),w.get("resets_at"))
        return

def claude_file(path):
    a = account("Claude")
    a["note"] = "Status line · Account unknown"
    if not path.is_file():
        return dict(a,warning="File not found")
    modified = path.stat().st_mtime
    data = json.loads(path.read_text())
    for kind,w in data.get("rate_limits",data).items():
        if not isinstance(w,dict):
            continue
        group = ""
        if kind.startswith(("weekly_scoped:","seven_day_")):
            group = kind.split(":",1)[1] if ":" in kind else kind[10:]
            kind = "seven_day"
        window = {"five_hour":"5h","seven_day":"Week"}.get(kind,kind)
        add(a,group,window,w.get("used_percentage"),w.get("resets_at"),w.get("observed_at",modified) or 0)
    a["observed"] = max((m["observed"] for m in a["meters"]),default=0)
    if not readings(a):
        a["warning"] = "No readings"
    return a

def agy_login(binary):
    result = run([binary,"login","--status"],2,env=dict(os.environ,AGY_CLI_DISABLE_AUTO_UPDATE="true"))
    if re.search(r"(?i)\b(not (signed|logged) in|signed out|logged out)\b",result.stdout):
        return account("agy",warning="Signed out")
    match = re.search(r"[\w.+%-]+@[\w.-]+\w",result.stdout)
    return account("agy",match[0] if match and not result.returncode else "")

def agy(a,binary):
    result = json.loads(run([binary,"usage","--json"],check=True,
                            env=dict(os.environ,AGY_CLI_DISABLE_AUTO_UPDATE="true")).stdout)
    command = result.get("command",{})
    if result.get("status","SUCCESS")!="SUCCESS" or command.get("name","usage")!="usage":
        raise ValueError()
    data = command.get("data",result)
    a["plan"] = label(data.get("plan_tier") or data.get("planTier") or result.get("plan_tier"))
    for group in data["groups"]:
        if not isinstance(group,dict):
            continue
        for w in group.get("buckets") or []:
            if not isinstance(w,dict) or w.get("disabled"):
                continue
            value = w.get("remaining_fraction",w.get("remainingFraction"))
            if number(value) and 0<=value<=1:
                window = w.get("window")
                add(a,group.get("name") or group.get("display_name") or group.get("displayName"),
                    {"weekly":"Week","five_hour":"5h"}.get(window,window),
                    100-value*100,w.get("reset_time",w.get("resetTime")))

def copilot_login(call):
    call(0,"connect",{})
    try:
        auth = call(1,"account.getCurrentAuth",{}).get("authInfo") or {}
        kind = auth.get("type")
    except RpcError as exc:
        if exc.args!=(-32601,):
            raise
        auth = call(2,"auth.getStatus",{})
        if auth.get("isAuthenticated") is not True:
            return account("Copilot",warning="Signed out")
        kind = auth.get("authType")
    if not auth:
        return account("Copilot",warning="Signed out")
    # Never use a fallback gh CLI login or environment token as a Copilot account.
    if kind not in ("user","account"):
        return account("Copilot",warning="No Copilot login")
    user = auth.get("copilotUser") or {}
    login = auth.get("login") or user.get("login")
    host = auth.get("host")
    if not login or not host or user.get("login",login).lower()!=login.lower():
        return account("Copilot",warning="Unverified login")
    a = account("Copilot",plan=user.get("copilot_plan"))
    # An authority and login do not establish which organization paid for a seat.
    a["localId"] = digest("Copilot",host.lower(),login.lower(),user.get("access_type_sku"))
    a["user"] = "GH "+a["localId"][:5]
    return a

def copilot(a,call):
    limits = call(3,"account.getQuota",{"cachePolicy":"refresh"} if config.get("refresh") else {})
    details = limits.get("details") or {}
    if details.get("provider","copilot")!="copilot":
        a["warning"] = "Unsupported plan"
        return
    windows = {"PT5H":"5h","P1D":"Day","P1W":"Week","P7D":"Week","P1M":"Month","P30D":"30d"}
    if "meters" in limits:
        entries = limits["meters"]
    else:
        # Only the legacy quotaSnapshots contract guarantees calendar months.
        entries = [dict(id=key,windowDuration="P1M",resetsAt=q.get("resetDate"),
                        percentRemaining=q.get("remainingPercentage"),unlimited=q.get("isUnlimitedEntitlement"))
                   for key,q in (limits.get("quotaSnapshots") or {}).items() if isinstance(q,dict)
                   and (q.get("isUnlimitedEntitlement") or number(q.get("entitlementRequests"))
                        and q["entitlementRequests"]>0)]
    for w in entries or []:
        if not isinstance(w,dict):
            continue
        group = label(w.get("id")).replace("_"," ")
        if not group:
            continue
        duration = w.get("windowDuration")
        window = windows.get(duration,label(duration) or label(w.get("windowDisplayName"),"Limit"))
        left = w.get("percentRemaining")
        if w.get("unlimited") is True:
            try:
                extra(a,group+" "+window,"Unlimited",w.get("resetsAt"))
            except errors:
                continue
        elif number(left):
            add(a,group,window,100-left,w.get("resetsAt"))
    if not readings(a):
        a["warning"] = "No meters"

def commands(binary,env):
    # Some agents interpret an unrecognized subcommand as a prompt.
    help = run([binary,"--help"],3,cwd=home,env=env,check=True).stdout
    section = re.search(r"(?m)^Commands:[ \t]*\n((?:[ \t]+.*\n?|\n)+)",help)
    return dict(re.findall(r"(?m)^[ \t]+([\w-]+)[ \t]+(.*)$",section[1])) if section else {}

def muse(binary):
    a = account("Muse")
    env = dict(os.environ,MUSE_LOGIN="0",MUSE_NO_AUTO_UPDATE="1",NO_COLOR="1")
    if "allowance" not in commands(binary,env).get("usage","").lower():
        return dict(a,warning="Unsupported CLI")
    data = json.loads(run([binary,"usage","--json"],check=True,cwd=home,env=env).stdout)
    if type(data.get("schemaVersion"))!=int or data["schemaVersion"]!=1:
        return dict(a,warning="Unsupported CLI")
    usage = data.get("allowance")
    if not usage or data.get("reason"):
        return dict(a,warning="Signed out" if data.get("reason")=="not_logged_in" else "No allowance")
    a["plan"] = label(usage.get("tier"))
    at = usage.get("asOfMs")
    if number(at) and 0<at<=(time.time()+1)*1000:
        a["observed"] = stamp(at/1000)
    else:
        a["warning"] = "Time unknown"
    for key,title in (("window","Session"),("weekly","Week")):
        w = usage.get(key)
        if not isinstance(w,dict):
            continue
        reset = w.get("resetsAtMs")
        if reset is None or number(reset) and reset>=0:
            add(a,"",period(w.get("windowDurationMins"),title),w.get("usedPercent"),reset and reset/1000)
    return a

def grok(binary):
    a = account("Grok")
    env = dict(os.environ,GROK_DISABLE_AUTOUPDATER="1",NO_COLOR="1")
    options = commands(binary,env)
    if "usage" in options and "plan" in options["usage"].lower():
        # Prevent launching the daemon or browser if the socket disappears.
        sock = pathlib.Path(env.get("GROK_HOME",home/".grok"))/"agent-host-daemon/daemon.sock"
        if not sock.is_socket():
            return dict(a,warning="Service unavailable")
        result = run(["/usr/bin/sandbox-exec","-p","(version 1)(allow default)(deny process-fork)",
                      binary,"usage","--json"],cwd=home,env=env,check=True)
        data = json.loads(result.stdout)
        if data.get("status")!="ok" or data.get("partialFailure") is not None:
            return dict(a,warning="No plan reading")
        a["plan"] = label(data.get("plan"))
        a["observed"] = now
        window = {"weekly":"Week","monthly":"Month"}.get(data.get("period"))
        if window:
            add(a,"",window,data.get("usedPercent"),data.get("resetsAt"))
    elif "grok" in options.get("agent","").lower() and "grok" in pathlib.Path(binary).name:
        # Legacy usage reports sessions. ACP exposes billing without creating one.
        help = run([binary,"agent","--help"],2,cwd=home,env=env,check=True).stdout
        if "--no-leader" not in help or not re.search(r"(?m)^\s+stdio\b",help):
            return dict(a,warning="Unsupported CLI")
        with rpc([binary,"agent","--no-leader","stdio"],version=True,env=env) as call:
            call(0,"initialize",{"protocolVersion":1,"clientCapabilities":{}})
            data = call(1,"_x.ai/billing",{})
        q = data.get("config") or {}
        a["plan"] = label(data.get("subscription_tier"))
        a["observed"] = now
        p = q.get("currentPeriod") or {}
        window = {"USAGE_PERIOD_TYPE_WEEKLY":"Week","USAGE_PERIOD_TYPE_MONTHLY":"Month"}.get(p.get("type"))
        if window:
            add(a,"",window,q.get("creditUsagePercent"),p.get("end"))
        elif not p and not q.get("isUnifiedBillingUser"):
            limit = (q.get("monthlyLimit") or {}).get("val")
            used = (q.get("used") or {}).get("val")
            if number(limit) and limit>0 and number(used):
                add(a,"","Month",100*used/limit,q.get("billingPeriodEnd"))
        cents = (q.get("prepaidBalance") or {}).get("val")
        if type(cents)==int and cents>=0:
            extra(a,"Prepaid",f"${cents/100:.2f}")
    else:
        return dict(a,warning="Unsupported CLI")
    return a

def status(name,binary):
    if name=="devin":
        result = run([binary,"auth","status"],cwd=home)
        if "Not logged in" in result.stdout:
            return account("Devin",warning="Signed out")
        result.check_returncode()
        if "Logged in" not in result.stdout:
            raise ValueError()
        fields = dict(re.findall(r"(?m)^[ \t]*(Email|Tier|Plan|Team ID):[ \t]*(.*)$",result.stdout))
        a = account("Devin",fields.get("Email"),plan=fields.get("Tier") or fields.get("Plan"))
        a["localId"] = digest(name,a["localId"],fields.get("Team ID"))
    else:
        if os.environ.get("CURSOR_API_KEY") or os.environ.get("CURSOR_AUTH_TOKEN"):
            return account("Cursor",warning="Unverified login")
        report = json.loads(run([binary,"status","--format","json"],cwd=home).stdout)
        if report.get("status")=="unauthenticated":
            return account("Cursor",warning="Signed out")
        if report.get("status")!="authenticated" or not all(report.get(k) is True for k in
                ("isAuthenticated","hasAccessToken","hasRefreshToken")):
            return account("Cursor",warning="Unverified login")
        info = report["userInfo"]
        a = account("Cursor",info.get("email"))
        a["localId"] = digest(name,a["localId"],info.get("userId"))
    return dict(a,warning="No CLI quota")

def numeric(value):
    if isinstance(value,str) and re.fullmatch(r"\d+(?:\.\d+)?",value):
        value = float(value)
    return value if number(value) else None

def reset_time(value):
    epoch = numeric(value)
    return epoch/1000 if epoch and epoch>=10**12 else value

def go(a, data):
    for name,w in data["usage"].items():
        window = {"rolling":"5h","weekly":"Week","monthly":"Month"}.get(name,name)
        add(a,"",window,w.get("percent"),w.get("resetsAt"))

def zai(a, data):
    if data.get("success") is False:
        return
    plan = data["data"]
    a["plan"] = label(plan.get("planName") or plan.get("level"))
    for w in plan["limits"]:
        kind = w.get("type")
        if kind not in ("TOKENS_LIMIT","CREDIT_LIMIT","TIME_LIMIT"):
            continue
        unit,n = w.get("unit"),w.get("number")
        if unit==3 and number(n) and n>0:
            window = f"{n:g}h"
        else:
            window = {5:"Month",6:"Week"}.get(unit,"Limit")
        used,total = w.get("percentage"),w.get("usage")
        if number(total) and total>0:
            if number(w.get("currentValue")):
                used = w["currentValue"]*100/total
            elif number(w.get("remaining")):
                used = 100-w["remaining"]*100/total
        add(a,"MCP" if kind=="TIME_LIMIT" else "",window,used,reset_time(w.get("nextResetTime")))

def kimi(a, data):
    def reset(w):
        return reset_time(w.get("reset_time") or w.get("resetTime") or w.get("reset_at") or w.get("resetAt"))

    pools = data.get("usages") or {}
    for field,camel,window in (("limit_5h","limit5h","5h"),("limit_7d","limit7d","Week"),
                              ("limit_month_total","limitMonthTotal","Month"),
                              ("limit_month_code","limitMonthCode","Monthly code")):
        w = pools.get(field) or pools.get(camel) or {}
        ratio = numeric(w.get("used_ratio",w.get("usedRatio")))
        if ratio is not None:
            add(a,"",window,ratio*100,reset(w))

    def counts(window, w):
        total,used = numeric(w.get("limit")),numeric(w.get("used"))
        left = numeric(w.get("remaining"))
        if total and total>0 and (used is not None or left is not None):
            pct = (used if used is not None else total-left)*100/total
            end = reset(w)
            for m in a["meters"]:
                if m["window"]==window:
                    if 0<=pct<=100 and m["reset"] and abs(m["reset"]-stamp(end))<=2:
                        m["left"] = min(m["left"],round(100-pct,5))
                    return
            add(a,"",window,pct,end)

    if not pools or any(m["window"]=="Week" for m in a["meters"]):
        counts("Week",data.get("usage") or {})
    for entry in data.get("limits") or []:
        w = entry.get("window") or {}
        unit = str(w.get("timeUnit","")).split("_")[-1]
        minutes = {"MINUTE":1,"HOUR":60,"DAY":1440,"WEEK":10080}.get(unit)
        duration = numeric(w.get("duration"))
        if minutes and duration:
            counts(period(minutes*duration,"Limit"),entry.get("detail") or w)

def minimax(a, data):
    if data.get("base_resp",{}).get("status_code",0)!=0:
        return
    for model in data["model_remains"]:
        group = model.get("model_name")
        for kind,window,end in (("interval","5h","end_time"),("weekly","Week","weekly_end_time")):
            prefix = "current_"+kind
            status = model.get(prefix+"_status")
            left = model.get(prefix+"_remaining_percent")
            if status!=3 and number(left):
                add(a,"" if group=="general" else group,window,100-left,reset_time(model.get(end)))

def mistral(a, data):
    w = data["vibe_budget"]
    if number(w.get("initial_budget")) and w["initial_budget"]>0 and number(w.get("usage_percentage")):
        add(a,"","Month",min(100,w["usage_percentage"]),w.get("reset_at"))

def ollama(a, data):
    included = data.get("included") or {}
    total,left = numeric(included.get("allowance_usd")),numeric(included.get("balance_usd"))
    if total and total>0 and left is not None:
        end = (included.get("period") or {}).get("until")
        add(a,"","Month",100-left*100/total,end)
        extra(a,"Included",f"${left:.2f}",end)
    for field,window in (("session","Session"),("weekly","Week")):
        w = included.get(field) or {}
        if number(w.get("remaining_percent")):
            add(a,"",window,100-w["remaining_percent"],w.get("resets_at"))
    purchased = numeric((data.get("purchased") or {}).get("balance_usd"))
    if purchased is not None:
        extra(a,"Purchased",f"${purchased:.2f}")

def cursor_plan(a, data):
    plan = data["planUsage"]
    used = numeric(plan.get("totalPercentUsed",plan.get("percentUsed")))
    if used is None:
        limit = numeric(plan.get("limit",plan.get("limitCents")))
        spend = numeric(plan.get("includedSpend",plan.get("usedCents")))
        if limit and spend is not None:
            used = spend*100/limit
    if used is not None:
        add(a,"","Cycle",min(100,used),reset_time(data.get("billingCycleEnd") or plan.get("billingCycleEnd")))

def devin_plan(a, data):
    if data.get("is_quota_plan") is False or data.get("has_quota_allocation") is False:
        a["warning"] = "No quota"
        return
    for kind,window in (("daily","Day"),("weekly","Week")):
        if kind=="daily" and data.get("hide_daily_quota"):
            continue
        used = numeric(data.get(kind+"_percentage"))
        if used is not None:
            # Devin's top-level fields mix fractions with percentages. Exactly 1 means 1%.
            add(a,"",window,used*100 if used<1 else used,reset_time(data.get(kind+"_reset_at")))

plans = {
    "cursor-api": ("Cursor","CURSOR_ACCESS_TOKEN","https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage",cursor_plan),
    "devin-api": ("Devin","DEVIN_BEARER_TOKEN","https://app.devin.ai/api/{org}/billing/quota/usage",devin_plan),
    "go": ("Go","OPENCODE_GO_API_KEY","https://opencode.ai/inference/go/v1/usage",go),
    "zai": ("Z.ai","Z_AI_API_KEY","https://api.z.ai/api/monitor/usage/quota/limit",zai),
    "glm": ("GLM","ZHIPU_API_KEY","https://open.bigmodel.cn/api/monitor/usage/quota/limit",zai),
    "kimi": ("Kimi","KIMI_CODE_API_KEY","https://api.kimi.com/coding/v1/usages",kimi),
    "minimax": ("MiniMax","MINIMAX_API_KEY","https://api.minimax.io/v1/token_plan/remains",minimax),
    "minimax-cn": ("MiniMax","MINIMAX_CN_API_KEY","https://api.minimax.cn/v1/token_plan/remains",minimax),
    "mistral": ("Vibe","MISTRAL_API_KEY","https://api.mistral.ai/v1/billing/budget",mistral),
    "ollama": ("Ollama","OLLAMA_API_KEY","https://ollama.com/api/balance",ollama),
}

def plan_api(a, name, binary):
    _,variable,url,parse = plans[name]
    options = []
    if name=="cursor-api":
        options = ["--json","{}","-H","Connect-Protocol-Version: 1"]
    elif name=="devin-api":
        org = os.environ["DEVIN_ORGANIZATION"]
        url = url.format(org=org)
        options = ["-H","x-cog-org-id: "+org]
    result = run([binary,"-q","-sS","--max-time","5","--max-filesize","1048576",
                  *options,"--variable","%"+variable,"--expand-header","Authorization: Bearer {{"+variable+"}}",
                  "--write-out","\\n%{response_code}",url])
    if result.returncode in (5,6,7):
        raise ConnectionError()
    if result.returncode==28:
        raise TimeoutError()
    result.check_returncode()
    body,status = result.stdout.rstrip().rsplit("\n",1)
    if status in ("401","403"):
        a["warning"] = "Access denied"
    elif status=="200":
        parse(a,json.loads(body))
    else:
        raise ValueError()

clients = {
    "codex": ("Codex",300), "claude": ("Claude",300), "agy": ("agy",900),
    "copilot": ("Copilot",300), "grok": ("Grok",0), "cursor": ("Cursor",0),
    "devin": ("Devin",0), "muse": ("Muse",0), "mmx": ("MiniMax",0),
}
providers = {**clients, **{name:(entry[0],900) for name,entry in plans.items()}}

apps = {"codex":("ChatGPT","Codex"),"claude":("Claude",),"agy":("Antigravity",),
        "copilot":("GitHub Copilot",),"cursor":("Cursor",),"grok":("Grok Build",),"devin":("Devin",)}

def bundles(name):
    for root in (home/"Applications",pathlib.Path("/Applications")):
        for app in apps.get(name,()):
            bundle = root/(app+".app")
            if bundle.is_dir():
                yield bundle

def bundled(name):
    if name=="codex":
        for bundle in bundles(name):
            for path in ("codex","codex-cli/bin/codex","codex-cli/CodexCLI.app/Contents/MacOS/codex"):
                binary = shutil.which(str(bundle/"Contents/Resources"/path))
                if binary:
                    return binary
    if name=="claude":
        root = home/"Library/Application Support/Claude/claude-code"
        versions = [p for p in root.glob("*") if re.fullmatch(r"\d+\.\d+\.\d+",p.name)]
        for version in sorted(versions,key=lambda p:tuple(map(int,p.name.split("."))),reverse=True):
            binary = shutil.which(str(version/"claude.app/Contents/MacOS/claude"))
            if binary:
                return binary

def executable(name):
    for folder in (*os.get_exec_path(),str(home/".local/bin")):
        binary = shutil.which(name,path=folder)
        if not binary:
            continue
        if name=="agy" and ".app/Contents/Resources/app/bin/" in os.path.realpath(binary):
            continue  # The editor launcher can precede the CLI on PATH.
        return binary

def command(name):
    if name in plans:
        return shutil.which("curl")
    if name=="cursor":
        return cursor_cli
    if name=="grok":
        return grok_cli
    return executable(name)

@contextmanager
def login(name,binary):
    if name=="codex":
        with rpc([binary,"app-server"]) as call:
            call(0,"initialize",{"clientInfo":{"name":"rex-usage","version":"1"}})
            call(None,"initialized",None)
            yield codex_login(call),lambda a: codex(a,call)
    elif name=="copilot":
        with rpc([binary,"--headless","--stdio","--no-auto-update"],framed=True) as call:
            yield copilot_login(call),lambda a: copilot(a,call)
    elif name=="claude":
        cmd = [binary]
        if "claude-launcher" in pathlib.Path(binary).resolve().parts:
            cmd.append("--subscription")
        yield claude_login(cmd),lambda a: claude(a,cmd)
    elif name=="agy":
        try:
            a = agy_login(binary)
        except errors:
            a = account("agy")
        yield a,lambda a: agy(a,binary)
    else:
        provider,variable,_,_ = plans[name]
        org = os.environ.get("DEVIN_ORGANIZATION") if name=="devin-api" else None
        identity = digest(os.environ[variable],org) if org else digest(os.environ[variable])
        yield dict(account(provider),localId=identity),lambda a:plan_api(a,name,binary)

def failure(exc):
    if isinstance(exc,ConnectionError):
        return "Connection failed"
    return "Timed out" if isinstance(exc,(TimeoutError,subprocess.TimeoutExpired)) else "Unavailable"

def cached(name, folder, binary):
    provider,ttl = providers[name]
    def lookup(identity):
        path = folder/(name+"-"+(identity or "unknown")+".json")
        try:
            saved = json.loads(path.read_text())
            previous = saved["data"]
            if previous["provider"]==provider and "meters" in previous and "extras" in previous:
                return path,previous,time.time() < saved["until"] <= time.time()+ttl
        except errors:
            pass
        return path,None,False

    path = problem = None
    try:
        with login(name,binary) as (before,read):
            if before.get("warning"):
                return before
            identity = before["localId"]
            path,previous,reuse = lookup(identity)
            if reuse:
                return dict(previous,note="Cached" if identity else "Cached · Account unknown")
            result = dict(before,observed=int(time.time()),meters=[],extras=[])
            read(result)
            if not readings(result) and not result.get("warning"):
                raise ValueError()
    except errors as exc:
        if path is None:
            raise
        problem = failure(exc)

    # A failed quota request can also mean the user switched accounts.
    if name not in plans:
        try:
            with login(name,binary) as (after,_):
                if after.get("warning"):
                    return after
                if identity!=after["localId"]:
                    _,current,reuse = lookup(after["localId"])
                    if after["localId"] and current and readings(current):
                        return dict(current,note="Cached",stale=not reuse or current.get("stale",False))
                    return account(provider,warning="Account changed")
        except errors as exc:
            problem = problem or failure(exc)
    if problem:
        if problem in ("Timed out","Connection failed"):
            ttl = 60
        if previous and readings(previous):
            result = dict(previous,stale=True)
        else:
            result = dict(before,warning=problem)
    result.pop("principal",None)
    if not readings(result):
        result["observed"] = 0
    if result.get("warning")=="Unsupported CLI":
        return result  # A bundled client for this account may support the command.
    if name in plans:
        result["localId"] = ""
    if not identity:
        result.update(note="Account unknown",key="")
    with tempfile.NamedTemporaryFile(dir=folder,mode="w",delete=False) as tmp:
        json.dump(dict(until=int(time.time())+ttl,data=result),tmp)
    os.replace(tmp.name,path)
    return result

def native(name,binary):
    provider,ttl = providers[name]
    if name=="devin-api" and not re.fullmatch(r"org_[a-zA-Z0-9_-]+",os.environ.get("DEVIN_ORGANIZATION","")):
        return account(provider,warning="Set organization")
    if name in plans and not re.fullmatch(r"[!-~]+",os.environ.get(plans[name][1],"")):
        return account(provider,warning="Not configured")
    if not binary:
        if next(bundles(name),None):
            return account(provider,warning="Desktop · No CLI")
        if settings.get(name):
            return account(provider,warning="Command not found")
        return None
    folder = home/".cache/rex-usage"
    folder.mkdir(parents=True,exist_ok=True,mode=0o700)
    with (folder/(name+".lock")).open("a") as lock:
        while True:
            try:
                fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                time.sleep(timeout(.05))
        if ttl:
            return cached(name,folder,binary)
        if name=="mmx":
            a = dict(account("MiniMax"),observed=now)
            minimax(a,json.loads(run([binary,"quota","show","--output","json"],check=True,cwd=home).stdout))
            if not readings(a):
                a.update(observed=0,warning="No plan reading")
            return a
        if name in ("muse","grok"):
            # These readings lack a stable account ID and cannot be reused.
            a = muse(binary) if name=="muse" else grok(binary)
            if not readings(a):
                a.setdefault("warning","No meters")
            return a
        return status(name,binary)

names = {"opencodego":"Go","opencode-go":"Go","copilot":"Copilot","cursor":"Cursor","gemini":"Gemini",
         "codex":"Codex","chatgpt":"Codex","claude":"Claude","claude-code":"Claude","antigravity":"agy",
         "amp":"Amp","devin":"Devin","grok":"Grok","muse":"Muse","ollama":"Ollama","opencode":"OpenCode",
         "openrouter":"OpenRouter","zai":"Z.ai","kimi":"Kimi","minimax":"MiniMax","qwen":"Qwen","glm":"GLM"}

def imported(a, source, identity):
    a.update(note=source,localId=digest(source,a["provider"],a["localId"],identity),key="")
    if not a["observed"]:
        a.setdefault("warning","Time unknown")
    elif not readings(a):
        a.setdefault("warning","No readings")
    return a

def openusage():
    bundle = "Applications/OpenUsage.app/Contents/Helpers/openusage"
    candidates = ("openusage",str(home/bundle),"/"+bundle)
    helpers = dict.fromkeys(path for path in map(shutil.which,candidates) if path)
    # Older helpers may refresh every account even without --force.
    for helper in helpers:
        usage = run([helper,"--help"],2)
        if not usage.returncode and "openusage.limits.v2" in usage.stdout:
            break
    else:
        return [account("OpenUsage",warning="Unsupported CLI" if helpers else "Command not found")]
    result = run([helper])
    if result.returncode==4:
        return [account("OpenUsage",warning="No saved readings")]
    result.check_returncode()
    data = json.loads(result.stdout)
    if data["schema"]!="openusage.limits.v2":
        raise ValueError()
    rows = []
    for key,info in sorted(data["providers"].items()):
        try:
            kind = key.split("@",1)[0]
            provider = "Grok Build" if kind=="cursor" else names.get(kind,label(kind,"Provider"))
            a = account(provider,plan=info.get("plan"))
            a["user"] = "OU "+digest(key)[:5]
            a["observed"] = stamp(info["fetchedAt"])
            expires = stamp(info.get("expiresAt"))
            a["expires"] = expires
            a["stale"] = bool(info.get("stale") or expires and expires<=now)
            for name,r in info["resources"].items():
                if not isinstance(r,dict):
                    continue
                if name=="rateLimitResets" and r.get("kind")=="balance" and number(r.get("available")):
                    banked(a,r["available"],r.get("expiresAt") or [])
                elif r.get("kind")=="balance":
                    unit = label(r.get("unit"),"Balance")
                    title = unit.upper() if len(unit)==3 else unit.capitalize()
                    extra(a,title,r.get("available"))
                elif r.get("kind")=="consumption" and number(r.get("utilization")):
                    limit = r.get("limit")
                    if "limit" in r and (not number(limit) or limit<=0):
                        continue
                    seconds = r.get("windowSeconds")
                    window = period(seconds/60 if number(seconds) else None,name)
                    add(a,"" if name in ("session","weekly","daily","monthly") or window==name else name,
                        window,r["utilization"]*100,r.get("resetsAt"))
            rows.append(imported(a,"OpenUsage",key))
        except errors:
            rows.append(account("OpenUsage",warning="Invalid reading"))
    return rows or [account("OpenUsage",warning="No saved readings")]

def codexbar(item, provider):
    u = item["usage"]
    ident = u.get("identity") or u
    scope = ident.get("accountID") or ident.get("accountOrganization")
    a = account(provider,ident.get("accountEmail"),scope,ident.get("loginMethod"))
    a["observed"] = stamp(u.get("updatedAt"))
    if u.get("dataConfidence") in ("estimated","unknown") or not a["observed"]:
        a["warning"] = "Unverified reading"
        return a
    for slot in ("primary","secondary","tertiary"):
        w = u.get(slot)
        if isinstance(w,dict):
            title = (item.get("rateWindowLabels") or {}).get(slot) or slot
            add(a,"",period(w.get("windowMinutes"),title),w.get("usedPercent"),w.get("resetsAt"))
    credits = item.get("credits") or {}
    extra(a,"Credits",credits.get("remaining"),credits.get("expiresAt"))
    bank = item.get("resetCredits") or {}
    if number(bank.get("available")) and bank["available"]>0:
        extra(a,"Banked resets",bank["available"],bank.get("nextExpiresAt"),summary=True)
    return a

def magpie(item, provider):
    a = account(provider,item.get("user"),plan=item.get("plan"))
    a["observed"] = stamp(item.get("readAt") or item.get("asOf"))
    if item.get("error") and not item.get("asOf"):
        a["warning"] = "Unavailable"
        return a
    if item.get("readDeferred"):
        a["warning"] = "Read deferred"
    if item.get("error") or item.get("readError"):
        a["stale"] = True
    if item.get("until") and stamp(item["until"])<=now and item.get("renew")=="off":
        a["warning"] = "Plan ended"
        return a
    extra(a,"Balance",item.get("balance"))
    for w in item.get("windows") or []:
        if not isinstance(w,dict) or w.get("text") or w.get("notReadSince") or w.get("group"):
            continue
        title = label(w.get("name"))
        if not title:
            continue
        window = {"5 hours":"5h","weekly":"Week","7d":"Week","7 days":"Week","monthly":"Month"}.get(title.lower(),title)
        group = w.get("pool") or w.get("lane") or ""
        if w.get("balance") is not None:
            extra(a,label(w.get("unit"),title),w["balance"])
        elif w.get("unlimited"):
            extra(a,title,"Unlimited",w.get("resetsAt"))
        elif number(w.get("remaining")):
            add(a,group,window,100-w["remaining"],w.get("resetsAt"))
    return a

def match_id(a):
    # Only agy identifies its subscription by email alone. Other logins need a scope.
    return a["localId"] if a["provider"]=="agy" else a["key"]

def snapshot(item, filename):
    kind = item["provider"].lower()
    provider = names.get(kind,label(kind,"Provider"))
    if "usage" in item:
        a = codexbar(item,provider)
        source,identity = "CodexBar",item.get("account")
    elif item.get("kind") in ("subscription","plan","balance") or "windows" in item:
        if item.get("from"):
            return None
        a = magpie(item,provider)
        source,identity = "Magpie",item.get("pin")
    else:
        raise ValueError()
    native = preferred.get(match_id(a))
    if native:
        windows = {(m["group"],m["window"]) for m in native["meters"] if not m["reset"] or m["reset"]>now}
        extras = {e["label"] for e in native["extras"] if not e["expires"] or e["expires"]>now}
        a["meters"] = [m for m in a["meters"] if (m["group"],m["window"]) not in windows]
        a["extras"] = [e for e in a["extras"] if e["label"] not in extras]
        if not readings(a):
            return None
    imported(a,source,[filename,identity])
    if source=="Magpie" and item.get("asOf"):
        a["note"] += " · Cached"
    return a

def probe(name,binary,bundled_cli):
    try:
        a = native(name,binary)
    except errors as exc:
        a = account(providers[name][0],warning=failure(exc))
    if not a:
        return None
    a["native"] = True
    if readings(a):
        details = [a.get("note") or ("Plan API" if name in plans else "CLI")]
        if bundled_cli:
            details[0] = "Bundled CLI" if details[0]=="CLI" else "Bundled CLI · "+details[0]
        if not a["user"] and "Account unknown" not in details[0]:
            details.append("Account unknown")
        if not a["plan"] and name=="agy" and config.get("agy"):
            a["plan"] = config["agy"]
            details.append("Plan set manually")
        elif not a["plan"]:
            details.append("Plan unknown")
        a["note"] = " · ".join(details)
    return a

def discover(name):
    if name=="openusage":
        try:
            return openusage()
        except errors as exc:
            return [account("OpenUsage",warning=failure(exc))]
    if name=="claude" and config.get("claudeFile"):
        try:
            return [claude_file(pathlib.Path(config["claudeFile"]).expanduser())]
        except errors as exc:
            return [dict(account("Claude",warning=failure(exc)),native=True)]

    cli,helper = command(name),bundled(name)
    if cli and helper and os.path.realpath(cli)==os.path.realpath(helper):
        helper = None
    rows = []
    allow_file = name=="claude"
    for binary in ([cli,helper] if cli and helper else [cli or helper]):
        a = probe(name,binary,helper is not None and binary==helper)
        if not a:
            continue
        if readings(a) or a.get("warning") in ("Signed out","No subscription","Account changed"):
            allow_file = False
        if not rows or a["localId"] and a["localId"]!=rows[0]["localId"]:
            rows.append(a)
        elif readings(a) and not readings(rows[0]):
            rows[0] = a
    if allow_file:
        path = home/".cache/claude-statusline/rate-limits.json"
        try:
            if path.is_file():
                saved = claude_file(path)
                if not rows or readings(saved):
                    return [saved]
        except errors:
            if not rows:
                return [account("Claude",warning="Invalid file")]
    return rows

settings = config.get("sources",{})
sources = (*providers,"openusage")
if not isinstance(settings,dict) or any(not isinstance(v,bool) or k!="auto" and k not in sources
                                        for k,v in settings.items()):
    print(json.dumps(dict(rows=[account("Source",warning="Invalid sources")])))
    sys.exit()
overrides = {"minimax":"mmx","minimax-cn":"mmx","cursor-api":"cursor","devin-api":"devin"}
replaced = {cli for api,cli in overrides.items() if settings.get(api)}
automatic = clients.keys()-replaced if settings.get("auto",True) else set()
selected = [name for name in sources if settings.get(name,name in automatic)]
grok_cli = cursor_cli = None
if "grok" in selected or "cursor" in selected:
    grok_cli = executable("grok")
    for alias in ("cursor-agent","agent","agent-host"):
        path = executable(alias)
        if not path:
            continue
        real = pathlib.Path(path).resolve()
        if (real.name in ("grok","agent-host") or real.name.startswith("agent-host-")
                or grok_cli and str(real)==os.path.realpath(grok_cli)):
            grok_cli = grok_cli or path
        elif alias=="cursor-agent" or "cursor-agent" in real.parts:
            cursor_cli = cursor_cli or path
with ThreadPoolExecutor(max_workers=8) as pool:
    rows = [row for batch in pool.map(discover,selected) for row in batch]
preferred = {match_id(a):a for a in rows if a.get("native") and match_id(a) and not a.get("stale") and readings(a)}
for filename in dict.fromkeys(config.get("snapshots",[])):
    try:
        path = pathlib.Path(filename).expanduser()
        if not path.is_file():
            raise FileNotFoundError()
        data = json.loads(path.read_text())
        for item in data if isinstance(data,list) else [data]:
            try:
                a = snapshot(item,filename)
                if a:
                    rows.append(a)
            except errors:
                rows.append(account("Import",warning="Invalid export"))
    except errors:
        rows.append(account("Import",warning="Unavailable"))
print(json.dumps(dict(rows=rows)))
]=]

if not rex.block_type then return register(..., collect) end

-- Rex also passes arguments to actions without a schema. Check before calling.
local peer = [=[
local id = assert(rex.call("server.status")).host_id
if not id or id=="" or id==rex.args.origin or rex.args.id and id~=rex.args.id then
  return {rows={{provider="Host", warning="Check device identity"}}}
end
local catalog = assert(rex.call("block_creator.list"))
local installed = false
for _,creator in ipairs(catalog.creators or {}) do
  for _,entry in ipairs(creator.flavors or {}) do
    if entry.flavor=="org.entwining.usage" then installed=true end
  end
end
local menu = assert(rex.call("client.keymap"))
for _, action in ipairs(menu.actions or {}) do
  local props = action.args and action.args.properties
  local read = props and props.read_quotas
  if installed and action.name=="usage" and action.kind=="lua" and read and read.type=="object" then
    local reply = rex.call("client.action", {action="usage", args={read_quotas={refresh=rex.args.refresh}}})
    if reply and type(reply.result)=="table" then return reply.result end
    return {rows={{provider="Host", warning="Unavailable"}}}
  end
end
return {rows={{provider="Host", warning="Load Usage on this host"}}}
]=]

-- rex -S <label> resolves names on the default server, even in a session on
-- another socket. Only offer its own entries when it hosts this panel.
local directory = [=[
local server = assert(rex.call("server.status"))
if server.instance_id~=rex.args.instance then
  assert(not rex.args.save)
  return {devices={},otherServer=true}
end
assert(server.host_id==rex.args.id)
local list = assert(rex.call("hosts.list"))
local home = rex.fs.home_dir()
local folder = home.."/Library/Application Support/rex"
if not rex.fs.exists("/System/Library") then
  local state = os.getenv("XDG_STATE_HOME") or ""
  folder = (state:match("^/") and state or home.."/.local/state").."/rex"
end
local path = folder.."/agent-usage-"..server.host_id..".json"
local stored = {}
if rex.fs.exists(path) then
  local data = assert(rex.fs.read(path))
  stored = assert(rex.json.decode(data))
end
local revision = stored.revision or 0
local devices, saved = {}, {}
if rex.args.save then assert(rex.args.hash==list.hash and rex.args.revision==revision) end
for _,entry in ipairs(list.hosts or {}) do
  local name = entry.label
  local usable = entry.id and entry.id~="" and name:find("%S") and not name:find("[%c:/]") and entry.host_id~=server.host_id
  for _,address in ipairs(entry.endpoints or {}) do
    if address:match("^pair://") then usable=false end
  end
  if usable then
    local id = stored[entry.id]
    if rex.args.save then id=rex.args.save[name] end
    if entry.host_id and entry.host_id~=id then id=nil end
    if id then saved[entry.id]=id end
    devices[#devices+1]={name=name, id=id, expected=entry.host_id}
  end
end
if rex.args.save then
  revision=revision+1
  saved.revision=revision
  assert(rex.fs.mkdir(folder))
  assert(rex.fs.write(path,rex.json.encode(saved)))
end
return {devices=devices,hash=list.hash,revision=revision}
]=]

local function inventory(self,save)
  local o=self.options
  if not o.instance or not o.id or o.id=="" then return {devices={}} end
  local args={id=o.id,instance=o.instance,save=save,hash=self.hash,revision=self.revision}
  local cmd={"/usr/bin/env","-u","REX_SERVER","rex","--autostart=false","do","--json","-e",directory,
    "--args",rex.json.encode(args)}
  local opts={timeout=2,stderr=false,env={PATH=rex.exec.login_path()}}
  -- The plugin shares locks across panels. Each rex do process has its own locks.
  local lock=save and rex.lock(flavor..".devices")
  if save and not lock then return end
  local result=rex.exec(cmd,opts)
  if lock then lock:release() end
  return decoded(result)
end

local function deviceName()
  local opts={timeout=1,stderr=false}
  local result=rex.exec({"/usr/sbin/scutil","--get","ComputerName"},opts)
  if not result or not result.ok then result=rex.exec({"uname","-n"},opts) end
  if result and result.ok then
    local name=result.stdout:gsub("%s+$",""):gsub("^.-’s ",""):gsub("^.-'s ","")
    if name~="" then return name end
  end
end

local Usage = rex.block_type{ name = flavor, title = "Usage" }
local bold = rex.tui.style{ bold = true }
local dim = rex.tui.style{ dim = true }
local plans = { promax = "Pro Max", pro = "Pro", plus = "Plus", max_20x = "Ultra", ultra = "Ultra" }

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

local width, clip = rex.text.width, rex.text.truncate

local function overview(rows)
  local lines, models, otherWindows = {}, false, false
  local resetWidth, now = 0, os.time()
  for i,r in ipairs(rows) do
    if i>1 and rows[i-1].provider~=r.provider then table.insert(lines,false) end
    r.models=#r.groups>1 or (#r.groups==1 and r.groups[1].name~="")
    models=models or r.models
    r.start=#lines+1
    local function add(title, short, week, other)
      local oldest
      local meters={short,week,other}
      for j=1,3 do
        local m=meters[j]
        if m then
          table.insert(r.meters,m)
          if m.reset>now then
            local label=#r.groups>1 and title.." · "..m.window or m.window
            resetWidth=math.max(resetWidth,width(label))
          end
          if m.stale then r.stale=true end
          oldest=math.min(oldest or m.observed,m.observed)
        end
      end
      table.insert(lines,{i=i, title=title, short=short, week=week, other=other, observed=oldest or r.observed})
    end
    if #r.groups==0 then add(r.warning) end
    for _,g in ipairs(r.groups) do
      local title = r.models and groupName(g.name) or ""
      local short,week=g.windows["5h"],g.windows.Week
      if short or week then add(title,short,week) end
      for _,label in ipairs(g.other) do
        otherWindows=true
        add(title,nil,nil,g.windows[label])
      end
    end
    r.finish=#lines
  end
  return lines, models, otherWindows, resetWidth
end

local function showAccount(row,first,space)
  return math.min(row.start,math.max(first,row.finish-space+1))
end

local providerOrder = { Codex=1, Claude=2, agy=3, Host=5 }

local function rebuild(self)
  local previous = self.followSelection and self.rows[self.selected]
  local byId, rows = {}, {}
  for i, host in ipairs(self.hosts) do
    if host.rows and (self.filter == 0 or self.filter == i) then
      local seen = {}
      for _, a in ipairs(host.rows) do
        local id = a.key
        if not id or id == "" then
          local localId = a.provider .. "/" .. (a.localId or a.user or "")
          seen[localId] = (seen[localId] or 0) + 1
          id = host.id .. "/" .. localId .. "/" .. seen[localId]
        end
        local r = byId[id]
        if not r then
          r = { id=id, provider=a.provider, user=a.user or "",
                host=host.name, meters={}, groups={}, index={}, position=#rows+1 }
          r.alias = self.aliases[a.provider .. ":" .. r.user]
          r.label = r.alias or r.user:match("^[^@]+") or "—"
          rows[#rows+1], byId[id] = r, r
        elseif r.host~=host.name then
          r.host = "Shared"
        end
        if host.preview then r.preview=true end
        if not r.observed or (a.observed or 0)>r.observed then
          r.source, r.warning, r.stale = host.name, a.warning, a.stale
          r.note, r.expires = a.note, a.expires
          r.plan = plans[a.plan] or a.plan or ""
          r.extras, r.observed = a.extras or {}, a.observed or 0
        end

        for _, m in ipairs(a.meters or {}) do
          local g = r.index[m.group]
          if not g then
            g = { name=m.group, windows={}, other={} }
            r.index[m.group] = g
            table.insert(r.groups,g)
          end
          local old = g.windows[m.window]
          if not old and m.window ~= "5h" and m.window ~= "Week" then table.insert(g.other,m.window) end
          if newer(m,old) then
            g.windows[m.window] = {source=host.name, stale=a.stale, group=m.group,
              window=m.window, observed=m.observed, reset=m.reset, left=m.left}
          end
        end
      end
    end
  end
  table.sort(rows,function(a,b)
    if a.provider == b.provider then return a.position < b.position end
    local left,right = providerOrder[a.provider] or 4, providerOrder[b.provider] or 4
    if left~=right then return left<right end
    return a.provider<b.provider
  end)
  local labels={}
  for _,r in ipairs(rows) do
    local key=table.concat({r.provider,r.host,r.label},"\n")
    local same=labels[key]
    if same then
      if same.count==1 then same.first.label="1 "..same.first.label end
      same.count=same.count+1
      r.label=same.count.." "..r.label
    else
      labels[key]={count=1,first=r}
    end
  end
  self.lines,self.models,self.otherWindows,self.resetWidth=overview(rows)
  self.rows, self.selected = rows, 1
  if previous then
    for i,r in ipairs(rows) do
      if r.id == previous.id then
        self.selected=i
        if self.first>previous.start then
          self.first=math.min(r.finish,r.start+self.first-previous.start)
        elseif r.start~=previous.start or r.finish~=previous.finish then
          self.reveal=true
        end
        return
      end
    end
  end
  self.detail, self.first, self.followSelection = false, 1, false
end

local function setDevices(self,list)
  self.devices=list and list.devices or {}
  self.hash,self.revision=list and list.hash,list and list.revision
  self.otherServer=list and list.otherServer
  self.unavailable=not list
end

local recent = {}
local function populate(self,list)
  local o=self.options
  local active=self.hosts and self.hosts[self.filter]
  local previous={}
  for _,host in ipairs(self.hosts or {}) do previous[host.id]=host end
  local hosts,seen={},{}
  self.hosts,self.filter=hosts,0
  local function include(name,id)
    if seen[id] then return end
    seen[id]=true
    local host=previous[id] or {id=id}
    host.name=name
    hosts[#hosts+1]=host
    if active==host then self.filter=#hosts end
  end
  include(self.name or "Session host",o.id or "session")
  if o.settings.peers then
    for _,name in ipairs(o.settings.peers) do include(name,"label:"..name) end
  else
    setDevices(self,list)
    for _,device in ipairs(self.devices) do
      if device.id then include(device.name,device.id) end
    end
  end
  local labels={Shared=true}
  for i=2,#hosts do labels[hosts[i].name]=true end
  while labels[hosts[1].name] do hosts[1].name="Session · "..hosts[1].name end
  local key=rex.json.encode(o)
  if recent.key~=key then recent={key=key,reports={}} end
  -- A check still running in another tab must not restore a removed device.
  if recent.revision~=self.revision or recent.hash~=self.hash then
    local kept={}
    for id in pairs(seen) do kept[id]=recent.reports[id] end
    recent={key=key,reports=kept,revision=self.revision,hash=self.hash}
  end
  self.reports=recent.reports
  local now=os.time()
  for _,host in ipairs(hosts) do
    local saved=self.reports[host.id]
    if not host.rows and saved and saved.rows and now>=saved.checkedAt and now-saved.checkedAt<300 then
      host.rows=saved.rows
      host.preview=now-saved.checkedAt>=30
    end
  end
  rebuild(self)
end

local beat = 0.5

-- All hosts share one wait budget so a slow first host cannot hide later replies.
local function receive(self,pending,deadline)
  local changed=false
  for i,host in pairs(pending) do
    local result,err
    if host.job then
      -- wait(0) can time out even when the command has already exited.
      local timeout = host.job:running() and math.max(0,deadline-os.clock()) or nil
      result,err=host.job:wait(timeout)
    end
    if not self.loading then return end
    if err~="timeout" then
      host.rows=hostRows(result,i==1)
      host.job,host.preview,pending[i]=nil,nil,nil
      local saved=self.reports[host.id]
      if not saved or saved.started<=self.loading.started then
        local rows=host.rows[1].provider~="Host" and host.rows or nil
        self.reports[host.id]={started=self.loading.started, checkedAt=os.time(), rows=rows}
      end
      changed=true
    end
  end
  return changed
end

-- A plugin timer lets the panel handle input while a command is running.
local function schedule(self,fn)
  if rex.after then rex.after(0,fn) else self:after(0,fn) end
end

local function refresh(self,manual)
  if self.loading then return end
  if manual and (self.nextRead or 0)>os.time() then
    if self.waiting then return end
    local function tick()
      self.waiting=math.max(0,self.nextRead-os.time())
      if self.waiting>0 then self:after(1,tick) else self.waiting=nil end
      if not self.picker then self:redraw() end
    end
    tick()
    return
  end
  if manual then
    self.followSelection=true
    if not self.options.settings.peers then populate(self,inventory(self)) end
  end
  local pending={}
  for i,host in ipairs(self.hosts) do
    if manual or not host.rows or host.preview then pending[i]=host end
  end
  if not next(pending) then return end
  self.notice=nil
  self.loading = {started=os.clock(), dots=0}
  local function fetch()
    if not self.loading then return end
    local opts = { timeout=18, stderr=false, env={ PATH=rex.exec.login_path() } }
    for i,host in pairs(pending) do
      if not self.loading then return end
      local cmd = i==1 and {"python3","-c",collect,query(self.options.settings,manual)}
        or {"rex","--autostart=false","-S",host.name,"--timeout","16s","do","--json","-e",peer,
            "--args",rex.json.encode{refresh=manual,origin=self.options.id,
              id=not self.options.settings.peers and host.id or nil}}
      host.job = rex.exec.start(cmd,opts)
    end
    local before=self.rows[self.selected]
    while true do
      local changed=receive(self,pending,os.clock()+beat)
      if not self.loading then return end
      if changed then rebuild(self) end
      if not next(pending) then break end
      if not self.picker then self:redraw() end
    end
    local after=self.rows[self.selected]
    if manual and before and after and before.id==after.id and #after.meters>0 and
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
    local loading=self.loading
    self.loading, self.nextRead = false, os.time()+10
    if loading.ready then loading.ready() end
    if loading.retry then refresh(self,false) end
    self:redraw()
  end
  schedule(self,fetch)
end

local function cancel(self)
  self.picker=nil
  for _,entry in ipairs(self.devices or {}) do
    if entry.job then entry.job:kill() entry.job=nil end
  end
end

-- A plugin timer can outlive its panel and hold up a newly opened one.
function Usage:close()
  self.loading=false
  cancel(self)
  for _,host in ipairs(self.hosts) do
    if host.job then host.job:kill() end
  end
end

function Usage:create()
  local o=self.options.settings
  self.aliases=o.aliases or {}
  self.name=o.device or deviceName()
  self.rows,self.hosts,self.filter,self.selected,self.offset={},nil,0,1,0
  self.followSelection=false
  populate(self,not o.peers and inventory(self))
  self:every(30,function() if not self.picker then self:redraw() end end)
  refresh(self,false)
end

local function selectDevice(entry,checked)
  entry.checked=checked
  if not checked then entry.id=nil end
  entry.problem=nil
end

local function toggle(self,i)
  local entry=self.devices[i]
  self.picker.index,self.picker.message=i,nil
  selectDevice(entry,not entry.checked)
end

local function apply(self)
  local picker=self.picker
  local save={}
  local opts={timeout=5,stderr=false,env={PATH=rex.exec.login_path()}}
  local function check()
    if self.picker~=picker then return end
    picker.message="Checking devices…"
    self:redraw()
    local current=inventory(self)
    if self.picker~=picker then return end
    if not current or self.hash~=current.hash or self.revision~=current.revision then
      picker.busy,picker.message=false,"Devices changed · Esc then D"
      self:redraw()
      return
    end
    for _,entry in ipairs(self.devices) do
      if self.picker~=picker then return end
      if entry.checked and not entry.id then
        entry.job=rex.exec.start({"rex","--autostart=false","-S",entry.name,"--timeout","4s",
          "do","--json","-e",'return {id=assert(rex.call("server.status")).host_id}'},opts)
      end
    end
    local failed
    for i,entry in ipairs(self.devices) do
      if entry.checked then
        local data=entry.job and decoded(entry.job:wait())
        if self.picker~=picker then return end
        entry.job=nil
        local id=entry.id or data and data.id
        if not id or id=="" then entry.problem="unknown"
        elseif id==self.options.id then entry.problem="self"
        elseif entry.expected and entry.expected~=id then entry.problem="changed"
        else entry.problem=nil end
        if entry.problem then
          failed=failed or i
        else
          save[entry.name]=id
        end
      end
    end
    if failed then
      picker.index,picker.message=failed,nil
    else
      local list=inventory(self,save)
      if self.picker~=picker then return end
      if list then
        self.picker=nil
        populate(self,list)
        refresh(self,false)
      else
        picker.message="Not saved · Reopen devices"
      end
    end
    picker.busy=false
    self:redraw()
  end
  picker.busy=true
  if self.loading then
    picker.message="Waiting for quotas…"
    self.loading.ready=check
  else
    schedule(self,check)
  end
end

local function allChecked(devices)
  for _,entry in ipairs(devices) do if not entry.checked then return false end end
  return true
end

local function edit(self,key,scroll)
  local picker=self.picker
  if key=="esc" or key=="d" or key=="left" then cancel(self)
  elseif picker.busy then return
  elseif scroll or key=="pageup" or key=="pagedown" then
    local step=scroll or (key=="pageup" and -1 or 1)*(picker.space or 1)
    picker.index=math.max(1,math.min(#self.devices,picker.index+step))
  elseif key=="up" or key=="down" then
    picker.index=(picker.index-1+(key=="up" and -1 or 1))%#self.devices+1
  elseif key=="space" or key==" " then toggle(self,picker.index)
  elseif key=="a" then
    local selectAll=not allChecked(self.devices)
    picker.message=nil
    for _,entry in ipairs(self.devices) do selectDevice(entry,selectAll) end
  elseif key=="enter" then apply(self)
  end
end

local function choose(self,i)
  if self.detail or self.filter==i then return end
  self.filter, self.first, self.notice = i,1,nil
  self.followSelection,self.reveal=true,true
  rebuild(self)
end

local function inspect(self,i)
  self.notice=nil
  if self.rows[i] then
    self.followSelection=true
    self.selected,self.detail,self.offset=i,true,0
  end
end

local function move(self,step,scroll)
  if self.detail then
    self.offset=math.min(self.maxOffset or 0,math.max(0,self.offset+step))
    return
  end
  local row=self.rows[self.selected]
  if not row or not self.space then return end
  self.followSelection=true
  self.notice=nil
  local first,space=self.first,self.space
  if scroll or step<0 and row.start<first or step>0 and row.finish>=first+space then
    first=math.max(1,math.min(#self.lines-space+1,first+step))
    if not self.lines[first] then first=first+(step>0 and 1 or -1) end
    local last=first+space-1
    if row.finish<first then
      self.selected=self.lines[first].i
    elseif row.start>last then
      self.selected=(self.lines[last] or self.lines[last-1]).i
    end
    self.first=first
    return
  end
  if #self.rows==1 then return end
  self.selected=(self.selected-1+step)%#self.rows+1
  row=self.rows[self.selected]
  if self.selected==1 and step>0 then self.first=1
  elseif self.selected==#self.rows and step<0 then self.first=math.max(1,#self.lines-space+1)
  elseif step>0 then self.first=showAccount(row,first,space)
  else self.first=math.min(first,math.max(row.start,row.finish-space+1)) end
end

local function press(self,key)
  if self.picker and key~="q" then return edit(self,key) end
  if key=="d" and not self.detail and self.devices then
    local list=inventory(self)
    if list and (self.unavailable or list.otherServer) then
      populate(self,list)
      if self.loading then self.loading.retry=true else refresh(self,false) end
    else
      setDevices(self,list)
    end
    if #self.devices==0 then return end
    self.picker={index=1}
    for _,entry in ipairs(self.devices) do entry.checked,entry.problem=entry.id~=nil,nil end
  elseif key=="up" then move(self,-1)
  elseif key=="down" then move(self,1)
  elseif key=="pageup" or key=="pagedown" then
    if self.space then move(self,key=="pageup" and -self.space or self.space,true) end
  elseif key=="tab" and #self.hosts>1 then choose(self,(self.filter+1)%(#self.hosts+1))
  elseif key=="right" or key=="enter" then
    if not self.detail then inspect(self,self.selected) end
  elseif key=="q" or (key=="esc" and not self.detail) then self:close()
  elseif key=="left" or key=="esc" then self.detail=false
  elseif key=="r" then refresh(self,true) end
end

function Usage:key(e)
  press(self,e.key)
end

function Usage.on:mouse(e)
  if e.kind=="wheel" and e.dy~=0 then
    if self.picker then edit(self,nil,e.dy) else move(self,e.dy,true) end
  elseif e.kind=="press" and e.button=="left" then
    for _,hit in ipairs(self.hits) do
      if e.y==hit.y and e.x>=hit.x and e.x<hit.stop then hit.run(self,hit.arg) return end
    end
  end
end

local function date(t)
  return t and t>0 and os.date("%m-%d %H:%M",t) or "—"
end

local function expiry(item,compact)
  if item.expires>0 then
    local prefix=item.summary and "Next " or ""
    if compact then prefix=item.summary and "Next expiry " or "Expires " end
    return prefix..date(item.expires)
  end
  if item.partial or item.summary then return "Expiry unknown" end
  if item.label=="Banked resets" then return "No expiry" end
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

local low = rex.tui.style{fg=3,bold=true}
local empty = rex.tui.style{fg=1,bold=true}

local function percentage(m)
  local left=math.floor(m.left)
  local label=left==0 and m.left>0 and "<1%" or left.."%"
  return label,left<=5 and empty or left<=20 and low or nil
end

local function resetHint(row,space,resetWidth)
  local limit
  local now=os.time()
  for _,m in ipairs(row.meters) do
    if m.reset>now and (not limit or m.left<limit.left or m.left==limit.left and m.reset<limit.reset) then
      limit=m
    end
  end
  if not limit then return end
  local label,when=limit.window,date(limit.reset)
  local tail=string.format(" · %4s left    Resets %s",percentage(limit),when)
  if resetWidth+width(tail)>space then tail=" resets "..when end
  local column=math.min(resetWidth,space-width(tail))
  local room=column-width(label)-3
  if #row.groups>1 and room>0 then
    label=clip(groupName(limit.group),room,"…").." · "..label
  else
    label=clip(label,column,"…")
  end
  local text=label..string.rep(" ",column-width(label))..tail
  local suffix=" · "..interval(limit.reset-now)
  return width(text..suffix)<=space and text..suffix or text
end

local shade = { light="#dce6f4", dark="#394153" }
local selected = rex.tui.style{bg=shade}
local highlight = {
  [dim]=rex.tui.style{bg=shade,fg={light="#475569",dark="#b8becb"}},
  [low]=rex.tui.style{bg=shade,fg=3,bold=true},
  [empty]=rex.tui.style{bg=shade,fg=1,bold=true},
}

function Usage:draw(s)
  self.hits={}
  local w,h = math.min(s.width-4,82),math.min(s.height,19)
  local narrow=w<79
  local left,top = math.floor((s.width-w)/2)+1,math.floor((s.height-h)/2)
  if w<34 or h<12 then s:print(1,1,"Enlarge pane · Q Close") return end
  local small=w<53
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
  local function heading(title,context,identity)
    local split=identity~="" and width(title..context..identity)+6>w
    put(1,2,title,bold)
    put(3+width(title),2,clip(context,w-width(title)-4,"…"),dim)
    if split then put(1,3,clip(identity,w-2,"…"))
    elseif identity~="" then right(w-1,2,identity) end
  end
  local function focus(y,active)
    shaded=active
    if active then put(0,y,string.rep(" ",w)) end
  end
  local full=w>=69
  local hintGap=full and 4 or 2
  local function shortcut(x,y,key,label,action,space)
    local length=width(key)
    local disabled=self.picker and self.picker.busy and action~="esc"
    put(x,y,key,disabled and dim or bold)
    if label~="" then
      put(x+length+1,y,label,dim)
      length=length+1+(space or width(label))
    end
    if action and not disabled then hit(x,y,length,press,action) end
    return x+length+hintGap
  end
  local last,nextHint,endHint=h-1,1,w-1
  local function hint(key,label,action)
    nextHint=shortcut(nextHint,last,key,label,action)
  end
  local function command(key,label,action,space)
    endHint=endHint-width(key)-1-(space or width(label))
    shortcut(endHint,last,key,label,action,space)
    endHint=endHint-hintGap
  end
  local function message(text,position)
    if text then put(1,h-3,clip(text,w-2,"…"),dim) end
    if position and (not text or width(text)+width(position)+4<=w) then
      right(w-1,h-3,position,dim)
    end
  end
  local divider=string.rep("─",w)
  put(0,5,divider,dim)
  local space=h-10
  if self.picker then
    local picker=self.picker
    local index=picker.index
    local count=#self.devices
    heading("Devices",self.name and "Session on "..self.name or "Session host","")
    put(1,4,"Read quotas from selected hosts",dim)
    local first=math.max(1,index-space+1,math.min(picker.first or 1,index,count-space+1))
    picker.first,picker.space=first,space
    for i=first,math.min(count,first+space-1) do
      local y=6+i-first
      local entry=self.devices[i]
      focus(y,i==index)
      put(1,y,entry.checked and "[x]" or "[ ]")
      local note=entry.problem=="self" and "Hosts this session" or entry.problem=="changed" and "Identity changed"
        or entry.problem and "Cannot verify"
      put(5,y,clip(entry.name,w-6-(note and width(note)+1 or 0),"…"))
      if note then right(w-1,y,note) end
      shaded=false
      if not picker.busy then hit(0,y,w,toggle,i) end
    end
    local problem=self.devices[index].problem
    local help=problem=="self" and "Uncheck this host" or problem=="changed" and "Check this host in Rex"
      or problem and "Uncheck this host or retry"
    message(picker.message or help,count>space and index.."/"..count)
    if count>1 and full then hint("↑↓","Move") end
    hint("Space",count>1 and w<46 and "" or "Toggle","space")
    if count>1 then
      local all=allChecked(self.devices)
      if not small then hint("A",all and "Clear all" or "Select all","a")
      else hint("A",all and "None" or "All","a") end
    end
    command("Esc","Cancel","esc")
    command(w<39 and "↵" or "Enter","Save","enter")
    return
  end
  local function meter(x,y,m,window)
    if window then
      if not m then return end
      right(x-5,y,window,dim)
    end
    if not m or expired(m) then return right(x,y,"—",dim) end
    right(x,y,percentage(m))
  end
  local row=self.rows[self.selected]
  local warning=row and row.warning
  if row and (row.stale or row.expires and row.expires>0 and row.expires<=os.time()) then
    warning=warning and "Last known · "..warning or "Last known"
  end
  local dots
  local loading=self.loading
  if loading then
    -- Rex can coalesce redraws. Advance at most one step per visible frame.
    local frame=math.floor((os.clock()-loading.started)/beat)
    if loading.frame~=frame then
      loading.frame=frame
      loading.dots=loading.dots%3+1
    end
    dots=string.rep(".",loading.dots)
  end
  local footer=row and (warning or self.notice or row.preview and "Previous reading")
  local position
  if self.detail and row then
    local compact=w<72
    local stride=compact and 2 or 1
    local lines={}
    local breaks=0
    local origin, mixed
    local function add(item,host)
      origin=origin or host
      if origin~=host then mixed=true end
      if #lines>0 and lines[#lines].group~=item.group then breaks=breaks+1 end
      table.insert(lines,item)
    end
    for _,m in ipairs(row.meters) do add(m,m.source) end
    for _,e in ipairs(row.extras) do
      if e.expires==0 or e.expires>os.time() then
        add(e,row.source)
      end
    end
    local title=clip(row.provider,math.floor(w/2))
    local plan=row.plan
    origin=origin or row.host
    if not mixed then plan=plan=="" and origin or plan.." · "..origin end
    if row.note then plan=plan=="" and row.note or plan.." · "..row.note end
    local identity=row.alias and row.user~="" and row.alias.."  ·  "..row.user or row.alias or row.user
    heading(title,plan,identity)
    local separate=#lines*stride+breaks<=space
    self.space=math.floor(space/stride)
    self.maxOffset=math.max(0,#lines-self.space)
    self.offset=math.min(self.offset,self.maxOffset)
    local models=row.models and not compact
    local amount=compact and w-1 or math.max(40,w-36)
    local source=models and 17 or 1
    local col=mixed and not compact and math.min(source+14,amount-12) or models and 19 or 1
    if not mixed and not models and not compact then amount=math.floor((w-13)/2) end
    local extras=#lines>#row.meters
    local resets=math.max(amount+18,math.floor((amount+w-1)/2))
    if models then put(1,4,extras and "Model / item" or "Model",dim) end
    if mixed and not compact then put(source,4,"Source",dim) end
    put(col,4,extras and not models and "Limit" or "Window",dim)
    right(amount,4,"Left",dim)
    if not compact then
      right(resets,4,not extras and "Resets" or #row.meters==0 and "Expires" or "Resets / Expires",dim)
      right(w-1,4,"Updated",dim)
    end
    if #lines==0 then put(1,6,warning or "No readings",dim) end
    local lastLine=math.min(#lines,self.offset+self.space)
    local y=6
    local previous
    for i=self.offset+1,lastLine do
      local item=lines[i]
      local same=previous and previous.group==item.group
      if separate and previous and not same then
        put(0,y,divider,dim)
        y=y+1
      end
      local repeatTime=same and item.window and previous.source==item.source and previous.observed==item.observed
      if compact then
        local host=item.source or row.source
        local group=item.group and item.group~="" and groupName(item.group).." · " or ""
        local name=group..(item.window or item.label)
        if mixed then name=host.." · "..name end
        local value=item.value or ""
        put(1,y,clip(name,math.max(0,w-3-math.max(4,width(value))),"…"),dim)
        if item.window then meter(amount,y,item) else right(amount,y,value) end
        local observed=item.observed or row.observed
        local updated="Updated "..date(observed)
        local reset=item.window and (expired(item) and "Ended" or "Resets "..date(item.reset)) or expiry(item,true)
        if reset and width(reset..updated)+4>w then updated=age(observed) end
        if reset then put(1,y+1,reset,dim) end
        if not repeatTime then right(w-1,y+1,updated,dim) end
      elseif item.window then
        if models and not same then
          put(1,y,clip(groupName(item.group),(mixed and source or col)-2))
        end
        if mixed then put(source,y,clip(item.source,col-source-1),dim) end
        put(col,y,clip(item.window,amount-col-5),dim)
        meter(amount,y,item)
        right(resets,y,expired(item) and "Ended" or date(item.reset),dim)
        if not repeatTime then right(w-1,y,date(item.observed),dim) end
      else
        local start=mixed and not models and col or 1
        local limit=mixed and models and source or amount-width(item.value)
        put(start,y,clip(item.label,math.max(0,limit-start-1)),dim)
        right(amount,y,width(item.value)>amount-col and "…" or item.value)
        if mixed then put(source,y,clip(row.source,col-source-1),dim) end
        right(resets,y,expiry(item) or "—",dim)
        right(w-1,y,date(row.observed),dim)
      end
      previous=item
      y=y+stride
    end
    if #lines==0 then footer=nil end
    if self.maxOffset>0 then position=lastLine.."/"..#lines end
  else
    if small or #self.hosts==1 then
      local host=self.hosts[self.filter] or (#self.hosts==1 and self.hosts[1])
      put(1,2,clip(host and host.name or "All hosts",w-15),bold)
    else
      local x=1
      local function tab(i,label)
        put(x,2,label,i==self.filter and bold or dim)
        hit(x,2,width(label),choose,i)
        x=x+width(label)+4
      end
      tab(0,"All hosts")
      local endX=w-15
      local labels={}
      for i,host in ipairs(self.hosts) do labels[i]=clip(host.name,endX-22) end
      local start=math.max(1,self.filter)
      local size=width(labels[start])+4
      while start>1 and size+width(labels[start-1])+4<=endX-19 do
        start=start-1
        size=size+width(labels[start])+4
      end
      if start>1 then tab(start-1,"‹") end
      for i=start,#self.hosts do
        local label=labels[i]
        if x+width(label)>endX-2 then tab(i,"›") break end
        tab(i,label)
      end
    end
    if self.unavailable or self.devices and #self.devices>0 then
      local label=self.unavailable and "Retry" or "Devices"
      shortcut(w-3-width(label),2,"D",label,"d")
    end
    local lines=self.lines
    local edge=narrow and w-1 or w-11
    local accountX=9
    local planX=19
    local shortAccount=self.models and w<40
    local hostX=shortAccount and 14 or narrow and 18 or planX+10
    local hideHost=small or self.models and w<64
    local quotaX=hideHost and hostX or hostX+13
    put(1,4,"Agent",dim)
    put(accountX,4,shortAccount and "Acct" or "Account",dim)
    if not narrow then put(planX,4,"Plan",dim) end
    if not hideHost then put(hostX,4,"Host",dim) end
    local gap=small and (self.otherWindows and 8 or 6) or 11
    local modelWidth=edge-gap-quotaX-(self.otherWindows and 8 or 5)
    if self.models and modelWidth>=5 then put(quotaX,4,"Model",dim) end
    if self.otherWindows then
      right(edge-(small and 3 or 5),4,"Remaining",dim)
    else
      right(edge-gap,4,small and "5h" or "5h left",dim)
      right(edge,4,small and "Week" or "Week left",dim)
    end
    if not narrow then right(w-1,4,"Updated",dim) end
    local first=math.min(self.first,math.max(1,#lines-space+1))
    if row and (self.reveal or self.space~=space or row.start>=first+space) then
      first=showAccount(row,first,space)
    end
    self.reveal=false
    if row and row.finish<first then first=row.finish end
    if row and not lines[first] then first=first+1 end
    self.first,self.space=first,space
    for j=first,math.min(#lines,first+space-1) do
      local l=lines[j]
      local y=6+j-first
      if l then
        local r=self.rows[l.i]
        focus(y,l.i==self.selected)
        if j==r.start or j==first then
          put(1,y,clip(r.provider,7))
          put(accountX,y,clip(r.label,(narrow and hostX or planX)-accountX-1))
          if not narrow then put(planX,y,clip(r.plan,8),dim) end
          if not hideHost then put(hostX,y,clip(r.host,11),dim) end
        end
        if #r.groups==0 then
          local title=l.title
          if not title then
            for _,e in ipairs(r.extras) do
              if e.expires==0 or e.expires>os.time() then title=e.label.." · "..e.value break end
            end
          end
          put(quotaX,y,clip(title or "—",edge-quotaX),dim)
        else
          if l.title~="" and modelWidth>0 then
            local title=l.title
            if width(title)>modelWidth then title=title:gsub(" %+ ","+") end
            put(quotaX,y,clip(title,modelWidth,"…"))
          end
          if l.other then
            meter(edge,y,l.other,clip(l.other.window,small and 10 or 12))
          else
            meter(edge-gap,y,l.short,self.otherWindows and "5h")
            meter(edge,y,l.week,self.otherWindows and (small and "Wk" or "Week"))
          end
        end
        if not narrow then right(w-1,y,age(l.observed),dim) end
        shaded=false
        hit(0,y,w,inspect,l.i)
      elseif j>first then
        put(0,y,divider,dim)
      end
    end
    if not row and dots then put(1,6,"Reading quotas"..dots,dim) end
    if row then
      if #row.groups==0 and row.warning==footer then footer=nil end
      footer=footer or resetHint(row,w-2,self.resetWidth)
    end
    if self.otherServer then
      footer="Devices need the default server"
    elseif self.unavailable then
      footer="Device list unavailable"
      if #self.hosts==1 then footer=small and "Session host only" or "Session host only · "..footer end
    end
    if #lines>space then position=self.selected.."/"..#self.rows end
  end
  message(footer,position)
  if self.detail then
    hint("←","Back","left")
    if self.maxOffset>0 and not small then hint("↑↓","Scroll") end
  else
    if full then hint("↑↓","Move") end
    if #self.hosts>1 then hint("Tab",w<45 and "" or "Host","tab") end
    hint("→",w<40 and "" or "Details","right")
  end
  local status=dots and row and "Checking"..dots or self.waiting and self.waiting.."s"
  command("Q","Close","q")
  command("R",status or "Refresh all","r",width("Refresh all"))
end
