import json
import sys
import threading
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from sleepycat import launch

HTML = """<!doctype html><title>smoke</title>
<div id=app>hello</div>
<button id=btn>go</button><div id=out></div>
<input id=name>
<script>
document.getElementById('btn').addEventListener('click',()=>{document.getElementById('out').textContent='clicked'});
fetch('/api').then(r=>r.json()).then(j=>{document.getElementById('app').dataset.api=String(j.n)});
localStorage.setItem('marker','yes');
document.title='smoke-ready';
</script>
"""


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/api":
            body = b'{"ok":true,"n":42}'
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        body = HTML.encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Set-Cookie", "sid=abc123; Path=/")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base = f"http://127.0.0.1:{server.server_address[1]}"
    exe_name = "sleepycat.exe" if sys.platform.startswith("win") else "sleepycat"
    exe = str(Path(__file__).resolve().parent.parent / "zig-out" / "bin" / exe_name)
    browser = launch(executable=exe)
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{browser.port}/json/version", timeout=10) as resp:
            info = json.loads(resp.read().decode())
        assert info["Browser"] == "Sleepycat/0.1.0", info
        assert info["webSocketDebuggerUrl"].startswith("ws://"), info
        page = browser.new_page()
        page.goto(base + "/")
        assert page.title() == "smoke-ready", page.title()
        el = page.query("#app")
        assert el is not None and el.text() == "hello", el
        assert page.evaluate("document.getElementById('app').dataset.api") == "42"
        page.click("#btn")
        assert page.text("#out") == "clicked", page.text("#out")
        page.type("#name", "bob")
        assert page.evaluate("document.getElementById('name').value") == "bob"
        assert page.evaluate("localStorage.getItem('marker')") == "yes"
        ua = page.evaluate("navigator.userAgent")
        assert "Sleepycat/" in ua and "Chrome/" not in ua, ua
        assert page.evaluate("navigator.vendor") == ""
        names = [c.get("name") for c in page.cookies()]
        assert "sid" in names, names
        page.goto(base + "/")
        assert page.evaluate("localStorage.getItem('marker')") == "yes"
        shot = page.screenshot()
        assert shot[:8] == b"\x89PNG\r\n\x1a\n", shot[:8]
        assert len(shot) > 1000, len(shot)
        print("SMOKE OK")
        print("UA:", ua)
    finally:
        browser.close()
        server.shutdown()


if __name__ == "__main__":
    main()
