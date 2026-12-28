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
  - Persistent 3-thread **`DetilePool`** for large texture streaming (eliminates Windows Loader Lock micro-stutters).
  - RAM-aware **`mimalloc`** tuning (`1500 ms` purge delay on `> 16 GB` RAM systems to prevent periodic page re-fault spikes).
  - High-resolution **`CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`** frame pacing (`250 µs` spin tail instead of coarse OS sleeps).
  - **VRAM & GPU stability:** `BIND_SPARE_FLOOR = 16 MiB` buffer-thrash protection, 10-phase staggered `sweep()`, AMD Anti-Lag 2 `MARKING` mutex decoupling, Resizable BAR support, and AMD 20 GB VRAM leak / startup stability fixes.
  - **Lossless DXIL Shader Optimizer** (validated by `dxil.dll` with **0 errors across all 188,835 shaders**): dataflow gen/kill GPU barrier narrowing + merge, 128-bit memory load widening (`IMad`/`UMad` + CBuffer lane 0), provably-finite fast `fdiv`/RCP outside strict FP cones, pure-ALU branch flattening, and non-adjacent RGB/RGBA `Select` wave-skip gating.
- **Built-in Native PC Renderer (`native/`)**
  - Direct PC D3D12 rendering path (RTX 30/40/50, RX 9000, Windows 10 22H2 / Windows 11) with DLSS, Ray Reconstruction, FSR, XeSS, and HDR — compiled with `Fat-LTO + CGU=1 + x86-64-v3` and MOONSHINE runtime optimizations.
  - Switchable directly inside the launcher: **Settings → Graphics → Experimental → Renderer (`Normal` / `Native`)**.
- **MOONSHINE RP — Private RP Servers & Modding Studio**
  - Dedicated **`moonshine-server.exe`**: 20 Hz `MSRP` UDP sync + built-in HTTP resource host with automatic SHA-256 verification and live admin console (`reload`, `time`, `weather`, `traffic`, `crowd`, `say`, `announce`, `kick`, `players`).
  - **1-Click RP Server & Modding Studio** inside the **RP Servers** launcher tab + localhost IPC bridge (`127.0.0.1:27777`) for client `.dll` / `.asi` / Luau scripts.
  - Completely dormant in single-player (strict `127.0.0.1` loopback isolation).
- **Portable & Self-Contained**
  - `moonshine-portable.txt` keeps saves, shader caches, and settings cleanly isolated inside the installation folder.
  - **Leonida Midnight Crescent Bay** launcher redesign with 6 themes and built-in telemetry collector (`Collect-Perf-Report.bat`).

### Verified Benchmarks (Identical Settings, 100% Lossless)

> **VIrage 0.7.3 Reference (All 6 Zones):** RTX 5070 + Ryzen 7 9800X3D · 4K `3840×2160` · Series X · DLSS Performance · Hardware RT + Ray Reconstruction + Full Reflections · **Frame Generation OFF**.

| Metric (All 6 Zones) | Unoptimized Baseline | **MOONSHINE** | Improvement |
|---|---:|---:|---:|
| **1% Low FPS** | 19.31 FPS | **20.55 FPS** | **+6.4%** *(Port Gellhorn **+57.7%**)* |
| **0.1% Low FPS** | 11.36 FPS | **16.23 FPS** | **+42.9%** |
| **Worst Frame (`Max ms`)** | 466.0 ms | **74.2 ms** | **-84.1% (6.3× smoother)** |
| **Hitches ≥ 50 ms / min** | 6.8 / min | **5.1 / min** | **-25.0%** |
| **Hitches ≥ 100 ms / min** | 0.13 / min | **0.00 / min** | **-100% (zero)** |
| **Cold Startup + 6-Zone Runtime** | 12m 56s | **9m 36s** | **-3m 20s faster boot** |

### Quick Start (Portable)

1. **NVIDIA RTX 20/30/40/50:** Run `Apply-NVIDIA-Profile-Admin.bat` once as Administrator.
2. Launch `moonshine-launcher.exe` and select your GTA VI folder (`game_scarlett_master.exe`).
3. **Recommended for maximum FPS in Normal mode:** Open **Settings → Advanced → Performance → Rendering threads = `5`** (enables true Async Compute).
4. Click **Prepare Shaders** → **Play** (or switch to **Native Renderer** under **Settings → Graphics → Experimental**).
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
  - Постоянный 3-поточный пул **`DetilePool`** для стриминга текстур (убирает микрофризы Windows Loader Lock).
  - Умная настройка **`mimalloc`** (`1500 мс` задержка возврата страниц на ПК с `> 16 ГБ` ОЗУ — без периодических просадок на page-fault).
  - Высокоточный таймер кадров **`CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`** (`250 мкс` spin-tail вместо грубого системного сна).
  - **Стабильность VRAM и GPU:** защита `BIND_SPARE_FLOOR = 16 MiB` от лишних пересозданий буферов, разнесение `sweep()` на 10 фаз без 1 Гц пиков, развязка `MARKING` в AMD Anti-Lag 2, поддержка Resizable BAR и исправления утечек VRAM на AMD.
  - **Lossless-ускоритель DXIL-шейдеров** (проверен `dxil.dll`: **0 ошибок на всех 188 835 шейдерах**): dataflow-сужение глобальных L1/L2 барьеров GPU, 128-битная склейка чтений памяти (`IMad`/`UMad` + CBuffer lane 0), быстрый `fdiv`/RCP вне strict FP конусов, схлопывание мелких pure-ALU ветвлений и группировка RGB/RGBA `Select` для пропуска тяжёлых текстур волной.
- **Встроенный Native PC Renderer (`native/`)**
  - Прямой D3D12-рендер для ПК (RTX 30/40/50, RX 9000, Windows 10 22H2 / Windows 11) с поддержкой DLSS, Ray Reconstruction, FSR, XeSS и HDR — собран с `Fat-LTO + CGU=1 + x86-64-v3` и рантайм-оптимизациями MOONSHINE.
  - Переключается прямо в лаунчере: **Настройки → Графика → Экспериментальные → Рендерер (`Normal` / `Native`)**.
- **MOONSHINE RP — Приватные RP-серверы и моддинг в стиле FiveM**
  - Выделенный сервер **`moonshine-server.exe`**: 20 Гц UDP-протокол `MSRP` + встроенный HTTP-раздатчик модов с автопроверкой SHA-256 и живой консолью (`reload`, `time`, `weather`, `traffic`, `crowd`, `say`, `announce`, `kick`, `players`).
  - **1-Click RP Server & Modding Studio** во вкладке **«RP Серверы»** + локальный IPC-мост `127.0.0.1:27777` для `.dll` / `.asi` / Luau-модов.
  - В одиночной игре сетевой слой полностью неактивен (строгий loopback `127.0.0.1`).
- **Портативность и дизайн**
  - Файл `moonshine-portable.txt` полностью изолирует сохранения, конфиги и кэш шейдеров внутри папки сборки.
  - Фирменный дизайн лаунчера **Leonida Midnight Crescent Bay** (6 тем) и встроенный сборщик телеметрии `Collect-Perf-Report.bat`.

### Проверенные замеры (идентичные настройки, 100% lossless)

> **VIrage 0.7.3 Reference (все 6 зон):** RTX 5070 + Ryzen 7 9800X3D · 4K `3840×2160` · Series X · DLSS Performance · Hardware RT + Ray Reconstruction + Full Reflections · **Frame Generation ВЫКЛ**.

| Метрика (все 6 зон) | Без оптимизаций | **MOONSHINE** | Прирост |
|---|---:|---:|---:|
| **1% Low FPS** | 19.31 FPS | **20.55 FPS** | **+6.4%** *(Port Gellhorn **+57.7%**)* |
| **0.1% Low FPS** | 11.36 FPS | **16.23 FPS** | **+42.9%** |
| **Худший кадр (`Max ms`)** | 466.0 мс | **74.2 мс** | **-84.1% (в 6.3× ровнее)** |
| **Фризы ≥ 50 мс / мин** | 6.8 / мин | **5.1 / мин** | **-25.0%** |
| **Фризы ≥ 100 мс / мин** | 0.13 / мин | **0.00 / мин** | **-100% (ноль!)** |
| **Старт + прогон 6 зон** | 12м 56с | **9м 36с** | **-3м 20с быстрее запуск** |

### Быстрый старт (Portable)

1. На видеокартах **NVIDIA (RTX 20/30/40/50)** один раз запустите от имени администратора `Apply-NVIDIA-Profile-Admin.bat`.
2. Откройте `moonshine-launcher.exe` и укажите папку с GTA VI (`game_scarlett_master.exe`).
3. **Для максимума ФПС в обычном режиме:** **Настройки → Дополнительно → Производительность → «Потоки рендеринга» = `5`** (включает настоящий Async Compute).
4. Нажмите **«Подготовить шейдеры»** → **«Играть»** (или переключитесь на **Native Renderer** в настройках графики).
5. Для снятия чистой телеметрии запустите `Collect-Perf-Report.bat` — соберёт ZIP с FPS/VRAM без личных данных (работает даже при запущенной игре).

---

## License

Licensed under **GPL-3.0-or-later** — see [LICENSE](LICENSE) and [native/NOTICE.md](native/NOTICE.md).
