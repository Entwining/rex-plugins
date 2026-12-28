from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


class RexUsage(unittest.TestCase):
    def server(self, home, config, *, profile=None):
        socket = home/("Library/Application Support/rex/server.sock" if sys.platform=="darwin"
                       else ".local/state/rex/run/server.sock")
        socket.parent.mkdir(parents=True)
        endpoint = socket.as_uri().replace("file://","unix://")
        shutil.copyfile(Path(__file__).resolve().parents[1]/"agent_usage.lua",home/"agent_usage.lua")
        (home/"init.lua").write_text('local usage=require("agent_usage")\nusage.sources={auto=false}\n'
                                     'usage.snapshots={"~/sample.json"}\n'+config)
        binary = shutil.which("rex")
        self.assertIsNotNone(binary,"Install the Rex CLI to run this test")
        path = str(Path(binary).parent)+os.pathsep+os.defpath
        env = dict(HOME=str(profile or home),TMPDIR=str(home),PATH=path,SHELL="/bin/sh")
        server = subprocess.Popen([binary,"server","run","--log-level","warn","--listen",endpoint,"--restore=false",
                                   "--config",str(home/"init.lua"),"--state-dir",str(home/"state")],
                                  cwd=home,env=env,stdout=subprocess.DEVNULL)

        def stop():
            server.terminate()
            try:
                server.wait(timeout=10)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()

        self.addCleanup(stop)

        def rex(*args):
            return subprocess.check_output([binary,"--autostart=false","-S",endpoint,*args],
                                           cwd=home,env=env,timeout=10,text=True)

        def wait_for(read,ready=bool):
            deadline = time.monotonic()+10
            while time.monotonic()<deadline:
                self.assertIsNone(server.poll())
                value = read()
                if ready(value):
                    return value
                time.sleep(.05)
            self.fail(f"{read.__name__} timed out. Last result was {value!r}")

        wait_for(socket.is_socket)
        self.assertEqual(json.loads(rex("server","status","--json"))["pid"],server.pid)
        return rex,endpoint,wait_for

    def setUp(self):
        # Rex plugin sockets can exceed the macOS path limit under $TMPDIR.
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.data = self.home/"panel/sample.json"

    def start(self, sample, config=""):
        self.rex,_,self.wait_for = self.server(self.home/"panel",'usage.device="Laptop"\n'+config)
        self.data.write_text(json.dumps(sample))
        self.session = self.rex("new","Usage","--shell=none","--","/bin/sleep","120").strip()
        self.show()

    def panels(self):
        blocks = json.loads(self.rex("block","ls","-s",self.session,"--json"))["blocks"]
        return [b["block_id"] for b in blocks if b["flavor"]=="org.entwining.agent_usage"]

    def show(self):
        self.rex("do","-s",self.session,"--origin","palette","agent_usage")
        self.panel, = self.wait_for(self.panels)
        self.resize(84,19)

    def resize(self, columns, rows):
        size = json.dumps(dict(columns=columns,rows=rows))
        self.rex("block","call","-s",self.session,"-b",self.panel,"resize",size)

    def key(self, name):
        self.rex("send-key","-s",self.session,"-b",self.panel,"--action","press",name)

    def screen(self):
        return self.rex("capture","-s",self.session,"-b",self.panel,"--trim")

    def test_other_server_with_the_same_host_label(self):
        profile = self.home/"panel"
        self.server(profile,'rex.host{label="Studio",endpoint="unix:///default-peer"}')
        self.rex,_,self.wait_for = self.server(self.home/"other",
            'rex.host{label="Studio",endpoint="unix:///other-peer"}',profile=profile)
        self.data.write_text("[]")
        self.session = self.rex("new","Other","--shell=none","--","/bin/sleep","120").strip()
        self.show()
        self.wait_for(self.screen,lambda text: "Devices need the default server" in text)
        self.key("d")
        self.assertNotIn("Studio",self.screen())

    def test_size_follows_the_tab(self):
        self.rex,_,self.wait_for = self.server(self.home/"panel","")
        self.data.write_text("[]")

        def bounds(columns, rows, *splits, zoom=False):
            created = json.loads(self.rex("new","Size","--json","--shell=none","--","/bin/sleep","120"))
            self.session = created["session_id"]
            pane, = created["initial_windows"][0]["block_ids"]
            for side in splits:
                self.rex("split","-s",self.session,"-b",pane,"--split="+side,"--focus=false","--","/bin/sleep","120")
            if zoom:
                self.rex("zoom","-s",self.session,pane,"--on")
            self.rex("block","call","-s",self.session,"-b",pane,"resize",json.dumps(dict(columns=columns,rows=rows)))
            self.show()
            view = json.loads(self.rex("api","call","-s",self.session,"session.view"))
            return [round(value,3) for value in view["windows"][0]["layers"][-1]["bounds"]]

        whole = bounds(220,56)
        self.assertEqual(whole,[.3,.312,.4,.375])
        self.assertEqual(bounds(110,56,"right"),whole)
        self.assertEqual(bounds(220,28,"below"),whole)
        self.assertEqual(bounds(55,28,"right","below","right"),whole)
        self.assertEqual(bounds(220,56,"right",zoom=True),whole)

    def test_simultaneous_saves(self):
        config = ""
        for name in ("Desk","Studio"):
            _,address,_ = self.server(self.home/name,"")
            config += f'rex.host{{label="{name}",endpoint="{address}"}}\n'
        self.start([],config)
        self.key("d")
        self.wait_for(self.screen,lambda text: "[ ] Studio" in text)
        self.key("a")
        self.key("enter")
        self.wait_for(self.screen,lambda text: "Q Close" in text and "Studio" in text)

        other = RexUsage()
        other.rex,other.wait_for = self.rex,self.wait_for
        other.session = self.rex("new","Other","--shell=none","--","/bin/sleep","120").strip()
        other.show()
        for panel in (self,other):
            panel.key("d")
            panel.wait_for(panel.screen,lambda text: "[x] Studio" in text and "[x] Desk" in text)
        self.key("space")
        other.key("down")
        other.key("space")

        def save(panel):
            panel.key("enter")
            text = panel.wait_for(panel.screen,lambda s: "Q Close" in s or "Not saved" in s or "Devices changed" in s)
            return "Q Close" in text

        with ThreadPoolExecutor(max_workers=2) as pool:
            saved = list(pool.map(save,(self,other)))
        self.assertEqual(sum(saved),1)
        loser = other if saved[0] else self
        loser.key("esc")
        loser.wait_for(loser.screen,lambda text: "Q Close" in text)
        loser.key("d")
        picker = loser.wait_for(loser.screen,lambda text: "[ ]" in text)
        self.assertIn("[x] Studio" if saved[0] else "[x] Desk",picker)

    def test_model_groups(self):
        now = int(time.time())
        observed = now-7200

        def account(user,short,week):
            return dict(kind="subscription",provider="agy",user=user+"@example.test",readAt=observed,windows=[
                dict(pool="Gemini",name="5h",remaining=short,resetsAt=now+3600),
                dict(pool="Gemini",name="Week",remaining=week,resetsAt=now+86400),
                dict(pool="Claude and GPT Models",name="5h",remaining=100),
                dict(pool="Claude and GPT Models",name="Week",remaining=100)])

        def hint(window,percent):
            text = self.wait_for(self.screen,lambda text: percent+"% left" in text)
            line = next(line for line in text.splitlines() if "% left" in line)
            self.assertEqual(line.split()[:7],["Gemini","·",window,"·",percent+"%","left","Resets"])
            return line.index("%"),line.index("Resets")

        self.start([account("casey",100,100),account("alex",100,65),account("blair",15,44)])
        columns = hint("5h","100")
        self.key("down")
        self.assertEqual(hint("Week","65"),columns)
        self.key("down")
        self.assertEqual(hint("5h","15"),columns)
        self.key("right")
        detail = self.wait_for(self.screen,lambda text: "Back" in text)
        self.assertRegex(detail,r"Week +44%[^\n]*\n +─+\n +Claude \+ GPT")
        self.assertEqual(detail.count(time.strftime("%m-%d %H:%M",time.localtime(observed))),2)
        self.resize(38,12)
        self.wait_for(self.screen,lambda text: "1/4" in text)
        self.key("pagedown")
        next_page = self.wait_for(self.screen,lambda text: "2/4" in text)
        self.assertIn("Gemini · Week",next_page)
        self.assertIn("2h ago",next_page)

    def test_reopen_and_refresh(self):
        peer,address,_ = self.server(self.home/"peer","")
        sample = dict(kind="subscription",provider="claude",user="demo@example.test",pin="work",
                      readAt="2026-01-01T00:00:00Z",windows=[dict(name="Week",remaining=74)])
        (self.home/"peer/sample.json").write_text(json.dumps(dict(sample,windows=[dict(name="Week",remaining=61)])))
        self.start(sample,f'rex.host{{label="Studio",endpoint="{address}"}}\n')
        wait_for,screen,key = self.wait_for,self.screen,self.key

        def reading(value):
            text = wait_for(screen,lambda text: "─"*80 in text and value in text)
            return next(line for line in text.splitlines() if value in line)

        def layout(text):
            lines = text.splitlines()
            divider = next(i for i,line in enumerate(lines) if "─"*80 in line)
            footer = lines[-1]
            return divider,len(lines),footer.index("R " if "Q Close" in footer else "Enter "),len(footer)

        overview = reading("74%")
        self.assertRegex(overview, r"^ +Claude +de•• +Laptop +— +74%")
        baseline = layout(screen())
        key("right")
        detail = wait_for(screen,lambda text: "Back" in text)
        self.assertRegex(detail, r"(?m)^ +Claude +Laptop · Magpie")
        self.assertEqual(layout(detail),baseline)
        panel = self.panel
        self.show()
        self.assertEqual(self.panel,panel)
        self.assertIn("Back",screen())
        key("q")
        wait_for(self.panels,lambda ids: not ids)
        sample["windows"][0]["remaining"] = 29
        self.data.write_text(json.dumps(sample))
        self.show()
        self.assertEqual(reading("74%"),overview)
        key("r")
        self.assertEqual(reading("29%"),overview.replace("74%","29%"))
        self.assertNotIn("61%",screen())
        key("d")
        picker = wait_for(screen,lambda text: "[ ] Studio" in text)
        self.assertEqual(layout(picker),baseline)
        self.assertIn("Session on Laptop",picker)
        self.assertNotIn("Select all",picker)
        key("space")
        key("left")
        reading("29%")
        key("d")
        self.assertEqual(wait_for(screen,lambda text: "[ ] Studio" in text),picker)
        key("space")
        wait_for(screen,lambda text: "[x] Studio" in text)
        key("enter")
        self.assertIn("Studio",reading("61%"))
        self.assertEqual(json.loads(peer("server","status","--json"))["session_count"],0)
        key("q")
        wait_for(self.panels,lambda ids: not ids)
        selection, = (self.home/"panel").rglob("agent-usage-*.json")
        saved = selection.read_bytes()
        selection.write_text("{")
        self.show()
        failed = wait_for(screen,lambda text: "D Retry" in text)
        self.assertIn("Session host only",failed)
        self.assertNotIn("61%",failed)
        selection.write_bytes(saved)
        key("d")
        wait_for(screen,lambda text: "[x] Studio" in text)
        key("esc")
        reading("61%")
        key("d")
        wait_for(screen,lambda text: "[x] Studio" in text)
        key("a")
        key("enter")
        reading("29%")
        self.assertNotIn("61%",screen())
        key("esc")
        wait_for(self.panels,lambda ids: not ids)


if __name__=="__main__":
    unittest.main()
