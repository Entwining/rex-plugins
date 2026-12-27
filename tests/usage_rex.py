import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest


class RexUsage(unittest.TestCase):
    def server(self, home, config):
        socket = home/"Library/Application Support/rex/server.sock"
        socket.parent.mkdir(parents=True)
        endpoint = socket.as_uri().replace("file://","unix://")
        shutil.copyfile(Path(__file__).resolve().parents[1]/"agent_usage.lua",home/"agent_usage.lua")
        (home/"init.lua").write_text('local usage=require("agent_usage")\nusage.sources={auto=false}\n'
                                     'usage.snapshots={"~/sample.json"}\n'+config)
        binary = shutil.which("rex")
        self.assertIsNotNone(binary,"Install the Rex CLI to run this test")
        path = str(Path(binary).parent)+os.pathsep+os.defpath
        env = dict(HOME=str(home),TMPDIR=str(home),PATH=path,SHELL="/bin/sh")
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

    def test_reopen_and_refresh(self):
        # Rex plugin sockets can exceed the macOS path limit under $TMPDIR.
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name)
        peer,address,_ = self.server(home/"peer","")
        rex,_,wait_for = self.server(home/"panel",
            f'usage.device="Laptop"\nrex.host{{label="Studio",endpoint="{address}"}}\n')
        sample = dict(kind="subscription",provider="claude",user="demo@example.test",pin="work",
                      readAt="2026-01-01T00:00:00Z",windows=[dict(name="Week",remaining=74)])
        data = home/"panel/sample.json"
        data.write_text(json.dumps(sample))
        (home/"peer/sample.json").write_text(json.dumps(dict(sample,windows=[dict(name="Week",remaining=61)])))
        session = rex("new","Usage","--shell=none","--","/bin/sleep","120").strip()

        def panels():
            blocks = json.loads(rex("block","ls","-s",session,"--json"))["blocks"]
            return [b["block_id"] for b in blocks if b["flavor"]=="org.entwining.usage"]

        def show():
            rex("do","-s",session,"--origin","palette","usage")
            panel, = wait_for(panels)
            rex("block","call","-s",session,"-b",panel,"resize",'{"columns":84,"rows":19}')
            return panel

        def key(name):
            rex("send-key","-s",session,"-b",panel,"--action","press",name)

        def screen():
            return rex("capture","-s",session,"-b",panel,"--trim")

        def reading(value):
            text = wait_for(screen,lambda text: "─"*80 in text and value in text)
            return next(line for line in text.splitlines() if value in line)

        def layout(text):
            lines = text.splitlines()
            divider = next(i for i,line in enumerate(lines) if "─"*80 in line)
            footer = lines[-1]
            return divider,len(lines),footer.index("R " if "Q Close" in footer else "Enter "),len(footer)

        panel = show()
        overview = reading("74%")
        self.assertRegex(overview, r"^ +Claude +de•• +Laptop +— +74%")
        baseline = layout(screen())
        key("right")
        detail = wait_for(screen,lambda text: "Back" in text)
        self.assertRegex(detail, r"(?m)^ +Claude +Laptop · Magpie")
        self.assertEqual(layout(detail),baseline)
        self.assertEqual(show(),panel)
        self.assertIn("Back",screen())
        key("q")
        wait_for(panels,lambda ids: not ids)
        sample["windows"][0]["remaining"] = 29
        data.write_text(json.dumps(sample))
        panel = show()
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
        wait_for(panels,lambda ids: not ids)
        panel = show()
        reading("61%")
        key("d")
        wait_for(screen,lambda text: "[x] Studio" in text)
        key("a")
        key("enter")
        reading("29%")
        self.assertNotIn("61%",screen())
        key("esc")
        wait_for(panels,lambda ids: not ids)


if __name__=="__main__":
    unittest.main()
