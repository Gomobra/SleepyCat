import asyncio
import base64
import json
import os
import socket
import subprocess
import sys
import time
import urllib.request

__all__ = [
    "launch", "Browser", "Context", "Page", "Element",
    "launch_async", "AsyncBrowser", "AsyncContext", "AsyncPage", "AsyncElement",
]


def _free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def _find_executable(explicit=None):
    if explicit:
        return explicit
    env = os.environ.get("SLEEPYCAT_BIN")
    if env:
        return env
    name = "sleepycat.exe" if os.name == "nt" else "sleepycat"
    candidates = [
        os.path.join(os.getcwd(), "zig-out", "bin", name),
        os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "zig-out", "bin", name),
        name,
    ]
    for cand in candidates:
        if os.path.isfile(cand):
            return cand
    return name


class _WS:
    def __init__(self, host, port, timeout=30):
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        self.buf = bytearray()
        key = base64.b64encode(os.urandom(16)).decode()
        req = (
            "GET /devtools/browser/sleepycat-1 HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.sock.sendall(req.encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self._recv_some()
            if not chunk:
                raise ConnectionError("websocket closed during handshake")
            head += chunk
        first, _, rest = head.partition(b"\r\n\r\n")
        if b"101" not in first.split(b"\r\n")[0]:
            raise ConnectionError(f"websocket handshake failed: {first!r}")
        self.buf = bytearray(rest)

    def _recv_some(self):
        return self.sock.recv(65536)

    def _exact(self, n):
        while len(self.buf) < n:
            chunk = self._recv_some()
            if not chunk:
                raise ConnectionError("websocket closed")
            self.buf.extend(chunk)
        out = bytes(self.buf[:n])
        del self.buf[:n]
        return out

    def send_text(self, text):
        payload = text.encode()
        mask = os.urandom(4)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        header = bytearray([0x81])
        ln = len(payload)
        if ln < 126:
            header.append(0x80 | ln)
        elif ln < 65536:
            header.append(0x80 | 126)
            header.extend(ln.to_bytes(2, "big"))
        else:
            header.append(0x80 | 127)
            header.extend(ln.to_bytes(8, "big"))
        header.extend(mask)
        self.sock.sendall(bytes(header) + masked)

    def send_pong(self, payload):
        mask = os.urandom(4)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        header = bytearray([0x8A, 0x80 | len(payload)])
        header.extend(mask)
        self.sock.sendall(bytes(header) + masked)

    def recv_message(self, timeout=None):
        old = self.sock.gettimeout()
        if timeout is not None:
            self.sock.settimeout(timeout)
        try:
            fragments = bytearray()
            while True:
                b0 = self._exact(1)[0]
                b1 = self._exact(1)[0]
                fin = bool(b0 & 0x80)
                opcode = b0 & 0x0F
                ln = b1 & 0x7F
                if ln == 126:
                    ln = int.from_bytes(self._exact(2), "big")
                elif ln == 127:
                    ln = int.from_bytes(self._exact(8), "big")
                mask = self._exact(4) if b1 & 0x80 else b"\x00\x00\x00\x00"
                payload = bytearray(self._exact(ln)) if ln else bytearray()
                if b1 & 0x80:
                    for i in range(len(payload)):
                        payload[i] ^= mask[i % 4]
                if opcode == 9:
                    self.send_pong(bytes(payload))
                    continue
                if opcode == 8:
                    raise ConnectionError("websocket closed by server")
                fragments.extend(payload)
                if fin:
                    return bytes(fragments).decode("utf-8", "replace")
        finally:
            if timeout is not None:
                self.sock.settimeout(old)

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


class _CDP:
    def __init__(self, ws):
        self.ws = ws
        self.next_id = 1
        self.events = []
        self.event_handlers = []

    def call(self, method, params=None, session=None, timeout=30):
        mid = self.next_id
        self.next_id += 1
        msg = {"id": mid, "method": method, "params": params or {}}
        if session:
            msg["sessionId"] = session
        self.ws.send_text(json.dumps(msg))
        deadline = time.time() + timeout
        while True:
            remaining = deadline - time.time()
            if remaining <= 0:
                raise TimeoutError(f"CDP call timed out: {method}")
            raw = self.ws.recv_message(timeout=remaining)
            data = json.loads(raw)
            if data.get("id") == mid:
                if "error" in data:
                    raise RuntimeError(f"CDP {method} failed: {data['error']}")
                return data.get("result") or {}
            if "method" in data:
                self.events.append(data)
                for handler in list(self.event_handlers):
                    handler(data)

    def wait_event(self, method, timeout=30):
        for i, ev in enumerate(self.events):
            if ev.get("method") == method:
                return self.events.pop(i)
        deadline = time.time() + timeout
        while True:
            remaining = deadline - time.time()
            if remaining <= 0:
                raise TimeoutError(f"event timed out: {method}")
            raw = self.ws.recv_message(timeout=remaining)
            data = json.loads(raw)
            if "method" in data:
                if data["method"] == method:
                    return data
                self.events.append(data)


class Browser:
    def __init__(self, ws, proc=None, port=None):
        self._cdp = _CDP(ws)
        self._proc = proc
        self.port = port
        self._context = None

    def _attach(self):
        self._cdp.call("Browser.getVersion")
        self._cdp.call(
            "Target.setAutoAttach",
            {"autoAttach": True, "waitForDebuggerOnStart": True, "flatten": True},
        )
        self._cdp.call("Runtime.enable", session="sess-1")
        self._cdp.call("Page.enable", session="sess-1")
        self._cdp.call("Runtime.runIfWaitingForDebugger", session="sess-1")

    @classmethod
    def connect(cls, ws_url):
        if ws_url.startswith("http://") or ws_url.startswith("https://"):
            with urllib.request.urlopen(ws_url.rstrip("/") + "/json/version", timeout=10) as resp:
                info = json.loads(resp.read().decode())
            ws_url = info["webSocketDebuggerUrl"]
        rest = ws_url.split("://", 1)[-1]
        hostport = rest.split("/", 1)[0]
        host, _, port = hostport.partition(":")
        ws = _WS(host, int(port) if port else 9222)
        browser = cls(ws, proc=None, port=int(port) if port else 9222)
        browser._attach()
        return browser

    def new_context(self):
        if self._context is None:
            self._context = Context(self)
        return self._context

    def new_page(self):
        return self.new_context().new_page()

    def close(self):
        try:
            self._cdp.call("Browser.close", timeout=5)
        except Exception:
            pass
        try:
            self._cdp.ws.close()
        except Exception:
            pass
        if self._proc is not None:
            try:
                self._proc.wait(timeout=5)
            except Exception:
                self._proc.terminate()
                try:
                    self._proc.wait(timeout=5)
                except Exception:
                    self._proc.kill()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc, tb):
        self.close()
        return False


class Context:
    def __init__(self, browser):
        self.browser = browser
        self._page = None

    def new_page(self):
        if self._page is None:
            self.browser._cdp.call("Target.createTarget", {"url": "about:blank"})
            self._page = Page(self.browser)
            for ev in reversed(self.browser._cdp.events):
                if ev.get("method") == "Target.attachedToTarget":
                    sid = (ev.get("params") or {}).get("sessionId")
                    if sid:
                        self._page._session = sid
                    break
        return self._page

    def close(self):
        self.browser.close()


class Page:
    def __init__(self, browser):
        self.browser = browser
        self._cdp = browser._cdp
        self._session = "sess-1"
        self._url = "about:blank"

    def _call(self, method, params=None, timeout=30):
        return self._cdp.call(method, params or {}, session=self._session, timeout=timeout)

    def goto(self, url):
        self._call("Page.navigate", {"url": url}, timeout=60)
        self._cdp.wait_event("Page.loadEventFired", timeout=30)
        self._url = url
        return self

    def reload(self):
        self._call("Page.reload", {}, timeout=60)
        self._cdp.wait_event("Page.loadEventFired", timeout=30)
        return self

    @property
    def url(self):
        try:
            value = self.evaluate("location.href")
            if isinstance(value, str) and value:
                return value
        except Exception:
            pass
        return self._url

    def evaluate(self, expression):
        result = self._call(
            "Runtime.evaluate",
            {"expression": expression, "returnByValue": True, "awaitPromise": True},
            timeout=60,
        )
        if result.get("exceptionDetails"):
            details = result["exceptionDetails"]
            exc = details.get("exception") or {}
            raise RuntimeError(exc.get("description") or details.get("text") or "JS exception")
        inner = result.get("result") if isinstance(result, dict) else None
        if isinstance(inner, dict):
            return inner.get("value")
        return result.get("value") if isinstance(result, dict) else result

    def content(self):
        return self.evaluate("document.documentElement ? document.documentElement.outerHTML : ''")

    def title(self):
        return self.evaluate("document.title") or ""

    def query(self, selector):
        doc = self._call("DOM.getDocument", {"depth": 0})
        root_id = (doc.get("root") or {}).get("nodeId", 1)
        res = self._call("DOM.querySelector", {"nodeId": root_id, "selector": selector})
        node_id = res.get("nodeId", 0)
        if not node_id:
            return None
        return Element(self, selector, node_id)

    def query_all(self, selector):
        doc = self._call("DOM.getDocument", {"depth": 0})
        root_id = (doc.get("root") or {}).get("nodeId", 1)
        res = self._call("DOM.querySelectorAll", {"nodeId": root_id, "selector": selector})
        return [Element(self, selector, nid) for nid in res.get("nodeIds", []) if nid]

    def click(self, selector):
        found = self.evaluate(f"!!document.querySelector({json.dumps(selector)})")
        if not found:
            raise LookupError(f"no element matches {selector!r}")
        self.evaluate(f"document.querySelector({json.dumps(selector)}).click()")
        return self

    def type(self, selector, text):
        sel = json.dumps(selector)
        val = json.dumps(text)
        script = (
            f"(()=>{{const el=document.querySelector({sel}); if(!el) throw new Error('no element'); "
            f"el.focus(); el.value={val}; el.dispatchEvent(new Event('input',{{bubbles:true}})); "
            f"el.dispatchEvent(new Event('change',{{bubbles:true}}));}})()"
        )
        self.evaluate(script)
        return self

    fill = type

    def text(self, selector=None):
        if selector is None:
            return self.evaluate("document.body ? document.body.textContent : ''")
        return self.evaluate(f"(document.querySelector({json.dumps(selector)})||{{}}).textContent ?? null")

    def get_attribute(self, selector, name):
        return self.evaluate(
            f"(document.querySelector({json.dumps(selector)})||{{}}).getAttribute({json.dumps(name)}) ?? null"
        )

    def set_viewport(self, width, height):
        self._call(
            "Emulation.setDeviceMetricsOverride",
            {"width": width, "height": height, "deviceScaleFactor": 1, "mobile": False},
        )
        return self

    def set_user_agent(self, ua):
        self._call("Emulation.setUserAgentOverride", {"userAgent": ua})
        return self

    def add_init_script(self, source):
        self._call("Page.addScriptToEvaluateOnNewDocument", {"source": source})
        return self

    def cookies(self):
        res = self._call("Storage.getCookies", {})
        return res.get("cookies", [])

    def clear_cookies(self):
        self._call("Storage.clearCookies", {})
        return self

    def screenshot(self, path=None):
        result = self._call("Page.captureScreenshot", {"format": "png"}, timeout=60)
        data = result.get("data")
        if not data:
            raise RuntimeError("screenshot returned no data")
        raw = base64.b64decode(data)
        if path:
            with open(path, "wb") as f:
                f.write(raw)
        return raw

    def wait_for_timeout(self, ms):
        time.sleep(ms / 1000.0)

    def wait_for_load_state(self, timeout=30):
        self._cdp.wait_event("Page.loadEventFired", timeout=timeout if isinstance(timeout, (int, float)) else 30)


class Element:
    def __init__(self, page, selector, node_id=None):
        self.page = page
        self.selector = selector
        self.node_id = node_id

    def click(self):
        self.page.click(self.selector)
        return self

    def type(self, text):
        self.page.type(self.selector, text)
        return self

    fill = type

    def text(self):
        return self.page.text(self.selector)

    def get_attribute(self, name):
        return self.page.get_attribute(self.selector, name)

    def exists(self):
        return bool(self.page.evaluate(f"!!document.querySelector({json.dumps(self.selector)})"))


def launch(headless=True, profile=None, executable=None, port=None, backend=None):
    exe = _find_executable(executable)
    chosen_port = port or _free_port()
    if backend == "tui":
        argv = [exe, "tui", "about:blank", "--cdp-port", str(chosen_port)]
    elif backend == "headless":
        argv = [exe, "serve", "--port", str(chosen_port)]
    else:
        argv = [exe, "gui", "about:blank", "--cdp-port", str(chosen_port)]
    proc = subprocess.Popen(
        argv,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    deadline = time.time() + 15
    last_exc = None
    while time.time() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"sleepycat exited early with code {proc.returncode}")
        try:
            ws = _WS("127.0.0.1", chosen_port, timeout=5)
            browser = Browser(ws, proc=proc, port=chosen_port)
            browser._attach()
            if profile:
                ua = None
                if isinstance(profile, dict):
                    ua = profile.get("user_agent") or profile.get("userAgent")
                if ua:
                    browser.new_page().set_user_agent(ua)
            return browser
        except Exception as exc:
            last_exc = exc
            time.sleep(0.1)
    proc.terminate()
    raise RuntimeError(f"could not connect to sleepycat: {last_exc}")


def _ws_frame(opcode, payload):
    mask = os.urandom(4)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    header = bytearray([0x80 | opcode])
    ln = len(payload)
    if ln < 126:
        header.append(0x80 | ln)
    elif ln < 65536:
        header.append(0x80 | 126)
        header.extend(ln.to_bytes(2, "big"))
    else:
        header.append(0x80 | 127)
        header.extend(ln.to_bytes(8, "big"))
    header.extend(mask)
    return bytes(header) + masked


class _WSAsync:
    @classmethod
    async def open(cls, host, port, timeout=30):
        self = cls.__new__(cls)
        self.reader, self.writer = await asyncio.wait_for(
            asyncio.open_connection(host, port), timeout
        )
        key = base64.b64encode(os.urandom(16)).decode()
        req = (
            "GET /devtools/browser/sleepycat-1 HTTP/1.1\r\n"
            f"Host: {host}:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\n"
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )
        self.writer.write(req.encode())
        await self.writer.drain()
        head = await asyncio.wait_for(self.reader.readuntil(b"\r\n\r\n"), timeout)
        if b"101" not in head.split(b"\r\n")[0]:
            raise ConnectionError(f"websocket handshake failed: {head!r}")
        return self

    async def _exact(self, n, timeout):
        try:
            return await asyncio.wait_for(self.reader.readexactly(n), timeout)
        except asyncio.IncompleteReadError as exc:
            raise ConnectionError("websocket closed") from exc

    async def send_text(self, text):
        self.writer.write(_ws_frame(1, text.encode()))
        await self.writer.drain()

    async def send_pong(self, payload):
        self.writer.write(_ws_frame(0xA, payload))
        await self.writer.drain()

    async def recv_message(self, timeout=None):
        fragments = bytearray()
        while True:
            b0 = (await self._exact(1, timeout))[0]
            b1 = (await self._exact(1, timeout))[0]
            fin = bool(b0 & 0x80)
            opcode = b0 & 0x0F
            ln = b1 & 0x7F
            if ln == 126:
                ln = int.from_bytes(await self._exact(2, timeout), "big")
            elif ln == 127:
                ln = int.from_bytes(await self._exact(8, timeout), "big")
            mask = await self._exact(4, timeout) if b1 & 0x80 else b"\x00\x00\x00\x00"
            payload = bytearray(await self._exact(ln, timeout)) if ln else bytearray()
            if b1 & 0x80:
                for i in range(len(payload)):
                    payload[i] ^= mask[i % 4]
            if opcode == 9:
                await self.send_pong(bytes(payload))
                continue
            if opcode == 8:
                raise ConnectionError("websocket closed by server")
            fragments.extend(payload)
            if fin:
                return bytes(fragments).decode("utf-8", "replace")

    def close(self):
        try:
            self.writer.close()
        except Exception:
            pass


class _CDPAsync:
    def __init__(self, ws):
        self.ws = ws
        self.next_id = 1
        self.events = []
        self.event_handlers = []

    async def call(self, method, params=None, session=None, timeout=30):
        mid = self.next_id
        self.next_id += 1
        msg = {"id": mid, "method": method, "params": params or {}}
        if session:
            msg["sessionId"] = session
        await self.ws.send_text(json.dumps(msg))
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            remaining = deadline - loop.time()
            if remaining <= 0:
                raise TimeoutError(f"CDP call timed out: {method}")
            raw = await self.ws.recv_message(timeout=remaining)
            data = json.loads(raw)
            if data.get("id") == mid:
                if "error" in data:
                    raise RuntimeError(f"CDP {method} failed: {data['error']}")
                return data.get("result") or {}
            if "method" in data:
                self.events.append(data)
                for handler in list(self.event_handlers):
                    handler(data)

    async def wait_event(self, method, timeout=30):
        for i, ev in enumerate(self.events):
            if ev.get("method") == method:
                return self.events.pop(i)
        loop = asyncio.get_running_loop()
        deadline = loop.time() + timeout
        while True:
            remaining = deadline - loop.time()
            if remaining <= 0:
                raise TimeoutError(f"event timed out: {method}")
            raw = await self.ws.recv_message(timeout=remaining)
            data = json.loads(raw)
            if "method" in data:
                if data["method"] == method:
                    return data
                self.events.append(data)


class AsyncBrowser:
    def __init__(self, ws, proc=None, port=None):
        self._cdp = _CDPAsync(ws)
        self._proc = proc
        self.port = port
        self._context = None

    async def _attach(self):
        await self._cdp.call("Browser.getVersion")
        await self._cdp.call(
            "Target.setAutoAttach",
            {"autoAttach": True, "waitForDebuggerOnStart": True, "flatten": True},
        )
        await self._cdp.call("Runtime.enable", session="sess-1")
        await self._cdp.call("Page.enable", session="sess-1")
        await self._cdp.call("Runtime.runIfWaitingForDebugger", session="sess-1")

    @classmethod
    async def connect(cls, ws_url):
        if ws_url.startswith("http://") or ws_url.startswith("https://"):
            async def _fetch(u):
                return await asyncio.to_thread(urllib.request.urlopen, u, timeout=10)
            with await _fetch(ws_url.rstrip("/") + "/json/version") as resp:
                info = json.loads(resp.read().decode())
            ws_url = info["webSocketDebuggerUrl"]
        rest = ws_url.split("://", 1)[-1]
        hostport = rest.split("/", 1)[0]
        host, _, port = hostport.partition(":")
        ws = await _WSAsync.open(host, int(port) if port else 9222)
        browser = cls(ws, proc=None, port=int(port) if port else 9222)
        await browser._attach()
        return browser

    def new_context(self):
        if self._context is None:
            self._context = AsyncContext(self)
        return self._context

    async def new_page(self):
        return await self.new_context().new_page()

    async def close(self):
        try:
            await self._cdp.call("Browser.close", timeout=5)
        except Exception:
            pass
        try:
            self._cdp.ws.close()
        except Exception:
            pass
        if self._proc is not None:
            try:
                await asyncio.wait_for(asyncio.to_thread(self._proc.wait, 5), 6)
            except Exception:
                self._proc.terminate()
                try:
                    await asyncio.wait_for(asyncio.to_thread(self._proc.wait, 5), 6)
                except Exception:
                    self._proc.kill()

    async def __aenter__(self):
        return self

    async def __aexit__(self, exc_type, exc, tb):
        await self.close()
        return False


class AsyncContext:
    def __init__(self, browser):
        self.browser = browser
        self._page = None

    async def new_page(self):
        if self._page is None:
            await self.browser._cdp.call("Target.createTarget", {"url": "about:blank"})
            self._page = AsyncPage(self.browser)
            for ev in reversed(self.browser._cdp.events):
                if ev.get("method") == "Target.attachedToTarget":
                    sid = (ev.get("params") or {}).get("sessionId")
                    if sid:
                        self._page._session = sid
                    break
        return self._page

    async def close(self):
        await self.browser.close()


class AsyncPage:
    def __init__(self, browser):
        self.browser = browser
        self._cdp = browser._cdp
        self._session = "sess-1"
        self._url = "about:blank"

    async def _call(self, method, params=None, timeout=30):
        return await self._cdp.call(method, params or {}, session=self._session, timeout=timeout)

    async def goto(self, url):
        await self._call("Page.navigate", {"url": url}, timeout=60)
        await self._cdp.wait_event("Page.loadEventFired", timeout=30)
        self._url = url
        return self

    async def reload(self):
        await self._call("Page.reload", {}, timeout=60)
        await self._cdp.wait_event("Page.loadEventFired", timeout=30)
        return self

    @property
    def url(self):
        return self._url

    async def evaluate(self, expression):
        result = await self._call(
            "Runtime.evaluate",
            {"expression": expression, "returnByValue": True, "awaitPromise": True},
            timeout=60,
        )
        if result.get("exceptionDetails"):
            details = result["exceptionDetails"]
            exc = details.get("exception") or {}
            raise RuntimeError(exc.get("description") or details.get("text") or "JS exception")
        inner = result.get("result") if isinstance(result, dict) else None
        if isinstance(inner, dict):
            return inner.get("value")
        return result.get("value") if isinstance(result, dict) else result

    async def content(self):
        return await self.evaluate("document.documentElement ? document.documentElement.outerHTML : ''")

    async def title(self):
        return await self.evaluate("document.title") or ""

    async def query(self, selector):
        doc = await self._call("DOM.getDocument", {"depth": 0})
        root_id = (doc.get("root") or {}).get("nodeId", 1)
        res = await self._call("DOM.querySelector", {"nodeId": root_id, "selector": selector})
        node_id = res.get("nodeId", 0)
        if not node_id:
            return None
        return AsyncElement(self, selector, node_id)

    async def query_all(self, selector):
        doc = await self._call("DOM.getDocument", {"depth": 0})
        root_id = (doc.get("root") or {}).get("nodeId", 1)
        res = await self._call("DOM.querySelectorAll", {"nodeId": root_id, "selector": selector})
        return [AsyncElement(self, selector, nid) for nid in res.get("nodeIds", []) if nid]

    async def click(self, selector):
        found = await self.evaluate(f"!!document.querySelector({json.dumps(selector)})")
        if not found:
            raise LookupError(f"no element matches {selector!r}")
        await self.evaluate(f"document.querySelector({json.dumps(selector)}).click()")
        return self

    async def type(self, selector, text):
        sel = json.dumps(selector)
        val = json.dumps(text)
        script = (
            f"(()=>{{const el=document.querySelector({sel}); if(!el) throw new Error('no element'); "
            f"el.focus(); el.value={val}; el.dispatchEvent(new Event('input',{{bubbles:true}})); "
            f"el.dispatchEvent(new Event('change',{{bubbles:true}}));}})()"
        )
        await self.evaluate(script)
        return self

    fill = type

    async def text(self, selector=None):
        if selector is None:
            return await self.evaluate("document.body ? document.body.textContent : ''")
        return await self.evaluate(f"(document.querySelector({json.dumps(selector)})||{{}}).textContent ?? null")

    async def get_attribute(self, selector, name):
        return await self.evaluate(
            f"(document.querySelector({json.dumps(selector)})||{{}}).getAttribute({json.dumps(name)}) ?? null"
        )

    async def set_viewport(self, width, height):
        await self._call(
            "Emulation.setDeviceMetricsOverride",
            {"width": width, "height": height, "deviceScaleFactor": 1, "mobile": False},
        )
        return self

    async def set_user_agent(self, ua):
        await self._call("Emulation.setUserAgentOverride", {"userAgent": ua})
        return self

    async def add_init_script(self, source):
        await self._call("Page.addScriptToEvaluateOnNewDocument", {"source": source})
        return self

    async def cookies(self):
        res = await self._call("Storage.getCookies", {})
        return res.get("cookies", [])

    async def clear_cookies(self):
        await self._call("Storage.clearCookies", {})
        return self

    async def screenshot(self, path=None):
        result = await self._call("Page.captureScreenshot", {"format": "png"}, timeout=60)
        data = result.get("data")
        if not data:
            raise RuntimeError("screenshot returned no data")
        raw = base64.b64decode(data)
        if path:
            with open(path, "wb") as f:
                f.write(raw)
        return raw

    async def wait_for_timeout(self, ms):
        await asyncio.sleep(ms / 1000.0)

    async def wait_for_load_state(self, timeout=30):
        await self._cdp.wait_event("Page.loadEventFired", timeout=timeout if isinstance(timeout, (int, float)) else 30)


class AsyncElement:
    def __init__(self, page, selector, node_id=None):
        self.page = page
        self.selector = selector
        self.node_id = node_id

    async def click(self):
        await self.page.click(self.selector)
        return self

    async def type(self, text):
        await self.page.type(self.selector, text)
        return self

    fill = type

    async def text(self):
        return await self.page.text(self.selector)

    async def get_attribute(self, name):
        return await self.page.get_attribute(self.selector, name)

    async def exists(self):
        return bool(await self.page.evaluate(f"!!document.querySelector({json.dumps(self.selector)})"))


async def launch_async(headless=True, profile=None, executable=None, port=None):
    exe = _find_executable(executable)
    chosen_port = port or _free_port()
    argv = (
        [exe, "serve", "--port", str(chosen_port)]
        if headless
        else [exe, "gui", "about:blank", "--cdp-port", str(chosen_port)]
    )
    proc = subprocess.Popen(
        argv,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    loop = asyncio.get_running_loop()
    deadline = loop.time() + 15
    last_exc = None
    while loop.time() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"sleepycat exited early with code {proc.returncode}")
        try:
            ws = await _WSAsync.open("127.0.0.1", chosen_port, timeout=5)
            browser = AsyncBrowser(ws, proc=proc, port=chosen_port)
            await browser._attach()
            if profile:
                ua = None
                if isinstance(profile, dict):
                    ua = profile.get("user_agent") or profile.get("userAgent")
                if ua:
                    await (await browser.new_page()).set_user_agent(ua)
            return browser
        except Exception as exc:
            last_exc = exc
            await asyncio.sleep(0.1)
    proc.terminate()
    raise RuntimeError(f"could not connect to sleepycat: {last_exc}")
