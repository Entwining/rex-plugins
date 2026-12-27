import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest


class RexUsage(unittest.TestCase):
    def test_reopen_and_refresh(self):
        # Rex plugin sockets can exceed the macOS path limit under $TMPDIR.
        tmp = tempfile.TemporaryDirectory(dir="/tmp")
        self.addCleanup(tmp.cleanup)
        home = Path(tmp.name)
        shutil.copyfile(Path(__file__).resolve().parents[1]/"usage.lua",home/"usage.lua")
        data = home/"sample.json"
        sample = dict(kind="subscription",provider="claude",user="demo@example.test",pin="work",
                      readAt="2026-01-01T00:00:00Z",windows=[dict(name="Week",remaining=74)])
        data.write_text(json.dumps(sample))
        config = home/"init.lua"
        config.write_text('local usage=require("usage")\nusage.sources={auto=false}\n'
                          'usage.snapshots={"~/sample.json"}\n')
        endpoint = f"unix://{home}/s"
        env = dict(HOME=str(home),TMPDIR=str(home),PATH=os.defpath,SHELL="/bin/sh")
        binary = shutil.which("rex")
        self.assertIsNotNone(binary,"Install the Rex CLI to run this test")
        server = subprocess.Popen([binary,"server","run","--log-level","warn","--listen",endpoint,"--restore=false",
                                   "--config",str(config),"--state-dir",str(home/"state")],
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

        wait_for((home/"s").is_socket)
        self.assertEqual(json.loads(rex("server","status","--json"))["pid"],server.pid)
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

        panel = show()
        overview = reading("74%")
        self.assertRegex(overview, r"^ +Claude +de•• +Local +— +74%")
        key("right")
        detail = wait_for(screen,lambda text: "Back" in text)
        self.assertRegex(detail, r"(?m)^ +Claude +Local · Magpie")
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
        key("esc")
        wait_for(panels,lambda ids: not ids)


if __name__=="__main__":
    unittest.main()
