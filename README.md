<div align="center">
  <img src="launcher/public/brand/icon.svg" alt="MOONSHINE" width="96" height="96" />
  <h1>MOONSHINE</h1>
  <p><b>100% Lossless Performance, Native PC Renderer &amp; Private RP Platform for GTA VI</b></p>
  <p>
    <a href="#english"><b>English</b></a> · <a href="#русский"><b>Русский</b></a>
  </p>
  <p>
    <code>Fat-LTO + AVX2/FMA/BMI2 (x86-64-v3)</code> ·
    <code>Normal + Native D3D12 Renderer</code> ·
    <code>FiveM-style RP Studio</code> ·
    <code>0% Visual Downgrade</code>
  </p>
</div>

---

<a id="english"></a>

## English

**MOONSHINE** is an open-source, standalone GTA VI PC runtime, launcher, and private RP platform focused on **maximum smoothness, frame-time stability, and native GPU efficiency with 0% visual downgrade** (no draw-distance cuts, no shadow/LOD stripping, no RT compromises).

### Key Features

- **100% Lossless Performance Architecture**
  - Full **`Fat-LTO + codegen-units=1 + x86-64-v3`** (AVX2, FMA, BMI1, BMI2, POPCNT) builds across the core runtime, launcher, RP server, and Native Renderer.
  - Persistent 3-thread **`DetilePool`** for large texture streaming (eliminates Windows Loader Lock micro-stutters) + low-jitter `mimalloc` (`200 ms` purge delay, preventing 1.5s `VirtualFree`/TLB-shootdown bursts during fast driving).
  - High-resolution **`CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`** frame pacing (`250 µs` spin tail instead of coarse OS sleeps).
  - **D3D12 Runtime & VRAM efficiency:** `RT Prebuild Memo`, `Indirect Adaptive Split`, and `Upload Tails` enabled by default; `HIGH` residency priority preserved for writable render targets on 12 GB+ GPUs; `BIND_SPARE_FLOOR = 16 MiB` buffer-thrash protection; 10-phase staggered `sweep()`; AMD Anti-Lag 2 `MARKING` mutex decoupling; and Resizable BAR support.
  - **Lossless DXIL Shader Optimizer (Normal + Native)** — validated by `dxil.dll` with **0 errors across all 25,758 GTA VI programs** (and 5-profile deterministic manifest for instant shader-cache reuse across updates): precision FP bounds (`depth=6`), precision memory domains (RayQuery / material / buffer split), dataflow gen/kill GPU barrier narrowing, guarded-loop LICM + write-free load hoisting, `CrossBlockAndRemat` register-pressure relief for Compute & Mesh shaders, 128-bit load widening, and wave-skip `Select` gating.
- **Built-in Native PC Renderer (`native/`)**
  - Direct PC D3D12 rendering path (RTX 30/40/50, RX 9000, Windows 10 22H2 / Windows 11) with DLSS, Ray Reconstruction, FSR, XeSS, and HDR — compiled with `Fat-LTO + CGU=1 + x86-64-v3`, Phase 5 DXIL shader optimizations, lockless `CreateHeap`, `RwLock + FastMap` pipeline/RT lookups, and targeted RT/copy barriers.
  - Switchable in 1 click directly inside Simple Settings (**Render engine → `Normal (Stable)` / `Native (PC)`**).
- **MOONSHINE RP — Private RP Servers & Modding Studio**
  - Dedicated **`moonshine-server.exe`**: 20 Hz `MSRP` UDP sync + built-in HTTP resource host with automatic SHA-256 verification and live admin console (`reload`, `time`, `weather`, `traffic`, `crowd`, `say`, `announce`, `kick`, `players`).
  - **1-Click RP Server & Modding Studio** tucked cleanly under the globe icon in the top bar + localhost IPC bridge (`127.0.0.1:27777`) for client `.dll` / `.asi` / Luau scripts.
  - Completely dormant in single-player (strict `127.0.0.1` loopback isolation).
- **Minimal Launcher, Auto-Updater & Portable Design**
  - Clean 3-tab navigation (**Play · Settings · Saves**) with **Simple Mode** on one screen, **1-Click Auto-Optimize PC** (VRAM-aware Async Compute & upscaling), and strictly **2 themes** (**Dark** / **Light**).
  - Built-in **GitHub Releases Auto-Updater** with HTTPS allowlist and SHA-256 verification against `SHA256SUMS.txt` (preserves saves, configs, caches, and mods).
  - `moonshine-portable.txt` keeps everything isolated inside the installation folder, plus `Collect-Perf-Report.bat` for privacy-redacted FPS/VRAM telemetry.

### Verified Benchmarks (Identical Settings, 100% Lossless)

> **VIrage 0.7.3 (RTX 5070 12 GB + Ryzen 7 9800X3D):** 4K `3840×2160` · Series X · DLSS Performance · Hardware RT + Ray Reconstruction + Full Reflections · **Frame Generation OFF**, **VSync OFF**.

| Benchmark & Metric | Unoptimized Baseline | **MOONSHINE v0.9** | Improvement |
|---|---:|---:|---:|
| **Vice City Downtown — 1% Low FPS** | 22.18 FPS | **29.16 FPS** | **+31.5%** |
| **Vice City Downtown — 0.1% Low FPS** | 17.41 FPS | **21.53 FPS** | **+23.7%** |
| **Vice City Downtown — p99 / Max ms** | 39.21 / 59.7 ms | **31.86 / 48.1 ms** | **-18.7% p99 · 0 hitches ≥50 ms** |
| **Fast Drive Streaming — Mean / 0.1% Low** | 34.00 / 19.03 FPS | **34.03 / 19.12 FPS** | **Max 54.7 vs 56.1 ms (-91% hitches vs v0.8)** |
| **6-Zone Reference — 0.1% Low / Max ms** | 11.36 FPS / 466.0 ms | **16.23 FPS / 74.2 ms** | **+42.9% · 6.3× lower worst spike** |

### Quick Start (Portable)

1. **NVIDIA RTX 20/30/40/50:** Run `Apply-NVIDIA-Profile-Admin.bat` once as Administrator.
2. Launch `moonshine-launcher.exe` and select your GTA VI folder (`game_scarlett_master.exe`).
3. Click **Auto-Optimize PC** once — automatically configures console profile, VRAM-optimal Async Compute threads, upscaling, ultrawide, and clean shadows with 0% visual downgrade.
4. Click **Play** (or switch between **Normal** and **Native PC** renderer anytime in Simple Settings).
5. Run `Collect-Perf-Report.bat` anytime to generate a privacy-redacted FPS/VRAM telemetry archive (works even while the game is running).

### Building from Source

Requires Windows 10/11 x64, Rust `1.98.1`, Node.js + Corepack (`pnpm`), and Windows SDK (`dxc.exe`).

```powershell
# 1. Core runtime + RP server (Fat-LTO + AVX2/FMA/BMI2)
$env:RUSTFLAGS = "-C target-cpu=x86-64-v3"
cargo build --release --locked -p larp -p moonshine-rp-server

# 2. MOONSHINE Launcher (Tauri)
cd launcher
corepack pnpm install --frozen-lockfile
corepack pnpm run build
cd src-tauri
cargo build --release --locked

# 3. Optimized Native Renderer (Fat-LTO + CGU=1 + x86-64-v3)
cd ../../native
cargo build --release --locked --target x86_64-pc-windows-msvc `
  -p hustler-game -p hustler-shadermaker -p hustler-packtool -p vodka-native
```

---

<a id="русский"></a>

## Русский

**MOONSHINE** — открытый автономный рантайм, лаунчер и RP-платформа для GTA VI на ПК с акцентом на **максимальную плавность, устранение фризов и чистый ФПС без потери графики** (100% lossless — без обрезки дальности, теней, LOD, отражений и RT).

### Главные возможности

- **Оптимизации без потери графики (Normal + Native)**
  - Сборка **`Fat-LTO + codegen-units=1 + x86-64-v3`** (AVX2, FMA, BMI1, BMI2, POPCNT) для ядра, лаунчера, RP-сервера и Native Renderer.
  - Постоянный 3-поточный пул **`DetilePool`** для стриминга текстур (убирает микрофризы Windows Loader Lock) + быстрый **`mimalloc`** (`200 мс` — без 1.5-секундных залпов `VirtualFree`/TLB-shootdown при быстрой езде).
  - Высокоточный таймер кадров **`CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`** (`250 мкс` spin-tail вместо грубого системного сна).
  - **D3D12 Runtime и VRAM:** включены по умолчанию проверенные ускорители (`RT Prebuild Memo`, `Indirect Adaptive Split`, `Upload Tails`), сохранён `HIGH`-приоритет рендер-таргетов на 12+ ГБ картах, защита `BIND_SPARE_FLOOR = 16 MiB`, разнесение `sweep()` на 10 фаз, развязка `MARKING` в AMD Anti-Lag 2 и Resizable BAR.
  - **Lossless-ускоритель DXIL-шейдеров (Обычный + Native)** — проверен `dxil.dll`: **0 ошибок на всех 25 758 шейдерах GTA VI** + встроенный 5-профильный манифест (мгновенное переиспользование кэша при обновлениях): точные FP-границы (`depth=6`), разделение доменов памяти (RayQuery / материалы / буферы), dataflow-сужение UAV-барьеров, вынос чтений из циклов (LICM), `CrossBlockAndRemat` для Compute/Mesh, 128-битная склейка чтений и wave-skip `Select`.
- **Встроенный Native PC Renderer (`native/`)**
  - Прямой D3D12-рендер для ПК (RTX 30/40/50, RX 9000, Windows 10 22H2 / Windows 11) с поддержкой DLSS, Ray Reconstruction, FSR, XeSS и HDR — собран с `Fat-LTO + CGU=1 + x86-64-v3`, DXIL-оптимизациями Фазы 5, неблокирующим `CreateHeap`, `RwLock + FastMap` в Rays/Pipelines и точечными RT/copy барьерами.
  - Переключается в 1 клик прямо в Простых настройках (**Движок рендера → `Обычный (Стабильный)` / `Native (ПК-рендер)`**).
- **MOONSHINE RP — Приватные RP-серверы и моддинг в стиле FiveM**
  - Выделенный сервер **`moonshine-server.exe`**: 20 Гц UDP-протокол `MSRP` + встроенный HTTP-раздатчик модов с автопроверкой SHA-256 и живой консолью (`reload`, `time`, `weather`, `traffic`, `crowd`, `say`, `announce`, `kick`, `players`).
  - **1-Click RP Server & Modding Studio** аккуратно убрана под иконку глобуса в правом верхнем углу + локальный IPC-мост `127.0.0.1:27777` для `.dll` / `.asi` / Luau-модов.
  - В одиночной игре сетевой слой полностью неактивен (строгий loopback `127.0.0.1`).
- **Минималистичный лаунчер, автообновление и портативность**
  - Чистое верхнее меню из 3 пунктов (**Играть · Настройки · Сохранения**), **Простой режим** на одном экране, кнопка **«Авто-настройка под ПК»** (умный выбор потоков под 12 ГБ vs 16+ ГБ VRAM) и ровно **2 темы** (**Чёрная** / **Белая**).
  - Встроенное **автообновление с GitHub Releases** с проверкой контрольной суммы `SHA256SUMS.txt` (сохраняет сейвы, конфиги, кэш и моды).
  - Файл `moonshine-portable.txt` полностью изолирует папку сборки + встроенный сборщик телеметрии `Collect-Perf-Report.bat`.

### Проверенные замеры (идентичные настройки, 100% lossless)

> **VIrage 0.7.3 (RTX 5070 12 ГБ + Ryzen 7 9800X3D):** 4K `3840×2160` · Series X · DLSS Performance · Hardware RT + Ray Reconstruction + Full Reflections · **Frame Generation ВЫКЛ**, **VSync ВЫКЛ**.

| Тест и метрика | Без оптимизаций | **MOONSHINE v0.9** | Прирост |
|---|---:|---:|---:|
| **Vice City Downtown — 1% Low FPS** | 22.18 FPS | **29.16 FPS** | **+31.5%** |
| **Vice City Downtown — 0.1% Low FPS** | 17.41 FPS | **21.53 FPS** | **+23.7%** |
| **Vice City Downtown — p99 / Макс. кадр** | 39.21 / 59.7 мс | **31.86 / 48.1 мс** | **-18.7% p99 · 0 фризов ≥50 мс** |
| **Fast Drive (езда) — Средний / 0.1% Low** | 34.00 / 19.03 FPS | **34.03 / 19.12 FPS** | **Макс 54.7 vs 56.1 мс (-91% спайков к v0.8)** |
| **Все 6 зон — 0.1% Low / Макс. кадр** | 11.36 FPS / 466.0 мс | **16.23 FPS / 74.2 мс** | **+42.9% · худший спайк в 6.3× ниже** |

### Быстрый старт (Portable)

1. На видеокартах **NVIDIA (RTX 20/30/40/50)** один раз запустите от имени администратора `Apply-NVIDIA-Profile-Admin.bat`.
2. Откройте `moonshine-launcher.exe` и укажите папку с GTA VI (`game_scarlett_master.exe`).
3. Нажмите **«Авто-настройка под ПК»** — сама подберёт профиль консоли, потоки Async Compute под ваш объём VRAM, апскейл, 21:9 и чистые тени без потери графики.
4. Нажмите **«Играть»** (переключаться между **Обычным** и **Native ПК-рендером** можно в 1 клик в Настройках).
5. Для снятия чистой телеметрии запустите `Collect-Perf-Report.bat` — соберёт ZIP с FPS/VRAM без личных данных (работает даже при запущенной игре).

---

## License

Licensed under **GPL-3.0-or-later** — see [LICENSE](LICENSE) and [native/NOTICE.md](native/NOTICE.md).
