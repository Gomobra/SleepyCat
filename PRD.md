# PRD: Sleepycat, Browser Headless & Non-Headless dari Nol (Zig + Python)

> Nama proyek: **Sleepycat** | Platform: Termux (Android), Linux, Windows
> Referensi utama hasil riset: Lightpanda (browser headless dari nol di Zig), Camoufox/camofox (browser anti-detect berbasis Firefox), curl-impersonate (impersonasi TLS/HTTP2), Termux:X11 dan Termux:GUI.

---

## 1. Overview

### 1.1 Ringkasan
Browser yang ditulis **dari nol** (bukan fork Chromium/Firefox) dengan **Zig** sebagai core dan **Python** sebagai SDK. Bisa jalan dalam dua mode:

- **Headless**: tanpa tampilan, untuk scraping dan automation, ringan dan cepat.
- **Non-headless**: ada tampilan (render ke layar), di HP lewat Termux atau di jendela desktop Windows/Linux.

Gaya penggunaannya mirip Selenium/Playwright, dengan fitur anti-detect ala Camoufox (fingerprint konsisten dari level jaringan sampai API browser). Seluruh komponen inti ditulis sendiri; hanya stdlib Zig yang dipakai.

### 1.2 Tujuan
1. Ringan dan kenceng di HP (Termux, Android aarch64).
2. Bisa dikontrol dari Python dengan API sederhana, dan dari tool lain lewat protokol CDP (subset).
3. Fingerprint konsisten antar layer (TLS, HTTP/2, navigator, screen, font) supaya sulit dibedakan dari browser asli.
4. Satu codebase untuk headless dan non-headless.
5. Jalan di Termux (Android), Linux, dan Windows dari codebase yang sama.
6. Tanpa dependensi pihak ketiga: semua komponen inti dibuat sendiri.

### 1.3 Temuan Riset (dasar keputusan)
| Temuan | Dampak ke desain |
|---|---|
| Lightpanda membuktikan browser dari nol di Zig itu mungkin: Zig + V8 + html5ever + libcurl + BoringSSL, protokol CDP, tanpa render grafis. | Arsitektur Sleepycat mengikuti pola ini, tapi semua komponen ditulis sendiri. |
| Mesin JS dari nol di Zig sudah ada contohnya: Kiesel (bytecode VM; memakai bdwgc dan libregexp; di devlog pertamanya baru ~25% test262 setelah sekitar 4 bulan dan 600 commit) dan zig-js (Zig murni, mengklaim ~86,5% test262, status "maturing"). | Mesin JS sendiri itu mungkin, tapi memakan waktu berbulan-bulan sampai bertahun-tahun. Jadikan test262 sebagai pemandu dan alat ukur. |
| Zig std punya primitif kripto dan klien TLS, tapi klien bawaannya tidak punya ALPN dan client certificate. Ada beberapa proyek TLS 1.3 murni Zig sebagai referensi. | TLS client ditulis sendiri di atas `std.crypto`, termasuk ALPN dan kontrol penuh ClientHello. |
| Camoufox memalsukan fingerprint di level C++ (navigator, screen, WebGL, font, WebRTC IP, timezone/locale, dll.), bukan lewat JS injection yang gampang terdeteksi. | Layer fingerprint Sleepycat ada di binding native, bukan di script JS. |
| curl-impersonate meniru TLS (BoringSSL) dan pengaturan HTTP/2 browser asli. JA3 mulai kurang andal karena browser mengacak urutan extension, JA4 mengurutkan sehingga lebih tahan. | Target impersonasi: JA4 + HTTP/2 settings, bukan JA3 saja. |
| Zig bisa dipakai di Termux, dan proyek lain sudah membangun library Zig untuk Android bionic (pakai Zig 0.16/0.17). Ada masalah pointer tagging di Android 11+ untuk FFI. | Pin versi Zig, cross-compile ke `aarch64-linux-android`, jangan asumsikan byte atas pointer selalu nol. |
| Termux:X11 (server X11 untuk Termux) dan Termux:GUI (komponen GUI native Android, ada SurfaceView dengan hardware rendering, dan binding C) sama-sama tersedia. Aplikasi X11 biasa tidak jalan di Termux:GUI. | Display backend dibuat modular: screenshot, Termux:X11, Termux:GUI. |

### 1.4 Non-Goals (untuk versi awal)
- Dukungan penuh seluruh Web API (ada ratusan, dan Lightpanda sendiri menyebut cakupannya bertahap).
- WebGL/WebGPU nyata, video/DRM, ekstensi browser.
- Kompatibilitas Chrome DevTools penuh.
- Jaminan lolos semua sistem anti-bot (lihat 1.6).
- Memakai library pihak ketiga untuk komponen inti (TLS, JS engine, parser, HTTP).

### 1.5 Penggunaan yang Bertanggung Jawab
Dirancang untuk scraping legal, testing, dan riset. Sediakan opsi mematuhi `robots.txt` (Lightpanda juga punya opsi serupa) dan rate limit bawaan. Patuhi ToS situs dan hukum yang berlaku.

### 1.6 Target Anti-Bot yang Realistis
Riset menunjukkan Cloudflare menggabungkan banyak sinyal menjadi satu *trust score*: fingerprint TLS (JA3/JA4), fingerprint HTTP/2, reputasi IP (datacenter vs residensial), canvas/WebGL, penanda automation, analisis perilaku (mouse, keyboard, scroll, timing), dan Turnstile. Satu lapisan yang bagus tidak cukup kalau lapisan lain tidak konsisten. Cloudflare juga mengembangkan deteksi perilaku berbasis sesi (Precursor, bagian dari Enterprise Bot Management).

**Target Sleepycat:** sulit dibedakan dari browser asli di sebanyak mungkin situs. Tidak ada jaminan "tembus semuanya": ini permainan kucing-kucingan yang terus berubah, dan tool sejenis pun menyebut hasilnya bergantung pada fingerprint dan reputasi IP.

| Sinyal deteksi | Ditangani oleh | Catatan |
|---|---|---|
| TLS (JA3/JA4) | F1 | Pakai profil browser asli, target JA4 |
| HTTP/2 (SETTINGS, urutan header) | F1 | Harus cocok dengan profil TLS yang sama |
| Canvas, WebGL, font | F7, F8 | Stub mudah terlihat inkonsisten, render nyata makin penting |
| Penanda automation | F7 | Agent kontrol terisolasi dari dunia halaman |
| Perilaku (mouse, ketik, scroll) | F7 | Input manusiawi, bukan klik instan |
| JS challenge / Turnstile | F3, F7 | Butuh Web API yang cukup lengkap |
| Reputasi IP | Di luar browser | Butuh IP bersih/residensial. Kode browser tidak bisa memperbaikinya |

Prinsip utama: **konsistensi antar layer** (OS, font, locale, timezone, `Accept-Language`, dan negara IP harus saling cocok). Gunakan hanya untuk akses yang memang kamu berhak lakukan.

---

## 2. Requirement

### 2.1 Functional Requirement
| ID | Kebutuhan |
|---|---|
| FR-01 | Mengambil halaman lewat HTTP/1.1 dan HTTP/2 dengan TLS. |
| FR-02 | Parse HTML ke DOM tree sesuai spec WHATWG. |
| FR-03 | Menjalankan JavaScript dengan binding DOM dan Web API dasar (timer, fetch, XHR, storage). |
| FR-04 | Cookie, localStorage, sessionStorage, dan history per browser context. |
| FR-05 | Protokol kontrol berbasis WebSocket (subset CDP) agar bisa diakses Python dan tool lain. |
| FR-06 | SDK Python: `launch()`, `new_page()`, `goto()`, `query()`, `click()`, `type()`, `evaluate()`, `screenshot()`. |
| FR-07 | Profil fingerprint (JSON) yang diterapkan konsisten ke jaringan, navigator, screen, font, timezone/locale. |
| FR-08 | Mode non-headless: render halaman ke layar lewat display backend. |
| FR-09 | Paket yang bisa dibangun dan dijalankan di Termux (aarch64). |
| FR-10 | Build dan jalan di Linux dan Windows, dengan perilaku dan fingerprint yang sama. |

### 2.2 Non-Functional Requirement (target awal, bisa disesuaikan)
| Aspek | Target |
|---|---|
| Memori idle | < 50 MB |
| Memori per halaman biasa | < 100 MB |
| Ukuran binary headless | < 15 MB (di luar library opsional) |
| Cold start | < 300 ms di HP kelas menengah |
| Platform | Android aarch64 (Termux), Linux (x86_64, aarch64), Windows (x86_64) |
| Stabilitas | Tidak crash saat JS error atau HTML rusak |

> Angka di atas adalah target rancangan, bukan hasil riset. Ukur ulang setelah prototipe jadi.

### 2.3 Constraint
- Zig belum 1.0, API sering berubah. Pin satu versi (Lightpanda memakai 0.15.2 saat riset ini dibuat, proyek lain di Android memakai 0.16/0.17).
- Termux memakai Android bionic, bukan glibc. Binary Linux biasa tidak langsung jalan.
- Termux dari F-Droid (versi Play Store disebut sudah usang oleh panduan komunitas).
- Tanpa dependensi C pihak ketiga: semua komponen inti ditulis sendiri dengan Zig (stdlib Zig tetap dipakai karena bagian dari bahasa).

### 2.4 Risiko dan Mitigasi
| Risiko | Mitigasi |
|---|---|
| Situs dengan anti-bot ketat tetap mendeteksi karena render/Web API tidak lengkap. | Prioritaskan konsistensi fingerprint, uji lewat situs test fingerprint, terima bahwa cakupan bertahap. |
| Scope membengkak (render + JS + CSS). | Kerjakan per milestone, headless dulu, render belakangan. |
| Mesin JS buatan sendiri butuh waktu sangat lama dan bisa jadi bottleneck. | Pakai test262 sebagai pemandu, mulai dari subset yang dipakai situs, ukur kemajuan tiap milestone. |
| Kripto buatan sendiri rawan bug keamanan (side-channel, validasi sertifikat). | Jangan tulis primitif sendiri: pakai `std.crypto` Zig. Tulis hanya protokol TLS di atasnya, validasi sertifikat dengan `std.crypto.Certificate`, uji dengan situs uji TLS. |
| Perubahan breaking di Zig. | Pin versi, build lewat CI, dokumentasikan versi di `build.zig.zon`. |
| Bug pointer tagging Android di FFI. | Tidak mengandalkan trik pointer, SDK Python utama lewat socket, bukan ctypes. |

---

## 3. Core Features

### F1. Network Layer (HTTP, TLS, Impersonasi)
**Ide:** Lapisan jaringan yang bisa meniru handshake browser asli (TLS dan HTTP/2) supaya tidak langsung ketahuan sebagai "bukan browser".

**Tasklist**
- [ ] HTTP/1.1 client sendiri (GET/POST, redirect, chunked)
- [ ] Dekompresi gzip/deflate dan brotli sendiri
- [ ] TLS 1.3 (lalu 1.2) client sendiri di atas primitif `std.crypto` (AES-GCM, ChaCha20-Poly1305, X25519, ECDSA, SHA-2)
- [ ] HTTP/2 sendiri (frame, HPACK, multiplexing, SETTINGS, urutan pseudo-header)
- [ ] Profil impersonasi (Chrome, Firefox) dalam bentuk JSON
- [ ] Proxy (HTTP/SOCKS5)
- [ ] Cookie jar terhubung ke session
- [ ] Opsi `robots.txt` dan rate limit

**Cara membuat**
1. Mulai dari HTTP/1.1 di atas socket biasa (tanpa TLS) untuk memvalidasi parser response, chunked, dan redirect.
2. Bangun TLS 1.3 client mengikuti RFC 8446 di atas `std.crypto` (bagian stdlib Zig, bukan dependensi luar). Tulis ClientHello builder sendiri supaya urutan cipher, extension, dan grup key share bisa persis sama dengan browser yang ditiru.
3. Tambah ALPN (`h2`, `http/1.1`) dan validasi sertifikat lewat `std.crypto.Certificate`. Klien TLS bawaan Zig tidak punya ALPN, jadi bagian ini memang harus ditulis sendiri.
4. Implementasi HTTP/2 + HPACK. SETTINGS, urutan pseudo-header, dan detail ClientHello diambil dari profil browser (data JSON), bukan hardcode. Pelajari perilaku curl-impersonate sebagai acuan apa saja yang ditiru.
5. Verifikasi hasilnya dengan layanan pencetak fingerprint JA3/JA4 dan bandingkan dengan browser asli.

---

### F2. HTML Parser dan DOM
**Ide:** Parser HTML yang toleran terhadap HTML rusak, menghasilkan DOM yang bisa di-query.

**Tasklist**
- [ ] Tokenizer HTML sesuai spec WHATWG
- [ ] Tree builder (insertion modes)
- [ ] Struktur DOM: Node, Element, Text, Document
- [ ] Atribut, class list, dataset
- [ ] `querySelector`/`querySelectorAll` (parser selector CSS)
- [ ] Serializer (DOM kembali ke HTML) untuk perintah `dump`
- [ ] Arena allocator per halaman supaya memori bisa dibebaskan sekaligus

**Cara membuat**
1. Baca spec WHATWG bagian tokenization dan tree construction, lalu tentukan struktur token dan insertion mode sebelum menulis kode.
2. Tulis tokenizer dan tree builder sendiri dengan mengikuti spec WHATWG state machine per state.
3. Uji dengan test suite `html5lib-tests` untuk memastikan hasilnya sama dengan parser standar.
4. Gunakan arena allocator Zig per dokumen: semua node dialokasikan di arena, lalu dibuang saat halaman ditutup.
5. Tulis engine selector (tag, class, id, atribut, kombinator) dengan struktur yang bisa diperluas.

---

### F3. JavaScript Engine dan Web API
**Ide:** Menjalankan JS di halaman dengan binding ke DOM, dengan engine yang ringan untuk HP.

**Tasklist**
- [ ] Antarmuka `JsEngine` (init, eval, call, bind) agar engine bisa ditukar
- [ ] Mesin JS sendiri: lexer, parser, interpreter acuan, bytecode VM, garbage collector, regexp engine
- [ ] Binding DOM: `document`, `window`, `Element`, event
- [ ] Timer: `setTimeout`, `setInterval`, `requestAnimationFrame` (stub)
- [ ] `fetch` dan `XMLHttpRequest` lewat network layer F1
- [ ] `localStorage`, `sessionStorage`, `console`, `URL`, `Event`
- [ ] Eksekusi `<script>` berurutan (inline, src, async, defer)
- [ ] Snapshot/pre-init engine untuk mempercepat cold start (Lightpanda memakai snapshot V8 sebagai inspirasi)

**Cara membuat**
1. Ikuti spec ECMAScript dan pakai test262 sebagai pemandu sejak hari pertama. Urutan: lexer, parser, tree-walking interpreter (acuan kebenaran), lalu bytecode VM.
2. Rancang representasi value (misalnya NaN-boxing), objek dengan hidden class/shape, dan GC sebelum menambah builtin.
3. Bangun jembatan JS ke Zig: tiap objek DOM punya class di JS dengan pointer ke node Zig.
4. Mulai dari subset Web API yang paling sering dipakai situs, tambah bertahap berdasarkan test web-platform-tests.
5. Regexp engine, Date, dan Intl ditulis belakangan, setelah inti bahasa (promise, iterator, async) lolos test262 dasar.

---

### F4. Event Loop, Session, dan Storage
**Ide:** Satu event loop non-blocking yang mengatur jaringan, timer, dan eksekusi script.

**Tasklist**
- [ ] Event loop dengan abstraksi poll (epoll di Linux/Android, IOCP di Windows)
- [ ] Antrian task: microtask dan macrotask
- [ ] BrowserContext terisolasi (cookie, storage, cache)
- [ ] Persistensi opsional (simpan profil ke disk)
- [ ] Manajemen banyak halaman dalam satu proses
- [ ] Batas waktu dan pembatalan (navigasi, script)

**Cara membuat**
1. Bangun loop dengan lapisan abstraksi (`epoll` di Linux/Android, IOCP di Windows) agar satu thread bisa mengurus banyak koneksi di semua platform.
2. Pisahkan struktur: `App` (global), `Browser`, `Context` (identitas), `Page` (tab).
3. Pastikan setiap `Context` punya cookie jar dan storage sendiri, supaya identitas tidak bocor antar sesi.
4. Tambahkan timeout di setiap operasi jaringan dan script agar tidak menggantung.

---

### F5. Protokol Kontrol (Subset CDP)
**Ide:** Server WebSocket lokal yang bicara subset Chrome DevTools Protocol, sehingga bisa dikontrol Python maupun tool lain (Playwright/Puppeteer lewat `connectOverCDP`).

**Tasklist**
- [ ] Server WebSocket
- [ ] Domain `Target`, `Page`, `Runtime`, `DOM`, `Network`, `Input`
- [ ] Event: load, DOMContentLoaded, request/response
- [ ] Pengamanan: hanya bind ke `127.0.0.1`, token opsional
- [ ] Mode CLI: `sleepycat fetch <url> --dump`

**Cara membuat**
1. Tulis server WebSocket sederhana (handshake, frame, ping/pong).
2. Definisikan router JSON-RPC: `method` ke handler Zig.
3. Implementasikan domain secukupnya dulu (cukup untuk `goto`, `evaluate`, `query`, `click`), lalu perluas.
4. Uji dengan klien CDP sederhana, lalu coba Playwright/Puppeteer. Lightpanda juga menargetkan kompatibilitas ini dan menyebutnya masih dalam pengerjaan, jadi wajar kalau bertahap.

---

### F6. SDK Python
**Ide:** Library Python bergaya Selenium/Playwright yang ringan.

**Tasklist**
- [ ] `launch(headless=True, profile=...)` yang menjalankan proses engine
- [ ] Klien WebSocket (sync dan async)
- [ ] API halaman: `goto`, `query`, `click`, `type`, `evaluate`, `screenshot`, `content`
- [ ] Context manager (`with Sleepycat() as browser:`)
- [ ] Paket pip yang bisa di-install di Termux
- [ ] Contoh dan dokumentasi

**Cara membuat**
1. SDK menjalankan binary Zig sebagai subprocess, lalu bicara lewat WebSocket F5. Cara ini menghindari masalah ctypes dan pointer tagging Android.
2. Bungkus tiap method CDP jadi fungsi Python yang pendek.
3. Opsional di tahap lanjut: tambah mode embed lewat C ABI (`ctypes`/`cffi`) untuk latensi lebih rendah di PC.
4. Distribusikan binary di dalam wheel per arsitektur (aarch64-android, x86_64-linux).

---

### F7. Layer Anti-Detect (Fingerprint)
**Ide:** Fingerprint dipalsukan di binding native, bukan lewat JS yang bisa dideteksi, dan konsisten antar layer.

**Tasklist**
- [ ] Format profil fingerprint (JSON) dan generator profil realistis
- [ ] Navigator: UA, platform, bahasa, `hardwareConcurrency`, `deviceMemory`
- [ ] Screen/viewport/window
- [ ] Timezone, locale, geolocation, `Intl`
- [ ] Daftar font sesuai OS yang ditiru
- [ ] Parameter WebGL dan canvas (versi stub konsisten)
- [ ] Sinkron dengan profil TLS dan HTTP/2 dari F1
- [ ] Sembunyikan jejak automation (`navigator.webdriver`, script agent terisolasi dari dunia halaman)
- [ ] Input manusiawi: gerakan mouse berkurva, ritme ketik, scroll natural
- [ ] Sinkron dengan IP/proxy (negara IP menentukan timezone, locale, `Accept-Language`)
- [ ] Identitas persisten (fingerprint yang sama antar peluncuran)

**Cara membuat**
1. Definisikan satu sumber kebenaran: `FingerprintProfile`. Semua modul (network, navigator, screen) membaca dari situ, jangan ada nilai yang di-hardcode di tempat lain.
2. Terapkan nilai di binding native Zig sebelum JS bisa membacanya, seperti pendekatan C++ Camoufox.
3. Pastikan konsistensi silang: UA cocok dengan profil TLS, OS cocok dengan daftar font, locale cocok dengan timezone dan header `Accept-Language`.
4. Jalankan semua JS agent kontrol di sandbox terpisah dari JS halaman.
5. Uji dengan situs test fingerprint publik dan catat ketidakkonsistenan yang muncul.

---

### F8. Renderer (Layout dan Paint) untuk Non-Headless
**Ide:** Menggambar halaman ke pixel buffer secara software, tanpa GPU, supaya tetap ringan.

**Tasklist**
- [ ] Parser CSS (selector, properti dasar, cascade, specificity)
- [ ] Style computation
- [ ] Layout: block dan inline, teks wrapping, margin/padding/border
- [ ] Gambar teks (font rasterizer)
- [ ] Gambar: PNG/JPEG decode
- [ ] Paint ke framebuffer RGBA
- [ ] Screenshot ke PNG (juga berguna untuk mode headless)
- [ ] Scroll dan hit-testing untuk klik
- [ ] (Lanjutan) flexbox, posisi absolut/fixed

**Cara membuat**
1. Mulai dari paling sederhana: block layout dan teks satu font. Jangan loncat ke flexbox dulu.
2. Pisahkan tiga tahap: style, layout (menghasilkan tree kotak), paint (menghasilkan daftar perintah gambar).
3. Tulis sendiri rasterizer TrueType dasar dan decoder PNG (JPEG belakangan). Mulai dari PNG dan satu font, lalu perluas.
4. Hasil paint berupa buffer RGBA yang sama dipakai oleh screenshot dan semua display backend F9.
5. Tambah hit-testing supaya klik di layar bisa dipetakan ke node DOM.

---

### F9. Display Backend (Mode Non-Headless di Termux)
**Ide:** Satu antarmuka `Display` dengan beberapa backend, sesuai kondisi HP.

| Backend | Cara kerja | Cocok untuk |
|---|---|---|
| `screenshot` | Simpan frame ke PNG | Headless dengan bukti visual |
| `termux-x11` | Kirim frame ke server X11 yang dijalankan Termux:X11 | Pengalaman desktop-like |
| `termux-gui` | Pakai plugin Termux:GUI (view native Android, SurfaceView) | Integrasi native Android |
| `tui` | Render teks/ASCII di terminal | Fallback tanpa aplikasi tambahan |
| `window` | Jendela desktop native (Win32 di Windows, X11 di Linux), ditulis langsung | Windows dan Linux desktop |

**Tasklist**
- [ ] Antarmuka `Display` (present frame, input event, resize)
- [ ] Backend screenshot
- [ ] Backend Termux:X11
- [ ] Backend Termux:GUI
- [ ] Backend TUI
- [ ] Backend jendela desktop (Windows/Linux)
- [ ] Pemetaan input (sentuh/mouse/keyboard) ke event DOM
- [ ] Mode `--headed` / `--headless` di CLI dan SDK

**Cara membuat**
1. Definisikan `Display` sebagai interface Zig (vtable). Renderer F8 hanya menyerahkan buffer RGBA.
2. Backend `termux-x11`: butuh paket `termux-x11` dan aplikasi Termux:X11. Tulis klien protokol X11 sendiri (lewat socket) untuk menggambar buffer.
3. Backend `termux-gui`: pakai protokol Termux:GUI. Perlu diingat input lewat API plugin, bukan input X11/SDL standar. Ada binding C yang bisa dijadikan referensi.
4. Mulai dari backend screenshot, lalu X11, lalu GUI.
5. Teruskan event input dari backend ke event loop F4 agar `click()` manusia dan `click()` Python lewat jalur yang sama.

---

### F10. Build dan Packaging untuk Termux
**Ide:** Satu perintah untuk membangun dan memasang di HP.

**Tasklist**
- [ ] `build.zig` dengan target `aarch64-linux-android`, `x86_64-linux`, `aarch64-linux`, dan `x86_64-windows`
- [ ] Verifikasi build dan test di Windows
- [ ] Rilis portable (zip) untuk Windows dan tarball untuk Linux
- [ ] Build murni dengan `zig build`, tanpa library C pihak ketiga
- [ ] Skrip install untuk Termux (`install.sh`)
- [ ] Paket `.deb` Termux (opsional)
- [ ] CI yang membangun artifact per rilis, dengan checksum
- [ ] Penanganan bionic: tidak asumsikan pointer tag, path Termux (`$PREFIX`)
- [ ] Dokumentasi setup: versi Zig, NDK, dependensi

**Cara membuat**
1. Cross-compile dari PC/CI ke Android aarch64 dulu. Menjalankan compiler Zig langsung di Termux mungkin saja, tapi ada laporan error (misalnya error `e_type` di komentar panduan komunitas), jadi jangan dijadikan satu-satunya jalur.
2. Cek apakah Zig butuh sysroot NDK untuk libc bionic di target Android. Kalau iya, pakai NDK hanya untuk itu.
3. Tes binary di perangkat nyata dengan beberapa versi Android, terutama Android 11+ untuk isu pointer tagging.
4. Buat `install.sh` yang mengunduh artifact, memverifikasi checksum, lalu menaruhnya di `$PREFIX/bin`.

---

### F11. Testing dan Benchmark
**Ide:** Kemajuan harus bisa diukur.

**Tasklist**
- [ ] Unit test Zig untuk parser, DOM, selector
- [ ] `html5lib-tests` untuk parser
- [ ] web-platform-tests (WPT) untuk Web API (Lightpanda memakai WPT)
- [ ] Test fingerprint (TLS/JA4, navigator, canvas, font)
- [ ] Benchmark memori dan waktu di HP (idle, per halaman)
- [ ] Perbandingan dengan Lightpanda dan Chromium headless (opsional)

**Cara membuat**
1. Buat harness yang menjalankan test otomatis di CI (PC) dan manual di HP.
2. Catat metrik memori dan waktu tiap rilis dalam satu berkas agar regresi kelihatan.
3. Simpan daftar situs uji dengan hasil yang diharapkan untuk regression test fingerprint.

---

### 3.12 Roadmap Milestone
| Milestone | Isi | Hasil |
|---|---|---|
| M0 | Setup repo, Zig terpin, "hello" jalan di Termux, Linux, dan Windows (cross-compile + install) | Pipeline build ke 3 platform bekerja |
| M1 | F1 (HTTP/1.1 + TLS 1.3 sendiri) + F2 | `fetch --dump` menampilkan DOM dari halaman HTTPS statis |
| M2 | F4 + F3 tahap 1 (lexer, parser, interpreter, test262 dasar) | Script sederhana bisa dieksekusi |
| M2b | F3 tahap 2 (bytecode VM, GC, binding DOM, Web API dasar) | Halaman dengan JS dasar bisa dieksekusi |
| M3 | F5 + F6 | Python bisa `goto`, `query`, `click` |
| M4 | F1 lanjutan (HTTP/2, ClientHello sesuai profil) + F7 | Fingerprint konsisten, lulus test dasar |
| M5 | F8 + F9 | Mode non-headless tampil di Termux |
| M6 | F10 + F11 | Rilis beta dengan benchmark dan dokumentasi |

---

## 4. User Flow

### 4.1 Mode Headless (Python)
```mermaid
flowchart TD
    A[Developer menulis script Python] --> B["launch(headless=True, profile=...)"]
    B --> C[SDK menjalankan proses engine Zig]
    C --> D[Engine membuka server WebSocket 127.0.0.1]
    D --> E[SDK terhubung dan membuat Context]
    E --> F["page.goto(url)"]
    F --> G[Network layer fetch dengan profil TLS/HTTP2]
    G --> H[Parse HTML ke DOM]
    H --> I[Jalankan script lewat JS engine]
    I --> J{Halaman siap?}
    J -- Belum --> I
    J -- Sudah --> K["query / click / evaluate"]
    K --> L[Hasil dikembalikan ke Python]
    L --> M{Lanjut navigasi?}
    M -- Ya --> F
    M -- Tidak --> N[Tutup Context dan proses]
```

### 4.2 Mode Non-Headless (Termux)
```mermaid
flowchart TD
    A[Pengguna menjalankan sleepycat --headed di Termux] --> B{Pilih display backend}
    B -- termux-x11 --> C[Start Termux:X11 dan server X11]
    B -- termux-gui --> D[Hubungkan ke plugin Termux:GUI]
    B -- tui --> E[Render teks di terminal]
    C --> F[Buka halaman awal]
    D --> F
    E --> F
    F --> G[Fetch, parse, JS]
    G --> H[Style dan layout]
    H --> I[Paint ke framebuffer RGBA]
    I --> J[Display present frame]
    J --> K{Ada input pengguna?}
    K -- Klik/ketik/scroll --> L[Hit-test ke node DOM]
    L --> M[Dispatch event ke JS dan DOM]
    M --> G
    K -- Tutup --> N[Bersihkan sesi dan keluar]
```

### 4.3 Urutan Pemuatan Halaman
```mermaid
sequenceDiagram
    participant Py as Python SDK
    participant WS as Control Server (CDP)
    participant Pg as Page
    participant Net as Network Layer
    participant Dom as HTML Parser / DOM
    participant JS as JS Engine

    Py->>WS: Page.navigate(url)
    WS->>Pg: navigate(url)
    Pg->>Net: GET url (profil fingerprint)
    Net-->>Pg: response (header, body)
    Pg->>Dom: parse(body)
    Dom-->>Pg: DOM tree
    Pg->>JS: eval script (berurutan)
    JS->>Net: fetch / XHR (jika ada)
    Net-->>JS: response
    JS-->>Pg: DOM termutasi
    Pg-->>WS: event load
    WS-->>Py: Page.loadEventFired
```

---

## 5. Schema

### 5.1 Skema Data Inti
```mermaid
erDiagram
    FINGERPRINT_PROFILE ||--o{ BROWSER_CONTEXT : dipakai_oleh
    BROWSER_CONTEXT ||--o{ PAGE : memiliki
    BROWSER_CONTEXT ||--o{ COOKIE : menyimpan
    BROWSER_CONTEXT ||--o{ STORAGE_ENTRY : menyimpan
    PAGE ||--o{ NETWORK_REQUEST : menghasilkan
    PAGE ||--o{ SCRIPT : menjalankan
    FINGERPRINT_PROFILE ||--|| NETWORK_PROFILE : mengacu_ke

    FINGERPRINT_PROFILE {
        string id PK
        string os
        string browser_family
        string user_agent
        int screen_width
        int screen_height
        int hardware_concurrency
        int device_memory
        string timezone
        string locale
        string webgl_vendor
        string webgl_renderer
        string fonts
        string network_profile_id FK
    }

    NETWORK_PROFILE {
        string id PK
        string tls_ja4
        string cipher_order
        string tls_extensions
        string h2_settings
        string h2_pseudo_header_order
        string header_order
    }

    BROWSER_CONTEXT {
        string id PK
        string profile_id FK
        string proxy
        bool persistent
        string storage_path
        bool obey_robots
    }

    PAGE {
        string id PK
        string context_id FK
        string url
        string state
        int viewport_width
        int viewport_height
    }

    COOKIE {
        string id PK
        string context_id FK
        string name
        string value
        string domain
        string path
        string expires
        bool secure
        bool http_only
        string same_site
    }

    STORAGE_ENTRY {
        string id PK
        string context_id FK
        string origin
        string kind
        string key
        string value
    }

    NETWORK_REQUEST {
        string id PK
        string page_id FK
        string method
        string url
        int status
        int duration_ms
        int bytes
    }

    SCRIPT {
        string id PK
        string page_id FK
        string src
        string kind
        string status
    }
```

### 5.2 Pembagian Modul
```mermaid
classDiagram
    class App {
        +init()
        +run_event_loop()
    }
    class Browser {
        +new_context(profile)
        +close()
    }
    class Context {
        +cookies
        +storage
        +new_page()
    }
    class Page {
        +goto(url)
        +eval(js)
        +query(selector)
        +screenshot()
    }
    class NetworkLayer {
        +fetch(request, profile)
    }
    class HtmlParser {
        +parse(bytes) Document
    }
    class JsEngine {
        <<interface>>
        +eval(src)
        +bind(obj)
    }
    class SleepycatJs
    class Renderer {
        +layout(document)
        +paint() Frame
    }
    class Display {
        <<interface>>
        +present(frame)
        +poll_input()
    }
    class ControlServer {
        +handle(method, params)
    }

    App --> Browser
    Browser --> Context
    Context --> Page
    Page --> NetworkLayer
    Page --> HtmlParser
    Page --> JsEngine
    Page --> Renderer
    JsEngine <|.. SleepycatJs
    Renderer --> Display
    ControlServer --> Browser
```

---

## 6. Tech Stack

| Lapisan | Pilihan | Alasan |
|---|---|---|
| Bahasa core | **Zig** (versi dipin, mulai dari 0.15.x atau yang kamu pilih saat M0) | Kontrol memori, interop C mudah, cocok untuk browser ringan (dibuktikan Lightpanda) |
| SDK | **Python 3** | Gaya Selenium/Playwright, mudah dipasang di Termux |
| JS engine | **Sleepycat JS** (dibuat sendiri: parser, bytecode VM, GC, regexp) | Kontrol penuh dan ringan, test262 sebagai pemandu |
| HTTP | Implementasi sendiri (HTTP/1.1, HTTP/2, HPACK) | Kontrol penuh urutan header dan SETTINGS untuk fingerprint |
| TLS | TLS 1.3 (lalu 1.2) sendiri di atas `std.crypto` | Primitif kripto dari stdlib Zig, protokol dan ClientHello ditulis sendiri |
| Sertifikat | `std.crypto.Certificate` + trust store sistem | Validasi rantai sertifikat tanpa menulis ulang kripto |
| Kompresi | `std.compress` (deflate/gzip), brotli ditulis sendiri | Dibutuhkan situs modern |
| HTML parser | Parser Zig sendiri (WHATWG), diuji dengan html5lib-tests | Dari nol sesuai tujuan |
| Protokol kontrol | WebSocket + subset CDP | Kompatibel dengan ekosistem Playwright/Puppeteer |
| Font / gambar | Rasterizer TrueType dan decoder PNG/JPEG sendiri | Tanpa dependensi |
| Display | Termux:X11 dan X11 (klien protokol sendiri), Termux:GUI, Win32, TUI, screenshot | Sesuai platform |
| Build | `zig build`, Android NDK untuk sysroot bionic | Cross-compile ke Android, Linux, dan Windows dari satu mesin |
| Test | Unit test Zig, html5lib-tests, web-platform-tests, benchmark sendiri | Kemajuan terukur |
| CI | GitHub Actions | Build artifact Android, Linux, Windows, checksum |

### 6.1 Arsitektur Ringkas
```mermaid
flowchart LR
    subgraph Client
        PY[Python SDK]
        EXT[Playwright / Puppeteer]
    end
    subgraph Engine["Engine (Zig)"]
        CS[Control Server CDP]
        BR[Browser / Context / Page]
        NL[Network Layer]
        HP[HTML Parser + DOM]
        JE[JS Engine]
        FP[Fingerprint Profile]
        RD[Renderer]
        DP[Display Backend]
    end
    PY --> CS
    EXT --> CS
    CS --> BR
    BR --> NL
    BR --> HP
    BR --> JE
    BR --> RD
    FP --> NL
    FP --> JE
    RD --> DP
    DP --> X11[Termux:X11]
    DP --> GUI[Termux:GUI]
    DP --> TUI[Terminal]
    DP --> WIN[Jendela Desktop Win/Linux]
```

### 6.2 Catatan Penting untuk Termux
- Pasang Termux dari F-Droid.
- Target build: `aarch64-linux-android` (bionic), bukan `aarch64-linux-gnu`.
- Jangan asumsikan byte atas pointer bernilai nol (heap pointer tagging di Android 11+).
- Untuk mode `termux-x11`: butuh paket `termux-x11` dan aplikasi Termux:X11.
- Untuk mode `termux-gui`: butuh aplikasi plugin Termux:GUI. Aplikasi X11 biasa tidak jalan di sini, jadi display backend harus memakai protokol plugin.

### 6.3 Catatan untuk Linux dan Windows
- Satu codebase Zig, target berbeda lewat `zig build -Dtarget=...`.
- Lapisan OS (event loop, path, proses) dibungkus di satu modul `platform/` supaya perbedaan epoll vs IOCP tidak bocor ke modul lain.
- Fingerprint harus mengikuti profil yang dipilih, bukan OS tempat Sleepycat berjalan (Sleepycat di Linux boleh meniru profil Windows, selama semua layer konsisten).
- Mode non-headless di desktop memakai backend `window`, tanpa perlu Termux:X11 atau Termux:GUI.
