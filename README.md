<div align="center">
  <img src="launcher/public/brand/icon.svg" alt="MOONSHINE" width="108" height="108" />
  <h1>MOONSHINE</h1>
  <p><b>100% Lossless 4K Direct3D 12 Runtime · Turbo Native PC Renderer · Fused Character Network · Incremental Shader Cache · PS5 Pro DualSense · 54 Xbox Achievements · Private RP Studio</b></p>

  <p>
    <a href="https://github.com/rayray1244/MOONSHINE-/releases/latest">
      <img src="https://img.shields.io/github/v/release/rayray1244/MOONSHINE-?style=for-the-badge&color=F5C451&labelColor=11131A&label=RELEASE" alt="Latest Release" />
    </a>
    <a href="https://github.com/rayray1244/MOONSHINE-/releases/latest">
      <img src="https://img.shields.io/github/downloads/rayray1244/MOONSHINE-/total?style=for-the-badge&color=38BDF8&labelColor=11131A&label=DOWNLOADS" alt="Downloads" />
    </a>
    <img src="https://img.shields.io/badge/Platform-Windows%2010%2F11%20x64-A78BFA?style=for-the-badge&labelColor=11131A" alt="Windows x64" />
    <img src="https://img.shields.io/badge/Shaders-81%20SM%206.6%20Wave32-34D399?style=for-the-badge&labelColor=11131A" alt="81 SM 6.6 Shaders" />
    <a href="LICENSE">
      <img src="https://img.shields.io/badge/License-GPL--3.0-94A3B8?style=for-the-badge&labelColor=11131A" alt="GPL-3.0" />
    </a>
  </p>

  <p>
    <a href="https://github.com/rayray1244/MOONSHINE-/releases/latest"><b>Download Portable Release</b></a>
    &nbsp;·&nbsp;
    <a href="#english"><b>English</b></a>
    &nbsp;·&nbsp;
    <a href="#русский"><b>Русский</b></a>
    &nbsp;·&nbsp;
    <a href="#benchmarks"><b>4K Benchmarks</b></a>
    &nbsp;·&nbsp;
    <a href="#building-from-source"><b>Build</b></a>
  </p>
</div>

---

<a id="english"></a>

## English

**MOONSHINE** is a standalone, portable Windows x64 runtime, minimal launcher, and private RP platform engineered for **maximum native 4K GPU throughput, zero-stutter frame pacing, low VRAM footprint, fast incremental shader updates, full PS5 Pro DualSense immersion, and 0% visual downgrade** — no draw-distance cuts, no shadow stripping, no disk-bloating texture repacking, and no ray-tracing compromises.

### Core Highlights

| Pillar | What You Get |
|---|---|
| **Dual D3D12 Engine (Normal + Turbo Native)** | Switch in 1 click between the **Normal** renderer (`PlaneRing`, `RenderOpt`, `vram_trim`, `4 MiB` small-UAV `card_pool`, `KIND_04 0x1847` async rays) and the **Native PC** renderer (`hustler-pc`) featuring `ExecuteIndirect` Mesh MultiDraw, lock-free 4,096-slot Pinned Raw-View Cache, event-driven `SetEventOnCompletion` retirement, AVX2 streaming writes, 8-shard + L1 caches, O(1) Enhanced Barriers, `16×` AF, and `Beside 0x1847` Async Compute. |
| **Fused Character Network & VRAM Saver** | IEEE-754 FP16 Dekker-FMA lossless character-network fusion collapses **184 → 2** compute dispatches (`-74%` CPU pass recording) in both Normal and Native. Single-slot NGX SR/RR + immediate `slFreeResources` on FG off saves **450–950 MiB** (Native) / **1.0–1.9 GB** (Normal) VRAM with RR Preset E default, NVIDIA `auto` mip-bias sharpness curve, and auto full-rate opaque reflections. |
| **Incremental Shader Cache & Auto-Cleanup** | No more 30-minute rebuilds after updates. Native stays in a canonical `<root>/live/larp.exe` folder (keeping NVIDIA `DXCache`, AMD `DxcCache`, and Windows `D3DSCache` warm), hardlinks `render.pack` in **0.0s** on code-only updates, delta-rebuilds changed shaders via `--base-pack` in **~35s** (reusing 37,700+ unchanged programs), and auto-deletes obsolete multi-GB folders. Normal uses `warm-manifest-v3` selective invalidation. |
| **81 Promoted SM 6.6 Wave32 Shaders (172 HLSLs)** | Hand-tuned lossless SM 6.6 replacements compiled with `-enable-16bit-types` and `dxil.dll`-validated with **0 errors** across all 5 GPU profiles (`25,904` programs): crisp daytime/storm/nighttime volumetric clouds (`CS_Gather_Classified_{0,2,4,18}` + RTX 50 Blackwell `[branch]` guards), 9-bit wide-tile sun shadows, World G-Buffer pixels, cascade shadows, sky, hair VBuffer, material tiles (`34 barriers → 1`, `448+ LDS atomics → 0`), and automatic RTX 50 OOM protection (`47 GB → 0.6 GB` peak RAM). |
| **Zero-Stutter Streaming, 8-Slot Audio & Achievements** | Per-frame `3 ms` mip-residency budget (`LARP_MIPS_FRAME_BUDGET_US`), 8-slot lock-free audio command ring (`LARP_AUDIO_RING_8`), optional startup Bink movie skip (`LARP_SKIP_INTRO=1`), `BVH Ultra+`, plus **54 Xbox-style Achievements (`1000G`)** with native 4K D3D12 slide-in toast, procedural Xbox chime, and a clean **Trophies** page. |
| **PS5 Pro DualSense Suite & Minimal Launcher** | Full USB + Bluetooth DualSense (adaptive triggers `0–20` + `AlwaysOnStiffness`, 385-tap Kaiser-sinc HD audio-haptics, built-in speaker with 3.5 mm jack auto-mute, 6-axis IMU gyro aiming/steering, lightbar/LEDs/touchpad, live battery telemetry). Clean **Play · Settings · Saves** launcher, **Dark / Light** themes, **1-Click Auto-Optimize PC**, `SHA256SUMS.txt`-verified 1-click GitHub auto-updater, EcoQoS OFF + Hybrid P/E & Dual-CCD X3D scheduler, and built-in **RP Studio** (`moonshine-server.exe`). |

### What's New in v0.13.0

- **Critical Sky & Volumetric Clouds Fix (Normal & Native):** Fixed the tile-list class-stride offset (`GATHER_CLASS 2`) in `CS_Gather_Classified_2` (`8bbcbda6`) and added RTX 50 Blackwell `[branch]` cloud-shadow guards across all 4 gather shaders (`c7feccae`, `8bbcbda6`, `7c1419b5`, `776d835d`), completely eliminating smeared daytime clouds, vertical nighttime sky streaks, and dark Blackwell blocks.
- **Ray Reconstruction VRAM Saver, Preset E & Sharpness Polish:** Single-slot NGX SR/RR + immediate `slFreeResources` on FG off cuts VRAM by up to **1.0–1.9 GB** (Normal) / **450–950 MiB** (Native); RR Preset E is now default with `<580.00` driver safety gate for Preset F; adds NVIDIA `auto` mip-bias sharpness curve (`+0.05` ε + DLAA ramp), auto full-rate opaque reflections + resolve-pick patches, non-4K FG HUD scaling, `4 MiB` `card_pool` small-UAV heaps, and reflection alias-pool exemption.
- **Fused Character Network (Normal & Native):** 100% bit-exact IEEE-754 FP16 Dekker-FMA fusion collapses **184 → 2** compute dispatches per character pass (`-74%` CPU recording overhead, verified `2,121/2,121` fused passes with `0` failures in 4K).
- **Native Mesh MultiDraw, Pinned Raw-View Cache & Normal `PlaneRing`/`RenderOpt`:** Pure-D3D12 `ExecuteIndirect` mesh batching and cross-frame lock-free 4,096-slot pinned raw-view cache in Native; default-ON `RenderOpt` (`LARP_OPT_RELEASE_HELD`, `LARP_OPT_VIEW_MIRROR`), `PlaneRing` main-heap descriptor allocation (eliminating mid-list `SetDescriptorHeaps` flushes), `STRIPES=16384`, and `AtomicSlotPool` in Normal.
- **Surgical `KIND_04` Async Rays (`0x1847`), Shared `P42` Fix & Proactive `vram_trim`:** Enables surgical `KIND_04` async rays + shared `P42` context fix in both Normal and Native (`0.00 ms` context wait), unzeroed `mips.rs` read pool, and age-tiered proactive `vram_trim` keeping 8–12 GB GPUs comfortably inside VRAM budget.
- **Smooth Streaming, 8-Slot Audio Ring, Safe Live Settings & Fast Intro Skip:** Per-frame `3 ms` mip-residency budget (`LARP_MIPS_FRAME_BUDGET_US=3000`), 8-slot audio command ring (`LARP_AUDIO_RING_8=1`, preventing 1,500+ mixer waits in 2 min with `<15 µs` max wait), fixes the Native `rt_local_shadows` live-change crash + 12 boot-once/tessellation restart guards, unlocks `BVH Ultra+` + 3 new quality controls (`Ambient Lighting`, `Particle Lighting`, `Volumetrics Raymarch`) in all 14 locales, and adds optional `LARP_SKIP_INTRO=1` with neutral broadcast-black frame fill.
- **Full `PGO + Fat-LTO + CGU=1 + x86-64-v3` Release Build:** Both `moonshine.exe` and Native `hustler_game.dll` are profile-guided optimized on real 4K day/night free-roam workloads.

<details>
<summary><b>Previous Releases (v0.12.0 · v0.11.1 · v0.11.0)</b></summary>

- **v0.12.0:** Fixed near sun shadows (9-bit wide-tile X packing across 21 shaders + bit-31 arena short-words), incremental Native `<root>/live/larp.exe` & `--base-pack` delta shader cache + auto-cleanup, Normal `warm-manifest-v3`, Turbo Native v2 (`pc-landed`, AVX2 streaming writes, L1/8-shard textures, O(1) barriers), Wave-6 SM 6.6 shaders (81 promoted / 172 HLSL), Windows EcoQoS OFF + Hybrid P/E & Dual-CCD X3D scheduler, and 54 Xbox-style Achievements (`1000G`).
- **v0.11.1:** Fixed Native `recorder.rs` arena short-word handling on `t252` replacements, retired faulty `7e39ed4b99383eeb.pixel`, added Native `SUN_TILES` & `NVIDIA_ALONE` guards, fixed locked-DLL auto-updates (`D3D12Core.dll`), migrated legacy themes to Dark/Light, and unified in-game overlay branding.
- **v0.11.0:** Full SM 6.6 shader-replace parity inside Native `render.pack` (`37,977` programs, 0 unserved registers), NVIDIA Blackwell OOM guard (`47 GB → 0.6 GB` peak RAM), zero-hitch `NtGetNextThread` enumeration, 64-entry L1 program cache + 8-shard `Programs`, `16×` AF static samplers, slim list barriers, and complete PS5 Pro DualSense USB+BT support.

</details>

<a id="benchmarks"></a>

### Verified 4K Benchmarks

> **Test Rig:** RTX 5070 12 GB · Ryzen 7 9800X3D · Native `3840×2160` · **100% Lossless** · Full Reflections **ON** · HW RT **ON** · Frame Generation **OFF** · VSync **OFF** (`VIrage 0.7.3` & Native 60s Day/Night Downtown Flyover, `0` panics, `0` errors, `0` hitches `≥100 ms`).

| Scenario & Preset | Baseline | **MOONSHINE v0.13.0 (`PGO + Fat-LTO · x86-64-v3`)** | Gain |
|---|---:|---:|---:|
| **4K Series X DLSS Perf + HW RT + RR — Vice City Downtown** | 36.93 FPS | **40.64 FPS** (`p50 24.48 ms` · night `41.98 FPS` · avg VRAM `-530 MiB` vs v0.10) | **+10.0% (`+5.9%` vs v0.10)** |
| **Pure Native 4K — Series X (NO DLSS / FSR / FG, Normal)** | 19.67 *(FSR Native)* / 21.58 FPS | **28.28 FPS** (`p50 35.10 ms` · `p99 40.08 ms` · peak VRAM `-222 MiB` vs v0.10) | **+43.8% (`+31.0%` vs no-FSR)** |
| **Pure Native 4K — Native PC (`hustler-pc`, NO DLSS / FSR / FG)** | 21.58 FPS | **30.3 FPS** free-roam (`p99 35.0 ms`) / **27.5 FPS** 60s flyover (`p50 34.5 ms`) | **+40.4% (free-roam)** |
| **Pure Native 4K — PS5 Pro Max (All 59 Ultra Opts, NO DLSS/FG)** | 22.46 FPS | **24.71 FPS** (`40.47 ms` · `p50 39.73 ms` · `1%L 20.49`) | **+10.0% (`-4.04 ms/frame`)** |

### Quick Start (Portable)

1. Download **`MOONSHINE-v0.13.0-Portable.zip`** from [Releases](https://github.com/rayray1244/MOONSHINE-/releases/latest) and extract to any clean folder.
2. **NVIDIA RTX 20/30/40/50:** Right-click `Apply-NVIDIA-Profile-Admin.bat` → **Run as Administrator** once.
3. Launch `moonshine-launcher.exe`, select your game folder (`game_scarlett_master.exe`), and click **Auto-Optimize PC** (plus **PS5 Pro DualSense (Max)** if using a DualSense controller).
4. Click **Play** — switch between **Normal** and **Native PC** renderer anytime in Settings, or press **F10** in-game for live tweaks.
5. Future updates install in 1 click directly inside the launcher (**Check for Updates**) without wiping saves, settings, or shader caches.

<a id="building-from-source"></a>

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

# 3. Turbo Native PC Renderer (Fat-LTO + CGU=1 + x86-64-v3)
cd ../../native
cargo build --release --locked --target x86_64-pc-windows-msvc `
  -p hustler-game -p hustler-shadermaker -p hustler-packtool -p vodka-native
```

---

<a id="русский"></a>

## Русский

**MOONSHINE** — автономный портативный Direct3D 12 рантайм, минималистичный лаунчер и приватная RP-платформа для Windows x64, созданные ради **максимального FPS в нативном 4K, ровного фреймтайма без микрофризов, бережного расхода VRAM, быстрого инкрементального кэша шейдеров, полноценного DualSense с PS5 Pro и 0% потери качества графики** — без урезания дальности прорисовки, теней, LOD, лишней перепаковки текстур на десятки гигабайт и компромиссов по трассировке лучей.

### Главные возможности

| Направление | Что внутри |
|---|---|
| **Два D3D12-рендера (Обычный + Turbo Native)** | Переключение в 1 клик между **Обычным** (`PlaneRing`, `RenderOpt`, `vram_trim`, 4 МиБ `card_pool`, асинхронные лучи `KIND_04 0x1847`) и **Native ПК-рендером** (`hustler-pc`): пакетный `ExecuteIndirect` Mesh MultiDraw, lock-free кэш на 4 096 raw-вью, событийный `pc-landed`, AVX2 streaming writes, 8-шардовые + L1-кэши, O(1) барьеры, `16×` AF и Async Compute `Beside 0x1847`. |
| **Fused Character Network и экономия VRAM** | 100% точное (IEEE-754 FP16 Dekker-FMA) слияние нейросети персонажей сокращает **184 → 2** compute-вызова (`-74%` нагрузки CPU на проход) в обоих рендерах. Единый слот NGX SR/RR и мгновенное освобождение памяти при выключении FG экономят **450–950 МиБ** (Native) / **1.0–1.9 ГБ** (Обычный) VRAM, а пресет RR E по умолчанию, кривая резкости `auto` mip-bias для NVIDIA и полноразмерные отражения улучшают картинку без потерь. |
| **Инкрементальный кэш шейдеров и автоочистка диска** | Больше никаких 30-минутных пересборок после патчей. Native живёт в постоянной папке `<root>/live/larp.exe` (кэш NVIDIA `DXCache` / AMD `DxcCache` / Windows `D3DSCache` сохраняется!), переиспользует `render.pack` за **0.0 с** через hardlink при обновлениях кода, пересобирает только изменённые шейдеры через `--base-pack` за **~35 с** (переиспользуя 37 700+ готовых программ) и сам удаляет старые папки. В Обычном работает `warm-manifest-v3`. |
| **81 SM 6.6 Wave32 шейдер (172 активных HLSL)** | Оптимизированные 100% lossless-шейдеры (`-enable-16bit-types`, `0` ошибок `dxil.dll` на всех 5 профилях GPU / `25 904` программах): идеально чистые дневные, грозовые и ночные объёмные облака (`CS_Gather_Classified_{0,2,4,18}` + `[branch]`-защита для RTX 50 Blackwell), 9-битные ближние солнечные тени, World G-Buffer пиксельные шейдеры, каскадные тени, небо, волосы, material tiles (`34 барьера → 1`, `448+ LDS-атомиков → 0`) и защита RTX 50 от раздувания RAM (`47 ГБ → 0.6 ГБ`). |
| **Плавный стриминг, 8-слотовый звук и 54 Xbox-ачивки** | Бюджет стриминга мипов `3 мс/кадр` (`LARP_MIPS_FRAME_BUDGET_US`), 8-слотовый буфер аудио-команд (`LARP_AUDIO_RING_8`), опциональный пропуск интро-роликов (`LARP_SKIP_INTRO=1`), режим `BVH Ultra+`, а также **54 Xbox-достижения (`1000G`)** с фирменным 4K D3D12-тостом, процедурным звуком (золотое свечение для редких `50G+`) и вкладкой **Достижения** в лаунчере. |
| **Полный PS5 Pro DualSense и минималистичный лаунчер** | USB + Bluetooth DualSense (адаптивные триггеры `0–20` + `AlwaysOnStiffness`, HD аудио-хаптика 385-tap Kaiser-sinc DSP, встроенный динамик с автоприглушением при 3.5 мм гарнитуре, 6-осевой гироскоп, подсветка/LED/тачпад, батарея в F10). Чистый лаунчер (**Играть · Настройки · Сохранения**), **Чёрная / Белая** темы, **«Авто-настройка под ПК»**, 1-клик автообновление с проверкой `SHA256SUMS.txt`, EcoQoS OFF + планировщик Hybrid P/E и Dual-CCD X3D, встроенный **RP-сервер** (`moonshine-server.exe`). |

### Что нового в v0.13.0

- **Полностью исправлены размазанные облака и полосы в небе (Обычный и Native):** починено смещение tile-list (`GATHER_CLASS 2`) в шейдере облаков `CS_Gather_Classified_2` (`8bbcbda6`) и добавлена защита `[branch]` для сэмплинга теней облаков на RTX 50 Blackwell во всех 4 gather-шейдерах (`c7feccae`, `8bbcbda6`, `7c1419b5`, `776d835d`) — дневное, грозовое и ночное небо снова идеально чистое.
- **Экономия VRAM с Ray Reconstruction, пресет E и чёткость текстур:** единый слот NGX SR/RR и мгновенное `slFreeResources` при выключении FG экономят до **1.0–1.9 ГБ** (Обычный) / **450–950 МиБ** (Native); пресет RR E включён по умолчанию (с защитой драйверов `<580.00` для Preset F); добавлены кривая резкости `auto` mip-bias для NVIDIA (`+0.05` ε + DLAA-рампа), автоматические полноразмерные отражения, корректный HUD при FG на не-4K экранах, 4 МиБ хипы `card_pool` и исключение отражений из alias-пула.
- **Fused Character Network (Обычный и Native):** 100% побитово-точное (IEEE-754 FP16 Dekker-FMA) слияние сокращает **184 → 2** compute-вызова на проход персонажей (`-74%` нагрузки CPU на запись команд, проверено `2 121 / 2 121` проходов с `0` отказов в 4K).
- **Native Mesh MultiDraw, Pinned Raw-View Cache и Normal `PlaneRing`/`RenderOpt`:** пакетный `ExecuteIndirect` MultiDraw и lock-free кэш на 4 096 raw-вью в Native; включённые по умолчанию `RenderOpt`, `PlaneRing` (убирает лишние сбросы `SetDescriptorHeaps` посреди командного списка), `STRIPES=16384` и `AtomicSlotPool` в Обычном.
- **Хирургический Async Compute (`KIND_04 0x1847` + `P42`) и умный `vram_trim`:** асинхронные лучи `KIND_04` и исправление контекста `P42` работают в обоих рендерах (`0.00 мс` ожидания контекста), плюс возрастной `vram_trim` удерживает VRAM в бюджете на видеокартах 8–12 ГБ.
- **Плавный стриминг, 8-слотовое аудио, защита настроек и пропуск интро:** бюджет мипов `3 мс/кадр` (`LARP_MIPS_FRAME_BUDGET_US=3000`), 8-слотовое кольцо аудио-команд (`LARP_AUDIO_RING_8=1`, сняло 1 500+ ожиданий микшера за 2 минуты при макс. задержке `<15 мкс`), исправлен живой краш `rt_local_shadows` в Native + 12 защит от переключения опасных настроек на лету, добавлены `BVH Ultra+` и 3 новых параметра освещения/облаков во всех 14 языках, а также опция быстрого пропуска интро (`LARP_SKIP_INTRO=1`).
- **Полная релизная сборка `PGO + Fat-LTO + CGU=1 + x86-64-v3`:** и `moonshine.exe`, и Native `hustler_game.dll` собраны с профильной оптимизацией (PGO) по реальным 4K day/night-прогонам.

<details>
<summary><b>Прошлые релизы (v0.12.0 · v0.11.1 · v0.11.0)</b></summary>

- **v0.12.0:** Полный фикс ближних солнечных теней (9-битная упаковка тайлов в 21 шейдере + bit-31 arena short-words), инкрементальный кэш `<root>/live/larp.exe` и дельта `--base-pack` + автоочистка старых папок, Normal `warm-manifest-v3`, Turbo Native v2, Волна-6 SM 6.6 шейдеров (81 promoted / 172 HLSL), Windows EcoQoS OFF + Hybrid P/E и Dual-CCD X3D, и 54 Xbox-достижения (`1000G`).
- **v0.11.1:** Исправление arena short-words в Native `recorder.rs` для `t252`-замен, блокировка дефектного `7e39ed4b99383eeb.pixel`, защиты `SUN_TILES` и `NVIDIA_ALONE`, фикс автообновления занятых DLL (`D3D12Core.dll`), авто-миграция старых тем в Чёрную/Белую и единый брендинг оверлея.
- **v0.11.0:** Полный паритет SM 6.6 шейдер-замен в Native `render.pack` (`37 977` программ), защита NVIDIA Blackwell от OOM (`47 ГБ → 0.6 ГБ` RAM), `NtGetNextThread`, L1-кэш программ + 8-шардовый `Programs`, `16×` AF, облегчённые барьеры и полный PS5 Pro DualSense (USB + BT).

</details>

### Проверенные замеры в 4K

> **Стенд:** RTX 5070 12 ГБ · Ryzen 7 9800X3D · Натив `3840×2160` · **100% lossless** · Полные отражения **ВКЛ** · HW RT **ВКЛ** · Генерация кадров **ВЫКЛ** · VSync **ВЫКЛ** (`VIrage 0.7.3` и 60-сек пролёт Native Downtown день/ночь, `0` паник, `0` ошибок, `0` фризов `≥100 мс`).

| Сценарий и пресет | База | **MOONSHINE v0.13.0 (`PGO + Fat-LTO · x86-64-v3`)** | Прирост |
|---|---:|---:|---:|
| **4K Series X DLSS Perf + HW RT + RR — Vice City Downtown** | 36.93 FPS | **40.64 FPS** (`p50 24.48 мс` · ночь `41.98 FPS` · средняя VRAM `-530 МиБ` к v0.10) | **+10.0% (`+5.9%` к v0.10)** |
| **Чистый Натив 4K — Series X (БЕЗ DLSS / FSR / FG, Обычный)** | 19.67 *(FSR Native)* / 21.58 FPS | **28.28 FPS** (`p50 35.10 мс` · `p99 40.08 мс` · пик VRAM `-222 МиБ` к v0.10) | **+43.8% (`+31.0%` к без-FSR)** |
| **Чистый Натив 4K — Native ПК (`hustler-pc`, БЕЗ DLSS / FSR / FG)** | 21.58 FPS | **30.3 FPS** в городе (`p99 35.0 мс`) / **27.5 FPS** 60-сек пролёт (`p50 34.5 мс`) | **+40.4% (в городе)** |
| **Чистый Натив 4K — Макс. PS5 Pro (все 59 Ultra-опций, БЕЗ DLSS/FG)** | 22.46 FPS | **24.71 FPS** (`40.47 мс` · `p50 39.73 мс` · `1%L 20.49`) | **+10.0% (`-4.04 мс/кадр`)** |

### Быстрый старт (Portable)

1. Скачай **`MOONSHINE-v0.13.0-Portable.zip`** из [Releases](https://github.com/rayray1244/MOONSHINE-/releases/latest) и распакуй в любую чистую папку.
2. **NVIDIA (RTX 20/30/40/50):** один раз запусти `Apply-NVIDIA-Profile-Admin.bat` от имени администратора.
3. Открой `moonshine-launcher.exe`, укажи папку с игрой (`game_scarlett_master.exe`) и нажми **«Авто-настройка под ПК»** (и **«PS5 Pro DualSense (Макс)»**, если играешь на DualSense).
4. Нажми **«Играть»** — переключаться между **Обычным** и **Native ПК-рендером** можно в любой момент в Настройках, а **F10** открывает живые настройки прямо в игре.
5. Все последующие версии ставятся в 1 клик прямо из лаунчера (**«Проверить обновления»**) с сохранением сейвов, настроек и кэша шейдеров.

---

<div align="center">
  <sub>Licensed under <a href="LICENSE">GPL-3.0-or-later</a> · See <a href="ATTRIBUTION.md">ATTRIBUTION.md</a> and <a href="native/NOTICE.md">native/NOTICE.md</a> for full license notices.</sub>
</div>
