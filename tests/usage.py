"""Run with python3 tests/usage.py. No login, network, running Rex server or installed agents needed."""
import concurrent.futures
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
PLUGIN = (ROOT / "agent_usage.lua").read_text()
COLLECT = PLUGIN.split("local collect = [=[")[1].split("]=]")[0]
PEER = PLUGIN.split("local peer = [=[")[1].split("]=]")[0]
COLLECT = COLLECT.replace('pathlib.Path("/Applications")','home/"system/Applications"')
ISOLATE = """
import pathlib, shutil, subprocess
pathlib.Path.is_socket = lambda self: self.name=="daemon.sock" and self.is_file()
invoke = subprocess.Popen
def guarded(args,**opts):
    if args[0]=="/usr/bin/sandbox-exec":
        assert args[1]=="-p" and "(deny process-fork)" in args[2]
        args = args[3:]
    return invoke(args,**opts)
subprocess.Popen = guarded
which = shutil.which
def isolated(cmd,**opts):
    if cmd.startswith("/Applications/"):
        cmd = str(pathlib.Path.home() / "system" / cmd[1:])
    return which(cmd,**opts)
shutil.which = isolated
"""
EMAIL = "same.first42@example.test"
OTHER = "same.second42@example.test"
OLD = "2026-01-01T00:00:00.123Z"
SEEN = 1767225600
RESET = "2099-01-01T00:00:00Z"

FAKE = r'''
import json, os, pathlib, sys, time
home = pathlib.Path.home()
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
with (home/"calls").open("a") as log:
    log.write(json.dumps([name]+args)+"\n")
state = home/(name+".json")
s = json.loads(state.read_text())
if "bundle" in s and ".app/" in sys.argv[0]:
    s = s["bundle"]

def emit(data, code=0):
    print(data if isinstance(data,str) else json.dumps(data))
    sys.exit(code)

def quota():
    if "switch" in s:
        state.write_text(json.dumps(s["switch"]))
    if s.get("wait"):
        if s.get("wrapper"):
            if not os.fork():
                (home/"child").write_text(str(os.getpid()))
                time.sleep(9)
                os._exit(0)
        time.sleep(s["wait"])
    if s.get("fail"):
        print("private-error", file=sys.stderr)
        emit("private-error", 1)
    return s["usage"]

if name=="claude":
    if s.get("launcher"):
        if args[0]!="--subscription":
            sys.exit(2)
        args.pop(0)
    if args==["auth","status","--json"]:
        emit(s["login"], 0 if s["login"]["loggedIn"] else 1)
    if args==["--version"]:
        emit(s.get("version", "2.1.358 (Claude Code)"))
    assert args[:2]==["-p","/usage"]
    for flag in ["--no-session-persistence","--strict-mcp-config","--verbose","--safe-mode"]:
        assert flag in args
    for flag in ["--tools","--setting-sources"]:
        assert args[args.index(flag)+1]==""
    assert json.loads(args[args.index("--settings")+1])["disableAllHooks"]
    assert args[args.index("--output-format")+1]=="json"
    emit(quota())
elif name=="agy":
    if args==["login","--status"]:
        emit(s["login"],s.get("status",0))
    assert args==["usage","--json"]
    emit(quota())
elif name=="curl":
    variable = s.get("variable","OPENCODE_GO_API_KEY")
    assert args[0]=="-q" and "-L" not in args and os.environ[variable] not in " ".join(args)
    assert args[args.index("--variable")+1]=="%"+variable
    assert args[args.index("--expand-header")+1]=="Authorization: Bearer {{"+variable+"}}"
    assert args[-1]==s.get("url","https://opencode.ai/inference/go/v1/usage")
    if variable=="CURSOR_ACCESS_TOKEN":
        assert args[args.index("--json")+1]=="{}" and "Connect-Protocol-Version: 1" in args
    if variable=="DEVIN_BEARER_TOKEN":
        assert "x-cog-org-id: "+os.environ["DEVIN_ORGANIZATION"] in args
    emit(json.dumps(quota())+"\n"+str(s.get("http",200)),s.get("exit",0))
elif name=="mmx":
    assert args==["quota","show","--output","json"]
    emit(quota())
elif name=="codex":
    assert args==["app-server"]
    for line in sys.stdin:
        req = json.loads(line)
        method = req["method"]
        if method=="initialized":
            continue
        if method=="initialize":
            result = {}
        elif method=="account/read":
            assert req["params"]=={"refreshToken":False}
            result = s["login"]
        else:
            assert method=="account/rateLimits/read"
            with (home/"calls").open("a") as log:
                log.write('["rateLimits"]\n')
            result = quota()
        print(json.dumps({"id":req["id"],"result":result}),flush=True)
elif name=="copilot":
    assert args==["--headless","--stdio","--no-auto-update"]
    def send(obj):
        b = json.dumps(obj,ensure_ascii=False).encode()
        out = sys.stdout.buffer
        out.write(f"Content-Length: {len(b)}\r\n\r\n".encode()+b[:3])
        out.flush()
        out.write(b[3:])
        out.flush()
    while True:
        header = sys.stdin.buffer.readline()
        if not header:
            break
        assert sys.stdin.buffer.readline()==b"\r\n"
        req = json.loads(sys.stdin.buffer.read(int(header.split(b":")[1])))
        method = req["method"]
        assert req["jsonrpc"]=="2.0"
        with (home/"calls").open("a") as log:
            log.write(json.dumps([method,req["params"]])+"\n")
        reply = {"id":req["id"],"jsonrpc":"2.0"}
        if method=="connect":
            send({"method":"event","params":{"note":"分片"}})
            send({"id":99,"result":{}})
            reply["result"] = {}
        elif method=="account.getCurrentAuth":
            if "error" in s:
                reply["error"] = {"code":s["error"],"message":"private-error"}
            else:
                reply["result"] = s["login"]
        elif method=="auth.getStatus":
            reply["result"] = s["login"]
        else:
            assert method=="account.getQuota"
            (home/"pid").write_text(str(os.getpid()))
            reply["result"] = quota()
        send(reply)
elif name in ("muse","grok","agent-host"):
    if name=="muse":
        assert os.environ["MUSE_LOGIN"]=="0" and os.environ["MUSE_NO_AUTO_UPDATE"]=="1"
    else:
        assert os.environ["GROK_DISABLE_AUTOUPDATER"]=="1"
    if args==["--help"]:
        emit(s["help"])
    if args==["agent","--help"]:
        emit("Commands:\n  stdio    Run over stdio\nOptions:\n  --no-leader")
    if args==["agent","--no-leader","stdio"]:
        for line in sys.stdin:
            req = json.loads(line)
            assert req["method"] in ("initialize","_x.ai/billing")
            result = {} if req["method"]=="initialize" else quota()
            print(json.dumps({"id":req["id"],"result":result}),flush=True)
    else:
        assert args==["usage","--json"]
        emit(quota())
elif name in ("cursor-agent","devin"):
    assert args==(["auth","status"] if name=="devin" else ["status","--format","json"])
    emit(s["login"],s.get("exit",0))
elif name=="openusage":
    if args==["--help"]:
        emit(s.get("help","Print the usage OpenUsage last fetched, as openusage.limits.v2 JSON"))
    assert not args
    emit(s["data"],s.get("exit",0))
'''

def fixture(name, email=EMAIL, used=19):
    if name=="claude":
        return dict(login=dict(loggedIn=True, authMethod="claude.ai", orgId="private-org",
                               email=email, subscriptionType="pro"),
                    usage=[{"type":"system"}, {"type":"assistant", "usage_report":{
                        "rate_limits":{"limits":[
                            dict(kind="session", percent=used, resets_at=RESET, is_active=True),
                            dict(kind="weekly_all", percent=80, is_active=False),
                            dict(kind="weekly_scoped", percent=45, is_active=False,
                                 scope={"model":{"display_name":"Fable"}}),
                            dict(kind="session", percent=True), dict(kind="session", percent=115),
                            dict(kind="weekly_scoped", percent=12, scope=None)]}}}])
    if name=="agy":
        return dict(login=f"Signed in as: {email}", usage={"status":"SUCCESS","command":{
            "name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[
                dict(window="5h",remaining_fraction=(100-used)/100, reset_time=RESET)]}]}}})
    if name=="codex":
        return dict(login=dict(account=dict(type="chatgpt", email=email, workspaceName=None,
                                            planType="plus"), userId="private-user"),
                    usage=dict(accountId="private-id", rateLimits={
                        "primary":dict(usedPercent=used,windowDurationMins=300,resetsAt=2200000000)}))
    return dict(usage=dict(usage={"rolling":dict(percent=used,resetsAt=RESET)}))

class Usage(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.home = Path(directory.name)
        self.bin = self.home/"bin"
        self.bin.mkdir()
        self.env = dict(PATH=str(self.bin), HOME=str(self.home), TMPDIR=str(self.home), PYTHONUTF8="1")
        (self.home/"calls").touch()

    def install(self, name, state, dest=None):
        path = dest or self.bin/name
        path.parent.mkdir(parents=True,exist_ok=True)
        path.write_text("#!"+sys.executable+"\n"+FAKE)
        path.chmod(0o700)
        (self.home/(name+".json")).write_text(json.dumps(state))

    def calls(self, name):
        calls = map(json.loads, (self.home/"calls").read_text().splitlines())
        return [args for cmd,*args in calls if cmd==name]

    def collect(self, **config):
        raw = subprocess.check_output([sys.executable,"-I","-c",ISOLATE+COLLECT,json.dumps(config)],
                                      env=self.env, cwd=self.home, timeout=16, text=True)
        cached = "".join(p.read_text() for p in (self.home/".cache/rex-usage").glob("*.json"))
        for secret in (EMAIL, OTHER, "private-", "secret-key", "raw-label", "personal-file"):
            self.assertNotIn(secret,raw+cached)
        return json.loads(raw)["rows"]

    def test_plan_apis(self):
        ms = 2200000000000
        limits = dict(data=dict(level="Pro",limits=[
            dict(type="TOKENS_LIMIT",unit=3,number=5,percentage=29,nextResetTime=ms),
            dict(type="CREDIT_LIMIT",unit=6,usage=50,currentValue=20,percentage=41),
            dict(type="TIME_LIMIT",unit=5,percentage=0)]))
        mini = dict(model_remains=[dict(model_name="general",current_interval_remaining_percent=46,
                    current_interval_usage_count=98,end_time=ms,current_weekly_remaining_percent=0),
                    dict(model_name="other",current_interval_remaining_percent=100,current_interval_status=3)])
        for name,key,endpoint,data,expected in [
            ("zai","Z_AI","api.z.ai/api/monitor/usage/quota/limit",limits,[("5h",71),("Week",60),("Month",100)]),
            ("glm","ZHIPU","open.bigmodel.cn/api/monitor/usage/quota/limit",limits,[("5h",71),("Week",60),("Month",100)]),
            ("kimi","KIMI_CODE","api.kimi.com/coding/v1/usages",dict(usages=dict(
                limit_5h=dict(used_ratio="0.32",reset_time=ms),limitMonthTotal=dict(usedRatio=1)),
                usage=dict(limit=10,used=5)),[("5h",68),("Month",0)]),
            ("kimi","KIMI_CODE","api.kimi.com/coding/v1/usages",dict(usage=dict(limit="200",remaining="20",resetTime=ms),
                limits=[dict(window=dict(duration=300,timeUnit="TIME_UNIT_MINUTE"),detail=dict(limit=20,used=5))]),
                [("Week",10),("5h",75)]),
            ("minimax","MINIMAX","api.minimax.io/v1/token_plan/remains",mini,[("5h",46),("Week",0)]),
            ("minimax-cn","MINIMAX_CN","api.minimax.cn/v1/token_plan/remains",mini,[("5h",46),("Week",0)]),
            ("mistral","MISTRAL","api.mistral.ai/v1/billing/budget",dict(
                vibe_budget=dict(initial_budget=30,usage_percentage=45,reset_at=2200000000),
                api_budget=dict(initial_budget=20,usage_percentage=15)),[("Month",55)]),
            ("ollama","OLLAMA","ollama.com/api/balance",dict(included=dict(balance_usd=36.25,allowance_usd=50,
                period=dict(until=2200000000)),purchased=dict(balance_usd=0)),[("Month",72.5)]),
            ("ollama","OLLAMA","ollama.com/api/balance",dict(included=dict(
                session=dict(remaining_percent=19,resets_at=2200000000),weekly=dict(remaining_percent=2))),
                [("Session",19),("Week",2)])]:
            with self.subTest(source=name,expected=expected):
                variable = key+"_API_KEY"
                self.env[variable] = "secret-key-"+str(len(self.calls("curl")))
                self.install("curl",dict(variable=variable,url="https://"+endpoint,usage=data))
                a, = self.collect(sources={name:True})
                self.assertFalse(a["localId"] or a["key"])
                self.assertEqual([(m["window"],m["left"]) for m in a["meters"]],expected)
                self.assertEqual(a["meters"][0]["reset"],2200000000)
                if "purchased" in data:
                    self.assertEqual([e["value"] for e in a["extras"]],["$36.25","$0.00"])
        self.install("mmx",dict(usage=mini))
        a, = self.collect()
        self.assertEqual([m["left"] for m in a["meters"]],[46,0])
        self.assertEqual(len(self.calls("curl")),9)

    def test_dashboard_apis(self):
        self.env["CURSOR_ACCESS_TOKEN"] = "secret-key"
        self.install("curl",dict(variable="CURSOR_ACCESS_TOKEN",
            url="https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage",
            usage=dict(planUsage=dict(limit=200,includedSpend=150),billingCycleEnd="2200000000000",
                       teamUsage=dict(totalPercentUsed=90))))
        a, = self.collect(sources={"cursor-api":True})
        self.assertEqual([(m["left"],m["reset"]) for m in a["meters"]],[(25,2200000000)])
        self.env["DEVIN_BEARER_TOKEN"] = "secret-key"
        self.env["DEVIN_ORGANIZATION"] = "org_../other"
        self.assertEqual(self.collect(sources={"devin-api":True})[0]["warning"],"Set organization")
        for org,used,left in (("org_first",0.25,75),("org_second",1,99),("org_third",75,25)):
            self.env["DEVIN_ORGANIZATION"] = org
            self.install("curl",dict(variable="DEVIN_BEARER_TOKEN",
                url="https://app.devin.ai/api/"+org+"/billing/quota/usage",
                usage=dict(daily_percentage=0,hide_daily_quota=True,weekly_percentage=used,weekly_reset_at=RESET)))
            a, = self.collect(sources={"devin-api":True})
            self.assertEqual([(m["window"],m["left"]) for m in a["meters"]],[("Week",left)])
        self.assertEqual(len(self.calls("curl")),4)

    def test_plan_denied(self):
        self.env["OPENCODE_GO_API_KEY"] = "secret-key"
        self.install("curl",dict(fixture("curl"),http=403))
        self.assertEqual(self.collect(sources={"go":True})[0]["warning"],"Access denied")
        self.env["OPENCODE_GO_API_KEY"] += "\nX:"
        self.assertEqual(self.collect(sources={"go":True})[0]["warning"],"Not configured")
        self.assertEqual(len(self.calls("curl")),1)

    def test_plan_backoff(self):
        self.env["OPENCODE_GO_API_KEY"] = "secret-key"
        for error,retry in [(dict(http=429),False),(dict(exit=7),True),(dict(exit=28),True)]:
            self.install("curl",dict(fixture("curl"),**error))
            self.assertFalse(self.collect(sources={"go":True})[0]["meters"])
            self.install("curl",fixture("curl"))
            self.assertFalse(self.collect(sources={"go":True},refresh=True)[0]["meters"])
            cache, = (self.home/".cache/rex-usage").glob("go-*.json")
            saved = json.loads(cache.read_text())
            saved["until"] -= 61
            cache.write_text(json.dumps(saved))
            self.assertEqual(bool(self.collect(sources={"go":True},refresh=True)[0]["meters"]),retry)
            cache.unlink()

    def test_source_switches(self):
        self.env["OPENCODE_GO_API_KEY"] = "secret-key"
        self.install("codex",fixture("codex"))
        self.install("curl",fixture("curl"))
        self.install("openusage",{})
        a, = self.collect(sources={})
        self.assertEqual(a["provider"],"Codex")
        self.assertFalse(self.calls("curl") or self.calls("openusage"))
        self.install("claude",fixture("claude"))
        rows = self.collect(sources={"go":True,"claude":False})
        self.assertEqual([a["provider"] for a in rows],["Codex","Go"])
        only, = self.collect(sources={"auto":False,"codex":True})
        self.assertEqual(only["provider"],"Codex")
        self.assertFalse(self.calls("claude"))

    def test_invalid_sources(self):
        self.install("codex",fixture("codex"))
        for sources in ({"auot":False},{"go":"false"},{"auto":1},{"1":"auto","claude":False},
                        ["codex"],"auto",False):
            with self.subTest(sources=sources):
                error, = self.collect(sources=sources)
                self.assertEqual(error["warning"],"Invalid sources")
        self.assertFalse(self.calls("codex"))

    def test_explicit_api_replaces_only_automatic_cli(self):
        for name in ("cursor-agent","devin","mmx"):
            self.install(name,{})
        rows = self.collect(sources={"devin-api":True,"cursor-api":True,"minimax-cn":True})
        self.assertEqual([a["provider"] for a in rows],["Cursor","Devin","MiniMax"])
        self.assertEqual((self.home/"calls").read_text(),"")
        self.install("devin",dict(login="Not logged in",exit=1))
        rows = self.collect(sources={"minimax":True,"devin-api":True,"cursor-api":True,"devin":True})
        self.assertEqual([a["provider"] for a in rows],["Devin","Cursor","Devin","MiniMax"])
        self.assertEqual([rows[0]["warning"],rows[2]["warning"]],["Signed out","Set organization"])

    def test_claude(self):
        state = fixture("claude")
        self.install("claude",state)
        a, = self.collect()
        self.assertTrue(a["key"])
        self.assertEqual((a["user"],a["plan"]),("sam••42@example.test","pro"))
        self.assertEqual([(m["group"],m["window"],m["left"]) for m in a["meters"]],
                         [("","5h",81),("","Week",20),("Fable","Week",55)])
        self.assertTrue(a["meters"][0]["reset"]>time.time())
        self.assertEqual(self.collect()[0]["observed"],a["observed"])
        self.assertEqual(sum("-p" in args for args in self.calls("claude")),1)

    def test_launcher_and_missing_labels(self):
        state = fixture("claude")
        state.update(launcher=True,login={"loggedIn":True,"authMethod":"claude.ai"})
        self.install("claude",state,self.bin/"claude-launcher/claude")
        (self.bin/"claude").symlink_to("claude-launcher/claude")
        a, = self.collect()
        self.assertEqual((a["key"],a["user"],a["meters"][0]["left"]),("","",81))
        self.assertTrue(all(call[0]=="--subscription" for call in self.calls("claude")))

    def test_claude_no_prompt(self):
        path = self.home/".cache/claude-statusline/rate-limits.json"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps(dict(five_hour=dict(used_percentage=8,resets_at=RESET))))
        for status,warning in [({"loggedIn":False},"Signed out"),
                               ({"loggedIn":True,"authMethod":"api_key"},"No subscription")]:
            self.install("claude",dict(login=status))
            a, = self.collect()
            self.assertEqual((a.get("warning"),a["meters"]),(warning,[]))
        path.write_text("{}")
        self.install("claude",dict(fixture("claude"),version="2.1.1 (Claude Code)"))
        self.assertEqual(self.collect()[0]["warning"],"Unsupported CLI")
        self.assertFalse(any("-p" in args for args in self.calls("claude")))

    def test_claude_empty_report(self):
        for i,(limits,warning) in enumerate([(None,"Unavailable"),({"limits":None},"Unavailable"),
                                              ({"limits":[]},"No meters"),({"limits":[{}]},"Unavailable")]):
            state = fixture("claude", f"user{i}@example.test")
            state["usage"][1]["usage_report"]["rate_limits"] = limits
            self.install("claude",state)
            a, = self.collect()
            self.assertEqual((a["warning"],a["meters"]),(warning,[]))

    def test_file_has_no_login(self):
        path = self.home/".cache/claude-statusline/rate-limits.json"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps(dict(rate_limits={"seven_day_fable":dict(
            used_percentage=100,observed_at=SEEN,resets_at=RESET)})))
        a, = self.collect()
        self.assertEqual((a["meters"][0]["left"],a["observed"]),(0,SEEN))
        self.install("claude",dict(fixture("claude"),fail=True))
        self.assertEqual(self.collect(),[a])
        self.assertFalse(a["key"] or a["user"] or a["plan"])
        self.install("claude",dict(fixture("claude",OTHER),switch=fixture("claude","new@example.test")))
        self.assertEqual(self.collect()[0]["warning"],"Account changed")
        path.rename(self.home/"custom")
        self.install("claude",fixture("claude",OTHER))
        self.assertEqual(self.collect(claudeFile="~/custom"),[a])
        self.assertEqual(sum("-p" in call for call in self.calls("claude")),2)

    def test_agy_units(self):
        state = fixture("agy",used=100)
        data = state["usage"]["command"]["data"]
        data["groups"][0]["buckets"] += [
            dict(window="weekly",remaining_fraction=.55,reset_time="0001-01-01T00:00:00Z"),
            dict(window="day",remaining_fraction=.15,reset_time=0),
            dict(window="other",remaining_amount=75),
            dict(window="bad",remaining_fraction=75),
            dict(window="disabled",remaining_fraction=.25,disabled=True)]
        self.install("agy",state)
        a, = self.collect()
        self.assertEqual((a["user"],a["plan"],a["key"]),("sam••42@example.test","",""))
        self.assertEqual([m["left"] for m in a["meters"]],[0,55,15])
        self.assertEqual([m["reset"] for m in a["meters"][1:]],[0,0])
        labeled, = self.collect(agy="Ultra")
        self.assertEqual(labeled["plan"],"Ultra")
        self.assertIn("Plan set manually",labeled["note"])
        self.install("agy",dict(state,status=1,login="private-error "+OTHER))
        unknown, = self.collect()
        self.assertFalse(unknown["user"] or unknown["key"])
        self.assertEqual(unknown["meters"][0]["left"],0)

    def test_codex(self):
        state = fixture("codex")
        usage = state["usage"]
        usage["ordinaryUsageAllowed"] = False
        usage["rateLimitResetCredits"] = {"availableCount":3,"credits":[dict(status="available",expiresAt=None)]}
        usage["rateLimits"].update(credits={"balance":"0"},individualLimit={"limit":"unlimited","remainingPercent":100})
        usage["rateLimitsByLimitId"] = {"codex":usage["rateLimits"], "spark":{
            "individualLimit":{"limit":"6","remainingPercent":20,"resetsAt":RESET}}}
        self.install("codex",state)
        a, = self.collect()
        self.assertTrue(a["key"])
        self.assertEqual(a["warning"],"Usage restricted")
        self.assertEqual([e["value"] for e in a["extras"]],["1","2","0","Unlimited"])
        self.assertTrue(a["extras"][1]["partial"])
        self.assertEqual([m["left"] for m in a["meters"]],[81,20])
        state["login"]["account"]["workspaceName"] = "private-workspace"
        state["usage"]["accountId"] = "private-new-id"
        self.install("codex",state)
        self.assertNotEqual(self.collect()[0]["key"],a["key"])

    def test_switch_during_cache_and_probe(self):
        for name in ("claude","agy","codex","curl"):
            with self.subTest(name=name):
                source = "go" if name=="curl" else name
                def read():
                    row, = self.collect(sources={"auto":False,source:True})
                    return row
                self.env["OPENCODE_GO_API_KEY"] = "secret-key-1"
                a = fixture(name,EMAIL,81)
                b = fixture(name,OTHER,25)
                self.install(name,a)
                self.assertEqual(read()["meters"][0]["left"],19)
                self.env["OPENCODE_GO_API_KEY"] = "secret-key-2"
                self.install(name,b)
                known = read()
                self.assertEqual(known["meters"][0]["left"],75)
                self.assertEqual(read()["observed"],known["observed"])
                self.env["OPENCODE_GO_API_KEY"] = "secret-key-3"
                self.install(name,dict(fixture(name,"third@example.test"),fail=True))
                self.assertFalse(read()["meters"])
                self.install(name,fixture(name,"third@example.test"))
                self.assertFalse(read()["meters"])
                if name!="curl":
                    self.install(name,dict(fixture(name,"fourth@example.test",81),switch=b))
                    switched = read()
                    self.assertEqual(switched["meters"],known["meters"])
                    self.assertEqual(read()["meters"],known["meters"])
                    self.install(name,dict(fixture(name,"fifth@example.test"),fail=True,switch=b))
                    self.assertEqual(read()["meters"],known["meters"])
                    signed_out = {"claude":{"loggedIn":False},"agy":"You are currently not signed in.",
                                  "codex":{"account":None}}[name]
                    self.install(name,dict(login=signed_out))
                    self.assertEqual(read()["warning"],"Signed out")
                else:
                    del self.env["OPENCODE_GO_API_KEY"]
                    self.assertEqual(read()["warning"],"Not configured")
                self.env["OPENCODE_GO_API_KEY"] = "secret-key-2"
                for path in (self.home/".cache/rex-usage").glob(source+"-*.json"):
                    data = json.loads(path.read_text())
                    data["until"] = 0
                    data["data"]["observed"] = SEEN
                    for meter in data["data"]["meters"]:
                        meter["observed"] = SEEN
                    path.write_text(json.dumps(data))
                self.install(name,dict(b,fail=True))
                stale = read()
                self.assertTrue(stale["stale"])
                self.assertEqual((stale["observed"],stale["meters"][0]["left"]),(SEEN,75))
                self.assertEqual(read()["meters"][0]["observed"],SEEN)

    def test_parallel_panels(self):
        self.install("agy",dict(fixture("agy"),wait=.2))
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            readings = list(pool.map(lambda _: self.collect()[0],range(3)))
        self.assertEqual(self.calls("agy").count(["usage","--json"]),1)
        self.assertTrue(all(r["meters"]==readings[0]["meters"] for r in readings))

    def test_timeout_does_not_lose_other_sources(self):
        self.install("claude",dict(fixture("claude"),wait=20,wrapper=True))
        self.install("agy",fixture("agy"))
        a,b = self.collect()
        self.assertEqual(a["warning"],"Timed out")
        self.assertTrue(b["meters"])
        self.assertFalse(self.collect()[0]["meters"])
        self.assertEqual(sum("-p" in call for call in self.calls("claude")),1)
        with self.assertRaises(ProcessLookupError):
            os.kill(int((self.home/"child").read_text()),0)

    def test_close_during_query(self):
        self.install("agy",dict(fixture("agy"),wait=6,wrapper=True))
        child = self.home/"child"
        with subprocess.Popen([sys.executable,"-I","-c",ISOLATE+COLLECT,"{}"],
                              env=self.env,cwd=self.home,stdout=subprocess.DEVNULL) as collector:
            until = time.monotonic()+4
            while time.monotonic()<until and not (child.exists() and child.stat().st_size):
                time.sleep(.02)
            collector.terminate()
            collector.wait(2)
        with self.assertRaises(ProcessLookupError):
            os.kill(int(child.read_text()),0)
        self.install("agy",fixture("agy"))
        self.assertTrue(self.collect()[0]["meters"])

    def test_discovery(self):
        self.assertEqual(self.collect(),[])
        sources = dict.fromkeys(("agy","codex","claude","openusage"),True)
        self.assertEqual([r["warning"] for r in self.collect(sources=sources)],["Command not found"]*4)
        for name in sources:
            self.install(name,{})
        self.assertEqual(self.collect(sources={"auto":False}),[])
        self.assertEqual((self.home/"calls").read_text(),"")

    def test_agy_behind_editor(self):
        launcher = self.home/"Applications/Antigravity.app/Contents/Resources/app/bin/agy"
        self.install("agy",{},launcher)
        (self.bin/"agy").symlink_to(launcher)
        self.assertEqual(self.collect()[0]["warning"],"Desktop · No CLI")
        self.assertFalse(self.calls("agy"))
        self.install("agy",fixture("agy"),self.home/".local/bin/agy")
        self.assertEqual(self.collect()[0]["meters"][0]["left"],81)

    def test_copilot_frames_and_login(self):
        auth = dict(type="user",login="private-login",host="private-host",
                    copilotUser=dict(copilot_plan="individual"))
        state = dict(login=dict(authInfo=auth),usage=dict(meters=[
            dict(id="premium_interactions",windowDuration="PT5H",percentRemaining=0,unlimited=False),
            dict(id="premium_interactions",windowDuration="P1W",percentRemaining=15.5,resetsAt=RESET),
            dict(id="chat",windowDuration="P1M",percentRemaining=None,unlimited=True),
            dict(id="unknown",percentRemaining=None),dict(id="invalid",percentRemaining=True)],
            quotaSnapshots=dict(chat=dict(remainingPercentage=90,entitlementRequests=50))))
        self.install("copilot",state)
        a, = self.collect()
        self.assertEqual([(m["window"],m["left"]) for m in a["meters"]],[("5h",0),("Week",15.5)])
        self.assertEqual(a["extras"][0]["value"],"Unlimited")
        self.assertEqual((a["key"],a["plan"]),("","individual"))
        self.assertEqual(self.collect(refresh=True)[0]["observed"],a["observed"])
        self.assertEqual(self.calls("account.getQuota"),[[{}]])
        other = dict(state,login=dict(authInfo=dict(auth,host="github.com")),usage={"meters":[]})
        self.install("copilot",other)
        b, = self.collect(refresh=True)
        self.assertEqual(b["warning"],"No meters")
        self.assertNotEqual(a["localId"],b["localId"])
        self.assertEqual(self.calls("account.getQuota")[-1],[{"cachePolicy":"refresh"}])
        self.install("copilot",dict(state,login=dict(authInfo=dict(auth,login="private-new")),switch=other))
        self.assertEqual(self.collect()[0]["warning"],"Account changed")
        for login in ({},dict(authInfo=dict(auth,type="gh-cli"))):
            self.install("copilot",dict(login=login))
            self.assertFalse(self.collect()[0]["meters"])
        self.assertEqual(len(self.calls("account.getQuota")),3)

    def test_copilot_legacy(self):
        state = dict(error=-32601,login=dict(isAuthenticated=True,host="github.com",authType="user",
                     login="private-legacy"),usage=dict(quotaSnapshots=dict(
                         premium_interactions=dict(entitlementRequests=15,remainingPercentage=20,resetDate=RESET),
                         chat=dict(isUnlimitedEntitlement=True),none=dict(entitlementRequests=0,remainingPercentage=0))))
        self.install("copilot",state)
        a, = self.collect()
        self.assertEqual([(m["window"],m["left"]) for m in a["meters"]],[("Month",20)])
        self.assertEqual(a["extras"][0]["value"],"Unlimited")
        self.install("copilot",dict(state,error=-32000))
        self.assertEqual(self.collect()[0]["warning"],"Unavailable")
        self.assertEqual(self.calls("auth.getStatus"),[[{}],[{}]])

    def test_copilot_timeout(self):
        self.install("copilot",dict(login=dict(authInfo=dict(type="user",host="github.com",login="private-1")),
                                    wait=20))
        self.install("agy",fixture("agy"))
        a,b = self.collect()
        self.assertTrue(a["meters"])
        self.assertEqual(b["warning"],"Timed out",(self.home/"calls").read_text())
        with self.assertRaises(ProcessLookupError):
            os.kill(int((self.home/"pid").read_text()),0)

    def test_muse(self):
        self.install("muse",dict(help="Commands:\n  usage-report  Other\nOptions:\n  usage  Show allowance"))
        self.assertEqual(self.collect()[0]["warning"],"Unsupported CLI")
        self.assertEqual(self.calls("muse"),[["--help"]])
        def read(**data):
            self.install("muse",dict(help="Commands:\n  usage   Show your subscription allowance (no model turn)",
                                     usage=dict(schemaVersion=1,**data)))
            return self.collect()[0]
        a = read(allowance=dict(tier="Muse Code Power Usage",window=dict(usedPercent=100,resetsAtMs=2200000000000),
                                weekly=dict(usedPercent=3.5),asOfMs=SEEN*1000))
        self.assertEqual([m["left"] for m in a["meters"]],[0,96.5])
        self.assertEqual((a["observed"],a["meters"][0]["reset"]),(SEEN,2200000000))
        self.assertFalse(a["key"] or a["user"])
        self.assertEqual(read(allowance=None,reason="not_logged_in")["warning"],"Signed out")
        self.assertEqual(read(allowance=None,reason="no_allowance")["meters"],[])
        self.assertFalse(read(allowance={"window":{"usedPercent":True}})["meters"])

    def test_cursor_alias(self):
        self.install("grok",dict(help="Commands:\n  usage  Print plan"))
        (self.bin/"cursor-agent").symlink_to("grok")
        self.assertEqual(self.collect(sources={"grok":False}),[])
        for sources in ({"grok":False,"cursor":True},{"auto":False,"cursor":True}):
            row, = self.collect(sources=sources)
            self.assertEqual((row["provider"],row["warning"]),("Cursor","Command not found"))
        self.assertEqual((self.home/"calls").read_text(),"")

    def test_agent_host(self):
        self.install("agent-host",dict(help="Commands:\n  usage  Print plan"))
        a, = self.collect()
        self.assertEqual((a["provider"],a["warning"]),("Grok","Service unavailable"))
        (self.bin/"cursor-agent").symlink_to("agent-host")
        self.assertEqual(self.collect(sources={"grok":False}),[])
        self.assertFalse(self.calls("cursor-agent"))

    def test_grok_build(self):
        help = "Commands:\n  usage  Print your plan's usage limit"
        state = dict(help=help,usage=dict(status="ok",plan="Premium",period="weekly",usedPercent=26.11,
                                         partialFailure=None,resetsAt=RESET))
        self.install("grok",state)
        (self.bin/"cursor-agent").symlink_to("grok")
        (self.bin/"agent").symlink_to("grok")
        self.assertEqual(self.collect()[0]["warning"],"Service unavailable")
        self.assertEqual(self.calls("grok"),[["--help"]])
        path = self.home/".grok/agent-host-daemon"
        path.mkdir(parents=True)
        (path/"daemon.sock").touch()
        a, = self.collect()
        self.assertEqual([(m["window"],m["left"]) for m in a["meters"]],[("Week",73.89)])
        self.assertFalse(self.calls("cursor-agent") or self.calls("agent"))
        for change in (dict(status="modelEndpoint"),dict(status="managedByTeam"),
                       dict(partialFailure="private-error"),dict(usedPercent=101)):
            self.install("grok",dict(state,usage=dict(state["usage"],**change)))
            self.assertFalse(self.collect()[0]["meters"])

    def test_grok_acp(self):
        state = dict(help="Commands:\n  agent  Run Grok without the interactive UI\n  usage  Session usage",
                     usage=dict(subscription_tier="SuperGrok",config=dict(creditUsagePercent=80,
                     currentPeriod=dict(type="USAGE_PERIOD_TYPE_WEEKLY",end=RESET),
                     used=dict(val=2),monthlyLimit=dict(val=10),prepaidBalance=dict(val=123))))
        self.install("grok",state)
        a, = self.collect()
        self.assertEqual([(m["window"],m["left"]) for m in a["meters"]],[("Week",20)])
        self.assertEqual(a["extras"][0]["value"],"$1.23")
        self.assertNotIn(["usage","--json"],self.calls("grok"))
        self.install("grok",dict(state,usage=dict(config=dict(prepaidBalance=dict(val=0)))))
        b, = self.collect()
        self.assertFalse(b["meters"])
        self.assertEqual(b["extras"][0]["value"],"$0.00")

    def test_status(self):
        self.install("cursor-agent",dict(login=dict(status="authenticated",isAuthenticated=True,
                     hasAccessToken=True,hasRefreshToken=True,userInfo=dict(email=EMAIL,userId=12345))),
                     self.home/".local/bin/cursor-agent")
        self.install("devin",dict(login=f"Logged in\n Email: {EMAIL}\n Tier: Devin Pro\n Team ID: private-team"))
        a,b = self.collect()
        self.assertEqual(b["plan"],"Devin Pro")
        for row in (a,b):
            self.assertEqual((row["user"],row["warning"]),("sam••42@example.test","No CLI quota"))
            self.assertFalse(row["key"] or row["meters"])
        self.install("cursor-agent",dict(login=dict(status="unauthenticated")))
        self.install("devin",dict(login="Not logged in",exit=1))
        self.assertEqual([r["warning"] for r in self.collect()],["Signed out","Signed out"])

    def test_agent_bundles(self):
        codex = self.home/"system/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex"
        claude = self.home/"Library/Application Support/Claude/claude-code/2.1.358/claude.app/Contents/MacOS/claude"
        self.install("codex",fixture("codex"),codex)
        self.install("claude",fixture("claude"),claude)
        rows = self.collect()
        self.assertEqual([a["provider"] for a in rows],["Codex","Claude"])
        self.assertTrue(all(a["meters"] and "Bundled CLI" in a["note"] for a in rows))
        (self.bin/"codex").symlink_to(codex)
        self.assertEqual(len(self.collect()),2)
        self.assertEqual(self.calls("rateLimits"),[[]])
        for app in ("Antigravity","Devin","Cursor","GitHub Copilot","Grok Build"):
            (self.home/"Applications"/(app+".app")).mkdir(parents=True)
        self.install("gemini",{})
        self.assertEqual([r["warning"] for r in self.collect()[2:]],["Desktop · No CLI"]*5)
        self.assertFalse(self.calls("gemini"))

    def test_distinct_cli_and_desktop_accounts(self):
        dest = self.home/"Applications/Codex.app/Contents/Resources/codex"
        self.install("codex",{},dest)
        self.install("codex",dict(fixture("codex"),bundle=fixture("codex",OTHER,75)))
        a,b = self.collect()
        self.assertEqual(a["user"],b["user"])
        self.assertNotEqual(a["key"],b["key"])
        self.assertEqual([r["meters"][0]["left"] for r in (a,b)],[81,25])
        self.install("codex",fixture("codex"))
        self.assertEqual(len(self.collect()),1)
        self.assertEqual(len(self.calls("rateLimits")),2)

    def test_failed_bundled_account_stays_visible(self):
        self.install("codex",{},self.home/"Applications/Codex.app/Contents/Resources/codex")
        self.install("codex",dict(fixture("codex"),bundle=dict(fixture("codex",OTHER),fail=True)))
        first,second = self.collect()
        self.assertNotEqual(first["localId"],second["localId"])
        self.assertEqual((second["plan"],second["warning"],second["meters"]),("plus","Unavailable",[]))

    def test_failed_identity_recheck_discards_unverified_reading(self):
        self.install("codex",fixture("codex"))
        known, = self.collect()
        cache, = (self.home/".cache/rex-usage").glob("codex-*.json")
        cache.write_text(json.dumps(dict(json.loads(cache.read_text()),until=0)))
        self.install("codex",dict(fixture("codex",used=95),switch={}))
        stale, = self.collect()
        self.assertTrue(stale["stale"])
        self.assertEqual(stale["meters"],known["meters"])
        self.install("codex",fixture("codex",used=95))
        self.assertEqual(self.collect()[0]["meters"],known["meters"])
        self.assertEqual(len(self.calls("rateLimits")),2)

    def test_claude_source_order(self):
        path = self.home/".cache/claude-statusline/rate-limits.json"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps(dict(five_hour=dict(used_percentage=8,resets_at=RESET))))
        dest = self.home/"Library/Application Support/Claude/claude-code/2.1.358/claude.app/Contents/MacOS/claude"
        self.install("claude",dict(fixture("claude"),version="2.1.310 (Claude Code)"),dest)
        self.assertEqual(self.collect()[0]["meters"][0]["left"],92)
        self.install("claude",dict(fixture("claude"),version="2.1.310 (Claude Code)",
                                   bundle=fixture("claude",OTHER,45)))
        rows = self.collect()
        self.assertEqual([m["left"] for a in rows for m in a["meters"] if m["window"]=="5h"],[55])
        self.install("claude",dict(fixture("claude"),version="2.1.310 (Claude Code)",
                                   bundle=fixture("claude",EMAIL,37)))
        a, = self.collect()
        self.assertEqual(a["meters"][0]["left"],63)

    def test_same_host_duplicates(self):
        self.install("codex",fixture("codex"))
        item = dict(provider="codex",usage=dict(updatedAt=OLD,
                    primary={"usedPercent":12,"windowMinutes":300}))
        def saved(email,scope):
            return dict(item,usage=dict(item["usage"],identity={"accountEmail":email,"accountID":scope}))
        (self.home/"personal-file").write_text(json.dumps([
            saved(EMAIL,"private-id"),saved(OTHER,"private-id"),saved(EMAIL,"private-other"),
            saved(EMAIL,None)]))
        first,*others = self.collect(snapshots=["~/personal-file"]*2)
        self.assertEqual([m["left"] for m in first["meters"]],[81])
        self.assertEqual(len(others),3)
        self.assertEqual(len({a["localId"] for a in others}),3)
        self.assertTrue(all(a["user"]==first["user"] and not a["key"] for a in others))
        self.assertEqual(self.calls("rateLimits"),[[]])

    def test_openusage(self):
        info = dict(displayName="raw-label",plan="Pro",fetchedAt=OLD,expiresAt=RESET,resources={
            "session":dict(kind="consumption",unit="requests",limit=50,used=21,utilization=.42,windowSeconds=18000),
            "unknown":dict(kind="consumption",unit="credits",used=25),
            "missing":dict(kind="consumption",unit="percent",limit=100,remaining=None),
            "credits":dict(kind="balance",unit="credits",available=0)})
        data = dict(schema="openusage.limits.v2",providers={
            "copilot@private-1":info,"copilot@private-2":dict(info,expiresAt=OLD),
            "codex@private-3":dict(info,stale=True),"cursor@private-4":info,"bad":None})
        self.install("openusage",dict(data=data))
        self.assertEqual(self.collect(),[])
        rows = self.collect(sources={"openusage":True})
        self.assertIn("Grok Build",[r["provider"] for r in rows])
        a,b = [r for r in rows if r["provider"]=="Copilot"]
        self.assertNotEqual(a["localId"],b["localId"])
        self.assertNotEqual(a["user"],b["user"])
        self.assertFalse(a["key"] or a["stale"])
        self.assertTrue(b["stale"])
        self.assertEqual([m["left"] for m in a["meters"]],[58])
        self.assertEqual((a["observed"],a["extras"][0]["value"]),(SEEN,"0"))
        self.install("codex",fixture("codex"))
        native,saved = [r for r in self.collect(sources={"openusage":True}) if r["provider"]=="Codex"]
        self.assertTrue(native["key"] and not saved["key"] and saved["stale"])
        self.assertEqual(self.calls("openusage"),[["--help"],[]]*2)

    def test_old_openusage_must_not_refresh(self):
        self.install("openusage",dict(help="Usage: openusage [--force]"))
        self.assertEqual(self.collect(sources={"openusage":True})[0]["warning"],"Unsupported CLI")
        self.assertEqual(self.calls("openusage"),[["--help"]])

    def test_bundles(self):
        for root in (self.home/"system",self.home):
            dest = root/"Applications/OpenUsage.app/Contents/Helpers/openusage"
            self.install("openusage",dict(data={},exit=4),dest)
            self.assertEqual(self.collect(sources={"openusage":True})[0]["warning"],"No saved readings")
            dest.unlink()
        self.install("openusage",dict(data="private-error"))
        self.assertEqual(self.collect(sources={"openusage":True})[0]["warning"],"Unavailable")

    def test_exports(self):
        magpie = dict(provider="kimi",kind="subscription",name="raw-label",user=EMAIL,pin="private-pin",
                      readAt=OLD,windows=[
            dict(name="5h",remaining=0,resetsAt=RESET),
            dict(name="Week",remaining=25,resetsAt=OLD),
            dict(name="Month",remaining=100,notReadSince=OLD),
            dict(name="Text",remaining=100,text=True),
            dict(name="Model",remaining=100,unlimited=True),
            dict(name="Wallet",remaining=100,balance=14,unit="credits")])
        bar = dict(provider="cursor",usage=dict(identity=dict(accountEmail=EMAIL),updatedAt=OLD,
                   primary=dict(usedPercent=19,windowMinutes=300)),resetCredits=dict(available=2,nextExpiresAt=RESET))
        path = self.home/"personal-file"
        path.write_text(json.dumps([magpie,dict(magpie,user=OTHER,pin="private-pin2",readDeferred=True),
            dict(magpie,readAt=None,asOf=OLD,readError="private-error"),
            dict(magpie,error="private-error"),dict(magpie,**{"from":"private-peer"}),
            dict(provider="deepseek",kind="balance",balance="$12.34",readAt=OLD),
            None,bar,dict(bar,provider="codex",resetCredits=dict(available=0))]))
        a,b,c,d,e,f,g,h = self.collect(sources={"auto":False},snapshots=["~/personal-file"])
        self.assertEqual([w["left"] for w in a["meters"]],[0,25])
        self.assertEqual(a["meters"][1]["reset"],SEEN)
        self.assertEqual([x["value"] for x in a["extras"]],["Unlimited","14"])
        self.assertEqual(a["user"],b["user"])
        self.assertNotEqual(a["localId"],b["localId"])
        self.assertEqual(b["warning"],"Read deferred")
        self.assertTrue(c["stale"])
        self.assertEqual(c["observed"],SEEN)
        self.assertFalse(d["meters"])
        self.assertEqual(e["extras"][0]["value"],"$12.34")
        self.assertEqual(f["warning"],"Invalid export")
        self.assertEqual((g["observed"],g["meters"][0]["left"]),(SEEN,81))
        self.assertTrue(g["extras"][0]["summary"])
        self.assertEqual(h["extras"],[])
        self.assertEqual((self.home/"calls").read_text(),"")

    def check_config(self, layout, script):
        init = layout/"init.lua"
        init.write_text(script)
        check = subprocess.run([shutil.which("rex"),"config","check","--json",str(init)],
                               env=self.env,cwd=layout,timeout=5,stdout=subprocess.PIPE)
        result = json.loads(check.stdout)
        self.assertEqual(result["diagnostics"],[])
        check.check_returncode()
        return result

    @unittest.skipIf(os.environ.get("USAGE_OFFLINE_ONLY"),"Rex config checks run separately")
    def test_peer_without_a_session(self):
        self.check_config(self.home,"local function read()\n"+PEER+'''
end
local menu={}
local action={name="usage",kind="lua"}
local calls=0
local flavor={flavor="org.entwining.usage"}
rex.args={refresh=true,id="studio",origin="laptop"}
rex.call=function(method,args)
  if method=="server.status" then return {host_id="studio"} end
  if method=="block_creator.list" then return {creators={{flavors={flavor}}}} end
  if method=="client.keymap" then return menu end
  assert(method=="client.action" and args.action=="usage" and not args.session_id)
  assert(args.args.read_quotas.refresh)
  calls=calls+1
  return {result={rows={{provider="Claude"}}}}
end
assert(read().rows[1].warning=="Load Usage on this host")
menu.actions={action}
assert(read().rows[1].warning=="Load Usage on this host")
action.args={properties={read_quotas={type="boolean"}}}
assert(read().rows[1].warning=="Load Usage on this host")
action.args.properties.read_quotas.type="object"
flavor.flavor="unrelated"
assert(read().rows[1].warning=="Load Usage on this host")
flavor.flavor="org.entwining.usage"
rex.args.id="changed"
assert(read().rows[1].warning=="Check device identity")
rex.args.id,rex.args.origin="studio","studio"
assert(read().rows[1].warning=="Check device identity")
rex.args.origin="laptop"
assert(read().rows[1].provider=="Claude" and calls==1)
''')

    @unittest.skipIf(os.environ.get("USAGE_OFFLINE_ONLY"),"Rex config checks run separately")
    def test_remote_session(self):
        shutil.copyfile(ROOT/"agent_usage.lua",self.home/"usage.lua")
        self.check_config(self.home,'''
local run,request
rex.action=function(action) run=action.run end
local usage=require("usage")
usage.snapshots={"~/local.json"}
usage.sources={auto=false}
usage.peers={"Studio"}
local ctx={server="Studio",session_id="session:remote",block_id="block:target"}
local entry={flavor="other.usage"}
rex.call=function(method,args)
  if method=="block_creator.list" then return {creators={{flavors={entry}}}} end
  assert(method=="client.action")
  request=args
  return {}
end
local ok,err=pcall(run,ctx)
assert(not ok and err:find("Install Usage") and not request)
entry.flavor="org.entwining.usage"
run(ctx)
assert(request.action=="usage" and request.session_id==ctx.session_id and request.block_id==ctx.block_id)
for key in pairs(request) do
  assert(key=="action" or key=="session_id" or key=="block_id")
end
local reads=0
rex.exec=setmetatable({login_path=function() return "/bin" end},{__call=function(_,cmd,opts)
  reads=reads+1
  local query=rex.json.decode(cmd[4])
  assert(query.refresh and query.sources.auto==false and not query.sources.go and not query.peers)
  assert(query.snapshots[1]=="~/local.json")
  return {ok=true,stdout='{"rows":[{"provider":"Codex"}]}'}
end})
local result=run({},{read_quotas={refresh=true,sources={auto=true,go=true},snapshots={"~/other.json"}}})
assert(reads==1 and result.rows[1].provider=="Codex")
usage.share=false
assert(run({},{read_quotas={share=true}}).rows[1].warning=="Sharing off" and reads==1)
''')

    @unittest.skipIf(os.environ.get("USAGE_OFFLINE_ONLY"),"Rex config checks run separately")
    def test_host_settings(self):
        for module in ("usage.lua","panel.lua"):
            shutil.copyfile(ROOT/"agent_usage.lua",self.home/module)
        self.check_config(self.home,'''
local run,options
rex.call=function(method) assert(method=="server.status") return {host_id="laptop"} end
rex.action=function(action) run=action.run end
rex.session={
  view=function() return {windows={{window_id="w",layers={}}},active_window_id="w",revision=1} end,
  new_layer=function(layer)
    options=rex.json.decode(rex.json.encode(layer.layout.block.options))
    return true
  end
}
local usage=require("usage")
local ctx={session_id="local"}
local function invalid(key,value)
  usage[key]=value
  local ok,err=pcall(run,ctx)
  assert(not ok and err:find("usage."..key,1,true) and not err:find("private"),tostring(err))
  usage[key]=nil
end
invalid("peers",{"Studio","Studio"})
invalid("peers",{" "})
invalid("peers",{"ssh://Studio"})
invalid("peers",{"Mac Mini",false})
invalid("peers",{{name="Studio",sources={auto=false}}})
invalid("peers",{[2]="Studio"})
invalid("share","false")
invalid("sources",{"codex"})
invalid("aliases",{Claude=true})
invalid("sources",{go="private"})
usage.sources={go=true,codex=false}
usage.snapshots={"~/local.json"}
usage.device="Studio"
usage.agy="Ultra"
usage.peers={"Mac Mini","Studio"}
run(ctx)
local panel={on={},options=options,every=function() end,after=function() end}
function panel:redraw()
  assert(not self.loading or not self.rows[1],"Fast replies should appear together")
end
rex.block_type=function() return panel end
rex.tui={style=function() return function(text) return text end end}
rex.after=function(_,fn) fn() end
local now=os.time()
os.time=function() return now end
local commands,starts,slowFirst={},0,false
rex.exec={login_path=function() return "" end,start=function(cmd)
  local host=cmd[1]=="python3" and "local" or cmd[4]
  commands[host]=cmd
  starts=starts+1
  local i=host=="local" and 1 or host=="Mac Mini" and 2 or 3
  local row={provider="Claude",key=i==2 and "personal" or "work",user="same",observed=i,
    meters={{group="",window="Week",left=i*10,observed=i,reset=0}}}
  if i==1 then
    table.insert(row.meters,{group="Fable",window="Week",left=60,observed=i,reset=0})
  elseif i==2 then
    table.insert(row.meters,{group="Sonnet",window="Week",left=40,observed=i,reset=0})
  end
  local slow=slowFirst and i==1
  return {running=function() return slow end,wait=function(_,timeout)
    if slow and timeout then slow=false return nil,"timeout" end
    return {ok=true,stdout=rex.json.encode({rows={row}})}
  end}
end}
require("panel")
panel:create()
assert(starts==3 and commands.Studio and commands["Mac Mini"])
local a=rex.json.decode(commands["local"][4])
assert(a.agy=="Ultra" and a.sources.go and a.sources.codex==false and a.snapshots[1]=="~/local.json")
local mini=commands["Mac Mini"]
assert(mini[1]=="rex" and rex.json.decode(mini[#mini]).refresh==false)
local work,personal=panel.rows[1],panel.rows[2]
assert(#panel.rows==2 and work.host=="Shared" and personal.host=="Mac Mini")
assert(work.meters[1].left==30 and work.meters[2].left==60)
assert(work.meters[1].source=="Studio" and work.meters[2].source~="Studio")
local function position(label,height)
  local column,line
  panel:draw{width=84,height=height or 19,print=function(_,x,y,text)
    if text==label then column,line=x,y end
  end}
  return assert(column,label),line
end
local hosts,quit=position("All hosts"),position("Q")
panel:key{key="tab"}
assert(#panel.rows==1 and panel.rows[1].meters[1].left==10)
panel.nextRead=0
panel:key{key="r"}
assert(starts==6 and #panel.rows==1)
assert(rex.json.decode(commands.Studio[#commands.Studio]).refresh==true)
panel:key{key="tab"}
panel:key{key="r"}
assert(position("All hosts")==hosts and position("Q")==quit)
local meters={}
for _,name in ipairs({"Premium","Standard","Flash"}) do
  table.insert(meters,{group=name,window="Week",left=80,observed=1,reset=0})
end
panel.hosts[1].rows={
  {provider="agy",note="CLI",user="id",meters=meters},
  {provider="Cursor",note="Magpie",observed=now,
    meters={{group="",window="Month",left=50,observed=now,reset=0}},
    extras={{label="Included",value="$12",expires=now+86400}}}
}
for i=1,3 do panel:key{key="tab"} end
position("Remaining",12)
panel:key{key="down"}
position("Flash",12)
assert(panel.selected==1)
panel:key{key="down"}
local _,month=position("Month",12)
local _,percent=position("50%",12)
assert(month==percent)
panel:key{key="right"}
local _,title=position("Cursor")
local _,source=position("Session · Studio · Magpie")
assert(title==source)
local expiry,updated=os.date("%m-%d %H:%M",now+86400),os.date("%m-%d %H:%M",now)
local x,y=position(expiry)
local updatedX,updatedY=position(updated)
assert(x+#expiry==position("Resets / Expires")+#"Resets / Expires")
assert(updatedX+#updated==position("Updated")+#"Updated" and updatedY==y)
panel:key{key="left"}
panel:key{key="down"}
assert(panel.selected==1)
panel.on.mouse(panel,{kind="wheel",dy=-1})
assert(panel.selected==1)
panel:key{key="up"}
assert(panel.selected==#panel.rows)
local function accounts(id,last)
  return {
    {provider="Codex",key=id,meters={meters[1]}},
    {provider="Claude",key="shared",meters={meters[1],meters[2]}},
    {provider="agy",user=id,meters={meters[1],last}},
  }
end
panel.hosts[1].rows=accounts("one",meters[2])
panel.hosts[2].rows=accounts("two",{group="Claude and GPT Models",window="Week",left=47,observed=1,reset=0})
panel.hosts[3]=nil
panel:key{key="tab"}
position("Premium")
panel:key{key="up"}
panel:key{key="tab"}
assert(panel.rows[panel.selected].user=="two")
position("Claude+GPT")
panel:key{key="tab"}
assert(panel.rows[panel.selected].id=="one")
local fetch
rex.after=function(_,fn) fetch=fn end
panel.nextRead=nil
now=now+29
panel:create()
assert(#panel.rows==2 and not fetch)
now=now+1
panel:create()
position("Previous reading")
panel:close()
fetch()
assert(starts==6)
now=now+270
panel:create()
assert(not panel.rows[1])
fetch()
options.session="different"
panel:create()
assert(not panel.rows[1])
local partial=false
function panel:redraw()
  if not self.loading then return end
  partial=true
  assert(self.rows[self.selected].host=="Mac Mini")
  assert(position("Q",13)==quit)
  self:key{key="right"}
end
slowFirst=true
fetch()
assert(partial and panel.detail and panel.rows[panel.selected].id=="personal")
panel:key{key="left"}
position("Sonnet",13)
''')

    @unittest.skipIf(os.environ.get("USAGE_OFFLINE_ONLY"),"Rex config checks run separately")
    def test_panel_arrivals(self):
        for name in ("codex","claude","agy"):
            client=fixture(name)
            if name=="agy":
                groups=client["usage"]["command"]["data"]["groups"]
                for label in ("Premium","Flash"):
                    groups.append(dict(name=label,buckets=groups[0]["buckets"]))
            self.install(name,client)
        codex,claude,agy = self.collect()
        self.install("codex",fixture("codex",OTHER,used=60))
        self.install("claude",fixture("claude",OTHER))
        other,work,_ = self.collect()
        replies = {"Local":[codex], "Mini":[claude], "Studio":[other,work], "Air":[agy]}
        shutil.copyfile(ROOT/"agent_usage.lua",self.home/"usage.lua")
        self.check_config(self.home,"local rows=rex.json.decode([==["+json.dumps(replies)+"]==])\n"+'''
local panel={on={},options={settings={device="Local",peers={"Mini","Studio","Air"}}},every=function() end}
rex.block_type=function() return panel end
rex.tui={style=function() return function(text) return text end end}
rex.after=function(_,fn) fn() end
local ready={Air=1,Studio=2,Mini=3,Local=4}
local frame=1
rex.exec={login_path=function() return "" end,start=function(cmd)
  local host=cmd[1]=="python3" and "Local" or cmd[4]
  local function pending() return frame<ready[host] end
  return {running=pending,wait=function()
    if pending() then return nil,"timeout" end
    return {ok=true,stdout=rex.json.encode({rows=rows[host]})}
  end}
end}
require("usage")
local function checkFrame(width,height)
  local agent,quota,selected,quit
  panel:draw{width=width,height=height,print=function(_,x,y,text)
    if text=="Agent" then agent=y end
    if text=="40%" then quota=y end
    if text==string.rep(" ",width-4) then selected=y end
    if text=="Q" then quit=y end
  end}
  assert(agent==4 and quit==height-1)
  if frame>=ready.Studio then
    assert(quota==(frame>=ready.Local and 7 or 6),"Studio Codex moved at frame "..frame)
    assert(selected==quota,"Start at the top, then follow the inspected account")
  end
end
function panel:redraw()
  for _,size in ipairs({{84,19},{64,14},{38,12}}) do checkFrame(size[1],size[2]) end
  if frame==ready.Studio then
    panel:key{key="right"}
    panel:key{key="left"}
  end
  frame=frame+1
end
panel:create()
assert(frame>ready.Local)
function panel:redraw() end
local function bottom()
  local flash
  panel:draw{width=84,height=12,print=function(_,x,y,text)
    if text=="Flash" then flash=y end
  end}
  assert(flash==7,"Lost the last model after scrolling")
end
panel:key{key="up"}
panel:key{key="up"}
bottom()
panel.nextRead=0
panel:key{key="r"}
bottom()
''')

    @unittest.skipIf(os.environ.get("USAGE_OFFLINE_ONLY"),"Rex config checks run separately")
    def test_device_selection(self):
        shutil.copyfile(ROOT/"agent_usage.lua",self.home/"agent_usage.lua")
        directory = PLUGIN.split("local directory = [=[")[1].split("]=]")[0]
        self.check_config(self.home,"local function directory()\n"+directory+'''
end
local panel={on={},options={id="home",instance="here",settings={}},
  every=function() end,redraw=function() end}
rex.block_type=function() return panel end
local bold={}
rex.tui={style=function(style) return function(text)
  if style.bold then bold[text]=true end
  return text
end end}
rex.after=function(_,fn) fn() end
local routes={hash="1",hosts={
  {id="a",label="Desk"}, {id="b",label="Alias"}, {id="c",label="Mini",host_id="mini"},
  {id="d",label="Other"}, {id="e",label="Self",host_id="home"},
  {id="f",label="Pair",endpoints={"pair://elsewhere"}}, {label="No ID"},
}}
local stored,unavailable
rex.fs={home_dir=function() return "/home" end,mkdir=function() return true end,
  exists=function(path) return path=="/System/Library" or stored~=nil end,read=function() return stored end,
  write=function(_,value) stored=value return true end}
rex.call=function(method)
  if method=="server.status" then return {host_id="home",instance_id="here"} end
  assert(method=="hosts.list")
  return routes
end
local function response(data) return {ok=true,stdout=rex.json.encode(data)} end
local ids={Desk="desk",Alias="desk",Mini="mini"}
local reads,checks={},{}
rex.exec=setmetatable({login_path=function() return "" end,start=function(cmd)
  local name=cmd[1]=="python3" and "home" or cmd[4]
  assert(name~="Other","Contacted an unrelated Mac")
  local data
  if name~="home" and cmd[#cmd-1]~="--args" then
    checks[name]=(checks[name] or 0)+1
    data={id=ids[name]}
  else
    local id=name=="home" and "home" or rex.json.decode(cmd[#cmd]).id
    assert(id and (id=="home" or ids[name]==id))
    reads[id]=(reads[id] or 0)+1
    local m={group="",window="Week",left=reads[id],observed=reads[id],reset=0}
    data={rows={{provider="agy",localId="same",meters={m}}}}
  end
  return {running=function() return false end,wait=function() return response(data) end}
end},{__call=function(_,cmd)
  if cmd[1]=="/usr/sbin/scutil" then return {ok=true,stdout="My’s Laptop"} end
  if unavailable then return {ok=false,timed_out=true} end
  rex.args=rex.json.decode(cmd[#cmd])
  return response(directory())
end})
require("agent_usage")
local function keys(...)
  for _,key in ipairs({...}) do panel:key{key=key} end
end
local function click(label)
  local point
  panel:draw{width=84,height=19,print=function(_,x,y,text)
    if text==label then point={x=x,y=y,kind="press",button="left"} end
  end}
  panel.on.mouse(panel,assert(point))
end
local function footer(width)
  local x={}
  panel:draw{width=width,height=19,print=function(_,col,row,text)
    if row==18 then x[text]=col end
  end}
  return x
end
panel:create()
assert(#panel.hosts==1 and panel.hosts[1].name=="Laptop" and reads.home==1)
click("Devices")
local before=footer(84)
assert(bold.D and bold.Space and bold.A and bold.Enter and bold.Esc)
click("Select all")
local after=footer(82)
assert(panel.devices[4].checked and after.Space==before.Space and after.A==before.A)
assert(after.Esc==before.Esc-2 and after.Enter==before.Enter-2)
click("Clear all")
assert(not panel.devices[4].checked)
panel.on.mouse(panel,{kind="wheel",dy=-1})
assert(panel.picker.index==1)
keys("up","pagedown")
assert(panel.picker.index==4)
keys("pageup")
assert(panel.picker.index==1)
click("Desk")
assert(panel.devices[1].checked)
click("Cancel")
assert(not panel.picker and not stored and not next(checks))
keys("d","space")
routes.hash="2"
keys("enter")
assert(not stored and not next(checks))
keys("esc","d","a","up","space","enter")
assert(#panel.hosts==3 and reads.desk==1 and reads.mini==1 and reads.home==1)
assert(#panel.rows==3 and checks.Desk==1 and checks.Mini==1)
keys("tab","tab","tab","right")
assert(panel.rows[panel.selected].host=="Mini")
panel.nextRead=0
keys("r")
assert(panel.detail and panel.rows[panel.selected].host=="Mini")
assert(reads.home==2 and reads.desk==2 and reads.mini==2 and checks.Mini==1)
routes.hosts[1].label="Renamed"
ids.Renamed="desk"
panel:create()
assert(panel.hosts[2].name=="Renamed" and reads.desk==2 and reads.home==2)
routes.hosts[1].id="replacement"
routes.hosts[2].host_id="replacement"
panel:create()
assert(#panel.rows==2 and panel.rows[2].host=="Mini" and reads.mini==2)
ids.Renamed="home"
keys("d","space","enter")
assert(panel.picker and reads.home==2 and reads.desk==2)
ids.Renamed=nil
keys("enter")
assert(panel.picker and reads.desk==2)
keys("esc","d","down","down","space","enter")
assert(#panel.hosts==1)
panel:create()
assert(#panel.rows==1 and reads.home==2)

-- Another session saves a selection while this picker is open.
keys("d","down","down","space")
stored=rex.json.encode({revision=7,c="mini"})
keys("enter")
assert(panel.picker and rex.json.decode(stored).revision==7)
keys("esc","d")
assert(panel.devices[3].checked)
keys("left")
assert(not panel.picker and #panel.hosts==1 and #panel.rows==1)
panel:create()
assert(#panel.hosts==2 and #panel.rows==2 and reads.mini==3)

ids.Mini="studio"
keys("d","down","down","space","space","enter")
assert(panel.picker and panel.devices[3].problem=="changed" and not reads.studio)
keys("esc")
routes.hosts[3].host_id=nil
keys("d","down","down","space","space","enter")
assert(not panel.picker and reads.studio==1 and rex.json.decode(stored).c=="studio")

unavailable=true
panel.nextRead=0
keys("r")
assert(panel.unavailable and #panel.rows==1 and reads.studio==1)
unavailable=false
keys("d","esc")
assert(not panel.unavailable and #panel.rows==2 and panel.hosts[2].id=="studio")

local pending
rex.after=function(_,fn) pending=fn end
unavailable=true
panel.nextRead=0
keys("r")
unavailable=false
keys("d","esc")
pending()
pending()
assert(panel.hosts[2].id=="studio" and reads.studio==3)

panel.nextRead=0
keys("r","d","down","down","space","enter")
assert(panel.picker.busy)
keys("esc")
pending()
assert(not panel.picker and #panel.rows==2 and rex.json.decode(stored).revision==8)
''')

    @unittest.skipIf(os.environ.get("USAGE_OFFLINE_ONLY"),"Rex layout checks run separately")
    def test_layouts(self):
        clone = self.home/"clone"
        shutil.copytree(ROOT,clone/"rex-plugins",symlinks=True,
                        ignore=shutil.ignore_patterns(".git",".claude",".codex",".pi"))
        result = self.check_config(clone,'''require("rex-plugins.confirm_close")
require("rex-plugins.quote_selection")
require("rex-plugins.agent_usage")
''')
        self.assertEqual([a["name"] for a in result["actions"]],
                         ["confirm_close","confirm_close_tab","quote_selection","usage"])
        self.assertFalse(result["bindings"])
        for first,second in (("usage","agent_usage"),("agent_usage","usage")):
            result = self.check_config(clone,f'assert(require("rex-plugins.{first}")==require("rex-plugins.{second}"))')
            self.assertEqual([a["name"] for a in result["actions"]],["usage"])
        for module in ("agent_usage","usage"):
            layout = self.home/module
            layout.mkdir()
            source = ROOT/(module+".lua")
            self.assertFalse(source.is_symlink(), "GitHub raw downloads contain only the link target")
            self.assertTrue(source.read_bytes()==(ROOT/"agent_usage.lua").read_bytes(),
                            "Copy agent_usage.lua to usage.lua for existing download URLs")
            shutil.copyfile(source,layout/source.name)
            result = self.check_config(layout,f'require("{module}")\n')
            self.assertEqual([a["name"] for a in result["actions"]],["usage"])
            self.assertFalse(result["bindings"])

if __name__=="__main__":
    unittest.main()
