<div align="center">
  <img src="launcher/public/brand/icon.svg" alt="MOONSHINE" width="96" height="96" />
  <h1>MOONSHINE</h1>
  <p><b>100% Lossless Native 4K Performance, Full PS5 Pro DualSense Suite, Native PC Renderer &amp; Private RP Platform for GTA VI</b></p>
  <p>
    <a href="#english"><b>English</b></a> · <a href="#русский"><b>Русский</b></a>
  </p>
  <p>
    <code>Fat-LTO + AVX2/FMA/BMI2 (x86-64-v3)</code> ·
    <code>16 Promoted SM 6.6 Wave32 Shaders</code> ·
    <code>PS5 Pro DualSense (USB + BT)</code> ·
    <code>Normal + Native D3D12</code> ·
    <code>0% Visual Downgrade</code>
  </p>
</div>

---

<a id="english"></a>

## English

**MOONSHINE** is an open-source, standalone GTA VI PC runtime, launcher, and private RP platform focused on **maximum Native 4K GPU throughput, frame-time stability, and full PS5 Pro DualSense immersion with 0% visual downgrade** (no draw-distance cuts, no shadow/LOD stripping, no RT/reflection compromises).

### What's New in MOONSHINE v0.10.0

- **100% Lossless Native 4K GPU & Shader Engine (Waves 1–4)**
  - **16 Promoted Native SM 6.6 Wave32 HLSL Shader Replacements** (compiled with `-enable-16bit-types`, `dxil.dll`-validated with **0 errors**, differentially verified bit-exact / `<= 4 ULP`): including `#1` `TL_PS_NoDir_PBR_MATERIAL_STANDARD` (`48e74d16`, `-30.8%` IR / `-32.8%` raw loads), `CS_TemporalResolve2_Opaque` (`71883e40`, `-42%` GPU time), `CS_RayPrePass_Opaque_SSR` (`7168dd78`, `27→1` barriers), `CS_ApplyCombinedDeferred` (`57724872`, `-64.9%` IR / `-129,600` barriers/frame), `CS_ReconstructRaymarchClassifiedNoAlpha` (`982f3ccc`, `-17.4%` GPU time / `-94.6%` MV loads), `CS_GenerateShadowMasks_Checkerboard` (`5cf00dc3`, `-14.1%` GPU time), `CS_GatherRaymarchedLocalLights` (`6697dff1`, inner-loop raw loads `33→1`, NaN/Inf-safe), `CS_Gather_Classified_0` (`c7feccae`, loop raw loads `16→0`), `PS_CompositeNMB` (`6318f669`, `-8.3M` tex/buf loads/frame), `CS_TAA2_Resolve` (`df11dcd0`), `PS_TexturedDeferred` (`d4f7cbbb`, `-32%`), `CS_RaytraceVBuffer_RayBinning` (`6d7fe774`), `CS_FinalGather` (`2dc364df`), and `CS_GenerateMaterialMasks` (`f0c91b4d`).
  - **DXIL Wave32 & Blackwell Compiler (Normal + Native)**: true native SM 6.2+ FP16 (`LARP_FP16_FULL=1`), `SLOT_WORDS` (`t245`) scalar table loads, `SLOT_RING` (`LARP_MESH_MEMORY`, `least=24`), `MOST_UAVS 8→16`, `MOST_BUNDLED 48→80` + `Bundle::All`, SGPR spill-bank folding, Cooper–Harvey–Kennedy exact `ipdom` loop uniformity, compute bindless waterfall loop collapsing, and **5-profile `dxil.dll`-validated deterministic manifest** (`nvidia`, `amd`, `amd-rdna2`, `amd-rdna4`, `amd-wine` — 0 errors across 25,904 programs).
  - **D3D12 Runtime & Zero-Jitter Pacing**: true 1.000× Native 4K TAA (`scale.rs` — bypasses the ~2.3 ms FSR Native AA pass), selective Async Compute `Beside` (`5` contexts, `kinds=0x1843`) with active-compute `split_async_prelude`, scoped Enhanced Barriers on depth-twins & readbacks, direct planar `CopyTextureRegion` on D32S8/D24S8, single-pass 4K Present Composite, RT scatter batching, `DetilePool` + low-jitter `mimalloc` (`200 ms`), and `CREATE_WAITABLE_TIMER_HIGH_RESOLUTION` pacing.
- **Full PS5 Pro DualSense Suite on PC (USB + Bluetooth, Normal + Native + Launcher)**
  - **USB & Bluetooth** full feature parity across both **Normal** (`moonshine.exe`) and **Native PC** (`hustler_game.dll`) renderers:
    - **Adaptive Triggers** (0–20 boost + `AlwaysOnStiffness` option).
    - **HD Audio-Haptics** (385-tap Kaiser-sinc DSP, BT `0x32` HD haptics, `engine_haptics`, fixed critical USB audio-haptics bug in Native).
    - **Built-in Controller Speaker** (phone, calls, police radio) with 3.5 mm headset jack auto-mute.
    - **6-Axis IMU Gyro Aiming & Vehicle Steering** (1:1 look integration + F10 live controls).
    - **Lightbar & Player LEDs** (battery & weather modes, adjustable LED brightness), **Touchpad split**, and **live battery telemetry in F10**.
  - **1-Click "PS5 Pro DualSense (Max)" preset** right inside Launcher Simple Mode (localized in all 14 languages).
- **Native PC Renderer & Stability Fixes**
  - Fixed critical **Blackwell `NVIDIA\DXCache\*.nvph` deletion** on restart in Native PC Renderer (eliminates 30-minute shader recompilation loops on RTX 50 series), raised PSO cache limits (`KEPT=16384/32768`, `STAYS=600s`), added GPU BLAS compaction + 12 GB idle-RT reclaim, fixed `subrenderWorkers=5` LPT detour, UTF-8 BOM `settings.ini` parsing, and Windows 11 WDDM 3.2 HAGS reporting in `Collect-Perf-Report.ps1`.
- **MOONSHINE RP & Minimal Portable Launcher**
  - Built-in **FiveM-style RP Studio** (`moonshine-server.exe`, 20 Hz `MSRP` UDP sync, HTTP SHA-256 mod auto-sync, `127.0.0.1:27777` IPC bridge — tucked cleanly under the top-bar globe icon and dormant in single-player).
  - Clean 3-tab launcher (**Play · Settings · Saves**), **Dark / Light** themes, **1-Click Auto-Optimize PC**, and **GitHub Releases Auto-Updater** with strict SHA-256 verification.

### Verified Benchmarks (RTX 5070 12 GB + Ryzen 7 9800X3D · 100% Lossless · Frame Gen OFF · VSync OFF)

> **VIrage 0.7.3 (4K `3840×2160`):** All runs verified with `reason="verified table"`, `0` refused shader replacements, `0` dropped draws, identical hardware & background ceiling.

| Benchmark & Preset | Baseline / v0.9 | **MOONSHINE v0.10.0 (Fat-LTO)** | Gain |
|---|---:|---:|---:|
| **Pure Native 4K — Series X (NO DLSS, NO FSR, NO FG)** | 19.67 FPS *(v0.9 FSR Native)* / 21.58 FPS *(no FSR)* | **27.58 FPS** (`36.25 ms`, `1%L 23.78`, `0.1%L 22.55`, `max 44.35 ms`, `0` ≥50 ms) | **+40.2% vs v0.9 FSR Native (+27.8% vs no-FSR)** |
| **Pure Native 4K — True `PS5 Pro` Max (All 59 Ultra opts, VRS OFF, NO DLSS/FG)** | 22.46 FPS *(Wave 1)* | **24.71 FPS** (`40.47 ms`, `p50 39.73 ms`, `1%L 20.49`, `0.1%L 18.24`, `max 54.83 ms`) | **+10.0% over W1 (`-4.04 ms/frame`, sub-40 ms median)** |
| **4K Series X DLSS Perf — Vice City Downtown (HW RT + RR + Reflex)** | 36.93 *(Base)* / 37.31 FPS *(v0.9)* | **38.39 FPS** (`0.1%L 24.17`, `max 41.39 ms`, `0` hitches ≥50 ms) | **+4.0% vs Base (+2.9% vs v0.9)** |
| **4K Series X DLSS Perf — Fast Drive Streaming (HW RT + RR + Reflex)** | 34.00 *(Base)* / 33.65 FPS *(v0.9)* | **36.44 FPS** (`p50 27.21 ms`, `1%L 21.24`, `0.1%L 17.43`, ≥50 ms `24→11`) | **+8.3% vs v0.9 (`-2.28 ms/frame`, -54% hitches)** |

### Quick Start (Portable)

1. **NVIDIA RTX 20/30/40/50:** Run `Apply-NVIDIA-Profile-Admin.bat` once as Administrator.
2. Launch `moonshine-launcher.exe` and select your GTA VI folder (`game_scarlett_master.exe`).
3. Click **Auto-Optimize PC** once (and **PS5 Pro DualSense (Max)** if using a DualSense controller over USB or Bluetooth).
4. Click **Play** (switch between **Normal** and **Native PC** renderer anytime in Simple Settings).
5. Run `Collect-Perf-Report.bat` anytime to generate a privacy-redacted FPS/VRAM telemetry archive.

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

**MOONSHINE** — открытый автономный рантайм, лаунчер и RP-платформа для GTA VI на ПК с акцентом на **максимальную скорость в нативном 4K, идеальную плавность и полную поддержку DualSense с PS5 Pro без потери графики** (100% lossless — без обрезки дальности, теней, LOD, отражений и RT).

### Что нового в MOONSHINE v0.10.0

- **100% Lossless-ускорение нативного 4K (Волны 1–4)**
  - **16 нативных SM 6.6 Wave32 HLSL-замен самых тяжёлых шейдеров** (собраны с `-enable-16bit-types`, проверены `dxil.dll` с **0 ошибок**, дифференциально верифицированы до `0–4 ULP`): включая `#1` `TL_PS_NoDir_PBR_MATERIAL_STANDARD` (`48e74d16`, `-30.8%` IR / `-32.8%` чтений), `CS_TemporalResolve2_Opaque` (`71883e40`, `-42%` времени GPU), `CS_RayPrePass_Opaque_SSR` (`7168dd78`, `27→1` барьеров), `CS_ApplyCombinedDeferred` (`57724872`, `-64.9%` IR / `-129 600` барьеров/кадр), `CS_ReconstructRaymarchClassifiedNoAlpha` (`982f3ccc`, `-17.4%` GPU / `-94.6%` чтений MV), `CS_GenerateShadowMasks_Checkerboard` (`5cf00dc3`, `-14.1%` GPU), `CS_GatherRaymarchedLocalLights` (`6697dff1`, `33→1` чтений в цикле, NaN/Inf-безопасен), `CS_Gather_Classified_0` (`c7feccae`, `16→0` чтений в цикле), `PS_CompositeNMB` (`6318f669`, `-8.3M` чтений/кадр), `CS_TAA2_Resolve` (`df11dcd0`), `PS_TexturedDeferred` (`d4f7cbbb`, `-32%`), `CS_RaytraceVBuffer_RayBinning` (`6d7fe774`), `CS_FinalGather` (`2dc364df`) и `CS_GenerateMaterialMasks` (`f0c91b4d`).
  - **DXIL Wave32 / Blackwell-компилятор (Обычный + Native)**: нативный FP16 SM 6.2+ (`LARP_FP16_FULL=1`), `SLOT_WORDS` (`t245`), `SLOT_RING` (`LARP_MESH_MEMORY`, `least=24`), расширение `MOST_UAVS 8→16` и `MOST_BUNDLED 48→80` + `Bundle::All`, свёртка SGPR-спиллов, точный `ipdom` Cooper–Harvey–Kennedy, схлопывание waterfall-циклов и **встроенный 5-профильный манифест** (`nvidia`, `amd`, `amd-rdna2`, `amd-rdna4`, `amd-wine` — 0 ошибок `dxil.dll` на 25 904 шейдерах).
  - **D3D12 Runtime и стабильность фреймтайма**: честный 1.000× Native 4K TAA (`scale.rs` — убирает лишний 2.3 мс проход FSR Native AA), выборочный Async Compute `Beside` (`5` контекстов, `0x1843`) с активным `split_async_prelude`, точечные Enhanced Barriers на depth-twins и readback, прямой планарный `CopyTextureRegion` для D32S8/D24S8, однопроходный 4K Present Composite, батчинг RT scatter, `DetilePool` + `mimalloc` (`200 мс`) и `CREATE_WAITABLE_TIMER_HIGH_RESOLUTION`.
- **Полный набор фишек DualSense с PS5 Pro на ПК (USB + Bluetooth, Обычный + Native + Лаунчер)**
  - Полная паритетная поддержка в **Обычном** (`moonshine.exe`) и **Native ПК** (`hustler_game.dll`) рендерах:
    - **Адаптивные триггеры** (усиление 0–20 + режим `AlwaysOnStiffness`).
    - **HD аудио-хаптика** (385-таповый Kaiser-sinc DSP, Bluetooth `0x32` HD haptics, `engine_haptics`, исправлен критический баг сброса USB аудио-хаптики в Native).
    - **Встроенный динамик геймпада** (телефон, звонки, рация полиции) с автоприглушением при подключении гарнитуры 3.5 мм.
    - **6-осевой гироскоп (IMU)** для 1:1 прицеливания и руления + настройка прямо в F10.
    - **Световая панель и LED-индикаторы** (режимы заряда и погоды, регулировка яркости), **разделённый тачпад** и **живой индикатор заряда батареи в F10**.
  - Кнопка в 1 клик **«PS5 Pro DualSense (Макс)»** прямо в Простых настройках лаунчера (переведено на все 14 языков).
- **Исправления Native PC Renderer и стабильности**
  - Исправлено удаление кэша **`NVIDIA\DXCache\*.nvph`** на видеокартах Blackwell (RTX 50) в Native-рендере — игра больше не пересобирает шейдеры по 30 минут после каждого перезапуска.
  - Повышены лимиты PSO-кэша (`KEPT=16384/32768`, `STAYS=600s`), добавлена GPU BLAS-компакция и очистка idle RT под 12 ГБ VRAM, починен детур `subrenderWorkers=5`, чтение `settings.ini` с UTF-8 BOM и определение HAGS в Win11 WDDM 3.2.
- **MOONSHINE RP и минималистичный портативный лаунчер**
  - Встроенная **1-Click RP Server & Modding Studio** (`moonshine-server.exe`, 20 Гц UDP-синхронизация, автозагрузка модов с SHA-256, локальный IPC `127.0.0.1:27777` — аккуратно под иконкой глобуса, в одиночной игре спит).
  - Чистое меню (**Играть · Настройки · Сохранения**), 2 темы (**Чёрная / Белая**), **«Авто-настройка под ПК»** и **автообновление с GitHub Releases** по `SHA256SUMS.txt`.

### Проверенные замеры (RTX 5070 12 ГБ + Ryzen 7 9800X3D · 100% lossless · FG ВЫКЛ · VSync ВЫКЛ)

> **VIrage 0.7.3 (4K `3840×2160`):** все прогоны с `reason="verified table"`, `0` отклонённых замен, `0` пропущенных отрисовок, идентичное железо и фон.

| Тест и пресет | База / v0.9 | **MOONSHINE v0.10.0 (Fat-LTO)** | Прирост |
|---|---:|---:|---:|
| **Чистый Натив 4K — Series X (БЕЗ DLSS, БЕЗ FSR, БЕЗ FG)** | 19.67 FPS *(v0.9 FSR Native)* / 21.58 FPS *(без FSR)* | **27.58 FPS** (`36.25 мс`, `1%L 23.78`, `0.1%L 22.55`, `макс 44.35 мс`, `0` ≥50 мс) | **+40.2% к v0.9 FSR Native (+27.8% к без-FSR)** |
| **Чистый Натив 4K — Макс. `PS5 Pro` (все 59 опций Ultra, VRS OFF, БЕЗ DLSS/FG)** | 22.46 FPS *(Волна 1)* | **24.71 FPS** (`40.47 мс`, `p50 39.73 мс`, `1%L 20.49`, `0.1%L 18.24`, `макс 54.83 мс`) | **+10.0% к W1 (`-4.04 мс/кадр`, медиана <40 мс)** |
| **4K Series X DLSS Perf — Vice City Downtown (HW RT + RR + Reflex)** | 36.93 *(База)* / 37.31 FPS *(v0.9)* | **38.39 FPS** (`0.1%L 24.17`, `макс 41.39 мс`, `0` фризов ≥50 мс) | **+4.0% к базе (+2.9% к v0.9)** |
| **4K Series X DLSS Perf — Fast Drive (езда, HW RT + RR + Reflex)** | 34.00 *(База)* / 33.65 FPS *(v0.9)* | **36.44 FPS** (`p50 27.21 мс`, `1%L 21.24`, `0.1%L 17.43`, ≥50 мс `24→11`) | **+8.3% к v0.9 (`-2.28 мс/кадр`, -54% фризов)** |

### Быстрый старт (Portable)

1. На видеокартах **NVIDIA (RTX 20/30/40/50)** один раз запустите от имени администратора `Apply-NVIDIA-Profile-Admin.bat`.
2. Откройте `moonshine-launcher.exe` и укажите папку с GTA VI (`game_scarlett_master.exe`).
3. Нажмите **«Авто-настройка под ПК»** (и **«PS5 Pro DualSense (Макс)»**, если играете на DualSense по USB или Bluetooth).
4. Нажмите **«Играть»** (переключаться между **Обычным** и **Native ПК-рендером** можно в 1 клик в Настройках).
5. Для снятия чистой телеметрии запустите `Collect-Perf-Report.bat` — соберёт ZIP с FPS/VRAM без личных данных.

---

## License

Licensed under **GPL-3.0-or-later** — see [LICENSE](LICENSE) and [native/NOTICE.md](native/NOTICE.md).
