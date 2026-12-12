# Sleepycat

Browser headless dari nol: core Zig (parser HTML WHATWG, JS engine sendiri, regex engine sendiri) + SDK Python via CDP subset atas WebSocket. Target: Termux/Android aarch64, Linux, Windows.

## Build

Butuh Zig **0.17.1** (terpin di `build.zig.zon`).

```sh
zig build
zig build test
./zig-out/bin/sleepycat eval "1+2"
./zig-out/bin/sleepycat fetch https://example.com
./zig-out/bin/sleepycat serve --port 9222
```

Cross-compile:

```sh
zig build -Dtarget=x86_64-linux-gnu -Doptimize=ReleaseFast
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseFast   # statis, jalan di Termux tanpa NDK
zig build -Dtarget=aarch64-linux-android                        # butuh sysroot NDK (libc bionic tidak dibundel Zig)
```

## Python SDK

```python
from sleepycat import launch

with launch() as browser:
    page = browser.new_page()
    page.goto("https://example.com")
    print(page.title())
    page.click("#btn")
    page.type("#name", "bob")
    print(page.evaluate("document.body.innerHTML"))
    el = page.query("#app")
    print(el.text() if el else None)
```

`launch(executable=..., port=...)`, `Browser.connect("http://127.0.0.1:9222")` untuk CDP endpoint yang sudah jalan (Playwright `connectOverCDP` memakai jalur `/json/version` yang sama). Binary dicari dari argumen `executable`, env `SLEEPYCAT_BIN`, atau `zig-out/bin/sleepycat(.exe)`.

## Fingerprint profile (honest-device)

Sleepycat adalah browser sendiri, bukan Chromium: UA memakai token `Sleepycat/0.1.0` per platform (`Win32`/`Linux x86_64`/`Linux aarch64` Android/`MacIntel`), tanpa header `Sec-CH-UA` dan tanpa `navigator.userAgentData`. Screen/touch/cores mengikuti device asli. Override lewat env:

- `SLEEPYCAT_ANDROID_VERSION` — default `14`
- `SLEEPYCAT_DEVICE_MODEL` — default `Pixel 8` di Android

## Termux

```sh
# dari PC/CI:
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseFast
# di HP (Termux dari F-Droid):
sh install.sh        # salin zig-out/bin/sleepycat ke $PREFIX/bin, atau set SLEEPYCAT_URL ke tarball release
sleepycat eval "1+1"
```

## Test

```sh
zig build test
python tests/smoke.py
```

## Status

Sudah jalan: fetch HTTP/1.1 dan HTTP/2 di atas TLS fork sendiri (`src/vendor/crypto/tls/Client.zig`, ClientHello terparameterisasi profil Sleepycat + ALPN; JA4 hidup terverifikasi konsisten `t13d0607h1_482d49a5d1a3_…` di h1 dan `t13d67h2_482d49a5d1a3_…` di h2), redirect, cookie jar, gzip/deflate/zstd, parser HTML/DOM + serializer + `querySelector`, JS engine sendiri (parser, interpreter, closure, class, Promise/microtask, DOM binding, fetch/XHR, storage, timer), CDP subset (`Browser.getVersion`, `Target.*` flattened auto-attach, `Page.navigate`, `Runtime.evaluate/callFunctionOn/getProperties`, `DOM.getDocument/querySelector*`, `Input.*`, `Emulation.*`, `Storage.*` cookies), SDK Python sync, screenshot backend belum ada. Interop terverifikasi: Playwright `connectOverCDP` tembus handshake + `newPage` + `goto` (locator berbasis utility-binding masih pending), Puppeteer `connect`/`newPage`/`goto`/`title`/`evaluate` jalan ($eval helper berbasis utility-world masih pending).

Belum: brotli decode (tidak diiklankan di Accept-Encoding), renderer/layout/visual + display backend (Termux:X11/GUI, window desktop), WebAssembly, Web Workers, JIT, proxy.

Catatan peluncuran: target ukuran biner headless PRD (<15 MB) — ReleaseFast saat ini ~15 MB; cold-start dan memori di HP belum terukur di device nyata.
